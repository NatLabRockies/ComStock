# ComStock™, Copyright (c) 2025 Alliance for Sustainable Energy, LLC. All rights reserved.
# See top level LICENSE.txt file for license terms.
"""Pure-Python checks of the results dashboard timeseries clock handling. No Athena.

Published-release tables store every building's timestamps in Eastern Standard
Time (ComStock FAQ); crawled run tables are on each model's own clock, and AMI
meters are in local standard time. These pin the SQL fragments that reconcile
them, and the rule for a region compared with meters: sum in EST, then move the
total to the meters' time zone.
"""

import pandas as pd

from comstockpostproc.results_dashboard import ami_shapes
from comstockpostproc.results_dashboard import timeseries as ts
from comstockpostproc.results_dashboard.measures import MEASURE_SEASONS

CRAWLED = {**ts.PUBLISHED, "bldg": "building_id", "time": "time", "state": "",
           "kind": "crawled", "tz": "local"}


def test_published_time_is_converted_from_est_by_state():
    expr = ts.time_expr(ts.PUBLISHED)
    assert expr.startswith("date_add('hour', CASE ")
    assert "IN ('CA', 'NV', 'OR', 'WA') THEN -3" in expr
    assert "IN ('AZ', 'CO', 'ID', 'MT', 'NM', 'UT', 'WY') THEN -2" in expr
    assert "IN ('HI',) THEN -5" not in expr          # single-state groups still valid SQL
    assert "IN ('HI') THEN -5" in expr
    assert 'ELSE 0 END, t."timestamp")' in expr


def test_crawled_time_is_left_in_local_standard_time():
    assert ts.time_expr(CRAWLED) == 't."time"'
    assert "date_add('hour'" not in ts.hour_trunc(CRAWLED)


def test_hour_bucket_moves_period_ending_stamp_into_its_own_hour():
    # Same arithmetic as ComStockQueryBuilder: date_add('second', -900, time).
    assert ts.hour_trunc(CRAWLED) == '''date_trunc('hour', date_add('minute', -15, t."time"))'''


def test_published_table_without_state_cannot_be_converted():
    d = {**ts.PUBLISHED, "state": ""}
    # No state column: nothing to key the conversion on, so the stamp is left
    # alone rather than shifted by a guess.
    assert ts.time_expr(d) == 't."timestamp"'


def test_est_to_local_offsets_are_standard_time_offsets():
    assert ts.EST_TO_LOCAL_HOURS["OR"] == -3      # Pacific: the pge AMI region
    assert ts.EST_TO_LOCAL_HOURS["CO"] == -2      # Mountain: fort_collins
    assert ts.EST_TO_LOCAL_HOURS["TN"] == -1      # Central majority: epb
    assert "NY" not in ts.EST_TO_LOCAL_HOURS       # Eastern: 0 by default
    assert set(ts.EST_TO_LOCAL_HOURS.values()) == {-1, -2, -3, -4, -5}


def test_duplicate_hour_probe_looks_inside_the_baseline_partition_only():
    # A run with measures has one row per (building, hour) PER UPGRADE. Counting
    # across partitions reported 1 + measures-per-building as "duplication" and
    # declined every timeseries leg of every compare_upgrades dashboard.
    sql = ts.duplicate_hours_sql("run_timeseries_vu", CRAWLED)
    assert "t.upgrade = 0" in sql                       # bigint column: bare literal
    assert "from_iso8601_timestamp('2018-01-02T00:00:00')" in sql


def test_duplicate_hour_probe_types_the_upgrade_literal():
    sql = ts.duplicate_hours_sql("rel_ts_by_state", {**ts.PUBLISHED, "up_type": "varchar(2)"})
    assert "t.upgrade = '0'" in sql
    # No upgrade column at all (single-scenario table): no filter, no bad SQL.
    assert "upgrade" not in ts.duplicate_hours_sql("x", {**CRAWLED, "up_type": ""})


def test_measure_seasons_match_measure_postprocessing_plots():
    # plotting_mixin.map_to_season: 3-5 and 9-11 shoulder, 6-8 summer, else winter
    def map_to_season(month):
        if 3 <= month <= 5 or 9 <= month <= 11:
            return "Shoulder"
        elif 6 <= month <= 8:
            return "Summer"
        return "Winter"
    ours = {m: s for s, months in MEASURE_SEASONS.items() for m in months}
    assert ours == {m: map_to_season(m) for m in range(1, 13)}


def test_duplicate_hour_probe_keys_on_the_state_of_a_published_table():
    # a published table keeps one copy per state folder by design; only a second
    # copy WITHIN a state is duplication
    published = ts.duplicate_hours_sql("rel_ts_by_state", {**ts.PUBLISHED, "up_type": "bigint"})
    assert 'COUNT(DISTINCT (t."bldg_id", t."state", ' in published
    crawled = ts.duplicate_hours_sql("run_timeseries_vu", {**ts.PUBLISHED, "bldg": "building_id",
                                                           "time": "time", "state": "", "up_type": "bigint"})
    assert 'COUNT(DISTINCT (t."building_id", ' in crawled and '"state"' not in crawled


def test_published_time_can_stay_in_est_for_a_region_total():
    # The AMI leg sums a region in EST and moves the total afterwards.
    assert ts.time_expr(ts.PUBLISHED, local=False) == 't."timestamp"'
    assert ts.hour_trunc(ts.PUBLISHED, local=False) == (
        '''date_trunc('hour', date_add('minute', -15, t."timestamp"))''')
    assert ts.hour_trunc(CRAWLED, local=False) == ts.hour_trunc(CRAWLED)
    assert [ts.est_shift_hours(z) for z in (-5, -6, -7, -8)] == [0, -1, -2, -3]


def test_each_ami_region_has_the_time_zone_of_its_meters():
    zones = {k: r["utc_offset"] for k, r in ami_shapes.REGIONS.items()}
    # Hamilton County is on Eastern time. Most of Tennessee is on Central time,
    # which is the zone the per-state shift gives it.
    assert zones["epb"] == -5 and ts.EST_TO_LOCAL_HOURS["TN"] == -1
    assert zones["fort_collins"] == -7 and zones["pge"] == -8 and zones["seattle"] == -8
    assert {k for k, z in zones.items() if z == -5} == {
        "cherryland", "epb", "horry", "maine", "pepco", "tallahassee", "veic"}


def test_ami_region_is_summed_in_est_and_its_total_moved_to_the_meters_zone(monkeypatch):
    sql = ami_shapes.build_ts_sql("rel_ts_by_state", "rel_md_county", ami_shapes.REGIONS["pge"])
    assert "CASE" not in sql                      # no shift by row: every model stays in EST
    assert '''date_trunc('hour', date_add('minute', -15, t."timestamp")) AS hour_ts''' in sql

    hours = pd.to_datetime(["2018-01-01 00:00:00", "2018-07-01 12:00:00"])

    def query(sql, no_cache=False, label=""):
        if label.endswith("sqft"):
            return pd.DataFrame({"building_type": ["SmallOffice"], "sqft_weighted": [100.0],
                                 "comstock_model_count": [12]})
        return pd.DataFrame({"building_type": "SmallOffice", "hour_ts": hours, "kwh_weighted": [50.0, 80.0]})

    monkeypatch.setattr(ami_shapes.athena, "query", query)
    monkeypatch.setattr(ami_shapes, "check_membership", lambda *a, **k: {})
    # A published table is in EST: Portland's total moves 3 hours, Chattanooga's
    # does not move. A crawled table is on each model's own clock and stays.
    for dialect, region, moved in ((ts.PUBLISHED, "pge", -3), (ts.PUBLISHED, "epb", 0), (CRAWLED, "pge", 0)):
        monkeypatch.setattr(ami_shapes, "ts_dialect", lambda *a, _d=dialect, **k: _d)
        out = ami_shapes.fetch_comstock_profiles("rel_ts_by_state", "rel_md_county", region)
        assert list(out["hour_ts"]) == list(hours + pd.Timedelta(hours=moved))
        assert out.attrs["est_shift_hours"] == moved and out.attrs["tz"] == dialect["tz"]
        assert list(out["kwh_per_sf"]) == [0.5, 0.8]

