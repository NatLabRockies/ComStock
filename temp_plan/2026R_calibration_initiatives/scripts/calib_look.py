"""Read-only look at the published comparison package: where ComStock differs most from CBECS and the meters.

Usage: python calib_look.py <package folder> <step> [parameter ids for paramvals, comma separated]
Steps: layout, national, types, bytype, sqft, ami, fuel2, enduse, params, paramvals, eui.

The package folder is the release's `comparison_plots/` folder (it holds `data/*.csv`). The step `fuel` is an
early draft of `fuel2`; use `fuel2`. The releases are selected by "2026" and "2025" in their labels.
"""
import sys
from pathlib import Path

import pandas as pd

pd.set_option("display.width", 250, "display.max_rows", 400, "display.max_columns", 30)
sys.stdout.reconfigure(encoding="utf-8")  # the parameter units hold non-ASCII characters
data = Path(sys.argv[1]) / "data"
step = sys.argv[2] if len(sys.argv) > 2 else "layout"

a = pd.read_csv(data / "annual_vs_cbecs.csv")
if step == "layout":
    print("releases:", a["release"].unique())
    print("breakdowns:", a["breakdown"].unique())
    print("value types:", a["cbecs_value_type"].unique())
    print("metrics:", sorted(a["metric"].unique()))
    for b in a["breakdown"].unique():
        print(b, "->", list(a.loc[a["breakdown"] == b, "category"].unique())[:25])
    for name in ("heating_fuel_shares.csv", "eui_distributions.csv", "ami_shape_by_region.csv"):
        d = pd.read_csv(data / name)
        print("==", name, len(d))
        for c in d.columns:
            if d[c].dtype == object and d[c].nunique() < 40:
                print("  ", c, list(d[c].unique()))
    sys.exit(0)

rel = [r for r in a["release"].unique() if "2026" in r][0]
old = [r for r in a["release"].unique() if "2025" in r][0]
cols = ["category", "metric", "comstock_value", "cbecs_value", "cbecs_rse_pct", "pct_difference",
        "within_cbecs_ci95", "eui_pct_difference"]


def table(breakdown, metrics=None, release=rel):
    d = a[(a["release"] == release)].copy()
    if breakdown == "national":
        d = d[(d["breakdown"] == "building_type") & (d["category"] == "All")]
    else:
        d = d[(d["breakdown"] == breakdown) & (d["category"] != "All")]
    if metrics is not None:
        d = d[d["metric"].isin(metrics)]
    d["diff"] = d["comstock_value"] - d["cbecs_value"]
    return d


if step == "national":
    d = table("national")
    d = d.reindex(d["diff"].abs().sort_values(ascending=False, na_position="last").index)
    r3 = table("national", release=old).set_index("metric")
    d["r3_pct"] = d["metric"].map(r3["pct_difference"])
    d["r3_comstock"] = d["metric"].map(r3["comstock_value"])
    print(d[["metric", "cbecs_value_type", "comstock_value", "r3_comstock", "cbecs_value", "cbecs_rse_pct",
             "pct_difference", "r3_pct", "within_cbecs_ci95", "diff"]].round(1).to_string(index=False))

if step == "types":
    for m in ("electricity.total", "natural_gas.total"):
        d = table("building_type", [m])
        d = d.reindex(d["diff"].abs().sort_values(ascending=False).index)
        r3 = table("building_type", [m], release=old).set_index("category")["pct_difference"]
        d["r3_pct"] = d["category"].map(r3)
        print("==", m)
        print(d[["category", "comstock_value", "cbecs_value", "cbecs_rse_pct", "pct_difference", "r3_pct",
                 "within_cbecs_ci95", "diff"]].round(1).to_string(index=False))
    for b in [x for x in a["breakdown"].unique() if x not in ("national", "building_type")]:
        d = table(b, ["electricity.total", "natural_gas.total"])
        print("==", b)
        print(d[["category", "metric", "comstock_value", "cbecs_value", "pct_difference", "within_cbecs_ci95",
                 "diff"]].round(1).to_string(index=False))

if step == "bytype":
    # Totals by building type that the `types` and `enduse` steps do not print.
    for m in ("site_energy.cbecs_fuels", "district_heating.total", "all_fuel.heating", "all_fuel.water_systems"):
        d = table("building_type", [m])
        r3 = table("building_type", [m], release=old).set_index("category")["pct_difference"]
        d["r3_pct"] = d["category"].map(r3)
        print("==", m, "(TBtu)")
        print(d[["category", "comstock_value", "cbecs_value", "cbecs_rse_pct", "pct_difference", "r3_pct",
                 "within_cbecs_ci95", "diff"]].round(1).to_string(index=False))
    f = pd.read_csv(data / "heating_fuel_shares.csv")
    p = f[f["breakdown"] == "national"].pivot_table(index=["building_type", "fuel"], columns="dataset",
                                                    values="share_pct")
    g = p.xs("District heating", level="fuel").round(1)
    g["r1_minus_cbecs"] = g["ComStock 2026 R1"] - g["CBECS 2018"]
    print("\nshare of heated floor area with district heating as the main heating fuel:")
    print(g.to_string())

if step == "sqft":
    for b in ("vintage", "size_bin", "census_division", "building_type"):
        d = table(b, ["sqft", "electricity.total", "natural_gas.total", "electricity.cooling"])
        p = d.pivot_table(index="category", columns="metric", values=["pct_difference", "eui_pct_difference"],
                          sort=False)
        s = d[d["metric"] == "sqft"].set_index("category")
        p[("share", "comstock_sqft_pct")] = 100 * s["comstock_value"] / s["comstock_value"].sum()
        p[("share", "cbecs_sqft_pct")] = 100 * s["cbecs_value"] / s["cbecs_value"].sum()
        print("==", b)
        print(p.round(1).to_string())

if step == "ami":
    s = pd.read_csv(data / "ami_shape_by_region.csv")
    for r in (rel, old):
        d = s[s["release"] == r]
        g = d.groupby("building_type").agg(regions=("region", "nunique"),
                                           shape_diff_median=("shape_difference_pct", "median"),
                                           shape_diff_max=("shape_difference_pct", "max"),
                                           base_pp_median=("base_to_peak_difference_pp", "median"),
                                           base_pp_min=("base_to_peak_difference_pp", "min"),
                                           base_pp_max=("base_to_peak_difference_pp", "max"),
                                           cs_base=("comstock_base_to_peak_pct", "median"),
                                           ami_base=("ami_base_to_peak_pct", "median"))
        print("==", r)
        print(g.round(1).to_string())
        print("all cells: shape diff median", round(d["shape_difference_pct"].median(), 2), "mean",
              round(d["shape_difference_pct"].mean(), 2), "| base-to-peak pp median",
              round(d["base_to_peak_difference_pp"].median(), 2), "| cells with ComStock base lower:",
              int((d["base_to_peak_difference_pp"] < 0).sum()), "of", len(d))
    h = pd.read_csv(data / "ami_hourly_profiles.csv")
    d = h[h["release"] == rel].drop_duplicates(["region", "building_type"])
    d = d.assign(level_pct=100 * (d["comstock_annual_kwh_per_ft2"] / d["ami_annual_kwh_per_ft2"] - 1))
    print("\nannual kWh/ft2 level, ComStock vs meters (percent), by type x region:")
    print(d.pivot(index="building_type", columns="region", values="level_pct").round(0).to_string())

if step == "fuel":
    f = pd.read_csv(data / "heating_fuel_shares.csv")
    d = f[(f["breakdown"] == f["breakdown"].unique()[0])]
    print(f["breakdown"].unique(), f["dataset"].unique())
    nat = f[(f["breakdown"] == "national")] if "national" in set(f["breakdown"]) else d
    allb = nat[nat["building_type"].isin(["All", "all", "All building types"])] if nat["building_type"].isin(
        ["All", "all", "All building types"]).any() else nat
    print(allb.pivot_table(index=["building_type", "fuel"], columns="dataset", values="share_pct").round(1)
          .head(120).to_string())

if step == "fuel2":
    f = pd.read_csv(data / "heating_fuel_shares.csv")
    nat = f[(f["breakdown"] == "national")]
    p = nat.pivot_table(index=["building_type", "fuel"], columns="dataset", values="share_pct")
    print(p.loc["All"].round(1).to_string())
    e = p.xs("Electricity", level="fuel").round(1)
    e["r1_minus_cbecs"] = e["ComStock 2026 R1"] - e["CBECS 2018"]
    print("\nshare of heated floor area with electricity as the main heating fuel:")
    print(e.to_string())
    g = p.xs("Natural gas", level="fuel").round(1)
    g["r1_minus_cbecs"] = g["ComStock 2026 R1"] - g["CBECS 2018"]
    print("\nnatural gas:")
    print(g.to_string())
    d = a[(a["release"] == rel) & (a["metric"] == "sqft") & (a["category"] != "All")]
    print("\nfloor area rows outside the CBECS 95% interval:")
    print(d[d["within_cbecs_ci95"] == False][["breakdown", "category", "pct_difference", "cbecs_rse_pct"]]  # noqa: E712
          .round(1).to_string(index=False))
    print("floor area rows inside:", int((d["within_cbecs_ci95"] == True).sum()), "of", len(d))  # noqa: E712

if step == "enduse":
    ms = ["electricity.cooling", "electricity.heating", "electricity.fans", "electricity.interior_lighting",
          "electricity.interior_equipment", "electricity.refrigeration", "electricity.water_systems",
          "natural_gas.heating", "natural_gas.water_systems", "natural_gas.interior_equipment"]
    d = table("building_type", ms)
    print("== ComStock minus CBECS (EIA end-use estimates), TBtu")
    print(d.pivot_table(index="category", columns="metric", values="diff", sort=False)[ms].round(0).to_string())
    print("== percent difference")
    print(d.pivot_table(index="category", columns="metric", values="pct_difference", sort=False)[ms].round(0)
          .to_string())
    print("== ComStock TBtu")
    print(d.pivot_table(index="category", columns="metric", values="comstock_value", sort=False)[ms].round(0)
          .to_string())
    r = table("building_type", ms, release=old)
    print("== 2025 R3 ComStock TBtu")
    print(r.pivot_table(index="category", columns="metric", values="comstock_value", sort=False)[ms].round(0)
          .to_string())

if step == "params":
    defs = pd.read_csv(data / "design_parameter_definitions.csv")
    print(defs[["parameter", "name", "group", "unit", "weighted_by"]].to_string(index=False))
    p = pd.read_csv(data / "design_parameters.csv")
    print({c: list(p[c].unique())[:20] for c in ("release", "breakdown")})
    d = p[(p["release"] == rel) & (p["breakdown"] == p["breakdown"].unique()[0])]
    print(d["category"].unique()[:20])

if step == "paramvals":
    p = pd.read_csv(data / "design_parameters.csv")
    wanted = sys.argv[3].split(",")
    for r in (rel, old):
        d = p[(p["release"] == r) & (p["breakdown"] == "national") & (p["parameter"].isin(wanted))]
        d = d.drop_duplicates(["building_type", "parameter"])
        print("==", r)
        print(d.pivot_table(index="building_type", columns="parameter", values="mean", sort=False)[wanted].round(2)
              .to_string())

if step == "eui":
    e = pd.read_csv(data / "eui_distributions.csv")
    print({c: list(e[c].unique())[:12] for c in ("dataset", "breakdown", "fuel", "weighting")})
    # In the building_type breakdown the type is in `category` and `building_type` is "All".
    d = e[(e["breakdown"] == "building_type") & (e["building_type"] == "All")]
    cs_new = [x for x in e["dataset"].unique() if "2026" in x][0]
    cs_old = [x for x in e["dataset"].unique() if "2025" in x][0]
    for fuel in e["fuel"].unique():
        for w in e["weighting"].unique():
            x = d[(d["fuel"] == fuel) & (d["weighting"] == w)]
            p = x.pivot(index="category", columns="dataset", values=["p25", "p50", "p75", "mean"])
            print("==", fuel, w, "(kBtu/ft2 per year)")
            print(p.round(0).to_string())
            t = p.drop(index="All", errors="ignore")
            for cs in (cs_new, cs_old):
                above = t.index[t["p25"][cs] > t["p50"]["CBECS 2018"]]
                print(f"{cs}: 25th percentile above the CBECS median in {len(above)} of {len(t)} types:",
                      ", ".join(above))
