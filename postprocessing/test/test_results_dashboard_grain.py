# ComStock™, Copyright (c) 2025 Alliance for Sustainable Energy, LLC. All rights reserved.
# See top level LICENSE.txt file for license terms.
"""Grain checks for the results dashboard. No Athena.

An apportioned metadata aggregate has one row per (building, geography) with a
PARTIAL weight, a run with measures has that again per upgrade, and a published
timeseries table keeps one copy of a building per state folder. These pin the
places where those grains meet: the per-model collapses, the applicability join
of the measure profiles, and the schema-drift guards around the gas column.
"""

import numpy as np
import pandas as pd
import pytest

from comstockpostproc.results_dashboard import (ami_shapes, annual, distributions as dist, measures,
                                                timeseries as ts)
from comstockpostproc.results_dashboard.design_params import METRICS, build_params_sql

CRAWLED = {**ts.PUBLISHED, "bldg": "building_id", "time": "time", "state": "",
           "kind": "crawled", "tz": "local"}


def _apportioned():
    # model 1 straddles two census divisions; model 2 has two rows in ONE division
    return pd.DataFrame({
        "bldg_id": [1, 1, 2, 2],
        "building_type": ["Hospital"] * 4,
        "census_division": ["Mountain", "Pacific", "Mountain", "Mountain"],
        "vintage": ["1990s"] * 4,
        "weight": [0.6, 0.4, 0.3, 0.7],
        "sqft": [100.0] * 4,
        "site_energy": [50.0, 50.0, 80.0, 80.0],
    })


def test_collapse_keeps_each_division_share_of_a_straddling_model():
    out = dist.collapse_to_models(_apportioned())
    m1 = out[out.bldg_id == 1].set_index("census_division")["weight"]
    assert m1.to_dict() == {"Mountain": 0.6, "Pacific": 0.4}      # not 1.0 in the first division
    m2 = out[out.bldg_id == 2]
    assert len(m2) == 1 and m2["weight"].iloc[0] == 1.0             # same division rows still merge
    assert out["weight"].sum() == 2.0                               # nothing lost, nothing doubled
    assert (out["site_energy"] == out["bldg_id"].map({1: 50.0, 2: 80.0})).all()


def test_collapse_is_a_pure_deduplication_for_model_level_frames():
    df = _apportioned().drop(columns="census_division")
    out = dist.collapse_to_models(df)
    assert list(out["bldg_id"]) == [1, 2] and list(out["weight"]) == [1.0, 1.0]


def test_quantile_cell_counts_models_not_geography_rows():
    g = pd.DataFrame({"bldg_id": [1, 1, 2], "site_energy": [50.0, 50.0, 80.0],
                      "w_count": [0.6, 0.4, 1.0], "w_area": [60.0, 40.0, 100.0]})
    cell = dist._quantile_cell(g, "run", "vintage", "1990s", "site_energy", "count", "All", False)
    assert cell["n_models"] == 2
    assert cell["weighted_total"] == 2.0


def test_design_params_dedupe_partitions_by_the_grouping_column():
    sql = build_params_sql("run_md", METRICS[:1], dim="in.census_division_name",
                           base_where="upgrade = 0 AND completed_status = 'Success'")
    assert 'PARTITION BY bldg_id, "in.census_division_name")' in sql
    pooled = build_params_sql("run_md", METRICS[:1], dim=None,
                              base_where="upgrade = 0 AND completed_status = 'Success'")
    assert "PARTITION BY bldg_id)" in pooled and "PARTITION BY bldg_id," not in pooled


def test_measure_baseline_applicability_joins_at_the_timeseries_grain():
    loc = {"kind": "county", "values": ["G0800690"], "label": "Larimer"}
    published = measures.build_ts_base_sql("rel_ts_by_state", "rel_md", loc, "3",
                                           dialect=ts.PUBLISHED, up_type="bigint", md_state="in.state")
    # published: one copy per state folder -> (building, state) set and join
    assert 'SELECT DISTINCT bldg_id, "in.state" AS st' in published
    assert 't."state" = app."st"' in published
    assert '"loc"' not in published
    crawled = measures.build_ts_base_sql("run_timeseries_vu", "run_md", loc, "3",
                                         dialect=CRAWLED, up_type="bigint", md_state="in.state")
    # crawled: a single copy -> building-only set and join, never one row per county
    assert "SELECT DISTINCT bldg_id FROM run_md" in crawled
    assert "app.\"st\"" not in crawled and 'AS st' not in crawled


def test_annual_sql_survives_a_table_without_the_gas_total():
    have = {annual.SQFT_COL, annual.BLDG_TYPE_COL, "out.electricity.total.energy_consumption..kwh"}
    sql = annual.build_annual_sql("run_md", {"building_type": annual.BLDG_TYPE_COL}, have=have)
    assert 'CAST(NULL AS double) AS "sqft_zero_gas"' in sql
    assert annual.GAS_TOTAL_COL not in sql
    with_gas = annual.build_annual_sql("run_md", {"building_type": annual.BLDG_TYPE_COL},
                                       have=have | {annual.GAS_TOTAL_COL})
    assert f'COALESCE("{annual.GAS_TOTAL_COL}", 0) = 0' in with_gas


def test_savings_distribution_counts_a_straddling_model_in_each_dimension_category():
    # model 1 has two geography rows in different climate zones; model 2 has one
    dist = pd.DataFrame({
        "bldg_id": [1, 1, 2],
        "pct_site|fuel|site energy": [10.0, 10.0, 20.0],
        "T|pct_site": [10.0, 10.0, 20.0],
        "D|climate_zone": ["5A", "6A", "5A"],
    })
    rows = pd.DataFrame(measures.savings_distribution_rows(dist, "3", "Measure"))
    pooled = rows[rows.group == "fuel"].set_index("category")
    assert pooled.loc["site energy", "n_models"] == 2                      # once per model
    by_cz = rows[rows.group == "climate_zone"].set_index("category")["n_models"].to_dict()
    assert by_cz == {"5A": 2, "6A": 1}                                      # model 1 in BOTH zones


def test_weighted_quantile_puts_equal_values_heaviest_first():
    # Equal values with different weights: the buildings with no gas, or one model's rows in
    # two divisions. Their order moves a quantile that falls beside them, and a sort by value
    # alone leaves that order to numpy. The zeros here hold 10 of the 18, so the median is
    # zero; with the lightest zero first it is 1.23.
    v = np.array([0.0, 0.0, 0.0, 2.0, 2.0, 5.0, 9.0])
    w = np.array([1.0, 6.0, 3.0, 4.0, 0.5, 2.0, 1.5])
    qs = [0.05, 0.25, 0.5, 0.75, 0.95]
    want = dist.weighted_quantile(v, w, qs)
    rng = np.random.default_rng(7)
    for _ in range(50):
        p = rng.permutation(v.size)
        assert dist.weighted_quantile(v[p], w[p], qs) == want
    heaviest_first = np.array([6.0, 3.0, 1.0, 4.0, 0.5, 2.0, 1.5])
    cdf = (np.cumsum(heaviest_first) - 0.5 * heaviest_first) / 18.0
    assert want == pytest.approx(list(np.interp(qs, cdf, np.sort(v))))
    assert want[:4] == [0.0, 0.0, 0.0, 2.0]


def _two_state_models():
    # model 1 is apportioned to two states with different tariffs; model 2 to one
    return pd.DataFrame({
        "bldg_id": [1, 1, 2],
        "weight": [3.0, 1.0, 4.0],
        "pct_site|fuel|site energy": [5.0, 5.0, 15.0],    # model-level: the same on every row
        "pct_bill|fuel|total": [10.0, 30.0, 20.0],        # per state: differs between rows
        "T|pct_bill": [10.0, 30.0, 20.0],
        "D|climate_zone": ["5A", "5A", "6A"],
    })


def test_savings_distribution_weights_every_row_by_its_buildings():
    rows = pd.DataFrame(measures.savings_distribution_rows(_two_state_models(), "3", "Measure"))
    pooled = rows[rows.group == "fuel"].set_index("category")
    site, bill = pooled.loc["site energy"], pooled.loc["total"]
    assert site["mean"] == pytest.approx((3 * 5 + 1 * 5 + 4 * 15) / 8)   # model 1 with its whole weight
    assert bill["mean"] == pytest.approx((3 * 10 + 1 * 30 + 4 * 20) / 8)  # each state's bill, its share
    assert bill["p50"] == pytest.approx(
        dist.weighted_quantile(np.array([10.0, 20.0, 30.0]), np.array([3.0, 4.0, 1.0]), [0.5])[0])
    assert bill["n_models"] == 2 and bill["n_buildings"] == pytest.approx(8.0)
    cz = rows[(rows.group == "climate_zone") & (rows.kind == "pct_bill")].set_index("category")
    assert cz.loc["5A", "mean"] == pytest.approx((3 * 10 + 1 * 30) / 4)
    assert cz.loc["5A", "n_buildings"] == pytest.approx(4.0) and cz.loc["6A", "n_models"] == 1


def test_savings_distribution_reports_what_the_box_leaves_out():
    # model 1 saves nothing in one state and 20% in the other; model 2's saving is
    # undefined; model 3 saves 10%
    frame = pd.DataFrame({
        "bldg_id": [1, 1, 2, 3],
        "weight": [3.0, 1.0, 4.0, 2.0],
        "pct_bill|fuel|total": [0.0, 20.0, np.inf, 10.0],
    })
    (row,) = measures.savings_distribution_rows(frame, "3", "Measure")
    assert (row["n_models"], row["n_zero"], row["n_undefined"]) == (2, 0, 1)
    assert row["total_models"] == 3 and row["total_buildings"] == pytest.approx(10.0)
    assert row["n_buildings"] == pytest.approx(3.0)                        # model 1's second row, model 3
    assert row["zero_share_pct"] == pytest.approx(30.0)                    # model 1's first row
    assert row["undefined_share_pct"] == pytest.approx(40.0)               # model 2


def test_savings_distribution_does_not_depend_on_row_order():
    rng = np.random.default_rng(1)
    n = 400
    ids = rng.integers(0, 150, n)
    frame = pd.DataFrame({
        "bldg_id": ids,
        "weight": rng.uniform(0.1, 5.0, n),
        "pct_site|fuel|site energy": (ids % 17).astype(float) - 3.0,   # model-level; zeros, negatives
        "pct_bill|fuel|total": rng.normal(10.0, 8.0, n),                # differs between a model's rows
        "usd_bill|fuel|total": rng.normal(0.5, 0.4, n),
        "T|pct_bill": rng.normal(10.0, 8.0, n),
        "D|building_type": np.where(ids % 2, "Office", "Retail"),
    })
    first = measures.savings_distribution_rows(frame, "1", "m")
    assert len(first) == 5
    for seed in range(3):
        shuffled = frame.sample(frac=1.0, random_state=seed)
        assert measures.savings_distribution_rows(shuffled, "1", "m") == first


def test_savings_distribution_pooled_shortcut_matches_the_general_path():
    # Pooled, a column that is the same on all of a model's rows takes a shortcut; a
    # dimension with one category sends the same values through the general path.
    rng = np.random.default_rng(2)
    ids = rng.integers(0, 80, 300)
    site = (ids % 13).astype(float) * 1.5 - 4.0
    frame = pd.DataFrame({"bldg_id": ids, "weight": rng.uniform(0.2, 3.0, 300),
                          "pct_site|fuel|site energy": site, "T|pct_site": site,
                          "D|building_type": "Office"})
    rows = measures.savings_distribution_rows(frame, "1", "m")
    pooled = next(r for r in rows if r["group"] == "fuel")
    one_type = next(r for r in rows if r["group"] == "building_type")
    stats = [k for k in pooled if k not in ("group", "category")]
    assert {k: pooled[k] for k in stats} == {k: one_type[k] for k in stats}


def test_savings_distribution_without_weights_counts_each_model_once():
    frame = _two_state_models().drop(columns="weight")
    rows = pd.DataFrame(measures.savings_distribution_rows(frame, "3", "Measure"))
    bill = rows[(rows.group == "fuel") & (rows.category == "total")].iloc[0]
    assert bill["mean"] == pytest.approx((0.5 * 10 + 0.5 * 30 + 1 * 20) / 2)  # its rows share one vote
    assert bill["n_buildings"] == pytest.approx(2.0)


def test_measure_distribution_query_carries_the_weight():
    have = {"weight", measures.SITE_PCT, measures.BILL_PCT_TOTAL}
    sql = measures.build_dist_sql("run_md", "3", have)
    assert "    bldg_id,\n    weight,\n" in sql
    assert "weight" not in measures.build_dist_sql("run_md", "3", have - {"weight"})


def test_roll_up_keeps_an_all_null_metric_null():
    fine = pd.DataFrame({
        "building_type": ["Hospital", "Hospital", "Office"],
        "sqft": [1.0, 2.0, 3.0],
        "sqft_zero_gas": [np.nan, np.nan, np.nan],      # column the release lacks
        "site_energy": [5.0, np.nan, 7.0],              # a real gap in one row
    })
    out = annual.roll_up(fine, "building_type").set_index("category")
    assert out["sqft_zero_gas"].isna().all()                              # never 0
    assert out.loc["All", "sqft"] == 6.0 and out.loc["Hospital", "site_energy"] == 5.0
    pair = annual.roll_up_pair(fine.assign(vintage="1990s"), "vintage")
    assert pair["sqft_zero_gas"].isna().all() and pair["sqft"].sum() == 6.0


def test_ami_membership_probe_joins_at_the_timeseries_grain():
    region = {"counties": ["G0800690"], "states": ["CO"]}
    published = ami_shapes.build_membership_sql("rel_ts_by_state", "run_md_county", region, ts.PUBLISHED)
    # published: a model is covered only where its state folder has a copy
    assert 't."bldg_id" AS b, t."state" AS s' in published
    assert "ON t.b = m.bldg_id AND t.s = m.state" in published
    crawled = ami_shapes.build_membership_sql("run_timeseries_vu", "run_md_county", region, CRAWLED)
    assert 't."building_id" AS b FROM' in crawled          # building only, no state alias
    assert '" AS s' not in crawled and "t.s = m.state" not in crawled
    assert "ON t.b = m.bldg_id\n" in crawled


def test_distributions_have_every_building_type_together():
    """With no building type selected, the histogram is of every type together
    (it used to be of the first type in the list). Its quartiles are in the
    quantile table under the same name, so the two agree on a median."""
    rng = np.random.default_rng(7)
    types, n = ["Hospital", "SmallOffice", "Warehouse"], 240
    shared = {"weight": rng.uniform(1, 5, n), "site_energy": rng.gamma(4, 5, n),
              "electricity": rng.gamma(3, 4, n), "natural_gas": rng.gamma(2, 3, n)}
    run = pd.DataFrame({"bldg_id": range(n), "building_type": rng.choice(types, n),
                        "census_division": "Mountain", "vintage": "1990s",
                        "sqft": rng.uniform(2e3, 9e4, n), **shared})
    run.loc[0, "building_type"] = None           # a model with no building type is in no row
    cbecs = pd.DataFrame({dist.BLDG_TYPE_COL: rng.choice(types, n), dist.CEN_DIV_COL: "Mountain",
                          dist.VINTAGE_COL: "1990s", dist.SQFT_COL: rng.uniform(2e3, 9e4, n),
                          "weight": shared["weight"],
                          **{col: shared[m] for m, col in dist.EUI_METRICS.items()}})
    quantiles, hists = dist.build_distributions({"run": run}, cbecs)

    by_type = quantiles[(quantiles["dimension"] == "building_type") & (quantiles["btype"] == "All")]
    every = by_type[by_type["category"] == dist.ALL_TYPES]
    assert len(every) == 2 * len(dist.EUI_METRICS) * len(dist.BASES)      # each dataset, fuel, weighting
    assert set(every["dataset"]) == {"run", "CBECS 2018"}
    keys = ["dataset", "metric", "basis"]
    parts = by_type[by_type["category"] != dist.ALL_TYPES].groupby(keys)
    whole = every.set_index(keys)
    # the same buildings as the building types added up, and a median among theirs
    assert np.allclose(whole["weighted_total"], parts["weighted_total"].sum().reindex(whole.index))
    assert (whole["n_models"] == parts["n_models"].sum().reindex(whole.index)).all()
    assert (whole["p50"] >= parts["p50"].min().reindex(whole.index)).all()
    assert (whole["p50"] <= parts["p50"].max().reindex(whole.index)).all()
    assert whole.loc[("run", "site_energy", "count"), "n_models"] == n - 1

    assert list(hists["building_type"].drop_duplicates()) == [*sorted(types), dist.ALL_TYPES]
    together = hists[hists["building_type"] == dist.ALL_TYPES].groupby(keys)["weighted_share"]
    assert (together.size() == dist.N_BINS).all() and np.allclose(together.sum(), 1.0)
    assert len(together) == 2 * len(dist.EUI_METRICS) * len(dist.BASES)
