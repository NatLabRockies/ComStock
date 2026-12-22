# ComStock™, Copyright (c) 2025 Alliance for Sustainable Energy, LLC. All rights reserved.
# See top level LICENSE.txt file for license terms.
"""Design-parameter rules for the results dashboard. No Athena.

Pins the rules the owner set for this tab: no placeholder is averaged as a
value, notes carry no measured percentages, every metric says what it means
when nothing qualifies, and the per-type spread is carried where the table
shows it.
"""

import re

import pandas as pd
import pytest

from comstockpostproc.results_dashboard import design_params as dp

PCT = re.compile(r"\d+(\.\d+)?\s*%")


def _cols(m):
    return dp._cols_in(m.expr) | dp._cols_in(m.guard) | dp._cols_in(m.weight)


def test_notes_carry_no_measured_percentages_and_docstring_neither():
    for m in dp.METRICS:
        assert not PCT.search(m.note), (m.key, m.note)
        assert not PCT.search(m.absent_note), (m.key, m.absent_note)
    # "100%" in prose about a definition (a CV fan's minimum flow) is a rule, not
    # a measurement; the regex above would flag it, so the notes avoid even that
    # spelling. The module docstring used to quote 68%, 26%, 34%, 72.6%.
    assert not PCT.search(dp.__doc__)


def test_every_metric_has_a_guard_and_the_partial_ones_say_what_absence_means():
    keys = {m.key for m in dp.METRICS}
    # the placeholder-dominated overall pump efficiency is gone, the separable ones exist
    assert "pump_eff" not in keys
    assert {"pump_eff_swh", "pump_eff_hvac_c", "pump_eff_hvac_v", "pump_w_ft2"} <= keys
    # both fan populations are covered
    assert {"fan_wcfm", "zfan_wcfm", "zfan_sp", "zfan_eff"} <= keys
    # a metric whose guard excludes whole building types explains the empty cell
    for k in ("fan_wcfm", "zfan_wcfm", "vav_flow", "clg_sp", "clg_setup", "oa_frac",
              "hw_ft2", "pump_eff_swh", "pump_w_ft2"):
        m = next(m for m in dp.METRICS if m.key == k)
        assert m.absent_note, k


def test_sql_resolves_the_subquery_tokens_against_the_run_table():
    sql = dp.build_params_sql("db.run_md", dp.METRICS, dim=None, base_where="upgrade = 0")
    assert dp.TABLE_TOKEN not in sql and dp.WHERE_TOKEN not in sql
    # the air-loop fan floor is taken from the run's own single-loop buildings
    assert ('(SELECT MIN("out.params.air_system_fan_total_efficiency") FROM db.run_md'
            ' WHERE upgrade = 0 AND "out.params.num_air_loops" = 1') in sql


def test_available_drops_only_the_metrics_whose_columns_are_missing():
    have = set().union(*(_cols(m) for m in dp.METRICS))
    assert {m.key for m in dp.available(have)} == {m.key for m in dp.METRICS}
    without = have - {"out.params.zone_hvac_fan_static_pressure..inwc"}
    keys = {m.key for m in dp.available(without)}
    assert not {"zfan_wcfm", "zfan_sp", "zfan_eff"} & keys
    assert "fan_wcfm" in keys and "pump_w_ft2" in keys


def test_cooling_guards_exclude_the_blend_and_keep_a_flat_schedule():
    clg = next(m for m in dp.METRICS if m.key == "clg_sp")
    setup = next(m for m in dp.METRICS if m.key == "clg_setup")
    assert f"< {dp.COOLING_OFF_C}" in clg.guard
    # a setup of 0 is a result: nothing in the guard asks for max > min
    assert ">" not in setup.guard.replace("> 0", "").replace(">=", "")


def test_rows_keep_the_spread_on_per_type_national_rows_only():
    m = dp.METRICS[0]
    df = pd.DataFrame([{
        "btype": "Hospital", "category": "1990s",
        f"{m.key}__wmean": 1.0, f"{m.key}__p50": 1.0, f"{m.key}__p10": 0.5,
        f"{m.key}__p90": 2.0, f"{m.key}__n": 3, f"{m.key}__wcov": 1.0, f"{m.key}__wall": 2.0,
    }])
    nat = dp.rows_from_result(df, [m], "run", "none", None, by_bt=True)[0]
    assert nat["p10"] == 0.5 and nat["p90"] == 2.0
    assert nat["btype"] == "Hospital" and nat["category"] == "All"
    assert nat["coverage_pct"] == 50.0
    cross = dp.rows_from_result(df, [m], "run", "vintage", "in.vintage", by_bt=True)[0]
    assert "p10" not in cross and cross["category"] == "1990s"
    pooled = dp.rows_from_result(df, [m], "run", "vintage", "in.vintage", by_bt=False)[0]
    assert pooled["p10"] == 0.5 and pooled["btype"] == "All"


def test_zone_7_is_one_climate_zone_with_its_exact_weighted_mean():
    """The sampled codebook spells zone 7 as '7', '7A' and '7B', and the page drew three bars.
    The merge gives one row whose mean is the weighted mean of the three, as one query over the
    merged zone would give it; the counts and weights add; the percentiles cannot merge."""
    m = dp.METRICS[0]
    k = m.key

    def row(btype, cz, mean, wcov, wall, n, p50=1.0):
        return {"btype": btype, "category": cz, "n_rows": n, "w_total": wall, f"{k}__wmean": mean,
                f"{k}__p50": p50, f"{k}__p10": 0.1, f"{k}__p90": 9.0, f"{k}__n": n,
                f"{k}__wcov": wcov, f"{k}__wall": wall}

    df = pd.DataFrame([row("Office", "7", 2.0, 10.0, 12.0, 3), row("Office", "7A", 4.0, 30.0, 30.0, 5),
                       row("Office", "7B", None, 0.0, 6.0, 2), row("Office", "6A", 5.0, 8.0, 8.0, 4),
                       row("Warehouse", "7B", 1.5, 2.0, 2.0, 1)])
    out = dp.merge_climate_zones(df, [m], by_bt=True).set_index(["btype", "category"])
    assert sorted(out.index) == [("Office", "6A"), ("Office", "7"), ("Warehouse", "7")]
    z7 = out.loc[("Office", "7")]
    assert z7[f"{k}__wmean"] == pytest.approx((2.0 * 10 + 4.0 * 30) / 40)
    assert (z7[f"{k}__wcov"], z7[f"{k}__wall"], z7[f"{k}__n"], z7["n_rows"]) == (40.0, 48.0, 10, 10)
    assert pd.isna(z7[f"{k}__p50"]) and pd.isna(z7[f"{k}__p10"]) and pd.isna(z7[f"{k}__p90"])
    # a zone with one spelling, or one row, keeps its row as Athena gave it
    assert out.loc[("Office", "6A"), f"{k}__p50"] == 1.0
    assert out.loc[("Warehouse", "7"), f"{k}__wmean"] == 1.5
    assert out.loc[("Warehouse", "7"), f"{k}__p50"] == 1.0
    rows = dp.rows_from_result(out.reset_index(), [m], "r1", "climate_zone", "cz", by_bt=True)
    assert {r["category"] for r in rows} == {"6A", "7"}
    # no zone-7 spelling to merge: the frame comes back as it was
    pd.testing.assert_frame_equal(dp.merge_climate_zones(df.iloc[[3]], [m], by_bt=True), df.iloc[[3]])


def test_rows_come_in_one_order_whatever_order_athena_returns_the_groups(monkeypatch):
    # Athena returns the groups of a query in no fixed order. Two builds of one dataset
    # must write the same rows in the same order.
    m = dp.METRICS[0]
    have = {c.strip('"') for c in _cols(m)} | {dp.BTYPE_COL, "in.vintage"}
    groups = [(b, c) for b in ("Hospital", "Warehouse") for c in ("1990s", "2000s", "Before 1946")]
    reverse = {"on": False}

    def query(sql, no_cache=False, label=""):
        by_bt, has_dim = label.endswith("x building type"), " by none" not in label
        keys = sorted({(b if by_bt else "", c if has_dim else "") for b, c in groups})
        rows = [{**({"btype": b} if by_bt else {}), **({"category": c} if has_dim else {}),
                 f"{m.key}__wmean": float(10 * len(b) + len(c)), f"{m.key}__n": 3,
                 f"{m.key}__wcov": 1.0, f"{m.key}__wall": 2.0} for b, c in keys]
        return pd.DataFrame(rows[::-1] if reverse["on"] else rows)

    monkeypatch.setattr(dp.athena, "table_columns", lambda *a, **k: have)
    monkeypatch.setattr(dp.athena, "baseline_where", lambda *a, **k: "upgrade = 0")
    monkeypatch.setattr(dp.athena, "query", query)
    first = dp.assess_design_params("rel_md_agg_national", "r1")
    reverse["on"] = True
    again = dp.assess_design_params("rel_md_agg_national", "r1")
    pd.testing.assert_frame_equal(first, again)
    cross = first[(first["dimension"] == "vintage") & (first["btype"] != "All") & (first["metric"] == m.key)]
    assert list(zip(cross["btype"], cross["category"])) == groups
