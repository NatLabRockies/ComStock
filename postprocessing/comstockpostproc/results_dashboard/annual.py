# ComStock™, Copyright (c) 2025 Alliance for Sustainable Energy, LLC. All rights reserved.
# See top level LICENSE.txt file for license terms.
"""Annual comparison: ComStock (Athena metadata table) vs CBECS wide.csv.

One fine-grained query groups by building type x census division x vintage x
climate zone; weighted sums are additive, so every single-dimension view rolls
up from that one result exactly. That keeps Athena to a single scan per run.

The Athena `weight` is the exported run weight. The export scales it to CBECS
floor area per building type, yet every run assessed so far lands a few percent
above CBECS floor area; the measured gap is reported on the page (findings.md
and the Coverage tab derive their sentence from the sqft rows) rather than
asserted or silently corrected. The cause is the export's to find.
"""

from __future__ import annotations

import logging

import numpy as np
import pandas as pd

from . import athena
from .cbecs_ref import SAMPLE_SIZE_COL as SAMPLE_SIZE
from .metrics_def import (
    ALL_KWH_METRICS,
    BLDG_TYPE_COL,
    CEN_DIV_COL,
    CZ_COL,
    CZ_MERGE,
    DERIVED,
    DIMENSIONS,
    GAS_TOTAL_COL,
    KWH_TO_TBTU,
    ORDERED_CATEGORIES,
    SQFT_COL,
    VINTAGE_COL,
    size_bin_sql,
)

logger = logging.getLogger(__name__)

GROUP_COLS = {
    "building_type": BLDG_TYPE_COL,
    "census_division": CEN_DIV_COL,
    "vintage": VINTAGE_COL,
    "climate_zone": CZ_COL,
}
# Dimensions computed in SQL rather than read from a column, keyed by the columns
# they need so availability can still be checked per table.
GROUP_EXPRS = {"size_bin": (size_bin_sql(), [SQFT_COL])}


def available_group_cols(md_table: str, no_cache: bool = False) -> dict[str, str]:
    """Which dimension columns this table actually has."""
    have = athena.table_columns(md_table, no_cache=no_cache)
    present = {a: c for a, c in GROUP_COLS.items() if c in have}
    for alias in GROUP_COLS.keys() - present.keys():
        logger.info("%s: no column for dimension %s — skipping that view", md_table, alias)
    return present


def build_annual_sql(md_table: str, group_cols: dict[str, str] | None = None,
                     have: set[str] | None = None,
                     base_where: str = athena.DEFAULT_BASE_WHERE) -> str:
    group_cols = group_cols or GROUP_COLS
    metrics = {k: c for k, (c, _p) in ALL_KWH_METRICS.items() if have is None or c in have}
    sel = [f'    "{col}" AS {alias}' for alias, col in group_cols.items()]
    for alias, (expr, needs) in GROUP_EXPRS.items():
        if have is None or all(c in have for c in needs):
            sel.append(f"    {expr} AS {alias}")
    sel.append('    SUM(weight) AS "bldg_count_weighted"')
    sel.append(f'    SUM(weight * "{SQFT_COL}") AS "sqft"')
    if have is None or GAS_TOTAL_COL in have:
        sel.append(
            f'    SUM(CASE WHEN COALESCE("{GAS_TOTAL_COL}", 0) = 0 '
            f'THEN weight * "{SQFT_COL}" ELSE 0 END) AS "sqft_zero_gas"'
        )
    else:
        # No gas total on this table: the zero-gas share is UNKNOWN, not zero,
        # and the query must still run for every metric the table does have.
        sel.append('    CAST(NULL AS double) AS "sqft_zero_gas"')
    for key, col in metrics.items():
        sel.append(f'    SUM(weight * "{col}") AS "{key}"')
    n_dims = len(group_cols) + sum(
        1 for _a, (_e, needs) in GROUP_EXPRS.items() if have is None or all(c in have for c in needs)
    )
    body = ",\n".join(sel)
    group = ", ".join(str(i + 1) for i in range(n_dims))
    return (
        f"SELECT\n{body}\n"
        f"FROM {md_table}\n"
        f"WHERE {base_where}\n"
        f"GROUP BY {group}\n"
        f"ORDER BY {group}"
    )


def fetch_comstock_annual(md_table: str, no_cache: bool = False) -> pd.DataFrame:
    """Fine-grained weighted totals: one row per available dimension combination."""
    have = athena.table_columns(md_table, no_cache=no_cache)
    cols = {a: c for a, c in GROUP_COLS.items() if c in have}
    missing = [k for k, (c, _p) in ALL_KWH_METRICS.items() if c not in have]
    if missing:
        logger.info("%s: no column for metrics %s", md_table, ", ".join(missing))
    sql = build_annual_sql(md_table, cols, have, athena.baseline_where(md_table, no_cache=no_cache))
    return athena.query(sql, no_cache=no_cache, label=f"annual by {len(cols)} dimensions")


# Two totals that agree to 9 significant digits are the same number. A real difference between
# ComStock and CBECS is far larger, and the published totals have 6 significant digits.
SAME_VALUE_RTOL = 1e-9


def _pct_of(value: pd.Series, ref: pd.Series) -> pd.Series:
    """100 * (value - ref) / ref, NaN where ref is zero or missing.

    A CBECS total of zero is a real estimate (no sampled building in the group
    uses that fuel), but a percentage of it is undefined, not +/-inf.

    Two values that agree to SAME_VALUE_RTOL give exactly 0. The weights of a
    run are scaled to the CBECS floor area of each building type, so those
    floor areas are equal by design. But each side adds its buildings in its
    own order, so the two sums differ in their last digits, and the difference
    was written as rounding noise (1.39102e-14 %) where 0 is meant.
    """
    value = pd.to_numeric(value, errors="coerce")
    ref = pd.to_numeric(ref, errors="coerce")
    defined = ref.notna() & (ref != 0)
    diff = value - ref
    pct = np.where(diff.abs() <= SAME_VALUE_RTOL * ref.abs(), 0.0, 100.0 * diff / ref.where(defined))
    return pd.Series(np.where(defined, pct, np.nan), index=value.index)


def merge_climate_zones(fine: pd.DataFrame) -> pd.DataFrame:
    """One bin for zone 7: the sampled codebook spells it '7', '7A' and '7B'.

    Applied AFTER check_categories has reported the split spellings, so the
    drift is still visible in coverage.json while the figures show one zone.
    Every value column in the fine frame is an additive weighted sum, so the
    merge is an exact re-aggregation.
    """
    if "climate_zone" not in fine.columns or not fine["climate_zone"].isin(CZ_MERGE).any():
        return fine
    f = fine.copy()
    f["climate_zone"] = f["climate_zone"].map(lambda v: CZ_MERGE.get(v, v))
    dims = [c for c in list(GROUP_COLS) + list(GROUP_EXPRS) if c in f.columns]
    return f.groupby(dims, as_index=False, dropna=False).sum(min_count=1)


def roll_up(fine: pd.DataFrame, dim: str) -> pd.DataFrame:
    """Sum the fine-grained frame to one dimension, plus an 'All' row.

    min_count=1: a metric the release lacks arrives as an all-NULL column
    (build_annual_sql emits `sqft_zero_gas` that way when the gas total is
    absent) and must leave here as NULL, not as a 0 that reads as "no
    building has this".
    """
    dim_cols = set(GROUP_COLS) | set(GROUP_EXPRS)
    value_cols = [c for c in fine.columns if c not in dim_cols]
    agg = fine.groupby(dim, as_index=False)[value_cols].sum(min_count=1)
    agg = agg.rename(columns={dim: "category"})
    all_row = fine[value_cols].sum(min_count=1).to_frame().T
    all_row.insert(0, "category", "All")
    return pd.concat([agg, all_row], ignore_index=True)


def check_categories(fine: pd.DataFrame, dataset: str) -> dict:
    """Report values outside the canonical orderings instead of dropping them.

    The upstream package passes canonical lists to seaborn's `order=`, which
    silently discards anything unlisted — so a codebook spelling drift reads as
    "this group has no buildings" rather than as an error. Surfacing it here.
    """
    out = {}
    for dim in list(GROUP_COLS) + list(GROUP_EXPRS):
        canon = ORDERED_CATEGORIES.get(dim)
        if not canon or dim not in fine.columns:
            continue
        seen = {v for v in fine[dim].dropna().unique()}
        unknown = sorted(seen - set(canon))
        missing = sorted(set(canon) - seen)
        if unknown or missing:
            out[f"{dataset}.{dim}"] = {"unexpected_values": unknown, "absent_values": missing}
    return out


def _add_derived(long_df: pd.DataFrame, value_col: str) -> pd.DataFrame:
    extra = []
    present = set(long_df["metric"])
    for key, (components, _prov) in DERIVED.items():
        # The CBECS side arrives with its derived metrics already summed per
        # record and jackknifed (cbecs_ref.aggregate_cbecs); adding them again
        # here would duplicate the rows and drop the interval.
        if key in present:
            continue
        sub = long_df[long_df["metric"].isin(components)]
        if sub.empty:
            continue
        agg = sub.groupby("category", as_index=False)[value_col].sum(min_count=1)
        agg["metric"] = key
        extra.append(agg)
    if not extra:
        return long_df
    return pd.concat([long_df, *extra], ignore_index=True)


# The CBECS interval of an energy use intensity, from cbecs_ref.aggregate_cbecs.
# It arrives in kWh/ft2 and leaves in kBtu/ft2, the unit of the EUI columns: the
# standard error and the two ends of the interval are scaled, the relative
# standard error is a percentage. Kept as the last columns of a comparison, so
# the columns before them are in the order they always had.
EUI_SCALED = ["cbecs_eui_se", "cbecs_eui_ci95_low", "cbecs_eui_ci95_high"]
EUI_INTERVAL = ["cbecs_eui_se", "cbecs_eui_rse_pct", "cbecs_eui_ci95_low", "cbecs_eui_ci95_high"]
KWH_PER_FT2_TO_KBTU_PER_FT2 = KWH_TO_TBTU * 1e9


def _within(value: pd.Series, low: pd.Series, high: pd.Series) -> pd.Series:
    """True where value is inside [low, high]; missing where there is no interval or no value."""
    inside = ((value >= low) & (value <= high)).astype("boolean")
    inside[low.isna() | high.isna() | value.isna()] = pd.NA
    return inside


def _eui_interval_last(comp: pd.DataFrame, cols: list[str]) -> pd.DataFrame:
    """The intensity interval in kBtu/ft2, as the last columns. A CBECS frame
    without it (no CBECS at all, or one made before it existed) gives blanks."""
    for c in cols:
        if c not in comp.columns:
            comp[c] = np.nan
    scaled = [c for c in cols if c in EUI_SCALED]
    comp[scaled] = comp[scaled] * KWH_PER_FT2_TO_KBTU_PER_FT2
    # An intensity that is blank has no interval: the floor area row, and a metric
    # with no CBECS value (the all-fuel site total is ComStock only).
    comp.loc[comp["cbecs_eui"].isna(), cols] = np.nan
    return comp[[c for c in comp.columns if c not in cols] + cols]


def _sample_size_last(comp: pd.DataFrame) -> pd.DataFrame:
    """The surveyed CBECS buildings behind each row's CBECS value, as the last column. A reader,
    or a program, needs the count to weigh a difference: an interval from two or three buildings
    is itself uncertain, and one building gives none. Blank where the row has no CBECS value, and
    where the CBECS frame has no count (no CBECS, or a frame made before the count existed)."""
    n = (pd.to_numeric(comp[SAMPLE_SIZE], errors="coerce") if SAMPLE_SIZE in comp.columns
         else pd.Series(np.nan, index=comp.index))
    n = n.where(comp["cbecs_value"].notna())
    comp = comp.drop(columns=[SAMPLE_SIZE], errors="ignore")
    comp[SAMPLE_SIZE] = n.round().astype("Int64")
    return comp


def build_comparison(
    comstock_agg: pd.DataFrame,
    cbecs_totals: pd.DataFrame | None,
    dim: str,
) -> pd.DataFrame:
    """Tidy comparison for one dimension. cbecs_totals=None -> ComStock-only view."""
    metric_keys = ["sqft"] + list(ALL_KWH_METRICS.keys())
    cs_long = comstock_agg.melt(
        id_vars=["category"],
        value_vars=[k for k in metric_keys if k in comstock_agg.columns],
        var_name="metric", value_name="comstock_value",
    )
    cs_long = _add_derived(cs_long, "comstock_value")

    if cbecs_totals is None:
        comp = cs_long.copy()
        for c in ["cbecs_value", "cbecs_se", "cbecs_rse_pct", "cbecs_ci95_low", "cbecs_ci95_high"]:
            comp[c] = np.nan
    else:
        cb_long = _add_derived(cbecs_totals[["category", "metric", "cbecs_value"]], "cbecs_value")
        cb_ci = cbecs_totals[["category", "metric", "cbecs_se", "cbecs_rse_pct",
                              "cbecs_ci95_low", "cbecs_ci95_high",
                              *(c for c in [*EUI_INTERVAL, SAMPLE_SIZE] if c in cbecs_totals.columns)]]
        comp = cs_long.merge(cb_long.merge(cb_ci, on=["category", "metric"], how="left"),
                             on=["category", "metric"], how="outer")

    prov = {k: p for k, (_c, p) in ALL_KWH_METRICS.items()}
    prov.update({k: p for k, (_c, p) in DERIVED.items()})
    prov["sqft"] = "measured"
    comp["provenance"] = comp["metric"].map(prov)
    comp["dimension"] = dim

    # ComStock's all-fuel site total has no CBECS counterpart (propane and
    # district cooling are not surveyed); CBECS wide's site column is the sum of
    # the fuels it does survey, which site_energy.cbecs_fuels carries on both
    # sides. Blanked rather than compared, so no page can call it a gap.
    cs_only = comp["metric"] == "site_energy.total"
    comp.loc[cs_only, ["cbecs_value", "cbecs_se", "cbecs_rse_pct",
                       "cbecs_ci95_low", "cbecs_ci95_high"]] = np.nan

    energy = comp["metric"] != "sqft"
    for c in ["comstock_value", "cbecs_value", "cbecs_se", "cbecs_ci95_low", "cbecs_ci95_high"]:
        comp.loc[energy, c] = comp.loc[energy, c] * KWH_TO_TBTU

    # EUI per category, each side on its OWN floor area. This is what separates an
    # intensity error from a prevalence error: if the EUIs agree but the totals do
    # not, the discrepancy is in how much floor area the segment has, not in how
    # the buildings behave. TBtu * 1e9 / ft2 = kBtu/ft2.
    sq = comp[comp["metric"] == "sqft"].set_index("category")
    for side in ("comstock", "cbecs"):
        area = comp["category"].map(sq[f"{side}_value"])
        comp[f"{side}_eui"] = np.where(
            energy & area.notna() & (area > 0), comp[f"{side}_value"] * 1e9 / area, np.nan)
    comp["eui_pct_diff"] = _pct_of(comp["comstock_eui"], comp["cbecs_eui"])

    comp["pct_diff"] = _pct_of(comp["comstock_value"], comp["cbecs_value"])
    comp["within_cbecs_ci95"] = (
        (comp["comstock_value"] >= comp["cbecs_ci95_low"])
        & (comp["comstock_value"] <= comp["cbecs_ci95_high"])
    ).astype("boolean")
    comp.loc[comp["cbecs_ci95_low"].isna() | comp["comstock_value"].isna(), "within_cbecs_ci95"] = pd.NA

    # The same test on the intensities, each side on its own floor area. It is the
    # stricter one where the floor areas agree: the interval of an intensity is
    # usually narrower than the interval of its total.
    comp = _eui_interval_last(comp, EUI_INTERVAL)
    comp["within_cbecs_eui_ci95"] = _within(
        comp["comstock_eui"], comp["cbecs_eui_ci95_low"], comp["cbecs_eui_ci95_high"])
    comp = _sample_size_last(comp)

    order = ORDERED_CATEGORIES.get(dim)
    if order:
        rank = {c: i for i, c in enumerate(order)}
        comp["_r"] = comp["category"].map(lambda c: rank.get(c, 998) if c != "All" else 999)
        comp = comp.sort_values(["_r", "category", "metric"]).drop(columns="_r")
    return comp.reset_index(drop=True)


# Two-dimensional rollups: every building type crossed with each of these bins.
# Restricted to the headline metrics so the tables stay light; the single-dim
# tables keep the full metric set.
PAIR_DIMS = ["vintage", "census_division", "size_bin"]
PAIR_METRICS = ["sqft", "electricity.total", "natural_gas.total", "site_energy.cbecs_fuels"]


def roll_up_pair(fine: pd.DataFrame, dim: str) -> pd.DataFrame:
    """Sum the fine-grained frame to (building_type x dim)."""
    dim_cols = set(GROUP_COLS) | set(GROUP_EXPRS)
    value_cols = [c for c in fine.columns if c not in dim_cols]
    agg = (fine.groupby(["building_type", dim], as_index=False, dropna=True)[value_cols]
           .sum(min_count=1))          # all-NULL stays NULL; see roll_up
    # the CBECS-comparable site total, from the same four fuel columns the
    # CBECS side sums (cbecs_ref.aggregate_cbecs_pair)
    comps = DERIVED["site_energy.cbecs_fuels"][0]
    if all(c in agg.columns for c in comps):
        agg["site_energy.cbecs_fuels"] = agg[comps].sum(axis=1, min_count=1)
    return agg.rename(columns={dim: "category"})


def build_pair_comparison(cs_agg: pd.DataFrame, cbecs_pair: pd.DataFrame | None,
                          dim: str) -> pd.DataFrame:
    """Tidy comparison keyed on (building_type, category) for the headline metrics."""
    keep = [m for m in PAIR_METRICS if m in cs_agg.columns]
    cs_long = cs_agg.melt(id_vars=["building_type", "category"], value_vars=keep,
                          var_name="metric", value_name="comstock_value")
    if cbecs_pair is not None:
        comp = cs_long.merge(cbecs_pair, on=["building_type", "category", "metric"], how="outer")
    else:
        comp = cs_long.copy()
        for c in ["cbecs_value", "cbecs_ci95_low", "cbecs_ci95_high"]:
            comp[c] = np.nan
    comp["dimension"] = f"building_type_x_{dim}"

    energy = comp["metric"] != "sqft"
    for c in ["comstock_value", "cbecs_value", "cbecs_ci95_low", "cbecs_ci95_high"]:
        comp.loc[energy, c] = comp.loc[energy, c] * KWH_TO_TBTU

    # Per-cell EUI on each side's own floor area, exactly as in build_comparison.
    sq = comp[comp["metric"] == "sqft"].set_index(["building_type", "category"])
    idx = pd.MultiIndex.from_frame(comp[["building_type", "category"]])
    for side in ("comstock", "cbecs"):
        area = pd.Series(idx.map(sq[f"{side}_value"]), index=comp.index)
        comp[f"{side}_eui"] = np.where(
            energy & area.notna() & (area > 0), comp[f"{side}_value"] * 1e9 / area, np.nan)
    comp["eui_pct_diff"] = _pct_of(comp["comstock_eui"], comp["cbecs_eui"])
    comp["pct_diff"] = _pct_of(comp["comstock_value"], comp["cbecs_value"])
    comp = _eui_interval_last(comp, ["cbecs_eui_ci95_low", "cbecs_eui_ci95_high"])
    # The two tests of the stock-wide comparison, on each cell. They are blank where the cell has
    # no interval, so a program that reads the file never takes a missing interval for a value
    # outside it: a plain low <= x <= high is False there.
    comp["within_cbecs_ci95"] = _within(comp["comstock_value"], comp["cbecs_ci95_low"], comp["cbecs_ci95_high"])
    comp["within_cbecs_eui_ci95"] = _within(
        comp["comstock_eui"], comp["cbecs_eui_ci95_low"], comp["cbecs_eui_ci95_high"])
    comp = _sample_size_last(comp)

    order = ORDERED_CATEGORIES.get(dim)
    if order:
        rank = {c: i for i, c in enumerate(order)}
        comp["_r"] = comp["category"].map(lambda c: rank.get(c, 998))
        comp = comp.sort_values(["building_type", "_r", "category", "metric"]).drop(columns="_r")
    return comp.reset_index(drop=True)


def build_fuel_mix(comstock_agg: pd.DataFrame, cbecs_diag: pd.DataFrame | None) -> pd.DataFrame:
    fm = comstock_agg[["category", "sqft", "sqft_zero_gas"]].copy()
    fm["comstock_zero_gas_share"] = fm["sqft_zero_gas"] / fm["sqft"]
    if cbecs_diag is not None:
        fm = fm.merge(
            cbecs_diag[["category", "zero_gas_share"]].rename(
                columns={"zero_gas_share": "cbecs_zero_gas_share"}),
            on="category", how="left")
    else:
        fm["cbecs_zero_gas_share"] = np.nan
    return fm
