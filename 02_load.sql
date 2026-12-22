-- =====================================================================
-- WanderNest pipeline · 02_load.sql   (run with psql, NOT the SQL Editor)
--
-- \copy reads the CSV from YOUR computer and streams it to Supabase.
-- The 360k-row leads file loads in well under a minute this way.
--
-- 1. cd into the folder that holds the three CSVs
-- 2. psql "postgresql://postgres.<PROJECT-REF>:<PASSWORD>@<POOLER-HOST>:5432/postgres?sslmode=require" -f 02_load.sql
--    (copy the "Session pooler" connection string from Supabase → Connect)
--
-- Re-running it appends the files again. To start fresh first run:
--   truncate raw_ad_spend, raw_leads, raw_bookings restart identity;
-- =====================================================================
\set ON_ERROR_STOP on
\timing on

\copy public.raw_ad_spend (date, platform, campaign, ad_set, spend, impressions, clicks, platform_leads, currency) from 'ad_spend_daily.csv' with (format csv, header true, encoding 'UTF8')

\copy public.raw_leads (lead_id, created_at, platform, utm_campaign, utm_adset, lead_destination, city, age_band, device, stage, phone_hash) from 'leads.csv' with (format csv, header true, encoding 'UTF8')

\copy public.raw_bookings (booking_id, lead_id, booking_datetime, destination, travellers, gross_revenue_inr, margin_inr, status, product_type) from 'bookings.csv' with (format csv, header true, encoding 'UTF8')

analyze public.raw_ad_spend;
analyze public.raw_leads;
analyze public.raw_bookings;

select 'raw_ad_spend' as table_name, count(*) as rows from public.raw_ad_spend
union all select 'raw_leads',    count(*) from public.raw_leads
union all select 'raw_bookings', count(*) from public.raw_bookings;
