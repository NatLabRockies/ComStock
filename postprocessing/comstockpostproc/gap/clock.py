"""
Common clock and frame layout for the Commercial Gap model.

All hourly profiles in the gap calculation use one clock: Eastern Standard Time (UTC-5, no daylight saving),
hour-ending, tz-naive timestamps from {year}-01-01 01:00 to {year+1}-01-01 00:00.

- EIA-930 demand is reported in UTC; eia930.py selects the EST calendar year, so every BA is on EST.
- ComStock (amy2018_r3_2025) and ResStock (2024_amy2018_release_2) OEDI timeseries are already on EST for every
  state, with interval-ending timestamps (checked 2026-12-07: first timestamp 00:15, last 2019-01-01 00:00; the
  morning ramp-up in CA appears 3 h after NY in both datasets).
- The Evolved Energy industrial data is US/Eastern standard time, hour-beginning (shift +1 h to hour-ending).

So no time zone shifts are needed; profiles are only checked against the clock.

Year-start wrap in the ComStock and ResStock OEDI data (found 2026-12-08, every release checked): the buildings are
simulated on local standard time from 1 January 00:00, and the published EST series fills the hours before local
midnight on 1 January with the last hours of the same simulated year (31 December evening). So the first 1 (Central),
2 (Mountain), 3 (Pacific), 4 (Alaska) or 5 (Hawaii) EST hours of a state are 31 December values. fix_year_start_wrap()
replaces them with the same hours of 2 January.

Profiles are long polars frames: one row per (timestamp, geography), with columns
    TS ('timestamp', Datetime[us]), a geography column (BA, STATE or COUNTY) and a value column (MWH or KWH).
"""
import logging
from datetime import datetime

import polars as pl

logger = logging.getLogger(__name__)

TS = 'timestamp'
BA = 'ba'
STATE = 'state'
COUNTY = 'county'
MWH = 'mwh'
KWH = 'kwh'


def hourly_timestamps(year=2018):
    """Canonical hour-ending EST timestamps for the gap clock, as a polars Series named TS."""
    return pl.datetime_range(datetime(year, 1, 1, 1), datetime(year + 1, 1, 1, 0), interval='1h',
                             time_unit='us', eager=True).alias(TS)


def check_hourly(df, name, geo_col, year=2018):
    """
    Raise if a long profile frame is not on the gap clock: every geography must have exactly the 8760 canonical
    timestamps, once each.
    """
    expected = hourly_timestamps(year)
    if df.schema[TS] != pl.Datetime('us'):
        df = df.with_columns(pl.col(TS).cast(pl.Datetime('us')))
    counts = df.group_by(geo_col).agg(
        pl.len().alias('n'),
        pl.col(TS).n_unique().alias('n_unique'),
        pl.col(TS).is_in(expected.implode()).all().alias('on_clock'),
    )
    bad = counts.filter((pl.col('n') != len(expected)) | (pl.col('n_unique') != len(expected)) | ~pl.col('on_clock'))
    if bad.height:
        raise ValueError(f'{name} profiles are not on the gap clock ({len(expected)} hour-ending EST timestamps per {geo_col}); '
                         f'offending {geo_col}s: {bad.head(5).to_dicts()}')


# Hours each state's main standard time zone is behind EST (the zone with most of the state's load). In states that
# span two zones, the counties in the minority zone keep a wrapped share in their first hours (small: KY, FL, IN, MI,
# TN, TX, ND, SD, NE, KS, ID and OR show it in the raw data as a step of a few percent at most).
STATE_HOURS_BEHIND_EST = {
    **{s: 1 for s in ('AL', 'AR', 'IA', 'IL', 'KS', 'LA', 'MN', 'MO', 'MS', 'ND', 'NE', 'OK', 'SD', 'TN', 'TX', 'WI')},
    **{s: 2 for s in ('AZ', 'CO', 'ID', 'MT', 'NM', 'UT', 'WY')},
    **{s: 3 for s in ('CA', 'NV', 'OR', 'WA')},
    'AK': 4,
    'HI': 5,
}
YEAR_START_FIX = 'jan2_v1'  # cache parameter: change it when fix_year_start_wrap changes


def fix_year_start_wrap(df, name, value_col, geo_col=STATE, year=2018):
    """
    Replace each state's wrapped first hours (see module docstring) with the values of the same hours on 2 January.
    Takes and returns a long frame [TS, geo_col, value_col] on the gap clock; states not in STATE_HOURS_BEHIND_EST are
    on EST and unchanged.
    """
    first = datetime(year, 1, 1, 1)
    max_wrapped = max(STATE_HOURS_BEHIND_EST.values())
    behind = pl.DataFrame({geo_col: list(STATE_HOURS_BEHIND_EST), 'n_wrapped': list(STATE_HOURS_BEHIND_EST.values())})
    jan2 = (df.select((pl.col(TS) - pl.duration(days=1)).alias(TS), geo_col, pl.col(value_col).alias('jan2'))
            .filter((pl.col(TS) >= first) & (pl.col(TS) < first + pl.duration(hours=max_wrapped))))
    wrapped = (pl.col(TS) - first) < pl.duration(hours=1) * pl.col('n_wrapped').fill_null(0)
    out = (df.join(behind, on=geo_col, how='left')
           .join(jan2, on=[TS, geo_col], how='left')
           .with_columns(wrapped.alias('wrapped'))
           .with_columns(pl.when(pl.col('wrapped')).then(pl.col('jan2')).otherwise(pl.col(value_col)).alias(value_col)))
    w = out.filter(pl.col('wrapped'))
    logger.info(f"{name}: replaced {w.height} wrapped year-start state-hours in {w[geo_col].n_unique()} states with 2 January values "
                f"(net change {(w[value_col].sum() - df.join(w.select(TS, geo_col), on=[TS, geo_col])[value_col].sum()):+,.0f} {value_col}).")
    return out.select(df.columns).sort(geo_col, TS)


def to_hour_beginning(expr=None):
    """Hour-beginning time of an hour-ending timestamp (for calendar features: the hour ending at midnight belongs to the day it ends)."""
    expr = pl.col(TS) if expr is None else expr
    return expr - pl.duration(hours=1)
