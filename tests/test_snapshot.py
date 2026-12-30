import gzip
import json

import pytest

from src import snapshot_shortages as ss


class FakeResponse:
    def __init__(self, status=200, payload=None):
        self.status_code = status
        self._payload = payload or {}

    def json(self):
        return self._payload

    def raise_for_status(self):
        raise RuntimeError(f"HTTP {self.status_code}")


class FakeSession:
    """Serves `total` fake records, with optional scripted failures first."""

    def __init__(self, total, failures=()):
        self.total = total
        self.failures = list(failures)
        self.calls = []

    def get(self, url, params=None, timeout=None):
        self.calls.append(dict(params))
        if self.failures:
            return FakeResponse(self.failures.pop(0))
        skip, limit = params["skip"], params["limit"]
        rows = [{"package_ndc": f"0000-{i}"} for i in range(skip, min(skip + limit, self.total))]
        return FakeResponse(200, {"meta": {"last_updated": "2026-12-21", "results": {"total": self.total}}, "results": rows})


def no_sleep(_):
    pass


def test_paginates_and_saves(tmp_path):
    session = FakeSession(total=2300)
    path = ss.run(out_dir=tmp_path, session=session, sleep=no_sleep)
    assert [c["skip"] for c in session.calls] == [0, 1000, 2000]
    data = json.load(gzip.open(path, "rt", encoding="utf-8"))
    assert data["total"] == 2300 and len(data["results"]) == 2300
    assert data["api_last_updated"] == "2026-12-21"


def test_second_run_same_day_is_skipped(tmp_path):
    ss.run(out_dir=tmp_path, session=FakeSession(5), sleep=no_sleep)
    session = FakeSession(5)
    assert ss.run(out_dir=tmp_path, session=session, sleep=no_sleep) is None
    assert session.calls == []  # no API calls made


def test_retries_on_429_and_500(tmp_path):
    session = FakeSession(5, failures=[429, 500])
    path = ss.run(out_dir=tmp_path, session=session, sleep=no_sleep)
    assert path.exists() and len(session.calls) == 3


def test_gives_up_after_max_retries(tmp_path):
    session = FakeSession(5, failures=[500] * 10)
    with pytest.raises(RuntimeError):
        ss.run(out_dir=tmp_path, session=session, sleep=no_sleep)
    assert list(tmp_path.glob("*")) == []  # nothing half-written


def test_empty_result_is_not_saved(tmp_path):
    with pytest.raises(ValueError):
        ss.run(out_dir=tmp_path, session=FakeSession(0), sleep=no_sleep)
    assert list(tmp_path.glob("*.json.gz")) == []
