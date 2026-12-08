"""Shared helpers to allocate long hourly profiles between geographies (state -> BA, BA -> county) with fraction tables."""
import logging

import polars as pl

from comstockpostproc.gap.clock import TS

logger = logging.getLogger(__name__)

FRACTION = 'fraction'


def fractions(df, from_col, to_col, value_col):
    """
    Share of each `from_col` group's `value_col` in each `to_col`, as a long frame [from_col, to_col, FRACTION] whose
    fractions sum to 1 within each `from_col`. Pairs with a zero share are dropped. Rows with no `to_col` must be removed
    (and their share logged) by the caller first.
    """
    if df.select(pl.col(to_col).is_null().any()).item():
        raise ValueError(f'fractions: rows without a {to_col} must be removed first')
    pairs = df.group_by([from_col, to_col]).agg(pl.col(value_col).sum())
    totals = pairs.group_by(from_col).agg(pl.col(value_col).sum().alias('_total'))
    empty = totals.filter(pl.col('_total') <= 0)[from_col].sort().to_list()
    if empty:
        logger.warning(f'{from_col}s with no {value_col} in any {to_col} (not allocated): {empty}')
    return (pairs.join(totals.filter(pl.col('_total') > 0), on=from_col)
            .with_columns((pl.col(value_col) / pl.col('_total')).alias(FRACTION))
            .filter(pl.col(FRACTION) != 0)
            .select(from_col, to_col, FRACTION)
            .sort(from_col, to_col))


def allocate(profiles, fracs, from_col, to_col, value_col, name):
    """
    Allocate long hourly profiles [TS, from_col, value_col] to `to_col` with a fraction table [from_col, to_col, FRACTION]:
    each output value is the sum over `from_col` of value x fraction. Energy is conserved for every `from_col` that has
    both a profile and fractions (checked); any `from_col` missing from either side is logged with its energy.
    Returns [TS, to_col, value_col], sorted by to_col then TS.
    """
    profiles = profiles.lazy() if isinstance(profiles, pl.DataFrame) else profiles
    fracs = fracs.lazy() if isinstance(fracs, pl.DataFrame) else fracs
    bad = fracs.group_by(from_col).agg(pl.col(FRACTION).sum()).filter((pl.col(FRACTION) - 1.0).abs() > 1e-9).collect()
    if bad.height:
        raise ValueError(f'{name}: fractions do not sum to 1 for {from_col}s {bad.head(10).to_dicts()}')

    totals = profiles.group_by(from_col).agg(pl.col(value_col).sum()).collect()
    frac_keys = fracs.select(pl.col(from_col).unique()).collect()
    no_fracs = totals.join(frac_keys, on=from_col, how='anti').sort(from_col)
    if no_fracs.height:
        logger.warning(f'{name}: {from_col}s with a profile but no fractions (not allocated): '
                       + ', '.join(f'{k} ({v:,.0f})' for k, v in no_fracs.iter_rows()))
    no_profile = frac_keys.join(totals, on=from_col, how='anti')[from_col].sort().to_list()
    if no_profile:
        logger.info(f'{name}: {from_col}s with fractions but no profile: {no_profile}')

    out = (profiles.join(fracs, on=from_col, how='inner')
           .group_by(TS, to_col)
           .agg((pl.col(value_col) * pl.col(FRACTION)).sum().alias(value_col))
           .sort(to_col, TS)
           .collect())

    allocated_in = totals.join(frac_keys, on=from_col, how='semi')[value_col].sum()
    allocated_out = out[value_col].sum()
    if abs(allocated_out - allocated_in) > 1e-9 * max(abs(allocated_in), 1.0):
        raise ValueError(f'{name}: {from_col} to {to_col} allocation does not conserve energy ({allocated_in} in, {allocated_out} out)')
    return out


def to_wide(df, geo_col, value_col):
    """Long [TS, geo_col, value_col] to a wide polars frame with one column per geography (for plotting and comparisons)."""
    return df.pivot(on=geo_col, index=TS, values=value_col, sort_columns=True).sort(TS)
