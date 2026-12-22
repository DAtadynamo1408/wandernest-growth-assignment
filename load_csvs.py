"""
WanderNest · load_csvs.py
Loads the three CSVs into Supabase without installing psql.
Same result as 02_load.sql.

    pip install "psycopg[binary]"
    python load_csvs.py "postgresql://postgres.<PROJECT-REF>:<PASSWORD>@<POOLER-HOST>:5432/postgres?sslmode=require" ./data

Copy the connection string from Supabase → Connect → "Session pooler".
Run 01_setup.sql first. Re-running appends again; to start fresh run
    truncate raw_ad_spend, raw_leads, raw_bookings restart identity;
"""
import sys
import time
from pathlib import Path

import psycopg

FILES = {
    "ad_spend_daily.csv": ("raw_ad_spend",
        "date, platform, campaign, ad_set, spend, impressions, clicks, platform_leads, currency"),
    "leads.csv": ("raw_leads",
        "lead_id, created_at, platform, utm_campaign, utm_adset, lead_destination, city, age_band, device, stage, phone_hash"),
    "bookings.csv": ("raw_bookings",
        "booking_id, lead_id, booking_datetime, destination, travellers, gross_revenue_inr, margin_inr, status, product_type"),
}


def main(conn_str: str, folder: str) -> None:
    folder_path = Path(folder)
    with psycopg.connect(conn_str) as conn:
        for file_name, (table, columns) in FILES.items():
            path = folder_path / file_name
            start = time.time()
            with conn.cursor() as cur, open(path, "rb") as f:
                sql = f"copy public.{table} ({columns}) from stdin with (format csv, header true, encoding 'UTF8')"
                with cur.copy(sql) as copy:
                    while chunk := f.read(1 << 20):
                        copy.write(chunk)
                cur.execute(f"analyze public.{table}")
                cur.execute(f"select count(*) from public.{table}")
                rows = cur.fetchone()[0]
            conn.commit()
            print(f"{table:14s} {rows:>8,} rows  ({time.time() - start:.1f}s)")
        # If the pipeline is already built (06_automation.sql ran), rebuild now.
        # Otherwise nothing to do yet: run 04 → 07 next.
        with conn.cursor() as cur:
            cur.execute("select to_regprocedure('public.refresh_dashboard(boolean)') is not null")
            if cur.fetchone()[0]:
                cur.execute("select public.refresh_dashboard()")
                print(cur.fetchone()[0])
        conn.commit()


if __name__ == "__main__":
    if len(sys.argv) != 3:
        sys.exit(__doc__)
    main(sys.argv[1], sys.argv[2])
