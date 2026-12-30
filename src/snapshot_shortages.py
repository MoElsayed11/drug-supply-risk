"""Take a daily snapshot of the openFDA Drug Shortages endpoint.

Saves the full, unmodified API response to
data/raw/snapshots/shortages_YYYY-MM-DD.json.gz

Run:      python -m src.snapshot_shortages
Re-run:   python -m src.snapshot_shortages --force   (overwrite today's file)

Exit code is 0 on success and 1 on failure, so cron / CI can alert on it.
"""
import argparse
import gzip
import json
import logging
import os
import sys
import time
from datetime import datetime, timezone
from pathlib import Path

import requests

BASE_URL = "https://api.fda.gov/drug/shortages.json"
PAGE_SIZE = 1000          # openFDA maximum per request
MAX_SKIP = 25000          # openFDA maximum skip value
MAX_RETRIES = 5
TIMEOUT = 30

ROOT = Path(__file__).resolve().parents[1]
DEFAULT_OUT_DIR = ROOT / "data" / "raw" / "snapshots"
LOG_FILE = ROOT / "logs" / "pipeline.log"

log = logging.getLogger("snapshot_shortages")


def load_env(path: Path = ROOT / ".env") -> None:
    """Tiny .env loader (no extra dependency). Existing env vars win."""
    if not path.exists():
        return
    for line in path.read_text(encoding="utf-8").splitlines():
        line = line.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        key, value = line.split("=", 1)
        os.environ.setdefault(key.strip(), value.strip().strip('"').strip("'"))


def fetch_page(session, skip: int, api_key: str | None, sleep=time.sleep) -> dict:
    """Fetch one page with retries. Returns the parsed JSON (empty result on 404)."""
    params = {"limit": PAGE_SIZE, "skip": skip}
    if api_key:
        params["api_key"] = api_key

    for attempt in range(1, MAX_RETRIES + 1):
        try:
            resp = session.get(BASE_URL, params=params, timeout=TIMEOUT)
        except (requests.ConnectionError, requests.Timeout) as exc:
            wait = 2 ** attempt
            log.warning("Network error (%s), retry %d/%d in %ds", exc, attempt, MAX_RETRIES, wait)
            sleep(wait)
            continue

        if resp.status_code == 200:
            return resp.json()
        if resp.status_code == 404:  # openFDA uses 404 for "no results"
            return {"meta": {"results": {"total": 0}}, "results": []}
        if resp.status_code == 429:
            wait = 60 * attempt
            log.warning("Rate limited (429), retry %d/%d in %ds", attempt, MAX_RETRIES, wait)
            sleep(wait)
            continue
        if resp.status_code >= 500:
            wait = 2 ** attempt
            log.warning("Server error %d, retry %d/%d in %ds", resp.status_code, attempt, MAX_RETRIES, wait)
            sleep(wait)
            continue
        resp.raise_for_status()  # other 4xx: do not retry

    raise RuntimeError(f"Failed to fetch skip={skip} after {MAX_RETRIES} attempts")


def fetch_all(session, api_key: str | None, sleep=time.sleep) -> tuple[list, dict]:
    """Page through the whole endpoint. Returns (records, last_meta)."""
    records, skip, meta = [], 0, {}
    while True:
        if skip > MAX_SKIP:
            raise RuntimeError("Reached openFDA skip limit; split the query by date instead")
        page = fetch_page(session, skip, api_key, sleep)
        meta = page.get("meta", {})
        batch = page.get("results", [])
        records.extend(batch)
        total = meta.get("results", {}).get("total", 0)
        log.info("Fetched %d/%d records", len(records), total)
        if not batch or len(records) >= total:
            break
        skip += PAGE_SIZE
    return records, meta


def validate(records: list, meta: dict) -> None:
    total = meta.get("results", {}).get("total", 0)
    if not records:
        raise ValueError("Snapshot is empty; refusing to save")
    if len(records) != total:
        raise ValueError(f"Record count {len(records)} != API total {total}")


def save_snapshot(records: list, meta: dict, out_dir: Path, today: str, force: bool) -> Path | None:
    out_dir.mkdir(parents=True, exist_ok=True)
    path = out_dir / f"shortages_{today}.json.gz"
    if path.exists() and not force:
        log.info("Snapshot %s already exists; skipping (use --force to overwrite)", path.name)
        return None

    payload = {
        "snapshot_date": today,
        "fetched_at": datetime.now(timezone.utc).isoformat(),
        "api_last_updated": meta.get("last_updated"),
        "total": len(records),
        "results": records,
    }
    tmp = path.with_suffix(".tmp")
    with gzip.open(tmp, "wt", encoding="utf-8") as f:
        json.dump(payload, f, ensure_ascii=False)
    tmp.replace(path)  # atomic: no half-written files
    log.info("Saved %s (%d records, %.1f KB)", path.name, len(records), path.stat().st_size / 1024)
    return path


def run(out_dir: Path = DEFAULT_OUT_DIR, force: bool = False, session=None, sleep=time.sleep) -> Path | None:
    api_key = os.environ.get("OPENFDA_API_KEY") or None
    if not api_key:
        log.warning("OPENFDA_API_KEY not set: using the low unauthenticated rate limit")
    session = session or requests.Session()
    today = datetime.now(timezone.utc).strftime("%Y-%m-%d")

    if (out_dir / f"shortages_{today}.json.gz").exists() and not force:
        log.info("Snapshot for %s already exists; nothing to do", today)
        return None

    records, meta = fetch_all(session, api_key, sleep)
    validate(records, meta)
    return save_snapshot(records, meta, out_dir, today, force)


def setup_logging() -> None:
    LOG_FILE.parent.mkdir(parents=True, exist_ok=True)
    logging.basicConfig(
        level=logging.INFO,
        format="%(asctime)s %(levelname)s %(name)s: %(message)s",
        handlers=[logging.StreamHandler(), logging.FileHandler(LOG_FILE, encoding="utf-8")],
    )


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--force", action="store_true", help="overwrite today's snapshot")
    parser.add_argument("--out-dir", type=Path, default=DEFAULT_OUT_DIR)
    args = parser.parse_args()

    setup_logging()
    load_env()
    try:
        run(args.out_dir, args.force)
    except Exception:
        log.exception("Snapshot failed")
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
