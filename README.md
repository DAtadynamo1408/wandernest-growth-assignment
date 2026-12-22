# WanderNest: live cleaning pipeline and dashboard (Supabase + Looker Studio)

This folder takes the three messy CSVs to a live Looker Studio dashboard.
New or edited rows get cleaned automatically, and the dashboard updates
when you refresh it. Every script was run end to end on Postgres 16 with
your real files.

```
 CSV files ──load once──▶ RAW tables ──every 30 s, only if something changed──▶ CLEAN tables ──▶ MART tables ──▶ Looker Studio
 (your laptop)           (Supabase,              (cleaning rules in SQL)          clean_ad_spend    mart_funnel     (dashboard)
                          editable like a sheet)                                   clean_leads       watch_list
                                                                                   clean_bookings    data_log
                                                                                                     booking_maturity
```

## Why this setup and not Google Sheets

A Sheet slows to a crawl at 360,000 rows × 11 columns, and cleaning with
formulas makes it worse. Postgres handles this size easily. Supabase gives
you free Postgres plus a Table Editor that works like a spreadsheet, so
reviewers can still edit rows during the call. Looker Studio connects to
it directly.

## The files, in the order you run them

| # | File | Where you run it | What it does |
|---|------|------------------|--------------|
| 1 | `01_setup.sql` | Supabase SQL Editor | Raw tables (every column is text, so no value gets rejected), rule tables, and the parsers for messy numbers and dates |
| 2 | `02_load.sql` **or** `load_csvs.py` | Your terminal | Streams the CSVs into the raw tables (about 10 seconds) |
| 3 | `03_find_issues.sql` | SQL Editor, one query at a time | The detective work: one query per problem, with what it found as a comment. Use it to explain *how* you found each issue |
| 4 | `04_clean.sql` | SQL Editor | The cleaning rules, as three materialized views |
| 5 | `05_marts.sql` | SQL Editor | The tables the dashboard reads: funnel, watch list, data log, booking maturity |
| 6 | `06_automation.sql` | SQL Editor | Change tracking, the refresh function and the 30-second pg_cron job. Also runs the first full build |
| 7 | `07_security.sql` | SQL Editor | Closes Supabase's public API to this data and creates a read-only login for Looker Studio |
| 8 | `08_live_test.sql` | SQL Editor | Rehearses the live edit test, then undoes it |
| – | `LOOKER_STUDIO.md` | – | Connecting, calculated fields, page layout, alerts |
| – | `data_log_preview.csv`, `watch_list_preview.csv` | – | What those two tables contain right now, for your Issues & Fixes doc |

## Step by step

### Step 1. Create the Supabase project (5 min)
1. Sign up at supabase.com, then **New project**. Pick the region closest to India (Mumbai, `ap-south-1`) and set a database password **using only letters and numbers**, so you never have to escape it in a connection string. Save the password.
2. Open **SQL Editor → New query**, paste all of `01_setup.sql` and click **Run**.

### Step 2. Load the CSVs (5 min)
Supabase's own CSV import in the browser is limited to 100 MB and gets slow on large files. Stream the files from your laptop instead:

1. In Supabase, click **Connect** (top of the project page) and copy the **Session pooler** connection string. Use the session pooler: the direct connection is IPv6 only on the free plan, and many home networks and Looker Studio need IPv4.
2. Pick one way to load:
   - **psql** (installed with Postgres): `cd` into the folder with the CSVs, then
     `psql "<session pooler string>?sslmode=require" -f 02_load.sql`
   - **Python:** `pip install "psycopg[binary]"`, then
     `python load_csvs.py "<session pooler string>?sslmode=require" path/to/data`
3. Expected counts: raw_ad_spend 25,438, raw_leads 360,498, raw_bookings 14,122.

### Step 3. Find the problems (20 min, mostly reading)
Run the blocks in `03_find_issues.sql` one at a time. Each block has a comment saying what to look for and what it found. These queries are your evidence for "how did you find this?" in the call.

### Step 4. Build the clean layer, marts and automation (2 min)
Run `04_clean.sql`, then `05_marts.sql`, `06_automation.sql` and `07_security.sql`, in that order. Before you run 07, open it and change the `looker_reader` password (letters and digits only).

Re-running is safe. If you ever re-run 04 or 05, run 06 and 07 again after them.

### Step 5. Connect Looker Studio (30–45 min)
Follow `LOOKER_STUDIO.md`.

### Step 6. Rehearse the live test (10 min)
Run `08_live_test.sql` step by step and watch the numbers move. In the call, a reviewer edits a row in the Table Editor. Within about a minute the clean tables, the mart, the watch list and the data log all reflect it. Then you click **Refresh data** in Looker Studio. If you don't want to wait, run `select public.refresh_dashboard_if_changed();`.

### Step 7. Give the reviewers access
- **Dashboard:** Looker Studio, **Share**, then add their emails as viewers.
- **Data source with edit access:** Supabase **Organization settings → Team → Invite**, role **Developer** (full content access to the project, but no changes to settings). They edit the `raw_*` tables in the **Table Editor**.
- **Code:** zip this folder. After everything is built you can also add a dump: `pg_dump "<session pooler string>" --no-owner -n public > wandernest_dump.sql`.

## How the automation works (the "truly live" part)

1. **Raw tables are never cleaned in place.** They hold exactly what was exported or typed. Every column is text, so a reviewer can type `₹1,200` or `05/11/2026 3:15 PM` and nothing breaks.
2. **One column cleans itself the moment a row is saved.** `raw_leads.created_at_ist` is a generated column: Postgres parses the timestamp into IST on every insert or edit. You can watch this happen in the Table Editor.
3. **Each raw and rule table has a trigger** that sets a "changed" flag in `pipeline_status`, with one flag per source.
4. **pg_cron runs `refresh_dashboard_if_changed()` every 30 seconds.** If nothing changed it does nothing. If something changed it rebuilds only what depends on it. In local tests, an edit to ad spend or bookings rebuilt in about 4–8 seconds, and an edit to leads in about 13 seconds. Supabase's free tier will be slower, so expect roughly 10–30 seconds.
5. **Refreshes are concurrent,** so Looker Studio keeps reading the previous numbers while the new ones are built. It is never blocked.
6. **Looker Studio** shows `pipeline_status.last_refresh_finished`, so anyone can see how fresh the data is.

Why stored tables and not plain views? A plain view would re-clean 360k leads on every chart query, and a dashboard makes about 10 queries per load. On the free tier that is slow, and the query plans were unstable on joins this size. Stored results answer in milliseconds, and the refresh costs a few seconds, once.

**Golden rule: nothing is silently deleted.** Every raw row appears in its clean table. Rows that must not be counted have an `exclude_reason`, and repaired rows have `fix_*` flags. `data_log` counts both on every refresh, so the log updates itself too.

## The 32 data problems it handles

The live list, with row counts and ₹, is the `data_log` table (preview in `data_log_preview.csv`). In short:

**ad_spend_daily:** 518 duplicate rows from an export that ran twice (4–10 May). All Google spend from 1 Oct is billed in USD (1,586 rows; read as rupees, it would hide about ₹1.23 cr). About 1,000 spend values are written as text like `₹2,678.99`. Platform labels vary (`Facebook Ads`, `google`). 2,500 campaign names have trailing spaces, which break the join to leads. 25 rows have negative impressions. There are gaps: PMax starts 20 Sep, and META_kerala_retarget is paused 5–25 Jun.

**leads:** 500 test leads, each a copy of a real lead's phone and time. 9,000 rows repeat a lead_id. 6,000 repeat form submissions: same phone 17 minutes later, lead_ids starting `WN95`. 52k timestamps are in UTC (`…Z`) and 86k in `DD/MM/YYYY hh:mm AM`. Platform labels vary (`FB`, `Facebook`, `meta`, `Google Ads`). 8,635 paid leads lost their UTM. The UTM was renamed to `META_bali_static_offer_v2` from 10 Aug, but spend still uses the old name. Destination spellings vary (`UAE`, `Srinagar`, `Europe Tours`, `Indonesia - Bali`, `"Bali "`). City spellings vary (`Bombay`, `BLR`, `Madras`, `Calcutta`, `Gurgaon`). Cities and age bands are blank. Stage labels vary. The CRM recorded **zero Meta leads on 14–17 Aug** while Meta reported about 2,200.

**bookings:** 150 duplicate bookings. 40 bookings have no matching lead (₹8.2 lakh margin). 30 are dated before their lead, mostly typed as 2025. 5 have a gross revenue typo, for example ₹3 cr on a Maldives trip with ₹1 lakh margin. Cancelled and refunded bookings carry negative margin (−₹2.46 cr). Flight-only tickets earn 3% margin against about 16% on packages. 58 booked leads still show an old CRM stage. The most recent lead months are incomplete: October is about 89% complete and November about 47%.

### Decisions you should be ready to defend
- **Margin counts confirmed bookings only.** The negative margin on cancellations is shown separately, as `cancelled_margin_inr`.
- **"Bookings" means confirmed packages.** Flight-only tickets are counted separately, but their margin still counts in ROAS because it is real money.
- **Margin is credited to the day the lead came in,** not the day the trip was paid. That lines it up with the spend that bought the lead.
- **USD uses the monthly average rate** (Bank of England, in `ref_fx_rate`). Change the table and the next refresh uses the new rate.
- **A repeat within 24 hours is the same lead.** After 24 hours it is a returning person and counts as a new lead. The window is a setting in `ref_settings`.
- **Lost UTMs are kept** as `(no UTM) Meta` / `(no UTM) Google`, so platform totals stay right. They are not guessed into campaigns.
- **The Meta CRM outage is not filled in.** It is flagged, so you can say Meta's August CPL looks worse than it really was.
- **Incomplete months are labelled, not hidden.** `booking_completeness` comes from the actual booking-lag curve, and the watch list uses complete months only.

## What the data already shows (complete months, Jan–Sep, from mart_funnel)

| Campaign type | Spend | CPL | Lead→booking | ROAS on margin |
|---|---|---|---|---|
| Meta instant form (Thailand) | ₹2.9 L | ₹112 | 0% | **0.00** |
| Meta prospecting video | ₹2.48 cr | ₹329 | 1.4% | **0.98** |
| Meta static offer | ₹1.36 cr | ₹300 | 1.8% | 1.71 |
| Google search | ₹3.36 cr | ₹616 | 6.3% | 2.57 |
| Meta retargeting | ₹1.19 cr | ₹497 | 7.0% | 3.55 |
| Google brand search | ₹15 L | ₹306 | 18.7% | 14.0 (but these people were coming anyway) |

- The cheapest leads are the worst. The instant form has the lowest CPL and zero bookings. This is the brief's "don't judge on CPL" trap.
- By destination, Rajasthan (0.72), Thailand (0.90) and Kerala (0.97) lose money, while Europe (4.1) and Japan (3.8) earn the most per rupee.
- The watch list flags 21 ad sets with ROAS below 1, and one case of creative fatigue: `META_japan_static_offer / japan_broad_all`, where CTR fell 37% and CPL rose 34% in the last 4 weeks.

These come straight from the mart. Re-check them in your dashboard before you put them in the deck.

## What was and wasn't tested
- **Tested locally (Postgres 16 with your real CSVs):** every script from an empty database, both loaders, the refresh function, partial refreshes, the read-only login (it can read the marts and is refused on raw tables), and the full live-edit rehearsal (`08_live_test.sql`), which also checks that the totals return to the same values after undo.
- **Not tested here:** Supabase and Looker Studio themselves (no accounts were created), and the pg_cron schedule (pg_cron could not be installed in this environment). On Supabase, confirm the job runs under **Integrations → Cron → Jobs → History**.
