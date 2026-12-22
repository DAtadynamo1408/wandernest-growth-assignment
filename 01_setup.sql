-- =====================================================================
-- WanderNest pipeline · 01_setup.sql
-- Run once in the Supabase SQL Editor (or psql). Safe to re-run.
--
-- What it creates
--   1. Two helper functions that turn messy text into numbers and
--      timestamps without ever throwing an error.
--   2. Three RAW tables that hold the CSVs exactly as exported.
--      Every column is TEXT on purpose: a messy value such as "₹2,678.99"
--      or "06/01/2026 06:13 AM" is never rejected at load time. Cleaning
--      happens later, in views, so it re-runs automatically on every read.
--      Each raw table has a row_id primary key (Supabase's Table Editor
--      needs a primary key before it lets anyone edit rows).
--      raw_leads also gets one auto-filled column, created_at_ist: the
--      timestamp parsed into Indian time the moment a row is saved
--      (a "generated column"). Parsing 360k timestamps on every refresh
--      would be the slowest step, so it is done once per row instead.
--   3. Small REFERENCE tables that hold the cleaning rules as data
--      (spelling maps, FX rates, thresholds). Anyone can read and edit
--      them in the Table Editor, and the next refresh applies them.
-- =====================================================================

-- ---------- 1. HELPER FUNCTIONS ------------------------------------------

-- Text → number. Strips ₹, commas, spaces and other symbols.
-- Returns NULL (never an error) when nothing numeric is left.
create or replace function public.wn_num(p text)
returns numeric language sql immutable parallel safe as $$
  select case
    when regexp_replace(coalesce(p,''), '[^0-9.\-]', '', 'g') ~ '^-?[0-9]+(\.[0-9]+)?$'
    then regexp_replace(p, '[^0-9.\-]', '', 'g')::numeric
  end
$$;

-- Text → timestamp in Indian time (IST). Understands:
--   2026-07-17 19:39            (already IST)
--   2026-06-15T05:48:00Z        (UTC → +5:30)
--   2026-06-15T05:48:00+04:00   (any offset → IST)
--   06/01/2026 06:13 AM         (day/month/year, 12-hour clock)
--   2026-07-17                  (date only)
-- Returns NULL (never an error) for anything else, including impossible
-- dates such as 31/02/2026, so one bad edit cannot break the dashboard.
-- (Validation is done up front instead of with an EXCEPTION block,
--  which keeps it fast on 360k rows.)
create or replace function public.wn_ts(p text)
returns timestamp language plpgsql immutable parallel safe as $$
declare
  s  text := trim(p);
  m  text[];
  y int; mo int; d int; h int; mi int; sec numeric;
  ts timestamp;
begin
  if s is null or s = '' then return null; end if;

  -- Fast paths: the exact formats seen in the exports. A plain "~" test
  -- plus fixed-position substr() is ~50x faster than a regex with
  -- capture groups, which matters on 360k rows.
  if s ~ '^\d{4}-\d\d-\d\d([ T]\d\d:\d\d(:\d\d)?)?Z?$' then
    m := array[substr(s,1,4), substr(s,6,2), substr(s,9,2),
               nullif(substr(s,12,2), ''), nullif(substr(s,15,2), ''),
               case when length(rtrim(s, 'Z')) >= 19 then substr(s,18,2) end,
               case when right(s,1) = 'Z' then 'Z' end];
    y := m[1]::int; mo := m[2]::int; d := m[3]::int;
  elsif s ~ '^\d\d/\d\d/\d{4} \d\d:\d\d [AaPp][Mm]$' then
    m := array[substr(s,7,4), substr(s,4,2), substr(s,1,2),
               substr(s,12,2), substr(s,15,2), null, null];
    y := m[1]::int; mo := m[2]::int; d := m[3]::int;
    h := m[4]::int;
    if h < 1 or h > 12 then return null; end if;
    if upper(right(s,2)) = 'PM' and h < 12 then h := h + 12;
    elsif upper(right(s,2)) = 'AM' and h = 12 then h := 0; end if;
    m[4] := h::text;
  else
    -- Slow general path for anything unusual (single-digit parts, offsets…)
    m := regexp_match(s, '^(\d{4})-(\d{1,2})-(\d{1,2})(?:[T ](\d{1,2}):(\d{2})(?::(\d{2}(?:\.\d+)?))?)?\s*(Z|[+-]\d{2}:?\d{2})?$');
    if m is not null then
      y := m[1]::int; mo := m[2]::int; d := m[3]::int;
    else
      m := regexp_match(s, '^(\d{1,2})[/-](\d{1,2})[/-](\d{4})(?:\s+(\d{1,2}):(\d{2})(?::(\d{2}))?\s*([AaPp][Mm])?)?$');
      if m is null then return null; end if;
      y := m[3]::int; mo := m[2]::int; d := m[1]::int;
      h := coalesce(m[4], '0')::int;
      if m[7] is not null then
        if h < 1 or h > 12 then return null; end if;
        if upper(m[7]) = 'PM' and h < 12 then h := h + 12;
        elsif upper(m[7]) = 'AM' and h = 12 then h := 0; end if;
      end if;
      m[4] := h::text; m[7] := null;
    end if;
  end if;

  h := coalesce(m[4], '0')::int; mi := coalesce(m[5], '0')::int; sec := coalesce(m[6], '0')::numeric;
  if mo not between 1 and 12 or d < 1 or h > 23 or mi > 59 or sec >= 60
     or d > extract(day from (make_date(y, mo, 1) + interval '1 month - 1 day')) then
    return null;
  end if;

  ts := make_timestamp(y, mo, d, h, mi, sec::double precision);
  if m[7] = 'Z' then
    return ts + interval '5 hours 30 minutes';
  elsif m[7] is not null then
    -- e.g. +04:00 → subtract 4h to get UTC, then add 5h30 for IST
    return ts
      - (case when left(m[7], 1) = '-' then -1 else 1 end)
        * make_interval(hours => substr(m[7], 2, 2)::int,
                        mins  => right(replace(m[7], ':', ''), 2)::int)
      + interval '5 hours 30 minutes';
  end if;
  return ts;
end $$;

-- ---------- 2. RAW TABLES ------------------------------------------------
create table if not exists public.raw_ad_spend (
  row_id          bigint generated by default as identity primary key,
  date            text,
  platform        text,
  campaign        text,
  ad_set          text,
  spend           text,
  impressions     text,
  clicks          text,
  platform_leads  text,
  currency        text,
  loaded_at       timestamptz not null default now()
);

create table if not exists public.raw_leads (
  row_id            bigint generated by default as identity primary key,
  lead_id           text,
  created_at        text,
  platform          text,
  utm_campaign      text,
  utm_adset         text,
  lead_destination  text,
  city              text,
  age_band          text,
  device            text,
  stage             text,
  phone_hash        text,
  loaded_at         timestamptz not null default now(),
  -- filled automatically from created_at on every insert/edit (read-only)
  created_at_ist    timestamp generated always as (public.wn_ts(created_at)) stored
);
-- (for databases created with an earlier version of this script)
alter table public.raw_leads
  add column if not exists created_at_ist timestamp
  generated always as (public.wn_ts(created_at)) stored;

create table if not exists public.raw_bookings (
  row_id             bigint generated by default as identity primary key,
  booking_id         text,
  lead_id            text,
  booking_datetime   text,
  destination        text,
  travellers         text,
  gross_revenue_inr  text,
  margin_inr         text,
  status             text,
  product_type       text,
  loaded_at          timestamptz not null default now()
);

-- Indexes that the cleaning views use for de-duplication and joins
create index if not exists raw_leads_lead_id_idx     on public.raw_leads (lead_id);
create index if not exists raw_leads_phone_idx       on public.raw_leads (phone_hash);
create index if not exists raw_bookings_lead_id_idx  on public.raw_bookings (lead_id);
create index if not exists raw_bookings_bid_idx      on public.raw_bookings (booking_id);

-- ---------- 3. REFERENCE TABLES (cleaning rules as data) -----------------

-- 2a. Platform labels → one standard name + whether ad spend pays for it
create table if not exists public.ref_platform_map (
  raw_value  text primary key,          -- lower-case, trimmed
  platform   text not null,
  channel    text not null              -- Paid | Unpaid
);
insert into public.ref_platform_map values
  ('meta','Meta','Paid'), ('fb','Meta','Paid'), ('facebook','Meta','Paid'),
  ('facebook ads','Meta','Paid'), ('instagram','Meta','Paid'),
  ('google','Google','Paid'), ('google ads','Google','Paid'), ('adwords','Google','Paid'),
  ('organic','Organic','Unpaid'), ('referral','Referral','Unpaid'),
  ('affiliate','Affiliate','Unpaid'), ('direct','Direct','Unpaid')
on conflict (raw_value) do nothing;

-- 2b. Destination spellings → the 12 destinations in the brief
create table if not exists public.ref_destination_map (
  raw_value    text primary key,        -- lower-case, trimmed
  destination  text not null
);
insert into public.ref_destination_map values
  ('japan','Japan'), ('europe','Europe'), ('bali','Bali'), ('dubai','Dubai'),
  ('thailand','Thailand'), ('maldives','Maldives'), ('vietnam','Vietnam'),
  ('singapore','Singapore'), ('ladakh','Ladakh'), ('kerala','Kerala'),
  ('kashmir','Kashmir'), ('rajasthan','Rajasthan'),
  ('uae','Dubai'), ('srinagar','Kashmir'), ('europe tours','Europe'),
  ('indonesia - bali','Bali'), ('brand','Brand (all destinations)')
on conflict (raw_value) do nothing;

-- 2c. City spellings / old names → one name
create table if not exists public.ref_city_map (
  raw_value  text primary key,          -- lower-case, trimmed
  city       text not null
);
insert into public.ref_city_map values
  ('mumbai','Mumbai'), ('bombay','Mumbai'),
  ('bengaluru','Bengaluru'), ('bangalore','Bengaluru'), ('blr','Bengaluru'),
  ('delhi','Delhi'), ('new delhi','Delhi'), ('delhi ncr','Delhi'),
  ('chennai','Chennai'), ('madras','Chennai'),
  ('kolkata','Kolkata'), ('calcutta','Kolkata'),
  ('gurugram','Gurugram'), ('gurgaon','Gurugram'),
  ('kochi','Kochi'), ('cochin','Kochi'),
  ('vizag','Visakhapatnam'), ('hyderabad','Hyderabad'), ('pune','Pune')
on conflict (raw_value) do nothing;

-- 2d. Renamed campaigns: CRM UTM value → name used in the ad platform export
create table if not exists public.ref_campaign_alias (
  raw_value  text primary key,          -- exact UTM value
  campaign   text not null
);
insert into public.ref_campaign_alias values
  ('META_bali_static_offer_v2','META_bali_static_offer')
on conflict (raw_value) do nothing;

-- 2e. Monthly USD→INR rate (Bank of England 4pm monthly averages, 2026,
--     via poundsterlinglive.com). Months without a rate use the latest
--     earlier month (see clean_ad_spend).
create table if not exists public.ref_fx_rate (
  month    date primary key,            -- first day of month
  usd_inr  numeric not null,
  source   text
);
insert into public.ref_fx_rate values
  ('2026-01-01',90.8876,'BoE monthly avg'), ('2026-02-01',90.7488,'BoE monthly avg'),
  ('2026-03-01',92.8959,'BoE monthly avg'), ('2026-04-01',93.4742,'BoE monthly avg'),
  ('2026-05-01',95.5630,'BoE monthly avg'), ('2026-06-01',94.9318,'BoE monthly avg'),
  ('2026-07-01',95.8324,'BoE monthly avg'), ('2026-08-01',95.4608,'BoE monthly avg'),
  ('2026-09-01',95.4708,'BoE monthly avg'), ('2026-10-01',95.5327,'BoE monthly avg'),
  ('2026-11-01',93.5792,'BoE monthly avg'), ('2026-12-01',92.5277,'BoE avg 1-18 Dec')
on conflict (month) do nothing;

-- 2f. Thresholds used by the views and the dashboard
create table if not exists public.ref_settings (
  key    text primary key,
  value  numeric not null,
  note   text
);
insert into public.ref_settings values
  ('repeat_window_hours', 24,   'Same phone_hash again within N hours = repeat form submission, not a new lead'),
  ('maturity_threshold',  0.90, 'A lead month is "complete" once this share of its bookings is expected to have arrived'),
  ('min_package_margin_pct', 0.01, 'Package with margin/gross below this = gross revenue typo'),
  ('roas_alert',          1.00, 'ROAS on margin below this = losing money'),
  ('ctr_drop_alert',      0.15, 'CTR down by more than this share vs the previous 4 weeks = creative fatigue')
on conflict (key) do nothing;

