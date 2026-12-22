-- =====================================================================
-- WanderNest pipeline · 03_find_issues.sql
-- Detective work BEFORE cleaning. Run these one at a time in the Supabase
-- SQL Editor against the raw tables and read the results. Each block says
-- what it looks for and what it found in the files you were given.
-- (The live, always-up-to-date version of these counts is data_log.)
-- =====================================================================

-- ======================= ad_spend_daily ==============================

-- A1. What do the text columns really contain?
select platform, currency, count(*) from raw_ad_spend group by 1, 2 order by 3 desc;
-- Found: Meta / "Facebook Ads" and Google / "google" are the same
-- platforms. 1,586 rows are in USD.

-- A2. When does USD start, and which accounts? (compare cost per click)
select date_trunc('month', wn_ts(date)) as month, currency,
       round(sum(wn_num(spend)) / sum(wn_num(clicks)), 3) as cost_per_click
from raw_ad_spend where campaign ilike 'GGL%' group by 1, 2 order by 1, 2;
-- Found: every Google row from 1 Oct is in USD. CPC goes from ~8 to ~0.09,
-- i.e. dollars. Read as rupees, Google spend would look ~95x too cheap.

-- A3. Spend values that are not plain numbers
select spend, currency from raw_ad_spend where spend !~ '^-?[0-9]+(\.[0-9]+)?$' limit 20;
select count(*) from raw_ad_spend where spend !~ '^-?[0-9]+(\.[0-9]+)?$';
-- Found: ~1,000 values like "₹2,678.99".

-- A4. Campaign names with hidden spaces
select count(*) from raw_ad_spend where campaign <> trim(campaign);
-- Found: 2,544 rows. "GGL_bali_search " would not join to its leads.

-- A5. Duplicates: same day + campaign + ad set more than once
select wn_ts(date)::date as day, trim(campaign) as campaign, ad_set, count(*)
from raw_ad_spend group by 1, 2, 3 having count(*) > 1 order by 1 limit 20;
select count(*) - count(distinct (date, trim(campaign), ad_set)) as extra_rows from raw_ad_spend;
-- Found: 518 extra rows, all between 4 and 10 May (an export run twice).
-- Some copies differ only in platform label or a trailing space.

-- A6. Impossible numbers
select count(*) filter (where wn_num(impressions) < 0) as negative_impressions,
       count(*) filter (where wn_num(clicks) > abs(wn_num(impressions))) as clicks_gt_impressions,
       count(*) filter (where wn_num(spend) <= 0) as zero_or_negative_spend
from raw_ad_spend;
-- Found: 25 negative impressions (sign error; CTR is normal once flipped).

-- A7. Gaps: ad sets with missing days
select trim(campaign) as campaign, ad_set, count(distinct date) as days,
       min(date) as first_day, max(date) as last_day
from raw_ad_spend group by 1, 2 having count(distinct date) < 334 order by 3;
-- Found: PMax starts 20 Sep, the Thailand instant form starts 1 Jul, and
-- META_kerala_retarget has no rows 5–25 Jun (a pause: leads stop too).

-- ============================ leads ==================================

-- L1. Timestamp formats (replace digits with 9 to see the patterns)
select regexp_replace(regexp_replace(created_at, '[0-9]', '9', 'g'), '[A-Za-z]', 'a', 'g') as pattern,
       count(*), min(created_at) as example
from raw_leads group by 1 order by 2 desc;
-- Found: 3 formats. "2026-07-17 19:39" (IST), "06/01/2026 06:13 AM"
-- (day/month: the first part goes up to 31) and "2026-06-15T05:48:00Z" (UTC).

-- L2. Proof that the Z values are UTC: the same lead exported twice
select lead_id, created_at from raw_leads
where lead_id in (select lead_id from raw_leads group by 1 having count(distinct created_at) > 1)
  and lead_id in (select lead_id from raw_leads where created_at like '%Z')
order by lead_id limit 10;
-- Found: pairs like 19:49 vs 14:19Z, exactly 5h30 apart.

-- L3. Duplicate lead_ids and test leads
select count(*) as rows, count(distinct lead_id) as unique_ids from raw_leads;
select count(*) from raw_leads where lead_id ilike 'WNTEST%' or city = 'Test';
-- Found: 9,000 extra rows; 500 test leads (all junk).

-- L4. Same person enquiring again: gap between leads with the same phone
with x as (
  select phone_hash, wn_ts(created_at) as t,
         wn_ts(created_at) - lag(wn_ts(created_at)) over (partition by phone_hash order by wn_ts(created_at)) as gap
  from (select distinct on (lead_id) * from raw_leads) d
)
select gap, count(*) from x where gap is not null group by 1 order by 2 desc limit 10;
-- Found: 6,000 second leads exactly 17 minutes after the first (lead_ids
-- WN95…): the form was submitted twice. Only ~7 people came back later.
-- The 500 gaps of 00:00 are the test leads: each one copies a real
-- lead's phone and time, so they must be removed before this check.

-- L5. Labels that should be one value
select platform, count(*) from raw_leads group by 1 order by 2 desc;
select lead_destination, count(*) from raw_leads group by 1 order by 2 desc;
select stage, count(*) from raw_leads group by 1 order by 2 desc;
select city, count(*) from raw_leads group by 1 order by 2 desc;
-- Found: FB/Facebook/meta = Meta; UAE = Dubai; Srinagar = Kashmir;
-- "Europe Tours"/EUROPE = Europe; "Indonesia - Bali"/"Bali " = Bali;
-- CONNECTED/"not reachable" etc.; Bombay/BLR/Madras/Calcutta/Gurgaon…

-- L6. Lost UTMs on paid leads
select platform,
       count(*) filter (where coalesce(utm_campaign, '') = '')       as blank_campaign,
       count(*) filter (where utm_campaign = '(not set)')            as not_set
from raw_leads group by 1 order by 1;
-- Found: ~8,800 Meta/Google leads cannot be tied to a campaign.

-- L7. UTM campaigns that do not exist in the spend file
select distinct l.utm_campaign
from raw_leads l
where coalesce(l.utm_campaign, '') not in ('', '(not set)')
  and l.utm_campaign not in (select trim(campaign) from raw_ad_spend);
-- Found: META_bali_static_offer_v2 (from 10 Aug). Same ad set as
-- META_bali_static_offer, so it is the same campaign renamed.

-- L8. CRM vs platform leads by day (look for days the CRM lost leads)
with crm as (
  select wn_ts(created_at)::date as day, count(distinct lead_id) as crm_leads
  from raw_leads where lower(platform) in ('meta', 'fb', 'facebook') group by 1
), plat as (
  select wn_ts(date)::date as day, sum(wn_num(platform_leads)) as meta_says
  from raw_ad_spend where campaign ilike 'META%' group by 1
)
select p.day, p.meta_says, coalesce(c.crm_leads, 0) as crm_leads
from plat p left join crm c using (day)
order by coalesce(c.crm_leads, 0) limit 10;
-- Found: 14–17 Aug: Meta reports ~2,200 leads, the CRM has zero.

-- =========================== bookings ================================

-- B1. Duplicates and bookings with no lead
select count(*) as rows, count(distinct booking_id) as unique_ids from raw_bookings;
select count(*) from raw_bookings b
where not exists (select 1 from raw_leads l where l.lead_id = b.lead_id);
-- Found: 150 duplicate rows; 40 bookings whose lead is not in the CRM.

-- B2. Booking before the lead existed
select b.booking_id, b.booking_datetime, min(l.created_at) as lead_created
from raw_bookings b join raw_leads l using (lead_id)
group by 1, 2 having wn_ts(b.booking_datetime) < min(wn_ts(l.created_at)) limit 20;
-- Found: 30 bookings, almost all dated 2025 (wrong year typed).

-- B3. Status and product mix, with margin
select status, product_type, count(*),
       sum(wn_num(margin_inr)) as margin,
       round(avg(wn_num(margin_inr) / nullif(wn_num(gross_revenue_inr), 0)), 3) as avg_margin_pct
from raw_bookings group by 1, 2 order by 1, 2;
-- Found: cancelled/refunded rows carry NEGATIVE margin (-₹2.5 cr);
-- flight_only earns 3% vs ~16% on packages.

-- B4. Gross revenue that cannot be right
select booking_id, destination, travellers, gross_revenue_inr, margin_inr,
       round(wn_num(margin_inr) / nullif(wn_num(gross_revenue_inr), 0), 4) as margin_pct
from raw_bookings
where product_type = 'package' and status = 'confirmed'
order by margin_pct limit 10;
-- Found: 5 packages with gross of ₹54 lakh to ₹3 cr and margin under 1%
-- (extra digits typed into gross). Margin is normal, so it is kept.

-- B5. Booking lag (why recent months look weak)
select percentile_cont(array[0.5, 0.9, 0.95]) within group (
         order by extract(epoch from wn_ts(b.booking_datetime) - wn_ts(l.created_at)) / 86400)
from raw_bookings b join (select distinct on (lead_id) * from raw_leads) l using (lead_id)
where b.status = 'confirmed' and wn_ts(b.booking_datetime) >= wn_ts(l.created_at);
-- Found: median ~20 days, 95% within ~66 days (Europe/Japan/Maldives
-- longer). So October is ~89% complete and November only ~47%.
