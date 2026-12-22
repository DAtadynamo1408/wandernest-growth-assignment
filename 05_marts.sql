-- =====================================================================
-- WanderNest pipeline · 05_marts.sql
-- The tables Looker Studio reads. All are materialized views built on the
-- clean layer and refreshed automatically by 06_automation.sql.
--
--   booking_maturity  how complete each lead month's bookings are so far
--   mart_funnel       THE dashboard table: spend → margin, by day,
--                     platform, campaign, ad set, destination
--   watch_list        Monday-morning list of ad sets that need attention
--   data_log          every data problem, counted live, with ₹ size
--
-- Attribution rule used everywhere: a booking's margin belongs to the
-- day its LEAD came in (not the day it was paid), so it lines up with the
-- spend that bought the lead.
-- =====================================================================

drop materialized view if exists public.data_log         cascade;
drop materialized view if exists public.watch_list       cascade;
drop materialized view if exists public.mart_funnel      cascade;
drop materialized view if exists public.booking_maturity cascade;

-- =====================================================================
-- booking_maturity
-- Trips are booked weeks after the enquiry (median ~20 days, long-haul
-- ~40). So recent months look worse than they are. For each lead month
-- we estimate what share of its eventual bookings has arrived by the
-- data cutoff, using the real lag distribution in the data.
-- =====================================================================
create materialized view public.booking_maturity as
with lags as (
  select lag_days
  from public.clean_bookings
  where exclude_reason is null and status = 'confirmed'
    and not is_orphan and not is_booked_before_lead
),
cdf as (
  -- share of bookings that arrive within d days of the lead, d = 0..400
  select g.d,
         sum(count(l.lag_days)) over (order by g.d)::numeric
           / nullif((select count(*) from lags), 0) as share
  from generate_series(0, 400) g(d)
  left join lags l on greatest(0, ceil(l.lag_days))::int = g.d
  group by g.d
),
cutoff as (
  select max(booking_ts) as data_cutoff
  from public.clean_bookings
  where exclude_reason is null and not is_booked_before_lead
),
per_lead as (
  select l.month,
         least(400, greatest(0, floor(extract(epoch from c.data_cutoff - l.created_at_ist) / 86400)))::int as days_open
  from public.clean_leads l cross join cutoff c
  where l.exclude_reason is null
)
select
  p.month,
  (select data_cutoff from cutoff)                                 as data_cutoff,
  count(*)                                                         as leads,
  round(avg(coalesce(cdf.share, 1)), 3)                            as booking_completeness,
  avg(coalesce(cdf.share, 1)) >= public.wn_setting('maturity_threshold') as is_complete,
  case when avg(coalesce(cdf.share, 1)) >= public.wn_setting('maturity_threshold')
       then 'Complete'
       else 'Incomplete: only ~' || round(100 * avg(coalesce(cdf.share, 1))) ||
            '% of bookings expected so far. Margin and ROAS will rise.'
  end                                                              as data_note
from per_lead p
left join cdf on cdf.d = p.days_open
group by p.month;

create unique index on public.booking_maturity (month);

-- =====================================================================
-- mart_funnel  (one row per day × platform × campaign × ad set × destination)
-- Store only additive numbers (sums and counts). Ratios such as CPL and
-- ROAS are calculated in Looker Studio as SUM(x)/SUM(y), so they stay
-- correct under any filter.
-- =====================================================================
create materialized view public.mart_funnel as
with bk as (
  select lead_id,
    count(*) filter (where status = 'confirmed' and is_package)      as bookings,
    count(*) filter (where status = 'confirmed' and not is_package)  as flight_only_bookings,
    count(*) filter (where status in ('cancelled', 'refunded'))      as cancelled_bookings,
    sum(margin_inr)                                                  as margin_inr,
    sum(margin_inr) filter (where is_package)                        as package_margin_inr,
    sum(gmv_inr)                                                     as gmv_inr,
    sum(cancelled_margin_inr)                                        as cancelled_margin_inr
  from public.clean_bookings
  where exclude_reason is null and not is_orphan
  group by lead_id
),
lead_rows as (
  -- one row per lead with its bookings attached, then rolled up to the
  -- mart grain straight away (345k rows → ~40k) so the rest is cheap
  select
    l.lead_date                                                    as date,
    l.platform,
    l.channel,
    case when l.utm_campaign is not null and l.utm_adset is not null then l.utm_campaign
         when l.channel = 'Paid' then '(no UTM) ' || l.platform
         else l.platform end                                       as campaign,
    case when l.utm_campaign is not null and l.utm_adset is not null then l.utm_adset
         else '(none)' end                                         as ad_set,
    l.lead_destination,
    count(*) filter (where l.exclude_reason is null)                                         as leads,
    count(*) filter (where l.exclude_reason is null and not l.is_junk and not l.is_sales_duplicate) as valid_leads,
    count(*) filter (where l.exclude_reason is null and l.is_junk)                           as junk_leads,
    count(*) filter (where l.exclude_reason is null
                     and (l.stage in ('connected', 'quoted') or coalesce(b.bookings, 0) > 0)) as connected,
    count(*) filter (where l.exclude_reason is null
                     and (l.stage = 'quoted' or coalesce(b.bookings, 0) > 0))                as quoted,
    coalesce(sum(b.bookings), 0)             as bookings,
    coalesce(sum(b.flight_only_bookings), 0) as flight_only_bookings,
    coalesce(sum(b.cancelled_bookings), 0)   as cancelled_bookings,
    coalesce(sum(b.margin_inr), 0)           as margin_inr,
    coalesce(sum(b.package_margin_inr), 0)   as package_margin_inr,
    coalesce(sum(b.gmv_inr), 0)              as gmv_inr,
    coalesce(sum(b.cancelled_margin_inr), 0) as cancelled_margin_inr
  from public.clean_leads l
  left join bk b on b.lead_id = l.lead_id
  -- repeat submissions are not leads, but if one of them booked, the
  -- booking still counts
  where l.exclude_reason is null
     or (l.exclude_reason like 'repeat form submission%' and b.lead_id is not null)
  group by 1,2,3,4,5,6
),
facts as (
  -- 1) money spent
  select s.spend_date as date, s.platform, 'Paid'::text as channel, s.campaign, s.ad_set,
         s.destination,
         s.spend_inr, s.impressions, s.clicks, s.platform_leads,
         0 as leads, 0 as valid_leads, 0 as junk_leads, 0 as connected, 0 as quoted,
         0 as bookings, 0 as flight_only_bookings, 0 as cancelled_bookings,
         0::numeric as margin_inr, 0::numeric as package_margin_inr, 0::numeric as gmv_inr,
         0::numeric as cancelled_margin_inr
  from public.clean_ad_spend s
  where s.exclude_reason is null
  union all
  -- 2) leads and the bookings they turned into
  select r.date, r.platform, r.channel, r.campaign, r.ad_set,
         case when r.campaign ~ '^(META|GGL)_'
              then coalesce(dm.destination, initcap(split_part(r.campaign, '_', 2)))
              else r.lead_destination end,
         0, 0, 0, 0,
         r.leads, r.valid_leads, r.junk_leads, r.connected, r.quoted,
         r.bookings, r.flight_only_bookings, r.cancelled_bookings,
         r.margin_inr, r.package_margin_inr, r.gmv_inr, r.cancelled_margin_inr
  from lead_rows r
  left join public.ref_destination_map dm
         on r.campaign ~ '^(META|GGL)_' and dm.raw_value = lower(split_part(r.campaign, '_', 2))
  union all
  -- 3) bookings whose lead_id is not in the CRM: shown, not hidden
  select b.booking_date, 'Unknown', 'Unknown', '(booking with no matching lead)', '(none)',
         b.destination, 0, 0, 0, 0, 0, 0, 0, 0, 0,
         (b.status = 'confirmed' and b.is_package)::int,
         (b.status = 'confirmed' and not b.is_package)::int,
         (b.status in ('cancelled', 'refunded'))::int,
         b.margin_inr, case when b.is_package then b.margin_inr else 0 end, b.gmv_inr,
         b.cancelled_margin_inr
  from public.clean_bookings b
  where b.exclude_reason is null and b.is_orphan
)
select
  f.date,
  date_trunc('week',  f.date::timestamp)::date                     as week,
  date_trunc('month', f.date::timestamp)::date                     as month,
  f.platform,
  f.channel,
  public.wn_campaign_type(f.campaign)                              as campaign_type,
  coalesce(f.campaign, '(blank)')                                  as campaign,
  coalesce(f.ad_set, '(blank)')                                    as ad_set,
  coalesce(f.destination, 'Unknown')                               as destination,
  sum(f.spend_inr)            as spend_inr,
  sum(f.impressions)          as impressions,
  sum(f.clicks)               as clicks,
  sum(f.platform_leads)       as platform_leads,
  sum(f.leads)                as leads,
  sum(f.valid_leads)          as valid_leads,
  sum(f.junk_leads)           as junk_leads,
  sum(f.connected)            as connected,
  sum(f.quoted)               as quoted,
  sum(f.bookings)             as bookings,
  sum(f.flight_only_bookings) as flight_only_bookings,
  sum(f.cancelled_bookings)   as cancelled_bookings,
  sum(f.margin_inr)           as margin_inr,
  sum(f.package_margin_inr)   as package_margin_inr,
  sum(f.gmv_inr)              as gmv_inr,
  sum(f.cancelled_margin_inr) as cancelled_margin_inr,
  coalesce(m.booking_completeness, 1) as booking_completeness,
  coalesce(m.is_complete, true)       as is_month_complete,
  coalesce(m.data_note, 'Complete')   as data_note
from facts f
left join public.booking_maturity m on m.month = date_trunc('month', f.date::timestamp)::date
group by 1,2,3,4,5,6,7,8,9, m.booking_completeness, m.is_complete, m.data_note;

-- unique key lets the auto-refresh run CONCURRENTLY (dashboard never blocked)
create unique index on public.mart_funnel (date, platform, channel, campaign, ad_set, destination);
create index on public.mart_funnel (date);
create index on public.mart_funnel (campaign, ad_set);

-- =====================================================================
-- watch_list : one row per paid campaign × ad set, worst first
--   ROAS on margin   from COMPLETE lead months only (fair comparison)
--   CTR / CPL trend  last 4 weeks vs the 4 weeks before
-- =====================================================================
create materialized view public.watch_list as
with last_day as (
  select max(date) as d from public.mart_funnel where spend_inr > 0
),
agg as (
  select
    f.platform, f.campaign_type, f.campaign, f.ad_set, f.destination,
    sum(f.spend_inr)                                                        as spend_total,
    sum(f.spend_inr)  filter (where f.is_month_complete)                    as spend_complete,
    sum(f.margin_inr) filter (where f.is_month_complete)                    as margin_complete,
    sum(f.bookings)   filter (where f.is_month_complete)                    as bookings_complete,
    sum(f.leads)      filter (where f.is_month_complete)                    as leads_complete,
    sum(f.spend_inr)  filter (where f.date >  ld.d - 28)                    as spend_l4w,
    sum(f.impressions) filter (where f.date >  ld.d - 28)                   as impr_l4w,
    sum(f.clicks)     filter (where f.date >  ld.d - 28)                    as clicks_l4w,
    sum(f.leads)      filter (where f.date >  ld.d - 28)                    as leads_l4w,
    sum(f.spend_inr)  filter (where f.date <= ld.d - 28 and f.date > ld.d - 56) as spend_p4w,
    sum(f.impressions) filter (where f.date <= ld.d - 28 and f.date > ld.d - 56) as impr_p4w,
    sum(f.clicks)     filter (where f.date <= ld.d - 28 and f.date > ld.d - 56) as clicks_p4w,
    sum(f.leads)      filter (where f.date <= ld.d - 28 and f.date > ld.d - 56) as leads_p4w
  from public.mart_funnel f cross join last_day ld
  where f.channel = 'Paid' and f.campaign not like '(no UTM)%'
  group by 1,2,3,4,5
  having sum(f.spend_inr) > 0
),
calc as (
  select a.*,
    round(margin_complete / nullif(spend_complete, 0), 2)                   as roas_margin,
    round(spend_complete / nullif(leads_complete, 0))                       as cpl,
    round(spend_complete / nullif(bookings_complete, 0))                    as cost_per_booking,
    round(clicks_l4w::numeric / nullif(impr_l4w, 0), 4)                     as ctr_l4w,
    round(clicks_p4w::numeric / nullif(impr_p4w, 0), 4)                     as ctr_p4w,
    round(spend_l4w / nullif(leads_l4w, 0))                                 as cpl_l4w,
    round(spend_p4w / nullif(leads_p4w, 0))                                 as cpl_p4w
  from agg a
)
select
  c.*,
  round(ctr_l4w / nullif(ctr_p4w, 0) - 1, 3)                                as ctr_change,
  round(cpl_l4w / nullif(cpl_p4w, 0) - 1, 3)                                as cpl_change,
  concat_ws(' · ',
    case when roas_margin < public.wn_setting('roas_alert')
         then 'Losing money: ROAS ' || roas_margin end,
    case when ctr_l4w / nullif(ctr_p4w, 0) - 1 < -public.wn_setting('ctr_drop_alert')
         then 'Creative fatigue: CTR ' || round(100 * (ctr_l4w / nullif(ctr_p4w, 0) - 1)) || '%' end,
    case when cpl_l4w / nullif(cpl_p4w, 0) - 1 > 0.25
         then 'CPL up ' || round(100 * (cpl_l4w / nullif(cpl_p4w, 0) - 1)) || '%' end,
    case when spend_l4w is null or spend_l4w = 0 then 'No spend in last 4 weeks' end
  )                                                                         as alert,
  case when roas_margin < public.wn_setting('roas_alert') then 1
       when ctr_l4w / nullif(ctr_p4w, 0) - 1 < -public.wn_setting('ctr_drop_alert')
         or cpl_l4w / nullif(cpl_p4w, 0) - 1 > 0.25 then 2
       else 3 end                                                           as priority  -- 1 = act now
from calc c;

create unique index on public.watch_list (campaign, ad_set);

-- =====================================================================
-- data_log : every data problem, recounted on every refresh
--   rows_affected  how many rows had the problem
--   inr_affected   ₹ value touched (see inr_basis for what it means)
-- Add a raw row with a new problem and its count changes here.
-- =====================================================================
create materialized view public.data_log as
with
-- one pass over each clean table collects every count (fast)
sa as (
  select
    count(*)         filter (where exclude_reason like 'duplicate%')            as dup_n,
    sum(spend_inr)   filter (where exclude_reason like 'duplicate%')            as dup_inr,
    count(*)         filter (where k and fix_usd_converted)                     as usd_n,
    sum(spend_inr - spend_native) filter (where k and fix_usd_converted)        as usd_inr,
    count(*)         filter (where k and fix_spend_was_text)                    as txt_n,
    sum(spend_inr)   filter (where k and fix_spend_was_text)                    as txt_inr,
    count(*)         filter (where k and fix_platform_label)                    as plat_n,
    sum(spend_inr)   filter (where k and fix_platform_label)                    as plat_inr,
    count(*)         filter (where k and fix_campaign_whitespace)               as ws_n,
    sum(spend_inr)   filter (where k and fix_campaign_whitespace)               as ws_inr,
    count(*)         filter (where k and fix_negative_impressions)              as neg_n,
    sum(spend_inr)   filter (where k and fix_negative_impressions)              as neg_inr,
    count(*)         filter (where exclude_reason like 'unreadable%')           as bad_n,
    sum(spend_inr)   filter (where k)                                           as spend_total
  from (select *, exclude_reason is null as k from public.clean_ad_spend) x
),
lead_margin as (  -- confirmed margin of each kept, matched lead
  select lead_id, sum(margin_inr) as m
  from public.clean_bookings
  where exclude_reason is null and not is_orphan
  group by lead_id
),
sl as (
  select
    count(*) filter (where l.exclude_reason = 'test lead')                      as test_n,
    count(*) filter (where l.exclude_reason = 'duplicate lead_id')              as dupid_n,
    count(*) filter (where l.exclude_reason like 'repeat form%')                as repeat_n,
    count(*) filter (where l.exclude_reason like 'unreadable%' or l.exclude_reason like 'missing%') as bad_n,
    count(*) filter (where k and l.channel = 'Paid')                            as paid_leads,
    count(*) filter (where k and l.source_time_format like 'UTC%')              as utc_n,
    count(*) filter (where k and l.source_time_format like 'DD/MM%')            as ddmm_n,
    count(*) filter (where k and l.fix_platform_label)                          as plat_n,
    count(*) filter (where k and l.is_missing_utm)                              as noutm_n,
    sum(lm.m) filter (where k and l.is_missing_utm)                             as noutm_inr,
    count(*) filter (where k and l.fix_campaign_renamed)                        as renamed_n,
    sum(lm.m) filter (where k and l.fix_campaign_renamed)                       as renamed_inr,
    count(*) filter (where k and l.fix_destination_spelling)                    as dest_n,
    count(*) filter (where k and l.fix_city_spelling)                           as city_n,
    count(*) filter (where k and l.city = 'Unknown')                            as nocity_n,
    count(*) filter (where k and l.age_band = 'Unknown')                        as noage_n,
    count(*) filter (where k and l.fix_stage_label)                             as stage_n
  from (select *, exclude_reason is null as k from public.clean_leads) l
  left join lead_margin lm on lm.lead_id = l.lead_id
),
sb as (
  select
    count(*)          filter (where exclude_reason = 'duplicate booking_id')    as dup_n,
    sum(margin_inr)   filter (where exclude_reason = 'duplicate booking_id')    as dup_inr,
    count(*)          filter (where k and is_orphan)                            as orphan_n,
    sum(margin_inr)   filter (where k and is_orphan)                            as orphan_inr,
    count(*)          filter (where k and is_booked_before_lead)                as before_n,
    sum(margin_inr)   filter (where k and is_booked_before_lead)                as before_inr,
    count(*)          filter (where k and is_gross_typo)                        as typo_n,
    sum(gross_raw)    filter (where k and is_gross_typo)                        as typo_inr,
    count(*)          filter (where k and status in ('cancelled', 'refunded'))  as cancel_n,
    sum(cancelled_margin_inr) filter (where k)                                  as cancel_inr,
    count(*)          filter (where k and status = 'confirmed' and not is_package) as flight_n,
    sum(gmv_inr)      filter (where k and status = 'confirmed' and not is_package) as flight_inr,
    count(*)          filter (where k and fix_destination_spelling)             as dest_n,
    count(*)          filter (where k and is_stale_crm_stage)                   as stale_n,
    sum(margin_inr)   filter (where k and is_stale_crm_stage)                   as stale_inr
  from (select *, exclude_reason is null as k from public.clean_bookings) x
),
meta_days as (  -- days with Meta spend but zero Meta leads in the CRM
  select s.spend_date, sum(s.spend_inr) as spend, sum(s.platform_leads) as pl
  from public.clean_ad_spend s
  where s.exclude_reason is null and s.platform = 'Meta'
    and s.spend_date not in (select lead_date from public.clean_leads
                             where exclude_reason is null and platform = 'Meta')
  group by s.spend_date
),
gaps as (  -- days missing inside an ad set's active date range
  select sum((hi - lo + 1) - n_days) as missing_days
  from (select campaign, ad_set, min(spend_date) lo, max(spend_date) hi,
               count(distinct spend_date) n_days
        from public.clean_ad_spend where exclude_reason is null group by 1, 2) g
),
cpl as (select sa.spend_total / nullif(sl.paid_leads, 0) as v from sa, sl)
select * from (
-- ---------------- ad_spend_daily ----------------
select 1 as issue_no, 'ad_spend_daily' as file,
  'Duplicate rows: same date + campaign + ad set exported twice (incl. copies that differ only in platform label or spaces)' as issue,
  'Count rows per date/campaign/ad set after trimming names' as how_found,
  sa.dup_n as rows_affected, round(sa.dup_inr) as inr_affected,
  'Spend that would have been double counted' as inr_basis,
  'Excluded; latest loaded copy kept' as fix
from sa
union all select 2, 'ad_spend_daily', 'Spend billed in USD (all Google rows from 1 Oct 2026)',
  'currency = USD; Google CPC drops from ~₹8 to ~$0.09 in October',
  sa.usd_n, round(sa.usd_inr), 'Spend missing if USD were read as rupees',
  'Converted with the monthly USD→INR rate in ref_fx_rate' from sa
union all select 3, 'ad_spend_daily', 'Spend stored as text with ₹ symbol and thousands commas',
  'spend contains characters other than digits and a dot',
  sa.txt_n, round(sa.txt_inr), 'Spend that would load as text / zero', 'Symbols stripped, cast to number (wn_num)' from sa
union all select 4, 'ad_spend_daily', 'Inconsistent platform labels (Facebook Ads, google)',
  'Distinct platform values', sa.plat_n, round(sa.plat_inr), 'Spend split across wrong platform names',
  'Mapped to Meta / Google via ref_platform_map' from sa
union all select 5, 'ad_spend_daily', 'Campaign names with trailing spaces (break the join to leads)',
  'campaign <> trim(campaign)', sa.ws_n, round(sa.ws_inr), 'Spend that would not match its leads', 'Trimmed' from sa
union all select 6, 'ad_spend_daily', 'Negative impressions', 'impressions < 0',
  sa.neg_n, round(sa.neg_inr), 'Spend on rows with broken CTR',
  'Sign flipped (abs); the CTR then matches the ad set norm' from sa
union all select 7, 'ad_spend_daily', 'Days missing inside an ad set''s active period (e.g. META_kerala_retarget 5–25 Jun)',
  'Calendar of each ad set vs its rows', coalesce(g.missing_days, 0), null, 'n/a (no spend recorded)',
  'Kept as is: leads also stop on those days, so it was a pause, not lost data' from gaps g
union all select 8, 'ad_spend_daily', 'Unreadable date or spend', 'Parser returned nothing',
  sa.bad_n, null, 'n/a', 'Excluded (shows up here the moment someone types a bad value)' from sa
-- ---------------- leads ----------------
union all select 9, 'leads', 'Test leads (lead_id WNTEST…, city = Test; each copies a real lead''s phone and time)', 'lead_id pattern and city value',
  sl.test_n, null, 'n/a', 'Excluded' from sl
union all select 10, 'leads', 'Same lead_id exported twice (often with the time in another format)',
  'Rows per lead_id', sl.dupid_n, round(sl.dupid_n * cpl.v),
  'Spend wrongly spread over fake leads (count × avg paid CPL)', 'Excluded; latest loaded copy kept' from sl, cpl
union all select 11, 'leads', 'Repeat form submissions: same phone_hash again within 24 h (WN95… leads, 17 min after the first)',
  'Gap between leads with the same phone_hash', sl.repeat_n, round(sl.repeat_n * cpl.v),
  'Spend wrongly spread over fake leads (count × avg paid CPL)', 'Not counted as leads (bookings on them still count)' from sl, cpl
union all select 12, 'leads', 'created_at in UTC (ends with Z) instead of IST',
  'Values ending in Z; duplicate pairs differ by exactly 5h30', sl.utc_n, null, 'n/a',
  'Converted to IST (+5:30); fixes the day for late-night leads' from sl
union all select 13, 'leads', 'created_at written as DD/MM/YYYY with AM/PM',
  'Values containing "/"; first part goes up to 31 so it is the day', sl.ddmm_n, null, 'n/a',
  'Parsed as day/month/year' from sl
union all select 14, 'leads', 'Inconsistent platform labels (FB, Facebook, meta, Google Ads, google)',
  'Distinct platform values', sl.plat_n, null, 'n/a', 'Mapped via ref_platform_map' from sl
union all select 15, 'leads', 'Paid lead with blank or "(not set)" UTM',
  'Meta/Google lead with no utm_campaign or utm_adset', sl.noutm_n, round(coalesce(sl.noutm_inr, 0)),
  'Margin that cannot be credited to a campaign', 'Kept as "(no UTM) Meta/Google" so platform totals stay right' from sl
union all select 16, 'leads', 'Renamed campaign in UTM (META_bali_static_offer_v2 from 10 Aug; spend file still uses the old name)',
  'UTM campaigns with no match in ad_spend', sl.renamed_n, round(coalesce(sl.renamed_inr, 0)),
  'Margin that would lose its spend', 'Mapped back via ref_campaign_alias' from sl
union all select 17, 'leads', 'Destination spellings (UAE, Srinagar, Europe Tours, Indonesia - Bali, EUROPE, bali, "Bali ")',
  'Distinct lead_destination values', sl.dest_n, null, 'n/a', 'Mapped to the 12 destinations via ref_destination_map' from sl
union all select 18, 'leads', 'City spellings / old names (Bombay, BLR, Madras, Calcutta, Gurgaon, "mumbai ")',
  'Distinct city values', sl.city_n, null, 'n/a', 'Mapped via ref_city_map' from sl
union all select 19, 'leads', 'Blank city', 'city is empty', sl.nocity_n, null, 'n/a', 'Labelled Unknown' from sl
union all select 20, 'leads', 'Blank age band', 'age_band is empty', sl.noage_n, null, 'n/a', 'Labelled Unknown' from sl
union all select 21, 'leads', 'Stage written in different ways (CONNECTED, not reachable…)',
  'Distinct stage values', sl.stage_n, null, 'n/a', 'Lower-case, spaces → _' from sl
union all select 22, 'leads', 'CRM recorded zero Meta leads on days Meta still reported leads (CRM outage)',
  'Days with Meta spend and zero Meta CRM leads',
  (select coalesce(sum(pl), 0) from meta_days), (select round(coalesce(sum(spend), 0)) from meta_days),
  'Meta spend on those days (rows = leads Meta says it delivered)',
  'Not invented back; flagged. Meta CPL and ROAS for that month look worse than reality'
union all select 23, 'leads', 'Unreadable created_at or missing lead_id', 'Parser returned nothing',
  sl.bad_n, null, 'n/a', 'Excluded' from sl
-- ---------------- bookings ----------------
union all select 24, 'bookings', 'Duplicate bookings (same booking_id twice)', 'Rows per booking_id',
  sb.dup_n, round(sb.dup_inr), 'Margin that would be double counted', 'Excluded' from sb
union all select 25, 'bookings', 'Booking whose lead_id is not in the CRM', 'Left join bookings → leads',
  sb.orphan_n, round(sb.orphan_inr), 'Confirmed margin with no campaign', 'Kept as "(booking with no matching lead)"' from sb
union all select 26, 'bookings', 'Booking dated before its lead (mostly the year typed as 2025)',
  'booking_datetime < lead created_at', sb.before_n, round(sb.before_inr), 'Margin on these bookings',
  'Margin kept (credited to the lead''s date); left out of booking-lag stats' from sb
union all select 27, 'bookings', 'Gross revenue typo (extra digits: margin < 1% of gross on a package)',
  'margin ÷ gross per booking', sb.typo_n, round(sb.typo_inr), 'Fake GMV removed', 'Gross left out of GMV; margin kept' from sb
union all select 28, 'bookings', 'Cancelled / refunded bookings with negative margin', 'status <> confirmed',
  sb.cancel_n, round(sb.cancel_inr), 'Negative margin kept out of the margin total',
  'Margin counts confirmed only; the loss is shown separately' from sb
union all select 29, 'bookings', 'flight_only bookings (3% margin) mixed in with packages', 'product_type',
  sb.flight_n, round(sb.flight_inr), 'GMV that inflates "bookings" (their margin is still counted)',
  'Separate flight_only_bookings column; bookings = packages only' from sb
union all select 30, 'bookings', 'Destination spellings', 'Distinct destination values',
  sb.dest_n, null, 'n/a', 'Mapped via ref_destination_map' from sb
union all select 31, 'bookings', 'Booked lead still shows an old CRM stage (junk, not_reachable…)',
  'Join bookings → lead stage', sb.stale_n, round(sb.stale_inr), 'Margin on these bookings',
  'Counted as connected + quoted in the funnel' from sb
union all select 32, 'all', 'Recent lead months still waiting for bookings',
  'Lag distribution vs data cutoff (booking_maturity)',
  (select coalesce(sum(leads), 0) from public.booking_maturity where not is_complete), null, 'n/a',
  'Flagged on every row (is_month_complete) and in the dashboard banner'
) x
order by issue_no;

create unique index on public.data_log (issue_no);
