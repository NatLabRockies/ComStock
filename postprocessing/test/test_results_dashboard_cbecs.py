# ComStock™, Copyright (c) 2025 Alliance for Sustainable Energy, LLC. All rights reserved.
# See top level LICENSE.txt file for license terms.
"""CBECS-side aggregation of the results dashboard. No Athena, no files."""

import numpy as np
import pandas as pd
import pytest

from comstockpostproc.results_dashboard import annual, cbecs_ref, heating_fuel as hf
from comstockpostproc.results_dashboard.jackknife import grouped_totals_with_ci
from comstockpostproc.results_dashboard.metrics_def import ALL_KWH_METRICS, BLDG_TYPE_COL, SQFT_COL, VINTAGE_COL

REP = "Unknown Eligibility and Nonresponse Adjusted Replicate Weight {}"
ELEC_COL = ALL_KWH_METRICS["electricity.total"][0]
KBTU_PER_KWH = 3.412141633
EUI_INTERVAL = ["cbecs_eui_se", "cbecs_eui_rse_pct", "cbecs_eui_ci95_low", "cbecs_eui_ci95_high"]


def _cbecs(**cols):
    n = len(next(iter(cols.values())))
    df = pd.DataFrame(cols)
    df["weight"] = 1.0
    # distinct replicate weights, so a nonzero group has a nonzero variance
    for r, w in ((1, 0.5), (2, 1.5)):
        df[REP.format(r)] = w
    return df


def test_blank_is_non_use_and_an_unpublished_column_stays_missing():
    df = _cbecs(grp=["a", "a", "b", "b"], gas=[10.0, np.nan, np.nan, np.nan],
                propane=[np.nan] * 4)
    r = grouped_totals_with_ci(df, ["gas", "propane"], by="grp").set_index(["grp", "metric_col"])
    assert r.loc[("a", "gas"), "estimate"] == 10.0          # the blank adds nothing
    assert r.loc[("a", "gas"), "se"] > 0                     # the variance is really computed
    assert r.loc[("b", "gas"), "estimate"] == 0.0           # no users in b: zero, not missing
    for col in ("se", "ci95_low", "ci95_high", "rse_pct"):  # ...and no interval to test against
        assert np.isnan(r.loc[("b", "gas"), col])
    assert np.isnan(r.loc[("a", "propane"), "estimate"])    # never published: missing everywhere
    assert np.isnan(r.loc[("b", "propane"), "estimate"])


def test_percent_of_a_zero_cbecs_value_is_missing_not_infinite():
    pct = annual._pct_of(pd.Series([5.0, 0.0, 3.0]), pd.Series([0.0, 0.0, 2.0]))
    assert np.isnan(pct[0]) and np.isnan(pct[1]) and pct[2] == 50.0


def test_percent_of_the_same_total_added_in_another_order_is_zero_not_rounding_noise():
    """The weights are scaled to the CBECS floor area, but each side adds its buildings in its own order."""
    one_order, other_order = (0.1 + 0.2) + 0.3, (0.3 + 0.2) + 0.1     # 0.6000000000000001 and 0.6
    assert one_order != other_order
    comstock = pd.Series([one_order, other_order, other_order, 200.0 * (1 + 1e-8), 150.0, np.nan, 5.0])
    cbecs = pd.Series([other_order, one_order, other_order, 200.0, 200.0, 200.0, np.nan])
    pct = annual._pct_of(comstock, cbecs)
    for i in (0, 1, 2):                                      # the same total: exactly 0, with no sign
        assert pct[i] == 0.0 and not np.signbit(pct[i])
    assert abs(pct[3] - 1e-6) < 1e-11                       # a real difference stays, however small
    assert pct[4] == -25.0
    assert np.isnan(pct[5]) and np.isnan(pct[6])

    # The comparison behind the dashboard and the published annual_vs_cbecs.csv has the same 0.
    cs = pd.DataFrame({"category": ["SmallOffice", "All"], "sqft": [one_order, other_order]})
    cb = pd.DataFrame({"category": ["SmallOffice", "All"], "metric": "sqft",
                       "cbecs_value": [other_order, one_order], "cbecs_se": 0.01, "cbecs_rse_pct": 1.0,
                       "cbecs_ci95_low": 0.5, "cbecs_ci95_high": 0.7})
    comp = annual.build_comparison(cs, cb, "building_type")
    assert len(comp) == 2 and (comp["metric"] == "sqft").all()
    assert (comp["pct_diff"] == 0.0).all() and not np.signbit(comp["pct_diff"]).any()


def _ratio_groups():
    """Groups for the interval of an intensity. Each building has its own weight in each of the
    two replicates, so a ratio of two totals changes from one replicate to the other."""
    df = pd.DataFrame({
        "grp": ["a", "a", "one", "gone", "gone", "none", "none", "wide", "wide"],
        "energy": [10.0, 60.0, 5.0, 8.0, 30.0, np.nan, np.nan, 1.0, 100.0],
        "area": [100.0, 200.0, 50.0, 80.0, 100.0, 70.0, 30.0, 100.0, 100.0],
        "propane": [np.nan] * 9,
        REP.format(1): [2.0, 1.0, 2.0, 0.0, 0.0, 2.0, 1.0, 2.0, 0.1],
        REP.format(2): [1.0, 2.0, 1.0, 1.0, 2.0, 1.0, 2.0, 0.1, 2.0]})
    df["weight"] = 1.0
    return df


def test_an_intensity_has_the_jackknife_interval_of_its_ratio():
    """Energy over floor area, calculated again with each replicate weight (kappa is 1/2 here)."""
    df = _ratio_groups()
    r = grouped_totals_with_ci(df, ["area", "energy", "propane"], by="grp", ratio_to="area")
    r = r.set_index(["grp", "metric_col"])
    a = r.loc[("a", "energy")]
    ratio = 70.0 / 300.0
    se = np.sqrt(0.5 * ((80.0 / 400.0 - ratio) ** 2 + (130.0 / 500.0 - ratio) ** 2))
    assert a["ratio"] == pytest.approx(ratio, rel=1e-12)
    assert a["ratio_se"] == pytest.approx(se, rel=1e-12)
    assert a["ratio_rse_pct"] == pytest.approx(100.0 * se / ratio, rel=1e-12)
    assert a["ratio_ci95_low"] == pytest.approx(ratio - 1.96 * se, rel=1e-12)
    assert a["ratio_ci95_high"] == pytest.approx(ratio + 1.96 * se, rel=1e-12)
    # It is narrower than the interval of the total, relative to the estimate: part of the
    # sampling error is in the floor area too, and cancels.
    assert a["ratio_rse_pct"] < a["rse_pct"]
    # The lower end is not below 0, as for a total.
    wide = r.loc[("wide", "energy")]
    assert wide["ratio"] - 1.96 * wide["ratio_se"] < 0 and wide["ratio_ci95_low"] == 0.0
    # The totals and their intervals are the ones a call with no ratio gives.
    plain = grouped_totals_with_ci(df, ["area", "energy", "propane"], by="grp")
    assert list(plain.columns) == ["grp", "metric_col", "estimate", "se", "rse_pct", "ci95_low", "ci95_high",
                                   "records"]
    pd.testing.assert_frame_equal(r.reset_index()[list(plain.columns)], plain)


def test_each_group_gives_the_surveyed_records_behind_its_estimates():
    """The sample behind each estimate, the same on every row of the group, used or not."""
    r = grouped_totals_with_ci(_ratio_groups(), ["area", "energy", "propane"], by="grp", ratio_to="area")
    assert (r.groupby("grp")["records"].nunique() == 1).all()
    assert r.drop_duplicates("grp").set_index("grp")["records"].to_dict() == {
        "a": 2, "one": 1, "gone": 2, "none": 2, "wide": 2}


def test_an_intensity_has_no_interval_where_the_replicates_cannot_give_one():
    r = grouped_totals_with_ci(_ratio_groups(), ["area", "energy", "propane"], by="grp", ratio_to="area")
    r = r.set_index(["grp", "metric_col"])
    interval = ["ratio_se", "ratio_rse_pct", "ratio_ci95_low", "ratio_ci95_high"]

    # One building: its intensity is the same with every replicate weight. Its total has an
    # interval, because the weight itself changes.
    one = r.loc[("one", "energy")]
    assert one["ratio"] == pytest.approx(0.1) and one[interval].isna().all()
    assert one["se"] > 0 and one["ci95_high"] > one["estimate"]

    # A replicate that gives the group no floor area gives no ratio.
    gone = r.loc[("gone", "energy")]
    assert gone["ratio"] == pytest.approx(38.0 / 180.0) and gone[interval].isna().all()

    # No building of the group uses the fuel: an intensity of 0 and no interval, as for the total.
    none = r.loc[("none", "energy")]
    assert none["ratio"] == 0.0 and none[interval].isna().all()

    # A column that is not published has no intensity. The floor area has none of itself.
    for key in (("a", "propane"), ("a", "area")):
        assert r.loc[key, ["ratio", *interval]].isna().all(), key


def _cbecs_buildings():
    """Five surveyed buildings of three types, in one vintage. SmallOffice and RetailStandalone
    have the same two buildings; Warehouse has one."""
    return pd.DataFrame({
        BLDG_TYPE_COL: ["SmallOffice", "SmallOffice", "Warehouse", "RetailStandalone", "RetailStandalone"],
        VINTAGE_COL: "1970 to 1979",
        SQFT_COL: [100.0, 200.0, 50.0, 100.0, 200.0],
        ELEC_COL: [1000.0, 6000.0, 500.0, 1000.0, 6000.0],
        "weight": 1.0,
        REP.format(1): [2.0, 1.0, 2.0, 2.0, 1.0],
        REP.format(2): [1.0, 2.0, 1.0, 1.0, 2.0]})


def test_the_comparison_tests_each_intensity_against_its_own_interval():
    """In kBtu/ft2, the unit of the EUI columns, and as the last columns of the comparison."""
    totals, _ = cbecs_ref.aggregate_cbecs(_cbecs_buildings(), "building_type")
    # ComStock: 25 kWh/ft2 in SmallOffice and Warehouse, 40 kWh/ft2 in RetailStandalone.
    cs = pd.DataFrame({"category": ["SmallOffice", "Warehouse", "RetailStandalone", "All"],
                       "sqft": [1000.0, 1000.0, 1000.0, 3000.0],
                       "electricity.total": [25000.0, 25000.0, 40000.0, 90000.0]})
    comp = annual.build_comparison(cs, totals, "building_type")
    assert list(comp.columns[-6:]) == [*EUI_INTERVAL, "within_cbecs_eui_ci95", "cbecs_sample_size"]
    row = comp.set_index(["category", "metric"])
    # The surveyed buildings behind each CBECS value, the same on every row of a group: the energy,
    # the CBECS-fuel site total and the floor area.
    assert comp["cbecs_sample_size"].notna().all()
    assert (comp.groupby("category")["cbecs_sample_size"].nunique() == 1).all()
    assert comp.drop_duplicates("category").set_index("category")["cbecs_sample_size"].to_dict() == {
        "SmallOffice": 2, "Warehouse": 1, "RetailStandalone": 2, "All": 5}

    # SmallOffice: 7,000 kWh on 300 ft2. The replicates give 8,000 / 400 and 13,000 / 500.
    ratio = 7000.0 / 300.0
    se = np.sqrt(0.5 * ((8000.0 / 400.0 - ratio) ** 2 + (13000.0 / 500.0 - ratio) ** 2))
    office = row.loc[("SmallOffice", "electricity.total")]
    assert office["cbecs_eui"] == pytest.approx(ratio * KBTU_PER_KWH, rel=1e-9)
    assert office["cbecs_eui_se"] == pytest.approx(se * KBTU_PER_KWH, rel=1e-9)
    assert office["cbecs_eui_rse_pct"] == pytest.approx(100.0 * se / ratio, rel=1e-9)
    assert office["cbecs_eui_ci95_low"] == pytest.approx((ratio - 1.96 * se) * KBTU_PER_KWH, rel=1e-9)
    assert office["cbecs_eui_ci95_high"] == pytest.approx((ratio + 1.96 * se) * KBTU_PER_KWH, rel=1e-9)
    # 25 kWh/ft2 is inside 17.4 to 29.2, and 40 is not. The total has its own test: 25,000 kWh
    # is outside the interval of the 7,000 kWh total, because ComStock has more floor area.
    within = comp.set_index(["category", "metric"])[["within_cbecs_ci95", "within_cbecs_eui_ci95"]]
    assert within.loc[("SmallOffice", "electricity.total")].tolist() == [False, True]
    assert within.loc[("RetailStandalone", "electricity.total")].tolist() == [False, False]

    # One surveyed building: an intensity and an interval of the total, no interval of the intensity.
    warehouse = row.loc[("Warehouse", "electricity.total")]
    assert warehouse["cbecs_eui"] == pytest.approx(10.0 * KBTU_PER_KWH, rel=1e-9)
    assert pd.notna(warehouse["cbecs_ci95_low"])
    assert warehouse[EUI_INTERVAL].isna().all() and pd.isna(warehouse["within_cbecs_eui_ci95"])
    # The floor area has no intensity, so no interval of one.
    area = row.loc[("SmallOffice", "sqft")]
    assert area[EUI_INTERVAL].isna().all() and pd.isna(area["within_cbecs_eui_ci95"])

    # CBECS totals made before the interval and the count existed, and no CBECS at all: the same
    # columns, blank, and every other column as it is with them.
    newer = [*EUI_INTERVAL, "within_cbecs_eui_ci95", "cbecs_sample_size"]
    old = annual.build_comparison(cs, totals.drop(columns=[*EUI_INTERVAL, "cbecs_sample_size"]), "building_type")
    assert list(old.columns) == list(comp.columns)
    assert old[newer].isna().all().all()
    pd.testing.assert_frame_equal(old.drop(columns=newer), comp.drop(columns=newer))
    alone = annual.build_comparison(cs, None, "building_type")
    assert list(alone.columns) == list(comp.columns)
    assert alone[newer].isna().all().all()


def test_a_building_type_by_breakdown_cell_has_the_interval_of_its_intensity():
    pair = cbecs_ref.aggregate_cbecs_pair(_cbecs_buildings(), "vintage")
    # Hospital: a cell that ComStock has and CBECS has no building in.
    cs = pd.DataFrame({"building_type": ["SmallOffice", "Warehouse", "Hospital"], "category": "1970 to 1979",
                       "sqft": [1000.0, 1000.0, 1000.0], "electricity.total": [25000.0, 25000.0, 25000.0]})
    comp = annual.build_pair_comparison(cs, pair, "vintage")
    tests = ["within_cbecs_ci95", "within_cbecs_eui_ci95"]
    assert list(comp.columns[-5:]) == ["cbecs_eui_ci95_low", "cbecs_eui_ci95_high", *tests, "cbecs_sample_size"]
    row = comp.set_index(["building_type", "category", "metric"])
    # The two tests of the stock-wide comparison, on each cell. SmallOffice: 25 kWh/ft2 is inside
    # the interval of the intensity, and 25,000 kWh is outside the interval of the 7,000 kWh total.
    assert row.loc[("SmallOffice", "1970 to 1979", "electricity.total"), tests].tolist() == [False, True]
    # One surveyed building: a test of the total, and no test of the intensity (blank, not False).
    warehouse = row.loc[("Warehouse", "1970 to 1979", "electricity.total")]
    assert pd.notna(warehouse["within_cbecs_ci95"]) and not warehouse["within_cbecs_ci95"]
    assert pd.isna(warehouse["within_cbecs_eui_ci95"])
    # The surveyed buildings behind each cell. A cell with no CBECS value has no count and no test.
    assert row.loc[("SmallOffice", "1970 to 1979", "electricity.total"), "cbecs_sample_size"] == 2
    assert row.loc[("Warehouse", "1970 to 1979", "sqft"), "cbecs_sample_size"] == 1
    hospital = row.loc[("Hospital", "1970 to 1979", "electricity.total")]
    assert pd.isna(hospital["cbecs_value"]) and hospital[[*tests, "cbecs_sample_size"]].isna().all()
    ratio = 7000.0 / 300.0
    se = np.sqrt(0.5 * ((8000.0 / 400.0 - ratio) ** 2 + (13000.0 / 500.0 - ratio) ** 2))
    office = row.loc[("SmallOffice", "1970 to 1979", "electricity.total")]
    assert office["cbecs_eui"] == pytest.approx(ratio * KBTU_PER_KWH, rel=1e-9)
    assert office["cbecs_eui_ci95_low"] == pytest.approx((ratio - 1.96 * se) * KBTU_PER_KWH, rel=1e-9)
    assert office["cbecs_eui_ci95_high"] == pytest.approx((ratio + 1.96 * se) * KBTU_PER_KWH, rel=1e-9)
    # The cell with one surveyed building, and the floor area rows, have none.
    for key in (("Warehouse", "1970 to 1979", "electricity.total"), ("SmallOffice", "1970 to 1979", "sqft")):
        assert row.loc[key, ["cbecs_eui_ci95_low", "cbecs_eui_ci95_high"]].isna().all(), key
    assert pd.notna(row.loc[("Warehouse", "1970 to 1979", "electricity.total"), "cbecs_ci95_low"])
    # No CBECS: the same columns, blank.
    alone = annual.build_pair_comparison(cs, None, "vintage")
    assert list(alone.columns) == list(comp.columns)
    assert alone[["cbecs_eui_ci95_low", "cbecs_eui_ci95_high", *tests, "cbecs_sample_size"]].isna().all().all()


def test_multi_fuel_record_splits_its_area_and_counts_district_once():
    yes = {c: ["No"] * 3 for c in hf.CBECS_FUEL_COLS}
    yes["Natural gas used for main heating"] = ["Yes", "Yes", "No"]
    yes["Electricity used for main heating"] = ["No", "Yes", "No"]
    yes["District steam used for main heating"] = ["No", "No", "Yes"]
    yes["District hot water used for main heating"] = ["No", "No", "Yes"]
    df = pd.DataFrame(yes)
    df[hf.CBECS_HEATED_COL] = "Yes"
    df["weight"] = 1.0
    df[hf.SQFT_COL] = [100.0, 100.0, 100.0]
    df[hf.BLDG_TYPE_COL] = "Office"
    df[hf.DIV_COL] = "Pacific"
    long, prov = hf.cbecs_heating_fuel(df)
    assert prov["multiple_fuels"] == 1                       # record 2 only: steam + hot water is one fuel
    nat = long[(long.btype == "All") & (long.dimension == "none")].set_index("fuel")
    # every canonical fuel is present in every cell, at zero where none was used,
    # so the page can show a numeric difference instead of a "cannot represent" tag
    assert nat["area"].to_dict() == {"Natural gas": 150.0, "Electricity": 50.0, "District heating": 100.0,
                                     "Fuel oil": 0.0, "Propane": 0.0, "Wood": 0.0}
    assert abs(nat["area_share_pct"].sum() - 100.0) < 1e-9    # still a partition
    assert nat["n"].to_dict() == {"Natural gas": 2.0, "Electricity": 1.0, "District heating": 1.0,
                                  "Fuel oil": 0.0, "Propane": 0.0, "Wood": 0.0}
    assert (nat["cell_n"] == 3.0).all()                        # three buildings, each counted once


def test_national_comstock_fuel_counts_are_distinct_models(monkeypatch):
    # One of the gas models has weight in two census divisions. It is in a cell
    # of each division, and it is one model in the national rows.
    cells = pd.DataFrame({
        "btype_col": ["SmallOffice"] * 3, "division": ["Pacific", "Mountain", "Pacific"],
        "fuel_raw": ["NaturalGas", "NaturalGas", "Electricity"],
        "area": [100.0, 50.0, 30.0], "n": [2, 2, 1]})
    models = pd.DataFrame({"btype_col": ["SmallOffice"] * 2, "fuel_raw": ["NaturalGas", "Electricity"],
                           "n": [3, 1]})
    monkeypatch.setattr(hf.athena, "baseline_where", lambda *a, **k: "upgrade = 0")
    monkeypatch.setattr(hf.athena, "query",
                        lambda sql, no_cache=False, label="": (models if " models " in label else cells).copy())
    out = hf.comstock_heating_fuel("rel_md_agg_national", "r1")

    def row(btype, dim, cat, fuel):
        return out[(out["btype"] == btype) & (out["dimension"] == dim)
                   & (out["category"] == cat) & (out["fuel"] == fuel)].iloc[0]

    for btype in ("All", "SmallOffice"):
        gas = row(btype, "none", "National", "Natural gas")
        assert (gas["n"], gas["cell_n"]) == (3, 4)             # not 4 and 5, the sum of the division cells
        assert gas["area"] == 150.0 and abs(gas["area_share_pct"] - 100.0 * 150 / 180) < 1e-9
        assert row(btype, "none", "National", "Wood")["n"] == 0
        pacific = row(btype, "census_division", "Pacific", "Natural gas")
        assert (pacific["n"], pacific["cell_n"]) == (2, 3)     # a division counts each model that is in it
        assert row(btype, "census_division", "Mountain", "Natural gas")["cell_n"] == 2
