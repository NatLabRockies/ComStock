"""Read-only: weekend against weekday energy, ComStock vs meters.

Usage: python ami_weekend.py <package folder>/data     (the folder with ami_hourly_profiles.csv)

The release label "2026 R1" is fixed below.
"""
import sys

import pandas as pd

pd.set_option("display.width", 250, "display.max_rows", 300, "display.max_columns", 40)
d = pd.read_csv(sys.argv[1] + "/ami_hourly_profiles.csv", low_memory=False)
d = d[d["release"] == "2026 R1"]
eu = ["comstock_cooling_kwh_per_ft2", "comstock_heating_kwh_per_ft2", "comstock_fans_kwh_per_ft2"]
daily = d.groupby(["building_type", "region", "season", "day_type"])[
    ["comstock_kwh_per_ft2", "ami_kwh_per_ft2"] + eu].sum() * 1000
# mean over the three seasons, then weekend / weekday
m = daily.groupby(["building_type", "region", "day_type"]).mean().unstack("day_type")
t = pd.DataFrame({
    "cs_wknd_over_wkdy": m[("comstock_kwh_per_ft2", "Weekend")] / m[("comstock_kwh_per_ft2", "Weekday")],
    "ami_wknd_over_wkdy": m[("ami_kwh_per_ft2", "Weekend")] / m[("ami_kwh_per_ft2", "Weekday")],
    "cs_hvac_wknd_over_wkdy": (m[(eu[0], "Weekend")] + m[(eu[1], "Weekend")] + m[(eu[2], "Weekend")])
    / (m[(eu[0], "Weekday")] + m[(eu[1], "Weekday")] + m[(eu[2], "Weekday")]),
    "level_wkdy": m[("comstock_kwh_per_ft2", "Weekday")] / m[("ami_kwh_per_ft2", "Weekday")],
    "level_wknd": m[("comstock_kwh_per_ft2", "Weekend")] / m[("ami_kwh_per_ft2", "Weekend")],
})
print("== weekend daily energy as a share of weekday daily energy (mean of the three seasons)")
g = t.groupby("building_type").median()
g["cells_cs_above_ami"] = (t["cs_wknd_over_wkdy"] > t["ami_wknd_over_wkdy"]).groupby("building_type").sum()
g["n"] = t.groupby("building_type").size()
print(g.round(2).to_string())
print("\nPrimarySchool by region")
print(t.loc["PrimarySchool"].round(2).to_string())
