import os
import boto3
import logging
import botocore
import pandas as pd
from buildstock_query import BuildStockQuery
from comstockpostproc.athena_config import ATHENA_WORKGROUP
from comstockpostproc.naming_mixin import NamingMixin
from comstockpostproc.gap.eia861 import EIA861, clean_861_sales, map_861_ba_to_930
from comstockpostproc.gap.ba_geography import BAGeography
from comstockpostproc.gap.allocation import state_ba_fractions, allocate_state_profiles_to_ba

from comstockpostproc.s3_utilities_mixin import S3UtilitiesMixin

# Create logger for AWS queries
logging.basicConfig(level=logging.INFO)
logger = logging.getLogger(__name__)

class CommercialProfile(NamingMixin, S3UtilitiesMixin):
    def __init__(self, truth_data_version='v01', reload_from_saved=True, save_processed=True, comstock_version='amy2018_r3_2025', allocation_method='EIA'):
        """
        A class to query commercial hourly electricity demand profiles from ComStock, allocated to Balaancing Authority.

        Args:
            truth_data_version (String): The version of truth data. 'v01'
            reload_from_saved (Bool): reload from processed data if available
            save_processed (Bool): Flag to save out processed files
            comstock_version (String): The version of ComStock to query
            allocation_method (String): ['EIA', 'BAGeo'] the method to allocate commercial state-level profiles to BA-level.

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
        elif (self.comstock_version == 'amy2018_r2_2025' or self.comstock_version == 'amy2018_r3_2025'):
            self.metadata_db = f'comstock_{self.comstock_version}_md_agg_by_state_parquet'
            self.full_metadata_db = f'comstock_{self.comstock_version}_md_by_state_and_county_parquet'
            self.timeseries_db = f'comstock_{self.comstock_version}_ts_by_state'
        else:
            raise ValueError(f'ComStock version {self.comstock_version} has no Athena table names defined in CommercialProfile.')

        # initialize s3 client
        self.s3_client = boto3.client('s3', config=botocore.client.Config(max_pool_connections=50))

        # calculate BA profiles
        if self.allocation_method == 'EIA':
            self.data = self.com_ba_profiles_from_eia()
        elif self.allocation_method == 'BAGeo':
            self.data = self.com_ba_profiles_from_ba_geography()
        else:
            raise ValueError(f'Cannot allocate commercial profiles to BA with allocation method {self.allocation_method} - not supported.')

    def comstock_elec_hourly(self):
        """
        Queries ComStock for ending-hour total electricity by state
        """
        run = BuildStockQuery(workgroup=ATHENA_WORKGROUP,
                              db_name='buildstock_sdr',
                              table_name=(
                                  self.metadata_db,
                                  self.timeseries_db,
                                  None
                              ),
                              db_schema='comstock_oedi',
                              buildstock_type='comstock',
                              skip_reports=True)

        new_sampling_string = " and \"t1\".\"state\" = \"t2\".\"state\""

        query = f"""
        select
            case
                when extract(minute from "t2"."timestamp") = 0
                    and extract(second from "t2"."timestamp") = 0
                    then date_trunc('hour', "t2"."timestamp")
                else date_trunc('hour', "t2"."timestamp") + interval '1' hour
            end as "rounded_hour",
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
            {new_sampling_string if self.new_sampling else ""}
        group by
            case
                when extract(minute from "t2"."timestamp") = 0
                    and extract(second from "t2"."timestamp") = 0
                    then date_trunc('hour', "t2"."timestamp")
                else date_trunc('hour', "t2"."timestamp") + interval '1' hour
            end,
            "t1"."state"
        order by
            "rounded_hour"
        """

        logger.info('Querying Athena for timeseries ComStock results. This will take a while.')

        df = run.execute(query)

        df.to_parquet(os.path.join(self.truth_data_dir, self.comstock_profiles_filename))

        return df

    def comstock_hourly_by_state(self):
        """
        Loads ComStock results from existing truth data file or by querying S3
        """

        local_path = os.path.join(self.truth_data_dir, self.comstock_profiles_filename)
        if os.path.exists(local_path):
            logger.info('Reloading ComStock timestep state profiles from truth data')
            com_load = pd.read_parquet(local_path)
        else:
            com_load = self.comstock_elec_hourly()

        com_load.set_index('rounded_hour', inplace=True)

        return com_load

    def comstock_total_by_utility(self):
        run = BuildStockQuery(workgroup=ATHENA_WORKGROUP,
                              db_name='buildstock_sdr',
                              table_name=(
                                  self.metadata_db,
                                  self.timeseries_db,
                                  None
                              ),
                              db_schema='comstock_oedi',
                              buildstock_type='comstock',
                              skip_reports=True)

        if self.new_sampling:
            col_name = "\"t1\".\"out.electricity.total.energy_consumption..kwh\""
        else:
            col_name = "\"t1\".\"out.electricity.total.energy_consumption\""

        query = f"""
        select
            sum({col_name} * "t1"."weight") as "total_electricity",
            "t1"."state" as "state",
            "t1"."out.utility_bills.electricity_utility_eia_id" as "utility_id"
        from
            "{self.metadata_db}" as "t1"
        where
            "t1"."upgrade" = 0
        group by
            "t1"."state",
            "t1"."out.utility_bills.electricity_utility_eia_id"
        """

        logger.info('Querying Athena for total electricity by state and utility.')

        df = run.execute(query)

        # df.to_parquet(os.path.join(self.truth_data_dir, self.comstock_total_filename))

        return df

    def comstock_total_by_tract_and_utility(self):

        local_filename = f'comstock_{self.comstock_version}_total_elec_by_tract_and_utility.parquet'
        local_path = os.path.join(self.truth_data_dir, local_filename)
        if os.path.exists(local_path):
            logger.info('Reloading ComStock Total Electricity by Tract and Utility ID from truth data')
            df = pd.read_parquet(local_path)
        else:
            logger.info('Querying ComStock on OEDI for Total Electricity by Tract and Utility ID')
            run = BuildStockQuery(workgroup=ATHENA_WORKGROUP,
                                db_name='buildstock_sdr',
                                table_name=(
                                    f'{self.full_metadata_db}',
                                    f'{self.timeseries_db}',
                                    None
                                ),
                                db_schema='comstock_oedi',
                                buildstock_type='comstock',
                                skip_reports=True)

            if self.new_sampling:
                col_name = "\"t1\".\"out.electricity.total.energy_consumption..kwh\""
                add_select = ""
                add_group = ""
            else:
                col_name = "\"t1\".\"out.electricity.total.energy_consumption\""
                add_select = ", \"t1\".\"out.utility_bills.electricity_utility_eia_id\" as \"in.electric_utility_eia_code\""
                add_group = ", \"t1\".\"out.utility_bills.electricity_utility_eia_id\""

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

            logger.info('Querying Athena for total electricity by tract and utility.')

            df = run.execute(query)

            df.to_parquet(os.path.join(self.truth_data_dir, local_filename))

        return df

    def state_fips_to_state_abbrv(self):
        df = self.read_delimited_truth_data_file_from_S3(s3_file_path= f'truth_data/{self.truth_data_version}/national_state2020.txt',
                                                         delimiter= '|',
                                                         args={'dtype': {'STATEFP': 'str'},
                                                               'usecols': ['STATEFP', 'STATE'],
                                                               'index_col': 'STATEFP'})
        return df

    def tract_utility_ba_map(self):
        """
        returns a mapping of tract, utility ID, and BA Code
        """

        TRACT = 'in.nhgis_tract_gisjoin'
        ELEC_UTIL_ID = 'in.electric_utility_eia_code'

        # comstock utility_id is missing for a large number of tracts, re-map from improved tract_to_elec_util_v2.csv - TODO remove this after ComStock results are updated
        tract_to_util_map = self.read_delimited_truth_data_file_from_S3(f'truth_data/{self.truth_data_version}/tract_to_elec_util_v2.csv', delimiter=',', args={'dtype': {self.UTIL_ID: 'str'}})

        state_fips_to_abbrv = self.state_fips_to_state_abbrv()
        tract_to_util_map = pd.merge(tract_to_util_map, state_fips_to_abbrv, how='left', left_on=tract_to_util_map[self.TRACT_ID].str[1:3], right_on=state_fips_to_abbrv.index)
        tract_to_util_map.drop(columns=('key_0'), inplace=True)
        tract_to_util_map.rename(columns={'STATE': self.STATE_ABBRV}, inplace=True)

        # get complete map of utility_id to ba_code from EIA 861 Sales, Short and Meters
        cols = ['Utility Number', 'State', 'BA Code', 'customers']
        meters = EIA861(type='Meters').data
        sales = EIA861(measure='Customers').data
        short = EIA861(type='Short', measure='Customers').data

        sales = clean_861_sales(sales)
        sales['customers'] = sales['TOTAL_Customers_ct']
        sales = sales[cols]

        short = short.loc[short['Total Customers'].notna()].copy()
        short['BA Code'] = map_861_ba_to_930(short['BA Code'])
        short['customers'] = short['Total Customers']
        short = short[cols]

        meters = meters.copy()
        meters['BA Code'] = map_861_ba_to_930(meters['BA Code'])
        meters['customers'] = 1.0  # only used where a utility/state has no Sales or Short entry; split evenly
        meters = meters[cols]

        util_ba_map = pd.concat([sales, short], ignore_index=True)
        # only include meters data if the combination of Utility Number and State don't already exist
        known = pd.MultiIndex.from_frame(util_ba_map[['Utility Number', 'State']])
        meters = meters[~pd.MultiIndex.from_frame(meters[['Utility Number', 'State']]).isin(known)]
        util_ba_map = pd.concat([util_ba_map, meters], ignore_index=True).dropna(subset=['BA Code'])

        # A utility can serve customers in more than one BA within a state (8 retail marketers in 2018). Split its tracts by
        # customer share instead of repeating them in each BA, so each tract's energy is counted once.
        util_ba_map = util_ba_map.groupby(['Utility Number', 'State', 'BA Code'], as_index=False)['customers'].sum()
        totals = util_ba_map.groupby(['Utility Number', 'State'])['customers'].transform('sum')
        util_ba_map['ba_share'] = (util_ba_map['customers'] / totals).where(totals > 0)
        n_bas = util_ba_map.groupby(['Utility Number', 'State'])['BA Code'].transform('size')
        util_ba_map['ba_share'] = util_ba_map['ba_share'].fillna(1.0 / n_bas)

        util_ba_map = util_ba_map.astype({'Utility Number': int}).astype({'Utility Number': str})
        util_ba_map.rename(columns={'Utility Number': self.UTIL_ID, 'State': self.STATE_ABBRV}, inplace=True)

        tract_utility_ba_map = pd.merge(tract_to_util_map, util_ba_map[[self.UTIL_ID, self.STATE_ABBRV, 'BA Code', 'ba_share']], how='left', on=[self.UTIL_ID, self.STATE_ABBRV])
        tract_utility_ba_map['ba_share'] = tract_utility_ba_map['ba_share'].fillna(1.0)

        return tract_utility_ba_map


    def com_ba_profiles_from_eia(self):
        """
        Apportions ComStock profiles to Balancing Authority by aggregating tract totals by assigned Utility ID and Utility ID to BA mapping from EIA 861 data.
        """

        processed_filename = f'com_ba_profiles_{self.allocation_method}_{self.comstock_version}.parquet'
        processed_path = os.path.join(self.processed_dir, processed_filename)
        if self.reload_from_saved:
            if os.path.exists(processed_path):
                logger.info('Reloading BA Commercial Hourly Profiles from saved')
                df = pd.read_parquet(processed_path)
                return df
            else:
                logger.info(f'No processed data found for {processed_filename}. Processing from truth data.')

        # query comstock by tract and utility id
        com_by_tract = self.comstock_total_by_tract_and_utility()

        tract_utility_ba_map = self.tract_utility_ba_map()

        # merge state_abbrev and BA code into comstock by tract; split multi-BA utilities by customer share
        com_by_tract = pd.merge(com_by_tract, tract_utility_ba_map, how='left', on=self.TRACT_ID)
        com_by_tract['total_electricity'] = com_by_tract['total_electricity'] * com_by_tract['ba_share']

        # tracts without a BA can't be placed; leave them out of both numerator and denominator so each state's
        # fractions sum to 1 and its whole ComStock profile is allocated to the BAs it does reach
        unmatched = com_by_tract['BA Code'].isna()
        if unmatched.any():
            share = com_by_tract.loc[unmatched, 'total_electricity'].sum() / com_by_tract['total_electricity'].sum()
            logger.info(f'{com_by_tract.loc[unmatched, self.TRACT_ID].nunique()} ComStock tracts ({100 * share:.2f}% of ComStock electricity) have no BA; '
                        'state profiles are allocated using the matched tracts only.')
        com_by_tract = com_by_tract.loc[~unmatched]

        com_state_ba_fracs = state_ba_fractions(com_by_tract, self.STATE_ABBRV, 'total_electricity')

        # state profiles, one col per state
        com_hourly_by_state = self.comstock_hourly_by_state()
        com_hourly_by_state = com_hourly_by_state.pivot_table('total_electricity', index='rounded_hour', columns='state', aggfunc='sum')
        com_hourly_by_state.index.name = None

        # convert from kWh to MWh
        com_ba_profiles = allocate_state_profiles_to_ba(com_hourly_by_state, com_state_ba_fracs, 'ComStock') / 1e3

        if self.save_processed:
            com_ba_profiles.to_parquet(processed_path)

        return com_ba_profiles

    def com_ba_profiles_from_ba_geography(self):
        """
        Apportions ComStock state profiles to Balancing Authority by dividing state total load by fraction of total commercial building area found in each territory from
        Structures dataset. This assumes that commercial-coded structure areas are equally proportional to electricity use nationwide (in each state).
        """

        processed_filename = f'com_ba_profiles_{self.allocation_method}_{self.comstock_version}.parquet'
        processed_path = os.path.join(self.processed_dir, processed_filename)
        if self.reload_from_saved:
            if os.path.exists(processed_path):
                logger.info('Reloading BA Commercial Hourly Profiles from saved')
                df = pd.read_parquet(processed_path)
                return df
            else:
                logger.info(f'No processed data found for {processed_filename}. Processing from truth data.')

        # load comstock profiles
        com_hourly_by_state = self.comstock_hourly_by_state()

        # pivot to one col per state
        com_hourly_by_state = com_hourly_by_state.pivot_table('total_electricity', index='rounded_hour', columns='state', aggfunc='sum')

        # load county to BA mapping
        ba_tract_areas = BAGeography().balancing_authority_bldg_areas_data()
        ba_tract_com_areas = ba_tract_areas.loc[:,'All Commercial'].to_frame()

        # merge tract data to state
        ba_tract_com_areas['state_fips'] = ba_tract_com_areas.index.get_level_values('CENSUSCODE').str[:2]
        ba_tract_com_areas.set_index('state_fips', append=True, inplace=True)
        ba_state_areas = ba_tract_com_areas.groupby(['BA Code', 'state_fips']).sum()

        #  get fips to abbrev map and group BA areas by state abbrev
        state_labels = self.read_delimited_truth_data_file_from_S3(f'truth_data/{self.truth_data_version}/national_state2020.txt', '|')
        state_labels['STATEFP'] = state_labels['STATEFP'].astype(str).str.zfill(2)
        state_labels = state_labels[['STATE', 'STATEFP']].set_index('STATEFP')

        ba_state_areas = ba_state_areas.join(state_labels, on='state_fips')
        ba_state_areas.set_index([ba_state_areas.index.get_level_values(level=0), 'STATE'], inplace=True)
        ba_state_areas = ba_state_areas.reorder_levels(['STATE', 'BA Code'])
        ba_state_areas.sort_index(inplace=True)

        # commercial areas for each BA in each state
        com_ba_areas = ba_state_areas.loc[:, 'All Commercial'].to_frame()

        # total areas by state
        state_com_areas = ba_state_areas.groupby('STATE')['All Commercial'].sum().to_frame()

        # fractions of total state commercial area in each BA
        com_ba_areas['area_frac'] = com_ba_areas.divide(state_com_areas, level=0)

        # multiply state BA fractions by state profiles to get state BA profiles
        com_ba_state_profiles_data = {}
        for idx, row in com_ba_areas.iterrows():
            com_ba_state_profiles_data[idx] = com_hourly_by_state[idx[0]].mul(row['area_frac'])

        com_ba_state_profiles = pd.DataFrame(com_ba_state_profiles_data)

        # convert from kWh to MWh
        com_ba_state_profiles = com_ba_state_profiles / 1e3

        com_ba_profiles = com_ba_state_profiles.T.groupby(level=1).sum().T

        if self.save_processed:
            com_ba_profiles.to_parquet(processed_path)

        return com_ba_profiles