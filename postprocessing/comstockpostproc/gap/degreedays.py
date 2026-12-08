import os
import re
import logging
from datetime import datetime

import boto3
import botocore
import polars as pl

from comstockpostproc.s3_utilities_mixin import S3UtilitiesMixin
from comstockpostproc.gap.cache import load_or_build

logging.basicConfig(level=logging.INFO)
logger = logging.getLogger(__name__)

YEARS = list(range(2013, 2024))
FREQS = ['Daily', 'Monthly']
STATE_LINE = re.compile(r"^(\s[A-Z]+(?:\s?[A-Z]+)*)(?:\s{1,})(.*)$")


class DegreeDays(S3UtilitiesMixin):
    def __init__(self, truth_data_version='v01', freq='Daily', year='All', reload_from_saved=True):
        """
        A class to process state population-weighted degree-day information.

        Args:
            truth_data_version
            freq (String): one of 'Daily', 'Monthly'
                Daily population-weighted degree-days from https://ftp.cpc.ncep.noaa.gov/htdocs/degree_days/weighted/daily_data/
                Monthly population-weighted degree-days from https://ftp.cpc.ncep.noaa.gov/htdocs/products/analysis_monitoring/cdus/degree_days/archives/Heating%20degree%20Days/monthly%20states/
            year (Int, List, String): year of data to return, from 2013 - 2023, or list of years in that range, or 'All' for all years

        Attributes:
            data (polars.DataFrame): long frame, one row per state and period.
                'Daily': columns ['date', 'state', 'cdd', 'hdd']; CONUS states and DC.
                'Monthly': columns ['year', 'month', 'state', 'cdd', 'hdd'] ('Month Total' values); all states and DC.
        """
        self.truth_data_version = truth_data_version
        if freq not in FREQS:
            raise ValueError(f'Freq input should be one of {FREQS}. Received: {freq}.')
        self.freq = freq

        current_dir = os.path.dirname(os.path.abspath(__file__))
        self.truth_data_dir = os.path.join(current_dir, '..', '..', 'truth_data', self.truth_data_version)
        self.processed_dir = os.path.join(self.truth_data_dir, 'gap_processed')
        os.makedirs(self.processed_dir, exist_ok=True)

        self.s3_client = boto3.client('s3', config=botocore.client.Config(max_pool_connections=50))

        if year == 'All':
            self.year = YEARS
        elif isinstance(year, int) and year in YEARS:
            self.year = [year]
        elif isinstance(year, list) and all(y in YEARS for y in year):
            self.year = year
        else:
            raise ValueError(f"Year input should be 'All' or one or more of years in {YEARS}. Received: {year}.")

        year_str = year if not isinstance(year, list) else '_'.join(str(y) for y in year)
        self.data = load_or_build(self.processed_dir, f'pop-wtd_deg-days_{self.freq}_{year_str}',
                                  {'freq': freq, 'year': self.year}, self.load_and_process_truth_data, reload=reload_from_saved)

    def load_and_process_truth_data(self):
        """Loads data from local truth data or downloads from S3, then processes daily or monthly degree days by state."""
        if self.freq == 'Daily':
            return self.process_daily()
        return self.process_monthly()

    def process_daily(self):
        frames = []
        for y in self.year:
            local_dir = os.path.join(self.truth_data_dir, f'{self.freq} degree days', str(y))
            os.makedirs(local_dir, exist_ok=True)
            by_kind = []
            for k, v in {'cdd': 'Cooling', 'hdd': 'Heating'}.items():
                file_name = f'StatesCONUS.{v}.txt'
                local_path = os.path.join(local_dir, file_name)
                if not os.path.exists(local_path):
                    logger.info(f'downloading {y} state population-weighted daily degree-days from S3')
                    s3_file_path = f'truth_data/{self.truth_data_version}/degree days/daily population-weighted/{y}/{file_name}'
                    try:
                        self.s3_client.download_file('eulp', s3_file_path, local_path)
                    except Exception as e:
                        raise RuntimeError(f'Could not download file from s3: {s3_file_path}') from e
                df = pl.read_csv(local_path, separator='|', skip_rows=3, infer_schema_length=0)
                by_kind.append(df.unpivot(index='Region', variable_name='date', value_name=k)
                               .select(pl.col('date').str.to_date('%Y%m%d'), pl.col('Region').alias('state'),
                                       pl.col(k).cast(pl.Float64)))
            frames.append(by_kind[0].join(by_kind[1], on=['date', 'state'], how='full', coalesce=True))
        return pl.concat(frames).select('date', 'state', 'cdd', 'hdd').sort('date', 'state')

    def download_monthly(self, y, local_dir):
        """Download a year's monthly files if the year folder is missing or empty."""
        if any(os.path.isfile(os.path.join(local_dir, f)) for f in os.listdir(local_dir)):
            return
        bucket = boto3.resource('s3').Bucket('eulp')
        for obj in bucket.objects.filter(Prefix=f'truth_data/{self.truth_data_version}/degree days/monthly population-weighted/{y}'):
            local_file_path = os.path.join(local_dir, os.path.basename(obj.key))
            if not os.path.exists(local_file_path):
                logger.info(f'downloading {os.path.basename(obj.key)} from s3..')
                try:
                    bucket.download_file(obj.key, local_file_path)
                except Exception as e:
                    raise RuntimeError(f'Could not download file from s3: {obj.key}') from e

    def process_monthly(self):
        # these text files are column-formatted, not delimited; parse each state line with a regex and keep the
        # 'Month Total' value (the first numeric column)
        rows = []
        for y in self.year:
            local_dir = os.path.join(self.truth_data_dir, f'{self.freq} degree days', str(y))
            os.makedirs(local_dir, exist_ok=True)
            self.download_monthly(y, local_dir)
            for f in sorted(os.listdir(local_dir)):
                path = os.path.join(local_dir, f)
                if not os.path.isfile(path):
                    continue
                month_str, mode = f.replace('.txt', '').split('_')[:2]
                dd = 'cdd' if mode == 'Cooling' else 'hdd'
                month = datetime.strptime(month_str, '%b %Y').month
                with open(path, 'r') as infile:
                    lines = infile.readlines()
                for line in lines[15:66]:  # skip header information and regional totals
                    if line.strip():
                        match = STATE_LINE.match(line)
                        if match:
                            rows.append({'year': y, 'month': month, 'state_name': match.group(1).strip(),
                                         'dd': dd, 'value': float(match.group(2).split()[0])})

        df = pl.DataFrame(rows).pivot(on='dd', index=['year', 'month', 'state_name'], values='value')

        # state names to abbreviations
        names = pl.read_csv(self.download_truth_data_file(f'truth_data/{self.truth_data_version}/national_state2020.txt'),
                            separator='|', infer_schema_length=0)
        names = names.select(pl.col('STATE_NAME').str.to_uppercase().str.replace('DISTRICT OF', 'DISTRCT').alias('state_name'),
                             pl.col('STATE').alias('state'))
        df = df.join(names, on='state_name', how='left').with_columns(pl.col('state').fill_null(pl.col('state_name')))
        return (df.select(pl.col('year', 'month').cast(pl.Int64), 'state', pl.col('cdd', 'hdd').cast(pl.Float64))
                .sort('year', 'month', 'state'))
