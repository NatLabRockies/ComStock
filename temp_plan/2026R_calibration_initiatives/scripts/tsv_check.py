"""Read-only: check sampling-table facts in a ComStock tsvs zip.

Usage: python tsv_check.py <repo>/sampling/tsvs/tsvs-v34.zip

Prints the expected operating hours, the thermostat tables, night fan operation, economizer faults, lighting
and plug-load base levels, the refrigeration switch, kitchen types, the HVAC system types and the building
subtypes (data centers in offices, restaurant share of strip malls).
"""
import io
import sys
import zipfile

import pandas as pd

pd.set_option("display.width", 250, "display.max_rows", 300, "display.max_columns", 60)
z = zipfile.ZipFile(sys.argv[1])
prefix = sorted(z.namelist())[0].split("/")[0]


def load(name):
    df = pd.read_csv(io.BytesIO(z.read(f"{prefix}/{name}.tsv")), sep="\t", dtype=str)
    deps = [c for c in df.columns if c.startswith("Dependency=")]
    opts = [c for c in df.columns if c.startswith("Option=")]
    df[opts] = df[opts].astype(float)
    df = df.rename(columns={c: c.split("=", 1)[1] for c in deps + opts})
    return df, [c.split("=", 1)[1] for c in deps], [c.split("=", 1)[1] for c in opts]


print("== expected weekday / weekend operating duration (h) by building type")
for day in ("weekday", "weekend"):
    st, _, st_opts = load(f"{day}_start_time")
    du, du_deps, du_opts = load(f"{day}_duration")
    out = {}
    for _, r in st.iterrows():
        bt = r["building_type"]
        tot, mx = 0.0, 0.0
        for s in st_opts:
            p = r[s]
            if p <= 0:
                continue
            row = du[(du["building_type"] == bt) & (du[f"{day}_start_time"] == s)]
            if row.empty:
                continue
            row = row.iloc[0]
            tot += p * sum(row[o] * float(o) for o in du_opts)
            mx = max(mx, max((float(o) for o in du_opts if row[o] > 0), default=0.0))
        out[bt] = (round(tot, 1), mx)
    print(day, out)

print("\n== thermostat tables: share 999 (not sampled), share with delta 0, modal value")
for name in ("hvac_tst_clg_sp_f", "hvac_tst_htg_sp_f", "hvac_tst_clg_delta_f", "hvac_tst_htg_delta_f"):
    df, deps, opts = load(name)
    rows = {}
    for _, r in df.iterrows():
        real = {o: r[o] for o in opts if o != "999" and r[o] > 0}
        mode = max(real, key=real.get) if real else "-"
        rows[r["building_type"]] = {"p999": r["999"], "p0": r.get("0", float("nan")), "mode": mode,
                                    "p_mode": real.get(mode, float("nan"))}
    print(name)
    print(pd.DataFrame(rows).T.to_string())

print("\n== hvac_night_variability: distinct rows by building type")
df, deps, opts = load("hvac_night_variability")
print(df.groupby(["building_type"] + opts).size().rename("n_system_types").reset_index().to_string())

print("\n== economizer faults: distinct probability rows")
for name in ("fault_economizer_db_limit", "fault_economizer_damper_fully_closed"):
    df, deps, opts = load(name)
    print(name, df[opts].round(3).drop_duplicates().to_dict("records")[:4])

print("\n== lighting and plug base-to-peak ratio types by building type (non-zero options)")
for name in ("ltg_sch_base_peak_ratio_type", "plugload_sch_base_peak_ratio_type"):
    df, deps, opts = load(name)
    for _, r in df.iterrows():
        print(name[:8], r["building_type"], {o.split("_bpr_")[-1] if "_bpr_" in o else o: round(r[o], 3)
                                             for o in opts if r[o] > 0})

print("\n== include_refrigeration_technology_level")
df, deps, opts = load("include_refrigeration_technology_level")
print(df.to_string())

print("\n== cook_dining_type: share of the option 'None' or 'NA' by building type")
df, deps, opts = load("cook_dining_type")
none_opts = [o for o in opts if o.lower() in ("none", "na")]
print("none-like options:", none_opts)
for _, r in df.iterrows():
    print(r["building_type"], {o: round(r[o], 2) for o in none_opts}, "| kitchen types:",
          round(sum(r[o] for o in opts if o not in none_opts), 2))

print("\n== hvac_system_type options")
df, deps, opts = load("hvac_system_type")
print(opts)

print("\n== building_subtype: non-zero options by building type")
df, deps, opts = load("building_subtype")
for _, r in df.iterrows():
    print(r["building_type"], {o: round(r[o], 3) for o in opts if r[o] > 0})

print("\ntables in the zip:", len([n for n in z.namelist() if n.endswith(".tsv")]))
