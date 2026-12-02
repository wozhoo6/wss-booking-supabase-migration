"""
Load one derm-scraper SQLite file into Supabase as an import batch.

    python scripts/import_batch.py path/to/clinics.db --region TX --dry-run
    python scripts/import_batch.py path/to/clinics.db --region TX

Connection: SUPABASE_DB_URL (Postgres URL, postgres user), from the shell or
from ../.env. Defaults to the local Supabase database started by `supabase start`.
The target host is printed before anything is written.

Two scraper formats are accepted (detected from the file):
  * v1 (NPI first):    clinics.db, one row per registered NPI location.
  * v2 (Google first): clinics_v2.db, one row per group of Google places; only some
                       groups have an NPI. Recognised by its clinic_npis table.
Options for v2: --exclude-place-id <id> (repeatable) drops a place; places whose Google
primary_type is clearly not a dermatology office (vet, spa, pharmacy, ...) are dropped
and listed on every run.

What it does:
  1. Opens the SQLite file read-only and checks it has the scraper's tables
     (including clinic_hours and the hours/description columns on clinic_addresses).
  2. Computes clinic_addresses.name_match (does the Google place name match the
     registered clinic, or a doctor linked to it?).
  3. Registers a batch in public.import_batches and fills the staging tables.
  4. Calls public.import_batch(batch_id, dry_run), which validates, upserts and
     returns the counts. Existing rows are filled where blank; hours, descriptions
     and business_status are replaced only when the file's fetch date is newer.

Requires: pip install "psycopg[binary]>=3.1"
"""

import argparse
import difflib
import hashlib
import json
import os
import pathlib
import re
import sqlite3
import sys

import psycopg

DEFAULT_DB_URL = "postgresql://postgres:postgres@127.0.0.1:54322/postgres"
ENV_FILE = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", ".env")


def load_env_file(path=ENV_FILE):
    """Minimal .env loader (KEY=value lines). A variable already set in the shell wins."""
    if not os.path.exists(path):
        return
    with open(path, encoding="utf-8") as f:
        for line in f:
            line = line.strip()
            if not line or line.startswith("#") or "=" not in line:
                continue
            key, value = line.split("=", 1)
            os.environ.setdefault(key.strip(), value.strip().strip('"').strip("'"))

EXPECTED_COLUMNS_V1 = {
    "clinics": {"clinic_id", "npi", "name", "address1", "address2", "city", "state", "zip", "phone"},
    "clinic_addresses": {
        "address_id", "clinic_id", "place_id", "place_name", "address", "lat", "lng", "phone",
        "website", "rating", "review_count", "business_status", "result_rank",
        "matches_registered", "search_query", "searched_at",
        "hours_text", "hours_fetched_at", "description", "description_fetched_at",
    },
    "clinic_hours": {
        "hour_id", "address_id", "day_of_week", "open_time", "close_day_of_week",
        "close_time", "fetched_at",
    },
    "dermatologists": {
        "npi", "name", "address1", "address2", "city", "state", "zip", "phone",
        "first_seen", "last_seen",
    },
    "assignments": {"npi", "clinic_id", "confidence", "derm_name", "clinic_name"},
}

EXPECTED_COLUMNS_V2 = {
    "clinics": {"clinic_id", "group_key", "name", "phone", "npi"},
    "clinic_addresses": {
        "address_id", "clinic_id", "place_id", "place_name", "formatted_address", "address1",
        "address2", "city", "state", "zip", "lat", "lng", "phone", "website", "site_url",
        "rating", "review_count", "business_status", "primary_type", "hours_text",
        "discovered_at", "description", "description_fetched_at",
    },
    "clinic_hours": EXPECTED_COLUMNS_V1["clinic_hours"],
    "clinic_npis": {"clinic_id", "npi", "address_id", "phone_matches"},
    "dermatologists": EXPECTED_COLUMNS_V1["dermatologists"],
    "assignments": EXPECTED_COLUMNS_V1["assignments"],
}

# Google primary types that are never a dermatology office for people (v2 only).
# Other odd types (spa, dental_clinic, ...) include real practices Google mistyped, so
# they are kept and left to --exclude-place-id.
JUNK_PRIMARY_TYPES = {"veterinary_care", "pharmacy"}

# Same expressions as the generated columns on public.clinic_addresses.
CITY_RE = re.compile(r"(?:^|,\s*)([^,]+),\s*[A-Z]{2}\s+\d{5}(?:-?\d{4})?(?:,\s*USA)?$")

# ---------------------------------------------------------------------------
# Name matching
# ---------------------------------------------------------------------------
NAME_MATCH_THRESHOLD = 0.8
STOP_WORDS = {"md", "do", "pa", "pllc", "llc", "inc", "pc", "dba", "the", "of", "and", "dr", "phd", "np"}
SUFFIXES = {"md", "do", "pa", "phd", "np", "facs", "faad", "jr", "sr", "ii", "iii"}


def tokens(text):
    cleaned = re.sub(r"[^a-z0-9 ]", " ", (text or "").lower())
    return {t for t in cleaned.split() if t not in STOP_WORDS and len(t) > 1}


def name_score(registered, place):
    a, b = tokens(registered), tokens(place)
    if not a or not b:
        return 0.0
    overlap = len(a & b) / min(len(a), len(b))
    seq = difflib.SequenceMatcher(None, " ".join(sorted(a)), " ".join(sorted(b))).ratio()
    return max(overlap, seq)


def surname(doctor_name):
    """'Thomas J. Lambert, MD' -> 'lambert'."""
    before_comma = (doctor_name or "").split(",")[0]
    words = [w for w in re.sub(r"[^a-z ]", " ", before_comma.lower()).split() if w not in SUFFIXES]
    return words[-1] if words and len(words[-1]) > 2 else None


def name_match(registered_name, place_name, doctor_surnames):
    if name_score(registered_name, place_name) >= NAME_MATCH_THRESHOLD:
        return True
    place_tokens = tokens(place_name)
    return any(s in place_tokens for s in doctor_surnames)


# ---------------------------------------------------------------------------
# Loading
# ---------------------------------------------------------------------------
def detect_format(src):
    tables = {row[0] for row in src.execute("select name from sqlite_master where type = 'table'")}
    return "v2" if "clinic_npis" in tables else "v1"


def check_schema(src, fmt):
    expected = EXPECTED_COLUMNS_V2 if fmt == "v2" else EXPECTED_COLUMNS_V1
    for table, needed in expected.items():
        cols = {row[1] for row in src.execute(f"pragma table_info({table})")}
        if not cols:
            sys.exit(f"Source file has no '{table}' table.")
        missing = needed - cols
        if missing:
            sys.exit(f"Source table '{table}' is missing columns: {sorted(missing)}")


def sha256(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def read_source_v1(src):
    rows = src.execute(
        "select clinic_id, npi, name, address1, address2, city, state, zip, phone from clinics"
    ).fetchall()
    # group_key = the old natural key (migration 20261202000001 backfills existing rows the same way).
    clinics = [(r[0], f"npi:{r[1]}|{r[3]}|{r[4]}|{r[7]}", *r[1:]) for r in rows]
    registered_names = {row[0]: row[2] for row in rows}

    surnames = {}
    for clinic_id, derm_name in src.execute(
        "select a.clinic_id, d.name from assignments a join dermatologists d using (npi)"
    ):
        s = surname(derm_name)
        if s:
            surnames.setdefault(clinic_id, set()).add(s)

    # Empty strings become NULL so "not fetched / nothing found" is one value.
    addresses = []
    for row in src.execute(
        """select address_id, clinic_id, place_id, place_name, address, lat, lng, phone, website,
                  rating, review_count, business_status, result_rank, matches_registered,
                  search_query, searched_at,
                  nullif(hours_text, ''), nullif(hours_fetched_at, ''),
                  nullif(description, ''), nullif(description_fetched_at, '')
           from clinic_addresses"""
    ):
        clinic_id, place_name = row[1], row[3]
        match = name_match(registered_names.get(clinic_id, ""), place_name, surnames.get(clinic_id, set()))
        addresses.append(row + (match,))

    dermatologists = src.execute(
        "select npi, name, address1, address2, city, state, zip, phone, first_seen, last_seen from dermatologists"
    ).fetchall()
    assignments = src.execute(
        "select npi, clinic_id, confidence, derm_name, clinic_name from assignments"
    ).fetchall()
    hours = src.execute(
        """select hour_id, address_id, day_of_week, open_time, close_day_of_week, close_time, fetched_at
           from clinic_hours"""
    ).fetchall()
    return clinics, addresses, dermatologists, assignments, hours


def read_source_v2(src, exclude_place_ids=()):
    """Read a clinics_v2.db into the same tuple shapes as read_source_v1.

    Returns (clinics, addresses, dermatologists, assignments, hours, excluded).
    Mapping notes:
      * clinics: one row per v2 group. The "registered" address columns are the Google
        location matched to the clinic's NPI (clinic_npis.address_id), else its first
        location; these are admin/outreach data only, public search uses the Google address.
      * addresses: formatted_address -> address; website = site_url (no tracking params);
        result_rank = 1, search_query = 'dermatologist', searched_at = discovered_at;
        matches_registered = 1 when the place is the location an NPI was matched to.
      * hours_fetched_at has no v2 column; the hours come from the discovery fetch, so
        discovered_at's date is used (hours_text NULL then means Google has no hours).
    """
    src.row_factory = sqlite3.Row
    exclude = set(exclude_place_ids)

    all_addr = src.execute(
        """select address_id, clinic_id, place_id, place_name, formatted_address, address1, address2,
                  city, state, zip, lat, lng, phone, coalesce(nullif(site_url, ''), website, '') as site,
                  rating, review_count, business_status, primary_type, nullif(hours_text, '') as hours_text,
                  substr(discovered_at, 1, 10) as fetched, discovered_at,
                  nullif(description, '') as description,
                  nullif(description_fetched_at, '') as description_fetched_at
           from clinic_addresses order by address_id"""
    ).fetchall()
    excluded = [a for a in all_addr if a["primary_type"] in JUNK_PRIMARY_TYPES or a["place_id"] in exclude]
    drop_ids = {a["address_id"] for a in excluded}
    kept = [a for a in all_addr if a["address_id"] not in drop_ids]

    by_clinic = {}
    for a in kept:
        by_clinic.setdefault(a["clinic_id"], []).append(a)
    kept_by_id = {a["address_id"]: a for a in kept}

    npi_rows = src.execute(
        "select clinic_id, npi, address_id, phone_matches from clinic_npis order by phone_matches desc, address_id"
    ).fetchall()
    matched_addresses = {r["address_id"] for r in npi_rows}

    clinics = []
    for c in src.execute("select clinic_id, group_key, name, phone, npi from clinics order by clinic_id"):
        cid = c["clinic_id"]
        primary = None
        for r in npi_rows:
            if r["clinic_id"] == cid and r["npi"] == c["npi"] and r["address_id"] in kept_by_id:
                primary = kept_by_id[r["address_id"]]
                break
        if primary is None and by_clinic.get(cid):
            primary = by_clinic[cid][0]
        if primary is not None:
            m = CITY_RE.search(primary["formatted_address"] or "")
            city = primary["city"] or (m.group(1) if m else "")
            reg = (primary["address1"], primary["address2"] or "", city, primary["state"], primary["zip"])
        else:  # every location was dropped; the importer skips clinics with no Google rows
            reg = ("", "", "", "TX", "")
        clinics.append((cid, c["group_key"], c["npi"], c["name"], *reg, c["phone"] or (primary["phone"] if primary else "") or ""))

    registered_names = {c[0]: c[3] for c in clinics}
    surnames = {}
    for clinic_id, derm_name in src.execute(
        "select a.clinic_id, d.name from assignments a join dermatologists d using (npi)"
    ):
        s = surname(derm_name)
        if s:
            surnames.setdefault(clinic_id, set()).add(s)

    addresses = []
    for a in kept:
        match = name_match(registered_names.get(a["clinic_id"], ""), a["place_name"], surnames.get(a["clinic_id"], set()))
        addresses.append((
            a["address_id"], a["clinic_id"], a["place_id"], a["place_name"], a["formatted_address"],
            a["lat"], a["lng"], a["phone"] or "", a["site"], a["rating"], a["review_count"],
            a["business_status"], 1, 1 if a["address_id"] in matched_addresses else 0,
            "dermatologist", a["discovered_at"],
            a["hours_text"], a["fetched"], a["description"], a["description_fetched_at"], match,
        ))

    dermatologists = [tuple(r) for r in src.execute(
        "select npi, name, address1, address2, city, state, zip, phone, first_seen, last_seen from dermatologists")]
    assignments = [tuple(r) for r in src.execute(
        "select npi, clinic_id, confidence, derm_name, clinic_name from assignments")]
    hours = [tuple(r) for r in src.execute(
        """select hour_id, address_id, day_of_week, open_time, close_day_of_week, close_time, fetched_at
           from clinic_hours""") if r["address_id"] not in drop_ids]
    return clinics, addresses, dermatologists, assignments, hours, excluded


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("source", help="path to a derm-scraper clinics.db or clinics_v2.db")
    parser.add_argument("--exclude-place-id", action="append", default=[], metavar="PLACE_ID",
                        help="(v2) drop this Google place; repeatable")
    parser.add_argument("--region", required=True, help="2-letter state the registered clinics must be in, e.g. TX")
    parser.add_argument("--dry-run", action="store_true", help="validate and count, then roll back")
    parser.add_argument("--notes", default=None)
    args = parser.parse_args()

    region = args.region.upper()
    path = os.path.abspath(args.source)
    if not os.path.isfile(path):
        sys.exit(f"Source file not found: {path}")
    # as_uri() builds a valid file: URI on Windows too (drive letter, backslashes, spaces).
    src = sqlite3.connect(f"{pathlib.Path(path).as_uri()}?mode=ro", uri=True)
    fmt = detect_format(src)
    check_schema(src, fmt)
    excluded = []
    if fmt == "v2":
        clinics, addresses, dermatologists, assignments, hours, excluded = read_source_v2(
            src, args.exclude_place_id)
    else:
        clinics, addresses, dermatologists, assignments, hours = read_source_v1(src)
    src.close()
    print(f"Source format: {fmt}")
    if excluded:
        print(f"Dropped {len(excluded)} places that are not dermatology offices:")
        for a in excluded:
            print(f"  {a['primary_type'] or '-':<18} {a['place_name']} | {a['formatted_address']} | {a['place_id']}")

    matched = sum(1 for a in addresses if a[-1])
    with_hours = sum(1 for a in addresses if a[16])        # hours_text
    with_desc = sum(1 for a in addresses if a[18])         # description
    print(f"Read {len(clinics)} clinics, {len(addresses)} Google rows ({matched} name matches), "
          f"{len(dermatologists)} doctors, {len(assignments)} assignments.")
    print(f"Hours: {len(hours)} open periods, {with_hours} addresses with hours text. "
          f"Descriptions: {with_desc} addresses.")

    load_env_file()
    db_url = os.environ.get("SUPABASE_DB_URL", DEFAULT_DB_URL)
    host = db_url.split("@")[-1].split("/")[0]
    print(f"Importing into {host}")
    with psycopg.connect(db_url) as conn:
        with conn.cursor() as cur:
            cur.execute(
                """insert into public.import_batches (region, source_file, source_sha256, notes)
                   values (%s, %s, %s, %s) returning batch_id""",
                (region, path, sha256(path), args.notes),
            )
            batch_id = cur.fetchone()[0]

            cur.executemany(
                """insert into staging.stg_clinics
                   (batch_id, src_clinic_id, group_key, npi, name, address1, address2, city, state, zip, phone)
                   values (%s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s)""",
                [(batch_id, *r) for r in clinics],
            )
            cur.executemany(
                """insert into staging.stg_clinic_addresses
                   (batch_id, src_address_id, src_clinic_id, place_id, place_name, address, lat, lng,
                    phone, website, rating, review_count, business_status, result_rank,
                    matches_registered, search_query, searched_at, hours_text, hours_fetched_at,
                    description, description_fetched_at, name_match)
                   values (%s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s,
                           %s, %s, %s, %s)""",
                [(batch_id, *r) for r in addresses],
            )
            cur.executemany(
                """insert into staging.stg_clinic_hours
                   (batch_id, src_hour_id, src_address_id, day_of_week, open_time,
                    close_day_of_week, close_time, fetched_at)
                   values (%s, %s, %s, %s, %s, %s, %s, %s)""",
                [(batch_id, *r) for r in hours],
            )
            cur.executemany(
                """insert into staging.stg_dermatologists
                   (batch_id, npi, name, address1, address2, city, state, zip, phone, first_seen, last_seen)
                   values (%s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s)""",
                [(batch_id, *r) for r in dermatologists],
            )
            cur.executemany(
                """insert into staging.stg_assignments
                   (batch_id, npi, src_clinic_id, confidence, derm_name, clinic_name)
                   values (%s, %s, %s, %s, %s, %s)""",
                [(batch_id, *r) for r in assignments],
            )
        conn.commit()  # staging + pending batch row are saved before the import runs

        try:
            with conn.cursor() as cur:
                cur.execute("select public.import_batch(%s, %s)", (batch_id, args.dry_run))
                result = cur.fetchone()[0]
            conn.commit()
        except psycopg.Error as exc:
            conn.rollback()
            with conn.cursor() as cur:
                cur.execute(
                    "update public.import_batches set status = 'failed', notes = %s where batch_id = %s",
                    (str(exc).strip()[:2000], batch_id),
                )
                for table in ("stg_clinic_hours", "stg_assignments", "stg_clinic_addresses",
                              "stg_dermatologists", "stg_clinics"):
                    cur.execute(f"delete from staging.{table} where batch_id = %s", (batch_id,))
            conn.commit()
            sys.exit(f"Batch {batch_id} failed: {exc}")

    print(json.dumps(result, indent=2))
    if args.dry_run:
        print("Dry run: nothing was imported. Re-run without --dry-run to commit.")


if __name__ == "__main__":
    main()
