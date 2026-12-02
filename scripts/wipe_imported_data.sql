-- Removes all scraper-imported data so a new scrape can be loaded from scratch:
--   clinics, clinic_addresses, clinic_hours, dermatologists, assignments.
--
-- Run it (and the import that follows) in ONE sitting, after taking a pg_dump:
--   psql "$SUPABASE_DB_URL" -v ON_ERROR_STOP=1 -f scripts/wipe_imported_data.sql
--
-- WARNING: deleting clinic_addresses cascades to address_priority (WSS-pinned
-- places) and loses clinic_addresses.is_disabled. Export those by place_id first
-- if there are any:
--   select ca.place_id, ap.priority_rank, ap.note from public.address_priority ap
--     join public.clinic_addresses ca using (address_id);
--   select distinct place_id from public.clinic_addresses where is_disabled;
-- Tables keyed by place_id (place_overrides, place_hours_overrides,
-- place_dermatologist_links/hidden, booking_requests, referral_*, scan_events)
-- are NOT touched.
--
-- Old import batches are kept for history but marked 'reverted' (their rows are gone).

begin;

delete from public.assignments;
delete from public.dermatologists;
delete from public.clinics;   -- cascades clinic_addresses -> clinic_hours, address_priority

update public.import_batches
set status = 'reverted',
    notes  = concat_ws(' | ', notes, 'data wiped before reload ' || current_date)
where status in ('committed', 'dry_run');

select
  (select count(*) from public.clinics)          as clinics,
  (select count(*) from public.clinic_addresses) as clinic_addresses,
  (select count(*) from public.clinic_hours)     as clinic_hours,
  (select count(*) from public.dermatologists)   as dermatologists,
  (select count(*) from public.assignments)      as assignments;

commit;
