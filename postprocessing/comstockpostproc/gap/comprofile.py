import os
import logging

import boto3
import botocore
import polars as pl
from buildstock_query import BuildStockQuery

from comstockpostproc.athena_config import ATHENA_WORKGROUP
from comstockpostproc.naming_mixin import NamingMixin
from comstockpostproc.s3_utilities_mixin import S3UtilitiesMixin
from comstockpostproc.gap.eia861 import EIA861, clean_861_sales, map_861_ba_to_930
from comstockpostproc.gap.ba_geography import BAGeography
from comstockpostproc.gap.allocation import fractions, allocate
from comstockpostproc.gap.cache import load_or_build
from comstockpostproc.gap.clock import TS, BA, STATE, MWH, KWH, check_hourly, fix_year_start_wrap, YEAR_START_FIX
from comstockpostproc.gap.versioning import parse_comstock_version


def is_release_version(comstock_version):
    """True for ComStock versions named '<weather>_r<release>_<year>' (amy2018_r2_2025 and later)."""
    try:
        parse_comstock_version(comstock_version)
        return True
    except ValueError:
        return False

logging.basicConfig(level=logging.INFO)
logger = logging.getLogger(__name__)

# hour-ending timestamps from interval-ending 15-minute data: a timestamp on the hour stays, anything later rounds up
ROUNDED_HOUR_SQL = """case
                when extract(minute from "t2"."timestamp") = 0
                    and extract(second from "t2"."timestamp") = 0
                    then date_trunc('hour', "t2"."timestamp")
                else date_trunc('hour', "t2"."timestamp") + interval '1' hour
            end"""


def load_state_labels(s3_mixin, truth_data_version):
    """State FIPS code to USPS abbreviation, as ['state_fips', STATE]."""
    path = s3_mixin.download_truth_data_file(f'truth_data/{truth_data_version}/national_state2020.txt')
    return pl.read_csv(path, separator='|', infer_schema_length=0).select(
        pl.col('STATEFP').str.zfill(2).alias('state_fips'), pl.col('STATE').alias(STATE))


def bageo_state_ba_fractions(bageo, occ_class, state_labels):
    """State -> BA fractions [STATE, BA, FRACTION] from the Structures floor area of one occupancy class by BA (BA geography method)."""
    areas = bageo.bldg_areas_long(occ_class).join(state_labels, on='state_fips', how='left')
    return fractions(areas, STATE, BA, 'area')


class CommercialProfile(NamingMixin, S3UtilitiesMixin):
    def __init__(self, truth_data_version='v01', reload_from_saved=True, save_processed=True, comstock_version='amy2018_r3_2025', allocation_method='EIA'):
        """
        A class to query commercial hourly electricity demand profiles from ComStock, allocated to Balancing Authority.

        Args:
            truth_data_version (String): The version of truth data. 'v01'
            reload_from_saved (Bool): reload from processed data if available
            save_processed (Bool): Flag to save out processed files
            comstock_version (String): The version of ComStock to query
            allocation_method (String): ['EIA', 'BAGeo'] the method to allocate commercial state-level profiles to BA-level.

        Attributes:
            data (polars.DataFrame): hourly ComStock electricity by BA [TS, BA, MWH] on the gap clock.
        """
        self.truth_data_version = truth_data_version
        self.reload_from_saved = reload_from_saved
        self.save_processed = save_processed
        self.comstock_version = comstock_version
        self.allocation_method = allocation_method
        self.comstock_profiles_filename = f'comstock_{self.comstock_version}_load_by_state.parquet'

        current_dir = os.path.dirname(os.path.abspath(__file__))
        self.truth_data_dir = os.path.join(current_dir, '..', '..', 'truth_data', self.truth_data_version)
        self.processed_dir = os.path.join(self.truth_data_dir, 'gap_processed')
        self.output_dir = os.path.join(current_dir, 'output')

        self.new_sampling = True
        if self.comstock_version == '2024_amy2018_release_1':
            self.new_sampling = False
            self.metadata_db = f'comstock_{self.comstock_version}_metadata_state_vu'
            self.full_metadata_db = f'comstock_{self.comstock_version}_metadata_state_vu'
            self.timeseries_db = f'comstock_{self.comstock_version}_by_state_vu'
        elif is_release_version(self.comstock_version):
            # 'amy2018_r2_2025' and later releases (checked for r3_2025 and r1_2026) use the same OEDI table names and columns
            self.metadata_db = f'comstock_{self.comstock_version}_md_agg_by_state_parquet'
            self.full_metadata_db = f'comstock_{self.comstock_version}_md_by_state_and_county_parquet'
            self.timeseries_db = f'comstock_{self.comstock_version}_ts_by_state'
        else:
            raise ValueError(f'ComStock version {self.comstock_version} has no Athena table names defined in CommercialProfile.')

        if self.allocation_method not in ('EIA', 'BAGeo'):
            raise ValueError(f'Cannot allocate commercial profiles to BA with allocation method {self.allocation_method} - not supported.')

        self.s3_client = boto3.client('s3', config=botocore.client.Config(max_pool_connections=50))

        self.data = load_or_build(self.processed_dir, f'com_ba_profiles_{self.allocation_method}_{self.comstock_version}',
                                  {'comstock_version': comstock_version, 'allocation_method': allocation_method, 'year_start_fix': YEAR_START_FIX},
                                  self.com_ba_profiles, reload=reload_from_saved, save=save_processed)

    def query(self, metadata_db, query, message):
        run = BuildStockQuery(workgroup=ATHENA_WORKGROUP,
                              db_name='buildstock_sdr',
                              table_name=(metadata_db, self.timeseries_db, None),
                              db_schema='comstock_oedi',
                              buildstock_type='comstock',
                              skip_reports=True)
        logger.info(message)
        return pl.from_pandas(run.execute(query))

    def comstock_elec_hourly(self):
        """Queries ComStock for hour-ending total electricity by state"""
        new_sampling_string = ' and "t1"."state" = "t2"."state"' if self.new_sampling else ''
        query = f"""
        select
            {ROUNDED_HOUR_SQL} as "rounded_hour",
            sum("t2"."out.electricity.total.energy_consumption" * "t1"."weight") as "total_electricity",
            "t1"."state" as "state"
        from
            "{self.metadata_db}" as "t1"
        inner join
            "{self.timeseries_db}" as "t2"
        on
            "t1"."bldg_id" = "t2"."bldg_id"
        where
            "t1"."upgrade" = 0 and
            "t2"."upgrade" = 0
            {new_sampling_string}
        group by
            {ROUNDED_HOUR_SQL},
            "t1"."state"
        order by
            "rounded_hour"
        """
        df = self.query(self.metadata_db, query, 'Querying Athena for timeseries ComStock results. This will take a while.')
        df.write_parquet(os.path.join(self.truth_data_dir, self.comstock_profiles_filename))
        return df

    def comstock_hourly_by_state(self):
        """ComStock hourly electricity by state [TS, STATE, KWH], from the truth data file or Athena."""
        local_path = os.path.join(self.truth_data_dir, self.comstock_profiles_filename)
        if os.path.exists(local_path):
            logger.info('Reloading ComStock timestep state profiles from truth data')
            df = pl.read_parquet(local_path)
        else:
            df = self.comstock_elec_hourly()
        df = (df.group_by(pl.col('rounded_hour').cast(pl.Datetime('us')).alias(TS), pl.col('state').alias(STATE))
              .agg(pl.col('total_electricity').sum().alias(KWH))
              .sort(STATE, TS))
        check_hourly(df, 'ComStock', STATE)
        df = fix_year_start_wrap(df, 'ComStock', KWH)
        return df

    def comstock_total_by_tract_and_utility(self):
        local_filename = f'comstock_{self.comstock_version}_total_elec_by_tract_and_utility.parquet'
        local_path = os.path.join(self.truth_data_dir, local_filename)
        if os.path.exists(local_path):
            logger.info('Reloading ComStock Total Electricity by Tract and Utility ID from truth data')
            return pl.read_parquet(local_path)

        if self.new_sampling:
            col_name = '"t1"."out.electricity.total.energy_consumption..kwh"'
            add_select = add_group = ''
        else:
            col_name = '"t1"."out.electricity.total.energy_consumption"'
            add_select = ', "t1"."out.utility_bills.electricity_utility_eia_id" as "in.electric_utility_eia_code"'
            add_group = ', "t1"."out.utility_bills.electricity_utility_eia_id"'
        query = f"""
        select
            sum({col_name} * "t1"."weight") as "total_electricity",
            "t1"."in.nhgis_tract_gisjoin" as "in.nhgis_tract_gisjoin"
            {add_select}
        from
            "{self.full_metadata_db}" as "t1"
        where
            "t1"."upgrade" = 0
        group by
            "t1"."in.nhgis_tract_gisjoin"
            {add_group}
        """
        df = self.query(self.full_metadata_db, query, 'Querying Athena for total electricity by tract and utility.')
        df.write_parquet(local_path)
        return df

    def tract_utility_ba_map(self):
        """
        Tract -> utility -> BA map [TRACT_ID, UTIL_ID, STATE_ABBRV, 'BA Code', 'ba_share']. A tract has one row per BA its
        utility serves in its state; 'ba_share' splits the tract between them (1.0 for single-BA utilities and unmatched tracts).
        """
        # comstock utility_id is missing for a large number of tracts, re-map from improved tract_to_elec_util_v2.csv - TODO remove this after ComStock results are updated
        path = self.download_truth_data_file(f'truth_data/{self.truth_data_version}/tract_to_elec_util_v2.csv')
        tract_to_util = pl.read_csv(path, schema_overrides={self.UTIL_ID: pl.String, self.TRACT_ID: pl.String})
        tract_to_util = (tract_to_util
                         .with_columns(pl.col(self.TRACT_ID).str.slice(1, 2).alias('state_fips'))
                         .join(load_state_labels(self, self.truth_data_version), on='state_fips', how='left')
                         .drop('state_fips')
                         .rename({STATE: self.STATE_ABBRV}))

        # complete map of utility_id to ba_code from EIA 861 Sales, Short and Meters
        cols = ['Utility Number', 'State', 'BA Code', 'customers']
        sales = (clean_861_sales(EIA861(measure='Customers').data)
                 .with_columns(pl.col('TOTAL_Customers_ct').alias('customers')).select(cols))
        short = (EIA861(type='Short', measure='Customers').data
                 .filter(pl.col('Total Customers').is_not_null())
                 .with_columns(map_861_ba_to_930(pl.col('BA Code')), pl.col('Total Customers').cast(pl.Float64).alias('customers'))
                 .select(cols))
        # meters only fill utility/state pairs with no Sales or Short entry; their BAs are split evenly
        meters = (EIA861(type='Meters').data
                  .with_columns(map_861_ba_to_930(pl.col('BA Code')), pl.lit(1.0).alias('customers'))
                  .select(cols))
        util_ba_map = pl.concat([sales.with_columns(pl.col('customers').cast(pl.Float64)), short], how='vertical')
        meters = meters.join(util_ba_map.select('Utility Number', 'State').unique(), on=['Utility Number', 'State'], how='anti')
        util_ba_map = pl.concat([util_ba_map, meters], how='vertical').filter(pl.col('BA Code').is_not_null())

        # A utility can serve customers in more than one BA within a state (8 retail marketers in 2018). Split its tracts by
        # customer share instead of repeating them in each BA, so each tract's energy is counted once.
        key = ['Utility Number', 'State']
        util_ba_map = (util_ba_map.group_by(key + ['BA Code']).agg(pl.col('customers').sum())
                       .with_columns(pl.col('customers').sum().over(key).alias('_total'), pl.len().over(key).alias('_n'))
                       .with_columns(pl.when(pl.col('_total') > 0).then(pl.col('customers') / pl.col('_total'))
                                     .otherwise(1.0 / pl.col('_n')).alias('ba_share'))
                       .select(pl.col('Utility Number').cast(pl.Int64).cast(pl.String).alias(self.UTIL_ID),
                               pl.col('State').alias(self.STATE_ABBRV), 'BA Code', 'ba_share'))

        return (tract_to_util.join(util_ba_map, on=[self.UTIL_ID, self.STATE_ABBRV], how='left')
                .with_columns(pl.col('ba_share').fill_null(1.0)))

    def state_ba_fractions_from_eia(self):
        """State -> BA fractions [STATE, BA, FRACTION] from ComStock electricity by tract, mapped to BAs through EIA-861 utilities."""
        com_by_tract = self.comstock_total_by_tract_and_utility()
        tract_map = self.tract_utility_ba_map()

        # merge state and BA code into comstock by tract; split multi-BA utilities by customer share
        com_by_tract = (com_by_tract.join(tract_map, on=self.TRACT_ID, how='left', suffix='_map')
                        .with_columns(pl.col('total_electricity') * pl.col('ba_share')))

        # tracts without a BA can't be placed; leave them out of both numerator and denominator so each state's
        # fractions sum to 1 and its whole ComStock profile is allocated to the BAs it does reach
        unmatched = com_by_tract.filter(pl.col('BA Code').is_null())
        if unmatched.height:
            share = unmatched['total_electricity'].sum() / com_by_tract['total_electricity'].sum()
            logger.info(f'{unmatched[self.TRACT_ID].n_unique()} ComStock tracts ({100 * share:.2f}% of ComStock electricity) have no BA; '
                        'state profiles are allocated using the matched tracts only.')
        com_by_tract = com_by_tract.filter(pl.col('BA Code').is_not_null()).rename({self.STATE_ABBRV: STATE, 'BA Code': BA})
        return fractions(com_by_tract, STATE, BA, 'total_electricity')

    def com_ba_profiles(self):
        """
        Apportions ComStock state profiles to Balancing Authorities, with state -> BA fractions from either
        'EIA': ComStock tract totals mapped to BAs through their EIA-861 utility, or
        'BAGeo': the share of each state's commercial Structures floor area in each BA territory.
        """
        if self.allocation_method == 'EIA':
            fracs = self.state_ba_fractions_from_eia()
        else:
            fracs = bageo_state_ba_fractions(BAGeography(), 'All Commercial', load_state_labels(self, self.truth_data_version))

        profiles = self.comstock_hourly_by_state()
        out = allocate(profiles, fracs, STATE, BA, KWH, 'ComStock')
        return out.select(TS, BA, (pl.col(KWH) / 1e3).alias(MWH))  # kWh to MWh
