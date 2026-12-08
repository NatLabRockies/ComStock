"""
State-level industrial ('productive' sector) load model fitted to restricted Evolved Energy Research (EER) hourly data.

Model:

    L(state, t) = A(state, BA) x P(state, month, day type, hour) x (1 + a + b x HDD(state, day) + c x CDD(state, day)) / N

    P      calendar template: mean of hourly load / annual mean load, by month, day type (Monday..Sunday, 8 = federal
           holiday) and hour of day (hour beginning, EST), over the training years
    a,b,c  daily weather factor, least squares of (daily load / daily template - 1) on state population-weighted
           degree days (NOAA CPC)
    A      EIA-861 industrial sales of the state in the BA; N normalizes the 2018 profile to sum to 1

2,307 values per state. 2018 (the gap year) is held out of the fit, so the 2018 profile is a prediction from calendar
and public weather data, not EER's 2018 data.

DATA HANDLING. The EER data may not be published or shared in any form that lets a third party reconstruct 365 days
of hourly load, and the series needs EER's written consent to be shared. Until EER signs off on this model:
    - the EER data and the fitted coefficient file stay in the restricted folder; pass their paths at run time
      (nothing in this repository points to them, and nothing is cached to truth_data/gap_processed),
    - EERIndustrialProfile.PUBLISHABLE is False, so CommercialGap.upload_to_oedi refuses to upload a gap built with it.
This module contains no EER data.

    python -m comstockpostproc.gap.industrial_eer fit <EER parquet> <output coefficient json>
"""
import argparse
import datetime as dt
import json
import logging
import os

import numpy as np
import polars as pl

from comstockpostproc.gap.clock import TS, BA, MWH, hourly_timestamps, to_hour_beginning
from comstockpostproc.gap.degreedays import DegreeDays
from comstockpostproc.gap.eia861 import EIA861, clean_861_sales

logger = logging.getLogger(__name__)

MODEL_VERSION = 'eer_m3_v1'
HOLDOUT_YEAR = 2018
HOLIDAY = 8  # day type of federal holidays; Monday..Sunday are 1..7 (polars weekday)
EER_META_COLS = ('sector', 'subsector', 'dispatch_feeder', 'weather_datetime')
STATE_ABBR = {
    'alabama': 'AL', 'alaska': 'AK', 'arizona': 'AZ', 'arkansas': 'AR', 'california': 'CA', 'colorado': 'CO', 'connecticut': 'CT',
    'delaware': 'DE', 'district of columbia': 'DC', 'florida': 'FL', 'georgia': 'GA', 'hawaii': 'HI', 'idaho': 'ID', 'illinois': 'IL',
    'indiana': 'IN', 'iowa': 'IA', 'kansas': 'KS', 'kentucky': 'KY', 'louisiana': 'LA', 'maine': 'ME', 'maryland': 'MD',
    'massachusetts': 'MA', 'michigan': 'MI', 'minnesota': 'MN', 'mississippi': 'MS', 'missouri': 'MO', 'montana': 'MT',
    'nebraska': 'NE', 'nevada': 'NV', 'new hampshire': 'NH', 'new jersey': 'NJ', 'new mexico': 'NM', 'new york': 'NY',
    'north carolina': 'NC', 'north dakota': 'ND', 'ohio': 'OH', 'oklahoma': 'OK', 'oregon': 'OR', 'pennsylvania': 'PA',
    'rhode island': 'RI', 'south carolina': 'SC', 'south dakota': 'SD', 'tennessee': 'TN', 'texas': 'TX', 'utah': 'UT',
    'vermont': 'VT', 'virginia': 'VA', 'washington': 'WA', 'west virginia': 'WV', 'wisconsin': 'WI', 'wyoming': 'WY'}


# ---------------------------------------------------------------------- calendar
def _nth_weekday(y, m, wd, n):
    """n-th weekday wd (0 = Monday) of a month; n = -1 is the last."""
    if n > 0:
        d = dt.date(y, m, 1)
        d += dt.timedelta((wd - d.weekday()) % 7)
        return d + dt.timedelta(7 * (n - 1))
    d = (dt.date(y, m + 1, 1) if m < 12 else dt.date(y + 1, 1, 1)) - dt.timedelta(1)
    return d - dt.timedelta((d.weekday() - wd) % 7)


def _observed(d):
    return d - dt.timedelta(1) if d.weekday() == 5 else d + dt.timedelta(1) if d.weekday() == 6 else d


def federal_holidays(years):
    """Observed dates of the federal holidays most industry closes for (no Columbus or Veterans Day), as a frame ['date']."""
    days = []
    for y in years:
        days += [_observed(dt.date(y, 1, 1)), _nth_weekday(y, 1, 0, 3), _nth_weekday(y, 2, 0, 3), _nth_weekday(y, 5, 0, -1),
                 _observed(dt.date(y, 7, 4)), _nth_weekday(y, 9, 0, 1), _nth_weekday(y, 11, 3, 4), _observed(dt.date(y, 12, 25))]
    return pl.DataFrame({'date': days}).with_columns(pl.lit(True).alias('holiday'))


def add_calendar(df, hour_beginning):
    """Add date, month 'm', day type 'dt' (1..7, 8 = holiday) and hour 'h' from an hour-beginning datetime expression."""
    years = df.select(hour_beginning.dt.year().unique()).to_series().to_list()
    return (df.with_columns(hour_beginning.dt.date().alias('date'), hour_beginning.dt.month().alias('m'),
                            hour_beginning.dt.hour().alias('h'), hour_beginning.dt.weekday().alias('_wd'))
            .join(federal_holidays(years), on='date', how='left')
            .with_columns(pl.when(pl.col('holiday')).then(HOLIDAY).otherwise(pl.col('_wd')).alias('dt'))
            .drop('_wd', 'holiday'))


# ---------------------------------------------------------------------- fit
def load_eer_productive(path):
    """EER 'productive' sector hourly load by state [t (hour beginning, EST), state, mwh], summed over subsectors."""
    lf = pl.scan_parquet(path)
    names = [c for c in lf.collect_schema().names() if c not in EER_META_COLS]
    return (lf.filter(pl.col('sector') == 'productive')
            .group_by(pl.col('weather_datetime').str.to_datetime('%Y-%m-%d %H:%M:%S').alias('t'))
            .agg(pl.col(names).cast(pl.Float64).sum())
            .collect()
            .unpivot(index='t', variable_name='name', value_name=MWH)
            .with_columns(pl.col('name').replace_strict(STATE_ABBR).alias('state'))
            .drop('name'))


def fit(eer_path):
    """Fit the template and weather coefficients on every year except HOLDOUT_YEAR. Returns the coefficient dict."""
    df = load_eer_productive(eer_path)
    df = (add_calendar(df, pl.col('t'))
          .with_columns(pl.col('t').dt.year().alias('y'))
          .with_columns((pl.col(MWH) / pl.col(MWH).mean().over('state', 'y')).alias('v'))
          .filter(pl.col('y') != HOLDOUT_YEAR))
    years = sorted(df['y'].unique().to_list())
    template = df.group_by('state', 'm', 'dt', 'h').agg(pl.col('v').mean().alias('p'))

    dd = DegreeDays(year='All').data
    daily = (df.join(template, on=['state', 'm', 'dt', 'h'])
             .group_by('state', 'date').agg((pl.col('v').sum() / pl.col('p').sum() - 1).alias('r'))
             .join(dd, on=['state', 'date'], how='inner'))
    weather_years = sorted(daily['date'].dt.year().unique().to_list())

    grid = pl.DataFrame({'m': range(1, 13)}).join(pl.DataFrame({'dt': range(1, 9)}), how='cross').join(
        pl.DataFrame({'h': range(24)}), how='cross')
    states = {}
    for (st,), t in template.group_by('state'):
        p = grid.join(t, on=['m', 'dt', 'h'], how='left').sort('m', 'dt', 'h')['p']
        q = daily.filter(pl.col('state') == st)
        if q.height >= 30:
            X = np.c_[np.ones(q.height), q['hdd'].to_numpy(), q['cdd'].to_numpy()]
            a, b, c = np.linalg.lstsq(X, q['r'].to_numpy(), rcond=None)[0].tolist()
        else:
            a = b = c = 0.0  # no degree days (AK, HI): calendar template only
        states[st] = {'a': a, 'b': b, 'c': c, 'template': [None if v is None else round(v, 6) for v in p.to_list()]}
    return {
        'model_version': MODEL_VERSION,
        'description': 'State productive-sector template P(month, day type, hour) x daily (1 + a + b HDD + c CDD); '
                       'template index order month 1-12, day type 1-8 (Mon..Sun, 8 = federal holiday), hour 0-23 (hour beginning, EST); '
                       'null where a month has no federal holiday.',
        'restricted': 'Derived from Evolved Energy Research data. Do not publish or share until EER signs off.',
        'holdout_year': HOLDOUT_YEAR, 'template_years': years, 'weather_years': weather_years,
        'created_utc': dt.datetime.now(dt.timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ'),
        'states': dict(sorted(states.items())),
    }


# ---------------------------------------------------------------------- apply
def state_shares(coefficients, year=2018):
    """
    Predicted hourly share of each state's annual industrial load [TS, 'state', 'share'] on the gap clock (hour-ending
    EST); shares sum to 1 per state.
    """
    rows = []
    for st, c in coefficients['states'].items():
        t = np.array([np.nan if v is None else v for v in c['template']], dtype=float).reshape(12, 8, 24)
        t[:, HOLIDAY - 1, :] = np.where(np.isnan(t[:, HOLIDAY - 1, :]), t[:, 6, :], t[:, HOLIDAY - 1, :])  # no holiday data: Sunday
        rows.append(pl.DataFrame({'state': st, 'm': np.repeat(np.arange(1, 13), 8 * 24), 'dt': np.tile(np.repeat(np.arange(1, 9), 24), 12),
                                  'h': np.tile(np.arange(24), 12 * 8), 'p': t.ravel(), 'a': c['a'], 'b': c['b'], 'c': c['c']},
                                 schema_overrides={'m': pl.Int8, 'dt': pl.Int8, 'h': pl.Int8}))
    template = pl.concat(rows)
    clock = add_calendar(hourly_timestamps(year).to_frame(), to_hour_beginning()).with_columns(pl.col('m', 'dt', 'h').cast(pl.Int8))
    dd = DegreeDays(year=year).data
    out = (clock.join(template, on=['m', 'dt', 'h'])
           .join(dd, on=['state', 'date'], how='left')
           .with_columns((pl.col('p') * (1 + pl.col('a') + pl.col('b') * pl.col('hdd').fill_null(0) + pl.col('c') * pl.col('cdd').fill_null(0)))
                         .clip(lower_bound=0).alias('x')))
    return out.select(TS, 'state', (pl.col('x') / pl.col('x').sum().over('state')).alias('share')).sort('state', TS)


class EERIndustrialProfile:
    # Derived from restricted EER data: not publishable until EER signs off (see module docstring).
    PUBLISHABLE = False

    def __init__(self, coefficients_path):
        """
        Industrial profiles by BA [TS, BA, MWH] from the EER-fitted state model: each state's predicted 2018 shape
        times the EIA-861 industrial sales of that state in each BA, summed over states.

        Args:
            coefficients_path: coefficient JSON written by `fit` (kept in the restricted folder). Built on each run, never cached.
        """
        if not coefficients_path or not os.path.exists(coefficients_path):
            raise FileNotFoundError(f'EER industrial coefficients not found: {coefficients_path!r}. Pass the path to the fitted '
                                    'coefficient JSON in the restricted folder (see industrial_eer.py).')
        with open(coefficients_path) as f:
            self.coefficients = json.load(f)
        self.version = self.coefficients['model_version']
        self.data = self.ba_profiles()

    @staticmethod
    def version_of(coefficients_path):
        with open(coefficients_path) as f:
            return json.load(f)['model_version']

    def ba_profiles(self):
        shares = state_shares(self.coefficients)
        sales = (clean_861_sales(EIA861(segment='Industrial', measure='Sales').data)
                 .filter(pl.col('BA Code').is_not_null())
                 .group_by(pl.col('State').alias('state'), pl.col('BA Code').alias(BA))
                 .agg(pl.col('INDUSTRIAL_Sales_MWh').sum().alias('sales'))
                 .filter(pl.col('sales') != 0))
        missing = sales.join(shares.select('state').unique(), on='state', how='anti')
        if missing.height:
            # a state without a fitted model uses the sales-weighted mean shape of the others
            logger.warning(f"EER industrial: no model for states {sorted(missing['state'].unique().to_list())} "
                           f"({missing['sales'].sum():,.0f} MWh); using the national mean shape")
            w = sales.group_by('state').agg(pl.col('sales').sum())
            national = (shares.join(w, on='state').group_by(TS).agg((pl.col('share') * pl.col('sales')).sum().alias('share'))
                        .with_columns(pl.col('share') / pl.col('share').sum()))
            shares = pl.concat([shares, missing.select('state').unique().join(national, how='cross').select(TS, 'state', 'share')])
        out = (shares.join(sales, on='state')
               .group_by(TS, BA).agg((pl.col('share') * pl.col('sales')).sum().alias(MWH))
               .sort(BA, TS))
        logger.info(f'EER industrial ({self.version}): {out[MWH].sum() / 1e6:,.1f} TWh in {out[BA].n_unique()} BAs')
        return out


def main(argv=None):
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = p.add_subparsers(dest='cmd', required=True)
    f = sub.add_parser('fit', help='fit the model to the EER data and write the coefficient JSON (restricted)')
    f.add_argument('eer_parquet')
    f.add_argument('output_json')
    a = p.parse_args(argv)
    logging.basicConfig(level='INFO')
    if a.cmd == 'fit':
        coefficients = fit(a.eer_parquet)
        with open(a.output_json, 'w') as fh:
            json.dump(coefficients, fh)
        logger.info(f"Wrote {len(coefficients['states'])} state models ({MODEL_VERSION}) to {a.output_json}")


if __name__ == '__main__':
    main()
