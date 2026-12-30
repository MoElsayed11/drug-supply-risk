# Decisions log

| Date | Decision | Why |
|---|---|---|
| 2026-12-27 | Raw JSON -> Parquet -> PostgreSQL | small data, simple layers, Power BI connects to Postgres |
| 2026-12-27 | Daily shortage snapshots start immediately | shortages endpoint has no history; each missed day is lost |
| 2026-12-27 | Recalls: one backfill from bulk file, then incremental by report_date | recalls change slowly; avoids heavy daily pulls |
| 2026-12-27 | Scheduling: cron/Task Scheduler (or hosted Postgres if GitHub Actions) | Actions cannot reach a local Postgres |

## Open questions
- Which machine runs the daily job?
- Local or hosted PostgreSQL (Power BI access for analysts)?
- Label definition for continuation-risk model (agree with DS).
