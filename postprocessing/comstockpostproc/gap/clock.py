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

Profiles are long polars frames: one row per (timestamp, geography), with columns
    TS ('timestamp', Datetime[us]), a geography column (BA, STATE or COUNTY) and a value column (MWH or KWH).
"""
from datetime import datetime

import polars as pl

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


def to_hour_beginning(expr=None):
    """Hour-beginning time of an hour-ending timestamp (for calendar features: the hour ending at midnight belongs to the day it ends)."""
    expr = pl.col(TS) if expr is None else expr
    return expr - pl.duration(hours=1)
