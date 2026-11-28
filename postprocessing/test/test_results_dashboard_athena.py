# ComStock™, Copyright (c) 2025 Alliance for Sustainable Energy, LLC. All rights reserved.
# See top level LICENSE.txt file for license terms.
"""Pure-Python checks of the Athena adapter's helpers. No Athena."""

from comstockpostproc.results_dashboard import athena


def test_upgrade_literal_is_typed_to_the_column():
    assert athena.upgrade_literal(0, "bigint") == "0"
    assert athena.upgrade_literal(0, "integer") == "0"
    assert athena.upgrade_literal(0, "varchar") == "'0'"
    assert athena.upgrade_literal(0, "string") == "'0'"
    assert athena.upgrade_literal(0, None) == "0"


def test_invalidate_cache_drops_only_entries_that_read_the_run(tmp_path, monkeypatch):
    monkeypatch.setattr(athena, "CACHE_DIR", tmp_path)
    (tmp_path / "a.sql").write_text("SELECT 1 FROM myrun_md_agg_national_by_state_parquet", encoding="utf-8")
    (tmp_path / "a.parquet").write_bytes(b"x")
    (tmp_path / "b.sql").write_text("SELECT 1 FROM other_md_agg_national_by_state_parquet", encoding="utf-8")
    (tmp_path / "b.parquet").write_bytes(b"x")
    (tmp_path / "legacy.parquet").write_bytes(b"x")       # no sidecar: left alone
    assert athena.invalidate_cache("myrun") == 1
    assert not (tmp_path / "a.parquet").exists() and not (tmp_path / "a.sql").exists()
    assert (tmp_path / "b.parquet").exists() and (tmp_path / "legacy.parquet").exists()


def test_invalidate_cache_without_a_cache_dir_is_a_noop(tmp_path, monkeypatch):
    monkeypatch.setattr(athena, "CACHE_DIR", tmp_path / "absent")
    assert athena.invalidate_cache("myrun") == 0


class _FakeClient:
    """Stands in for BuildStockQuery: answers after a delay, counts calls, and
    records how many queries were in flight at once."""

    def __init__(self, delay=0.05, fail=()):
        import threading
        self.delay, self.fail, self.calls = delay, set(fail), []
        self.lock, self.active, self.max_active = threading.Lock(), 0, 0

    def execute(self, sql):
        import time
        import pandas as pd
        with self.lock:
            self.calls.append(sql)
            self.active += 1
            self.max_active = max(self.max_active, self.active)
        try:
            time.sleep(self.delay)
            if sql in self.fail:
                raise RuntimeError("athena said no")
            return pd.DataFrame({"sql": [sql]})
        finally:
            with self.lock:
                self.active -= 1


def _fake(monkeypatch, tmp_path, **kw):
    client = _FakeClient(**kw)
    monkeypatch.setattr(athena, "CACHE_DIR", tmp_path)
    monkeypatch.setattr(athena, "_client", lambda: client)
    monkeypatch.setattr(athena, "_PREFETCHED", {})
    return client


def test_prefetch_runs_queries_concurrently_and_query_reads_them_once(tmp_path, monkeypatch):
    client = _fake(monkeypatch, tmp_path)
    sqls = [f"SELECT {i}" for i in range(12)]
    assert athena.prefetch([(s, f"q{i}") for i, s in enumerate(sqls)], no_cache=True, workers=4) == 12
    assert client.max_active == 4
    # Every answer comes from the prefetch, in the caller's order, without a second Athena call
    assert [athena.query(s, no_cache=True)["sql"].iloc[0] for s in sqls] == sqls
    assert len(client.calls) == 12
    # The held answers are handed out once; a later no_cache query asks Athena again
    athena.query(sqls[0], no_cache=True)
    assert len(client.calls) == 13


def test_prefetch_skips_cached_and_duplicate_queries(tmp_path, monkeypatch):
    client = _fake(monkeypatch, tmp_path)
    athena.query("SELECT 1")                       # now on disk
    assert athena.prefetch([("SELECT 1", "a"), ("SELECT 2", "b"), ("SELECT 2", "b"),
                            ("SELECT 3", "c")], workers=4) == 2
    assert sorted(client.calls) == ["SELECT 1", "SELECT 2", "SELECT 3"]


def test_prefetch_with_one_worker_leaves_the_queries_to_query(tmp_path, monkeypatch):
    client = _fake(monkeypatch, tmp_path)
    assert athena.prefetch([("SELECT 1", "a"), ("SELECT 2", "b")], workers=1) == 0
    assert client.calls == []
    monkeypatch.setenv("RESULTS_DASHBOARD_ATHENA_WORKERS", "1")
    assert athena.prefetch([("SELECT 1", "a"), ("SELECT 2", "b")]) == 0
    assert client.calls == []


def test_a_failed_prefetch_raises_where_the_query_is_asked_for(tmp_path, monkeypatch):
    import pytest
    client = _fake(monkeypatch, tmp_path, fail={"SELECT bad"})
    assert athena.prefetch([("SELECT ok", "a"), ("SELECT bad", "b")], workers=2) == 1
    assert athena.query("SELECT ok")["sql"].iloc[0] == "SELECT ok"
    with pytest.raises(RuntimeError, match="athena said no"):
        athena.query("SELECT bad")
    assert client.calls.count("SELECT bad") == 2


def test_query_workers_reads_the_environment(monkeypatch):
    monkeypatch.delenv("RESULTS_DASHBOARD_ATHENA_WORKERS", raising=False)
    assert athena.query_workers() == athena.DEFAULT_WORKERS
    monkeypatch.setenv("RESULTS_DASHBOARD_ATHENA_WORKERS", "3")
    assert athena.query_workers() == 3
    monkeypatch.setenv("RESULTS_DASHBOARD_ATHENA_WORKERS", "many")
    assert athena.query_workers() == athena.DEFAULT_WORKERS


def test_cache_key_keeps_the_case_of_sql_literals():
    same = athena._cache_path("SELECT 1 FROM t WHERE state = 'CO'")
    assert same == athena._cache_path("  SELECT 1 FROM t WHERE state = 'CO'  ")   # whitespace only
    assert same != athena._cache_path("SELECT 1 FROM t WHERE state = 'co'")         # a different predicate


def test_fetch_measure_hourly_reads_the_planned_queries_by_label(monkeypatch):
    import pandas as pd
    from comstockpostproc.results_dashboard import measures
    ups = ["1", "2"]
    plan = {"sqft": ("SQL sqft", "measure ts sqft MN"), "ts": ("SQL ts", "measure ts MN"),
            "base": {u: (f"SQL base {u}", f"measure ts base {u} MN") for u in ups},
            "base_sqft": {u: (f"SQL base sqft {u}", f"measure ts base sqft {u} MN") for u in ups}}
    monkeypatch.setattr(measures, "_hourly_plan", lambda *a, **k: plan)
    prefetched, asked = [], []
    monkeypatch.setattr(athena, "prefetch", lambda items, no_cache=False: prefetched.extend(items))
    hours = pd.date_range("2018-01-01", periods=2, freq="h")

    def query(sql, no_cache=False, label=""):
        assert isinstance(no_cache, bool)
        asked.append(label)
        if "sqft" in sql and "base" in sql:
            return pd.DataFrame({"sqft_weighted": [5.0]})
        if "sqft" in sql:
            return pd.DataFrame({"upgrade": ["0", "1", "2"], "sqft_weighted": [9.0, 3.0, 4.0]})
        if "base" in sql:
            return pd.DataFrame({"upgrade": [f"base_{sql[-1]}"] * 2, "hour_ts": hours,
                                 "elec_kwh": [1.0, 2.0]})
        return pd.DataFrame({"upgrade": ["0"] * 2 + ["1"] * 2 + ["2"] * 2,
                             "hour_ts": list(hours) * 3, "elec_kwh": [1.0] * 6})
    monkeypatch.setattr(athena, "query", query)
    out = measures.fetch_measure_hourly("ts", "md", {"label": "MN"}, ups, no_cache=True)
    # The slow all-measures query is prefetched first; every planned query is read by its label
    assert prefetched[0] == plan["ts"] and len(prefetched) == 2 + 2 * len(ups)
    assert sorted(asked) == sorted(label for _, label in prefetched)
    assert sorted(out["upgrade"].unique()) == ["0", "1", "2", "base_1", "base_2"]
    assert (out.loc[out["upgrade"] == "base_1", "sqft_weighted"] == 5.0).all()

