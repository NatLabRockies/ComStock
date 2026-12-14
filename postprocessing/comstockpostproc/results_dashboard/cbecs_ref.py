# ComStock™, Copyright (c) 2025 Alliance for Sustainable Energy, LLC. All rights reserved.
# See top level LICENSE.txt file for license terms.
"""CBECS reference loader.

Consumes `output/CBECS 2018/CBECS wide.csv` as produced by comstockpostproc's
CBECS class (already decoded, renamed to ComStock column names, and carrying the
151 jackknife replicate weights). Restricted to ComStock building types,
mirroring remove_non_comstock_bldg_types_from_cbecs=True in the published
comparisons.

Dimension caveats verified against the file and cbecs.py:
  - census division and vintage are ComStock-normalized and safe to group on
  - there is NO ASHRAE/IECC climate zone: CBECS public-use microdata suppresses
    sub-regional geography, so census division is its finest geography
  - in.hvac_system_type is ~37% null (partial external crosswalk), so it is not
    offered as a comparison dimension
"""

from __future__ import annotations

import logging

import numpy as np
import pandas as pd

from .jackknife import grouped_totals_with_ci
from .metrics_def import (
    ALL_KWH_METRICS,
    BLDG_TYPE_COL,
    COMSTOCK_BLDG_TYPES,
    DERIVED,
    DIMENSIONS,
    GAS_TOTAL_COL,
    SIZE_BIN_EDGES,
    SIZE_BIN_LABELS,
    SQFT_COL,
)

logger = logging.getLogger(__name__)

# The interval of an energy use intensity: the ratio columns of
# grouped_totals_with_ci(ratio_to=SQFT_COL), under the names the comparison
# tables give them. In kWh/ft2 here, as the totals are in kWh;
# annual.build_comparison converts both. The intensity itself is not carried:
# the comparison divides the total by the floor area, as it does for ComStock.
EUI_SE_COLS = {"ratio_se": "cbecs_eui_se", "ratio_rse_pct": "cbecs_eui_rse_pct"}
EUI_CI_COLS = {"ratio_ci95_low": "cbecs_eui_ci95_low", "ratio_ci95_high": "cbecs_eui_ci95_high"}
# The surveyed CBECS buildings behind a group's estimates (grouped_totals_with_ci's records).
SAMPLE_SIZE_COL = "cbecs_sample_size"


def load_cbecs_wide(path: str) -> pd.DataFrame:
    # Header names contain embedded commas inside quotes, so this must go through
    # a real CSV parser rather than a naive split.
    df = pd.read_csv(path, low_memory=False)
    n_all = len(df)
    df = df[df[BLDG_TYPE_COL].isin(COMSTOCK_BLDG_TYPES)].copy()
    # Same derived floor-area bins as the ComStock side, from the same edges.
    df["size_bin"] = pd.cut(
        pd.to_numeric(df[SQFT_COL], errors="coerce"),
        bins=SIZE_BIN_EDGES, labels=SIZE_BIN_LABELS, right=True, include_lowest=True
    ).astype(object)
    logger.info("CBECS wide: %d records, %d in ComStock building types", n_all, len(df))
    return df


def aggregate_cbecs(df: pd.DataFrame, dim: str) -> tuple[pd.DataFrame, pd.DataFrame]:
    """Weighted totals + jackknife CIs for one dimension, plus an 'All' row.

    Returns (totals, diagnostics):
      totals: [category, metric, cbecs_value, cbecs_se, cbecs_rse_pct,
               cbecs_ci95_low, cbecs_ci95_high]   (kWh; sqft in ft2),
              and the interval of each energy metric's intensity, its total
              over the floor area of the group: [cbecs_eui_se, cbecs_eui_rse_pct,
              cbecs_eui_ci95_low, cbecs_eui_ci95_high]   (kWh/ft2; % for the RSE),
              then cbecs_sample_size, the surveyed buildings in the group
      diagnostics: [category, sqft_weighted, sqft_zero_gas_weighted, zero_gas_share]
    """
    spec = DIMENSIONS[dim]
    if not spec["cbecs"]:
        raise ValueError(f"CBECS has no {dim} column; this dimension is ComStock-only")
    col = spec["col"]
    if col not in df.columns:
        raise KeyError(f"CBECS wide.csv has no column {col!r}")

    metric_cols = {k: c for k, (c, _) in ALL_KWH_METRICS.items() if c in df.columns}
    missing = [k for k, (c, _) in ALL_KWH_METRICS.items() if c not in df.columns]
    if missing:
        logger.info("CBECS wide lacks columns for: %s", ", ".join(missing))
    # Derived metrics (all-fuel heating, combined lighting, the CBECS-fuel site
    # total) as per-RECORD sums before the jackknife, so they carry an interval
    # like any published column instead of none. A blank component is zero, the
    # rule grouped_totals_with_ci applies to every published column.
    df = _with_derived_columns(df, metric_cols)
    value_cols = [SQFT_COL] + list(metric_cols.values())

    frames = []
    for scope_df, by in [(df, col), (df.assign(_all="All"), "_all")]:
        res = grouped_totals_with_ci(scope_df, value_cols, by=by, weight_col="weight", ratio_to=SQFT_COL)
        frames.append(res.rename(columns={by: "category"}))
    res = pd.concat(frames, ignore_index=True)

    col_to_key = {c: k for k, c in metric_cols.items()}
    col_to_key[SQFT_COL] = "sqft"
    res["metric"] = res["metric_col"].map(col_to_key)
    eui = {**EUI_SE_COLS, **EUI_CI_COLS}
    totals = res[["category", "metric", "estimate", "se", "rse_pct", "ci95_low", "ci95_high", *eui,
                  "records"]].rename(
        columns={"estimate": "cbecs_value", "se": "cbecs_se", "rse_pct": "cbecs_rse_pct",
                 "ci95_low": "cbecs_ci95_low", "ci95_high": "cbecs_ci95_high", **eui,
                 "records": SAMPLE_SIZE_COL}
    )

    w = pd.to_numeric(df["weight"], errors="coerce").fillna(0.0)
    sqft = pd.to_numeric(df[SQFT_COL], errors="coerce").fillna(0.0)
    # df.get() on a missing column returns None, and pd.to_numeric(None) is not
    # a Series, so an export without the gas total aborted every annual
    # aggregation. Without the column the zero-gas share is unknown (NaN).
    if GAS_TOTAL_COL in df.columns:
        gas = pd.to_numeric(df[GAS_TOTAL_COL], errors="coerce").fillna(0.0)
        zero_gas = np.where(gas.values == 0.0, (w * sqft).values, 0.0)
    else:
        zero_gas = np.full(len(df), np.nan)
    diag = pd.DataFrame({
        "category": df[col].values,
        "sqft_weighted": (w * sqft).values,
        "sqft_zero_gas_weighted": zero_gas,
    })
    diag = (pd.concat([diag, diag.assign(category="All")])
            .groupby("category", as_index=False).sum(min_count=1))
    diag["zero_gas_share"] = diag["sqft_zero_gas_weighted"] / diag["sqft_weighted"]
    return totals, diag


def _with_derived_columns(df: pd.DataFrame, metric_cols: dict) -> pd.DataFrame:
    """Add one per-record column per DERIVED metric and register it in
    `metric_cols` (mutated), so the jackknife treats it as a published column."""
    df = df.copy()
    for key, (components, _prov) in DERIVED.items():
        cols = [metric_cols[c] for c in components if c in metric_cols]
        if not cols:
            continue
        dcol = f"__derived__{key}"
        df[dcol] = df[cols].apply(pd.to_numeric, errors="coerce").fillna(0.0).sum(axis=1)
        metric_cols[key] = dcol
    return df


PAIR_METRIC_KEYS = ["electricity.total", "natural_gas.total", "site_energy.cbecs_fuels"]


def aggregate_cbecs_pair(df: pd.DataFrame, dim: str) -> pd.DataFrame:
    """Weighted totals + jackknife CIs per (building type x dim category).

    Cells get small (a few CBECS records each), so the intervals are wide — that
    is honest, and the whiskers carry it. Returns [building_type, category,
    metric, cbecs_value, cbecs_ci95_low, cbecs_ci95_high] in kWh / ft2, and the
    interval of each energy metric's intensity [cbecs_eui_ci95_low,
    cbecs_eui_ci95_high] in kWh/ft2. The smallest cells have no intensity
    interval (jackknife._ratio_se). Last, cbecs_sample_size: the surveyed
    buildings in the cell, so that a reader can see how few there are.
    """
    col = DIMENSIONS[dim]["col"]
    metric_cols = {k: ALL_KWH_METRICS[k][0] for k in PAIR_METRIC_KEYS
                   if k in ALL_KWH_METRICS and ALL_KWH_METRICS[k][0] in df.columns}
    sub = df[df[col].notna()].copy()
    # the derived pair metric (CBECS-fuel site total) as a per-record column
    base = {k: c for k, (c, _) in ALL_KWH_METRICS.items() if c in sub.columns}
    sub = _with_derived_columns(sub, base)
    for k in PAIR_METRIC_KEYS:
        if k in DERIVED and k in base:
            metric_cols[k] = base[k]
    value_cols = [SQFT_COL] + list(metric_cols.values())
    sub["_pair"] = sub[BLDG_TYPE_COL].astype(str) + "||" + sub[col].astype(str)
    res = grouped_totals_with_ci(sub, value_cols, by="_pair", weight_col="weight", ratio_to=SQFT_COL)
    parts = res["_pair"].str.split("||", regex=False, expand=True)
    res["building_type"], res["category"] = parts[0], parts[1]
    col_to_key = {c: k for k, c in metric_cols.items()}
    col_to_key[SQFT_COL] = "sqft"
    res["metric"] = res["metric_col"].map(col_to_key)
    return res[["building_type", "category", "metric", "estimate", "ci95_low", "ci95_high", *EUI_CI_COLS,
                "records"]].rename(
        columns={"estimate": "cbecs_value", "ci95_low": "cbecs_ci95_low",
                 "ci95_high": "cbecs_ci95_high", **EUI_CI_COLS, "records": SAMPLE_SIZE_COL})


def observed_categories(df: pd.DataFrame, dim: str) -> set:
    spec = DIMENSIONS[dim]
    if not spec["cbecs"] or spec["col"] not in df.columns:
        return set()
    return {v for v in df[spec["col"]].dropna().unique()}
