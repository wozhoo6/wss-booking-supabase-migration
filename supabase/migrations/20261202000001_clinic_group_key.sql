-- Clinics keyed by a scraper "group key" instead of NPI + registered address.
--
-- The v2 scrape (derm-scraper/clinics_v2.db) is Google-first: a clinic is a group of
-- Google places (grouped by website host or name) and only some groups have an NPI.
-- So:
--   * clinics.group_key is the new natural key (unique, not null).
--       v1-style files:  'npi:<npi>|<address1>|<address2>|<zip>'   (what the old key was)
--       v2 files:        clinics.group_key from the file ('site:<host>', 'name:<..>|<city>', 'place:<id>')
--   * clinics.npi becomes nullable (NULL = no NPI match).
--   * address1..zip stay NOT NULL; for clinics with no NPI the importer fills them
--     from the clinic's primary Google location.
-- Existing rows are backfilled with the v1-style key, so nothing is lost.
-- import_batch() is replaced: it conflicts on group_key instead of
-- (npi, address1, address2, zip). Everything else in it is unchanged from
-- 20261111000001.

alter table public.clinics add column group_key text;

update public.clinics
set group_key = 'npi:' || npi || '|' || address1 || '|' || address2 || '|' || zip;

alter table public.clinics alter column group_key set not null;
alter table public.clinics alter column npi drop not null;

alter table public.clinics drop constraint clinics_npi_address1_address2_zip_key;
alter table public.clinics add constraint clinics_group_key_key unique (group_key);

alter table staging.stg_clinics add column group_key text;
alter table staging.stg_clinics alter column npi drop not null;

---------------------------------------------------------------------------
-- import_batch: conflict target is group_key
---------------------------------------------------------------------------
create or replace function public.import_batch(p_batch_id integer, p_dry_run boolean default true)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_region   text;
  v_problems text[] := '{}';
  v_n        integer;
  c_ins integer := 0; c_upd integer := 0;
  a_ins integer := 0; a_upd integer := 0;
  d_ins integer := 0; d_upd integer := 0;
  s_ins integer := 0; v_skipped integer := 0;
  h_ins integer := 0; h_del integer := 0;
  v_result jsonb;
begin
  select region into v_region
  from public.import_batches
  where batch_id = p_batch_id and status = 'pending'
  for update;

  if v_region is null then
    raise exception 'import_batch: batch % does not exist or is not pending', p_batch_id;
  end if;

  ---------------------------------------------------------------------------
  -- Validation (any problem aborts the whole call)
  ---------------------------------------------------------------------------
  select count(*) into v_n from staging.stg_clinic_addresses
  where batch_id = p_batch_id and (lat is null or lng is null);
  if v_n > 0 then v_problems := v_problems || format('%s address rows without lat/lng', v_n); end if;

  select count(*) into v_n from staging.stg_clinic_addresses
  where batch_id = p_batch_id and coalesce(place_id, '') = '';
  if v_n > 0 then v_problems := v_problems || format('%s address rows without place_id', v_n); end if;

  select count(*) into v_n from (
    select 1 from staging.stg_clinics where batch_id = p_batch_id
    group by group_key having count(*) > 1) x;
  if v_n > 0 then v_problems := v_problems || format('%s duplicate clinic group keys', v_n); end if;

  select count(*) into v_n from staging.stg_clinics
  where batch_id = p_batch_id and coalesce(group_key, '') = '';
  if v_n > 0 then v_problems := v_problems || format('%s clinics without a group_key', v_n); end if;

  select count(*) into v_n from (
    select 1 from staging.stg_clinic_addresses where batch_id = p_batch_id
    group by src_clinic_id, place_id having count(*) > 1) x;
  if v_n > 0 then v_problems := v_problems || format('%s duplicate (clinic, place_id) rows', v_n); end if;

  select count(*) into v_n from staging.stg_clinic_addresses sa
  where sa.batch_id = p_batch_id and not exists (
    select 1 from staging.stg_clinics sc
    where sc.batch_id = p_batch_id and sc.src_clinic_id = sa.src_clinic_id);
  if v_n > 0 then v_problems := v_problems || format('%s address rows pointing at a missing clinic', v_n); end if;

  select count(*) into v_n from staging.stg_assignments sg
  where sg.batch_id = p_batch_id and (
    not exists (select 1 from staging.stg_clinics sc
                where sc.batch_id = p_batch_id and sc.src_clinic_id = sg.src_clinic_id)
    or not exists (select 1 from staging.stg_dermatologists sd
                   where sd.batch_id = p_batch_id and sd.npi = sg.npi));
  if v_n > 0 then v_problems := v_problems || format('%s assignments pointing at a missing clinic or doctor', v_n); end if;

  select count(*) into v_n from staging.stg_clinics
  where batch_id = p_batch_id and state <> v_region;
  if v_n > 0 then v_problems := v_problems || format('%s clinics outside region %s', v_n, v_region); end if;

  -- Hours and descriptions
  select count(*) into v_n from staging.stg_clinic_addresses
  where batch_id = p_batch_id and (
    (nullif(hours_fetched_at, '')       is not null and hours_fetched_at       !~ '^\d{4}-\d{2}-\d{2}$')
    or (nullif(description_fetched_at, '') is not null and description_fetched_at !~ '^\d{4}-\d{2}-\d{2}$'));
  if v_n > 0 then v_problems := v_problems || format('%s address rows with a malformed hours/description fetch date', v_n); end if;

  select count(*) into v_n from staging.stg_clinic_hours sh
  where sh.batch_id = p_batch_id and not exists (
    select 1 from staging.stg_clinic_addresses sa
    where sa.batch_id = p_batch_id and sa.src_address_id = sh.src_address_id);
  if v_n > 0 then v_problems := v_problems || format('%s hour rows pointing at a missing address', v_n); end if;

  select count(*) into v_n from staging.stg_clinic_hours sh
  where sh.batch_id = p_batch_id and (
    sh.day_of_week not between 0 and 6
    or sh.close_day_of_week not between 0 and 6
    or sh.open_time  !~ '^(([01][0-9]|2[0-3]):[0-5][0-9]|24:00)$'
    or sh.close_time !~ '^(([01][0-9]|2[0-3]):[0-5][0-9]|24:00)$'
    or sh.fetched_at !~ '^\d{4}-\d{2}-\d{2}$');
  if v_n > 0 then v_problems := v_problems || format('%s hour rows with an invalid day, time or date', v_n); end if;

  select count(*) into v_n from staging.stg_clinic_hours sh
  join staging.stg_clinic_addresses sa
    on sa.batch_id = sh.batch_id and sa.src_address_id = sh.src_address_id
  where sh.batch_id = p_batch_id and nullif(sa.hours_fetched_at, '') is null;
  if v_n > 0 then v_problems := v_problems || format('%s hour rows for addresses with no hours_fetched_at', v_n); end if;

  if cardinality(v_problems) > 0 then
    raise exception 'import_batch % failed validation: %', p_batch_id, array_to_string(v_problems, '; ');
  end if;

  select count(*) into v_skipped from staging.stg_clinics sc
  where sc.batch_id = p_batch_id and not exists (
    select 1 from staging.stg_clinic_addresses sa
    where sa.batch_id = p_batch_id and sa.src_clinic_id = sc.src_clinic_id);

  ---------------------------------------------------------------------------
  -- Load (inside a sub-block so a dry run can roll it back)
  ---------------------------------------------------------------------------
  begin
    -- Clinics with at least one Google row.
    with up as (
      insert into public.clinics as t
        (group_key, npi, name, address1, address2, city, state, zip, phone, first_batch_id, last_batch_id)
      select sc.group_key, sc.npi, sc.name, sc.address1, sc.address2, sc.city, sc.state, sc.zip, sc.phone,
             p_batch_id, p_batch_id
      from staging.stg_clinics sc
      where sc.batch_id = p_batch_id and exists (
        select 1 from staging.stg_clinic_addresses sa
        where sa.batch_id = p_batch_id and sa.src_clinic_id = sc.src_clinic_id)
      on conflict (group_key) do update set
        npi           = coalesce(t.npi, excluded.npi),
        name          = coalesce(nullif(t.name, ''),  excluded.name),
        city          = coalesce(nullif(t.city, ''),  excluded.city),
        state         = coalesce(nullif(t.state, ''), excluded.state),
        phone         = coalesce(nullif(t.phone, ''), excluded.phone),
        last_batch_id = excluded.last_batch_id
      returning (xmax = 0) as inserted
    )
    select count(*) filter (where inserted), count(*) filter (where not inserted)
    into c_ins, c_upd from up;

    -- Hours of existing addresses whose incoming hours are newer are removed here;
    -- the fresh set is inserted after the address upsert below.
    delete from public.clinic_hours h
    using public.clinic_addresses ca
    join public.clinics c on c.clinic_id = ca.clinic_id
    join staging.stg_clinics sc
      on sc.batch_id = p_batch_id
     and c.group_key = sc.group_key
    join staging.stg_clinic_addresses sa
      on sa.batch_id = sc.batch_id and sa.src_clinic_id = sc.src_clinic_id and sa.place_id = ca.place_id
    where h.address_id = ca.address_id
      and nullif(sa.hours_fetched_at, '')::date > coalesce(ca.hours_fetched_at, date '-infinity');
    get diagnostics h_del = row_count;

    -- Google places, mapped to the Postgres clinic_id through group_key.
    with up as (
      insert into public.clinic_addresses as t
        (clinic_id, place_id, place_name, address, lat, lng, phone, website, rating,
         review_count, business_status, result_rank, matches_registered, search_query,
         searched_at, hours_text, hours_fetched_at, description, description_fetched_at,
         name_match, first_batch_id, last_batch_id)
      select c.clinic_id, sa.place_id, sa.place_name, sa.address, sa.lat, sa.lng, sa.phone,
             sa.website, sa.rating, sa.review_count, sa.business_status, sa.result_rank,
             sa.matches_registered, sa.search_query, sa.searched_at::timestamptz,
             nullif(sa.hours_text, ''), nullif(sa.hours_fetched_at, '')::date,
             nullif(sa.description, ''), nullif(sa.description_fetched_at, '')::date,
             sa.name_match, p_batch_id, p_batch_id
      from staging.stg_clinic_addresses sa
      join staging.stg_clinics sc
        on sc.batch_id = sa.batch_id and sc.src_clinic_id = sa.src_clinic_id
      join public.clinics c
        on c.group_key = sc.group_key
      where sa.batch_id = p_batch_id
      on conflict (clinic_id, place_id) do update set
        place_name      = coalesce(nullif(t.place_name, ''), excluded.place_name),
        address         = coalesce(nullif(t.address, ''),    excluded.address),
        phone           = coalesce(nullif(t.phone, ''),      excluded.phone),
        website         = coalesce(nullif(t.website, ''),    excluded.website),
        rating          = coalesce(t.rating,          excluded.rating),
        review_count    = coalesce(t.review_count,    excluded.review_count),
        -- Newer hours fetch wins (the status is refreshed by the same fetch).
        business_status = case
                            when excluded.hours_fetched_at > coalesce(t.hours_fetched_at, date '-infinity')
                              then coalesce(nullif(excluded.business_status, ''), t.business_status)
                            else coalesce(nullif(t.business_status, ''), excluded.business_status)
                          end,
        hours_text      = case
                            when excluded.hours_fetched_at > coalesce(t.hours_fetched_at, date '-infinity')
                              then excluded.hours_text
                            else t.hours_text
                          end,
        hours_fetched_at = case
                            when excluded.hours_fetched_at > coalesce(t.hours_fetched_at, date '-infinity')
                              then excluded.hours_fetched_at
                            else t.hours_fetched_at
                          end,
        -- Newer description check wins, but an empty result never erases a value.
        description     = case
                            when excluded.description_fetched_at > coalesce(t.description_fetched_at, date '-infinity')
                              then coalesce(nullif(excluded.description, ''), t.description)
                            else t.description
                          end,
        description_fetched_at = case
                            when excluded.description_fetched_at > coalesce(t.description_fetched_at, date '-infinity')
                              then excluded.description_fetched_at
                            else t.description_fetched_at
                          end,
        name_match      = coalesce(t.name_match,      excluded.name_match),
        last_batch_id   = excluded.last_batch_id
      returning (xmax = 0) as inserted
    )
    select count(*) filter (where inserted), count(*) filter (where not inserted)
    into a_ins, a_upd from up;

    -- Open periods. Only addresses whose stored hours_fetched_at now equals the
    -- incoming one are written (new addresses, and those just refreshed above), so a
    -- stale file never overwrites newer hours and re-importing the same file adds nothing.
    insert into public.clinic_hours
      (address_id, day_of_week, open_time, close_day_of_week, close_time, fetched_at)
    select ca.address_id, sh.day_of_week, sh.open_time::time, sh.close_day_of_week,
           sh.close_time::time, sh.fetched_at::date
    from staging.stg_clinic_hours sh
    join staging.stg_clinic_addresses sa
      on sa.batch_id = sh.batch_id and sa.src_address_id = sh.src_address_id
    join staging.stg_clinics sc
      on sc.batch_id = sa.batch_id and sc.src_clinic_id = sa.src_clinic_id
    join public.clinics c
      on c.group_key = sc.group_key
    join public.clinic_addresses ca
      on ca.clinic_id = c.clinic_id and ca.place_id = sa.place_id
    where sh.batch_id = p_batch_id
      and nullif(sa.hours_fetched_at, '')::date = ca.hours_fetched_at
    on conflict (address_id, day_of_week, open_time, close_day_of_week, close_time) do nothing;
    get diagnostics h_ins = row_count;

    -- Doctors linked to an imported clinic.
    with up as (
      insert into public.dermatologists as t
        (npi, name, address1, address2, city, state, zip, phone, first_seen, last_seen,
         first_batch_id, last_batch_id)
      select sd.npi, sd.name, sd.address1, sd.address2, sd.city, sd.state, sd.zip, sd.phone,
             sd.first_seen::date, sd.last_seen::date, p_batch_id, p_batch_id
      from staging.stg_dermatologists sd
      where sd.batch_id = p_batch_id and exists (
        select 1
        from staging.stg_assignments sg
        join staging.stg_clinic_addresses sa
          on sa.batch_id = sg.batch_id and sa.src_clinic_id = sg.src_clinic_id
        where sg.batch_id = p_batch_id and sg.npi = sd.npi)
      on conflict (npi) do update set
        name          = coalesce(nullif(t.name, ''),     excluded.name),
        address1      = coalesce(nullif(t.address1, ''), excluded.address1),
        address2      = coalesce(nullif(t.address2, ''), excluded.address2),
        city          = coalesce(nullif(t.city, ''),     excluded.city),
        state         = coalesce(nullif(t.state, ''),    excluded.state),
        zip           = coalesce(nullif(t.zip, ''),      excluded.zip),
        phone         = coalesce(nullif(t.phone, ''),    excluded.phone),
        first_seen    = least(t.first_seen, excluded.first_seen),
        last_seen     = greatest(t.last_seen, excluded.last_seen),
        last_batch_id = excluded.last_batch_id
      returning (xmax = 0) as inserted
    )
    select count(*) filter (where inserted), count(*) filter (where not inserted)
    into d_ins, d_upd from up;

    -- Links (existing links are left exactly as they are).
    insert into public.assignments (npi, clinic_id, confidence, derm_name, clinic_name, first_batch_id)
    select sg.npi, c.clinic_id, sg.confidence, sg.derm_name, sg.clinic_name, p_batch_id
    from staging.stg_assignments sg
    join staging.stg_clinics sc
      on sc.batch_id = sg.batch_id and sc.src_clinic_id = sg.src_clinic_id
    join public.clinics c
      on c.group_key = sc.group_key
    join public.dermatologists d on d.npi = sg.npi
    where sg.batch_id = p_batch_id
    on conflict (npi, clinic_id) do nothing;
    get diagnostics s_ins = row_count;

    if p_dry_run then
      raise exception using errcode = 'P0D01', message = 'dry run rollback';
    end if;
  exception
    when sqlstate 'P0D01' then
      null;  -- loaded rows are rolled back; the counts in the variables are kept
  end;

  update public.import_batches set
    status                  = case when p_dry_run then 'dry_run' else 'committed' end,
    clinics_inserted        = c_ins, clinics_updated        = c_upd,
    addresses_inserted      = a_ins, addresses_updated      = a_upd,
    dermatologists_inserted = d_ins, dermatologists_updated = d_upd,
    assignments_inserted    = s_ins, skipped_no_google      = v_skipped,
    hours_inserted          = h_ins, hours_deleted          = h_del,
    imported_at             = now()
  where batch_id = p_batch_id;

  delete from staging.stg_clinic_hours     where batch_id = p_batch_id;
  delete from staging.stg_assignments      where batch_id = p_batch_id;
  delete from staging.stg_clinic_addresses where batch_id = p_batch_id;
  delete from staging.stg_dermatologists   where batch_id = p_batch_id;
  delete from staging.stg_clinics          where batch_id = p_batch_id;

  v_result := jsonb_build_object(
    'batch_id', p_batch_id, 'dry_run', p_dry_run,
    'clinics_inserted', c_ins, 'clinics_updated', c_upd,
    'addresses_inserted', a_ins, 'addresses_updated', a_upd,
    'dermatologists_inserted', d_ins, 'dermatologists_updated', d_upd,
    'assignments_inserted', s_ins, 'skipped_no_google', v_skipped,
    'hours_inserted', h_ins, 'hours_deleted', h_del);
  return v_result;
end;
$$;

revoke execute on function public.import_batch(integer, boolean) from public, anon, authenticated;
