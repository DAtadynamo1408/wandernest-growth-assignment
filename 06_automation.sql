-- =====================================================================
-- WanderNest pipeline · 06_automation.sql
-- Makes the pipeline run by itself.
--
--   1. Any insert / update / delete on a raw_* or ref_* table flips a
--      "dirty" flag (statement-level trigger, costs nothing).
--   2. pg_cron runs refresh_dashboard_if_changed() every 30 seconds.
--      If the flag is set it re-runs every cleaning and mart query.
--   3. Refreshes are CONCURRENT, so Looker Studio can keep reading the
--      old numbers while the new ones are computed.
--
-- So: a reviewer edits a row in Supabase → within ~30-60 seconds the
-- clean tables, mart, watch list and data log all reflect it → they
-- click "Refresh data" in Looker Studio and see the change.
-- Want it instantly? Run:  select public.refresh_dashboard();
-- =====================================================================

-- ---------- status table (also shown on the dashboard) ----------------
-- One flag per source, so an edit to a small table (ad spend, bookings)
-- does not re-clean all 360k leads.
drop table if exists public.pipeline_status cascade;
create table public.pipeline_status (
  id                     int primary key default 1 check (id = 1),
  dirty_ads              boolean not null default true,
  dirty_leads            boolean not null default true,
  dirty_bookings         boolean not null default true,
  last_change_at         timestamptz,
  last_refresh_started   timestamptz,
  last_refresh_finished  timestamptz,
  last_refresh_seconds   numeric,
  last_refresh_scope     text
);
insert into public.pipeline_status (id) values (1);

-- ---------- 1. change tracking ---------------------------------------
-- TG_ARGV[0] says what a table feeds: ads | leads | bookings | all
create or replace function public.wn_mark_dirty()
returns trigger language plpgsql security definer set search_path = public as $$
declare scope text := tg_argv[0];
begin
  update public.pipeline_status
     set dirty_ads      = dirty_ads      or scope in ('ads', 'all'),
         dirty_leads    = dirty_leads    or scope in ('leads', 'all'),
         dirty_bookings = dirty_bookings or scope in ('bookings', 'all'),
         last_change_at = now()
   where id = 1;
  return null;
end $$;

do $$
declare r record;
begin
  for r in select * from (values
      ('raw_ad_spend', 'ads'), ('raw_leads', 'leads'), ('raw_bookings', 'bookings'),
      ('ref_platform_map', 'all'), ('ref_destination_map', 'all'), ('ref_settings', 'all'),
      ('ref_city_map', 'leads'), ('ref_campaign_alias', 'leads'), ('ref_fx_rate', 'ads')
    ) as t(tbl, scope)
  loop
    execute format('drop trigger if exists wn_mark_dirty on public.%I', r.tbl);
    execute format('create trigger wn_mark_dirty after insert or update or delete or truncate
                    on public.%I for each statement execute function public.wn_mark_dirty(%L)',
                   r.tbl, r.scope);
  end loop;
end $$;

-- ---------- 2. the refresh itself ------------------------------------
-- p_full = true rebuilds everything; otherwise only what the flags say.
drop function if exists public.refresh_dashboard();
create or replace function public.refresh_dashboard(p_full boolean default true)
returns text language plpgsql security definer set search_path = public as $$
declare
  t0 timestamptz := clock_timestamp();
  st public.pipeline_status;
  do_ads boolean; do_leads boolean; do_bookings boolean;
  secs numeric;
  scope text;
begin
  -- only one refresh at a time
  if not pg_try_advisory_xact_lock(424242) then
    return 'skipped: a refresh is already running';
  end if;

  select * into st from pipeline_status where id = 1;
  do_ads      := p_full or st.dirty_ads;
  do_leads    := p_full or st.dirty_leads;
  do_bookings := p_full or st.dirty_bookings or st.dirty_leads;  -- bookings join to leads
  if not (do_ads or do_leads or do_bookings) then
    return 'no changes';
  end if;

  -- clear the flags first: an edit made during the refresh sets them
  -- again, so the next run picks that edit up
  update pipeline_status
     set dirty_ads = false, dirty_leads = false, dirty_bookings = false,
         last_refresh_started = t0
   where id = 1;

  -- order matters: each layer reads the one before it
  if do_ads      then refresh materialized view concurrently clean_ad_spend; analyze clean_ad_spend; end if;
  if do_leads    then refresh materialized view concurrently clean_leads;    analyze clean_leads;    end if;
  if do_bookings then refresh materialized view concurrently clean_bookings; analyze clean_bookings; end if;
  refresh materialized view concurrently booking_maturity;
  refresh materialized view concurrently mart_funnel;
  refresh materialized view concurrently watch_list;
  refresh materialized view concurrently data_log;

  secs  := round(extract(epoch from clock_timestamp() - t0)::numeric, 1);
  scope := concat_ws(' + ', case when do_ads then 'ads' end,
                            case when do_leads then 'leads' end,
                            case when do_bookings then 'bookings' end) || ' + marts';
  update pipeline_status
     set last_refresh_finished = clock_timestamp(),
         last_refresh_seconds  = secs,
         last_refresh_scope    = scope
   where id = 1;
  return 'refreshed ' || scope || ' in ' || secs || ' s';
end $$;

-- what pg_cron calls: only does work when something changed
drop function if exists public.refresh_dashboard_if_changed();
create or replace function public.refresh_dashboard_if_changed()
returns text language sql security definer set search_path = public as $$
  select public.refresh_dashboard(false)
$$;

-- ---------- 3. schedule it (Supabase: pg_cron) ------------------------
-- On Supabase this enables pg_cron itself (same as Dashboard →
-- Integrations → Cron → Enable). Locally without pg_cron this block just
-- prints a notice. Check it runs: Integrations → Cron → Jobs → History,
-- or:  select * from cron.job_run_details order by start_time desc limit 5;
do $$
begin
  begin
    create extension if not exists pg_cron with schema pg_catalog;
    grant usage on schema cron to postgres;
    grant all privileges on all tables in schema cron to postgres;
  exception when others then
    raise notice 'pg_cron not available here (%). Schedule skipped; run refresh_dashboard() by hand.', sqlerrm;
    return;
  end;
  perform cron.unschedule(jobid) from cron.job where jobname = 'wn-refresh-dashboard';
  perform cron.schedule('wn-refresh-dashboard', '30 seconds',
                        'select public.refresh_dashboard_if_changed()');
  -- pg_cron keeps a log row per run (2,880 a day at 30 s); trim it nightly
  perform cron.unschedule(jobid) from cron.job where jobname = 'wn-trim-cron-log';
  perform cron.schedule('wn-trim-cron-log', '0 3 * * *',
    $j$delete from cron.job_run_details where end_time < now() - interval '2 days'$j$);
  raise notice 'Scheduled: wn-refresh-dashboard every 30 seconds';
end $$;

-- First full build
select public.refresh_dashboard();

-- ---------- 4. one-row status for the dashboard header ----------------
create or replace view public.dashboard_status as
select
  to_char(s.last_refresh_finished at time zone 'Asia/Kolkata', 'DD Mon YYYY, HH24:MI:SS') || ' IST' as data_refreshed_at,
  to_char(s.last_change_at at time zone 'Asia/Kolkata', 'DD Mon YYYY, HH24:MI:SS') || ' IST'        as last_edit_at,
  s.last_refresh_seconds,
  (select to_char(max(data_cutoff), 'DD Mon YYYY') from public.booking_maturity)                     as bookings_up_to,
  (select string_agg(to_char(month, 'Mon YYYY') || ': ~' || round(100 * booking_completeness) || '%', ', ' order by month)
     from public.booking_maturity where not is_complete)                                             as incomplete_months,
  case when exists (select 1 from public.booking_maturity where not is_complete)
       then '⚠ Bookings still arriving for ' ||
            (select string_agg(to_char(month, 'Mon') || ' (~' || round(100 * booking_completeness) || '% in)', ', ' order by month)
               from public.booking_maturity where not is_complete) ||
            '. Margin, bookings and ROAS for these months will rise; compare campaigns on complete months.'
       else 'All months complete' end                                                               as data_warning
from public.pipeline_status s
where s.id = 1;
