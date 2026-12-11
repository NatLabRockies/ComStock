"""Read-only: absolute seasonal lifts and ComStock end uses by season, from the published AMI profile table.

Usage: python ami_season2.py <package folder>/data     (the folder with ami_hourly_profiles.csv)

Also prints the annual level by type, the primary-school detail by region, and the meters' 80% relative
uncertainty by type and region. The release label "2026 R1" is fixed below.
"""
import sys

import pandas as pd

pd.set_option("display.width", 250, "display.max_rows", 300, "display.max_columns", 40)
d = pd.read_csv(sys.argv[1] + "/ami_hourly_profiles.csv", low_memory=False)
d = d[d["release"] == "2026 R1"]
eu = [c for c in d.columns if c.startswith("comstock_") and c.endswith("_kwh_per_ft2")
      and c not in ("comstock_kwh_per_ft2", "comstock_annual_kwh_per_ft2")]
short = {c: c.replace("comstock_", "").replace("_kwh_per_ft2", "") for c in eu}
wk = d[d["day_type"] == "Weekday"]
daily = wk.groupby(["building_type", "region", "season"])[["comstock_kwh_per_ft2", "ami_kwh_per_ft2"] + eu].sum() * 1000
cs = daily["comstock_kwh_per_ft2"].unstack("season")
am = daily["ami_kwh_per_ft2"].unstack("season")

sl_c, sl_a = cs["Summer"] - cs["Shoulder"], am["Summer"] - am["Shoulder"]
wl_c, wl_a = cs["Winter"] - cs["Shoulder"], am["Winter"] - am["Shoulder"]
print("absolute summer lift: ComStock above meters in", int((sl_c > sl_a).sum()), "of", len(sl_c),
      "| median ComStock", round(sl_c.median(), 1), "meters", round(sl_a.median(), 1), "Wh/ft2-day")
print("absolute winter lift: ComStock above meters in", int((wl_c > wl_a).sum()), "of", len(wl_c),
      "| median ComStock", round(wl_c.median(), 1), "meters", round(wl_a.median(), 1), "Wh/ft2-day")
by = pd.DataFrame({"summer_cs_gt_ami": (sl_c > sl_a), "winter_cs_gt_ami": (wl_c > wl_a)}).groupby("building_type").sum()
by["n"] = sl_c.groupby("building_type").size()
by["med_summer_lift_cs"] = sl_c.groupby("building_type").median().round(1)
by["med_summer_lift_ami"] = sl_a.groupby("building_type").median().round(1)
by["med_winter_lift_cs"] = wl_c.groupby("building_type").median().round(1)
by["med_winter_lift_ami"] = wl_a.groupby("building_type").median().round(1)
print(by.to_string())

print("\n== annual level, ComStock / meters, by type: median and range over regions")
ann = d.groupby(["building_type", "region"])[["comstock_annual_kwh_per_ft2", "ami_annual_kwh_per_ft2"]].first()
ann["ratio"] = ann["comstock_annual_kwh_per_ft2"] / ann["ami_annual_kwh_per_ft2"]
print(ann.groupby("building_type")["ratio"].agg(["median", "min", "max", "size"]).round(2).to_string())

print("\n== ComStock weekday end uses by season, Wh/ft2-day, median over regions")
e = daily[eu].rename(columns=short)
for col in ("cooling", "heating", "fans", "interior_equipment", "interior_lighting", "refrigeration", "water_systems",
            "exterior_lighting"):
    u = e[col].unstack("season").groupby("building_type").median()
    print(col)
    print(u.round(1).T.to_string())

print("\n== PrimarySchool, weekday Wh/ft2-day by region and season: total, meters, and ComStock end uses")
p = daily.loc["PrimarySchool"].rename(columns=short).rename(columns={"comstock_kwh_per_ft2": "comstock",
                                                                     "ami_kwh_per_ft2": "meters"})
print(p[["comstock", "meters", "cooling", "heating", "fans", "interior_equipment", "interior_lighting",
         "refrigeration", "water_systems", "exterior_lighting"]].round(1).to_string())

print("\n== median 80 pct relative uncertainty of the metered profile, by type (median over regions and hours)")
unc = d.groupby(["building_type", "region"])["ami_relative_uncertainty_80pct"].median().unstack("region")
print(unc.round(2).to_string())
