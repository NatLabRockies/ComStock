"""
Common clock for the Commercial Gap model.

All hourly profiles in the gap calculation use one clock: Eastern Standard Time (UTC-5, no daylight saving),
hour-ending, as a tz-naive index from {year}-01-01 01:00 to {year+1}-01-01 00:00.

- EIA-930 demand is reported in UTC; eia930.py selects the EST calendar year, so every BA is on EST.
- ComStock (amy2018_r3_2025) and ResStock (2024_amy2018_release_2) OEDI timeseries are already on EST for every
  state, with interval-ending timestamps (checked 2026-12-07: first timestamp 00:15, last 2019-01-01 00:00; the
  morning ramp-up in CA appears 3 h after NY in both datasets).
- The Evolved Energy industrial data is US/Eastern standard time, hour-beginning (shift +1 h to hour-ending).

So no time zone shifts are needed; profiles are only checked for the index.
"""
import pandas as pd


def hourly_index(year=2018):
    """Canonical hour-ending EST index for the gap clock."""
    return pd.date_range(f'{year}-01-01 01:00:00', f'{year + 1}-01-01 00:00:00', freq='h')


def check_hourly_index(df, name, year=2018):
    """Raise if a profile frame is not on the canonical 8760 hour-ending index."""
    expected = hourly_index(year)
    if not df.index.equals(expected):
        missing = expected.difference(df.index)
        extra = df.index.difference(expected)
        raise ValueError(
            f'{name} profiles are not on the gap clock index ({len(df.index)} rows; '
            f'{len(missing)} expected hours missing, first {list(missing[:3])}; '
            f'{len(extra)} unexpected hours, first {list(extra[:3])}).')
