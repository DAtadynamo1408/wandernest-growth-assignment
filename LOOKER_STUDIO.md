# Looker Studio: connect, build and test the dashboard

## 1. Connect to Supabase (once per table)

1. In Supabase, click **Connect**. Under **Session pooler**, note the **host** (looks like `aws-0-ap-south-1.pooler.supabase.com`), the **port** (5432) and your **project ref** (the code in `postgres.<project-ref>`).
2. In Looker Studio: **Create → Data source → PostgreSQL**. Choose **Basic** and enter:
   - Host name: the session pooler host
   - Port: `5432`
   - Database: `postgres`
   - Username: `looker_reader.<project-ref>` (the read-only login from `07_security.sql`; the pooler needs `.project-ref` after the role name)
   - Password: the one you set in `07_security.sql`
   - Tick **Enable SSL**. If Looker asks for a server certificate, download it in Supabase under **Project settings → Database → SSL configuration** and upload it.
3. Click **Authenticate**, pick the table and click **Connect**. Do this four times, creating four data sources:

| Data source | Table | Used for |
|---|---|---|
| Funnel | `mart_funnel` | Almost every chart |
| Watch list | `watch_list` | Monday-morning table |
| Data log | `data_log` | Data quality page |
| Status | `dashboard_status` | "Data refreshed at…" and the incomplete-months banner |

Why the session pooler: Supabase's direct connection is IPv6 only on the free plan, and Looker Studio connects over IPv4. If you have turned on **Network restrictions** in Supabase, allow Looker's range `142.251.74.0/23`. It is off by default.

**Freshness:** in each data source, click **Data freshness** and set it to **every 1 minute** (the default is 12 hours). In **File → Report settings**, turn on **Viewer data refresh** so reviewers can refresh too. Looker Studio enforces a one-minute cooldown between manual refreshes.

## 2. Fix field types (Funnel data source)

- `date`, `week`, `month`: type **Date**
- `spend_inr`, `margin_inr`, `package_margin_inr`, `gmv_inr`, `cancelled_margin_inr`: **Currency (INR)**
- `booking_completeness`: **Percent**
- Every count column (leads, bookings…): Number, aggregation **Sum**

## 3. Calculated fields (Funnel data source → Add a field)

Always divide **sums**, never average ratios, so every number stays right under any filter.

| Field | Formula | Why |
|---|---|---|
| CTR | `SUM(clicks) / SUM(impressions)` | Does the ad catch attention? |
| CPL | `SUM(spend_inr) / SUM(leads)` | Cost per CRM lead (the CRM is the source of truth) |
| Lead → booking % | `SUM(bookings) / SUM(leads)` | Lead quality |
| Cost per booking | `SUM(spend_inr) / SUM(bookings)` | |
| **ROAS on margin** | `SUM(margin_inr) / SUM(spend_inr)` | The main success measure. Below 1 loses money |
| *Own metric 1:* **Margin per lead** | `SUM(margin_inr) / SUM(leads)` | What a lead is really worth. Compare it with CPL: if CPL is higher than margin per lead, stop buying those leads |
| *Own metric 2:* **Connect rate** | `SUM(connected) / SUM(leads)` | Lead quality you can see within days, while bookings take weeks. An early warning for recent months |
| Junk rate | `SUM(junk_leads) / SUM(leads)` | Flags low-intent formats (the instant form is about 14% junk) |
| Quote rate | `SUM(quoted) / SUM(leads)` | Funnel step |
| CRM capture gap | `1 - SUM(leads) / SUM(platform_leads)` | Leads the platform claims that never reached the CRM |
| Cancellation loss | `SUM(cancelled_margin_inr)` | Shown separately from margin |
| Month status | `CASE WHEN is_month_complete THEN "Complete" ELSE "Bookings still arriving" END` | Label for charts |

## 4. Page layout (a manager should get it in 30 seconds)

**Header on every page.** A scorecard from *Status* → `data_warning` with a yellow background, set to **Display on all pages**. Next to it, a small text scorecard → `data_refreshed_at`.

**Controls on every page:** a date range control (`date`), plus dropdowns for `platform`, `destination` and `campaign_type`.

### Page 1: Overview
- Scorecards with comparison to the previous period: Spend, Leads, Bookings, Margin, **ROAS on margin**, CPL, Margin per lead.
- Funnel chart (or a bar chart going down): impressions → clicks → leads → connected → quoted → bookings.
- Time series by `week`: Spend (bars) against ROAS on margin (line, right axis). Add `Month status` as a breakdown or a reference line, so the drop in Oct and Nov reads as "not complete yet".
- Bar chart: ROAS on margin by `destination`, sorted ascending, with a reference line at 1.0.

### Page 2: Campaigns and ad sets
- Table with heatmap: `campaign_type`, `campaign`, `ad_set` | Spend, Leads, CPL, Lead→booking %, Cost per booking, Margin, **ROAS on margin**, Margin per lead, Connect rate.
- **Conditional formatting** on ROAS on margin: red when below 1, amber from 1 to 2, green from 2 up. On CPL versus Margin per lead, a red rule when CPL is greater than Margin per lead.
- Pivot table: `platform` × `month` → ROAS on margin, so seasonality is visible.

### Page 3: Monday watch list
- Table from *Watch list*: `priority`, `alert`, `campaign`, `ad_set`, `spend_total`, `roas_margin`, `ctr_change`, `cpl_change`, `spend_l4w`. Sort by `priority`, then `roas_margin` ascending. Add a filter `priority <= 2` and colour priority 1 red and 2 amber.
- Note: ROAS here uses complete months only, and the CTR and CPL trends compare the last 4 weeks with the 4 weeks before.

### Page 4: Data quality
- Table from *Data log*: `issue_no`, `file`, `issue`, `how_found`, `rows_affected`, `inr_affected`, `inr_basis`, `fix`.
- Scorecards: CRM capture gap; leads with no UTM (filter `campaign` contains "(no UTM)", Sum of leads).
- Table: `month`, booking completeness, with a text note explaining that recent months are incomplete.

## 5. The live test, step by step
1. A reviewer edits a row in Supabase's **Table Editor**, for example `raw_ad_spend.spend`.
2. Within about 30–60 seconds, pg_cron rebuilds the affected tables. `data_refreshed_at` will show a time after the edit.
3. In Looker Studio, click **⋮ → Refresh data** (as an editor), or right-click a chart → **Refresh data** (as a viewer). The numbers change.

If anyone is in a hurry, run `select public.refresh_dashboard_if_changed();` in the SQL Editor and refresh right away.

### Troubleshooting
- **"Can't connect":** check you used the session pooler host and the username with `.project-ref`. Try with SSL on, then upload the certificate.
- **Numbers don't change after an edit:** look at `pipeline_status` in Supabase. If `dirty_*` stays true, check **Integrations → Cron → Jobs → History** for errors. Remember Looker's one-minute refresh cooldown.
- **A chart is slow:** it is probably reading `clean_leads` (360k rows). Point charts at `mart_funnel` instead.
