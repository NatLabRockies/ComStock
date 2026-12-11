"""Read-only: CBECS 2018 building characteristics by ComStock building type.

Usage: python cbecs_inputs.py "<path>/CBECS wide.csv"

'CBECS wide.csv' is written by comstockpostproc's CBECS loader to postprocessing/output/CBECS 2018/.
Shares are of floor area (weight x ft2) unless the column name says bldgs (weight only).
Do not read htg_not_reduced / clg_not_reduced as "no setback": they mix "Not applicable" with "None".
"""
import sys

import numpy as np
import pandas as pd

pd.set_option("display.width", 260, "display.max_rows", 200, "display.max_columns", 40)
w = pd.read_csv(sys.argv[1], low_memory=False)
w = w[w["in.comstock_building_type"] != "Other"].copy()
w["type"] = w["in.comstock_building_type"]
w["area_w"] = w["weight"] * w["in.sqft..ft2"]


def num(s):
    return pd.to_numeric(s, errors="coerce")


def wmean(g, col, wt="area_w", na_zero=False):
    x = num(g[col])
    if na_zero:
        x = x.fillna(0)
    ok = x.notna()
    return np.average(x[ok], weights=g.loc[ok, wt]) if ok.any() else np.nan


def share(g, mask, wt="area_w"):
    return 100 * g.loc[mask, wt].sum() / g[wt].sum()


rows = {}
groups = list(w.groupby("type")) + [("All ComStock types", w)]
for t, g in groups:
    cool = num(g["Percent cooled"])
    occ = num(g["Percent occupancy"])
    rows[t] = {
        "n": len(g),
        "area_cooled_pct": wmean(g, "Percent cooled", na_zero=True),
        "bldgs_100pct_cooled": share(g, cool == 100, "weight"),
        "bldgs_no_cooling": share(g, cool.isna(), "weight"),
        "area_heated_pct": wmean(g, "Percent heated", na_zero=True),
        "hrs_per_week_area": wmean(g, "Total hours open per week"),
        "hrs_per_week_bldg": wmean(g, "Total hours open per week", "weight"),
        "open24_area_pct": share(g, g["Open 24 hours a day"] == "Yes"),
        "lt12_months_area_pct": share(g, num(g["Months in use"]) < 12),
        "occupancy_mean_pct": wmean(g, "Percent occupancy"),
        "occ_below90_area_pct": share(g, occ < 90),
        "lit_off_hours_pct": wmean(g, "Percent lit off hours", na_zero=True),
    }
a = pd.DataFrame(rows).T
print(a.round(1).to_string())

rows = {}
for t, g in groups:
    rows[t] = {
        "any_refrig": share(g, g["Any refrigeration"] == "Yes"),
        "walk_in": share(g, g["Walk-in refrigerators/freezers"] == "Yes"),
        "cases": share(g, (g["Open refrigerator/freezer cases or cabinets"] == "Yes")
                       | (g["Closed refrigerator/freezer cases or cabinets"] == "Yes")),
        "cold_storage": share(g, g["Large cold storage areas"] == "Yes"),
        "servers": share(g, g["Servers"] == "Yes"),
        "data_center": share(g, g["Data center"] == "Yes"),
        "BAS": share(g, g["Building automation system (BAS)"] == "Yes"),
        "VAV": share(g, g["Variable air volume (VAV) system"] == "Yes"),
        "economizer": share(g, g["Economizer cycle"] == "Yes"),
        "htg_programmable": share(g, g["How reduce heating"].str.startswith("Setting a programmable")),
        "htg_manual_or_onoff": share(g, g["How reduce heating"].str.startswith(("Manually", "Turning"))),
        "htg_not_reduced": share(g, g["How reduce heating"].isin(["Not applicable", "None of these methods"])),
        "clg_not_reduced": share(g, g["How reduce A/C"].isin(["Not applicable", "None of these methods"])),
    }
print("\nshare of floor area (%) in buildings with ...")
print(pd.DataFrame(rows).T.round(0).to_string())
