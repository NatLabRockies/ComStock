# ComStock™, Copyright (c) 2025 Alliance for Sustainable Energy, LLC. All rights reserved.
# See top level LICENSE.txt file for license terms.
"""CBECS jackknife replicate-weight confidence intervals.

Port of the variance math in ComStock's comstockpostproc/rse_utils_mixin.py
(EIA CBECS 2018 Technical Documentation, "Use of Replicate Weights"):

    Var(theta) = kappa * sum_r (theta_r - theta)^2,   kappa = (R-1)/R

Vectorized over many value columns at once: for each group we compute the
full-sample weighted total and the R replicate totals per metric.

The same formula gives the variance of a ratio of two totals, such as an energy
use intensity (energy over floor area): theta is the ratio, and theta_r is the
ratio calculated again with replicate weight r. rse_utils_mixin.rse_by_group_ratio
does the same. A replicate that has more floor area also has more energy, so part
of the sampling error cancels in the ratio: the interval of an intensity is
usually narrower than the interval of its total.
"""

from __future__ import annotations

import re

import numpy as np
import pandas as pd

REP_RE = re.compile(r"^Unknown Eligibility and Nonresponse Adjusted Replicate Weight (\d+)$")


def replicate_cols(df: pd.DataFrame) -> list[str]:
    cols = [c for c in df.columns if REP_RE.match(c)]
    if not cols:
        raise ValueError("No CBECS replicate weight columns found.")
    cols.sort(key=lambda c: int(REP_RE.match(c).group(1)))
    return cols


# A ratio that is the same in every replicate, to this relative precision, has no
# sampling variance to report: one building is behind it, or buildings that all
# have the same ratio. Rounding leaves about 1e-16 of the ratio, never exactly 0.
SAME_RATIO_RTOL = 1e-9
RATIO_COLS = ["ratio", "ratio_se", "ratio_rse_pct", "ratio_ci95_low", "ratio_ci95_high"]


def _ratio_se(theta: np.ndarray, rep_theta: np.ndarray, den: int, kappa: float) -> tuple[np.ndarray, np.ndarray]:
    """Each total over the total of row `den`, and the jackknife standard error of that ratio.

    theta is the m full-sample totals and rep_theta the m x R replicate totals.
    The ratio is calculated again with each replicate weight, as each total is.
    A replicate in which the group has none of the denominator gives no ratio,
    so the group then has no standard error (NaN): too few surveyed buildings
    are behind it. rse_utils_mixin.rse_by_group_ratio has the same rule. A [x, x]
    interval from the replicates that are left would make any ComStock value a
    significant difference on the strength of as little as one building.
    """
    a, rep_a = theta[den], rep_theta[den]
    nan = np.full(len(theta), np.nan)
    if not a > 0:
        return nan, nan
    ratio = theta / a
    if not (rep_a > 0).all():
        return ratio, nan
    se = np.sqrt(kappa * ((rep_theta / rep_a - ratio[:, None]) ** 2).sum(axis=1))
    return ratio, np.where(se > SAME_RATIO_RTOL * np.abs(ratio), se, np.nan)


def grouped_totals_with_ci(
    df: pd.DataFrame,
    value_cols: list[str],
    by: str,
    weight_col: str = "weight",
    ratio_to: str | None = None,
) -> pd.DataFrame:
    """Weighted totals of each value column per group, with jackknife 95% CIs.

    Returns tidy rows: [by, metric, estimate, se, rse_pct, ci95_low, ci95_high, records].
    records is the number of surveyed records in the group, the same on each of its rows: the
    sample behind the estimate, which a reader needs to judge how much an interval is worth.

    ratio_to names one of the value columns (the floor area). Each row then also
    has the ratio of its total to that column's total, with the jackknife
    interval of the ratio (RATIO_COLS): [ratio, ratio_se, ratio_rse_pct,
    ratio_ci95_low, ratio_ci95_high]. The row of ratio_to itself has none. A
    ratio has no interval where its total is zero, as a total has none, and
    where _ratio_se gives no standard error.

    CBECS leaves consumption BLANK for a building that does not use the fuel or
    end use, so a blank in a published column counts as zero, and a group with
    no users totals zero with zero variance. Measured on CBECS 2018 wide: every
    blank natural-gas total falls on "Natural gas used = No" (1,102 of 1,102),
    every blank electricity total on "Electricity used = No" (42 of 42). A column
    CBECS does not publish at all -- blank in EVERY record of the frame, e.g.
    propane -- is NaN in every group, never zero. "Published" is decided over
    the whole frame rather than per group: deciding it per group turned a group
    with no users of a fuel into "no value" instead of 0.
    """
    reps = replicate_cols(df)
    kappa = (len(reps) - 1) / len(reps)
    published = df[value_cols].apply(pd.to_numeric, errors="coerce").notna().any(axis=0).to_numpy()
    den = value_cols.index(ratio_to) if ratio_to is not None else None
    rows = []
    for key, g in df.groupby(by, dropna=False, observed=True):
        w = pd.to_numeric(g[weight_col], errors="coerce").to_numpy(float)
        rep_w = g[reps].apply(pd.to_numeric, errors="coerce").to_numpy(float)  # n x R
        vals = g[value_cols].apply(pd.to_numeric, errors="coerce").to_numpy(float)  # n x m
        x = np.nan_to_num(vals, nan=0.0)                   # blank = not used = 0
        theta = x.T @ np.nan_to_num(w)                     # m
        rep_theta = x.T @ np.nan_to_num(rep_w)             # m x R
        var = kappa * ((rep_theta - theta[:, None]) ** 2).sum(axis=1)
        se = np.sqrt(var)
        if den is not None:
            ratio, ratio_se = _ratio_se(theta, rep_theta, den, kappa)
        for i, m in enumerate(value_cols):
            est = float(theta[i]) if published[i] else np.nan
            s = float(se[i]) if published[i] else np.nan
            # A zero total means no surveyed record in the group uses it, so every
            # replicate is zero too and the SE is 0 by construction, not by
            # precision. Report no interval: a [0, 0] "CI" made any ComStock value
            # a significant gap on the strength of as little as one building.
            if est == 0.0:
                s = np.nan
            has_ci = est == est and s == s
            row = {
                by: key,
                "metric_col": m,
                "estimate": est,
                "se": s,
                "rse_pct": (100.0 * s / est) if has_ci and est else np.nan,
                "ci95_low": max(est - 1.96 * s, 0.0) if has_ci else np.nan,
                "ci95_high": est + 1.96 * s if has_ci else np.nan,
                "records": len(g),
            }
            if den is not None:
                # The same rules as the total above: unpublished is missing, and a
                # zero total has a ratio of 0 with no interval.
                own = published[i] and i != den
                r = float(ratio[i]) if own else np.nan
                rs = float(ratio_se[i]) if own and est != 0.0 else np.nan
                has_ci = r == r and rs == rs
                row.update({
                    "ratio": r,
                    "ratio_se": rs,
                    "ratio_rse_pct": (100.0 * rs / r) if has_ci and r else np.nan,
                    "ratio_ci95_low": max(r - 1.96 * rs, 0.0) if has_ci else np.nan,
                    "ratio_ci95_high": r + 1.96 * rs if has_ci else np.nan,
                })
            rows.append(row)
    return pd.DataFrame(rows)
