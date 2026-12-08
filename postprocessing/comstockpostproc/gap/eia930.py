import os
import logging
from datetime import datetime

import boto3
import botocore
import polars as pl

from comstockpostproc.s3_utilities_mixin import S3UtilitiesMixin
from comstockpostproc.gap.cache import load_or_build
from comstockpostproc.gap.clock import TS, BA, MWH, check_hourly

logging.basicConfig(level=logging.INFO)
logger = logging.getLogger(__name__)

# EIA-930 regions combined into another BA for the gap
BA_COMBINE = {'CPLW': 'CPLE'}


class EIA930(S3UtilitiesMixin):
    def __init__(self, truth_data_version='v01', year=2018, reload_from_saved=False):
        """
        A class to load and process EIA 930 demand data by EIA Balancing Authority
        Data compiled and cleaned by Kodi Obika (NREL): https://github.nrel.gov/cobika/reeds_historic_load_data
        Reference data from https://catalystcoop-pudl.readthedocs.io/en/latest/data_dictionaries/pudl_db.html#core-eia-codes-balancing-authorities

        Other sources (not currently used):
            - EIA Cleaned Hourly Electricity Demand Data: https://github.com/truggles/EIA_Cleaned_Hourly_Electricity_Demand_Data/ - another source for cleaaned EIA 930 data, similar to Kodi Obika's.

        Args:
            truth_data_version (string): The version of EIA truth data. 'v01'
            year (int): year of full hourly data to extract. Raw data timestamps are in UTC for years 2016-2023. Since this class
                extracts the local time full years, available options are 2017-2022 until more data is available.
            reload_from_saved (Bool): reload processed data if available.

        Attributes:
            reference_data (polars.DataFrame): balancing authority code, name, description, reporting timezone etc.
            data (polars.DataFrame): long hourly demand [TS, BA, MWH] for the calendar year, on the gap clock (hour-ending
                Eastern Standard Time, UTC-5, no DST, for every BA; see clock.py).
                The source is assumed to be hour-ending UTC, as published by EIA (not verified for the processed source files).
        """
        self.truth_data_version = truth_data_version
        self.year = year

        current_dir = os.path.dirname(os.path.abspath(__file__))
        self.truth_data_dir = os.path.join(current_dir, '..', '..', 'truth_data', self.truth_data_version)
        self.processed_dir = os.path.join(self.truth_data_dir, 'gap_processed')
        os.makedirs(self.processed_dir, exist_ok=True)

        self.s3_client = boto3.client('s3', config=botocore.client.Config(max_pool_connections=50))

        self.reference_data = self.load_reference_data()
        self.data = load_or_build(self.processed_dir, f'eia930_{self.year}_demand', {'year': year},
                                  self.load_demand_data, reload=reload_from_saved)

    def load_reference_data(self):
        path = f'truth_data/{self.truth_data_version}/EIA/EIA Form 930/core_eia__codes_balancing_authorities.parquet'
        return pl.read_parquet(self.download_truth_data_file(path))

    def region_files(self):
        """Download (if needed) and list the regional demand csvs."""
        local_dir = os.path.join(self.truth_data_dir, 'EIA930_regions')
        os.makedirs(local_dir, exist_ok=True)
        bucket = boto3.resource('s3').Bucket('eulp')
        paths = []
        for obj in bucket.objects.filter(Prefix=f'truth_data/{self.truth_data_version}/EIA/EIA Form 930/regions/'):
            local_file_path = os.path.join(local_dir, os.path.basename(obj.key))
            if not os.path.exists(local_file_path):
                logger.info(f'Downloading {os.path.basename(obj.key)} from s3..')
                bucket.download_file(obj.key, local_file_path)
            paths.append(local_file_path)
        return paths

    def load_demand_data(self):
        start, end = datetime(self.year, 1, 1), datetime(self.year + 1, 1, 1)
        frames = []
        for path in self.region_files():
            region = os.path.basename(path).replace('.csv', '')
            df = pl.read_csv(path, try_parse_dates=True)
            # UTC hour-ending to the gap clock (EST, UTC-5, no DST) for every BA, matching the ComStock/ResStock OEDI
            # timeseries (see clock.py); keep the EST calendar year, hour-ending
            df = (df.select((pl.col('timestamp').cast(pl.Datetime('us')) - pl.duration(hours=5)).alias(TS),
                            pl.col('value').cast(pl.Float64).alias(MWH))
                  .filter((pl.col(TS) > start) & (pl.col(TS) <= end)))
            if df.height != 8760:
                raise ValueError(f'Full EIA-930 data not available for year {self.year} for {region} ({df.height} hours)')
            missing = df[MWH].null_count()
            if missing:
                logger.warning(f'EIA-930 {region}: {missing} missing hours')
            frames.append(df.with_columns(pl.lit(BA_COMBINE.get(region, region)).alias(BA)))

        df = (pl.concat(frames).group_by(TS, BA).agg(pl.col(MWH).sum())
              .select(TS, BA, MWH).sort(BA, TS))
        check_hourly(df, 'EIA930', BA, self.year)
        return df
