"""Read-only: seasonal lift and night load, ComStock vs meters, from the published AMI profile table.

Usage: python ami_season.py <package folder>/data     (the folder with ami_hourly_profiles.csv)

"Lift" is the weekday daily energy of a season minus that of the shoulder season, per type and region. The
seasons are the region's own month lists in ami_regions.csv. The release label "2026 R1" is fixed below.
"""
import sys

import numpy as np
import pandas as pd

pd.set_option("display.width", 250, "display.max_rows", 300, "display.max_columns", 40)
d = pd.read_csv(sys.argv[1] + "/ami_hourly_profiles.csv", low_memory=False)
d = d[d["release"] == "2026 R1"]
eu = [c for c in d.columns if c.startswith("comstock_") and c.endswith("_kwh_per_ft2")
      and c not in ("comstock_kwh_per_ft2", "comstock_annual_kwh_per_ft2")]

# daily energy per ft2 (Wh/ft2-day) by season, weekdays
wk = d[d["day_type"] == "Weekday"]
daily = wk.groupby(["building_type", "region", "season"])[["comstock_kwh_per_ft2", "ami_kwh_per_ft2"] + eu].sum() * 1000
cs = daily["comstock_kwh_per_ft2"].unstack("season")
am = daily["ami_kwh_per_ft2"].unstack("season")
t = pd.DataFrame({
    "cs_shoulder": cs["Shoulder"], "ami_shoulder": am["Shoulder"],
    "cs_summer_lift": cs["Summer"] - cs["Shoulder"], "ami_summer_lift": am["Summer"] - am["Shoulder"],
    "cs_winter_lift": cs["Winter"] - cs["Shoulder"], "ami_winter_lift": am["Winter"] - am["Shoulder"],
})
t["shoulder_ratio"] = t["cs_shoulder"] / t["ami_shoulder"]
t["cs_summer_lift_pct"] = 100 * t["cs_summer_lift"] / t["cs_shoulder"]
t["ami_summer_lift_pct"] = 100 * t["ami_summer_lift"] / t["ami_shoulder"]
t["cs_winter_lift_pct"] = 100 * t["cs_winter_lift"] / t["cs_shoulder"]
t["ami_winter_lift_pct"] = 100 * t["ami_winter_lift"] / t["ami_shoulder"]
print("== weekday daily energy, Wh/ft2-day: shoulder level and seasonal lift, by type x region")
print(t.round(1).to_string())

print("\n== medians over regions, by building type")
g = t.groupby("building_type")[["shoulder_ratio", "cs_summer_lift_pct", "ami_summer_lift_pct",
                                "cs_winter_lift_pct", "ami_winter_lift_pct"]].median()
g["n_regions"] = t.groupby("building_type").size()
print(g.round(1).to_string())
print("\ncells where the ComStock summer lift (pct of shoulder) is above the metered one:",
      int((t["cs_summer_lift_pct"] > t["ami_summer_lift_pct"]).sum()), "of", len(t))
print("median summer lift, pct of shoulder: ComStock", round(t["cs_summer_lift_pct"].median(), 1),
      "| meters", round(t["ami_summer_lift_pct"].median(), 1))
print("cells where the ComStock winter lift is above the metered one:",
      int((t["cs_winter_lift_pct"] > t["ami_winter_lift_pct"]).sum()), "of", len(t))
print("median winter lift, pct of shoulder: ComStock", round(t["cs_winter_lift_pct"].median(), 1),
      "| meters", round(t["ami_winter_lift_pct"].median(), 1))

# night load (hours 0-4), shoulder weekdays, W/ft2
n = wk[(wk["season"] == "Shoulder") & (wk["hour"] <= 4)]
night = n.groupby(["building_type", "region"])[["comstock_kwh_per_ft2", "ami_kwh_per_ft2"] + eu].mean() * 1000
night["ratio"] = night["comstock_kwh_per_ft2"] / night["ami_kwh_per_ft2"]
print("\n== night load 00:00-05:00, shoulder weekdays, W/ft2: medians over regions")
gn = night.groupby("building_type").median()
gn = gn.rename(columns={c: c.replace("comstock_", "").replace("_kwh_per_ft2", "") for c in gn.columns})
print(gn.round(3).to_string())

# midday load (hours 10-15), shoulder weekdays
m = wk[(wk["season"] == "Shoulder") & (wk["hour"].between(10, 15))]
mid = m.groupby(["building_type", "region"])[["comstock_kwh_per_ft2", "ami_kwh_per_ft2"]].mean() * 1000
mid["ratio"] = mid["comstock_kwh_per_ft2"] / mid["ami_kwh_per_ft2"]
print("\n== midday load 10:00-16:00, shoulder weekdays, W/ft2: medians over regions")
print(mid.groupby("building_type").median().round(3).to_string())

# summer weekday midday
s = wk[(wk["season"] == "Summer") & (wk["hour"].between(12, 17))]
sm = s.groupby(["building_type", "region"])[["comstock_kwh_per_ft2", "ami_kwh_per_ft2"]].mean() * 1000
sm["ratio"] = sm["comstock_kwh_per_ft2"] / sm["ami_kwh_per_ft2"]
print("\n== summer weekday afternoon 12:00-18:00, W/ft2: medians over regions")
print(sm.groupby("building_type").median().round(3).to_string())
