# ComStock™, Copyright (c) 2025 Alliance for Sustainable Energy, LLC. All rights reserved.
# See top level LICENSE.txt file for license terms.
"""Build a self-contained results dashboard from an assessment directory.

    dashboard.build(<assessment dir>, <dashboard.html>)    # called by cspp.ResultsDashboard
    dashboard.build(<assessment dir>, <comparison_dashboard.html>, release=True)

Reads metrics/*.csv + coverage.json + manifest.json and writes one HTML file with
no external dependencies (charts are hand-rolled SVG). Open it in a recent browser
(it unpacks its data with DecompressionStream: Chrome or Edge 80, Firefox 113,
Safari 16.4 or later); no server needed. The release page is the same assessment
drawn for readers outside the team: see build(). release_package.build() publishes
it with its data files.
"""

from __future__ import annotations

import base64
import gzip
import html
import json
import math
import re
from collections import Counter
from pathlib import Path, PurePath
from urllib.parse import quote

import pandas as pd

from ._version import __version__
from .ami_shapes import REGIONS as AMI_REGION_DEFS
from .ami_shapes import daily_shape_comparison, published_daily_shape
from .distributions import DIST_DIMENSIONS, SIZE_BIN_LABELS, THIN_MODELS
from .measures import MEASURE_SEASONS
from .metrics_def import (
    BLDG_TYPE_TO_SNAKE,
    DIMENSIONS,
    ENDUSE_COLORS,
    ENDUSE_STACK_ORDER,
    ORDERED_CATEGORIES,
)

CBECS_COLOR = "#009E73"
AMI_COLOR = "#CC79A7"   # COLOR_AMI in comstockpostproc

HEADLINE_METRICS = [
    ("electricity.total", "Electricity"),
    ("natural_gas.total", "Natural gas"),
    # the CBECS-comparable site total (the four fuels CBECS surveys); ComStock's
    # all-fuel total has no CBECS counterpart and is shown as ComStock-only
    ("site_energy.cbecs_fuels", "Site energy (CBECS fuels)"),
    ("all_fuel.heating", "Heating (all fuel)"),
    ("electricity.cooling", "Cooling"),
    ("sqft", "Floor area"),
]

# Electricity end uses follow the canonical ENDUSE_STACK_ORDER so this chart reads
# in the same order as the stacked timeseries plots; other fuels follow after.
ANNUAL_END_USES = [
    f"electricity.{e}" for e in ENDUSE_STACK_ORDER
] + [
    "natural_gas.heating", "natural_gas.water_systems", "natural_gas.interior_equipment",
    "fuel_oil.heating", "propane.heating", "district_heating.heating",
]

FUEL_TOTALS_ORDER = [
    "electricity.total", "natural_gas.total", "fuel_oil.total", "propane.total",
    "district_heating.total", "district_cooling.total", "site_energy.cbecs_fuels",
    "site_energy.total",
]


def _clean(v):
    if v is None:
        return None
    if isinstance(v, float) and (math.isnan(v) or math.isinf(v)):
        return None
    try:
        if pd.isna(v):
            return None
    except (TypeError, ValueError):
        pass
    if hasattr(v, "item"):
        v = v.item()
    if isinstance(v, float):
        # Six significant figures is far beyond any displayed precision and
        # roughly halves the embedded payload.
        return float(f"{v:.6g}")
    return v


def _records(df: pd.DataFrame) -> list[dict]:
    return [{k: _clean(v) for k, v in row.items()} for row in df.to_dict("records")]


def _read(path: Path) -> list[dict]:
    return _records(pd.read_csv(path)) if path.exists() else []


def _read_json(path: Path) -> dict:
    """A small sidecar dict, or {} when the leg did not run.

    Returns {} rather than None so the page can test its keys without a null
    guard at every use, and so an assessment produced before this leg existed
    renders the panel's "not computed" state instead of throwing.
    """
    if not path.exists():
        return {}
    try:
        return json.loads(path.read_text(encoding="utf-8"))
    except (ValueError, OSError):
        # This module has no logger; a malformed sidecar must not take the whole
        # build down, and the panel already renders an honest absent state.
        return {}


def _ami_profiles(path: Path, primary: str, keep_all: bool = False) -> list[dict]:
    """Profiles with comparison-run rows slimmed to the columns actually drawn.

    Only the primary run's rows feed the end-use stack; a comparison run
    contributes just its total line, so its eu_* and AMI columns would double
    the embedded payload for nothing.

    keep_all keeps every row whole, in the order of the file: the release page's
    CSV button saves a chart's rows as the published file has them, and that page
    packs them column by column instead (_release_payload).
    """
    df = pd.read_csv(path)
    if keep_all or "run" not in df.columns:
        return _records(df)
    keep = ["run", "building_type", "season", "day_type", "hour",
            "comstock_kwh_per_sf", "comstock_annual_kwh_per_sf"]
    sec = df[df["run"] != primary][[c for c in keep if c in df.columns]]
    return _records(pd.concat([df[df["run"] == primary], sec], ignore_index=True))


# Key columns of the peak-week frames. Read as strings: pandas otherwise reads
# an upgrade column holding only ids and blanks as float, and "4.0" would never
# match the page's "4".
PEAK_STR_COLS = ["basis", "anchor", "season", "week_start", "hour_ts", "upgrade",
                 "set_by", "set_at"]


def _peak_week_frame(path: Path) -> dict:
    """measures_peakweek_<loc>.csv, packed. Several thousand rows of 20-odd
    columns, which as records would repeat every key name on every row."""
    df = pd.read_csv(path, dtype={c: str for c in PEAK_STR_COLS})
    rows = _records(df)
    return _pack_frame(rows, [c for c in PEAK_STR_COLS if c in df.columns],
                       [c for c in df.columns if c not in PEAK_STR_COLS])


def _references_label(payload: dict) -> str:
    """The subtitle's reference list: what was ACTUALLY compared against.

    This used to be the literal string "references: CBECS 2018, AMI {region}",
    which claimed CBECS on every run whether or not one was supplied, and
    rendered "AMI no value" when the AMI leg had not run -- reading as a broken
    field rather than as an absence. Both references are optional, so the line
    has to be built from what happened.
    """
    cov = payload.get("coverage") or {}
    refs = payload.get("manifest", {}).get("references") or {}
    parts = []
    if any("cbecs" in k.lower() for k in refs):
        parts.append("CBECS 2018")
    compared = cov.get("ami_regions_compared") or []
    if compared:
        parts.append(f"AMI {compared[0]}" if len(compared) == 1
                     else f"AMI ({len(compared)} regions)")
    if not parts:
        return "no external reference — ComStock only"
    return "references: " + ", ".join(parts)


def _pack_frame(rows: list[dict], str_cols: list[str], num_cols: list[str]) -> dict:
    """Columnar, dictionary-encoded packing for the one frame big enough to care.

    The design-parameter table is ~40,000 rows. As an array of objects its
    repeated KEY NAMES alone came to about 2.8 MB -- more than the numbers.
    Storing it column-wise, with the five low-cardinality string columns encoded
    as indices into a dictionary, cuts it by roughly two thirds. The dashboard
    rehydrates it once at load into the array of objects the renderer expects,
    so nothing downstream changes.
    """
    if not rows:
        return {}
    dicts, idx, s_out = {}, {}, []
    for c in str_cols:
        vals = sorted({str(r.get(c)) for r in rows if r.get(c) is not None})
        dicts[c] = vals
        idx[c] = {v: i for i, v in enumerate(vals)}
        s_out.append([idx[c].get(str(r.get(c)), -1) for r in rows])
    n_out = []
    for c in num_cols:
        col = []
        for r in rows:
            v = r.get(c)
            if v is None or (isinstance(v, float) and v != v):
                col.append(None)
            else:
                try:
                    col.append(float(f"{float(v):.6g}"))
                except (TypeError, ValueError):
                    col.append(None)
        n_out.append(col)
    return {"n": len(rows), "sCols": str_cols, "nCols": num_cols,
            "dict": dicts, "s": s_out, "v": n_out}


def build_payload(assess: Path, ami_keep_all: bool = False) -> dict:
    """The page's data, from the assessment's files. ami_keep_all: every AMI profile row whole
    (_ami_profiles), for the release page."""
    m = assess / "metrics"
    manifest = json.loads((assess / "manifest.json").read_text(encoding="utf-8"))
    coverage = json.loads((assess / "coverage.json").read_text(encoding="utf-8"))
    # Reference files enter the payload by NAME, not by absolute path. Which
    # reference was used is provenance worth keeping; the path is not, and this
    # HTML is one self-contained file that gets emailed around -- it was
    # carrying "C:/Users/<name>/Documents/..." with it. Stripped here, at the
    # point the payload is built, so the path never reaches the file at all
    # rather than merely being hidden from the rendered page.
    manifest = dict(manifest)
    manifest["references"] = {k: PurePath(str(v)).name
                              for k, v in (manifest.get("references") or {}).items()}
    runs = manifest.get("runs", [])
    primary = manifest.get("primary_run") or (runs[0]["key"] if runs else "run")
    region = manifest.get("region")

    by_dim = {d: _read(m / f"annual_vs_cbecs_by_{d}.csv") for d in DIMENSIONS}
    by_dim = {k: v for k, v in by_dim.items() if v}
    by_pair = {d: _read(m / f"annual_vs_cbecs_by_building_type_and_{d}.csv")
               for d in ("vintage", "census_division", "size_bin")}
    by_pair = {k: v for k, v in by_pair.items() if v}
    fuel_by_dim = {d: _read(m / f"fuel_mix_by_{d}.csv") for d in DIMENSIONS}
    fuel_by_dim = {k: v for k, v in fuel_by_dim.items() if v}

    bt_rows = by_dim.get("building_type", [])
    types = [t for t in ORDERED_CATEGORIES["building_type"]
             if t in {r["category"] for r in bt_rows}]

    return {
        "runs": runs,
        "primaryRun": primary,
        # left to right after CBECS: the driver's list order (manifest
        # display_order), else the manifest's own order
        "displayOrder": manifest.get("display_order") or [r["key"] for r in runs],
        # The comparison run the delta annotations reference. Stated explicitly
        # so a multi-run dashboard does not leave the reader guessing which of
        # several comparison runs the arrows are measured against.
        "deltaRef": manifest.get("delta_ref"),
        "created": manifest.get("created"),
        "toolVersion": __version__,
        "sources": {r["key"]: r["md_table"] for r in runs},
        "manifest": manifest,
        "amiRegion": region,
        "buildingTypes": types,
        "typeToSnake": BLDG_TYPE_TO_SNAKE,
        "byDim": by_dim,
        "byPair": by_pair,
        "fuelByDim": fuel_by_dim,
        "dimensions": {d: {"label": s["label"], "cbecs": s["cbecs"]} for d, s in DIMENSIONS.items()},
        "ordered": ORDERED_CATEGORIES,
        "designParams": _pack_frame(
            _read(m / "design_params.csv"),
            ["run", "btype", "dimension", "category", "metric"],
            ["wmean", "p50", "p10", "p90", "n_models", "coverage_pct"]),
        "designParamsMeta": _read(m / "design_params_meta.csv"),
        # Packed like designParams: the frame is four scopes deep (btype x
        # dimension) so records-per-row JSON would cost several MB for what is
        # really a handful of repeated strings.
        # thin: for the release page's CSV button, which saves the rows as the published file has them.
        "heatingFuel": _pack_frame(
            _read(m / "heating_fuel.csv"),
            ["dataset", "run", "btype", "dimension", "category", "fuel"],
            ["area", "area_share_pct", "n", "cell_n", "thin"]),
        "heatingFuelProv": _read_json(m / "heating_fuel_provenance.json"),
        # Packed like the design-parameter frame. Crossing every breakdown with
        # building type takes this table from ~750 rows to ~8,000, and as an
        # array of objects the repeated key names alone would cost more than the
        # numbers. `kde` and `outliers` are long JSON strings carried only on the
        # pooled rows, so they stay as plain columns rather than being
        # dictionary-encoded.
        "quantiles": _pack_frame(
            _read(m / "eui_quantiles.csv"),
            ["dataset", "dimension", "category", "btype", "metric", "basis",
             "kde", "outliers"],
            ["p05", "p25", "p50", "p75", "p95", "mean", "n_models",
             "weighted_total", "thin"]),
        "distDims": {k: {"label": v["label"]} for k, v in DIST_DIMENSIONS.items()},
        # The sample size below which a box is drawn faded (`thin` in the quantiles). The page
        # gives it in the legend key and in the note of a faded box.
        "distThinModels": THIN_MODELS,
        "sizeBinOrder": SIZE_BIN_LABELS,
        "histograms": _read(m / "eui_histograms.csv"),
        "amiProfiles": {k: v for k, v in
                        ((p.stem.replace("ami_profiles_", ""), _ami_profiles(p, primary, keep_all=ami_keep_all))
                         for p in sorted(m.glob("ami_profiles_*.csv"))) if v},
        "amiShape": {p.stem.replace("ami_shape_metrics_", ""): _records(pd.read_csv(p))
                     for p in sorted(m.glob("ami_shape_metrics_*.csv"))},
        "amiAgreement": _read(m / "ami_cross_region_agreement.csv"),
        "failures": _read(m / "failures.csv"),
        "amiLdc": {p.stem.replace("ami_ldc_", ""): _records(pd.read_csv(p))
                   for p in sorted(m.glob("ami_ldc_*.csv"))},
        # The season month lists travel with the payload so the chart caption is
        # generated from the same constant that groups the data, instead of a
        # hand-written sentence that can drift out of step with it.
        "measureSeasons": MEASURE_SEASONS,
        "measures": ({
            "summary": _read(m / "measures_summary.csv"),
            "endusePairs": _read(m / "measures_enduse_pairs.csv"),
            "enduseSavings": _read(m / "measures_enduse_savings.csv"),
            "dist": _read(m / "measures_savings_dist.csv"),
            "scenarios": _read(m / "measures_scenarios.csv"),
            "masks": _read(m / "measures_masks.csv"),
            "categories": _read(m / "measures_categories.csv"),
            "ts": {p.stem.replace("measures_ts_", ""): _records(pd.read_csv(p))
                   for p in sorted(m.glob("measures_ts_*.csv"))
                   if not p.stem.startswith("measures_ts_mask_")},
            "tsMask": {p.stem.replace("measures_ts_mask_", ""): _records(pd.read_csv(p))
                       for p in sorted(m.glob("measures_ts_mask_*.csv"))},
            # Keyed by the same location slug as `ts`. Deliberately not named
            # measures_ts_*: that glob above would take them for locations.
            "peakWeek": {p.stem.replace("measures_peakweek_", ""): _peak_week_frame(p)
                         for p in sorted(m.glob("measures_peakweek_*.csv"))},
            "peaks": {p.stem.replace("measures_peaks_", ""): _records(pd.read_csv(
                          p, dtype={"upgrade": str, "anchor": str, "series": str}))
                      for p in sorted(m.glob("measures_peaks_*.csv"))},
        } if (m / "measures_summary.csv").exists() else None),
        "coverage": coverage,
        "headline": HEADLINE_METRICS,
        "endUses": ANNUAL_END_USES,
        "fuelTotals": FUEL_TOTALS_ORDER,
        "enduseColors": ENDUSE_COLORS,
        "enduseOrder": ENDUSE_STACK_ORDER,
        "cbecsColor": CBECS_COLOR,
        "amiColor": AMI_COLOR,
    }


CSS = """
:root{
  --surface:#fcfcfb; --panel:#ffffff; --ink:#1a1d1f; --ink-2:#4a5157; --ink-3:#767f87;
  --line:#e3e6e8; --grid:#eef1f2;
  --cb:#009E73; --ami:#CC79A7; --total:#0B2F55;
  --good:#1a7f5a; --bad:#a8412a;
}
:root:not([data-theme="light"]){ @media (prefers-color-scheme: dark){
  --surface:#16191c; --panel:#1e2225; --ink:#eef1f3; --ink-2:#b9c1c7; --ink-3:#8b949b;
  --line:#2e3438; --grid:#262b2f;
  --cb:#3fbf98; --ami:#e59ec4; --total:#A9D3F2;
  --good:#4cbf90; --bad:#e0765c;
}}
:root[data-theme="dark"]{
  --surface:#16191c; --panel:#1e2225; --ink:#eef1f3; --ink-2:#b9c1c7; --ink-3:#8b949b;
  --line:#2e3438; --grid:#262b2f;
  --cb:#3fbf98; --ami:#e59ec4; --total:#A9D3F2;
  --good:#4cbf90; --bad:#e0765c;
}
/* --total: the ink of a run's total line where it is drawn over its end-use stack
   (the AMI tab). Its light value is TOTAL_INK in the page script. */
*{box-sizing:border-box}
body{margin:0;background:var(--surface);color:var(--ink);
  font:15px/1.55 ui-sans-serif,-apple-system,"Segoe UI",Roboto,Helvetica,Arial,sans-serif;}
.wrap{max-width:1180px;margin:0 auto;padding:26px 22px 72px}
h1{font-size:24px;margin:0 0 4px;letter-spacing:-.01em}
/* A panel TITLE is an h2 and a sub-heading inside it is an h3, and the two must
   not look alike: panel titles used to be h3 as well, identical in size, weight
   and colour to their own children, so nothing marked where one section ended
   and the next began. The title is now heavier, larger, full-strength ink and
   rides a rule across the top of its panel, which is what makes a section
   findable while scrolling a long tab. */
h2{font-size:18px;font-weight:700;margin:0 0 10px;letter-spacing:-.01em;color:var(--ink)}
h3{font-size:13px;margin:16px 0 7px;color:var(--ink-2);font-weight:600;
  letter-spacing:.01em}
.sub{color:var(--ink-3);font-size:13px;margin:0 0 16px}
.controls{position:sticky;top:0;z-index:20;background:var(--surface);
  border-bottom:1px solid var(--line);padding:10px 0 11px;margin-bottom:18px;
  display:flex;gap:0 10px;align-items:center;flex-wrap:wrap}
/* The filters, on their own row under the page's tabs: which building type the tab
   shows and which releases it is compared with. Their names are in full ink and
   the controls are outlined, so a reader finds them before the charts. */
.filters{flex-basis:100%;display:flex;flex-wrap:wrap;gap:8px 26px;align-items:center;
  margin-top:10px}
.field{display:inline-flex;align-items:center;gap:8px;flex-wrap:wrap}
.field>label,.field>.lab{font-size:13px;font-weight:650;color:var(--ink)}
.field select{font-weight:600;border-color:var(--ink-3);min-width:210px}
.chip{display:inline-flex;align-items:center;gap:6px;font-size:13px;font-weight:600;
  color:var(--ink);background:var(--panel);border:1px solid var(--ink-3);border-radius:7px;
  padding:5px 10px;cursor:pointer;user-select:none}
.chip:hover{border-color:var(--ink)}
.chip input{margin:0;accent-color:var(--ink);cursor:inherit}
.chip.on{border-color:var(--ink);box-shadow:inset 0 0 0 1px var(--ink)}
.chip.disabled{opacity:.45;cursor:default}
.chip.disabled:hover{border-color:var(--ink-3)}
select,button{font:inherit;font-size:13px;color:var(--ink);background:var(--panel);
  border:1px solid var(--line);border-radius:7px;padding:6px 10px;cursor:pointer}
select:focus-visible,button:focus-visible{outline:2px solid var(--ink-2);outline-offset:1px}
.tabs{display:flex;gap:2px;background:var(--panel);border:1px solid var(--line);
  border-radius:8px;padding:3px}
.tab{border:0;background:transparent;border-radius:6px;padding:6px 12px;color:var(--ink-2)}
.tab[aria-selected="true"]{background:var(--ink);color:var(--surface);font-weight:600}
/* A selector inside a tab is a strip of tabs on a rule, one level below the page's
   own tabs: the option in use is in full ink with a bar under it. `.ctl` pairs a
   strip or a dropdown with its name, and `.ctls` is a row of them under a title. */
.tabs[role="group"]{gap:0;flex-wrap:wrap;background:none;border:0;border-radius:0;padding:0;
  border-bottom:1px solid var(--line)}
.tabs[role="group"] .tab{border-radius:0;padding:6px 12px 5px;margin-bottom:-1px;
  border-bottom:3px solid transparent}
.tabs[role="group"] .tab:hover{color:var(--ink);border-bottom-color:var(--ink-3)}
.tabs[role="group"] .tab[aria-selected="true"]{background:none;color:var(--ink);
  font-weight:650;border-bottom-color:var(--ink)}
.ctl{display:inline-flex;align-items:center;gap:10px;flex-wrap:wrap}
.ctl>.lab,.ctl>label{font-size:12.5px;font-weight:650;color:var(--ink-2);white-space:nowrap}
.ctl select{border-color:var(--ink-3)}
.ctls{display:flex;flex-wrap:wrap;gap:8px 26px;align-items:center;margin:8px 0 10px}
.ctl.check{gap:6px;font-size:12.5px;font-weight:650;color:var(--ink-2);cursor:pointer}
.ctl.check input{margin:0;accent-color:var(--ink)}
.head>.legend-title{font-size:12.5px;font-weight:650;color:var(--ink-2)}
.spacer{flex:1}
.panel{background:var(--panel);border:1px solid var(--line);border-radius:11px;
  padding:16px 18px;margin-bottom:16px}
.head{display:flex;align-items:center;gap:12px;flex-wrap:wrap;margin-bottom:8px}
.legend{display:flex;gap:14px;align-items:center;flex-wrap:wrap;
  font-size:12.5px;color:var(--ink-2);margin:2px 0 12px}
.key{display:inline-flex;gap:6px;align-items:center}
.sw{width:11px;height:11px;border-radius:3px;display:inline-block;flex:none}
table{border-collapse:collapse;width:100%;font-size:13px}
th,td{text-align:right;padding:6px 9px;border-bottom:1px solid var(--grid);
  font-variant-numeric:tabular-nums;white-space:nowrap}
th:first-child,td:first-child{text-align:left}
thead th{color:var(--ink-3);font-weight:600;font-size:11.5px;text-transform:uppercase;
  letter-spacing:.04em;border-bottom:1px solid var(--line);
  white-space:normal;vertical-align:bottom}
/* Heads wrap, cells do not. A table narrows by wrapping its titles before it
   scrolls, and only when it has to: one that fits keeps one-line heads. */
thead .rh{text-transform:none;letter-spacing:0;color:var(--ink-2)}
thead .rh .sw{margin-right:4px;vertical-align:-1px}
thead .rh1{white-space:nowrap}
td.list{white-space:normal;min-width:16ch;line-height:1.45}
table.wrap-cells td{white-space:normal;word-break:break-word;line-height:1.45}
table.wrap-cells td:last-child{text-align:left;padding-left:22px}
table.wrap-cells td:first-child{width:34%;color:var(--ink-2)}
/* A table of words, not numbers: every head and cell starts at the left, so a head sits over
   its column (the About tab's AMI regions, 2026 R1 review). */
table.left th,table.left td{text-align:left}
/* The "i" beside a design parameter: a button, so a click, a tap or the keyboard shows its
   note as well as a hover (wireInfoButtons). */
button.info{display:inline-flex;align-items:center;justify-content:center;width:20px;height:20px;
  margin-left:6px;padding:0;border:1px solid var(--line);border-radius:50%;background:var(--panel);
  color:var(--ink-2);font:italic 600 12px/1 Georgia,"Times New Roman",serif;cursor:help;
  vertical-align:middle}
button.info:hover,button.info:focus-visible{border-color:var(--ink-3);color:var(--ink);
  outline:2px solid var(--focus,var(--ink-3));outline-offset:1px}
tbody tr.clickable{cursor:pointer}
tbody tr.clickable:hover{background:var(--grid)}
.cell{border-radius:5px;padding:3px 7px;display:inline-block;min-width:62px;text-align:right}
/* verdict strip: the national answer, on the first screen */
.verdict{display:grid;grid-template-columns:repeat(auto-fit,minmax(150px,1fr));gap:10px;
  margin-top:12px}
.vcard{border:1px solid var(--line);border-radius:9px;padding:9px 11px;background:var(--panel)}
.vlabel{font-size:11.5px;color:var(--ink-3);text-transform:uppercase;letter-spacing:.03em}
.vval{font-size:22px;font-weight:650;line-height:1.25;margin:1px 0 2px}
.vsub{font-size:11.5px;color:var(--ink-3)}
/* section index for the long Annual tab — navigation, not a filter: every
   panel stays on the page */
a.jump{font-size:12px;color:var(--ink-2);text-decoration:none;border:1px solid var(--line);
  border-radius:12px;padding:2px 9px;background:var(--panel)}
a.jump:hover{color:var(--ink);border-color:var(--ink-3)}
.ci-out{font-weight:650}
/* "no CBECS interval, so untested" — deliberately distinct from both the bold
   (tested and outside) and the plain (tested and inside) states */
.ci-na{color:var(--ink-3);font-weight:600;margin-left:2px}
.scroll{overflow-x:auto}
.grid3{display:grid;grid-template-columns:repeat(auto-fit,minmax(255px,1fr));gap:12px}
/* Figure rows: wrap, never shrink, so every plot keeps its 1:1 size. Equal-
   fraction grid tracks forced a 760-unit waterfall into a 541px column (0.71)
   and a 570-unit distribution into 357px (0.63), scaling their labels down with
   them. Now a row simply takes as many figures as fit. */
.grid2{display:flex;flex-wrap:wrap;gap:14px;align-items:flex-start}
.grid-dist{display:flex;flex-wrap:wrap;gap:12px;align-items:flex-start}
.grid2>*,.grid-dist>*{flex:0 0 auto;max-width:100%;min-width:0}
/* Subplot rows: content-sized and tight, the way a row of matplotlib subplots
   sits. Equal-fraction grid columns held three fixed 1/3 slots whatever the
   figures needed, which is what spread a row of narrow panels across the page. */
/* WRAP, never shrink: each figure keeps its 1:1 size and the row packs as many
   as fit. `flex:0 1 auto` let three figures squeeze into three 300px slots and
   scaled their text down to 6px, which is the whole problem this avoids. */
.grid3fit{display:flex;flex-wrap:wrap;gap:10px;align-items:flex-start}
.grid3fit>*{flex:0 0 auto;max-width:100%;min-width:0}
/* the paired "applicable | whole stock" figures, likewise sized to the plots */
.chart-pair{display:flex;flex-wrap:wrap;gap:12px;align-items:flex-start}
.chart-pair>*{flex:0 0 auto;max-width:100%;min-width:0}
.ami-wrap{display:flex;gap:22px;align-items:flex-start;justify-content:center}
/* Flexible tracks, not a 315px cap. The cap could not hold a figure that
   fillRows had magnified to use the row's slack, so the panels overflowed their
   tracks and drew over each other's axes. */
.ami-grid{display:grid;grid-template-columns:repeat(2,minmax(0,1fr));gap:6px 12px;
  min-width:0;flex:1 1 auto}
.ami-legend{width:168px;flex:none;display:flex;flex-direction:column;gap:7px;
  font-size:12px;color:var(--ink-2);position:sticky;top:70px}
/* below a tab's sticky jump bar, so the rail does not slide under it; the two
   heights are measured by the page script (wireJumpBar) */
.jumpbar~.panel .ami-legend{top:calc(var(--ctl-h,64px) + var(--jump-h,45px) + 8px)}
.btn-mini{font-size:11.5px;padding:2px 9px;border-radius:6px;color:var(--ink-3)}
.btn-mini:hover{color:var(--ink)}
/* chart with its legend in a rail to the right — the layout the repo's figures
   use, and it stops a long end-use x fuel legend from wrapping across the top */
/* The chart column takes all the space the legend rail does not: with
   `flex:0 1 auto` it collapsed to its minimum, which both stacked the two
   charts vertically and dropped the rail on top of the plot. */
/* Content-sized, centred as a group. Each figure now carries a definite px
   width, so the chart column can shrink to it and the legend rail sits right
   beside the plot rather than pinned to the far right of the panel with a band
   of empty card between them. */
.chart-row{display:flex;gap:14px;align-items:flex-start;flex-wrap:nowrap}
.chart-row>.chart-main{flex:0 1 auto;min-width:0}
/* The rail may absorb slack the figures did not take, so the row has no gap
   sitting in front of the first plot. It never shrinks below the width the
   longest "end use, fuel" label needs. */
/* padding-top is set by alignLegendRails() from the measured plot-frame top */
.chart-row>.chart-side{flex:1 1 218px;min-width:218px;max-width:330px}
.chart-side .legend{flex-direction:column;align-items:flex-start;gap:4px 0;flex-wrap:nowrap}
.chart-side .key{white-space:nowrap;font-size:11.5px}
/* A legend chip carries its own pixel size inline (see hatchChip). This is the
   belt-and-braces guard: the `svg{width:100%;height:auto}` chart rule below
   must never get hold of a chip again. */
.key>svg{flex:none;display:inline-block;overflow:hidden}
/* the combined end-use x fuel key: one column, tight rows, long labels wrap
   under the label rather than past the panel edge */
.fe-key{flex-direction:column;align-items:flex-start;flex-wrap:nowrap;gap:2px 0;
  font-size:11px;line-height:1.35;margin:0}
.fe-key .key{align-items:flex-start;gap:6px;max-width:100%;cursor:pointer}
.fe-key .key>svg{margin-top:2px}
.fe-key .key>span{white-space:normal;padding-left:0;text-indent:0}
.chart-side .legend-title{font-size:11px;font-weight:650;color:var(--ink-2);
  text-transform:uppercase;letter-spacing:.04em;margin:0 0 3px}
.chart-side .legend+.legend-title{margin-top:12px}
@media (max-width:900px){
  .chart-row{flex-wrap:wrap}
  .chart-row>.chart-side{flex:1 1 100%;width:auto;padding-top:4px}
  .chart-side .legend{flex-direction:row;flex-wrap:wrap;gap:5px 12px}
}
/* clickable series keys: dim the swatch and strike the label when hidden */
.key[data-eu],.key[data-fe],.key[data-amiline]{cursor:pointer;user-select:none}
.key[data-eu]:hover,.key[data-fe]:hover,.key[data-amiline]:hover{color:var(--ink)}
.key[data-eu][aria-pressed="false"],
.key[data-fe][aria-pressed="false"],
.key[data-amiline][aria-pressed="false"]{opacity:.42;text-decoration:line-through}
/* other runs on the AMI tab: off by default and shaded, not struck through --
   an undrawn run is an option to add, not a series that was removed */
.key[data-amirun]{cursor:pointer;user-select:none}
.key[data-amirun]:hover{color:var(--ink)}
.key[data-amirun][aria-pressed="false"]{opacity:.42}
/* multi-measure dropdown checklist: stays compact however many measures a run
   carries; the swatches double as the legend */
.mmulti{position:relative;display:inline-block}
.mmenu{position:absolute;right:0;top:calc(100% + 5px);z-index:40;background:var(--panel);
  border:1px solid var(--line);border-radius:9px;padding:8px;min-width:270px;
  box-shadow:0 8px 24px rgba(0,0,0,.14);max-height:330px;overflow:auto}
.mmenu-actions{display:flex;gap:6px;margin-bottom:6px;padding-bottom:6px;
  border-bottom:1px solid var(--line)}
.mmenu-item{display:flex;gap:7px;align-items:center;font-size:12.5px;color:var(--ink-2);
  padding:3px 5px;border-radius:5px;cursor:pointer;white-space:nowrap}
.mmenu-item:hover{background:var(--grid)}
.chartbox .head{margin:0 0 2px}
.chartbox h3{margin:0}
/* per-chart controls: always at the right end of the chart's title line */
.chart-ctl{display:flex;gap:6px;margin-left:auto;flex:none}
.chart-title-row{margin:0 0 2px}
.note{font-size:12.5px;color:var(--ink-3);margin-top:9px;line-height:1.5}
.tip{position:fixed;pointer-events:none;opacity:0;transition:opacity .09s;
  background:var(--panel);border:1px solid var(--line);border-radius:8px;padding:8px 10px;
  font-size:12.5px;box-shadow:0 6px 22px rgba(0,0,0,.16);z-index:60;max-width:280px}
.tip b{font-weight:650}
.tip .row{display:flex;justify-content:space-between;gap:14px;color:var(--ink-2)}
.badge{display:inline-block;font-size:11px;padding:1px 7px;border-radius:99px;
  border:1px solid var(--line);color:var(--ink-3);margin-left:6px}
svg{display:block;width:100%;height:auto;overflow:visible}
/* Axis text: full-strength ink, not a grey. These are the numbers a reader
   checks a figure against, and at 11px a light grey reads as decoration. */
.ax{font-size:11.5px;fill:var(--ink)}
.absent{color:var(--ink-3);font-style:italic;white-space:nowrap}
.axl{font-size:12px;fill:var(--ink)}
.gl{stroke:var(--grid);stroke-width:1}
.zero{stroke:var(--line);stroke-width:1.5}
.hidden{display:none}
ul.caveats{margin:6px 0 0;padding-left:18px;color:var(--ink-2);font-size:13px}
ul.caveats li{margin-bottom:5px}
/* the release page's tab intros */
.intro{border-left:3px solid var(--ink-3);font-size:13px;color:var(--ink-2);line-height:1.55}
.intro p{margin:0 0 8px}
.intro p:last-child,.intro ul.caveats li:last-child{margin-bottom:0}
.intro ul.caveats+p{margin-top:8px}
.intro b{color:var(--ink)}
.intro a[data-goto]{color:var(--ink);text-decoration:underline;text-underline-offset:2px}
/* the release page's two AMI tables: one shaded value per cell, ticked releases beneath */
table.shape-match td.pick{cursor:pointer}
table.shape-match td.pick:hover .cell,table.shape-match td.pick:focus-visible .cell{
  outline:2px solid var(--ink-2);outline-offset:1px}
table.shape-match td.na{color:var(--ink-3)}
table.shape-match .med{border-left:1px solid var(--line)}
table.shape-match td.med .cell{font-weight:650}
/* on a building type's view: the last row is the mean of the rows above it, and
   the header marks the region whose profiles are drawn above */
table.shape-match tr.mean td{border-top:1px solid var(--line)}
table.shape-match tr.mean td:first-child,table.shape-match tr.mean .cell{font-weight:650}
table.shape-match th.sel{color:var(--ink);box-shadow:inset 0 -2px 0 var(--ink-2)}
.was{display:block;font-size:11px;color:var(--ink-3);margin-top:3px;white-space:nowrap}
.was .sw{width:8px;height:8px;margin-right:4px}
.ramp{display:inline-block;width:84px;height:10px;border-radius:3px;margin:0 6px;
  border:1px solid var(--line)}
/* What #view shows until the page draws its first tab, or why the page cannot open
   (resources/loader.js). The first tab replaces it. */
.loading{margin:28px 2px;font-size:14px;color:var(--ink-2)}
.loading.failed{color:var(--bad);font-weight:600}
/* The release page's link that saves the page, beside the light/dark switch */
a.dl{font-size:13px;font-weight:600;color:var(--ink);background:var(--panel);text-decoration:none;
  border:1px solid var(--ink-3);border-radius:7px;padding:5px 10px;white-space:nowrap}
a.dl:hover{border-color:var(--ink)}
a.dl:focus-visible{outline:2px solid var(--ink-2);outline-offset:1px}
/* a long path or command in a panel wraps rather than widen the panel */
.panel code{overflow-wrap:anywhere}
"""

# The page's behaviour lives in resources/dashboard.js rather than an inline
# string. It is ~5,000 lines; as a Python literal it made this module
# unreviewable and hid JS syntax errors from every editor and linter.
_JS_PATH = Path(__file__).parent / "resources" / "dashboard.js"
# The CSV export and the frame unpacking, which dashboard.js uses: no DOM, so the tests run it in Node.
_CSV_JS_PATH = Path(__file__).parent / "resources" / "csv_export.js"


def _js() -> str:
    """The bundle, read when a page is BUILT rather than when the package is
    imported, so a packaging miss fails the dashboard and not
    `import comstockpostproc`."""
    return _CSV_JS_PATH.read_text(encoding="utf-8") + "\n" + _JS_PATH.read_text(encoding="utf-8")


# Unpacks the page's data and then runs dashboard.js (pack_payload says why).
_LOADER_PATH = Path(__file__).parent / "resources" / "loader.js"


def _loader() -> str:
    return _LOADER_PATH.read_text(encoding="utf-8")


HTML = """<!doctype html>
<html lang="en"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>{title}</title>
<style>{css}</style></head>
<body>
<div class="wrap">
  <h1>{heading}</h1>
  <p class="sub">{subtitle}</p>
  <div class="controls">
    <div class="tabs" role="tablist">
      <button class="tab" role="tab" data-tab="overview">Overview</button>
      <button class="tab" role="tab" data-tab="annual">Annual vs CBECS</button>
      <button class="tab" role="tab" data-tab="dist">Distributions</button>
      <button class="tab" role="tab" data-tab="ami">Timeseries vs AMI</button>
      <button class="tab" role="tab" data-tab="params" id="paramsTab">Design parameters</button>
    </div>
    <span class="spacer"></span>
    {download}<button id="theme" title="Toggle light/dark">◐</button>
    <div class="filters" id="filters">
      <span class="field" id="typeWrap"><label for="type">Building type</label>
      <select id="type"></select></span>
    </div>
  </div>
  <div id="intro"></div>
  <div id="view"><p class="loading" id="loading" role="status">{loading}</p></div>
  <noscript><style>#loading{{display:none}}</style><p class="loading failed">This page needs JavaScript.
    Turn on JavaScript in your web browser, then open the page again.</p></noscript>
</div>
<script id="dashboard-data" type="text/plain" data-encoding="gzip, base64">{payload}</script>
<script id="dashboard-app" type="text/plain">{js}</script>
<script>{loader}</script>
</body></html>
"""


def pack_payload(payload: dict) -> str:
    """The payload as the page carries it: the JSON, gzip-compressed, then base64-encoded.

    About a tenth of the size of the JSON. The 2026 R1 release page was 30 MB, 29.8 MB of it
    the payload; on a slow connection it showed only its header for about a minute, and
    readers took it for a broken page. resources/loader.js unpacks the data in the browser.
    Base64 has no "<", so the data cannot end the <script> that holds them. mtime=0: the same
    payload gives the same page, byte for byte."""
    text = json.dumps(payload, allow_nan=False)
    return base64.b64encode(gzip.compress(text.encode("utf-8"), compresslevel=9, mtime=0)).decode("ascii")


_DATA_SCRIPT = re.compile(r'<script id="dashboard-data"[^>]*>([^<]*)</script>')


def payload_json(page: str) -> str:
    """The data of a built page (its HTML text) as JSON text. A check that reads the text
    of a page reads this too: in the page itself, the data are compressed."""
    m = _DATA_SCRIPT.search(page)
    if not m:
        raise ValueError("not a dashboard page: it has no dashboard-data script")
    return gzip.decompress(base64.b64decode(m.group(1))).decode("utf-8")


def read_payload(page: str) -> dict:
    """The data of a built page (its HTML text), as build() wrote them."""
    return json.loads(payload_json(page))


def _download_link(name: str) -> str:
    """The release page's link that saves the page: it points at the page itself. A
    reader who opened the page from the OEDI file viewer did not know how to keep it."""
    href, label = quote(name), html.escape(name)
    return (f'<a id="download" class="dl" href="{href}" download="{label}" title="Save this page as one '
            'HTML file. The saved page works without a network connection."><span aria-hidden="true">'
            '↓</span> Download this page</a>\n    ')


STATE_NAMES = {
    "AL": "Alabama", "AK": "Alaska", "AZ": "Arizona", "AR": "Arkansas", "CA": "California",
    "CO": "Colorado", "CT": "Connecticut", "DE": "Delaware", "DC": "District of Columbia",
    "FL": "Florida", "GA": "Georgia", "HI": "Hawaii", "ID": "Idaho", "IL": "Illinois",
    "IN": "Indiana", "IA": "Iowa", "KS": "Kansas", "KY": "Kentucky", "LA": "Louisiana",
    "ME": "Maine", "MD": "Maryland", "MA": "Massachusetts", "MI": "Michigan",
    "MN": "Minnesota", "MS": "Mississippi", "MO": "Missouri", "MT": "Montana",
    "NE": "Nebraska", "NV": "Nevada", "NH": "New Hampshire", "NJ": "New Jersey",
    "NM": "New Mexico", "NY": "New York", "NC": "North Carolina", "ND": "North Dakota",
    "OH": "Ohio", "OK": "Oklahoma", "OR": "Oregon", "PA": "Pennsylvania",
    "RI": "Rhode Island", "SC": "South Carolina", "SD": "South Dakota", "TN": "Tennessee",
    "TX": "Texas", "UT": "Utah", "VT": "Vermont", "VA": "Virginia", "WA": "Washington",
    "WV": "West Virginia", "WI": "Wisconsin", "WY": "Wyoming",
}


def ami_region_labels(keys, named: bool = True) -> dict[str, str]:
    """The name each AMI region goes by on the release page and in its data files.

    A region is the county or counties around one utility or city, never a
    whole state, so it goes by that utility or city and its states: "Pepco
    (DC, MD)", "EPB (TN)". named=False names it by its states alone ("District
    of Columbia and Maryland"), for a publication that may not name the
    utilities.
    """
    keys = sorted(set(keys))
    base = {}
    for k in keys:
        d = AMI_REGION_DEFS.get(k) or {}
        states = d.get("states") or []
        if named:
            name = d.get("name") or k
            base[k] = f"{name} ({', '.join(states)})" if states else name
        else:
            base[k] = " and ".join(STATE_NAMES.get(s, s) for s in states) or "Region"
    # Two regions under one name take a number each (none do today).
    shared, seen, labels = Counter(base.values()), Counter(), {}
    for k in keys:
        if shared[base[k]] > 1:
            seen[base[k]] += 1
            labels[k] = f"{base[k]} {seen[base[k]]}"
        else:
            labels[k] = base[k]
    return labels


def _payload_regions(p: dict) -> set[str]:
    """Every AMI region key the payload carries, wherever it carries it."""
    cov = p.get("coverage") or {}
    keys = set(p.get("amiProfiles") or {}) | set(p.get("amiLdc") or {}) | set(p.get("amiShape") or {})
    keys |= set(cov.get("regions") or {}) | set(cov.get("ami_regions_compared") or [])
    keys |= {r.get("region") for r in p.get("amiAgreement") or []}
    keys |= {cov.get("region"), cov.get("ami_headline_region"), p.get("amiRegion")}
    # "all" is the driver's region argument, not a region.
    return {k for k in keys if isinstance(k, str) and k and k != "all"}


def label_order(label) -> tuple[str, str]:
    """Sort key for region names: alphabetical as a reader reads it ("Pepco"
    before "PGE"), whatever their case."""
    s = str(label)
    return s.casefold(), s


def _relabel_regions(p: dict, labels: dict[str, str]) -> None:
    """Re-key every AMI region in the payload by its label, in place.

    Keys, not just displayed text: the page source, its URL and its data files
    would otherwise still carry the keys the labels replace.
    """
    lab = lambda k: labels.get(k, k)  # noqa: E731
    by_label = lambda d: dict(sorted(((lab(k), v) for k, v in (d or {}).items()),  # noqa: E731
                                     key=lambda kv: label_order(kv[0])))
    p["amiProfiles"] = by_label(p.get("amiProfiles"))
    p["amiLdc"] = by_label(p.get("amiLdc"))
    p["amiShape"] = by_label(p.get("amiShape"))
    # Lists go in the order of the labels too: the order of the keys would spell them out.
    p["amiAgreement"] = sorted(({**r, "region": lab(r.get("region"))} for r in p.get("amiAgreement") or []),
                               key=lambda r: (str(r.get("building_type")), label_order(r.get("region"))))
    cov = dict(p.get("coverage") or {})
    cov["regions"] = by_label({k: ({**v, "region": lab(k)} if isinstance(v, dict) else v)
                               for k, v in (cov.get("regions") or {}).items()})
    if "ami_regions_compared" in cov:
        cov["ami_regions_compared"] = sorted((lab(k) for k in cov["ami_regions_compared"]), key=label_order)
    for key in ("region", "ami_headline_region"):
        if key in cov:
            cov[key] = lab(cov[key])
    if isinstance(cov.get("ami_headline_region_note"), str) and labels:
        # One pass, so a name that holds another region's key is not renamed again.
        keys = re.compile(r"\b(" + "|".join(re.escape(k) for k in sorted(labels, key=len, reverse=True)) + r")\b")
        cov["ami_headline_region_note"] = keys.sub(lambda m: labels[m.group(1)], cov["ami_headline_region_note"])
    p["coverage"] = cov
    p["amiRegion"] = lab(p.get("amiRegion"))
    p["manifest"] = {**(p.get("manifest") or {}),
                     "region": lab((p.get("manifest") or {}).get("region"))}


# Where a published release's Athena tables read their files. The rule below
# reproduces the Glue locations of both releases' three tables (2025 R3 and
# 2026 R1, looked up 2026-12-09); a table it does not fit has no OEDI location.
OEDI_DATASETS = "s3://oedi-data-lake/nrel-pds-building-stock/end-use-load-profiles-for-us-building-stock/"
_PUBLISHED_TABLE = re.compile(
    r"^(?P<stock>(?:com|res)stock_(?:amy|tmy)\d{4})_r(?P<n>\d+)_(?P<year>\d{4})_(?P<kind>.+)$")
_PUBLISHED_PATHS = {
    "md_agg_national_parquet": "metadata_and_annual_results_aggregates/national/full/parquet/",
    "md_agg_by_state_and_county_parquet":
        "metadata_and_annual_results_aggregates/by_state_and_county/full/parquet/",
    "ts_by_state": "timeseries_individual_buildings/by_state/",
}


def oedi_location(table: str | None) -> tuple[str, str] | None:
    """(dataset prefix, path within it) of a published release's table, else None.

    comstock_amy2018_r1_2026_ts_by_state ->
        (s3://oedi-data-lake/.../2026/comstock_amy2018_release_1/,
         timeseries_individual_buildings/by_state/)
    """
    m = _PUBLISHED_TABLE.match(str(table or "").split(".")[-1])
    if not m or m["kind"] not in _PUBLISHED_PATHS:
        return None
    return (f"{OEDI_DATASETS}{m['year']}/{m['stock']}_release_{m['n']}/",
            _PUBLISHED_PATHS[m["kind"]])


def run_oedi(run: dict) -> dict | None:
    """A run's published locations on OEDI, for the About tab; None if unpublished."""
    found = {role: oedi_location(run.get(col)) for role, col in
             (("annual", "md_table"), ("counties", "md_county_table"), ("hourly", "ts_table"))}
    found = {k: v for k, v in found.items() if v}
    datasets = {v[0] for v in found.values()}
    if len(datasets) != 1:
        return None
    return {"dataset": datasets.pop(), **{k: v[1] for k, v in found.items()}}


# Known issues of a published dataset that change a comparison on the release page, by
# its OEDI dataset folder (run_oedi). "topic" says which comparison: "floor_area" goes
# with the floor area against CBECS, on the page (floorAreaText) and in the README.
# "cause" completes "The floor area of 2025 R3 is 5.4% above CBECS nationally because ...",
# and the link tells the rest. A reader asked why 2025 R3 does not have the CBECS floor area
# (2026 R1 review, 12-14); the owner found three sentences of it more than the page needs.
KNOWN_ISSUES = [
    {"dataset": re.compile(r"/2025/comstock_(?:amy|tmy)\d{4}_release_[123]/$"),
     "topic": "floor_area",
     "cause": "a postprocessing error in the 2025 releases counted some buildings two or three times",
     "url": ("https://natlabrockies.github.io/ComStock.github.io/docs/resources/explanations/"
             "2025_releases_1_2_3_building_weights_known_issue.html")},
]


def known_issues(oedi: dict | None) -> list[dict]:
    """The known issues (KNOWN_ISSUES) of a published dataset: topic, cause and url."""
    dataset = str((oedi or {}).get("dataset") or "")
    return [{k: v for k, v in i.items() if k != "dataset"}
            for i in KNOWN_ISSUES if dataset and i["dataset"].search(dataset)]


# Coverage entries that only the internal Coverage tab reads.
_QA_COVERAGE_KEYS = ("category_audit", "failures_notes")


def _release_payload(payload: dict, name_ami_regions: bool = True) -> dict:
    """The release page's payload: the same assessment, minus what that page
    does not show, plus the AMI region facts its About tab states."""
    p = dict(payload)
    p["release"] = True
    # No measure tabs on the release page, whatever the assessment carries.
    p["measures"] = None
    # Nor the internal quality tables: model completion, the AMI statistics
    # table, the cross-region consistency table (the AMI tab's all-types view is
    # amiShapeMatch here), the fuel-mix lookup no figure draws, and the design
    # parameters' unweighted spread. Emptied rather than removed, so the page's
    # lookups of them still find an empty value.
    p["failures"], p["amiShape"], p["fuelByDim"], p["sources"] = [], {}, {}, {}
    p["amiAgreement"] = []
    dp = p.get("designParams") or {}
    if dp.get("nCols"):
        keep = [i for i, c in enumerate(dp["nCols"]) if c not in ("p10", "p50", "p90")]
        p["designParams"] = {**dp, "nCols": [dp["nCols"][i] for i in keep],
                             "v": [dp["v"][i] for i in keep]}
    cov = {k: v for k, v in (p.get("coverage") or {}).items() if k not in _QA_COVERAGE_KEYS}
    # Only the regions the page compares; a region with no profiles is not on it.
    compared = cov.get("ami_regions_compared") or list(p.get("amiProfiles") or {})
    cov["regions"] = {k: v for k, v in (cov.get("regions") or {}).items() if k in compared}
    p["coverage"] = cov
    # The release under review is the far-right dataset; the others keep the
    # driver's order to its left.
    primary = p["primaryRun"]
    p["displayOrder"] = [k for k in p["displayOrder"] if k != primary] + [primary]
    # Published releases are named by where readers can get them, not by the
    # Athena tables this assessment happened to query.
    p["runs"] = [{**r, "oedi": run_oedi(r)} for r in p.get("runs") or []]
    p["runs"] = [{**r, "knownIssues": known_issues(r["oedi"])} for r in p["runs"]]
    # The states each AMI region's counties fall in, how many counties it has
    # (none is a whole state) and the year its meters cover: ComStock is
    # AMY2018 throughout, and most meter data are not 2018.
    info = {k: {"states": AMI_REGION_DEFS[k]["states"], "counties": len(AMI_REGION_DEFS[k]["counties"]),
                "year": AMI_REGION_DEFS[k]["year"]}
            for k in compared if k in AMI_REGION_DEFS}
    labels = ami_region_labels(_payload_regions(p), named=name_ami_regions)
    _relabel_regions(p, labels)
    p["amiRegionInfo"] = dict(sorted(((labels.get(k, k), v) for k, v in info.items()),
                                     key=lambda kv: label_order(kv[0])))
    p["amiRegionsNamed"] = bool(name_ami_regions)
    # The AMI tab's all-types view: one number per release, building type and
    # region, the share of the day's electricity in different hours than metered.
    p["amiShapeMatch"] = shape_match(p.get("amiProfiles") or {}, p.get("primaryRun"))
    # The same measures for each season and day type, for the two tables on a
    # building type's view.
    p["amiShapeByDayType"] = shape_match(p.get("amiProfiles") or {}, p.get("primaryRun"), by_day_type=True)
    # Column by column, like designParams, and unpacked by the page (csv_export.js unpackAmi). The
    # release page carries the rows of every release whole, for its CSV button; as a list of rows,
    # the end uses of the other releases added about 1 MB to the page, and packed they add nothing.
    p["amiProfiles"] = {k: _pack_rows(v) for k, v in (p.get("amiProfiles") or {}).items()}
    p["amiLdc"] = {k: _pack_rows(v) for k, v in (p.get("amiLdc") or {}).items()}
    return p


def _pack_rows(rows: list[dict]) -> dict:
    """_pack_frame, with the text columns found from the rows."""
    cols = list(dict.fromkeys(c for r in rows for c in r))
    text = [c for c in cols if any(isinstance(r.get(c), str) for r in rows)]
    return _pack_frame(rows, text, [c for c in cols if c not in text])


def shape_match(profiles: dict, primary: str | None, by_day_type: bool = False) -> list[dict]:
    """ami_shapes.daily_shape_comparison over every region's profile rows, as
    payload records: the mean over season and day types, or each of them on its
    own row. Rows with no run (an assessment that ran the AMI leg for the
    primary run only) are the primary run's."""
    frames = [pd.DataFrame(rows).assign(region=region) for region, rows in profiles.items() if rows]
    if not frames:
        return []
    df = pd.concat(frames, ignore_index=True)
    df["run"] = df["run"].fillna(primary) if "run" in df.columns else primary
    # Rounded as release_package rounds them, so the page and its CSV agree.
    return _records(published_daily_shape(daily_shape_comparison(df, by_day_type=by_day_type)))


def _release_text(payload: dict) -> tuple[str, str]:
    """The release page's heading and subtitle, plain text (escaped by the caller)."""
    runs = {r["key"]: r["label"] for r in payload["runs"]}
    primary = runs.get(payload["primaryRun"], payload["primaryRun"])
    refs = payload.get("manifest", {}).get("references") or {}
    has_cbecs = any("cbecs" in k.lower() for k in refs)
    regions = (payload.get("coverage") or {}).get("ami_regions_compared") or []
    against = " and ".join((["CBECS 2018"] if has_cbecs else [])
                           + (["metered data"] if regions else []))
    heading = f"ComStock {primary}" + (f": comparison with {against}" if against else "")
    parts = []
    if has_cbecs:
        parts.append("Annual energy against CBECS 2018")
    if regions:
        parts.append("hourly electricity against AMI data from "
                     + (f"{len(regions)} regions" if len(regions) > 1 else regions[0]))
    sub = "; ".join(parts)
    sub = sub[:1].upper() + sub[1:]
    return heading, sub


def build(assess: Path, out: Path, release: bool = False, name_ami_regions: bool = True,
          code: dict | None = None, oedi_folder: dict | None = None, csv_files: dict | None = None) -> Path:
    """Write the page for one assessment directory and return its path.

    release=True writes the release comparison page (release_package.build puts
    it in the folder published with the release): the run under review against
    CBECS 2018 and AMI, drawn to the right of every other run; the other runs
    are offered in the header but start unchecked; no measure tabs and none of
    the internal QA tables; and an "About these comparisons" tab, with what the
    two references can and cannot show and where they come from, in place of
    Coverage. Its AMI regions go by their utility or city and states ("Pepco
    (DC, MD)"), or by their states alone when not name_ami_regions.

    code is where the code that made the page is, for the About tab of the
    release page: its repository, its folder in it and the commit
    (release_package.build gives the values it writes to provenance.json).

    oedi_folder is where the release page is published, for its About tab: the
    folder's s3:// address and its page in the OEDI file viewer, and the release's
    README and release notes, which the Overview and Design parameters tabs link
    (release_package.build gives them). The release page also has a link that
    saves the page, at the top of the page.

    csv_files says how the published CSV files are written (release_package._page_csv).
    With it, each chart of the release page has a CSV button, which saves the rows
    of the file that the chart is drawn from (resources/csv_export.js).
    """
    payload = build_payload(assess, ami_keep_all=release)
    if release:
        payload = _release_payload(payload, name_ami_regions=name_ami_regions)
        if code:
            payload["code"] = {k: code.get(k) for k in ("repository", "folder", "commit", "uncommitted_changes")}
        if oedi_folder:
            payload["oediFolder"] = {k: oedi_folder.get(k)
                                     for k in ("s3", "viewer", "readme", "release_notes")}
        if csv_files:
            payload["csvFiles"] = csv_files
    # Labels are driver-supplied, not user input, but they land in HTML: a run
    # name with '<' in it must read as a name, not as markup. The JS side
    # escapes the same labels where it builds innerHTML (esc(), runLabel).
    # Named in the order the page draws them, so the subtitle reads like the bars.
    rank = {k: i for i, k in enumerate(payload["displayOrder"])}
    shown = sorted(payload["runs"], key=lambda r: rank.get(r["key"], len(rank)))
    runs = html.escape(" vs ".join(r["label"] for r in shown) or "ComStock")
    created = html.escape((payload["created"] or "")[:10])
    if release:
        heading, sub = (html.escape(s) for s in _release_text(payload))
        title, subtitle = heading, f"{sub} · generated {created}" if sub else f"generated {created}"
    else:
        heading, title = "ComStock results dashboard", f"ComStock results dashboard — {runs}"
        # region="all" used to print literally as "AMI all"; name the count of
        # regions actually compared instead of the argument.
        subtitle = f"{runs} · generated {created} · {html.escape(_references_label(payload))}"
    page = HTML.format(
        title=title, heading=heading, subtitle=subtitle,
        css=CSS, js=_js(), loader=_loader(),
        loading="Loading the comparison data…" if release else "Loading the dashboard data…",
        download=_download_link(Path(out).name) if release else "",
        payload=pack_payload(payload),
    )
    out.write_text(page, encoding="utf-8")
    return out
