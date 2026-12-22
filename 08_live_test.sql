-- =====================================================================
-- WanderNest pipeline · 08_live_test.sql
-- Rehearse the moment the reviewers edit your data during the call.
-- Run each step in the Supabase SQL Editor (or make the same edits by
-- hand in the Table Editor), wait ~30-60 seconds or run
--   select public.refresh_dashboard_if_changed();
-- then click "Refresh data" in Looker Studio.
-- =====================================================================

-- 0. Note the numbers before you start
select sum(spend_inr) as spend, sum(leads) as leads, sum(bookings) as bookings,
       sum(margin_inr) as margin
from mart_funnel where campaign = 'GGL_japan_search' and month = '2026-11-01';

-- 1. EDIT a spend row: double one day of Japan search spend.
--    It is a USD row, so the dashboard should rise by spend × FX rate.
update raw_ad_spend
set spend = (wn_num(spend) * 2)::text
where row_id = (select row_id from clean_ad_spend
                where campaign = 'GGL_japan_search' and spend_date = '2026-11-15'
                  and exclude_reason is null limit 1);

-- 2. ADD a messy new lead, written the way the CRM exports them:
--    UTC time, "FB" platform, trailing space in destination, city "Bombay".
insert into raw_leads (lead_id, created_at, platform, utm_campaign, utm_adset,
                       lead_destination, city, age_band, device, stage, phone_hash)
values ('WN9999001', '2026-11-20T18:45:00Z', 'FB', 'META_japan_tof_video',
        'japan_broad_25-44', 'japan ', 'Bombay', '25-34', 'mobile', 'QUOTED', 'livetest0001');

-- 3. ADD a booking for that lead, with a rupee-formatted margin.
insert into raw_bookings (booking_id, lead_id, booking_datetime, destination, travellers,
                          gross_revenue_inr, margin_inr, status, product_type)
values ('BK9999001', 'WN9999001', '25/11/2026 10:30 AM', 'Japan', '2',
        '310000', '₹52,000', 'confirmed', 'package');

-- 4. Force the refresh now instead of waiting for the 30-second job
select public.refresh_dashboard_if_changed();

-- 5. Check: the new lead is clean (IST time, Meta, Japan, Mumbai, quoted)…
select lead_id, created_at_ist, platform, utm_campaign, lead_destination, city, stage
from clean_leads where lead_id = 'WN9999001';
-- …the booking carries ₹52,000 margin…
select booking_id, booking_ts, margin_inr, lag_days from clean_bookings where booking_id = 'BK9999001';
-- …and the mart moved
select campaign, month, sum(spend_inr) as spend, sum(leads) as leads,
       sum(bookings) as bookings, sum(margin_inr) as margin
from mart_funnel
where campaign in ('GGL_japan_search', 'META_japan_tof_video') and month = '2026-11-01'
group by 1, 2;

-- 6. ADD a duplicate of an existing spend row: data_log issue 1 goes up by
--    one and the mart does NOT double count it.
insert into raw_ad_spend (date, platform, campaign, ad_set, spend, impressions, clicks, platform_leads, currency)
select date, platform, campaign, ad_set, spend, impressions, clicks, platform_leads, currency
from raw_ad_spend where row_id = 1;
select public.refresh_dashboard_if_changed();
select issue_no, issue, rows_affected from data_log where issue_no = 1;

-- 7. UNDO everything after rehearsing
delete from raw_bookings where booking_id = 'BK9999001';
delete from raw_leads    where lead_id    = 'WN9999001';
delete from raw_ad_spend where row_id = (select max(row_id) from raw_ad_spend);
update raw_ad_spend
set spend = (wn_num(spend) / 2)::text
where row_id = (select row_id from clean_ad_spend
                where campaign = 'GGL_japan_search' and spend_date = '2026-11-15'
                  and exclude_reason is null limit 1);
select public.refresh_dashboard_if_changed();
