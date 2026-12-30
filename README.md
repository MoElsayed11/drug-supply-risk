# Drug Supply Risk Intelligence

DataPath internship project: an early-warning view of drug supply risk built from
the official openFDA **Drug Shortages** and **Drug Enforcement (recalls)** data.

> Not for medical or clinical decisions. Data comes from openFDA and may be incomplete.

## Team
| Role | Owns |
|---|---|
| Data Engineer | ingestion, cleaning, PostgreSQL warehouse, pipeline |
| Data Analyst 1 | top drugs / companies, recall-to-shortage overlap |
| Data Analyst 2 | shortage duration, therapeutic categories, Power BI dashboard |
| Data Scientist | risk score, anomaly detection, continuation-risk model |

## Data flow
```
openFDA API / bulk files
   -> data/raw/        (untouched JSON, never edited)
   -> data/clean/      (Parquet, cleaned + flattened)
   -> PostgreSQL       (star schema: fact_shortages_snapshots, fact_recalls,
                        dim_drug, dim_company, dim_date, link table)
   -> Power BI
```

## Repo layout
```
src/        pipeline code
tests/      pytest tests
data/raw/snapshots/   daily shortage snapshots (.json.gz, committed)
data/raw/bulk/        bulk openFDA downloads (not committed)
data/clean/           Parquet files (not committed)
docs/       schema + data quality notes
logs/       pipeline logs (not committed)
```

## Setup
```bash
python -m venv .venv
source .venv/bin/activate        # Windows: .venv\Scripts\activate
pip install -r requirements.txt
cp .env.example .env             # then put your free openFDA key in .env
```
Get a free key: https://open.fda.gov/apis/authentication/ (never commit `.env`).

## Daily shortage snapshot
```bash
python -m src.snapshot_shortages            # saves data/raw/snapshots/shortages_YYYY-MM-DD.json.gz
python -m src.snapshot_shortages --force    # overwrite today's file
```
- Safe to run more than once a day (skips if today's file exists).
- Retries on rate limits (429), server errors, and network errors.
- Refuses to save empty or incomplete results. Exit code 1 on failure.

Schedule on one machine:
- Linux / macOS (cron): `0 6 * * * cd /path/to/drug-supply-risk && .venv/bin/python -m src.snapshot_shortages`
- Windows: Task Scheduler, action `.venv\Scripts\python.exe -m src.snapshot_shortages`, start in the repo folder.

## Tests
```bash
python -m pytest -q
```

## Data notes (from first inspection)
- Shortages: ~1,600 records (package-level), ~235 drug names, ~127 companies.
  Only a current snapshot, so history is built from daily snapshots.
- Recalls: ~18,000 records since 2012. `openfda.*` fields are missing in ~82%,
  so linking to shortages needs NDC / name / company matching with a confidence level.
- Bulk downloads: https://open.fda.gov/data/downloads/ (rate limited, download once).
