-- =====================================================================
-- WanderNest pipeline · 07_security.sql
-- Run last, and again any time you re-run 04 or 05.
--
--   1. Supabase exposes the public schema through its web API to anyone
--      holding the project's public "anon" key. This data has no app in
--      front of it, so take that access away.
--   2. Turn on Row Level Security on every table (Supabase's security
--      advisor asks for it). The postgres role you use in the Table Editor
--      owns the tables, so editing keeps working.
--   3. Create a read-only login just for Looker Studio, so the dashboard
--      never holds a password that can change data.
-- =====================================================================

-- 1. close the public API ---------------------------------------------
do $$
begin
  if exists (select 1 from pg_roles where rolname = 'anon') then
    execute 'revoke all on all tables    in schema public from anon, authenticated';
    execute 'revoke all on all sequences in schema public from anon, authenticated';
    execute 'revoke execute on all functions in schema public from anon, authenticated, public';
    execute 'alter default privileges in schema public revoke all on tables from anon, authenticated';
    execute 'alter default privileges in schema public revoke execute on functions from anon, authenticated, public';
  end if;
end $$;

-- 2. row level security on the real tables ----------------------------
alter table public.raw_ad_spend        enable row level security;
alter table public.raw_leads           enable row level security;
alter table public.raw_bookings        enable row level security;
alter table public.ref_platform_map    enable row level security;
alter table public.ref_destination_map enable row level security;
alter table public.ref_city_map        enable row level security;
alter table public.ref_campaign_alias  enable row level security;
alter table public.ref_fx_rate         enable row level security;
alter table public.ref_settings        enable row level security;
alter table public.pipeline_status     enable row level security;

-- 3. read-only role for Looker Studio --------------------------------
--    CHANGE THE PASSWORD before running (letters and digits only, so it
--    needs no escaping in connection strings).
do $$
begin
  if not exists (select 1 from pg_roles where rolname = 'looker_reader') then
    create role looker_reader login password 'ChangeMe2026LookerOnly';
  end if;
end $$;

grant usage on schema public to looker_reader;
grant select on public.mart_funnel, public.watch_list, public.data_log,
                public.booking_maturity, public.clean_ad_spend,
                public.clean_leads, public.clean_bookings
  to looker_reader;
grant select on public.pipeline_status, public.dashboard_status to looker_reader;
drop policy if exists looker_reads_status on public.pipeline_status;
create policy looker_reads_status on public.pipeline_status
  for select to looker_reader using (true);
grant execute on function public.wn_setting(text) to looker_reader;

alter role looker_reader set statement_timeout = '60s';
