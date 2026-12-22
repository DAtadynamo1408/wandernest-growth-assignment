-- =====================================================================
-- WanderNest pipeline · 04_clean.sql
-- The cleaning layer: one CLEAN table per raw table.
--
-- They are MATERIALIZED VIEWS: a saved query whose result is stored like
-- a table. The cleaning rules live in the query, and 06_automation.sql
-- re-runs them automatically (every 30 seconds, only when a raw or
-- reference row was added, edited or deleted). Nobody cleans by hand.
--
-- Why not plain views? A plain view would re-clean all 360k leads on
-- every chart query. On Supabase's free tier that makes Looker Studio
-- slow. Stored results answer in milliseconds.
--
-- Golden rule: never silently delete. Every raw row appears in its clean
-- table. Rows that must not be counted carry an exclude_reason (test
-- lead, duplicate…); everything downstream uses only rows where
-- exclude_reason IS NULL. Rows that are kept but were repaired carry
-- fix_* flags, and rows that are kept but suspicious carry is_* flags.
-- data_log (05_marts.sql) counts all of these live.
-- =====================================================================

-- Re-runnable: drop the old layer first. CASCADE also drops the marts
-- from 05_marts.sql, so always run 05 and 06 again after this file.
drop materialized view if exists public.clean_bookings cascade;
drop materialized view if exists public.clean_leads    cascade;
drop materialized view if exists public.clean_ad_spend cascade;
drop view if exists public.clean_bookings, public.clean_leads, public.clean_ad_spend cascade;

-- ---------- helpers ----------------------------------------------------

-- Destination a campaign promotes, from its name: GGL_japan_search → Japan
create or replace function public.wn_campaign_destination(c text)
returns text language sql stable as $$
  select case when c ~ '^(META|GGL)_' then
    coalesce((select d.destination from public.ref_destination_map d
              where d.raw_value = lower(split_part(c, '_', 2))),
             initcap(split_part(c, '_', 2)))
  end
$$;

-- Campaign type, from its name
create or replace function public.wn_campaign_type(c text)
returns text language sql immutable as $$
  select case
    when c ilike '%retarget%'      then 'Meta retargeting'
    when c ilike '%tof_video%'     then 'Meta prospecting video'
    when c ilike '%static_offer%'  then 'Meta static offer'
    when c ilike '%leadform%'      then 'Meta instant form'
    when c ilike 'GGL_brand%'      then 'Google brand search'
    when c ilike '%pmax%'          then 'Google PMax'
    when c ilike 'GGL_%search%'    then 'Google search'
    when c ilike '(no UTM)%'       then 'Paid, UTM lost'
    when c is null                 then null
    else 'Unpaid'
  end
$$;

-- Read a threshold from ref_settings
create or replace function public.wn_setting(k text)
returns numeric language sql stable as $$
  select value from public.ref_settings where key = k
$$;

-- =====================================================================
-- clean_ad_spend : one kept row per date × campaign × ad set, spend in ₹
-- =====================================================================
create materialized view public.clean_ad_spend as
with parsed as (
  select
    r.row_id,
    public.wn_ts(r.date)::date                                     as spend_date,
    coalesce(pm.platform, initcap(trim(r.platform)))               as platform,
    trim(r.campaign)                                               as campaign,
    trim(r.ad_set)                                                 as ad_set,
    public.wn_num(r.spend)                                         as spend_native,
    upper(coalesce(nullif(trim(r.currency), ''), 'INR'))           as currency,
    abs(public.wn_num(r.impressions))::bigint                      as impressions,
    abs(public.wn_num(r.clicks))::bigint                           as clicks,
    abs(public.wn_num(r.platform_leads))::bigint                   as platform_leads,
    -- what the cleaning repaired on this row
    coalesce(public.wn_num(r.impressions) < 0, false)              as fix_negative_impressions,
    coalesce(r.spend ~ '[^0-9.\-]', false)                         as fix_spend_was_text,
    coalesce(r.campaign <> trim(r.campaign), false)                as fix_campaign_whitespace,
    (pm.platform is distinct from r.platform)                      as fix_platform_label
  from public.raw_ad_spend r
  left join public.ref_platform_map pm on pm.raw_value = lower(trim(r.platform))
),
ranked as (
  -- The same date + campaign + ad set exported twice = duplicate.
  -- Keep the most recently loaded row, so a corrected re-upload wins.
  select p.*,
         row_number() over (partition by spend_date, campaign, ad_set
                            order by row_id desc) as dup_rank
  from parsed p
)
select
  r.row_id,
  case when r.spend_date is null      then 'unreadable date'
       when r.spend_native is null    then 'unreadable spend'
       when r.dup_rank > 1            then 'duplicate row (same date, campaign, ad set)'
  end                                                              as exclude_reason,
  r.spend_date,
  date_trunc('month', r.spend_date::timestamp)::date               as month,
  r.platform,
  r.campaign,
  r.ad_set,
  public.wn_campaign_type(r.campaign)                              as campaign_type,
  public.wn_campaign_destination(r.campaign)                       as destination,
  r.currency,
  r.spend_native,
  case when r.currency = 'USD' then fx.usd_inr end                 as fx_rate_used,
  round(r.spend_native * case when r.currency = 'USD' then fx.usd_inr else 1 end, 2) as spend_inr,
  r.impressions,
  r.clicks,
  r.platform_leads,
  (r.currency = 'USD')                                             as fix_usd_converted,
  r.fix_negative_impressions,
  r.fix_spend_was_text,
  r.fix_campaign_whitespace,
  r.fix_platform_label
from ranked r
left join lateral (
  -- rate for that month, or the latest earlier month if it is missing
  select f.usd_inr from public.ref_fx_rate f
  where f.month <= date_trunc('month', r.spend_date::timestamp)
  order by f.month desc limit 1
) fx on true;

create unique index on public.clean_ad_spend (row_id);
create index on public.clean_ad_spend (campaign, ad_set, spend_date);

-- =====================================================================
-- clean_leads : every raw lead row; kept rows = real enquiries, IST time
-- =====================================================================
create materialized view public.clean_leads as
with parsed as materialized (   -- materialized = compute each row once
  select
    r.row_id,
    trim(r.lead_id)                                                as lead_id,
    r.created_at_ist,                         -- parsed on save (01_setup.sql)
    case when trim(r.created_at) ~ '(Z|[+-]\d{2}:?\d{2})$' then 'UTC → converted to IST'
         when r.created_at ~ '/'                           then 'DD/MM/YYYY 12h → converted'
         else 'ISO, already IST' end                               as source_time_format,
    coalesce(pm.platform, nullif(initcap(trim(r.platform)), ''), 'Unknown') as platform,
    coalesce(pm.channel, 'Unknown')                                as channel,
    (pm.platform is distinct from r.platform)                      as fix_platform_label,
    nullif(nullif(trim(r.utm_campaign), ''), '(not set)')          as utm_campaign_raw,
    nullif(nullif(trim(r.utm_adset), ''), '(not set)')             as utm_adset,
    coalesce(dm.destination, nullif(initcap(trim(r.lead_destination)), ''), 'Unknown') as lead_destination,
    (dm.destination is distinct from r.lead_destination)           as fix_destination_spelling,
    case when nullif(trim(r.city), '') is null then 'Unknown'
         else coalesce(cm.city, initcap(trim(r.city))) end         as city,
    coalesce(coalesce(cm.city, initcap(trim(r.city))) <> r.city, false) as fix_city_spelling,
    coalesce(nullif(trim(r.age_band), ''), 'Unknown')              as age_band,
    coalesce(nullif(lower(trim(r.device)), ''), 'unknown')         as device,
    replace(lower(trim(r.stage)), ' ', '_')                        as stage,
    (replace(lower(trim(r.stage)), ' ', '_') is distinct from r.stage) as fix_stage_label,
    nullif(trim(r.phone_hash), '')                                 as phone_hash,
    coalesce(trim(r.lead_id) ilike 'WNTEST%' or lower(trim(r.city)) = 'test', false) as is_test
  from public.raw_leads r
  left join public.ref_platform_map    pm on pm.raw_value = lower(trim(r.platform))
  left join public.ref_destination_map dm on dm.raw_value = lower(trim(r.lead_destination))
  left join public.ref_city_map        cm on cm.raw_value = lower(trim(r.city))
),
step1 as (
  -- Same lead_id exported more than once (usually with the time written
  -- in a different format). Keep the latest loaded row.
  select p.*,
         row_number() over (partition by lead_id collate "C" order by row_id desc) as id_rank
  from parsed p
),
step2 as (
  select s.*,
         case when is_test              then 'test lead'
              when lead_id is null      then 'missing lead_id'
              when created_at_ist is null then 'unreadable created_at'
              when id_rank > 1          then 'duplicate lead_id'
         end as base_exclude
  from step1 s
),
settings as (  -- read thresholds once, not once per row
  select make_interval(hours => public.wn_setting('repeat_window_hours')::int) as repeat_window
),
step3 as (
  -- Previous enquiry from the same phone (only among rows still kept)
  select s.*,
         case when base_exclude is null and phone_hash is not null then
           lag(created_at_ist) over (partition by (base_exclude is null), phone_hash collate "C"
                                     order by created_at_ist, lead_id collate "C")
         end as prev_same_phone_at,
         st.repeat_window
  from step2 s cross join settings st
)
select
  s.row_id,
  s.lead_id,
  coalesce(s.base_exclude,
    -- Same phone again within the repeat window = the person re-submitted
    -- the form. Not a new lead, so it is not counted as one.
    case when s.created_at_ist - s.prev_same_phone_at <= s.repeat_window
         then 'repeat form submission (same phone within window)' end) as exclude_reason,
  s.created_at_ist,
  s.created_at_ist::date                                           as lead_date,
  date_trunc('month', s.created_at_ist)::date                      as month,
  s.source_time_format,
  s.platform,
  s.channel,
  coalesce(ca.campaign, s.utm_campaign_raw)                        as utm_campaign,
  s.utm_adset,
  (s.channel = 'Paid' and (s.utm_campaign_raw is null or s.utm_adset is null)) as is_missing_utm,
  (ca.campaign is not null)                                        as fix_campaign_renamed,
  s.lead_destination,
  s.city,
  s.age_band,
  s.device,
  s.stage,
  (s.stage = 'junk')                                               as is_junk,
  (s.stage = 'duplicate')                                          as is_sales_duplicate,
  s.phone_hash,
  -- Same person came back after the window: a real new enquiry, kept
  coalesce(s.created_at_ist - s.prev_same_phone_at > s.repeat_window, false) as is_returning_person,
  s.fix_platform_label,
  s.fix_destination_spelling,
  s.fix_city_spelling,
  s.fix_stage_label
from step3 s
left join public.ref_campaign_alias ca on ca.raw_value = s.utm_campaign_raw;

create unique index on public.clean_leads (row_id);
create index on public.clean_leads (lead_id) where exclude_reason is null;

-- =====================================================================
-- clean_bookings : every raw booking row, with money rules applied
-- =====================================================================
create materialized view public.clean_bookings as
with parsed as (
  select
    r.row_id,
    trim(r.booking_id)                                             as booking_id,
    trim(r.lead_id)                                                as lead_id,
    public.wn_ts(r.booking_datetime)                               as booking_ts,
    coalesce(dm.destination, initcap(trim(r.destination)))         as destination,
    (dm.destination is distinct from r.destination)                as fix_destination_spelling,
    public.wn_num(r.travellers)::int                               as travellers,
    public.wn_num(r.gross_revenue_inr)                             as gross_raw,
    public.wn_num(r.margin_inr)                                    as margin_raw,
    lower(trim(r.status))                                          as status,
    replace(lower(trim(r.product_type)), ' ', '_')                 as product_type,
    row_number() over (partition by trim(r.booking_id) order by r.row_id desc) as dup_rank
  from public.raw_bookings r
  left join public.ref_destination_map dm on dm.raw_value = lower(trim(r.destination))
),
settings as (
  select public.wn_setting('min_package_margin_pct') as min_pct
),
kept_leads as (
  select lead_id, created_at_ist, stage
  from public.clean_leads
  where exclude_reason is null
),
flagged as (
  select p.*,
         l.created_at_ist as lead_created_at,
         l.stage          as lead_stage,
         (l.lead_id is null) as is_orphan,
         -- Gross revenue typo: a confirmed package whose margin is <1% of
         -- gross (normal is ~16%) has extra digits in gross. Margin looks
         -- right, so margin is kept and the bad gross is left out of GMV.
         coalesce(p.product_type = 'package' and p.status = 'confirmed' and p.margin_raw > 0
                  and p.margin_raw / nullif(p.gross_raw, 0) < st.min_pct, false) as is_gross_typo
  from parsed p
  cross join settings st
  left join kept_leads l on l.lead_id = p.lead_id
)
select
  f.row_id,
  case when f.dup_rank > 1 then 'duplicate booking_id'
       when f.booking_id is null then 'missing booking_id'
  end                                                              as exclude_reason,
  f.booking_id,
  f.lead_id,
  f.booking_ts,
  f.booking_ts::date                                               as booking_date,
  f.lead_created_at,
  round(extract(epoch from f.booking_ts - f.lead_created_at) / 86400.0, 1) as lag_days,
  f.destination,
  f.travellers,
  f.status,
  f.product_type,
  (f.product_type = 'package')                                     as is_package,
  f.gross_raw,
  f.margin_raw,
  -- Money that counts: confirmed bookings only
  case when f.status = 'confirmed' and not f.is_gross_typo then f.gross_raw else 0 end as gmv_inr,
  case when f.status = 'confirmed' then f.margin_raw else 0 end    as margin_inr,
  -- Cancelled / refunded carry negative margin in the export. Kept in
  -- their own column so they never net against real margin by accident.
  case when f.status in ('cancelled', 'refunded') then f.margin_raw else 0 end as cancelled_margin_inr,
  f.is_orphan,
  coalesce(f.booking_ts < f.lead_created_at, false)                as is_booked_before_lead,
  f.is_gross_typo,
  -- Lead's CRM stage was never updated after it booked
  coalesce(f.status = 'confirmed' and f.lead_stage not in ('connected', 'quoted'), false) as is_stale_crm_stage,
  f.fix_destination_spelling
from flagged f;

create unique index on public.clean_bookings (row_id);
create index on public.clean_bookings (lead_id) where exclude_reason is null;

analyze public.clean_ad_spend;
analyze public.clean_leads;
analyze public.clean_bookings;
