# ComStock™, Copyright (c) 2025 Alliance for Sustainable Energy, LLC. All rights reserved.
# See top level LICENSE.txt file for license terms.
"""CBECS-side aggregation of the results dashboard. No Athena, no files."""

import numpy as np
import pandas as pd

from comstockpostproc.results_dashboard import annual, heating_fuel as hf
from comstockpostproc.results_dashboard.jackknife import grouped_totals_with_ci

REP = "Unknown Eligibility and Nonresponse Adjusted Replicate Weight {}"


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
