import os
import logging

import boto3
import botocore
import polars as pl

from comstockpostproc.naming_mixin import NamingMixin
from comstockpostproc.s3_utilities_mixin import S3UtilitiesMixin
from comstockpostproc.gap.cache import load_or_build

logging.basicConfig(level=logging.INFO)
logger = logging.getLogger(__name__)

FILE_DICT = {
    2013: 'f8262013.xls',
    2014: 'f8262014.xls',
    2015: 'f8262015.xls',
    2016: 'f8262016.xls',
    2017: 'retail_sales_2017.xlsx',
    2018: 'retail_sales_2018.xlsx',
    2019: 'retail_sales_2019.xlsx',
    2020: 'retail_sales_2020.xlsx',
    2021: 'sales_ult_cust_2021.xlsx',
    2022: 'sales_ult_cust_2022.xlsx',
    2023: 'sales_ult_cust_2023.xlsx'
}

TYPES = ['Annual', 'Monthly', 'Short', 'Meters', 'Operational']
SEGMENTS = ['Commercial', 'Residential', 'Industrial', 'Transportation', 'Total']
MEASURES = ['Revenues', 'Sales', 'Customers']

# EIA-861 BA codes that the EIA-930 profiles (as processed in eia930.py) report under a different code.
# 861 codes with no 930 profile and no mapping are dropped by the gap calculation (logged there):
#   SEC  - active BA, but not in the processed 930 regions, so its demand isn't in any 930 total either
#   OVEC - separate BA until its Dec 2018 retirement into PJM; 2018 demand is not in the PJM profile
#   NBSO, AMPL, CEA, HECO - outside the lower-48 930 BAs
BA_861_TO_930 = {
    'CPLW': 'CPLE',  # eia930.py combines CPLW into CPLE
    'SEPA': 'SOCO',  # generation-only BA; its two retail utilities (GA) are inside Southern Company's area
}

DESC_COLS = ['Data Year', 'Utility Number', 'Utility Name', 'Part', 'Service Type', 'Data Type', 'State', 'Ownership', 'BA Code']


def map_861_ba_to_930(ba_codes):
    """Map EIA-861 BA codes (a polars Expr or Series) onto the BA codes used for the EIA-930 demand profiles."""
    return ba_codes.replace(BA_861_TO_930)


def clean_861_sales(df):
    """
    Filter EIA-861 Sales to Ultimate Customers rows so each kWh of sales is counted once. Used for every
    component so they all describe the same population:
        - Part C rows are dropped. In retail-choice states the same kWh is reported twice: once by the
          energy supplier (Part B, energy-only) and once by the delivery utility (Part C, delivery-only).
        - 'Behind the Meter' rows are third-party on-site generation sales, not grid load.
    Utility Number 99999 rows are kept: they are EIA's state adjustments and carry a BA code. The Part B
    adjustments reconcile marketer sales to the delivery utilities' customer classes (in 2018, Part B
    including 99999 equals Part C for every state, BA and sector; PJM industrial has 80 TWh of them).
    BA codes are mapped onto the EIA-930 codes. Rows with a missing Part or Ownership are kept.
    Works on a polars DataFrame or LazyFrame.
    """
    cols = df.collect_schema().names()
    if 'Part' in cols:
        df = df.filter(pl.col('Part').ne_missing('C'))
    if 'Ownership' in cols:
        df = df.filter(pl.col('Ownership').ne_missing('Behind the Meter'))
    if 'BA Code' in cols:
        df = df.with_columns(map_861_ba_to_930(pl.col('BA Code')))
    return df


# cell values read as missing, as pandas does by default (e.g. BA Code 'NA' for Alaska utilities is missing, not a BA)
NA_STRINGS = ['', '#N/A', '#N/A N/A', '#NA', '-1.#IND', '-1.#QNAN', '-NaN', '-nan', '1.#IND', '1.#QNAN', '<NA>',
              'N/A', 'NA', 'NULL', 'NaN', 'None', 'n/a', 'nan', 'null']


def read_excel_raw(path, sheet_name):
    """Read a sheet with every cell as a string and no header; NA_STRINGS become null."""
    df = pl.read_excel(path, sheet_name=sheet_name, engine='calamine', has_header=False, infer_schema_length=0)
    return df.with_columns(pl.all().replace(NA_STRINGS, None))


def header_rows(df, n):
    """The first n rows as lists of header cells, with merged (blank) cells in all but the last row filled from the left."""
    rows = [list(r) for r in df.head(n).rows()]
    for r in rows[:-1]:
        last = None
        for i, v in enumerate(r):
            if v is None:
                r[i] = last
            else:
                last = v
    return rows


def auto_cast(df, na_values=('.',)):
    """
    Cast string columns to numbers where every non-null value parses, as pandas does on read: Int64 if every value is
    integral and present, otherwise Float64. `na_values` are treated as missing.
    """
    casts = []
    for c in df.columns:
        s = df[c]
        if s.dtype != pl.String:
            continue
        s = s.replace(list(na_values), None) if na_values else s
        f = s.cast(pl.Float64, strict=False)
        if f.null_count() != s.null_count():
            casts.append(s)  # not numeric; keep strings (with na_values as null)
        elif f.null_count() == 0 and f.len() and (f == f.round(0)).all():
            casts.append(f.cast(pl.Int64))
        else:
            casts.append(f)
    return df.with_columns(casts)


class EIA861(NamingMixin, S3UtilitiesMixin):
    def __init__(self, truth_data_version='v01', type='Annual', year=2018, reload_from_saved=True, segment='All', measure='All'):
        """
        A class to load and process EIA 861 Annual and Monthly electricity sales data reported from EIA Form 861
        Args:
            truth_data_version (string): The version of EIA truth data. 'v01'
            type (String): one of 'Annual', 'Monthly', 'Short', or 'Meters'. Default 'Annual'
            year (Int or String): The reporting year. If type='Monthly', available years are 2013-2023 or 'All' to receive all.
            reload_from_saved (Bool): reload from processed data if available
            segment (List, String): any of ['Commercial', 'Residential', 'Industrial', 'Transportation', 'Total'], or 'All'
            measure (List, String): any of ['Revenues', 'Sales', 'Customers'], or 'All'

        Attributes:
            data (polars.DataFrame): one row per source row. Annual columns: DESC_COLS plus '{SEGMENT}_{Measure}_{unit}' values
                (MWh, kUSD, ct; missing values are 0). Monthly: 'Year', 'Month', 'State' plus value columns for the state totals.
        """
        self.truth_data_version = truth_data_version
        self.type = type
        self.year = year
        self.reload_from_saved = reload_from_saved
        current_dir = os.path.dirname(os.path.abspath(__file__))
        self.truth_data_dir = os.path.join(current_dir, '..', '..', 'truth_data', self.truth_data_version)
        self.processed_dir = os.path.join(self.truth_data_dir, 'gap_processed')

        if type not in TYPES:
            raise ValueError(f'Type argument value {type} not supported; use one of {TYPES}')

        segment_str = segment
        if segment == 'All':
            self.segment = SEGMENTS
        elif isinstance(segment, str) and segment in SEGMENTS:
            self.segment = [segment]
        elif isinstance(segment, list) and all(s in SEGMENTS for s in segment):
            self.segment = segment
            segment_str = '_'.join(segment)
        else:
            raise ValueError(f"Segment input should be 'All' or one of {SEGMENTS}. Received: {segment}.")

        measure_str = measure
        if measure == 'All':
            self.measure = MEASURES
        elif isinstance(measure, str) and measure in MEASURES:
            self.measure = [measure]
        elif isinstance(measure, list) and all(m in MEASURES for m in measure):
            self.measure = measure
            measure_str = '_'.join(measure)
        else:
            raise ValueError(f"Measure input should be 'All' or any of {MEASURES}. Received: {measure}.")

        self.s3_client = boto3.client('s3', config=botocore.client.Config(max_pool_connections=50))
        os.makedirs(self.processed_dir, exist_ok=True)

        name = f'eia861_{self.type}_{self.year}_{segment_str}_{measure_str}'
        self.data = load_or_build(self.processed_dir, name,
                                  {'type': type, 'year': year, 'segment': self.segment, 'measure': self.measure},
                                  self.load_truth_data, reload=reload_from_saved)

    def truth_file(self, year, filename):
        return self.download_truth_data_file(f'truth_data/{self.truth_data_version}/EIA/EIA Form 861/{year}/{filename}')

    def load_truth_data(self):
        if self.type == 'Annual':
            return self.process_annual_data(self.truth_file(self.year, f'Sales_Ult_Cust_{self.year}.xlsx'))
        if self.type == 'Monthly':
            years = FILE_DICT if self.year == 'All' else {self.year: FILE_DICT[self.year]}
            return self.process_monthly_data({y: self.truth_file(y, f) for y, f in years.items()})
        if self.type == 'Short':
            return self.process_short_data(self.truth_file(self.year, f'Short_Form_{self.year}.xlsx'))
        if self.type == 'Meters':
            return self.process_meters_data(self.truth_file(self.year, f'Advanced_Meters_{self.year}.xlsx'))
        raise ValueError(f'Type argument value {self.type} not supported')

    @staticmethod
    def sales_column_names(df):
        """
        Names for a Sales to Ultimate Customers sheet with a 3-row header (segment / measure / unit). Descriptive
        columns (no measure) take the first line of the unit row; value columns are '{SEGMENT}_{Measure}_{unit}'.
        """
        top, mid, unit = header_rows(df, 3)
        names = []
        for t, m, u in zip(top, mid, unit):
            if m is None:
                names.append(u.split('\n')[0])
            else:
                u = u.replace('Megawatthours', 'MWh').replace('Thousand Dollars', 'kUSD').replace('Count', 'ct')
                names.append(f'{t}_{m}_{u}')
        return names

    def value_columns(self, columns):
        """Value columns for the selected segments and measures."""
        cols = [c for c in columns if any(s.upper() in c for s in self.segment)]
        return [c for c in cols if any(m in c for m in self.measure)]

    def process_annual_data(self, path):
        logger.info('Loading EIA 861 Annual Sales to Ultimate Consumers data')
        raw = read_excel_raw(path, 'States')
        names = self.sales_column_names(raw)
        df = raw.slice(3).rename(dict(zip(raw.columns, names)))
        data_cols = self.value_columns([c for c in names if c not in DESC_COLS])
        df = (df.select(DESC_COLS + data_cols)
              .with_columns(pl.col(DESC_COLS).replace('.', None),
                            pl.col(data_cols).replace('.', None).cast(pl.Float64).fill_null(0.0))
              .filter(pl.col('Data Year') == str(self.year))  # drops the note row
              .with_columns(pl.col('Data Year', 'Utility Number').cast(pl.Int64)))
        return df

    def process_monthly_data(self, paths):
        logger.info('Loading EIA 861 Monthly Sales data')
        frames = []
        for year, path in paths.items():
            sheet = 'Retail Sales - States' if year == 2013 else 'Sales Ultimate Cust. -States'
            raw = read_excel_raw(path, sheet)
            names = self.sales_column_names(raw)
            df = raw.slice(3).rename(dict(zip(raw.columns, names)))
            tot_name = 'State Total' if year in [2022, 2023] else 'Total EPM'
            numeric = [c for c in names if any(x in c for x in ['Revenue', 'Sales', 'Customers'])]
            data_cols = self.value_columns(numeric)
            frames.append(df.filter(pl.col('Utility Name') == tot_name)
                          .select(pl.col('Year', 'Month').cast(pl.Float64).cast(pl.Int64), 'State',
                                  pl.col(data_cols).cast(pl.Float64).fill_null(0.0)))
        return pl.concat(frames, how='vertical')

    def process_short_data(self, path):
        logger.info('Loading EIA 861 Short Form data')
        raw = read_excel_raw(path, '861S')
        df = raw.slice(1).rename(dict(zip(raw.columns, raw.row(0))))
        df = df.with_columns(pl.col('Utility Number').replace('.', None)).filter(pl.col('Utility Number').is_not_null())
        return auto_cast(df)

    def process_meters_data(self, path):
        logger.info('Loading EIA 861 Advanced Meters data')
        raw = read_excel_raw(path, 'states')
        top, sub = header_rows(raw, 2)
        names = [s if 'Utility Characteristics' in str(t) else f'{t}_{s}' for t, s in zip(top, sub)]
        df = raw.slice(2).rename(dict(zip(raw.columns, names)))
        df = df.with_columns(pl.col('Utility Number').replace('.', None)).filter(pl.col('Utility Number').is_not_null())
        return auto_cast(df)
