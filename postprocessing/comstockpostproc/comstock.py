# ComStock™, Copyright (c) 2025 Alliance for Sustainable Energy, LLC. All rights reserved.
# See top level LICENSE.txt file for license terms.
import datetime
import glob
import json
import logging
import os
import re
import shutil
from functools import lru_cache
from fsspec.core import url_to_fs
from sqlalchemy.engine import create_engine
from joblib import Parallel, delayed
import sqlalchemy as sa
import time
from sqlalchemy_views import CreateView
from pathlib import Path

import boto3
import botocore
import botocore.exceptions
from joblib import Parallel, delayed
import numpy as np
import pandas as pd
import polars as pl
import s3fs
import re
import datetime
from natsort import natsort_keygen, natsorted
from pathlib import Path

from buildstock_query import BuildStockQuery
from comstockpostproc.athena_config import ATHENA_WORKGROUP
from .comstock_query_builder import ComStockQueryBuilder
from comstockpostproc.ami import AMI
from comstockpostproc.cbecs import CBECS
from comstockpostproc.comstock_apportionment import Apportion
from comstockpostproc.eia import EIA
from comstockpostproc.gas_correction_model import GasCorrectionModelMixin
from comstockpostproc.naming_mixin import NamingMixin
from comstockpostproc import parallel
from comstockpostproc.s3_utilities_mixin import S3UtilitiesMixin, write_geo_data
from comstockpostproc.units_mixin import UnitsMixin
from comstockpostproc import allocation
from comstockpostproc import utility_bills_join

logger = logging.getLogger(__name__)
logger.setLevel(logging.INFO)

COLUMN_DEFINITION_FILE_NAME = 'comstock_column_definitions.csv'
ENUM_DEFINITION_FILE_NAME = 'comstock_enumeration_definitions.csv'
UPGRADE_DEFINITION_FILE_NAME = 'comstock_upgrade_definitions.csv'
# Cap on joblib workers for file writes. Each worker receives a pickled copy of a
# collected DataFrame, so the memory cost scales with worker count while the writes
# themselves are IO bound.
MAX_WRITE_WORKERS = 4
CURRENT_DIR = os.path.dirname(os.path.abspath(__file__))
RESOURCE_DIR = os.path.join(CURRENT_DIR, 'resources')

# Runs made before the spacetype refactor built the baseline with create_bar_from_building_type_ratios,
# create_typical_building_from_model and add_thermostat_setpoint_variability. BuildExistingModel registers
# each child measure's arguments under <measure name>_<argument>, so those runs carry the sampled
# building inputs under the retired measure names. create_custom_building_from_spec now takes the same
# arguments, and comstock_column_definitions.csv is keyed to its name. Legacy results.csv columns are
# renamed to the current key on import so both generations of runs postprocess the same way.
LEGACY_BUILD_EXISTING_MODEL_PREFIXES = [
    'build_existing_model.create_bar_from_building_type_ratios_',
    'build_existing_model.create_typical_building_from_model_',
    'build_existing_model.add_thermostat_setpoint_variability_',
]
CURRENT_BUILD_EXISTING_MODEL_PREFIX = 'build_existing_model.create_custom_building_from_spec_'

# ComStock in a constructor class for processing ComStock results
class ComStock(NamingMixin, UnitsMixin, GasCorrectionModelMixin, S3UtilitiesMixin):
    def __init__(self, s3_base_dir, comstock_run_name, comstock_run_version, comstock_year, athena_table_name,
        truth_data_version, buildstock_csv_name = 'buildstock.csv', acceptable_failure_percentage=0.01, drop_failed_runs=True,
        color_hex=NamingMixin.COLOR_COMSTOCK_BEFORE, weighted_energy_units='tbtu', weighted_demand_units='gw', weighted_ghg_units='co2e_mmt', weighted_utility_units='billion_usd', skip_missing_columns=False,
        reload_from_cache=False, make_comparison_plots=True, make_timeseries_plots=True, include_upgrades=True, upgrade_ids_to_skip=[], timeseries_locations_to_plot={}, upgrade_ids_for_comparison={}, rename_upgrades=False, upgrade_aliases=False, output_dir=None, aws_profile_name=None):
        """
        A class to load and transform ComStock data for export, analysis, and comparison.
        Args:

            comstock_run_s3_dir (str): The location of the ComStock run on S3
            comstock_run_name (str): The name of the ComStock run, used to look
            up the data on S3
            comstock_year (int): The year represented by this ComStock run
            comstock_run_version (str): The version string for this ComStock run
            to differentiate it from other ComStock runs
        """

        # Initialize members
        self.s3_base_dir = s3_base_dir
        self.comstock_run_name = comstock_run_name
        self.comstock_run_version = comstock_run_version
        self.year = comstock_year
        self.truth_data_version = truth_data_version
        self.dataset_name = f'ComStock {self.comstock_run_version}'
        self.data_dir = os.path.join(CURRENT_DIR, '..', 'comstock_data', self.comstock_run_version)
        self.truth_data_dir = os.path.join(CURRENT_DIR, '..', 'truth_data', self.truth_data_version)
        self.output_dir = self.setup_fsspec_filesystem(output_dir, aws_profile_name)
        self.results_file_name = 'results_up00.parquet'
        self.building_type_mapping_file_name = f'CBECS_2012_to_comstock_nems_aeo_building_types.csv'
        self.buildstock_file_name = buildstock_csv_name
        self.ejscreen_file_name = 'EJSCREEN_Tract_2020_USPR.csv'
        self.egrid_file_name = 'egrid_emissions_2019.csv'
        self.cejst_file_name = '1.0-communities.csv'
        self.geospatial_lookup_file_name = 'spatial_tract_lookup_table_publish_v10.csv'
        self.tract_to_util_map_file_name = 'tract_to_elec_util_v2.csv'
        self.hvac_metadata_file_name = 'hvac_metadata.csv'
        self.rename_upgrades = rename_upgrades
        self.rename_upgrades_file_name = 'rename_upgrades.json'
        # True: figures use each upgrade's short plot_alias from resources/comstock_upgrade_definitions.csv instead of
        # its publication name, in their labels and in the measure comparison's upNN_<name> folders. Only the plotting
        # frame and the timeseries name map change; exported and cached files keep the publication name.
        self.upgrade_aliases = upgrade_aliases
        self.athena_table_name = athena_table_name
        self.data = None
        self.fkt = None  # TODO verify that we should initialize this?
        # The stock allocation (the apportionment draw) this run's weights come from:
        # its provenance (allocation.Provenance) once drawn, reloaded or adopted from
        # another run, and how its models reconcile with this run's (allocation.Reconciliation).
        self.allocation = None
        self.allocation_reconciliation = None
        self._sample_fingerprint = None
        # Set by athena_tables.prepare_athena_tables: the draw the run's Athena tables
        # carry, per the record beside the export. Differs from allocation_id only
        # when stale tables were deliberately kept (see allocation_summary).
        self.tables_allocation_id = None
        self.plotting_data = None
        self.monthly_data = None
        self.monthly_data_gap = None
        self.ami_timeseries_data = None
        self.data_long = None
        self.loads_data_long = None
        self.color = color_hex
        self.building_type_weights = None
        self.weighted_energy_units = weighted_energy_units
        self.weighted_demand_units = weighted_demand_units
        self.weighted_ghg_units = weighted_ghg_units
        self.weighted_utility_units = weighted_utility_units
        self.skip_missing_columns = skip_missing_columns
        # False: the baseline only. Measure results already in the run's data folder (from an earlier pass with
        # measures) are neither downloaded, loaded nor reloaded from cache; see skips_upgrade.
        self.include_upgrades = include_upgrades
        # Accept ints, numpy ints or zero-padded strings ('01'); every comparison below uses ints
        self.upgrade_ids_to_skip = [int(u) for u in (upgrade_ids_to_skip or [])]
        self.upgrade_ids_for_comparison = upgrade_ids_for_comparison
        self.upgrade_ids_to_process = []
        self.timeseries_locations_to_plot = timeseries_locations_to_plot
        self.unweighted_weighted_map = {}
        self.cached_parquet = [] # List of parquet files to reload and export
        self.base_agg_cache = {} # Baseline aggregates keyed by aggregation level, reused across upgrades
        # TODO our current credential setup aren't playing well with this approach but does with the s3 ServiceResource
        # We are currently unable to list the HeadObject for automatically uploaded data
        # Consider migrating all usage to s3 ServiceResource instead.
        # self.s3_client = boto3.client('s3', config=botocore.client.Config(max_pool_connections=50))
        # self.s3_resource = boto3.resource('s3')
        if self.athena_table_name is not None:
            self.athena_client = BuildStockQuery(workgroup=ATHENA_WORKGROUP,
                                                 db_name='enduse',
                                                 buildstock_type='comstock',
                                                 table_name=self.athena_table_name,
                                                 skip_reports=True)
        self.make_comparison_plots = make_comparison_plots
        self.make_timeseries_plots = make_timeseries_plots
        self.APPORTIONED = False # Including this for some basic control logic in which methods are allowed
        self.CBECS_WEIGHTS_APPLIED = False # Including this for some additional control logic about method order
        logger.info(f'Creating {self.dataset_name}')

        # Make directories
        for p in [self.data_dir, self.truth_data_dir]:
            if not os.path.exists(p):
                os.makedirs(p)

        if not isinstance(self.output_dir['fs'], s3fs.S3FileSystem):
            if not os.path.exists(self.output_dir['fs_path']):
                os.makedirs(self.output_dir['fs_path'])

        # S3 location
        self.s3_inpath = None
        if s3_base_dir is not None:
            if self.athena_table_name:
                self.s3_inpath = f"s3://{s3_base_dir}/{self.comstock_run_name}/{self.athena_table_name}"
            else:
                self.s3_inpath = f"s3://{s3_base_dir}/{self.comstock_run_name}/{self.comstock_run_name}"

        # Load and transform data, preserving all columns
        self.download_data()

        # Get upgrades to process based on available results parquet files
        self.upgrade_ids_to_process, left_out = self.results_upgrade_ids()
        if left_out:
            logger.info(f'Leaving out upgrade(s) {[int(u) for u in left_out]} found in {self.data_dir} '
                        f'(upgrade_ids_to_skip={self.upgrade_ids_to_skip}, include_upgrades={self.include_upgrades})')

        # Upgrades with no measure id, reported now rather than after the processing: in.upgrade_measure_id is added
        # at the end of the load. A rename map changes the names after this point, so that case is left to the end.
        if self.include_upgrades and not self.rename_upgrades:
            self.check_upgrade_measure_ids()

        pl.enable_string_cache()
        # reload_from_cache: True reloads the cached simulation outputs (raises when there are none),
        # False rebuilds them from the results files, 'auto' reloads when they can stand in for the
        # results files (simulation_outputs_cache) and rebuilds otherwise.
        if reload_from_cache == 'auto':
            reload_from_cache, why = self.simulation_outputs_cache()
            logger.info(f'{self.dataset_name}: cached simulation outputs {why}')
        if reload_from_cache:
            pqt_glob = f'{self.output_dir["fs_path"]}/cached_simulation_outputs/**/cached_simulation_outputs_upgrade*.parquet'
            upgrade_pqts = []
            for p in self.output_dir['fs'].glob(pqt_glob):
                if isinstance(self.output_dir['fs'], s3fs.S3FileSystem):
                    upgrade_pqts.append(f's3://{p}')
                else:
                    upgrade_pqts.append(p)
            upgrade_pqts.sort(key=natsort_keygen())
            if len(upgrade_pqts) > 0:
                upgrade_dfs = []
                for file_path in upgrade_pqts:
                    bn = os.path.basename(file_path)
                    up_id = int(bn.replace('cached_simulation_outputs_upgrade', '').replace('.parquet', ''))
                    if self.skips_upgrade(up_id):
                        logger.info(f'Skipping reload for upgrade {up_id}')
                        continue
                    logger.info(f'Reloading data from: {file_path}')
                    # Handling for polars url encoding issue (it was turning '=' into '%3D' and failing to find the files in S3)
                    upgrade_dfs.append(file_path)
                self.data = pl.scan_parquet(upgrade_dfs, hive_partitioning=True, storage_options=self.output_dir['storage_options'])
            else:
                raise FileNotFoundError(
                f'Cannot find .parquet files in {self.output_dir["fs_path"]}/cached_simulation_outputs to reload data, set reload_from_cache=False.')

            # Populate a map of columns to create weighted savings for later in processing after weights are assigned.
            for col_group in self.UNWTD_COL_GROUPS:
                for col in col_group['cols']:
                    self.unweighted_weighted_map.update({
                        self.col_name_to_savings(col, None): self.col_name_to_weighted_savings(col, col_group['weighted_units'])
                        })
        else:

            # The upgrades found above: results files on disk, less the ones this run leaves out
            upgrade_ids = list(self.upgrade_ids_to_process)

            # Import columns from buildstock, results.csv, and other files: one cache file per upgrade,
            # built in worker processes when the machine has room for them (comstockpostproc.parallel)
            upgrade_ids.sort()
            # With an athena_table_name the step also queries the run's monthly energy through
            # self.athena_client and keeps it in self.monthly_data, so it stays in this process.
            built = parallel.run_per_upgrade(
                self, '_cache_simulation_outputs_for_upgrade',
                [(u, dict(acceptable_failure_percentage=acceptable_failure_percentage,
                          drop_failed_runs=drop_failed_runs)) for u in upgrade_ids],
                label='simulation outputs', in_process=self.athena_table_name is not None)
            up_lazyframes = []
            for upgrade_id, (file_path, umap) in built.items():
                # The savings columns each upgrade's step named; the same for every upgrade
                if umap is not self.unweighted_weighted_map:
                    self.unweighted_weighted_map.update(umap)
                self.cached_parquet.append((upgrade_id, file_path)) #cached_parquet is a list of parquets used to export and reload
                up_lazyframes.append(file_path)

            # Create a single LazyFrame that includes all upgrades
            self.data = pl.scan_parquet(up_lazyframes, hive_partitioning=True, storage_options=self.output_dir['storage_options'])
            self._aggregate_failure_summaries()

        # The measure id each upgrade keeps across releases, from its publication name
        self.add_upgrade_measure_id_column()
        if self.upgrade_aliases:
            self.check_upgrade_aliases()

    def _cache_simulation_outputs_for_upgrade(self, upgrade_id, acceptable_failure_percentage=0.01,
                                              drop_failed_runs=True):
        """Load, transform and cache one upgrade's results (with its baseline, which the savings
        columns need); returns the cached file's path. Runs in a worker process or in this one."""
        self.data = None
        self.load_data(upgrade_id, acceptable_failure_percentage, drop_failed_runs)
        self.add_buildstock_csv_columns()
        self.data = self.downselect_imported_columns(self.data)
        self.rename_columns_and_convert_units()
        self.set_column_data_types()
        self.fix_supermarket_building_type_name()
        self.remove_unused_as_simulated_geog_cols()
        # Calculate/generate columns based on imported columns
        # self.add_aeo_nems_building_type_column()  # TODO POLARS figure out apply function
        self.add_missing_energy_columns()
        self.add_enduse_total_energy_columns()
        self.add_energy_intensity_columns()
        self.add_load_intensity_columns()
        self.add_normalized_qoi_columns()
        self.add_peak_intensity_columns()
        self.add_vintage_column()
        self.add_dataset_column()
        self.add_state_id_column()
        # self.add_upgrade_building_id_column()  # TODO POLARS figure out apply function
        self.add_hvac_metadata()
        self.add_building_type_group()
        self.add_enduse_fuel_group_columns()
        self.add_enduse_group_columns()
        self.add_addressable_segments_columns()
        self.combine_emissions_cols()
        self.add_emissions_intensity_columns()
        self.add_criteria_pollutant_emissions_intensity_columns()
        self.get_comstock_unscaled_monthly_energy_consumption()
        self.add_unweighted_savings_columns()
        # Downselect the self.data to just the upgrade
        self.data = self.data.filter(pl.col(self.UPGRADE_ID) == upgrade_id)
        # self._sightGlass_metadata_check(self.data)
        # Write self.data to parquet file, hive partition on upgrade to make later processing faster
        file_name = f'cached_simulation_outputs_upgrade{upgrade_id}.parquet'
        upgrade_dir = f'{self.output_dir["fs_path"]}/cached_simulation_outputs/upgrade={upgrade_id}'
        if isinstance(self.output_dir['fs'], s3fs.S3FileSystem):
            upgrade_dir = f's3://{upgrade_dir}'
        else:
            os.makedirs(upgrade_dir, exist_ok=True)
        file_path = f'{upgrade_dir}/{file_name}'
        logger.info(f'Caching to: {file_path}')
        self.data = self.data.select(self.reorder_columns(self.data.columns))
        self.data = self.data.drop('upgrade')  # upgrade column will be read from hive partition dir name
        with self.output_dir['fs'].open(file_path, "wb") as f:
            self.data.write_parquet(f, use_pyarrow=True, pyarrow_options={"use_dictionary": False})
        self.data = None  # the caller scans every upgrade's file
        return file_path

    def _aggregate_failure_summaries(self):
        # Aggregate and deduplicate lines from all failure_summary_*.csv files, then remove them
        fs = self.output_dir["fs"]
        fs_path = self.output_dir["fs_path"]

        lines = []
        for file_path in natsorted([p for p in fs.ls(fs_path) if Path(p).name.startswith("failure_summary_") and Path(p).name.endswith(".csv")]):
            logger.debug(f"Aggregating failure summary from {file_path!r}")
            with fs.open(file_path, "r") as f:
                for line in f:
                    if line not in lines:
                        lines.append(line)
            fs.rm(file_path)

        with fs.open(f"{fs_path}/failure_summary_aggregated.csv", "w") as f:
            f.writelines(lines)

    def download_data(self):

        # EJSCREEN
        ejscreen_data_path = os.path.join(self.truth_data_dir, self.ejscreen_file_name)
        if not os.path.exists(ejscreen_data_path):
            s3_file_path = f'truth_data/{self.truth_data_version}/EPA/EJSCREEN/{self.ejscreen_file_name}'
            self.read_delimited_truth_data_file_from_S3(s3_file_path, ',')

        # egrid emissions factors
        egrid_data_path = os.path.join(self.truth_data_dir, self.egrid_file_name)
        if not os.path.exists(egrid_data_path):
            s3_file_path = f'truth_data/{self.truth_data_version}/EPA/eGRID/{self.egrid_file_name}'
            self.read_delimited_truth_data_file_from_S3(s3_file_path, ',')

        # CEJST (CEQ's official EJ/J40 designations)
        cejst_data_path = os.path.join(self.truth_data_dir, self.cejst_file_name)
        if not os.path.exists(cejst_data_path):
            s3_file_path = f'truth_data/{self.truth_data_version}/EPA/CEJST/{self.cejst_file_name}'
            self.read_delimited_truth_data_file_from_S3(s3_file_path, ',')

        # Geospatial data
        geospatial_data_path = os.path.join(self.truth_data_dir, self.geospatial_lookup_file_name)
        if not os.path.exists(geospatial_data_path):
            sampling_file_path = os.path.abspath(os.path.join(__file__, '..', '..', '..', 'sampling', 'resources', self.geospatial_lookup_file_name))
            logger.info(f'sampling_file_path: {sampling_file_path}')
            if os.path.exists(sampling_file_path):
                shutil.copy(sampling_file_path, geospatial_data_path)
            else:
                logger.error(f'Could not find {self.geospatial_lookup_file_name} at {sampling_file_path}.')
                raise FileNotFoundError(
                    f'Could not find {self.geospatial_lookup_file_name} at {sampling_file_path}.'
                )

        # Get data on the s3 resource to download data from:
        if self.s3_inpath is None:
            logger.info('The s3 path provided in the ComStock object initialization is invalid.')
            return #skip the strip calling.

        s3_path_items = self.s3_inpath.lstrip('s3://').split('/')
        bucket_name = s3_path_items[0]
        prfx = '/'.join(s3_path_items[1:])

        s3_resource = boto3.resource('s3')

        # baseline/results_up00.parquet
        results_data_path = os.path.normpath(os.path.join(self.data_dir, self.results_file_name))
        if not os.path.exists(results_data_path):
            baseline_parquet_path = f"{prfx}/baseline/{self.results_file_name}"
            try:
                s3_resource.Object(bucket_name, baseline_parquet_path).load()
            except botocore.exceptions.ClientError:
                logger.error(f'Could not find results_up00.parquet at {baseline_parquet_path} in bucket {bucket_name}')
                raise FileNotFoundError(
                    f'Missing results_up00.parquet file. Manually download and place at {results_data_path}'
                )
            logger.info(f'Downloading {baseline_parquet_path} from the {bucket_name} bucket')
            s3_resource.Object(bucket_name, baseline_parquet_path).download_file(results_data_path)

        # upgrades/upgrade=*/results_up*.parquet
        if self.include_upgrades:
            if self.s3_inpath is None:
                logger.info('The s3 path passed to the constructor is invalid, '
                            'cannot check for results_up**.parquet files to download')
            else:
                upgrade_parquet_path = f'{prfx}/upgrades'
                resp = s3_resource.Bucket(bucket_name).objects.filter(Prefix=upgrade_parquet_path).all()
                for obj in natsorted(resp, key=lambda obj: obj.key):
                    obj_path = obj.key
                    obj_name = obj_path.split('/')[-1]
                    m = re.search('results_up(.*).parquet', obj_name)
                    if not m:
                        continue
                    upgrade_id = int(m.group(1))  # file names are zero-padded ('results_up01.parquet')
                    if upgrade_id in self.upgrade_ids_to_skip:
                        logger.info(f'Skipping data download for upgrade {upgrade_id}')
                        continue
                    results_data_path = os.path.join(self.data_dir, obj_name)
                    if not os.path.exists(results_data_path):
                        logger.info(f'Downloading {obj_path} from the {bucket_name} bucket')
                        s3_resource.Object(bucket_name, obj_path).download_file(results_data_path)

        # buildstock.csv
        #1. check the file in the data_dir
        #2. if not found, download from S3
        #3. if not found in S3, raise an error
        buildstock_csv_path = os.path.join(self.data_dir, self.buildstock_file_name)
        if not os.path.exists(buildstock_csv_path):
            s3_path = f"{self.s3_inpath}/buildstock_csv/buildstock.csv"
            bldstk_s3_path = f'{prfx}/buildstock_csv/buildstock.csv'
            try:
                s3_resource.Object(bucket_name, bldstk_s3_path).load()
            except botocore.exceptions.ClientError:
                logger.error(f'Could not find buildstock.csv at {bldstk_s3_path} in bucket {bucket_name}')
                raise FileNotFoundError(
                    f'Missing buildstock.csv file. Manually download and place at {buildstock_csv_path}'
                )
            logger.info(f'Downloading {bldstk_s3_path} from the {bucket_name} bucket')
            s3_resource.Object(bucket_name, bldstk_s3_path).download_file(buildstock_csv_path)


        # Electric Utility Data
        elec_util_data_path = os.path.join(self.truth_data_dir, self.tract_to_util_map_file_name)
        if not os.path.exists(elec_util_data_path):
            s3_file_path = f'truth_data/{self.truth_data_version}/{self.tract_to_util_map_file_name}'
            self.read_delimited_truth_data_file_from_S3(s3_file_path, ',')

    def download_timeseries_data_for_ami_comparison(self, ami, reload_from_csv=True, save_individual_regions=False):

        # Initialize Athena client
        athena_client = BuildStockQuery(workgroup=ATHENA_WORKGROUP,
                                    db_name='enduse',
                                    table_name=self.comstock_run_name,
                                    buildstock_type='comstock',
                                    skip_reports=True,
                                    metadata_table_suffix='_md_agg_by_state_and_county_vu',
                                    )

        if reload_from_csv:
            file_name = f'Timeseries for AMI long.csv'
            file_path = os.path.join(self.output_dir["fs_path"], file_name)
            if not os.path.exists(file_path):
                 raise FileNotFoundError(
                    f'Cannot find {file_path} to reload data, set reload_from_csv=False to create CSV.')
            logger.info(f'Reloading from CSV: {file_path}')
            self.ami_timeseries_data = pd.read_csv(file_path, low_memory=False, index_col='timestamp', parse_dates=True)
        else:

            athena_end_uses = list(map(lambda x: self.END_USES_TIMESERIES_DICT[x], self.END_USES))
            athena_end_uses.append('total_site_electricity_kwh')
            all_timeseries_df = pd.DataFrame()
            for region in ami.ami_region_map:
                region_file_path_long = os.path.join(self.output_dir["fs_path"], region['source_name'] + '_building_type_timeseries_long.csv')
                if os.path.isfile(region_file_path_long) and reload_from_csv and save_individual_regions:
                    logger.info(f"timeseries data in long format for {region['source_name']} already exists at {region_file_path_long}")
                    continue
                builder = ComStockQueryBuilder(self.comstock_run_name)
                weight_view_table = f'{self.comstock_run_name}_md_agg_by_state_and_county_vu'
                query = builder.get_timeseries_aggregation_query(
                    upgrade_id=0,
                    enduses=athena_end_uses,
                    group_by=[self.BLDG_TYPE, 'time'],
                    restrictions=[(self.COUNTY_ID, region['county_ids'])],
                    timestamp_grouping='hour',
                    weight_view_table=weight_view_table,
                    include_area_normalized_cols=True
                )

                ts_agg = athena_client.execute(query)

                if ts_agg['time'].dtype == 'Int64':
                    # Convert bigint to timestamp type if necessary
                    ts_agg['time'] = pd.to_datetime(ts_agg['time']/1e9, unit='s')

                # region_file_path_wide = os.path.join(self.output_dir["fs_path"], region['source_name'] + '_building_type_timeseries_wide.csv')
                # ts_agg.to_csv(region_file_path_wide, index=False)
                # logger.info(f"Saved enduse timeseries in wide format for {region['source_name']} to {region_file_path_wide}")

                timeseries_df = self.convert_timeseries_to_long(ts_agg, region['county_ids'], region['source_name'], save_individual_region=save_individual_regions)
                timeseries_df['region_name'] = region['source_name']
                all_timeseries_df = pd.concat([all_timeseries_df, timeseries_df])

            data_path = os.path.join(self.output_dir["fs_path"], 'Timeseries for AMI long.csv')
            all_timeseries_df.to_csv(data_path, index=True)
            self.ami_timeseries_data = all_timeseries_df

    def convert_timeseries_to_long(self, agg_df, county_ids, output_name, save_individual_region=False):
        # rename columns
        agg_df = agg_df.set_index('time')
        agg_df = agg_df.rename(columns={
            self.BLDG_TYPE: "building_type",
            "electricity_exterior_lighting_kwh": "exterior_lighting",
            "electricity_interior_lighting_kwh": "interior_lighting",
            "electricity_interior_equipment_kwh": "interior_equipment",
            "electricity_water_systems_kwh": "water_systems",
            "electricity_heat_recovery_kwh": "heat_recovery",
            "electricity_fans_kwh": "fans",
            "electricity_pumps_kwh": "pumps",
            "electricity_cooling_kwh": "cooling",
            "electricity_heating_kwh": "heating",
            "electricity_refrigeration_kwh": "refrigeration",
            "total_site_electricity_kwh": "total",
            "electricity_exterior_lighting_kwh_per_sf": "exterior_lighting_per_sf",
            "electricity_interior_lighting_kwh_per_sf": "interior_lighting_per_sf",
            "electricity_interior_equipment_kwh_per_sf": "interior_equipment_per_sf",
            "electricity_water_systems_kwh_per_sf": "water_systems_per_sf",
            "electricity_heat_recovery_kwh_per_sf": "heat_recovery_per_sf",
            "electricity_fans_kwh_per_sf": "fans_per_sf",
            "electricity_pumps_kwh_per_sf": "pumps_per_sf",
            "electricity_cooling_kwh_per_sf": "cooling_per_sf",
            "electricity_heating_kwh_per_sf": "heating_per_sf",
            "electricity_refrigeration_kwh_per_sf": "refrigeration_per_sf",
            "total_site_electricity_kwh_per_sf": "kwh_per_sf"
        })

        # aggregate by hour
        agg_df['year'] = agg_df.index.year
        agg_df['month'] = agg_df.index.month
        agg_df['day'] = agg_df.index.day
        agg_df['hour'] = agg_df.index.hour
        agg_df = agg_df.groupby(['building_type', 'year', 'month', 'day', 'hour']).sum().reset_index()
        agg_df['timestamp'] = agg_df.apply(
            lambda r: datetime.datetime(
                r['year'],
                r['month'],
                r['day']
            ) +
            datetime.timedelta(hours=r['hour']),
            axis=1
        )
        agg_df = agg_df.drop(['year', 'month', 'day', 'hour', 'units_count'], axis=1)
        agg_df = agg_df.set_index('timestamp')
        agg_df = agg_df[agg_df.index.dayofyear != 366]

        # melt into long format with both kwh and kwh_per_sf columns
        # First melt the absolute values (kwh)
        kwh_vars = [
            'exterior_lighting',
            'interior_lighting',
            'interior_equipment',
            'water_systems',
            'heat_recovery',
            'fans',
            'pumps',
            'cooling',
            'heating',
            'refrigeration',
            'total'
        ]

        kwh_df = pd.melt(
            agg_df.reset_index(),
            id_vars=[
                'timestamp',
                'building_type',
                'sample_count'
            ],
            value_vars=kwh_vars,
            var_name='enduse',
            value_name='kwh'
        ).set_index('timestamp')

        # Then melt the normalized values (kwh_per_sf)
        kwh_per_sf_vars = [
            'exterior_lighting_per_sf',
            'interior_lighting_per_sf',
            'interior_equipment_per_sf',
            'water_systems_per_sf',
            'heat_recovery_per_sf',
            'fans_per_sf',
            'pumps_per_sf',
            'cooling_per_sf',
            'heating_per_sf',
            'refrigeration_per_sf',
            'kwh_per_sf'
        ]

        # Map per_sf column names to base enduse names
        per_sf_mapping = {
            'exterior_lighting_per_sf': 'exterior_lighting',
            'interior_lighting_per_sf': 'interior_lighting',
            'interior_equipment_per_sf': 'interior_equipment',
            'water_systems_per_sf': 'water_systems',
            'heat_recovery_per_sf': 'heat_recovery',
            'fans_per_sf': 'fans',
            'pumps_per_sf': 'pumps',
            'cooling_per_sf': 'cooling',
            'heating_per_sf': 'heating',
            'refrigeration_per_sf': 'refrigeration',
            'kwh_per_sf': 'total'
        }

        kwh_per_sf_df = pd.melt(
            agg_df.reset_index(),
            id_vars=[
                'timestamp',
                'building_type',
                'sample_count'
            ],
            value_vars=kwh_per_sf_vars,
            var_name='enduse',
            value_name='kwh_per_sf_value'
        ).set_index('timestamp')

        # Map the per_sf enduse names to base names
        kwh_per_sf_df['enduse'] = kwh_per_sf_df['enduse'].map(per_sf_mapping)

        # Rename the value column to the final name
        kwh_per_sf_df = kwh_per_sf_df.rename(columns={'kwh_per_sf_value': 'kwh_per_sf'})

        # Reset index so timestamp becomes a column for merging
        kwh_df = kwh_df.reset_index()
        kwh_per_sf_df = kwh_per_sf_df.reset_index()

        # Merge the two dataframes on timestamp, building_type, sample_count, and enduse
        agg_df = kwh_df.merge(
            kwh_per_sf_df,
            on=['timestamp', 'building_type', 'sample_count', 'enduse'],
            how='inner'
        ).set_index('timestamp')
        agg_df = agg_df.rename(columns={'sample_count': 'bldg_count'})

        # save out long data format
        if save_individual_region:
            output_file_path = os.path.join(self.output_dir["fs_path"], output_name + '_building_type_timeseries_long.csv')
            agg_df.to_csv(output_file_path, index=True)
            logger.info(f"Saved enduse timeseries in long format for {output_name} to {output_file_path}")

        return agg_df

    def load_data(self, upgrade_id, acceptable_failure_percentage=0.01, drop_failed_runs=True):
        # Ensure that the baseline results exist
        data_file_path = os.path.join(self.data_dir, self.results_file_name)
        if not os.path.exists(data_file_path):
            raise FileNotFoundError(
                f'Missing {data_file_path}, cannot load ComStock data')

        # Read the buildstock.csv to determine number of simulations expected
        buildstock = pl.read_csv(os.path.join(self.data_dir, self.buildstock_file_name), infer_schema_length=50000)
        buildstock = buildstock.rename({'Building': 'sample_building_id'})

        #     raise Exception(f"the csv path is {os.path.join(self.data_dir, self.buildstock_file_name)}")
        buildstock_bldg_count = buildstock.shape[0]
        logger.debug(f'{buildstock_bldg_count} models in buildstock.csv')

        # Create a list of results to eventually combine
        base_failed_ids = set()
        upgrade_id_to_results = {}
        failure_summaries = []

        # Load results, identify failed runs
        for upgrade_id in [np.int64(0), upgrade_id]:

            # Skip specified upgrades
            if upgrade_id in self.upgrade_ids_to_skip:
                logger.info(f'Skipping upgrade {upgrade_id}')
                continue

            # Load upgrade results
            results_path = os.path.join(self.data_dir, f'results_up{str(upgrade_id).zfill(2)}.parquet')
            logger.debug(f'Reading results_up{upgrade_id}')
            up_res = pl.read_parquet(results_path)
            up_res = up_res.with_columns([
                pl.lit(upgrade_id).alias(self.UPGRADE_ID)
            ])
            # Set a few columns for the baseline
            if upgrade_id == 0:
                up_res = up_res.with_columns([pl.lit(self.BASE_NAME).alias('apply_upgrade.upgrade_name')])
                a_up_col = 'apply_upgrade.applicable'
                if a_up_col in up_res.columns and up_res[a_up_col].dtype == pl.Utf8:
                    up_res = up_res.with_columns([pl.lit('True').alias(a_up_col)])
                    logger.debug('Adding apply_upgrade.applicable to baseline as String')
                else:
                    # Boolean, or a Null-typed column: buildstockbatch writes no applicability for
                    # the baseline, and every baseline row is applicable by definition. Without this
                    # branch the nulls were filled with False below.
                    up_res = up_res.with_columns([pl.lit(True).alias(a_up_col)])
                    logger.debug('Adding apply_upgrade.applicable to baseline as Boolean')

            # Fill Nulls in measure-within-upgrade applicability columns with False
            for c, dt in up_res.schema.items():
                if 'applicable' in c:
                    logger.debug(f'For {c}: Nulls set to False in upgrade, and its type is {dt}')
                    #If the data type is something not String
                    if dt in (pl.Null, pl.Boolean,
                              pl.Int8, pl.Int16, pl.Int32, pl.Int64,
                              pl.UInt8, pl.UInt16, pl.UInt32, pl.UInt64, pl.Float32, pl.Float64):
                        logger.debug(f'For {c}: Nulls set to False (Boolean) in baseline')
                        up_res = up_res.with_columns([pl.col(c).fill_null(pl.lit(False))])
                    elif dt in (pl.Utf8, pl.Categorical):
                        logger.debug(f'For {c}: Nulls set to "False" (String) in baseline')
                        up_res = up_res.with_columns([pl.col(c).fill_null(pl.lit("False"))])
                        up_res = up_res.with_columns([pl.when(pl.col(c).str.lengths() == 0).then(pl.lit('False')).otherwise(pl.col(c)).keep_name()])
                # make sure all columns contains no null values
                    assert up_res.get_column(c).null_count() == 0, f'Column {c} contains null values'

            # Convert columns with only 'True' and/or 'False' strings to Boolean
            for col, dt in up_res.schema.items():
                if not dt == pl.Utf8:
                    continue
                # Get all the values in a column, including null/blank rows
                col_vals = up_res.get_column(col).unique().str.to_lowercase().to_list()
                if len(col_vals) > 10:  # Contains more than true/false if more than 10 values
                    continue
                # Downselect to only string values (exclude Nulls)
                lower_col_vals = [c.lower() for c in col_vals if isinstance(c, str)]
                # Any combination of null, true, and false is considered a boolean column
                bool_possibilities = [set(['true', 'false']), set(['true']), set(['false'])]
                if set(lower_col_vals) in bool_possibilities:
                    up_res = up_res.with_columns(pl.col(col).str.to_lowercase().replace({"false": False, "true": True}, default=None))

            # Downselect columns to reduce memory use
            up_res = self.downselect_imported_columns(up_res)

            # Check that the results length matches buildstock.csv length
            if not len(up_res) == buildstock_bldg_count:
                logger.warning(f"There were {buildstock_bldg_count} buildings in the buildstock.csv but only {len(up_res)} in the results.csv ({round((len(up_res)/buildstock_bldg_count)*100, 2)}%).")
                logger.warning("    This likely means that one or more jobs timed out while running buildstockbatch and didn't make it to the results.csv file.")
                logger.warning("    Run    tail -n 5 job.out-*    inside the project directory to review the job.out files.")

                # Add building IDs that are missing to the list of "failed" buildings
                assert type(up_res) is pl.DataFrame
                # A set: rebuilding the id list for every buildstock row made this O(n^2), hours on a 100k run
                result_ids = set(up_res.get_column("building_id").to_list())
                missing_ids = [id for id in buildstock['sample_building_id'] if id not in result_ids]
                base_failed_ids.update(missing_ids)

            # Determine the verified success/failure/NA status
            # buildings that failed per builstockbatch
            # or were "successful" but have no results (happens when long-running building jobs are manually killed)
            # or have any empty completion status column (unclear why this happens)
            VERIFIED_COMP_STATUS = 'verified_completed_status'
            ST_TOTAL = 'Building Count'
            ST_SUCCESS = 'Success'
            ST_NA = 'Not Applicable'
            ST_FAIL = 'Failed'
            ST_FAIL_BSB = 'Failed: per BuildStockBatch'
            ST_FAIL_NO_RES = 'Failed: missing simulation results'
            ST_FAIL_NO_STATUS = 'Failed: missing completion status'
            FRAC_FAIL = 'Fraction of Total Failed'
            FRAC_NA = 'Fraction Not Applicable'
            FRAC_APPL = 'Fraction Applicable'
            ST_SUCCESS_BASE_FAIL_UP = 'Success in baseline, failed in upgrade'
            ST_SUCCESS_UP_FAIL_BASE = 'Success in upgrade, failed in baseline'
            up_res = up_res.with_columns([
                # Failed per buildstockbatch completion status
                pl.when(
                (pl.col(self.COMP_STATUS) == 'Fail'))
                .then(pl.lit(ST_FAIL_BSB))
                # Failed because missing simulation outputs
                .when(
                (pl.col(self.COMP_STATUS) == 'Success') &
                (pl.col('simulation_output_report.total_site_energy_mbtu').is_null()))
                .then(pl.lit(ST_FAIL_NO_RES))
                # Failed because missing completion status
                .when(
                (pl.col(self.COMP_STATUS).is_null()))
                .then(pl.lit(ST_FAIL_NO_STATUS))
                # Successful, but upgrade was NA, so has no results
                .when(
                (pl.col(self.COMP_STATUS) == 'Invalid'))
                .then(pl.lit(ST_NA))
                # Successful and has results available
                .otherwise(pl.lit(ST_SUCCESS))
                # Assign the column name
                .alias(VERIFIED_COMP_STATUS)
            ])

            # Correct the completion status column to reflect all failure modes
            up_res = up_res.with_columns([
                # Failures of all types
                pl.when(
                (pl.col(VERIFIED_COMP_STATUS).is_in([ST_FAIL_BSB, ST_FAIL_NO_RES, ST_FAIL_NO_STATUS])))
                .then(pl.lit('Fail'))
                # Not applicable
                .when(
                (pl.col(VERIFIED_COMP_STATUS) == ST_NA))
                .then(pl.lit('Invalid'))
                # Success
                .when(
                (pl.col(VERIFIED_COMP_STATUS) == ST_SUCCESS))
                .then(pl.lit('Success'))
                # Should not get here
                .otherwise(pl.lit('ERROR'))
                # Assign the column name
                .alias(self.COMP_STATUS)
            ])

            # Check that no rows have a completion status of "ERROR" assigned
            errs = up_res.select((pl.col(self.COMP_STATUS).filter(pl.col(self.COMP_STATUS) == 'ERROR').count()))
            num_errs = errs.get_column(self.COMP_STATUS).sum()
            if num_errs > 0:
                raise Exception(f'Errors in correcting completion status for {num_errs} buildings, fix logic.')

            # Get the upgrade name
            up_res_success = up_res.select(
                (pl.col('apply_upgrade.upgrade_name').filter(pl.col(VERIFIED_COMP_STATUS) == ST_SUCCESS))
            )
            upgrade_name = up_res_success.get_column('apply_upgrade.upgrade_name').head(1).to_list()[0]

            # Summarize the failure status counts
            fs = up_res.get_column(VERIFIED_COMP_STATUS).value_counts()
            dat = [fs.get_column('count').to_list()]
            sch = fs.get_column(VERIFIED_COMP_STATUS).to_list()
            fs = pl.DataFrame(data=dat, schema=sch, orient="row")

            # Add upgrade ID and name to failure summary
            fs = fs.with_columns([pl.lit(upgrade_id).alias(str(self.UPGRADE_ID))])
            fs = fs.with_columns([pl.lit(upgrade_name).alias(str(self.UPGRADE_NAME))])

            # Add missing completion statuses (not all upgrades will have all failure types)
            for fm in [ST_SUCCESS, ST_NA, ST_FAIL_BSB, ST_FAIL_NO_RES, ST_FAIL_NO_STATUS]:
                if fm not in fs:
                    fs = fs.with_columns([pl.lit(0).alias(fm).cast(pl.Int64)])

            # Calculate total number of failures
            fs = fs.with_columns(((pl.col(ST_FAIL_BSB)) + (pl.col(ST_FAIL_NO_RES)) + (pl.col(ST_FAIL_NO_STATUS))).alias(ST_FAIL))

            # Calculate the total number of models
            fs = fs.with_columns(((pl.col(ST_SUCCESS)) + (pl.col(ST_NA)) + (pl.col(ST_FAIL))).alias(ST_TOTAL))

            # Calculate failure percentage
            fs = fs.with_columns((pl.col(ST_FAIL) / pl.col(ST_TOTAL)).round(3).alias(FRAC_FAIL))

            # Calculate fraction not applicable
            fs = fs.with_columns((pl.col(ST_NA) / pl.col(ST_TOTAL)).round(3).alias(FRAC_NA))

            # Calculate fraction applicable
            fs = fs.with_columns((pl.col(ST_SUCCESS) / pl.col(ST_TOTAL)).round(3).alias(FRAC_APPL))

            # Find the failed building IDs
            up_fail_ids = up_res.select(
                (pl.col('building_id').filter(pl.col(self.COMP_STATUS) == 'Fail'))
            )
            up_fail_ids = up_fail_ids.get_column('building_id').unique().to_list()
            if upgrade_id == 0:
                base_failed_ids.update(up_fail_ids)

            # Check the upgrade failure percentage and error if too high
            num_up_failures = len(up_fail_ids)
            num_up_total = up_res.shape[0]
            pct_up_failed = num_up_failures / num_up_total
            if pct_up_failed > acceptable_failure_percentage:
                err_msg = (f'Upgrade {upgrade_id} failure rate was {pct_up_failed} ({num_up_failures} of {num_up_total} simulations), '
                    f'which is above the specified acceptable limit of {acceptable_failure_percentage}.')
                logger.error(err_msg)
                raise Exception(err_msg)

            # Find buildings that failed in the upgrade but not the baseline
            failed_in_up_success_in_base = [id for id in up_fail_ids if id not in base_failed_ids]
            fs = fs.with_columns([pl.lit(len(failed_in_up_success_in_base)).cast(pl.Int64).alias(str(ST_SUCCESS_BASE_FAIL_UP))])

            # Find buildings that failed in the baseline but not the upgrade
            failed_in_base_success_in_up = [id for id in base_failed_ids if id not in up_fail_ids]
            fs = fs.with_columns([pl.lit(len(failed_in_base_success_in_up)).cast(pl.Int64).alias(ST_SUCCESS_UP_FAIL_BASE)])

            fs = fs.select(sorted(fs.columns))
            failure_summaries.append(fs)

            if drop_failed_runs:
                # Drop failed baseline runs
                up_res = up_res.filter(~pl.col('building_id').is_in(base_failed_ids))

            upgrade_id_to_results[upgrade_id] = up_res

        # Save failure summary
        failure_summaries = pl.concat(failure_summaries, how='diagonal')
        fs_cols = [
            self.UPGRADE_ID,
            self.UPGRADE_NAME,
            ST_TOTAL,
            ST_SUCCESS,
            ST_NA,
            ST_FAIL,
            FRAC_APPL,
            FRAC_NA,
            FRAC_FAIL,
            ST_SUCCESS_BASE_FAIL_UP,
            ST_SUCCESS_UP_FAIL_BASE,
            ST_FAIL_BSB,
            ST_FAIL_NO_RES,
            ST_FAIL_NO_STATUS,
        ]
        failure_summaries = failure_summaries.select(fs_cols)
        file_name = f'failure_summary_{upgrade_id}.csv'
        with self.output_dir['fs'].open(f'{self.output_dir["fs_path"]}/{file_name}', "wb") as f:
           failure_summaries.write_csv(f)

        # Process results
        results_dfs = []
        for upgrade_id, up_res in upgrade_id_to_results.items():
            logger.info(f'Processing upgrade {upgrade_id}')
            # Drop all buildings that failed in the baseline run
            up_res = up_res.filter(~pl.col('building_id').is_in(base_failed_ids))

            # Get the baseline results
            base_res = upgrade_id_to_results[0]

            # Merge the building characteristics from the baseline results to the upgrade results
            bldg_char_cols = [c for c in base_res.columns if c not in up_res.columns]
            bldg_char_cols.append('building_id')
            if not upgrade_id == 0:
                up_res = up_res.join(base_res.select(bldg_char_cols), how='left', on='building_id')

            # Split upgrade results into applicable (Success), not applicable (Invalid), and failed in upgrade
            up_res_applic = up_res.filter(pl.col(self.COMP_STATUS) == 'Success')
            up_res_na = up_res.filter(pl.col(self.COMP_STATUS) == 'Invalid')
            up_res_fail = up_res.filter(pl.col(self.COMP_STATUS) == 'Fail')

            # Applicable results are unmodified
            up_res_applic = up_res_applic.select(sorted(up_res_applic.columns))

            # Cast utility columns to float64 to avoid data type inconsistancies
            pattern_util_rate_name = re.compile(r'utility_bills.*_rate.*_name')
            pattern_util_cost = re.compile(r'utility_bills.*_rate.*_bill_dollars')
            for col, dt in up_res_applic.schema.items():
                if pattern_util_rate_name.match(col):
                    orig_dt = up_res_applic.schema[col]
                    if not orig_dt == pl.Utf8:
                        up_res_applic = up_res_applic.with_columns([pl.col(col).cast(pl.Utf8)])
                        dt = up_res_applic.schema[col]
                        logger.info(f'Cast {col} from {orig_dt} to {dt}')
                elif pattern_util_cost.match(col):
                    orig_dt = up_res_applic.schema[col]
                    if not orig_dt == pl.Float64:
                        up_res_applic = up_res_applic.with_columns([pl.col(col).cast(pl.Float64)])
                        dt = up_res_applic.schema[col]
                        logger.info(f'Cast {col} from {orig_dt} to {dt}')

            results_dfs.append(up_res_applic)

            # Get the upgrade name
            up_res_success = up_res_applic.select(
                (pl.col('apply_upgrade.upgrade_name').filter(pl.col(self.COMP_STATUS) == 'Success'))
            )
            upgrade_name = up_res_success.get_column('apply_upgrade.upgrade_name').head(1).to_list()[0]

            # For buildings where the upgrade did NOT apply, add annual results columns from the Baseline run
            # The columns completed_status = "Invalid" and apply_upgrade.applicable = FALSE enable identification later,
            # and any savings calculated for these runs will be zero because upgrade == baseline
            if up_res_na.shape[0] > 0:
                shared_cols = [c for c in base_res.columns if c in up_res.columns]
                cols_to_leave_alone = [
                    'job_id',
                    'started_at',
                    'completed_at',
                    self.COMP_STATUS,
                    'apply_upgrade.applicable',
                    'apply_upgrade.upgrade_name',
                    self.UPGRADE_ID,
                    'apply_upgrade.reference_scenario',
                    self.upgrade_ids_to_skip
                ]
                cols_to_replace = [c for c in shared_cols if c not in cols_to_leave_alone]
                cols_to_keep = [c for c in base_res.columns if c not in cols_to_replace]
                cols_to_keep.append('building_id')
                up_res_na = up_res_na.select(cols_to_keep).join(
                    base_res.select(cols_to_replace), how='left', on='building_id'
                )

                # Sort the columns so concat will work
                up_res_na = up_res_na.select(sorted(up_res_na.columns))

                # Cast utility columns to float64 to avoid data type inconsistancies
                pattern_util_rate_name = re.compile(r'utility_bills.*_rate.*_name')
                pattern_util_cost = re.compile(r'utility_bills.*_rate.*_bill_dollars')
                for col, dt in up_res_na.schema.items():
                    if pattern_util_rate_name.match(col):
                        orig_dt = up_res_na.schema[col]
                        if not orig_dt == pl.Utf8:
                            up_res_na = up_res_na.with_columns([pl.col(col).cast(pl.Utf8)])
                            dt = up_res_na.schema[col]
                            logger.info(f'Cast {col} from {orig_dt} to {dt}')
                    elif pattern_util_cost.match(col):
                        orig_dt = up_res_na.schema[col]
                        if not orig_dt == pl.Float64:
                            up_res_na = up_res_na.with_columns([pl.col(col).cast(pl.Float64)])
                            dt = up_res_na.schema[col]
                            logger.info(f'Cast {col} from {orig_dt} to {dt}')

                results_dfs.append(up_res_na)

            # For buildings where the upgrade failed, add annual results columns from the Baseline run
            # The columns completed_status = "Fail" and apply_upgrade.applicable = FALSE enable identification later,
            # and any savings calculated for these runs will be zero because upgrade == baseline
            if up_res_fail.shape[0] > 0:
                shared_cols = [c for c in base_res.columns if c in up_res.columns]
                cols_to_leave_alone = [
                    'job_id',
                    'started_at',
                    'completed_at',
                    self.COMP_STATUS,
                    'apply_upgrade.applicable',
                    'apply_upgrade.upgrade_name',
                    self.UPGRADE_ID,
                    'apply_upgrade.reference_scenario',
                    self.upgrade_ids_to_skip
                ]
                cols_to_replace = [c for c in shared_cols if c not in cols_to_leave_alone]
                cols_to_keep = [c for c in base_res.columns if c not in cols_to_replace]
                cols_to_keep.append('building_id')
                up_res_fail = up_res_fail.select(cols_to_keep).join(
                    base_res.select(cols_to_replace), how='left', on='building_id'
                )
                # Set applicability to False and upgrade name because often blank for failed runs
                up_res_fail = up_res_fail.with_columns([pl.lit(False).alias('apply_upgrade.applicable')])
                up_res_fail = up_res_fail.with_columns([pl.lit(upgrade_name).alias('apply_upgrade.upgrade_name')])

                # Sort the columns so concat will work
                up_res_fail = up_res_fail.select(sorted(up_res_fail.columns))

                # Cast utility columns to float64 to avoid data type inconsistancies
                pattern_util_rate_name = re.compile(r'utility_bills.*_rate.*_name')
                pattern_util_cost = re.compile(r'utility_bills.*_rate.*_bill_dollars')
                for col, dt in up_res_fail.schema.items():
                    if pattern_util_rate_name.match(col):
                        orig_dt = up_res_fail.schema[col]
                        if not orig_dt == pl.Utf8:
                            up_res_fail = up_res_fail.with_columns([pl.col(col).cast(pl.Utf8)])
                            dt = up_res_fail.schema[col]
                            logger.info(f'Cast {col} from {orig_dt} to {dt}')
                    elif pattern_util_cost.match(col):
                        orig_dt = up_res_fail.schema[col]
                        if not orig_dt == pl.Float64:
                            up_res_fail = up_res_fail.with_columns([pl.col(col).cast(pl.Float64)])
                            dt = up_res_fail.schema[col]
                            logger.info(f'Cast {col} from {orig_dt} to {dt}')

                results_dfs.append(up_res_fail)

        # Gather schema data for debugging on failed concatenation
        results_df_schemas = {}
        for results_df in results_dfs:
            pattern_util_rate_name = re.compile(r'utility_bills.*_rate.*_name')
            pattern_util_cost = re.compile(r'utility_bills.*_rate.*_bill_dollars')
            for col, dt in results_df.schema.items():
                if col in results_df_schemas:
                    results_df_schemas[col].append(dt)
                else:
                    results_df_schemas[col] = [dt]

        # Check the schemas for inconsistent dtypes which prevent concatenation
        for col, dts in results_df_schemas.items():
            if len(set(dts)) > 1:
                vals = []
                for df in results_dfs:
                    vals += df.get_column(col).unique().to_list()
                err_msg = f'Column {col} is being read as multiple dtypes: {set(dts)} from values: {set(vals)}'
                logger.error(err_msg)
                raise Exception(err_msg)

        # Combine applicable, not applicable, and failed-replaced-with-baseline results from all upgrades
        self.data = pl.concat(results_dfs, how='diagonal')

        # Show the dataset size
        logger.debug(f'Memory after load_data: {self.data.estimated_size()}')

    def add_buildstock_csv_columns(self):
        # Add columns from the buildstock.csv

        # Find columns in the buildstock.csv columns marked for export in column definitions
        col_def_path = os.path.join(RESOURCE_DIR, COLUMN_DEFINITION_FILE_NAME)
        col_defs = pd.read_csv(col_def_path)
        col_defs = col_defs[(col_defs['location'] == 'buildstock.csv') & (col_defs['full_metadata'] == True)]
        col_def_names = col_defs['original_col_name'].tolist()

        # For backwards compatibility, add renamed columns here
        old_to_new = {
            # 'climate_zone_ashrae_2004': 'climate_zone_ashrae_2006'
        }
        for old, new in old_to_new.items():
            if new in col_def_names:
                col_def_names.append(old)

        # Read the buildstock.csv and join columns onto annual results by building ID
        buildstock_csv_path = os.path.join(self.data_dir, self.buildstock_file_name)
        headers = pd.read_csv(buildstock_csv_path, nrows=0).columns.tolist()
        if 'sample_building_id' in headers:
            col_def_names.append('sample_building_id')  # Older buildstockbatch versions, used for join only
        elif 'Building' in headers:
            col_def_names.append('Building')  # Newer buildstockbatch versions, used for join only

        cols_to_keep = []
        for c in col_def_names:
            if c in headers:
                cols_to_keep.append(c)
            else:
                logger.warning(f'Column {c} requested but not found in buildstock.csv, removing from col_def_names')

        buildstock = pl.read_csv(buildstock_csv_path, columns=cols_to_keep, infer_schema_length=50000)

        # For backwards compatibility
        buildstock = buildstock.rename({'Building': 'sample_building_id'})
        for old, new in old_to_new.items():
            if old in buildstock.columns:
                logger.info(f'Found old column name {old} from buildstock.csv and replacing it to {new}')
                buildstock = buildstock.rename({old: new})

        self.data = self.data.join(buildstock, left_on='building_id', right_on='sample_building_id', how='left')
        # Show the dataset size
        logger.debug(f'Memory after add_buildstock_csv_columns: {self.data.estimated_size()}')

    def add_geospatial_columns(self, input_lf: pl.LazyFrame, geography_to_join_on):
        supported_geogs = [self.TRACT_ID, self.COUNTY_ID, self.PUMA_ID, self.STATE_ABBRV]
        if geography_to_join_on not in supported_geogs:
            logger.info(f'Cannot add more geospatial columns based on {geography_to_join_on}')
            return input_lf

        # Read the column definitions
        col_def_path = os.path.join(RESOURCE_DIR, COLUMN_DEFINITION_FILE_NAME)
        col_defs = pd.read_csv(col_def_path)

        # Find all geospatial columns to join
        col_defs = col_defs[(col_defs['location'] == 'geospatial') & (col_defs['full_metadata'] == True)]
        col_def_names = col_defs['original_col_name'].tolist()

        file_path = os.path.join(self.truth_data_dir, self.geospatial_lookup_file_name)
        geospatial_data = pl.scan_csv(file_path, infer_schema_length=None)
        # TODO nhgis_county_gisjoin column should be added to the geospatial data file
        geospatial_data = geospatial_data.with_columns(
            pl.col('nhgis_county_gisjoin').cast(str).str.slice(0, 4).alias('nhgis_state_gisjoin')
        )
        geospatial_data = geospatial_data.select(col_def_names)
        geospatial_data = self.rename_geospatial_columns(geospatial_data)

        # Ran the following code once to find mappable columns.
        # Rerun this if geospatial mapping changes.
        # for key_col in [self.COUNTY_ID, self.PUMA_ID, self.STATE_ABBRV]:
        #     # Find all the unique geographic mappings available from this input
        #     mappable_cols = []
        #     for val_col in geospatial_data.columns:
        #         if val_col == key_col:
        #             continue
        #         # Downselect to the unique set of key-value pairs
        #         df = geospatial_data.select([key_col, val_col]).unique()
        #         has_one_to_one_mapping = True
        #         for k, vals in df.group_by([key_col]):
        #             if len(vals) > 1:
        #                 has_one_to_one_mapping = False
        #                 break
        #         if has_one_to_one_mapping:
        #             mappable_cols.append(val_col)
        #     print(f'Columns mappable from {key_col}:')
        #     print(mappable_cols)
        # exit()

        # Columns mappable from in.nhgis_county_gisjoin:
        county_mappings = [
            self.COUNTY_ID,  # include the column itself
            self.STATE_ABBRV,
            self.STATE_NAME,
            self.STATE_ID,
            self.CEN_DIV,
            self.CEN_REG,
            self.CZ_ASHRAE,
            'in.building_america_climate_zone',
            'in.iso_rto_region',
            'in.reeds_balancing_area',
            'in.cambium_grid_region',
        ]

        # Columns mappable from in.nhgis_puma_gisjoin:
        puma_mappings = [
            self.PUMA_ID,  # include the column itself
            self.STATE_ABBRV,
            self.STATE_NAME,
            self.STATE_ID,
            self.CEN_DIV,
            self.CEN_REG,
        ]

        # Columns mappable from in.state:
        state_mappings = [
            self.STATE_ABBRV, # include the column itself
            self.STATE_NAME,
            self.STATE_ID,
            self.CEN_DIV,
            self.CEN_REG,
        ]

        # Downselect to mappable columns before joining
        if geography_to_join_on == self.TRACT_ID:
            pass  # No column downselection needed
        elif geography_to_join_on == self.COUNTY_ID:
            geospatial_data = geospatial_data.select(county_mappings).unique()
        elif geography_to_join_on == self.PUMA_ID:
            geospatial_data = geospatial_data.select(puma_mappings).unique()
        elif geography_to_join_on == self.STATE_ABBRV:
            geospatial_data = geospatial_data.select(state_mappings).unique()

        # Join on the geospatial data
        input_lf = input_lf.join(geospatial_data, on=geography_to_join_on)

        return input_lf

    def add_ejscreen_columns(self, input_lf: pl.LazyFrame):
        # Add the EJ Screen data

        # Read the column definitions
        col_def_path = os.path.join(RESOURCE_DIR, COLUMN_DEFINITION_FILE_NAME)
        col_defs = pd.read_csv(col_def_path)

        # Find all columns to join from EJSCREEN
        tract_col = 'ID'
        col_defs = col_defs[(col_defs['location'] == 'ejscreen') & (col_defs['full_metadata'] == True)]
        col_def_names = col_defs['original_col_name'].tolist()
        col_def_names.append('ID')  # Used for join only

        # Read the buildstock.csv and join columns onto annual results by building ID
        file_path = os.path.join(self.truth_data_dir, self.ejscreen_file_name)
        ejscreen = pl.scan_csv(file_path).select(col_def_names)
        # The 11-digit tract ID is inferred as an integer, which drops the leading zero of
        # state FIPS codes 01-09 (AL, AK, AZ, AR, CA, CO, CT); pad it back before slicing.
        ejscreen = ejscreen.with_columns([pl.col(tract_col).cast(pl.Utf8).str.zfill(11)])

        # Convert EJSCREEN census tract ID to gisjoin format
        ejscreen = ejscreen.with_columns((
                'G' +
                pl.col(tract_col).str.slice(0, length=2) +
                '0' +
                pl.col(tract_col).str.slice(2, length=3) +
                '0' +
                pl.col(tract_col).str.slice(5, length=6)
            ).alias(self.TRACT_ID))
        ejscreen = ejscreen.drop([tract_col])
        ejscreen = self.rename_geospatial_columns(ejscreen)

        # Merge in the EJSCREEN columns
        input_lf = input_lf.join(ejscreen, on=self.TRACT_ID, how='left')

        # Fill nulls in EJSCREEN columns with zeroes; not all tracts have an EJSCREEN mapping
        for c in ejscreen.collect_schema().names():
            if c == self.TRACT_ID:
                continue
            input_lf = input_lf.with_columns([pl.col(c).fill_null(0.0)])

        assert isinstance(input_lf, pl.LazyFrame)

        return input_lf

    def add_cejst_columns(self, input_lf):
        # Add the CEJST data

        # Read the column definitions
        col_def_path = os.path.join(RESOURCE_DIR, COLUMN_DEFINITION_FILE_NAME)
        col_defs = pd.read_csv(col_def_path)

        # Find all columns to join from CEJST
        # Pull all cejst columns listed for export in the comstock column definition csv file
        tract_col = 'Census tract 2010 ID'
        col_defs = col_defs[(col_defs['location'] == 'cejst') & (col_defs['full_metadata'] == True)]
        col_def_names = col_defs['original_col_name'].tolist()
        col_def_names.append(tract_col)
        col_def_types = {}
        for c in col_def_names:
            col_def_types[c] = str

        # Read the buildstock.csv and join columns onto annual results by building ID
        file_path = os.path.join(self.truth_data_dir, self.cejst_file_name)
        cejst = pl.scan_csv(file_path).select(col_def_names)
        # Same leading-zero problem as EJSCREEN: pad the tract ID back to 11 digits.
        cejst = cejst.with_columns([pl.col(tract_col).cast(pl.Utf8).str.zfill(11)])

        # Convert CEJST census tract ID to gisjoin format
        cejst = cejst.with_columns((
                'G' +
                pl.col(tract_col).str.slice(0, length=2) +
                '0' +
                pl.col(tract_col).str.slice(2, length=3) +
                '0' +
                pl.col(tract_col).str.slice(5, length=6)
            ).alias(self.TRACT_ID))
        cejst = cejst.drop([tract_col])
        cejst = self.rename_geospatial_columns(cejst)

        # Merge in the CEJST columns
        input_lf = input_lf.join(cejst, on=self.TRACT_ID, how='left')

        # Tracts without a CEJST match (for example 2020-vintage tract IDs that are absent from
        # the 2010-based CEJST file) are left null rather than assumed not disadvantaged.
        # (The previous fill targeted the tract-ID column and had no effect.)

        assert isinstance(input_lf, pl.LazyFrame)

        return input_lf

    def add_addressable_segments_columns(self):
        hvac_group_map = {
            # Multizone CAV/VAV
            'Central Multi-zone VAV RTU_Boiler _ACC': 'Multizone CAV/VAV',
            'Central Multi-zone VAV RTU_Boiler _DX': 'Multizone CAV/VAV',
            'Central Multi-zone VAV RTU_Boiler _District': 'Multizone CAV/VAV',
            'Central Multi-zone VAV RTU_Boiler _WCC': 'Multizone CAV/VAV',
            'Central Multi-zone VAV RTU_District_ACC': 'Multizone CAV/VAV',
            'Central Multi-zone VAV RTU_District_DX': 'Multizone CAV/VAV',
            'Central Multi-zone VAV RTU_District_District': 'Multizone CAV/VAV',
            'Central Multi-zone VAV RTU_District_WCC': 'Multizone CAV/VAV',
            'Central Multi-zone VAV RTU_Electric Resistance_ACC': 'Multizone CAV/VAV',
            'Central Multi-zone VAV RTU_Electric Resistance_DX': 'Multizone CAV/VAV',
            'Central Multi-zone VAV RTU_Electric Resistance_District': 'Multizone CAV/VAV',
            'Central Multi-zone VAV RTU_Electric Resistance_WCC': 'Multizone CAV/VAV',
            'Central Multi-zone VAV RTU_Furnace_DX': 'Multizone CAV/VAV',
            # Small Packaged Unit
            'Central Single-zone RTU_ASHP_ASHP': 'Small Packaged Unit',
            'Central Single-zone RTU_Boiler _DX': 'Small Packaged Unit',
            'Central Single-zone RTU_Boiler _Evaporative Cooling': 'Small Packaged Unit',
            'Central Single-zone RTU_District_DX': 'Small Packaged Unit',
            'Central Single-zone RTU_District_District': 'Small Packaged Unit',
            'Central Single-zone RTU_Electric Resistance_DX': 'Small Packaged Unit',
            'Central Single-zone RTU_Electric Resistance_District': 'Small Packaged Unit',
            'Central Single-zone RTU_Electric Resistance_Evaporative Cooling': 'Small Packaged Unit',
            'Central Single-zone RTU_Furnace_DX': 'Small Packaged Unit',
            'Central Single-zone RTU_Furnace_Evaporative Cooling': 'Small Packaged Unit',
            # Zone-by-Zone
            'DOAS+Zone terminal equipment_ASHP_ASHP': 'Zone-by-Zone',
            'DOAS+Zone terminal equipment_Boiler _ACC': 'Zone-by-Zone',
            'DOAS+Zone terminal equipment_Boiler _District': 'Zone-by-Zone',
            'DOAS+Zone terminal equipment_Boiler _WCC': 'Zone-by-Zone',
            'DOAS+Zone terminal equipment_District_ACC': 'Zone-by-Zone',
            'DOAS+Zone terminal equipment_District_District': 'Zone-by-Zone',
            'DOAS+Zone terminal equipment_District_WCC': 'Zone-by-Zone',
            'DOAS+Zone terminal equipment_Electric Resistance_ACC': 'Zone-by-Zone',
            'DOAS+Zone terminal equipment_Electric Resistance_District': 'Zone-by-Zone',
            'DOAS+Zone terminal equipment_Electric Resistance_WCC': 'Zone-by-Zone',
            'DOAS+Zone terminal equipment_GSHP_GSHP': 'Zone-by-Zone',
            'DOAS+Zone terminal equipment_WSHP_WSHP': 'Zone-by-Zone',
            'Zone terminal equipment_ASHP_ASHP': 'Zone-by-Zone',
            'Zone terminal equipment_Boiler _DX': 'Zone-by-Zone',
            'Zone terminal equipment_District_DX': 'Zone-by-Zone',
            'Zone terminal equipment_Electric Resistance_DX': 'Zone-by-Zone',
            'Zone terminal equipment_Furnace_DX': 'Zone-by-Zone',
            'Zone terminal equipment_Furnace_None': 'Zone-by-Zone',
            # Other HVAC
            'None_Boiler _None': 'Other HVAC',
            'None_Electric Resistance_None': 'Other HVAC',
            # Residential Style Central Systems
            'Residential forced air_Furnace_DX': 'Residential Style Central Systems',
            'Residential forced air_Furnace_None': 'Residential Style Central Systems'
            }

        self.data = self.data.with_columns((pl.col('in.hvac_combined_type').cast(pl.Utf8).replace(hvac_group_map, default=None)).alias('in.hvac_category'))

        # Define building type groups relevant to segmentation
        non_food_svc = ['RetailStandalone', 'Warehouse','SmallOffice', 'LargeHotel', 'MediumOffice', 'PrimarySchool',
            'Hospital', 'SmallHotel', 'Outpatient', 'SecondarySchool', 'LargeOffice', 'Grocery']

        food_svc = ['QuickServiceRestaurant', 'FullServiceRestaurant']

        some_food_svc = ['RetailStripmall']

        non_lodging = ['QuickServiceRestaurant', 'RetailStripmall', 'RetailStandalone', 'Warehouse',
            'SmallOffice', 'MediumOffice', 'PrimarySchool',
            'FullServiceRestaurant', 'Hospital', 'Outpatient',
            'SecondarySchool', 'LargeOffice', 'Grocery', 'SuperMarket']

        lodging = ['SmallHotel', 'LargeHotel']

        # Cast columns used in is_in() statements below to match dtype of lists
        self.data = self.data.with_columns([
            pl.col('in.comstock_building_type').cast(pl.Utf8),
            pl.col('in.building_subtype').cast(pl.Utf8),
            pl.col('in.hvac_category').cast(pl.Utf8),
            pl.col('in.hvac_heat_type').cast(pl.Utf8)
        ])

        # Assign segment
        self.data = self.data.with_columns([
            # Segment A
            pl.when(
            (pl.col('in.comstock_building_type').is_in(non_food_svc)) &
            (pl.col('in.hvac_category') == 'Small Packaged Unit'))
            .then(pl.lit(self.SEG_A))
            # Segment A - includes strip malls with no food service
            .when(
            (pl.col('in.comstock_building_type').is_in(some_food_svc)) &
            (pl.col('in.hvac_category') == 'Small Packaged Unit') &
            (pl.col('in.building_subtype') == 'strip_mall_restaurant0'))
            .then(pl.lit(self.SEG_A))
            # Segment B
            .when(
            (pl.col('in.comstock_building_type').is_in(food_svc)) &
            (pl.col('in.hvac_category') == 'Small Packaged Unit'))
            .then(pl.lit(self.SEG_B))
            # Segment C - strip malls with SOME food service
            .when(
            (pl.col('in.comstock_building_type').is_in(some_food_svc)) &
            (pl.col('in.hvac_category') == 'Small Packaged Unit') &
            (pl.col('in.building_subtype') != 'strip_mall_restaurant0'))
            .then(pl.lit(self.SEG_C))
            # Segment D
            # NOTE see the space after Boiler... this is an artifact of previous code!
            .when(
            (pl.col('in.hvac_heat_type').is_in(['Boiler ', 'District'])) &
            (pl.col('in.hvac_category') == 'Multizone CAV/VAV'))
            .then(pl.lit(self.SEG_D))
            # Segment E
            .when(
            (pl.col('in.comstock_building_type').is_in(lodging)) &
            (pl.col('in.hvac_category') == 'Zone-by-Zone'))
            .then(pl.lit(self.SEG_E))
            # Segment F
            .when(
            (pl.col('in.hvac_heat_type') == 'Electric Resistance') &
            (pl.col('in.hvac_category') == 'Multizone CAV/VAV'))
            .then(pl.lit(self.SEG_F))
            # Segment G
            .when(
            (pl.col('in.hvac_heat_type') == 'Furnace') &
            (pl.col('in.hvac_category') == 'Multizone CAV/VAV'))
            .then(pl.lit(self.SEG_G))
            # Segment H
            .when(
            (pl.col('in.hvac_category') == 'Residential Style Central Systems'))
            .then(pl.lit(self.SEG_H))
            # Segment I
            .when(
            (pl.col('in.comstock_building_type').is_in(non_lodging)) &
            (pl.col('in.hvac_category') == 'Zone-by-Zone'))
            .then(pl.lit(self.SEG_I))
            # Segment J
            .when(
            (pl.col('in.hvac_category') == 'Other HVAC'))
            .then(pl.lit(self.SEG_J))
            # Catchall - should not hit this, every building should have a segment
            .otherwise(pl.lit('ERROR'))
            # Assign the column name
            .alias(self.SEG_NAME)
        ])

        # Check that no rows have a segment "ERROR" assigned
        errs = self.data.select((pl.col(self.SEG_NAME).filter(pl.col(self.SEG_NAME) == 'ERROR').count()))
        num_errs = errs.get_column(self.SEG_NAME).sum()
        if num_errs > 0:
            raise Exception(f'Errors in assigning addressable segments to {num_errs} buildings, fix logic.')

    def add_enduse_group_columns(self):
        self.data = self.data.with_columns(pl.sum_horizontal(self.COLS_HVAC_ENERGY).alias(self.ANN_HVAC_GROUP_KBTU))
        self.data = self.data.with_columns(pl.sum_horizontal(self.COLS_LTG_ELEC_ENDUSE).alias(self.ANN_LTG_GROUP_KBTU))
        self.data = self.data.with_columns(pl.sum_horizontal(self.COLS_INTEQUIP_ENERGY).alias(self.ANN_INTEQUIP_GROUP_KBTU))
        self.data = self.data.with_columns(pl.sum_horizontal(self.COLS_REFRIG_ELEC_ENDUSE).alias(self.ANN_REFRIG_GROUP_KBTU))
        self.data = self.data.with_columns(pl.sum_horizontal(self.COLS_SWH_ENERGY).alias(self.ANN_SWH_GROUP_KBTU))

        self.convert_units(self.COLS_ENDUSE_GROUP_ANN_ENGY)

    def add_enduse_fuel_group_columns(self):
        # HVAC columns
        self.data = self.data.with_columns(pl.sum_horizontal(self.COLS_HVAC_ELEC_ENDUSE).alias(self.ANN_ELEC_HVAC_GROUP_KBTU))
        self.data = self.data.with_columns(pl.sum_horizontal(self.COLS_HVAC_GAS_ENDUSE).alias(self.ANN_GAS_HVAC_GROUP_KBTU))
        self.data = self.data.with_columns(pl.sum_horizontal(self.COLS_HVAC_PROPANE_ENDUSE).alias(self.ANN_PROPANE_HVAC_GROUP_KBTU))
        self.data = self.data.with_columns(pl.sum_horizontal(self.COLS_HVAC_FUELOIL_ENDUSE).alias(self.ANN_FUELOIL_HVAC_GROUP_KBTU))
        self.data = self.data.with_columns(pl.sum_horizontal(self.COLS_HVAC_DISTHTG_ENDUSE).alias(self.ANN_DISTHTG_HVAC_GROUP_KBTU))
        self.data = self.data.with_columns(pl.sum_horizontal(self.COLS_HVAC_DISTCLG_ENDUSE).alias(self.ANN_DISTCLG_HVAC_GROUP_KBTU))

        # Lighting column
        self.data = self.data.with_columns(pl.sum_horizontal(self.COLS_LTG_ELEC_ENDUSE).alias(self.ANN_ELEC_LTG_GROUP_KBTU))

        # Interior equipment columns
        self.data = self.data.with_columns(pl.sum_horizontal(self.COLS_INTEQUIP_ELEC_ENDUSE).alias(self.ANN_ELEC_INTEQUIP_GROUP_KBTU))
        self.data = self.data.with_columns(pl.sum_horizontal(self.COLS_INTEQUIP_GAS_ENDUSE).alias(self.ANN_GAS_INTEQUIP_GROUP_KBTU))
        self.data = self.data.with_columns(pl.sum_horizontal(self.COLS_INTEQUIP_PROPANE_ENDUSE).alias(self.ANN_PROPANE_INTEQUIP_GROUP_KBTU))
        self.data = self.data.with_columns(pl.sum_horizontal(self.COLS_INTEQUIP_FUELOIL_ENDUSE).alias(self.ANN_FUELOIL_INTEQUIP_GROUP_KBTU))
        self.data = self.data.with_columns(pl.sum_horizontal(self.COLS_INTEQUIP_DISTHTG_ENDUSE).alias(self.ANN_DISTHTG_INTEQUIP_GROUP_KBTU))

        # Refrigeration columns
        self.data = self.data.with_columns(pl.sum_horizontal(self.COLS_REFRIG_ELEC_ENDUSE).alias(self.ANN_ELEC_REFRIG_GROUP_KBTU))

        # SWH columns
        self.data = self.data.with_columns(pl.sum_horizontal(self.COLS_SWH_ELEC_ENDUSE).alias(self.ANN_ELEC_SWH_GROUP_KBTU))
        self.data = self.data.with_columns(pl.sum_horizontal(self.COLS_SWH_GAS_ENDUSE).alias(self.ANN_GAS_SWH_GROUP_KBTU))
        self.data = self.data.with_columns(pl.sum_horizontal(self.COLS_SWH_PROPANE_ENDUSE).alias(self.ANN_PROPANE_SWH_GROUP_KBTU))
        self.data = self.data.with_columns(pl.sum_horizontal(self.COLS_SWH_FUELOIL_ENDUSE).alias(self.ANN_FUELOIL_SWH_GROUP_KBTU))
        self.data = self.data.with_columns(pl.sum_horizontal(self.COLS_SWH_DISTHTG_ENDUSE).alias(self.ANN_DISTHTG_SWH_GROUP_KBTU))

        col_names = [
            self.ANN_ELEC_HVAC_GROUP_KBTU,
            self.ANN_GAS_HVAC_GROUP_KBTU,
            self.ANN_PROPANE_HVAC_GROUP_KBTU,
            self.ANN_FUELOIL_HVAC_GROUP_KBTU,
            self.ANN_DISTHTG_HVAC_GROUP_KBTU,
            self.ANN_DISTCLG_HVAC_GROUP_KBTU,
            self.ANN_ELEC_LTG_GROUP_KBTU,
            self.ANN_ELEC_INTEQUIP_GROUP_KBTU,
            self.ANN_DISTHTG_INTEQUIP_GROUP_KBTU,
            self.ANN_GAS_INTEQUIP_GROUP_KBTU,
            self.ANN_PROPANE_INTEQUIP_GROUP_KBTU,
            self.ANN_FUELOIL_INTEQUIP_GROUP_KBTU,
            self.ANN_ELEC_REFRIG_GROUP_KBTU,
            self.ANN_ELEC_SWH_GROUP_KBTU,
            self.ANN_GAS_SWH_GROUP_KBTU,
            self.ANN_PROPANE_SWH_GROUP_KBTU,
            self.ANN_FUELOIL_SWH_GROUP_KBTU,
            self.ANN_DISTHTG_SWH_GROUP_KBTU
        ]

        self.convert_units(col_names)

    def imported_column_definitions(self, col_defs):
        # The column definitions to import from the raw results: the columns of the full metadata
        # export, plus the utility_bills result strings, which the bills stage parses into each
        # allocated row's bill columns and which are imported whether or not they are exported
        return col_defs.filter(
            ((pl.col('full_metadata') == True) | pl.col('new_col_name').is_in(self.COLS_UTIL_BILL_RESULTS)) &
            (~pl.col('location').is_in(['calculated', 'geospatial', 'cejst', 'ejscreen']))
        )

    def rename_legacy_build_existing_model_columns(self, df):
        # Rename build_existing_model columns registered by the measures that
        # create_custom_building_from_spec replaced, so that pre-refactor runs match
        # the keys in comstock_column_definitions.csv. Only columns whose current
        # key is not already present are renamed; the rest of the legacy columns
        # are not marked for export and are dropped by downselect_imported_columns.
        renames = {}
        for c in df.columns:
            for legacy_prefix in LEGACY_BUILD_EXISTING_MODEL_PREFIXES:
                if not c.startswith(legacy_prefix):
                    continue
                new_c = CURRENT_BUILD_EXISTING_MODEL_PREFIX + c[len(legacy_prefix):]
                if new_c in df.columns or new_c in renames.values():
                    logger.debug(f'Legacy column {c} not renamed, {new_c} already present')
                else:
                    renames[c] = new_c
                break
        if renames:
            logger.info(f'Renamed {len(renames)} legacy build_existing_model columns to the {CURRENT_BUILD_EXISTING_MODEL_PREFIX} prefix')
            for old, new in renames.items():
                logger.debug(f'-- {old} -> {new}')
            df = df.rename(renames)
        return df

    def downselect_imported_columns(self, df):
        # Downselect to the imported columns: those marked for export in column definitions,
        # plus the utility bill result strings postprocessing parses
        logger.debug(f'Memory before downselect_columns: {df.estimated_size()}')
        df = self.rename_legacy_build_existing_model_columns(df)
        col_defs_path = os.path.join(RESOURCE_DIR, COLUMN_DEFINITION_FILE_NAME)
        col_defs = pl.scan_csv(col_defs_path)
        col_def_names = self.imported_column_definitions(col_defs).select('original_col_name').collect()
        col_def_names = col_def_names.to_series().to_list()

        # Handle missing columns
        cols_to_keep = []
        cols_missing = []
        for c in col_def_names:
            if c in df:
                cols_to_keep.append(c)
            else:
                cols_missing.append(c)

        if len(cols_missing) > 0 and not self.skip_missing_columns:
            logger.error(f'Columns requested for export in {COLUMN_DEFINITION_FILE_NAME} but not found in data:')
            for c in cols_missing:
                logger.error(f'Column "{c}" was requested but not found in data')
            raise Exception(f'Columns missing, see ERRORs above. Set "skip_missing_columns=True" to ignore missing columns.')

        # Check all available columns
        col_defs = pl.scan_csv(col_defs_path)
        col_def_names = col_defs.filter(~pl.col('location').is_in(['calculated', 'geospatial', 'cejst', 'ejscreen']))
        col_def_names = col_def_names.select('original_col_name').collect()
        col_def_names = col_def_names.to_series().to_list()
        for c in df.columns:
            if c not in col_def_names:
                if re.match(r'simulation_output_report\.apply_upgrade_.*_applicable', c):
                    # Add the measure-within-upgrade applicability columns,
                    # whose names are based on the measures included and therefore
                    # cannot be specified in the column definitions
                    if self.include_upgrades:
                        cols_to_keep.append(c)
                else:
                    # Report columns available in the data but not listed in the column definitions
                    logger.debug(f'Column {c} is available but was not listed in in {COLUMN_DEFINITION_FILE_NAME}')

        # df = df[cols_to_keep]
        df = df.select(cols_to_keep)

        logger.debug(f'Memory after downselect_columns: {df.estimated_size()}')

        return df

    def columns_for_export(self, input_lf, data_type='full'):
        # Find columns marked for export in column definitions
        if data_type not in ['detailed', 'full', 'basic']:
            raise RuntimeError('Unsupported data_type input to downselect_columns_for_metadata_export')

        logger.info('Finding columns for export')
        tstart = datetime.datetime.now()

        # Get the initial list of columns one time
        input_lf_cols = input_lf.collect_schema().names()

        # If 'detailed' is used, do no downselection
        if data_type == 'detailed':
            return list(input_lf.collect_schema().names())

        col_defs = pl.read_csv(os.path.join(RESOURCE_DIR, COLUMN_DEFINITION_FILE_NAME))
        export_cols = col_defs.filter(pl.col(f'{data_type}_metadata') == True).select(['new_col_name', 'new_units'])
        export_cols = export_cols.unique()

        cols_to_keep = []
        all_cols = col_defs.select('new_col_name').to_series().to_list()
        for c in input_lf_cols:
            c = c.split('..')[0]  # column name without units
            if c.startswith('applicability.'):
                cols_to_keep.append(c)
                continue  # measure-within-upgrade applicability column names are dynamic, don't check
            if c not in all_cols:
                logger.warning(f'No entry for {c} in {COLUMN_DEFINITION_FILE_NAME}')

        # Check for missing columns
        cols_missing = []
        expected_missing = (
            self.COLS_GEOG
            + self.COLS_UTIL_BILL_RESULTS
            + self.UTIL_ELEC_BILL_LABEL + [self.UTIL_BILL_EIA_ID]  # kept at tract level only
        )
        for export_col_name, export_col_units in export_cols.iter_rows():
            expected_unitless_cols = [self.FLR_AREA, self.col_name_to_weighted(self.FLR_AREA)]
            if (export_col_units is None) or (export_col_name in expected_unitless_cols):
                export_col_name_units = export_col_name
            else:
                export_col_name_units = f'{export_col_name}..{export_col_units}'

            if export_col_name_units in input_lf_cols:
                cols_to_keep.append(export_col_name_units)
            else:
                if export_col_name_units in expected_missing:
                    # Some geography columns and utility measures results will be missing from aggregate files.
                    # This is expected, do not count as a missing column.
                    pass
                else:
                    cols_missing.append(export_col_name_units)

        if len(cols_missing) > 0:
            logger.error(f'Columns requested for export in {COLUMN_DEFINITION_FILE_NAME} but not found in data:')
            for c in cols_missing:
                logger.error(f'Missing "{c}" in data')

        cols_to_keep = list(set(cols_to_keep))

        logger.info(f"Finding columns for export time: {(datetime.datetime.now() - tstart).total_seconds()} seconds")

        return cols_to_keep


    def cast_columns_to_definitions(self, input_lf):
        """Cast exported columns to the data_type declared in the column definitions.

        Parquet otherwise takes whatever type the data happens to infer: a baseline-only export
        writes all-zero float columns as integers, measure arguments arrive as strings, and types
        drift between releases. Columns without a definition, or with a blank data_type, are left
        as they are, and columns defined as boolean are not cast.

        Only conversions that keep every value are made:
        - integer to float, categorical to text, and text to a number. Text casts are strict, so
          text that is not a number fails the export instead of becoming a silent null.
        - float to integer, for whole numbers only. polars drops decimals even in a strict cast
          (2.5 becomes 2), so a value with decimals is turned into NaN first and the strict cast
          then fails the export when it is written; the polars error names the column and shows
          the value as NaN.
        A number or a true/false value is never turned into text (2.0 would be written as '2.0',
        and an ID would lose its leading zeros), and a true/false value is never turned into a
        number: such columns raise a TypeError before anything is cast, so the definitions or the
        data get fixed instead.
        """
        type_map = {'float': pl.Float64, 'integer': pl.Int64, 'string': pl.Utf8, 'boolean': pl.Boolean}
        col_defs = pl.read_csv(os.path.join(RESOURCE_DIR, COLUMN_DEFINITION_FILE_NAME))
        def_types = {}
        for name, dtype in col_defs.select(['new_col_name', 'data_type']).iter_rows():
            if name is None or dtype not in type_map:
                continue
            def_types[name] = type_map[dtype]

        casts = []
        kinds = {}  # 'Int64 to Float64' -> number of columns, for the log
        refused = []
        for col, current in input_lf.collect_schema().items():
            target = def_types.get(col.split('..')[0], def_types.get(col))
            if target is None or current == target:
                continue
            if target == pl.Boolean:
                # No exported column needs this today; a string-to-boolean mapping is a judgment call
                logger.warning(f'Not casting {col} from {current} to Boolean; update the column definitions or the data')
                continue
            if current == pl.Boolean or (current.is_numeric() and target == pl.Utf8):
                refused.append(f'{col} ({current} to {target})')
                continue
            expr = pl.col(col)
            if current in (pl.Categorical, pl.Enum) or isinstance(current, (pl.Categorical, pl.Enum)):
                expr = expr.cast(pl.Utf8)
            if current.is_float() and target.is_integer():
                expr = pl.when(expr.is_null() | (expr == expr.round(0))).then(expr).otherwise(float('nan'))
            casts.append(expr.cast(target, strict=True).alias(col))
            kind = f'{current} to {target}'
            kinds[kind] = kinds.get(kind, 0) + 1
            logger.debug(f'Casting {col} from {current} to {target} per {COLUMN_DEFINITION_FILE_NAME}')

        if refused:
            raise TypeError(f'Not casting these exported columns to the types in {COLUMN_DEFINITION_FILE_NAME}, '
                            f'because their values would change; fix the definitions or the data: {", ".join(refused)}')
        if casts:
            summary = ', '.join(f'{n} {kind}' for kind, n in sorted(kinds.items(), key=lambda kv: -kv[1]))
            logger.info(f'Casting {len(casts)} exported columns to the data types in {COLUMN_DEFINITION_FILE_NAME}: {summary}')
            input_lf = input_lf.with_columns(casts)

        return input_lf

    def reorder_columns(self, unsorted_cols):
        # Reorder columns for easier comprehension

        # These columns are required for SightGlass and should be at the front of the data
        special_cols = [
            self.BLDG_ID,
            self.UPGRADE_ID,
            self.BLDG_WEIGHT,
            self.FLR_AREA,
            self.col_name_to_weighted(self.FLR_AREA),
            self.UPGRADE_NAME,
            self.UPGRADE_APPL
        ]
        front_cols = [c for c in special_cols if c in unsorted_cols]

        # These columns may or may not be present depending on the run
        for opt_col in [self.COMP_STATUS, self.DATASET]:
            if opt_col in unsorted_cols:
                front_cols.append(opt_col)

        def diff_lists(li1, li2):
            li_dif = [i for i in li1 + li2 if (i not in li1) or (i not in li2)]
            return li_dif

        oth_cols = diff_lists(unsorted_cols, front_cols)
        oth_cols.sort()

        # Lists of columns
        applicability = []
        geogs = []
        ins = []
        out_engy_cons_svgs = []
        out_peak = []
        out_gen = []
        out_intensity = []
        out_ghg_emissions = []
        out_pollution_emissions = []
        out_utility = []
        out_qoi = []
        out_params = []
        calc = []
        loads = []

        for c in oth_cols:
            if c.startswith('applicability.'):
                applicability.append(c)
            elif c in self.COLS_GEOG:
                geogs.append(c)
            elif c.startswith('in.'):
                ins.append(c)
            elif c.startswith('out.qoi.'):
                out_qoi.append(c)
            elif c.startswith('out.emissions.'):
                out_ghg_emissions.append(c)
            elif (c.startswith('out.nox_emissions.')
                  or c.startswith('out.co_emissions.')
                  or c.startswith('out.pm_emissions.')
                  or c.startswith('out.so2_emissions.')):
                out_pollution_emissions.append(c)
            elif c.startswith('out.utility_bills.'):
                out_utility.append(c)
            elif c.startswith('out.params.'):
                out_params.append(c)
            elif c.startswith('calc.'):
                calc.append(c)
            elif (c.endswith('.energy_consumption')
                  or c.endswith('.energy_consumption..kwh')
                  or c.endswith('.energy_savings')
                  or c.endswith('.net_site_electricity_consumption..kwh')
                  or c.endswith('.net_site_energy_consumption..kwh')
                  or c.endswith('.energy_savings..kwh')):
                out_engy_cons_svgs.append(c)
            elif (c.endswith('peak_demand') or c.endswith('peak_demand..kw')):
                out_peak.append(c)
            #elif (c.endswith('generation') or c.endswith('generation..kwh')):
            #    out_gen.append(c)
            elif (c.endswith('.energy_consumption_intensity')
                  or c.endswith('.energy_consumption_intensity..kwh_per_ft2')
                  or c.endswith('.energy_savings_intensity')
                  or c.endswith('.energy_savings_intensity..kwh_per_ft2')):
                out_intensity.append(c)
            elif c.startswith('out.loads'):
                loads.append(c)
            else:
                logger.error(f'Didnt find an order for column: {c}')

        sorted_cols = front_cols + applicability + geogs + ins + out_engy_cons_svgs + out_peak + out_gen + out_intensity + loads + out_qoi + out_ghg_emissions + out_pollution_emissions + out_utility + out_params + calc

        return sorted_cols

    def rename_columns_and_convert_units(self):
        # Rename columns per comstock_column_definitions.csv

        # Read the column definitions
        col_defs = self.imported_column_definitions(pl.read_csv(os.path.join(RESOURCE_DIR, COLUMN_DEFINITION_FILE_NAME)))
        for col_def in col_defs.iter_rows(named=True):
            orig_name = col_def['original_col_name']
            new_name = col_def['new_col_name']
            if pd.isna(new_name):
                err_msg = f'Requested export of column {orig_name}, but no new name was specified'
                logger.error(err_msg)
                raise Exception(err_msg)

            logger.debug(f"Processing {orig_name}")

            # Skip missing columns if specified
            if self.skip_missing_columns:
                if not orig_name in self.data.columns:
                    # if 'utility_bills.' in orig_name:
                    #     continue
                    logger.warning(f'Column {orig_name} was requested as an input but not found in data, skipping')
                    continue

            # Check for unit conversion
            orig_units = col_def['original_units']
            new_units = col_def['new_units']
            if pd.isna(orig_units):
                logger.debug('-- Unitless, no unit conversion necessary')
            elif orig_units == new_units:
                logger.debug(f"-- Keeping original units {orig_units}")
            else:
                # Convert the column
                cf = self.conv_fact(orig_units, new_units)
                self.data = self.data.with_columns([(pl.col(orig_name) * cf)])
                logger.debug(f"-- Converted units from {orig_units} to {new_units} by multiplying by {cf}")

            # Append new units to column name, using .. separator for easier parsing
            if not pd.isna(orig_units):
                new_name = f'{new_name}..{new_units}'

            # Rename the column
            logger.debug(f'-- New name = {new_name}')
            self.data = self.data.rename({orig_name: new_name})

        # Rename the measure-within-upgrade applicability columns
        if self.include_upgrades:
            for orig_name in self.data.columns:
                if re.match(r'simulation_output_report\.apply_upgrade_.*_applicable', orig_name):
                    # Rename the column
                    new_name = orig_name.replace('simulation_output_report.apply_upgrade_', 'applicability.')
                    new_name = new_name.replace('_applicable', '')
                    logger.debug(f'-- New name = {new_name}')
                    self.data = self.data.rename({orig_name: new_name})

        # Rename the upgrades if specified
        if self.rename_upgrades:
            rename_upgrades_path = os.path.join(self.data_dir, self.rename_upgrades_file_name)
            if not os.path.exists(rename_upgrades_path):
                raise FileNotFoundError(
                f'Missing {rename_upgrades_path}. Either set rename_upgrades=False or add json with "old_name": "new_name" pairs.')
            with open(rename_upgrades_path, "r") as f:
                upgrade2upgrade = json.load(f)
                logger.debug(f'Renaming upgrades')
                for old, new in upgrade2upgrade.items():
                    logger.debug(f'{old} -> {new}')
                self.data = self.data.with_columns((pl.col(self.UPGRADE_NAME).replace(upgrade2upgrade)).alias(self.UPGRADE_NAME))
                self.data = self.data.with_columns(pl.col(self.UPGRADE_NAME))

        logger.debug(f'Memory after rename_columns_and_convert_units: {self.data.estimated_size()}')

    def rename_geospatial_columns(self, input_lf):
        # Rename columns per comstock_column_definitions.csv
        # TODO combine this with rename_columns_and_convert_units()

        # Read the column definitions
        col_defs = pl.read_csv(os.path.join(RESOURCE_DIR, COLUMN_DEFINITION_FILE_NAME))
        col_defs = col_defs.filter(
            (pl.col('full_metadata') == True) &
            (pl.col('location').is_in(['geospatial', 'cejst', 'ejscreen'])))
        input_lf_cols = input_lf.collect_schema().names()
        for col_def in col_defs.iter_rows(named=True):
            orig_name = col_def['original_col_name']
            new_name = col_def['new_col_name']
            orig_units = col_def['original_units']
            new_units = col_def['new_units']

            # Find the name with units
            new_name_with_units = new_name
            if not pd.isna(orig_units):
                new_name_with_units = f'{new_name}..{new_units}'

            # Skip already-renamed columns
            if new_name_with_units in input_lf_cols:
                logger.debug(f'Already renamed {new_name_with_units}')
                continue

            # Skip columns that don't exist
            if not orig_name in input_lf_cols:
                continue

            if pd.isna(new_name):
                err_msg = f'Requested export of column {orig_name}, but no new name was specified'
                logger.error(err_msg)
                raise Exception(err_msg)

            logger.debug(f"Processing {orig_name}")

            # Check for unit conversion
            new_units = col_def['new_units']
            if pd.isna(orig_units):
                logger.debug('-- Unitless, no unit conversion necessary')
            elif orig_units == new_units:
                logger.debug(f"-- Keeping original units {orig_units}")
            else:
                # Convert the column
                cf = self.conv_fact(orig_units, new_units)
                input_lf = input_lf.with_columns([(pl.col(orig_name) * cf)])
                logger.debug(f"-- Converted units from {orig_units} to {new_units} by multiplying by {cf}")

            # Append new units to column name, using .. separator for easier parsing
            if not pd.isna(orig_units):
                new_name = f'{new_name}..{new_units}'

            # Rename the column
            logger.debug(f'-- {orig_name} -> {new_name}')
            input_lf = input_lf.rename({orig_name: new_name})

        assert isinstance(input_lf, pl.LazyFrame)
        return input_lf

    def set_column_data_types(self):
        # Set dtypes for some columns

        # Upgrade ID must be Athena bigint (np.int64)
        self.data = self.data.with_columns(pl.col(self.UPGRADE_ID).cast(pl.Int64))

        # TODO base list of columns to convert on column dictionary CSV?
        for col in (self.COLS_TOT_ANN_ENGY + [self.FLR_AREA]):
            self.data = self.data.with_columns(pl.col(col).cast(pl.Float64))

        # No in.foo column may be a bigint because python cannot serialize bigints to JSON
        # when determining unique in.foo values for SightGlass filters.
        self.data = self.data.with_columns(pl.col(self.YEAR_BUILT).cast(pl.Utf8))

    def fix_supermarket_building_type_name(self):
        # ComStock grocery stores are noted as SuperMarket
        self.data = self.data.with_columns(pl.col('in.comstock_building_type').replace('SuperMarket', 'Grocery'))

    def remove_unused_as_simulated_geog_cols(self):
        as_sim_geog_cols_to_keep = [
            self.COUNTY_ID_AS_SIM,
            self.TRACT_ID_AS_SIM,
            self.STATE_ID_AS_SIM,
            self.CEN_DIV_AS_SIM,
            self.CZ_ASHRAE_AS_SIM,
            self.WF_2018_AS_SIM,
            self.WF_TMY3_AS_SIM
        ]
        geog_cols_to_remove = []
        for geog_col in self.COLS_GEOG:
            if geog_col not in self.data.columns:
                continue
            if geog_col not in as_sim_geog_cols_to_keep:
                geog_cols_to_remove.append(geog_col)
        logger.debug('geog_cols_to_remove')
        logger.debug(geog_cols_to_remove)
        self.data = self.data.drop(geog_cols_to_remove)

    def add_missing_energy_columns(self):
        # Put in zeroes for end-use columns that aren't used in ComStock yet
        for engy_col in (self.COLS_TOT_ANN_ENGY + self.COLS_ENDUSE_ANN_ENGY + self.COLS_GEN_ANN_ENGY):
            if not engy_col in self.data:
                logger.debug(f'Adding missing energy column: {engy_col}')
                self.data = self.data.with_columns([
                    pl.lit(0.0).alias(engy_col)
                ])

    def add_enduse_total_energy_columns(self):
        # Create columns for all energy across fuels for heating and cooling

        # Heating
        self.data = self.data.with_columns(pl.sum_horizontal(self.COLS_HEAT_ENDUSE).alias(self.ANN_HEAT_GROUP_KBTU))

        # Cooling
        self.data = self.data.with_columns(pl.sum_horizontal(self.COLS_COOL_ENDUSE).alias(self.ANN_COOL_GROUP_KBTU))

    def add_energy_intensity_columns(self):
        # Create EUI column for each annual energy column
        for engy_col in (self.COLS_TOT_ANN_ENGY + self.COLS_ENDUSE_ANN_ENGY + self.COLS_GEN_ANN_ENGY):
            # Divide energy by area to create intensity
            eui_col = self.col_name_to_eui(engy_col)
            self.data = self.data.with_columns(
                (pl.col(engy_col) / pl.col(self.FLR_AREA)).alias(eui_col))

    @staticmethod
    def run_has_load_components(column_names):
        """True when the run reports load components (loads_summary measure, special runs only).

        Normal runs do not include that measure, and the load-component rows in the column
        definitions default to FALSE (a special run sets them to TRUE), so the columns are
        absent by design; callers use this to skip them quietly instead of logging each one
        as missing.
        """
        return any(c.startswith(('loads_summary.', 'out.loads.')) for c in column_names)

    def add_load_intensity_columns(self):
        # Load components are reported only by special runs
        if not self.run_has_load_components(self.data.columns):
            logger.info('Run has no load component results (special runs only); skipping load intensity columns.')
            return
        # Create load intensity column for each load column
        for load_col in self.load_component_cols():
            if load_col not in self.data.columns:
                logger.warning(f"Load column {load_col} not found, skipping load intensity calculation.")
                continue  # Skip missing columns
            # Divide load by area to create intensity
            calc_col = load_col.replace('out.', 'calc.')
            calc_col = calc_col.replace('..gj', '..kbtu')
            load_intensity_col = self.col_name_to_area_intensity(calc_col)
            conv_fact = self.conv_fact('gj', 'kbtu')
            logger.debug(f'Adding load intensity column {load_intensity_col} for {load_col} with conversion factor {conv_fact}')
            self.data = self.data.with_columns(
                ((pl.col(load_col) * conv_fact )/ pl.col(self.FLR_AREA)).alias(load_intensity_col))

    def add_normalized_qoi_columns(self):
        dict_cols = []

        dict_cols_max = {self.QOI_MAX_SHOULDER_USE_NORMALIZED:self.QOI_MAX_SHOULDER_USE,
        self.QOI_MAX_SUMMER_USE_NORMALIZED:self.QOI_MAX_SUMMER_USE,
        self.QOI_MAX_WINTER_USE_NORMALIZED:self.QOI_MAX_WINTER_USE}
        dict_cols.append(dict_cols_max)

        dict_cols_min = {self.QOI_MIN_SHOULDER_USE_NORMALIZED:self.QOI_MIN_SHOULDER_USE,
        self.QOI_MIN_SUMMER_USE_NORMALIZED:self.QOI_MIN_SUMMER_USE,
        self.QOI_MIN_WINTER_USE_NORMALIZED:self.QOI_MIN_WINTER_USE}
        dict_cols.append(dict_cols_min)

        for dict in dict_cols:
            for new,orig in dict.items():
                # Create QOI columns normalized by square footage
                # self.data[new] = (self.data[orig] / self.data[self.FLR_AREA]) * 1000
                self.data = self.data.with_columns(
                    (pl.col(orig) / pl.col(self.FLR_AREA) * 1000).alias(new))

    def add_peak_intensity_columns(self):
        # Create peak per area column for each peak column
        for peak_col in (self.COLS_QOI_MONTHLY_MAX_DAILY_PEAK +
                         self.COLS_QOI_MONTHLY_MED_DAILY_PEAK +
                         self.COLS_QOI_MONTHLY_MEAN_DAILY_PEAK +
                         self.COLS_QOI_MONTHLY_MEAN_DAILY_PEAK_GRID_WIN +
                         self.COLS_QOI_MONTHLY_MEAN_DAILY_PEAK_GRID_PEAK + [
                             self.QOI_MAX_SHOULDER_USE,
                             self.QOI_MAX_SUMMER_USE,
                             self.QOI_MAX_WINTER_USE
                             ]):
            # Divide peak by area to create intensity
            per_area_col = self.col_name_to_area_intensity(peak_col)
            self.data = self.data.with_columns(
                (pl.col(peak_col) / pl.col(self.FLR_AREA)).alias(per_area_col))

    def add_emissions_intensity_columns(self):
        # Create emissions per area column for each emissions column
        for emissions_col in (self.COLS_GHG_ELEC_SEASONAL_DAILY_EGRID + self.COLS_GHG_ELEC_SEASONAL_DAILY_CAMBIUM + [
            self.GHG_LRMER_MID_CASE_15_ELEC,
            self.GHG_ELEC_EGRID,
            self.ANN_GHG_EGRID,
            self.ANN_GHG_CAMBIUM
            ]):
            # Divide emissions by area to create intensity
            per_area_col = self.col_name_to_area_intensity(emissions_col)
            self.data = self.data.with_columns(
                (pl.col(emissions_col) / pl.col(self.FLR_AREA)).alias(per_area_col))

    def add_criteria_pollutant_emissions_intensity_columns(self):
        # Create criteria pollutant emissions per area column for each criteria pollutant emissions column
        for emissions_col in ([
            self.NOX_NATURAL_GAS,
            self.CO_NATURAL_GAS,
            self.PM_NATURAL_GAS,
            self.SO2_NATURAL_GAS,
            self.NOX_FUEL_OIL,
            self.CO_FUEL_OIL,
            self.PM_FUEL_OIL,
            self.SO2_FUEL_OIL,
            self.NOX_PROPANE,
            self.CO_PROPANE,
            self.PM_PROPANE,
            self.SO2_PROPANE
            ]):
            # Divide emissions by area to create intensity
            per_area_col = self.col_name_to_area_intensity(emissions_col)
            self.data = self.data.with_columns(
                (pl.col(emissions_col) / pl.col(self.FLR_AREA)).alias(per_area_col))

    def add_aeo_nems_building_type_column(self):
        # Add the AEO and NEMS building type for each row of CBECS

        # Load the building type mapping file
        file_path = os.path.join(RESOURCE_DIR, self.building_type_mapping_file_name)
        bldg_type_map = pd.read_csv(file_path, index_col='ComStock Intermediate Building Type')

        @lru_cache()
        def comstock_to_aeo_bldg_type(cstock_bldg_type, sqft, bldg_type_map):
            # Get the CBECS properties
            if 'Office' in cstock_bldg_type:
                # Office type is based on size
                if sqft <= 50_000:
                    aeo_bldg_type = 'Office - Small'
                else:
                    aeo_bldg_type = 'Office - Large'
            else:
                # Other building types are direct mappings
                aeo_bldg_type = bldg_type_map['NEMS and AEO Intermediate Building Type'].loc[cstock_bldg_type][0]
            return aeo_bldg_type

        # self.data[self.AEO_BLDG_TYPE] = self.data.apply(lambda row: comstock_to_aeo_bldg_type(row, bldg_type_map), axis=1)
        self.data = self.data.with_columns(
            self.data.select([self.BLDG_TYPE, self.FLR_AREA]).apply(lambda x: comstock_to_aeo_bldg_type(x[0], x[1], bldg_type_map)).alias(self.AEO_BLDG_TYPE)
        )

        # self.data[self.AEO_BLDG_TYPE] = self.data[self.AEO_BLDG_TYPE].astype('category')
        self.data = self.data.with_columns(pl.col(self.AEO_BLDG_TYPE))

    def add_vintage_column(self):
    # Adds decadal vintage bins used in CBECS 2018

        def vintage_bin_from_year(year):
            year = int(year)
            if year < 1946:
                vint = 'Before 1946'
            elif year < 1960:
                vint = '1946 to 1959'
            elif year < 1970:
                vint = '1960 to 1969'
            elif year < 1980:
                vint = '1970 to 1979'
            elif year < 1990:
                vint = '1980 to 1989'
            elif year < 2000:
                vint = '1990 to 1999'
            elif year < 2013:
                vint = '2000 to 2012'
            elif year < 2019:
                vint = '2013 to 2018'
            else:
                vint = '2019 or newer'
            return vint

        # self.data[self.VINTAGE] = self.data.apply(lambda row: vintage_bin_from_year(row[]), axis=1)
        self.data = self.data.with_columns(
            pl.col(self.YEAR_BUILT).map_elements(lambda x: vintage_bin_from_year(x), return_dtype=pl.Utf8).alias(self.VINTAGE),
        )
        self.data = self.data.with_columns(pl.col(self.VINTAGE))

    def add_floor_area_category_column(self):
    # Adds floor area bins used in CBECS 2018

        def floor_area_bin_from_area(sqft):
            if sqft <= 5_000:
                bin = '1,001 to 5,000 square feet'
            elif sqft <= 10_000:
                bin = '5,001 to 10,000 square feet'
            elif sqft <= 25_000:
                bin = '10,001 to 25,000 square feet'
            elif sqft <= 50_000:
                bin = '25,001 to 50,000 square feet'
            elif sqft <= 100_000:
                bin = '50,001 to 100,000 square feet'
            elif sqft <= 200_000:
                bin = '100,001 to 200,000 square feet'
            elif sqft <= 500_000:
                bin = '200,001 to 500,000 square feet'
            elif sqft <= 1_000_000:
                bin = '500,001 to 1 million square feet'
            else:
                bin = 'Over 1 million square feet'
            return bin

        self.data = self.data.with_columns(
            pl.col(self.FLR_AREA).apply(lambda x: floor_area_bin_from_area(x)).alias(self.FLR_AREA_CAT),
        )
        self.data = self.data.with_columns(pl.col(self.FLR_AREA))

    def add_dataset_column(self):
        self.data = self.data.with_columns([
            pl.lit(self.dataset_name).alias(self.DATASET)
        ])
        self.data = self.data.with_columns(pl.col(self.DATASET))

    def skips_upgrade(self, upgrade_id):
        """True for an upgrade this run leaves out: one in upgrade_ids_to_skip, or any measure when
        include_upgrades is False. Measure results left in the run's data folder by an earlier pass with
        measures are then neither loaded nor reloaded from cache, and nothing (bills, exports) is built
        from them."""
        return int(upgrade_id) in self.upgrade_ids_to_skip or (not self.include_upgrades and int(upgrade_id) != 0)

    def results_upgrade_ids(self):
        """(used, left_out): upgrade ids of the results_upNN.parquet files in the run's data folder, in
        order, split by skips_upgrade."""
        used, left_out = [], []
        for results_path in sorted(glob.glob(os.path.join(self.data_dir, 'results_up*.parquet'))):
            upgrade_id = np.int64(os.path.basename(results_path).replace('results_up', '').replace('.parquet', ''))
            (left_out if self.skips_upgrade(upgrade_id) else used).append(upgrade_id)
        return used, left_out

    def simulation_outputs_cache(self):
        """(reusable, why): can the cached simulation outputs (output/ComStock <version>/
        cached_simulation_outputs/) stand in for the results files? Only when every upgrade this run
        processes has one, written after its results_upNN.parquet: a cache that lacks an upgrade (a pass
        that died partway, an upgrade taken off the skip list) or predates replaced results is rebuilt.
        Not seen from here: changed postprocessing code, which is what reload_from_cache=False is for."""
        fs = self.output_dir['fs']
        on_s3 = isinstance(fs, s3fs.S3FileSystem)
        root = f'{self.output_dir["fs_path"]}/cached_simulation_outputs'
        results = self.results_files()
        missing, older = [], []
        for up in sorted(int(u) for u in self.upgrade_ids_to_process):
            cache = f'{root}/upgrade={up}/cached_simulation_outputs_upgrade{up}.parquet'
            if not fs.exists(f's3://{cache}' if on_s3 else cache):
                missing.append(up)
            elif not on_s3 and up in results and os.path.getmtime(results[up]) > os.path.getmtime(cache):
                older.append(up)
        if missing:
            return False, f'missing for upgrade(s) {missing}: building them all from the results files'
        if older:
            return False, f'older than the results files of upgrade(s) {older}: rebuilding them all'
        return True, f'found for every upgrade: reloading {root}'

    def results_files(self):
        """{upgrade id: path} of the results_upNN.parquet files in the run's data folder."""
        return {int(os.path.basename(p).replace('results_up', '').replace('.parquet', '')): p
                for p in glob.glob(os.path.join(self.data_dir, 'results_up*.parquet'))}

    def upgrade_definitions(self):
        # One row per upgrade publication name: its measure_id from measure_name_crosswalk.csv, which an upgrade keeps
        # across releases while its upgrade number (its position in the yml) and sometimes its name change, and a
        # short plot_alias for figures. Read once per object; blank or repeated entries are reported.
        defs = getattr(self, '_upgrade_definitions', None)
        if defs is None:
            defs = pl.read_csv(os.path.join(RESOURCE_DIR, UPGRADE_DEFINITION_FILE_NAME), infer_schema_length=0)
            rows = defs.to_dicts()
            for col in ('upgrade_name', 'measure_id', 'plot_alias'):
                blank = [i + 2 for i, r in enumerate(rows) if not r[col]]
                if blank:
                    logger.warning(f'{UPGRADE_DEFINITION_FILE_NAME}: no {col} on line(s) {blank}')
                values = [r[col] for r in rows if r[col]]
                repeated = sorted({v for v in values if values.count(v) > 1})
                if repeated:
                    logger.warning(f'{UPGRADE_DEFINITION_FILE_NAME}: the same {col} on more than one line: {repeated}')
            self._upgrade_definitions = defs
        return defs

    def upgrade_alias_map(self):
        defs = self.upgrade_definitions()
        return {name: alias for name, alias in zip(defs['upgrade_name'], defs['plot_alias']) if name and alias}

    def run_upgrade_names(self):
        # (upgrade id, publication name) of every upgrade this run loaded, by id
        pairs = self.data.select(pl.col(self.UPGRADE_ID), pl.col(self.UPGRADE_NAME).cast(pl.Utf8)).unique().collect()
        return sorted(pairs.iter_rows())

    def results_upgrade_names(self):
        """{upgrade id: [publication names]} of the upgrades this run processes, read from the
        apply_upgrade.upgrade_name column of their results files, one column per file, before anything
        is processed. The baseline is left out: it is always named BASE_NAME."""
        files, names = self.results_files(), {}
        for up in sorted(int(u) for u in self.upgrade_ids_to_process):
            if up == 0 or up not in files:
                continue
            try:
                found = (pl.scan_parquet(files[up]).select(pl.col('apply_upgrade.upgrade_name').cast(pl.Utf8))
                         .drop_nulls().unique().collect().to_series().to_list())
            except Exception as exc:  # noqa: BLE001
                logger.info(f'Could not read the upgrade name from {files[up]} ({exc}); it is checked after the load')
                continue
            if found:
                names[up] = sorted(found)
        return names

    def check_upgrade_measure_ids(self):
        """Report, before the processing starts, every upgrade whose publication name has no measure_id in
        comstock_upgrade_definitions.csv, with the lines to add; in.upgrade_measure_id would be empty for it.
        The run goes on either way. Returns the (upgrade id, name) pairs it reported."""
        defs = self.upgrade_definitions()
        known = {name for name, mid in zip(defs['upgrade_name'], defs['measure_id']) if name and mid}
        missing = [(up, name) for up, found in self.results_upgrade_names().items() for name in found
                   if name not in known]
        self._measure_ids_reported = {name for _, name in missing}
        if missing:
            upgrades = '\n'.join(f'    {up}: {name}' for up, name in missing)
            lines = '\n'.join('    "{}",<measure_id>,<plot_alias>'.format(name.replace('"', '""')) for _, name in missing)
            logger.warning(
                f'{len(missing)} upgrade(s) of this run have no measure_id in {UPGRADE_DEFINITION_FILE_NAME}, so '
                f'{self.UPGRADE_MEASURE_ID} will be empty for them:\n{upgrades}\n'
                f'To fix it, add a line per upgrade to comstockpostproc/resources/{UPGRADE_DEFINITION_FILE_NAME}:\n'
                f'{lines}\n'
                "taking the measure_id from the release's measure_name_crosswalk.csv (a new measure gets the next "
                "free one; for a release, change the release's upgrade table, which generates this file). Then "
                'rerun: the id is looked up at every load, so the caches are reused, but Athena tables exported '
                'before the fix keep the empty id until a pass with REBUILD_ATHENA_TABLES = True.')
        return missing

    def add_upgrade_measure_id_column(self):
        # Computed from the publication name on every load rather than cached, so simulation output caches written
        # before this column existed still export it. An upgrade the definitions file does not list gets a null.
        defs = self.upgrade_definitions()
        name_to_id = {name: mid for name, mid in zip(defs['upgrade_name'], defs['measure_id']) if name and mid}
        pairs = self.run_upgrade_names()
        ids_by_name = {}
        for up_id, name in pairs:
            ids_by_name.setdefault(name, []).append(up_id)
        shared = {name: ids for name, ids in ids_by_name.items() if len(ids) > 1}
        if shared:
            logger.warning(f'Upgrades with the same name share a measure id, and figures merge them: {shared}')
        # Names check_upgrade_measure_ids already reported before the processing are not repeated here.
        reported = getattr(self, '_measure_ids_reported', set())
        missing = [f'{up_id}: {name}' for up_id, name in pairs if name not in name_to_id and name not in reported]
        if missing:
            logger.warning(f'{UPGRADE_DEFINITION_FILE_NAME} has no measure_id for {len(missing)} upgrade(s), so '
                           f'{self.UPGRADE_MEASURE_ID} is empty for them: {missing}. Add each publication name with '
                           'its measure_id from measure_name_crosswalk.csv.')
        self.data = self.data.with_columns(
            pl.col(self.UPGRADE_NAME).cast(pl.Utf8)
            .replace_strict(name_to_id, default=None, return_dtype=pl.Utf8)
            .alias(self.UPGRADE_MEASURE_ID))

    def check_upgrade_aliases(self):
        # upgrade_aliases=True: report at load, rather than at the first figure, the upgrades whose figures and folders
        # will keep the publication name, and any alias two upgrades would share (their figures would merge them).
        aliases = self.upgrade_alias_map()
        pairs = self.run_upgrade_names()
        missing = [f'{up_id}: {name}' for up_id, name in pairs if name not in aliases]
        if missing:
            logger.warning(f'upgrade_aliases=True, but {UPGRADE_DEFINITION_FILE_NAME} has no plot_alias for '
                           f'{len(missing)} upgrade(s); their figures and folders keep the publication name: '
                           f'{missing}')
        names_by_alias = {}
        for up_id, name in pairs:
            if name in aliases:
                names_by_alias.setdefault(aliases[name], set()).add(name)
        shared = {alias: sorted(names) for alias, names in names_by_alias.items() if len(names) > 1}
        if shared:
            logger.warning(f'upgrade_aliases=True, but these aliases stand for more than one upgrade, so figures '
                           f'would merge them: {shared}')

    def apply_upgrade_aliases(self, input_lf):
        # Publication names -> plot aliases, for a frame used only in figures (upgrade_aliases=True, checked at load by
        # check_upgrade_aliases). A name with no alias keeps its publication name.
        return input_lf.with_columns(pl.col(self.UPGRADE_NAME).cast(pl.Utf8).replace(self.upgrade_alias_map()))

    def add_state_id_column(self):
        self.data = self.data.with_columns(
            pl.col(self.COUNTY_ID_AS_SIM).cast(str).str.slice(0, 4).alias(self.STATE_ID_AS_SIM)
        )

    def add_upgrade_building_id_column(self):
    # Adds column that combines building ID and upgrade ID for easier joins of wide and long data

        def combine_building_upgrade_id(row):
            return np.int64(f'{row[self.BLDG_ID]}{row[self.UPGRADE_ID]}')

        self.data[self.BLDG_UP_ID] = self.data.apply(lambda row: combine_building_upgrade_id(row), axis=1)

    def add_hvac_metadata(self):
        # Read the HVAC metadata
        hvac_metadata_path = os.path.join(RESOURCE_DIR, self.hvac_metadata_file_name)
        hvac = pd.read_csv(hvac_metadata_path, na_filter=False)

        # add column for ventilation
        dict_vent = dict(zip(hvac['system_type'], hvac['ventilation_type']))
        self.data = self.data.with_columns((pl.col('in.hvac_system_type').cast(pl.Utf8).replace(dict_vent, default=None)).alias('in.hvac_vent_type'))
        self.data = self.data.with_columns(pl.col('in.hvac_vent_type'))

        # add column for heating
        dict_heat = dict(zip(hvac['system_type'], hvac['primary_heating']))
        self.data = self.data.with_columns((pl.col('in.hvac_system_type').cast(pl.Utf8).replace(dict_heat, default=None)).alias('in.hvac_heat_type'))
        self.data = self.data.with_columns(pl.col('in.hvac_heat_type'))

        # add column for cooling
        dict_cool = dict(zip(hvac['system_type'], hvac['primary_cooling']))
        self.data = self.data.with_columns((pl.col('in.hvac_system_type').cast(pl.Utf8).replace(dict_cool, default=None)).alias('in.hvac_cool_type'))
        self.data = self.data.with_columns(pl.col('in.hvac_cool_type'))

        # hvac combined
        self.data = self.data.with_columns(pl.concat_str(['in.hvac_vent_type', 'in.hvac_heat_type', 'in.hvac_cool_type'], separator='_').alias('in.hvac_combined_type'))

    def add_building_type_group(self):
        # Add a building type group

        bldg_type_groups = {
            'FullServiceRestaurant': 'Food Service',
            'QuickServiceRestaurant': 'Food Service',
            'Grocery': 'Food Sales',
            'RetailStripmall': 'Mercantile',
            'RetailStandalone': 'Mercantile',
            'SmallOffice': 'Office',
            'MediumOffice': 'Office',
            'LargeOffice': 'Office',
            'PrimarySchool': 'Education',
            'SecondarySchool': 'Education',
            'Outpatient': 'Healthcare',
            'Hospital': 'Healthcare',
            'SmallHotel': 'Lodging',
            'LargeHotel': 'Lodging',
            'Warehouse': 'Warehouse and Storage',
        }

        self.data = self.data.with_columns((pl.col(self.BLDG_TYPE).cast(pl.Utf8).replace(bldg_type_groups, default=None)).alias(self.BLDG_TYPE_GROUP))
        self.data = self.data.with_columns(pl.col(self.BLDG_TYPE_GROUP))

    def create_allocated_weights_scaled_to_cbecs(self, cbecs: CBECS, baseline_simulation_outputs: pl.LazyFrame, baseline_allocated_weights: pl.LazyFrame, remove_non_comstock_bldg_types_from_cbecs: bool):
        # Remove CBECS entries for building types not included in the ComStock run
        # comstock_bldg_types = self.data[self.BLDG_TYPE].unique()
        # assert "calc.weighted.utility_bills.total_mean_bill..billion_usd" in self.data.columns
        assert isinstance(self.data, pl.LazyFrame)
        comstock_bldg_types: set = set(self.data.select(self.BLDG_TYPE).unique().collect().to_pandas()[self.BLDG_TYPE].tolist())

        cbecs.data = cbecs.data.collect().to_pandas()
        assert isinstance(cbecs.data, pd.DataFrame)
        bldg_types_to_keep = [] #if the bldg types in both CBECS and ComStock, keep them.
        for bt in cbecs.data[self.BLDG_TYPE].unique():
            if bt in comstock_bldg_types:
                bldg_types_to_keep.append(bt)

        logger.debug(f"Building types to keep: {bldg_types_to_keep}")
        if remove_non_comstock_bldg_types_from_cbecs:
            # Modify CBECS to remove building types not covered by ComStock
            cbecs.data = cbecs.data[cbecs.data[self.BLDG_TYPE].isin(bldg_types_to_keep)]
            cbecsData = cbecs.data.copy(deep=True)
        else:
            # Make a copy of CBECS, leaving the original unchanged
            cbecsData = cbecs.data[cbecs.data[self.BLDG_TYPE].isin(bldg_types_to_keep)].copy(deep=True)

        # Calculate scaling factors used to scale ComStock results to CBECS square footages
        # Only includes successful ComStock simulations, so the failure rate will
        # change scaling factors between ComStock runs depending on which models failed.

        # Total sqft of each building type, CBECS
        wt_area_col = self.col_name_to_weighted(self.FLR_AREA)
        cbecsData[wt_area_col] = cbecsData[wt_area_col].astype(float)
        cbecs_bldg_type_sqft = cbecsData[[wt_area_col, self.BLDG_TYPE]].groupby([self.BLDG_TYPE]).sum()
        # logger.debug(f"cbecs_bldg_type_sqft: {cbecsData[[wt_area_col, self.BLDG_TYPE]]}")
        logger.debug('CBECS floor area by building type')
        logger.debug(cbecs_bldg_type_sqft)

        # Total sqft of each building type, ComStock

        # Since this is a national calculation, groupby on building id and upgrade only in foreign key table
        national_agg = baseline_allocated_weights.clone()
        national_agg = national_agg.select([pl.col(self.BLDG_WEIGHT), pl.col(self.BLDG_ID)]).group_by(pl.col(self.BLDG_ID)).sum()
        cs_data = baseline_simulation_outputs.clone()
        national_agg = national_agg.join(cs_data, on=pl.col(self.BLDG_ID))
        national_agg = national_agg.with_columns((pl.col(self.BLDG_WEIGHT) * pl.col(self.FLR_AREA)).alias(self.FLR_AREA))
        national_agg = national_agg.select([pl.col(self.BLDG_TYPE), pl.col(self.FLR_AREA)]).group_by(pl.col(self.BLDG_TYPE)).sum().collect()
        comstock_bldg_type_sqft: pd.DataFrame = national_agg.to_pandas().set_index(self.BLDG_TYPE)

        logger.debug('ComStock Baseline floor area by building type')
        logger.debug(comstock_bldg_type_sqft)

        # Calculate scaling factor for each building type based on floor area (not building/model count)
        sf = pd.concat([cbecs_bldg_type_sqft, comstock_bldg_type_sqft], axis = 1)
        sf[self.BLDG_WEIGHT] = sf[wt_area_col].astype(float) / sf[self.FLR_AREA].astype(float)
        bldg_type_scale_factors = sf[self.BLDG_WEIGHT].to_dict()
        if np.nan in bldg_type_scale_factors:
            wrn_msg = (f'A NaN value was found in the scaling factors, which means that a building type was missing '
                    f'in either the CBECS or ComStock (more likely for a test run) data.')
            logger.warning(wrn_msg)
            del bldg_type_scale_factors[np.nan]

        # Report any scaling factor greater than some threshold.
        logger.info(f'{self.dataset_name} post-apportionment scaling factors to CBECS floor area:')
        for bldg_type, scaling_factor in bldg_type_scale_factors.items():
            logger.info(f'--- {bldg_type}: {round(scaling_factor, 2)}')
            if scaling_factor > 1.3:
                wrn_msg = (f'The scaling factor for {bldg_type} is high, which indicates something unexpected '
                    'in the apportionment step, except for Healthcare where this is expected. Please review.')
                logger.warning(wrn_msg)
            elif scaling_factor < 0.6:
                wrn_msg = (f'The scaling factor for {bldg_type} is low, which indicates something unexpected '
                    'in the apportionment step. Please review.')
                logger.warning(wrn_msg)

        # Here are the 'nominal' weights from Sampling V2 implementation (EUSS 2024 R2 on):
        # TODO Add weights here

        # Scale the allocated weights to match CBECS
        self.building_type_weights = bldg_type_scale_factors
        cbecs_weights = pl.LazyFrame({self.BLDG_TYPE: bldg_type_scale_factors.keys(), 'cbecs_weight': bldg_type_scale_factors.values()})
        alloc_wts_scaled = baseline_allocated_weights.clone()
        alloc_wts_scaled = alloc_wts_scaled.join(cbecs_weights, on=pl.col(self.BLDG_TYPE))
        alloc_wts_scaled = alloc_wts_scaled.with_columns((pl.col(self.BLDG_WEIGHT) * pl.col('cbecs_weight')).alias(self.BLDG_WEIGHT))
        alloc_wts_scaled = alloc_wts_scaled.drop(self.BLDG_TYPE, 'cbecs_weight')
        alloc_wts_scaled = alloc_wts_scaled.collect()

        # Cache to disk
        file_name = f'cached_ComStock_alloc_wts_scaled_to_cbecs.parquet'
        file_path = f'{self.output_dir["fs_path"]}/{file_name}'
        logger.info(f'Caching allocated weights scaled to CBECS for upgrade to: {file_path}')
        if isinstance(self.output_dir['fs'], s3fs.S3FileSystem):
            file_path = f's3://{file_path}'
        with self.output_dir['fs'].open(file_path, "wb") as f:
            alloc_wts_scaled.write_parquet(f)

        assert isinstance(cbecs.data, pd.DataFrame)
        cbecs.data = pl.from_pandas(cbecs.data).lazy()
        assert isinstance(cbecs.data, pl.LazyFrame)
        self.CBECS_WEIGHTS_APPLIED = True
        return bldg_type_scale_factors

    def get_allocated_weights(self):
        # Read from cache
        file_name = f'cached_ComStock_alloc_wts.parquet'
        file_path = f'{self.output_dir["fs_path"]}/{file_name}'
        if isinstance(self.output_dir['fs'], s3fs.S3FileSystem):
            file_path = f's3://{file_path}'
        if not self.output_dir['fs'].exists(file_path):
            raise Exception(f"{file_path} does not exist. Ensure create_allocated_weights has been called previously.")
        alloc_wts = pl.scan_parquet(file_path, storage_options=self.output_dir['storage_options'])

        # Join on the missing PUMA ID
        # TODO this should be done in the initial fkt creation; remove once fixed
        geo_cols = {
            'nhgis_tract_gisjoin': self.TRACT_ID,
            'nhgis_puma_gisjoin': self.PUMA_ID,
        }
        geospatial_data_path = os.path.join(self.truth_data_dir, self.geospatial_lookup_file_name)
        geospatial_data = pl.scan_csv(geospatial_data_path, infer_schema_length=None)
        geospatial_data = geospatial_data.select(list(geo_cols.keys()))
        geospatial_data = geospatial_data.rename(geo_cols)
        # Cast tract column from Categorical to String for joining
        alloc_wts = alloc_wts.with_columns(
            pl.col(self.TRACT_ID).cast(pl.String)
        )
        alloc_wts = alloc_wts.join(geospatial_data, on=self.TRACT_ID)

        return alloc_wts

    def get_allocated_weights_scaled_to_cbecs_for_upgrade(self, upgrade_id):
        # Ensure this is a valid upgrade ID
        avail_up_ids = pl.Series(self.data.select(pl.col(self.UPGRADE_ID)).unique().collect()).to_list()
        if upgrade_id not in avail_up_ids:
            raise Exception(f"Requested upgrade_id={upgrade_id} not in self.data. Choose from: {avail_up_ids}")

        # Read from cache
        file_name = f'cached_ComStock_alloc_wts_scaled_to_cbecs.parquet'
        file_path = f'{self.output_dir["fs_path"]}/{file_name}'
        if isinstance(self.output_dir['fs'], s3fs.S3FileSystem):
            file_path = f's3://{file_path}'
        if not self.output_dir['fs'].exists(file_path):
            raise Exception(f"{file_path} does not exist. Ensure create_allocated_weights_scaled_to_cbecs has been called previously.")
        alloc_wts = pl.scan_parquet(file_path, storage_options=self.output_dir['storage_options'])

        # Add the upgrade ID to the allocated weights
        alloc_wts = alloc_wts.with_columns([
                pl.lit(upgrade_id).cast(pl.Int64).alias(self.UPGRADE_ID)
            ])

        return alloc_wts

    # Superset of columns used by all plotting methods
    def plotting_columns(self):
        pcs = []

        # Universal
        pcs += [self.UPGRADE_APPL, self.UPGRADE_NAME, self.BLDG_ID, self.CZ_ASHRAE, self.DATASET, self.BLDG_WEIGHT]
        pcs += [self.col_name_to_weighted(c, new_units=UnitsMixin.UNIT.ENERGY.TBTU) for c in self.COLS_ENDUSE_ANN_ENGY]
        pcs += [self.col_name_to_weighted(c, new_units=UnitsMixin.UNIT.ENERGY.TBTU) for c in self.COLS_GROCERY_REFRIG_DEFROST_ENDUSE]
        pcs += [self.col_name_to_weighted(c, UnitsMixin.UNIT.MASS.CO2E_MMT) for c in self.GHG_FUEL_COLS]

        cols = self.COLS_UTIL_BILLS + ['out.utility_bills.electricity_bill_max..usd', 'out.utility_bills.electricity_bill_min..usd']
        pcs += [self.col_name_to_weighted(c, UnitsMixin.UNIT.CURRENCY.BILLION_USD) for c in cols]

        # pv
        cols = self.COLS_GEN_ANN_ENGY
        pcs += [self.col_name_to_weighted(col_name=c, new_units=UnitsMixin.UNIT.ENERGY.TBTU) for c in cols]

        # plot_floor_area_and_energy_totals
        cols = [self.ANN_TOT_ENGY_KBTU, self.ANN_TOT_ELEC_KBTU, self.ANN_TOT_GAS_KBTU]
        pcs += [self.col_name_to_weighted(col_name=c, new_units=UnitsMixin.UNIT.ENERGY.TBTU) for c in cols]
        pcs += [self.col_name_to_weighted(col_name=self.FLR_AREA), self.CEN_DIV, self.BLDG_TYPE, self.VINTAGE]

        # plot_eui_boxplots
        pcs += list(map(self.col_name_to_eui, [self.ANN_TOT_ENGY_KBTU, self.ANN_TOT_ELEC_KBTU, self.ANN_TOT_GAS_KBTU]))
        pcs += [self.col_name_to_weighted(self.FLR_AREA)]

        cols = self.COLS_ENDUSE_ANN_ENGY + self.COLS_TOT_ANN_ENGY
        pcs += [self.col_name_to_savings(self.col_name_to_eui(c)) for c in cols]
        pcs += [self.col_name_to_percent_savings(c, UnitsMixin.UNIT.DIMLESS.PERCENT) for c in cols]

        cols = [self.UTIL_BILL_TOTAL_MEAN] + self.COLS_UTIL_BILLS
        pcs += [self.col_name_to_savings(self.col_name_to_area_intensity(c)) for c in cols]
        pcs += [self.col_name_to_percent_savings(self.col_name_to_weighted(c), UnitsMixin.UNIT.DIMLESS.PERCENT) for c in cols]

        pcs += [self.col_name_to_savings(self.col_name_to_eui(self.ANN_TOT_ENGY_KBTU)),
                                         self.col_name_to_percent_savings(self.ANN_TOT_ENGY_KBTU, UnitsMixin.UNIT.DIMLESS.PERCENT)]

        # plot_qoi_timing, plot_qoi_max_use, plot_qoi_min_use
        pcs += self.QOI_MAX_DAILY_TIMING_COLS
        pcs += self.QOI_MAX_USE_COLS_NORMALIZED
        pcs += self.QOI_MIN_USE_COLS_NORMALIZED
        pcs += self.QOI_MAX_USE_COLS
        pcs += self.QOI_MIN_USE_COLS

        # plot_energy_rate_boxplots
        # pcs += [self.col_name_to_energy_rate(c) for c in [self.UTIL_BILL_ELEC, self.UTIL_BILL_GAS]]  # Disabled in plotting

        # plot_measure_savings_distributions_by_hvac_system_type
        pcs += [self.HVAC_SYS]

        # plot_unmet_hours
        pcs += list(set(self.UNMET_HOURS_COLS))

        # Reduce down to the unique set
        pcs = list(set(pcs))
        pcs.sort()

        return pcs

    def create_plotting_lazyframe(self):

        # Get list of upgrade IDs
        upgrade_ids = pl.Series(self.data.select(pl.col(self.UPGRADE_ID)).unique().collect()).to_list()
        upgrade_ids.sort()

        # Get the simulation outputs and allocated weights for the baseline
        base_sim_outs = self.data.filter((pl.col(self.UPGRADE_ID) == 0))
        base_alloc_wts = self.get_allocated_weights_scaled_to_cbecs_for_upgrade(0)

        # Add utility bills to the allocated weights
        base_alloc_wts_plus_bills = self.get_allocated_weights_plus_util_bills_for_upgrade(0)

        # Create an aggregation for each upgrade
        up_agg_paths = []
        agg_cols = [self.CZ_ASHRAE, self.CEN_DIV]
        for upgrade_id in upgrade_ids:

            # Get the simulation outputs and allocated weights for this upgrade
            up_sim_outs = self.data.filter((pl.col(self.UPGRADE_ID) == upgrade_id))
            up_alloc_wts = self.get_allocated_weights_scaled_to_cbecs_for_upgrade(upgrade_id)

            # Add utility bills to the allocated weights
            up_alloc_wts_plus_bills = self.get_allocated_weights_plus_util_bills_for_upgrade(upgrade_id)

            # Filter to this geography, downselect columns, create savings columns, and downselect columns
            wtd_agg_outs = self.create_weighted_aggregate_output(up_alloc_wts_plus_bills,
                                                                up_sim_outs,
                                                                base_alloc_wts_plus_bills,
                                                                geography_filters={},
                                                                geographic_aggregation_levels=agg_cols,
                                                                column_downselection='detailed')

            # Select only columns needed for plotting
            available_cols = set(wtd_agg_outs.collect_schema().names())
            plot_cols = [c for c in self.plotting_columns() if c in available_cols]
            wtd_agg_outs = wtd_agg_outs.select(plot_cols)

            # Write data to parquet file, hive partition on upgrade to make later processing faster
            file_name = f'cached_ComStock_plotting_upgrade{upgrade_id}.parquet'
            upgrade_dir = f'{self.output_dir["fs_path"]}/cached_plotting_by_upgrade/upgrade={upgrade_id}'
            if isinstance(self.output_dir['fs'], s3fs.S3FileSystem):
                upgrade_dir = f's3://{upgrade_dir}'
            else:
                os.makedirs(upgrade_dir, exist_ok=True)
            file_path = f'{upgrade_dir}/{file_name}'
            logger.info(f'Caching plotting data to: {file_path}')
            wtd_agg_outs = wtd_agg_outs.collect()
            with self.output_dir['fs'].open(file_path, "wb") as f:
                wtd_agg_outs.write_parquet(f)
            up_agg_paths.append(file_path)

        # Scan plotting_data to create one huge LazyFrame
        self.plotting_data = pl.scan_parquet(up_agg_paths, hive_partitioning=True)
        if getattr(self, 'upgrade_aliases', False):
            # Figures only: the cache files above keep the publication names
            self.plotting_data = self.apply_upgrade_aliases(self.plotting_data)

        return self.plotting_data


    def get_allocated_weights_plus_util_bills_for_upgrade(self, upgrade_id):

        # Read from cache
        alloc_wts_bills_root = f'{self.output_dir["fs_path"]}/cached_allocated_weights_plus_bills'
        if isinstance(self.output_dir['fs'], s3fs.S3FileSystem):
            alloc_wts_bills_root = f's3://{alloc_wts_bills_root}'
        alloc_wts_bills_dir = f'{alloc_wts_bills_root}/upgrade={upgrade_id}'
        if not self.output_dir['fs'].exists(alloc_wts_bills_dir):
            raise Exception(f"{alloc_wts_bills_dir} does not exist. Ensure create_allocated_weights_plus_util_bills_for_upgrade has been called previously.")
        state_pqts = []
        # Every parquet file in the folder: upgrade<N>_<state>.parquet, or the longer
        # cached_allocated_weights_plus_bills_upgrade<N>_<state>.parquet of older caches
        pqt_glob = f'{alloc_wts_bills_dir}/**/*.parquet'
        for p in self.output_dir['fs'].glob(pqt_glob):
            if isinstance(self.output_dir['fs'], s3fs.S3FileSystem):
                state_pqts.append(f's3://{p}')
            else:
                state_pqts.append(p)
        logger.info(f'Reloading allocated weights plus bills from: {alloc_wts_bills_dir}')
        alloc_wts = pl.scan_parquet(state_pqts, hive_partitioning=True, storage_options=self.output_dir['storage_options'] )
        # Populate a dictionary of unweighted to weighted names to be used later
        # TODO figure out a way to avoid this
        cost_cols = (self.UTIL_ELEC_BILL_COSTS + self.COST_STATE_UTIL_COSTS + [self.UTIL_BILL_TOTAL_MEAN])
        for col in cost_cols:
            weighted_col_name = self.col_name_to_weighted(col, self.weighted_utility_units)
            self.unweighted_weighted_map.update({col: weighted_col_name})
        self.unweighted_weighted_map.update({self.UTIL_ELEC_BILL_NUM_BILLS: self.col_name_to_weighted(self.UTIL_ELEC_BILL_NUM_BILLS)})

        # Join on the missing PUMA ID
        # TODO this should be done in the initial fkt creation; remove once fixed
        geo_cols = {
            'nhgis_tract_gisjoin': self.TRACT_ID,
            'nhgis_puma_gisjoin': self.PUMA_ID,
        }
        geospatial_data_path = os.path.join(self.truth_data_dir, self.geospatial_lookup_file_name)
        geospatial_data = pl.scan_csv(geospatial_data_path, infer_schema_length=None)
        geospatial_data = geospatial_data.select(list(geo_cols.keys()))
        geospatial_data = geospatial_data.rename(geo_cols)
        # Cast tract column from Categorical to String for joining
        alloc_wts = alloc_wts.with_columns(
            pl.col(self.TRACT_ID).cast(pl.String)
        )
        alloc_wts = alloc_wts.join(geospatial_data, on=self.TRACT_ID)

        return alloc_wts

    def create_allocated_weights_plus_util_bills(self, upgrade_ids=None, reuse=True):
        """create_allocated_weights_plus_util_bills_for_upgrade for every upgrade (default: all
        the run processes), in worker processes when the machine has room for them
        (comstockpostproc.parallel). Returns {upgrade_id: cache folder}."""
        if upgrade_ids is None:
            upgrade_ids = self.upgrade_ids_to_process
        done = parallel.run_per_upgrade(
            self, 'create_allocated_weights_plus_util_bills_for_upgrade',
            [(u, dict(reuse=reuse)) for u in upgrade_ids], label='bills')
        folders = {}
        for upgrade_id, (folder, umap) in done.items():
            # The bill columns every upgrade's step names, as the loop left them
            if umap is not self.unweighted_weighted_map:
                self.unweighted_weighted_map.update(umap)
            folders[upgrade_id] = folder
        return folders

    def export_metadata_and_annual_results(self, geo_exports, upgrade_ids=None, output_dir=None):
        """export_metadata_and_annual_results_for_upgrade for every upgrade (default: all the run
        processes), in worker processes when the machine has room for them (comstockpostproc.parallel)."""
        if upgrade_ids is None:
            upgrade_ids = self.upgrade_ids_to_process
        done = parallel.run_per_upgrade(
            self, 'export_metadata_and_annual_results_for_upgrade',
            [(u, dict(geo_exports=geo_exports, output_dir=output_dir)) for u in upgrade_ids],
            label='export')
        parallel.keep_map_of_last(self, done)

    def create_allocated_weights_plus_util_bills_for_upgrade(self, upgrade_id, reuse=True):
        """Weights plus utility bills for one upgrade, cached in output/ComStock <version>/
        cached_allocated_weights_plus_bills/upgrade=<id>/. reuse=True reloads that folder when it was
        built from the run's current stock allocation and rebuilds it otherwise; reuse=False rebuilds it
        regardless (the bills code or its inputs changed)."""

        # Ensure this is a valid upgrade ID
        avail_up_ids = pl.Series(self.data.select(pl.col(self.UPGRADE_ID)).unique().collect()).to_list()
        if upgrade_id not in avail_up_ids:
            raise Exception(f"Requested simulation outputs for upgrade_id={upgrade_id} not in self.data. Choose from: {avail_up_ids}")

        # Add the upgrade ID to the fkt, which is identical for every upgrade
        sim_outs = self.data.clone()
        sim_outs = sim_outs.filter((pl.col(self.UPGRADE_ID) == upgrade_id))

        sim_outs = self.get_sim_outs_for_upgrade(upgrade_id)
        alloc_wts = self.get_allocated_weights_scaled_to_cbecs_for_upgrade(upgrade_id)

        # If the cached file already exists, scan and return
        alloc_wts_bills_root = f'{self.output_dir["fs_path"]}/cached_allocated_weights_plus_bills'
        if isinstance(self.output_dir['fs'], s3fs.S3FileSystem):
            alloc_wts_bills_root = f's3://{alloc_wts_bills_root}'
        alloc_wts_bills_dir = f'{alloc_wts_bills_root}/upgrade={upgrade_id}'
        if not reuse and self.output_dir['fs'].exists(alloc_wts_bills_dir):
            logger.info(f'Rebuilding the bills for upgrade {upgrade_id} (reuse=False): removing {alloc_wts_bills_dir}')
            self.output_dir['fs'].rm(alloc_wts_bills_dir, recursive=True)
        if self.output_dir['fs'].exists(alloc_wts_bills_dir) and not isinstance(self.output_dir['fs'], s3fs.S3FileSystem):
            # The bills come from the results too: replaced results make them stale, the same
            # rule the cached simulation outputs follow (simulation_outputs_cache).
            results = self.results_files().get(int(upgrade_id))
            built = [os.path.getmtime(p) for p in glob.glob(f'{alloc_wts_bills_dir}/**/*.parquet', recursive=True)]
            if results and built and os.path.getmtime(results) > min(built):
                logger.warning(f'{alloc_wts_bills_dir} is older than {os.path.basename(results)}: '
                               f'rebuilding the bills for upgrade {upgrade_id}')
                self.output_dir['fs'].rm(alloc_wts_bills_dir, recursive=True)
        if self.output_dir['fs'].exists(alloc_wts_bills_dir):
            # The bills are derived from the stock allocation. A folder built from
            # another draw, or before draws carried an id, is rebuilt rather than
            # reused: inherited, it would carry the old weights into the export.
            marker = allocation.read_marker(alloc_wts_bills_dir, self.output_dir['fs'])
            if not allocation.derived_is_current(marker, self.allocation_id):
                logger.warning(f'{alloc_wts_bills_dir} was built from allocation '
                               f'{marker or "(unmarked)"} and the run now uses '
                               f'{self.allocation_id}: rebuilding the bills for upgrade {upgrade_id}')
                self.output_dir['fs'].rm(alloc_wts_bills_dir, recursive=True)
        if self.output_dir['fs'].exists(alloc_wts_bills_dir):
            state_pqts = []
            # Every parquet file in the folder, older caches' longer file names included
            pqt_glob = f'{alloc_wts_bills_dir}/**/*.parquet'
            for p in self.output_dir['fs'].glob(pqt_glob):
                if isinstance(self.output_dir['fs'], s3fs.S3FileSystem):
                    state_pqts.append(f's3://{p}')
                else:
                    state_pqts.append(p)
            if state_pqts:
                logger.info(f'Reloading allocated weights plus bills from: {alloc_wts_bills_dir}')
                alloc_wts = pl.scan_parquet(state_pqts, hive_partitioning=True, storage_options=self.output_dir['storage_options'] )
                # Populate a dictionary of unweighted to weighted names to be used later
                # TODO figure out a way to avoid this
                cost_cols = (self.UTIL_ELEC_BILL_COSTS + self.COST_STATE_UTIL_COSTS + [self.UTIL_BILL_TOTAL_MEAN])
                for col in cost_cols:
                    weighted_col_name = self.col_name_to_weighted(col, self.weighted_utility_units)
                    self.unweighted_weighted_map.update({col: weighted_col_name})
                self.unweighted_weighted_map.update({self.UTIL_ELEC_BILL_NUM_BILLS: self.col_name_to_weighted(self.UTIL_ELEC_BILL_NUM_BILLS)})
                return alloc_wts_bills_dir
            else:
                logger.info(f"No cached parquet files were found in {alloc_wts_bills_dir}")

        # The file does not exist. Create, cache, scan, and return.
        logger.info(f'Creating allocated weights plus bills for upgrade {upgrade_id}')

        # The allocated weights have a tract for each building
        # Assign the EIA Utility ID for each building based on this tract
        tract_to_util_file_path = os.path.join(self.truth_data_dir, self.tract_to_util_map_file_name)
        tract_to_util_map = pl.scan_csv(tract_to_util_file_path)
        utility_bills_join.assert_unique_on(tract_to_util_map, [self.TRACT_ID], tract_to_util_file_path)
        n_alloc_rows = alloc_wts.select(pl.len()).collect().item()
        alloc_wts = alloc_wts.join(tract_to_util_map, on=self.TRACT_ID, how='left')

        # Get the utility bills by EIA ID from the simulation outputs.
        # This column includes the utility bills calculated for all possible
        # locations each simulation output could be allocated to, one row per
        # building, utility and state (a utility serving several states of the
        # sampling region has a bill for each).
        # Include building floor area for utility cost intenstity calcs.
        bills_info = {}
        util_bills_by_eia_id = utility_bills_join.electricity_bills_by_utility(
            sim_outs, self.BLDG_ID, self.UTIL_BILL_ELEC_RESULTS, self.UTIL_BILL_EIA_ID,
            self.UTIL_ELEC_BILL_VALS, self.SAMPLING_REGION, self.UTIL_BILL_STATE_ELEC_RESULTS,
            keep_cols=[self.FLR_AREA], info=bills_info)
        util_bills_by_eia_id, bills_join_keys = utility_bills_join.bills_join_keys(
            util_bills_by_eia_id, self.BLDG_ID, self.UTIL_BILL_EIA_ID, self.STATE_ABBRV)
        utility_bills_join.assert_unique_on(util_bills_by_eia_id, bills_join_keys, 'Electricity bills by utility')
        bills_info['n_bldg_utility_states_without_in_state_tariff'] = utility_bills_join.check_rows_find_their_state(
            alloc_wts, util_bills_by_eia_id, bills_join_keys, bills_info['bill_state_source'])

        # Join the utility bills onto each building based on utility ID and state
        alloc_wts = alloc_wts.join(util_bills_by_eia_id, on=bills_join_keys, how='left')

        # Rows without a utility bill (billed at the state average below) got no floor area from
        # the bills frame; take it from the simulation outputs, so every row carries its building's
        # area and the bill intensities downstream are defined for state-average rows too
        bldg_area = sim_outs.select(self.BLDG_ID, pl.col(self.FLR_AREA).alias('_bldg_area'))
        utility_bills_join.assert_unique_on(bldg_area, [self.BLDG_ID], 'Simulation outputs floor area')
        alloc_wts = (alloc_wts.join(bldg_area, on=self.BLDG_ID, how='left')
                     .with_columns(pl.coalesce(pl.col(self.FLR_AREA), pl.col('_bldg_area')).alias(self.FLR_AREA))
                     .drop('_bldg_area'))

        # Loop through each fuel and assign state-level bills to each building
        for col_state_util_result, col_state_util_bill in dict(zip(self.COLS_STATE_UTIL_RESULTS, self.COST_STATE_UTIL_COSTS)).items():

            # Get the utility bills data for this fuel.
            # This column includes the utility bills calculated for all possible
            # states each simulation output could be allocated to.
            util_bills_by_state = sim_outs.select(
                [self.BLDG_ID, col_state_util_result]
            )

            # Cast utility data column from Categorical back to String
            util_bills_by_state = util_bills_by_state.with_columns(
                pl.col(col_state_util_result).cast(pl.String)
            )
            collect_tstart = datetime.datetime.now()
            util_bills_by_state = util_bills_by_state.collect().lazy()
            collect_tend = datetime.datetime.now()
            elapsed_time = (collect_tend - collect_tstart).total_seconds()
            logger.info(f"Collect time for util_bills_by_state {col_state_util_bill}: {elapsed_time} seconds")

            # Create a new row for each Building ID x State combination
            util_bills_by_state = util_bills_by_state.with_columns(
                pl.col(col_state_util_result).str.strip_chars_start('|').str.strip_chars_end('|').str.split('|')
            ).explode(col_state_util_result)

            # Split the values into a temporary list column
            tsc = 'tsc'
            util_bills_by_state = util_bills_by_state.with_columns(
                pl.col(col_state_util_result).str.split(":").alias(tsc)
            )

            # Define column names based on  measure output
            # NOTE: Column name order must match the order in utility_bills/measure.rb!
            new_util_columns = [self.STATE_ABBRV, col_state_util_bill]
            util_bills_by_state = util_bills_by_state.with_columns(
                pl.col(tsc).list.to_struct("max_width", new_util_columns)
            ).unnest(tsc)
            # NOTE: need to do this otherwise the lazyframe query optimization breaks down
            collect_tstart = datetime.datetime.now()
            util_bills_by_state = util_bills_by_state.collect().lazy()
            collect_tend = datetime.datetime.now()
            elapsed_time = (collect_tend - collect_tstart).total_seconds()
            logger.info(f"Collect time for util_bills_by_state {col_state_util_bill}: {elapsed_time} seconds")

            # Replace empty strings with nulls in the new columns
            util_bills_by_state = util_bills_by_state.with_columns(
                [pl.when(pl.col(new_col) == "")
                .then(None)
                .otherwise(pl.col(new_col))
                .alias(new_col)
                for new_col in new_util_columns]
            )

            # Convert the bill column dtype to integer
            util_bills_by_state = util_bills_by_state.with_columns(
                [pl.col(col_state_util_bill).cast(pl.Int64)]
            )

            # Join the utility bills onto each building based on state
            utility_bills_join.assert_unique_on(util_bills_by_state, [self.BLDG_ID, self.STATE_ABBRV], col_state_util_result)
            alloc_wts = alloc_wts.join(util_bills_by_state, on=[self.BLDG_ID, self.STATE_ABBRV], how='left')

        # The measure writes no natural gas, propane or fuel oil bill for a building that uses none
        # of that fuel, so the join leaves it null; that bill is $0.
        alloc_wts = alloc_wts.with_columns(
            [pl.col(c).fill_null(0) for c in [self.UTIL_STATE_AVG_GAS_COST, self.UTIL_STATE_AVG_PROP_COST, self.UTIL_STATE_AVG_FUEL_COST]]
        )

        # fill missing utility bill costs with state average.
        # The measure writes nothing for a utility when no URDB rate applies, so every statistic
        # is null on those rows. The state-average bill is annual kWh times the state price, with
        # no demand or fixed charge, so it fills the total and energy-charge statistics and the
        # demand and fixed charges are zero.
        # These are Python conditions on the column name, not polars expressions. Columns that
        # are neither a cost nor a label (num_bills) are left as parsed; the previous when/when
        # chain had no otherwise and replaced them with null.
        state_avg_bill_cols = ('out.utility_bills.electricity_bill_', 'out.utility_bills.electricity_energycharge_bill_')
        fill_exprs = []
        for column in self.UTIL_ELEC_BILL_VALS:
            if 'usd' in column:
                fill_value = pl.col(self.UTIL_STATE_AVG_ELEC_COST) if column.startswith(state_avg_bill_cols) else pl.lit(0)
                fill_exprs.append(pl.col(column).fill_null(fill_value).alias(column))
            elif 'label' in column:
                fill_exprs.append(pl.col(column).fill_null('state_average_rate').alias(column))
        alloc_wts = alloc_wts.with_columns(fill_exprs)

        alloc_wts = alloc_wts.with_columns(
            [pl.col(column).cast(pl.Int64) for column in self.UTIL_ELEC_BILL_COSTS + [self.UTIL_ELEC_BILL_NUM_BILLS]]
        )

        # Create combined utility column for mean electricity rate
        alloc_wts = alloc_wts.with_columns(pl.sum_horizontal(self.COLS_UTIL_BILLS).alias(self.UTIL_BILL_TOTAL_MEAN))

        # Calculate weighted utility bill columns based on the allocated weights
        conv_fact = self.conv_fact('usd', self.weighted_utility_units)
        cost_cols = (self.UTIL_ELEC_BILL_COSTS + self.COST_STATE_UTIL_COSTS + [self.UTIL_BILL_TOTAL_MEAN])
        for col in cost_cols:
            weighted_col_name = self.col_name_to_weighted(col, self.weighted_utility_units)
            self.unweighted_weighted_map.update({col: weighted_col_name})

        # Calculate weighted utility costs
        alloc_wts = alloc_wts.with_columns(
            [pl.col(col)
               .cast(pl.Int64)
               .mul(pl.col(self.BLDG_WEIGHT))
               .mul(conv_fact)
               .alias(self.col_name_to_weighted(col, self.weighted_utility_units))
               for col in cost_cols
            ]
        )

        # Calculate weighted number of bills TODO: do we want this?
        alloc_wts = alloc_wts.with_columns(
            pl.col(self.UTIL_ELEC_BILL_NUM_BILLS)
              .cast(pl.Int32)
              .mul(pl.col(self.BLDG_WEIGHT))
              .alias(self.col_name_to_weighted(self.UTIL_ELEC_BILL_NUM_BILLS))
        )
        # update name dict
        self.unweighted_weighted_map.update({self.UTIL_ELEC_BILL_NUM_BILLS: self.col_name_to_weighted(self.UTIL_ELEC_BILL_NUM_BILLS)})

        # get upgrade ID
        up_id_list = alloc_wts.select([pl.col(self.UPGRADE_ID)]).collect().get_column(self.UPGRADE_ID).unique().to_list()
        # should be a single value
        assert len(up_id_list) == 1
        upgrade_id = int(up_id_list[0])

        # Write to parquet file, hive partition on upgrade to make later processing faster
        if not isinstance(self.output_dir['fs'], s3fs.S3FileSystem):
            os.makedirs(alloc_wts_bills_dir, exist_ok=True)
        collect_tstart = datetime.datetime.now()
        alloc_wts = alloc_wts.collect()
        collect_tend = datetime.datetime.now()
        elapsed_time = (collect_tend - collect_tstart).total_seconds()
        logger.info(f"Collect time for upgrade {upgrade_id}: {elapsed_time} seconds")
        utility_bills_join.assert_row_count_preserved(n_alloc_rows, alloc_wts.height, f'The utility bills joins for upgrade {upgrade_id}')
        alloc_wts = alloc_wts.drop('upgrade')  # upgrade column will be read from hive partition dir name
        logger.info(f'Caching allocated weights plus bills for upgrade {upgrade_id} to: {alloc_wts_bills_dir}')
        # Cache by state to enable faster reading
        state_pqts = []
        for state_abbv, state_alloc_wts in alloc_wts.group_by(self.STATE_ABBRV):
            state_abbv = state_abbv[0]
            # Short name: the folders above already say what it is, and the whole path must stay under
            # Windows' 260 characters. A rebuild removes the upgrade folder first, so old and new names
            # never sit side by side.
            cached_file_name = f'upgrade{upgrade_id}_{state_abbv}.parquet'
            logger.info(f'Caching {cached_file_name}')
            alloc_wts_bills_state_dir = f'{alloc_wts_bills_dir}/{self.STATE_ABBRV}={state_abbv}'
            if not isinstance(self.output_dir['fs'], s3fs.S3FileSystem):
                os.makedirs(alloc_wts_bills_state_dir, exist_ok=True)
            state_alloc_wts = state_alloc_wts.drop(self.STATE_ABBRV) # state column will be read from hive partition dir name
            cached_file_path = f'{alloc_wts_bills_state_dir}/{cached_file_name}'
            state_pqts.append(cached_file_path)
            with self.output_dir['fs'].open(cached_file_path, "wb") as f:
                state_alloc_wts.write_parquet(f)
        # Stamp the folder with the draw it was built from (see the check above).
        if self.allocation_id:
            allocation.write_marker(alloc_wts_bills_dir, self.allocation_id, self.output_dir['fs'])
        alloc_wts = pl.scan_parquet(state_pqts, hive_partitioning=True, storage_options=self.output_dir['storage_options'])
        logger.info(f"Utility bills for upgrade {upgrade_id}: states from {bills_info['bill_state_source']}, "
                    f"{bills_info['n_electricity_bills']:,} bills for {bills_info['n_buildings_with_bills']:,} buildings, "
                    f"{bills_info['n_bldg_utility_states_without_in_state_tariff']:,} building-utility-state "
                    f"combinations billed at the state average")

        return alloc_wts_bills_dir

    def aggregate_allocated_weights_to_geography(self,
                                                alloc_wts,
                                                geography_filters={},
                                                geographic_aggregation_levels=['in.nhgis_tract_gisjoin']):
        logger.info(f'Filtering allocated weights to: {geography_filters} and aggregating to: {geographic_aggregation_levels}')

        # Filter to specified geography
        if len(geography_filters) > 0:
            geo_filter_exprs = [(pl.col(k) == v) for k, v in geography_filters.items()]
            alloc_wts = alloc_wts.filter(geo_filter_exprs)

        # Get names of geography columns to group by
        geo_agg_cols = []
        if geographic_aggregation_levels != ['national']:
            geo_agg_cols = [pl.col(c) for c in geographic_aggregation_levels]

        # Get weighted utility bill columns to aggregate
        conv_fact = self.conv_fact('usd', self.weighted_utility_units)
        cost_cols = (self.UTIL_ELEC_BILL_COSTS + self.COST_STATE_UTIL_COSTS + [self.UTIL_BILL_TOTAL_MEAN])
        weighted_util_cols = [self.col_name_to_weighted(col, self.weighted_utility_units) for col in (cost_cols + [self.UTIL_ELEC_BILL_NUM_BILLS])]

        # Get the bill labels, only applicable at the tract level of aggregation
        bill_label_cols = []
        eia_id_cols = []
        if geographic_aggregation_levels == ['in.nhgis_tract_gisjoin']:
            bill_label_cols = self.UTIL_ELEC_BILL_LABEL
            eia_id_cols = [self.UTIL_BILL_EIA_ID]

        # Sum the weights and weighted utility bills by building IDs within each geography
        wtd_agg_outs = alloc_wts.select(
            [
                pl.col(self.BLDG_WEIGHT),
                pl.col(self.UPGRADE_ID),
                pl.col(self.BLDG_ID),
                pl.col(self.FLR_AREA)
            ]
            + geo_agg_cols
            + weighted_util_cols
            + cost_cols
            + [self.UTIL_ELEC_BILL_NUM_BILLS]
            + bill_label_cols
            + eia_id_cols
        ).group_by(
            [
                pl.col(self.UPGRADE_ID),
                pl.col(self.BLDG_ID)
            ]
            + geo_agg_cols
        ).agg(
            [
                pl.col([self.BLDG_WEIGHT] + weighted_util_cols).sum(),
                # The unweighted per-building bills and the rate count are averaged, weighted by
                # the allocated weights, not summed: apportionment can draw one model several times
                # in the same tract, so a sum multiplied the building's bill by its number of draws
                # (37% of 2025 R3 per-building rows were inflated by 1.5x or more). Within a tract
                # every draw shares one utility, so this is the building's exact bill; at county or
                # state level it is the weight-averaged bill across the tracts the model represents.
                *[
                    pl.when(pl.col(col).is_not_null().any())
                      .then((pl.col(col) * pl.col(self.BLDG_WEIGHT)).sum()
                            / (pl.col(self.BLDG_WEIGHT) * pl.col(col).is_not_null()).sum())
                      .otherwise(None)
                      .alias(col)
                    for col in cost_cols + [self.UTIL_ELEC_BILL_NUM_BILLS]
                ],
                pl.col([self.FLR_AREA] + bill_label_cols + eia_id_cols).first()
            ]
        )

        # Calculate as average 'unweighted' utility intensity, e.g. (sum of weighted bills) / (sum of weights * building area)
        wtd_agg_outs = wtd_agg_outs.with_columns(
            [pl.col(self.col_name_to_weighted(col, self.weighted_utility_units)) # sum of (utility cost per building * tract-level weights) in billion usd
               .truediv(
                   pl.col(self.FLR_AREA) # single building area
                     .mul(pl.col(self.BLDG_WEIGHT)) # sum of tract-level weights
                     .mul(conv_fact) # usd to billion usd
               )
               .alias(self.col_name_to_area_intensity(col))
            for col in cost_cols]
        )

        return wtd_agg_outs

    def baseline_aggregate_for_geography(self, base_alloc_wts, geography_filters, geographic_aggregation_levels):
        """Aggregate the baseline allocated weights, reusing the result across upgrades.

        Callers always pass the upgrade 0 allocated weights, which do not change for
        the life of the run, but export_metadata_and_annual_results_for_upgrade is
        invoked once per upgrade and would otherwise rebuild this from the tract-level
        data every time.

        Only the unfiltered case is cached. When geography_filters is set the caller is
        iterating first-level geographies at census tract resolution, where each entry
        would hold a tract-level frame and the cache would grow with every state.
        """
        if geography_filters:
            return self.aggregate_allocated_weights_to_geography(
                base_alloc_wts,
                geography_filters,
                geographic_aggregation_levels
            ).collect().lazy()

        cache_key = tuple(str(lvl) for lvl in geographic_aggregation_levels)
        base_agg_alloc_wts = self.base_agg_cache.get(cache_key)
        if base_agg_alloc_wts is None:
            logger.info(f'Aggregating baseline allocated weights for: {list(cache_key)}')
            base_agg_alloc_wts = self.aggregate_allocated_weights_to_geography(
                base_alloc_wts,
                geography_filters,
                geographic_aggregation_levels
            ).collect()
            self.base_agg_cache[cache_key] = base_agg_alloc_wts
        else:
            logger.info(f'Reusing cached baseline aggregate for: {list(cache_key)}')

        return base_agg_alloc_wts.lazy()

    def create_weighted_aggregate_output(self,
                                        up_alloc_wts,
                                        sim_outs,
                                        base_alloc_wts,
                                        geography_filters={},
                                        geographic_aggregation_levels=[],
                                        column_downselection=None):

        # Aggregate the upgrade's allocated weights for this geographic resolution.
        # Collecting is a deliberate materialization barrier, not a convenience. The
        # aggregate is small (one row per building x geography) but its source is the
        # tract-level allocated weights, which run to tens of millions of rows. Left
        # lazy, the savings math below references this frame from branches that polars
        # cannot common-subexpression across, so the tract-level scan and group_by get
        # replanned and re-executed once per reference.
        up_agg_alloc_wts = self.aggregate_allocated_weights_to_geography(
                                                up_alloc_wts,
                                                geography_filters,
                                                geographic_aggregation_levels
        ).collect().lazy()

        # Aggregate the baseline's allocated weights for this geographic resolution
        base_agg_alloc_wts = self.baseline_aggregate_for_geography(
                                                base_alloc_wts,
                                                geography_filters,
                                                geographic_aggregation_levels
        )

        # Get names of geography columns to group by
        geo_agg_cols = []
        if geographic_aggregation_levels != ['national']:
            geo_agg_cols = [pl.col(c) for c in geographic_aggregation_levels]

        # Calculate utility bill savings columns on the aggregate data
        up_agg_alloc_wts = self.add_weighted_utility_cost_savings_columns(up_agg_alloc_wts, base_agg_alloc_wts, geo_agg_cols)

        # Per-building dollar savings for the headline bills (the total bill, the mean-rate and state-average electricity
        # bills, and the natural gas, propane and fuel oil bills). Each plain bill is its intensity times the building's
        # floor area, so the dollar savings are the savings intensity times the floor area.
        up_agg_alloc_wts = up_agg_alloc_wts.with_columns([
            (pl.col(self.col_name_to_savings(self.col_name_to_area_intensity(col), None)) * pl.col(self.FLR_AREA))
            .alias(self.col_name_to_savings(col, None))
            for col in [self.UTIL_BILL_TOTAL_MEAN] + self.COLS_UTIL_BILLS + [self.UTIL_STATE_AVG_ELEC_COST]
        ])

        # Drop the raw string utility bill results columns from the simulation outputs
        sim_outs = sim_outs.drop(self.COLS_UTIL_BILL_RESULTS)

        # Join the aggregate allocated weights to the simulation outputs by building ID and upgrade ID
        logger.info("Joining the aggregated weights to simulation results")

        wtd_agg_outs = up_agg_alloc_wts.select(pl.all().exclude(self.FLR_AREA)).join(sim_outs, on=[pl.col(self.UPGRADE_ID), pl.col(self.BLDG_ID)])

        # remove utility cols from unweighted_weighted_map
        cost_cols = (self.UTIL_ELEC_BILL_COSTS + self.COST_STATE_UTIL_COSTS + [self.UTIL_BILL_TOTAL_MEAN])
        for col in (cost_cols + [self.UTIL_ELEC_BILL_NUM_BILLS]):
            self.unweighted_weighted_map.pop(col, None)

        logger.info("Calculating weighted energy savings columns")
        # Calculate the weighted columns
        wtd_agg_outs = self.add_weighted_area_energy_savings_columns(wtd_agg_outs)

        # Cast geography column from Categorical to String for joining
        wtd_agg_outs = wtd_agg_outs.with_columns(
            pl.col(geographic_aggregation_levels[0]).cast(pl.String)
        )

        # Add geospatial data columns based on most informative geography column
        wtd_agg_outs = self.add_geospatial_columns(wtd_agg_outs, geographic_aggregation_levels[0])
        if geographic_aggregation_levels == [self.TRACT_ID]:
            wtd_agg_outs = self.add_cejst_columns(wtd_agg_outs)
            wtd_agg_outs = self.add_ejscreen_columns(wtd_agg_outs)

        # Downselect and order columns
        logger.info(f"Downselecting columns using option: {column_downselection}")
        ordered_cols = self.reorder_columns(self.columns_for_export(wtd_agg_outs, column_downselection))
        wtd_agg_outs = wtd_agg_outs.select(ordered_cols)

        # Cast exported columns to the data types declared in the column definitions
        wtd_agg_outs = self.cast_columns_to_definitions(wtd_agg_outs)

        # Drop the dataset and completed_status columns
        # since these aren't useful to the target audience
        # TODO comstockpostproc should control these exports via comstock_column_definitions
        # droping_list = [comstock.DATASET, comstock.COMP_STATUS] + ['out.district_heating.interior_equipment.energy_consumption',
        #                                                             'out.district_heating.interior_equipment.energy_savings',
        #                                                             'out.district_heating.interior_equipment.energy_consumption_intensity',
        #                                                             'out.district_heating.interior_equipment.energy_savings_intensity',
        #                                                             'calc.enduse_group.district_heating.interior_equipment.energy_consumption..kwh',
        #                                                             'calc.percent_savings.district_heating.interior_equipment.energy_consumption..percent',
        #                                                             'calc.percent_savings.district_heating.interior_equipment.energy_consumption_intensity..percent',
        #                                                             'calc.weighted.district_heating.interior_equipment.energy_consumption..tbtu',
        #                                                             'calc.weighted.savings.district_heating.interior_equipment.energy_consumption..tbtu']
        # comstock.data = comstock.data.drop(droping_list)

        # List the final set of columns
        # logger.info('Final columns from create_geospatial_slice_of_metadata:')
        # for c in geo_data.columns:
        #     logger.info(c)

        # Return the LazyFrame for use by plotting, etc.
        assert isinstance(wtd_agg_outs, pl.LazyFrame)
        return wtd_agg_outs

    def write_geo_data_files(self, combos_to_write, n_parallel):
        """Write the queued geography files, in parallel only where that helps.

        Each combo carries a fully collected DataFrame that joblib has to pickle into
        a worker process, so the peak cost is roughly the frame plus the pickle buffer
        plus the worker's copy. The national_by_state export queues exactly one file,
        where that round trip buys nothing.
        """
        if not combos_to_write:
            return

        if len(combos_to_write) == 1:
            logger.info('Writing 1 file in process')
            write_tstart = datetime.datetime.now()
            write_geo_data(combos_to_write[0])
            logger.info(f"Write time: {(datetime.datetime.now() - write_tstart).total_seconds()} seconds")
            return

        n_jobs = MAX_WRITE_WORKERS if n_parallel < 0 else n_parallel
        n_jobs = min(n_jobs, len(combos_to_write))
        logger.info(f'Writing {len(combos_to_write)} files using {n_jobs} workers')
        write_tstart = datetime.datetime.now()
        with Parallel(n_jobs=n_jobs) as parallel:
            parallel(delayed(write_geo_data)(combo) for combo in combos_to_write)
        logger.info(f"Write time: {(datetime.datetime.now() - write_tstart).total_seconds()} seconds")

    def export_metadata_and_annual_results_for_upgrade(self, upgrade_id, geo_exports, n_parallel=-1, output_dir=None):
        # Use self.output_dir if output_dir is not specified
        if output_dir is None:
            output_dir = self.output_dir

        # # Define the geographic partitions to export (the published release set, as run by
        # # SightGlassDataProcessing telescope/comstock.py)
        # geo_exports = [
        # {'geo_top_dir': 'by_state_and_county',
        #     'partition_cols': {
        #         comstock.STATE_ABBRV: 'state',
        #         comstock.COUNTY_ID: 'county',
        #     },
        #     'aggregation_levels': [comstock.TRACT_ID],  # Full tract resolution: the per-building files
        #     'data_types': ['full', 'basic'],
        #     'file_types': ['csv', 'parquet'],
        # },
        # {'geo_top_dir': 'by_state_and_county',
        #     'partition_cols': {
        #         comstock.STATE_ABBRV: 'state',
        #         comstock.COUNTY_ID: 'county',
        #     },
        #     'aggregation_levels': [comstock.COUNTY_ID],  # Aggregated to county
        #     'data_types': ['full', 'basic'],
        #     'file_types': ['csv', 'parquet'],
        # },
        # {'geo_top_dir': 'national',
        #     'partition_cols': {},
        #     # One file for the country at building x state grain. The plain 'national' level
        #     # (one row per building) is not used and is not supported.
        #     'aggregation_levels': [comstock.STATE_ABBRV],
        #     'data_types': ['full', 'basic'],
        #     'file_types': ['csv', 'parquet'],
        # },
        # {
        #     'geo_top_dir': 'by_state',
        #     'partition_cols': {
        #         comstock.STATE_ABBRV: 'state'
        #     },
        #     'aggregation_levels': [comstock.STATE_ABBRV],
        #     'data_types': ['full', 'basic'],
        #     'file_types': ['csv', 'parquet'],
        # },
        # {'geo_top_dir': 'by_state_and_puma',
        #     'partition_cols': {
        #         comstock.STATE_ABBRV: 'state',
        #         comstock.PUMA_ID: 'puma',
        #     },
        #     'aggregation_levels': [comstock.PUMA_ID],
        #     'data_types': ['full', 'basic'],
        #     'file_types': ['csv', 'parquet'],
        # },
        # NOTE: data_types must be specified from most columns to fewest
        # AKA ['detailed', 'full', 'basic'] to work properly.

        # Export to all geographies
        logger.info(f'Exporting /metadata_and_annual_results and /metadata_and_annual_results_aggregates')
        tstart = datetime.datetime.now()
        for ge in geo_exports:
            ge_tstart = datetime.datetime.now()
            geo_top_dir = ge['geo_top_dir']
            partition_cols = ge['partition_cols']
            aggregation_levels = ge['aggregation_levels']
            data_types = ge['data_types']
            file_types = ge['file_types']
            geo_col_names = list(partition_cols.keys())
            logger.info(f'Exporting: {geo_top_dir} partitioned by: {geo_col_names}, aggregated to: {aggregation_levels}')

            # Get the unique set of combinations of all geography column partitions
            logger.debug('Get the unique set of combinations of all geography column partitions')
            if len(geo_col_names) == 0:
                geo_combos = pl.DataFrame({'geography': ['national']})
                first_geo_combos = pl.DataFrame({'geography': ['national']})
            else:
                alloc_wts = self.get_allocated_weights().clone()
                geo_combos = alloc_wts.select(geo_col_names).unique().collect()
                geo_combos = geo_combos.sort(by=geo_col_names)
                alloc_wts = self.get_allocated_weights().clone()
                first_geo_combos = alloc_wts.select(geo_col_names[0]).unique().collect()
                first_geo_combos = first_geo_combos.sort(by=geo_col_names[0])

            # Make a directory for the geography type
            full_geo_dir = f"{output_dir['fs_path']}/metadata_and_annual_results/{geo_top_dir}"
            output_dir['fs'].mkdirs(full_geo_dir, exist_ok=True)

            # Make a directory for each data type X file type combo
            if None in aggregation_levels:
                for data_type in data_types:
                    for file_type in file_types:
                        output_dir['fs'].mkdirs(f'{full_geo_dir}/{data_type}/{file_type}', exist_ok=True)

            # Make an aggregates directory for the geography type
            full_geo_agg_dir = f"{output_dir['fs_path']}/metadata_and_annual_results_aggregates/{geo_top_dir}"
            output_dir['fs'].mkdirs(full_geo_agg_dir, exist_ok=True)

            # Make a directory for each data type X file type combo
            for data_type in data_types:
                for file_type in file_types:
                    output_dir['fs'].mkdirs(f'{full_geo_agg_dir}/{data_type}/{file_type}', exist_ok=True)

            # Builds a file path for each aggregate based on name, file type, and aggregation level
            def get_file_path(full_geo_agg_dir, full_geo_dir, geo_prefixes, geo_levels, file_type, aggregation_level):
                # Start with either /metadata_and_annual_results or /metadata_and_annual_results_aggregates
                agg_level_dir = full_geo_agg_dir
                if aggregation_level == self.TRACT_ID:
                    agg_level_dir = full_geo_dir
                geo_level_dir = f'{agg_level_dir}/{data_type}/{file_type}'
                if len(geo_levels) > 0:
                    geo_level_dir = f'{geo_level_dir}/' + '/'.join(geo_levels)
                output_dir['fs'].mkdirs(geo_level_dir, exist_ok=True)
                file_name = f'upgrade{upgrade_id}'
                # Add geography prefix to filename
                if len(geo_prefixes) > 0:
                    geo_prefix = '_'.join(geo_prefixes)
                    file_name = f'{geo_prefix}_{file_name}'
                # Add aggregate suffix to filename
                if not aggregation_level == self.TRACT_ID:
                    file_name = f'{file_name}_agg'
                # Add data_type suffix to filename
                if data_type == 'basic':
                    file_name = f'{file_name}_{data_type}'
                # Add the filetype extension to filename
                file_name = f'{file_name}.{file_type}'
                # Write the file, depending on filetype
                file_path = f'{geo_level_dir}/{file_name}'

                return file_path

            # Get the allocated weights
            base_alloc_wts_plus_bills = self.get_allocated_weights_plus_util_bills_for_upgrade(0)

            # Get the simulation outputs and allocated weights for this upgrade
            up_sim_outs = self.data.filter((pl.col(self.UPGRADE_ID) == upgrade_id))

            # Add utility bills to the allocated weights
            up_alloc_wts_plus_bills = self.get_allocated_weights_plus_util_bills_for_upgrade(upgrade_id)

            # Write raw data and all aggregation levels
            for aggregation_level in aggregation_levels:
                logger.info(f'Starting aggregation_level: {aggregation_level}')

                # Start with the most expansive set of columns, the downselect later as-needed.
                if 'detailed' in data_types:
                    starting_downselect = 'detailed'
                elif 'full' in data_types:
                    starting_downselect = 'full'
                elif 'basic' in data_types:
                    starting_downselect = 'basic'

                # Handle census tract vs. larger geography aggregation differently because of memory usage
                if aggregation_level == self.TRACT_ID:
                    # Iterate by first level of geographic partitioning, collecting the DataFrame
                    # for this geography then writing files for all the sub-geographies within it.
                    for first_geo_combo in first_geo_combos.iter_rows(named=True):
                        fgc_tstart = datetime.datetime.now()
                        print('')
                        logger.info(f'Creating aggregates for: {first_geo_combo}')

                        # Get the filters for the first level geography
                        first_geo_filters = {}
                        for k, v in first_geo_combo.items():
                            if k == 'geography' and v == 'national':
                                continue
                            first_geo_filters[k] = v

                        # Collect the dataframe for the first level geography
                        agg_lvl_list = [aggregation_level] # TODO move handling of this inside create_geospatial_slice_of_metadata
                        if isinstance(aggregation_level, list):
                            agg_lvl_list = aggregation_level  # Pass list if a list is already supplied
                        wtd_agg_tstart = datetime.datetime.now()
                        wtd_agg_outs = self.create_weighted_aggregate_output(up_alloc_wts_plus_bills,
                                                                            up_sim_outs,
                                                                            base_alloc_wts_plus_bills,
                                                                            first_geo_filters,
                                                                            agg_lvl_list,
                                                                            starting_downselect)
                        logger.info(f"Weighted agg time for {first_geo_combo}: {(datetime.datetime.now() - wtd_agg_tstart).total_seconds()} seconds")
                        collect_tstart = datetime.datetime.now()
                        wtd_agg_outs = wtd_agg_outs.collect()
                        logger.info(f"Collect time for {first_geo_combo}: {(datetime.datetime.now() - collect_tstart).total_seconds()} seconds")

                        # Determine the column subset and order for each data type
                        ordered_cols = {data_type: self.reorder_columns(self.columns_for_export(wtd_agg_outs, data_type)) for data_type in data_types}

                        # Queue writes for each geography
                        combos_to_write = []
                        for geo_combo in geo_combos.iter_rows(named=True):
                            # print(f'geo_combo: {geo_combo}')

                            # Get the filters for the geography
                            geo_filters = {}
                            geo_levels = []
                            geo_prefixes = []
                            for k, v in geo_combo.items():
                                if k == 'geography' and v == 'national':
                                    continue
                                geo_filters[k] = v
                                geo_levels.append(f'{partition_cols[k]}={v}')
                                geo_prefixes.append(v)

                            # Skip geo_combos that aren't in this first-level partitioning. e.g. counties not in a state
                            first_level_geo_combo_val = list(first_geo_filters.values())[0]
                            geo_combo_val = list(geo_filters.values())[0]
                            if not geo_combo_val == first_level_geo_combo_val:
                                # logger.info(f'Skipping {geo_combo} because not in this partition ({geo_combo_val} != {first_level_geo_combo_val})')
                                continue

                            # Filter already-collected dataframe to specified geography
                            if len(geo_filters) > 0:
                                geo_filter_exprs = [(pl.col(k) == v) for k, v in geo_filters.items()]
                                geo_data = wtd_agg_outs.filter(geo_filter_exprs)
                            else:
                                geo_data = wtd_agg_outs

                            # Sort by building ID
                            geo_data = geo_data.sort(by=self.BLDG_ID)

                            # Queue write for each data type
                            for data_type in data_types:

                                # Downselect columns based on the data type
                                geo_data_for_data_type = geo_data.clone().select(ordered_cols[data_type])

                                # Queue write for all selected filetypes
                                for file_type in file_types:
                                    file_path = get_file_path(full_geo_agg_dir, full_geo_dir, geo_prefixes, geo_levels, file_type, aggregation_level)
                                    logger.debug(f"Queuing {file_path}")
                                    combo = (geo_data_for_data_type, output_dir, file_type, file_path)
                                    combos_to_write.append(combo)

                            self.create_and_export_long_loads_data(geo_data)
                        # Write the queued files
                        write_tstart = datetime.datetime.now()
                        self.write_geo_data_files(combos_to_write, n_parallel)
                        logger.info(f"Write time for {first_geo_combo}: {(datetime.datetime.now() - write_tstart).total_seconds()} seconds")
                        # # Attempting to avoid crashes
                        # wtd_agg_outs.clear()
                        # del to_write
                        # time.sleep(2)
                        # gc.collect()
                        logger.info(f"Total time for {first_geo_combo}: {(datetime.datetime.now() - fgc_tstart).total_seconds()} seconds")
                else:
                    # If there is any aggregation, collect a single dataframe with all geographies and savings columns
                    # Memory usage should work on most laptops
                    no_geo_filters = {}
                    agg_lvl_list = [aggregation_level] # TODO move handling of this inside create_geospatial_slice_of_metadata
                    if isinstance(aggregation_level, list):
                        agg_lvl_list = aggregation_level  # Pass list if a list is already supplied
                    wtd_agg_outs = self.create_weighted_aggregate_output(up_alloc_wts_plus_bills,
                                                                        up_sim_outs,
                                                                        base_alloc_wts_plus_bills,
                                                                        no_geo_filters,
                                                                        agg_lvl_list,
                                                                        starting_downselect)
                    collect_tstart = datetime.datetime.now()
                    wtd_agg_outs = wtd_agg_outs.collect()
                    logger.info(f"Collect time for {aggregation_level}: {(datetime.datetime.now() - collect_tstart).total_seconds()} seconds")
                    logger.info(f'There are {wtd_agg_outs.shape[0]:,} total rows at the aggregation level {aggregation_level}')

                    # Determine the column subset and order for each data type
                    ordered_cols = {data_type: self.reorder_columns(self.columns_for_export(wtd_agg_outs, data_type)) for data_type in data_types}

                    # Process each geography and downselect columns
                    combos_to_write = []
                    for geo_combo in geo_combos.iter_rows(named=True):
                        # print(f'geo_combo: {geo_combo}')

                        geo_filters = {}
                        geo_levels = []
                        geo_prefixes = []
                        for k, v in geo_combo.items():
                            if k == 'geography' and v == 'national':
                                continue
                            geo_filters[k] = v
                            geo_levels.append(f'{partition_cols[k]}={v}')
                            geo_prefixes.append(v)

                        # Filter already-collected dataframe to specified geography
                        if len(geo_filters) > 0:
                            geo_filter_exprs = [(pl.col(k) == v) for k, v in geo_filters.items()]
                            geo_data = wtd_agg_outs.filter(geo_filter_exprs)
                        else:
                            geo_data = wtd_agg_outs

                        # Sort by building ID
                        geo_data = geo_data.sort(by=self.BLDG_ID)

                        # Queue write for each data type
                        for data_type in data_types:

                            # Downselect columns further if appropriate
                            data_type_df = geo_data.clone().select(ordered_cols[data_type])

                            # Queue write for all selected filetypes
                            n_rows, n_cols = geo_data.shape
                            for file_type in file_types:
                                file_path = get_file_path(full_geo_agg_dir, full_geo_dir, geo_prefixes, geo_levels, file_type, aggregation_level)
                                logger.debug(f"Queuing {file_path}: n_cols = {n_cols:,}, n_rows = {n_rows:,}")
                                combo = (data_type_df, output_dir, file_type, file_path)
                                combos_to_write.append(combo)

                    # Write the queued files
                    write_tstart = datetime.datetime.now()
                    self.write_geo_data_files(combos_to_write, n_parallel)
                    logger.info(f"Write time for {aggregation_level}: {(datetime.datetime.now() - write_tstart).total_seconds()} seconds")

            ge_tend = datetime.datetime.now()
            logger.info(f'Finished exporting: {geo_top_dir}. ')
            logger.info(f'Partitioned by: {geo_col_names}')
            logger.info(f'Geographic aggregation levels: {aggregation_levels}')
            logger.info(f'Time elapsed: {(ge_tend - ge_tstart).total_seconds()} seconds')

        return f'Finished {geo_exports} for upgrade {upgrade_id} in {(datetime.datetime.now() - tstart).total_seconds()} seconds.'

    # ---- the stock allocation (the apportionment draw) as a file -------------------
    # See comstockpostproc.allocation. A run's weights come from one draw file; these
    # say where it is, whether a file fits this run, and which draw is in use.

    @property
    def allocation_path(self):
        """This run's own draw file: output/ComStock <v>/cached_ComStock_alloc_wts.parquet."""
        path = f'{self.output_dir["fs_path"]}/{allocation.FILE_NAME}'
        if isinstance(self.output_dir['fs'], s3fs.S3FileSystem):
            path = f's3://{path}'
        return path

    def sample_fingerprint(self):
        """(hash, rows) of this run's buildstock.csv; (None, None) when it is not on disk."""
        if self._sample_fingerprint is None:
            path = os.path.join(self.data_dir, self.buildstock_file_name)
            self._sample_fingerprint = (allocation.sample_fingerprint(path) if os.path.exists(path)
                                        else (None, None))
        return self._sample_fingerprint

    def allocation_status(self, apportionment: Apportion, path=None):
        """What a draw file is to this run -- missing, unverified (no provenance), stale
        (made for another estimate or sample) or valid -- without raising. `path` is
        another file to judge; the default is this run's own."""
        return allocation.status_of(path or self.allocation_path,
                                    estimate_version=apportionment.stock_estimation_version,
                                    bootstrap_coefficient=apportionment.bootstrap_coefficient,
                                    sample_hash=self.sample_fingerprint()[0],
                                    fs=None if path else self.output_dir['fs'])

    @property
    def allocation_id(self):
        """Identity of the draw this run's weights come from, read from the draw file
        when this object did not make or adopt it itself. None for a legacy draw
        (no provenance) or when there is no draw yet."""
        # An object made without __init__ (the utility-bills stage tests build one with
        # ComStock.__new__) has no allocation attribute yet: read that as "no draw yet".
        if getattr(self, 'allocation', None) is None:
            self.allocation = None
            try:
                if allocation.exists(self.allocation_path, self.output_dir['fs']):
                    self.allocation = allocation.read_provenance(self.allocation_path, self.output_dir['fs'])
            except Exception as exc:  # noqa: BLE001
                logger.warning(f'Could not read the provenance of {self.allocation_path}: {exc}')
        return self.allocation.allocation_id if self.allocation else None

    @property
    def allocation_summary(self):
        """The draw in use, for a dashboard manifest or a log: a plain dict, or None.

        When prepare_athena_tables found the run's Athena tables carrying ANOTHER
        draw and kept them (a published run this machine did not make), the record
        is the tables' draw, since that is what the dashboard reads."""
        tables = getattr(self, 'tables_allocation_id', None)
        if tables and tables != self.allocation_id:
            return {'allocation_id': tables, 'drawn_for': None, 'created': None,
                    'estimate_version': None, 'sample_hash': None, 'shared': None,
                    'n_models_drawn': None, 'reconciliation': None,
                    'note': "the run's Athena tables carry this allocation; this machine's draw "
                            f"({(self.allocation_id or 'none')[:8]}) differs and was not exported"}
        if self.allocation_id is None:
            return None
        p, r = self.allocation, self.allocation_reconciliation
        return {'allocation_id': p.allocation_id, 'drawn_for': p.drawn_for, 'created': p.created,
                'estimate_version': p.estimate_version, 'sample_hash': p.sample_hash,
                'shared': p.drawn_for != self.comstock_run_name,
                'n_models_drawn': p.n_models_drawn,
                'reconciliation': None if r is None else
                {'shared': r.shared, 'only_in_draw': r.only_in_draw, 'only_in_run': r.only_in_run}}

    def _adopt_allocation(self, apportionment: Apportion, base_sim_outs: pl.LazyFrame, source=None):
        """Check a draw against this run and make it this run's draw file.

        `source` None: this run's own file (reload_from_cache). A path: a draw made for
        another run on the same sample, or the file a published run was postprocessed
        with; it is copied into this run's folder with copied_from set, so the folder
        stays self-contained and get_allocated_weights() finds it. A legacy draw (no
        provenance) is refused: nothing can show it fits this run.
        """
        own = self.allocation_path
        fs_src = None if source is not None else self.output_dir['fs']
        src = str(source) if source is not None else own
        if not allocation.exists(src, fs_src):
            raise FileNotFoundError(
                f'Cannot find {src} to reload the stock allocation; set reload_from_cache=False to draw one.')
        prov = allocation.read_provenance(src, fs_src)
        if prov is None:
            raise allocation.AllocationError(
                f'{src} was written before draws carried provenance, so it cannot be checked against '
                f'{self.comstock_run_name}. Draw again (reload_from_cache=False) for a draw that can be '
                'reused and shared.')
        bad = allocation.mismatches(prov, estimate_version=apportionment.stock_estimation_version,
                                    bootstrap_coefficient=apportionment.bootstrap_coefficient,
                                    sample_hash=self.sample_fingerprint()[0])
        if bad:
            raise allocation.AllocationError(
                f'{src} does not fit {self.comstock_run_name}: ' + '; '.join(bad))
        run_ids = {int(i) for i in base_sim_outs.select(pl.col(self.BLDG_ID)).unique().collect()
                   .get_column(self.BLDG_ID).to_list()}
        rec = allocation.reconcile(allocation.draw_model_ids(src, fs_src, self.BLDG_ID), run_ids)
        if rec.shared == 0:
            raise allocation.AllocationError(
                f'{src} and {self.comstock_run_name} have no model in common; it cannot weight this run.')
        if src.replace('\\', '/') != own.replace('\\', '/'):
            logger.info(f'Copying the stock allocation {src} to {own}')
            prov = allocation.copy_allocation(src, own, prov, fs_src=fs_src, fs_dst=self.output_dir['fs'])
        self.allocation, self.allocation_reconciliation = prov, rec
        self.APPORTIONED = True
        logger.info(f'{self.comstock_run_name} uses {prov.describe()}: {rec.describe()}')

    def create_allocated_weights(self,
                                apportionment: Apportion,
                                base_sim_outs: pl.LazyFrame,
                                keep_n_per_apportionment_group=False,
                                reload_from_cache=False,
                                allocation_path=None,
                                weights=None):
        """Give this run its stock allocation: a model for every (bootstrapped) building
        in the estimate, with the weight that makes the model stand for it.

          weights            the templates' WEIGHTS setting, in place of the two below:
                             'auto' (reload_from_cache='auto') or a path or s3:// URL
                             (allocation_path). See allocation.weights_arguments.
          allocation_path    use THIS draw (local or s3://): one made for another run
                             on the same sample, or the one a published run was
                             postprocessed with, so plots made here match. Checked
                             against this run -- estimate, bootstrap coefficient and
                             sample fingerprint, AllocationError otherwise -- its
                             models reconciled and logged, then copied into this run's
                             folder with copied_from set.
          reload_from_cache  True: reuse this run's own draw, checked the same way (raises
                             when it is absent or does not fit). 'auto': reuse it when it
                             fits this run, draw otherwise -- what a driver that reruns
                             wants, since every draw changes the weights and so the bills
                             and the Athena tables that are built from them.
          neither            draw. The draw is random (np.random.choice), so two draws
                             differ model by model; the file carries provenance so it
                             can be reused and shared. See comstockpostproc.allocation.
        """
        # This function doesn't support already CBECS-weighted self.data - error out
        if self.CBECS_WEIGHTS_APPLIED:
            raise RuntimeError('Unable to apply apportionment weighting after CBECS weighting - reverse order.')

        if weights is not None:
            if reload_from_cache is not False or allocation_path is not None:
                raise ValueError('create_allocated_weights: give weights= or reload_from_cache/allocation_path, not both')
            how = allocation.weights_arguments(weights)
            reload_from_cache = how.get('reload_from_cache', False)
            allocation_path = how.get('allocation_path')

        # Path to cached allocated weights file
        fkt_file_path = self.allocation_path
        if reload_from_cache == 'auto' and allocation_path is None:
            status = self.allocation_status(apportionment)
            reload_from_cache = status.state == 'valid'
            logger.info(f'{self.comstock_run_name}: own stock allocation is {status.describe()}; '
                        f'{"reusing it" if reload_from_cache else "drawing"}')
        if reload_from_cache or allocation_path is not None:
            # fkt creation is non-deterministic, so recreating it results in a different set of models
            # being used, which is an issue if postprocessing is stopped and restarted, and which makes
            # two runs on one sample differ where no model changed. A draw is reused only after
            # _adopt_allocation has checked that it fits this run.
            self._adopt_allocation(apportionment, base_sim_outs, source=allocation_path)
            logger.info(f'Reloading fkt from: {fkt_file_path}')
            self.fkt = pl.scan_parquet(fkt_file_path, storage_options=self.output_dir['storage_options'])

            # Join on the missing PUMA ID
            # TODO this should be done in the initial fkt creation; remove once fixed (in 3 places)
            geo_cols = {
                'nhgis_tract_gisjoin': self.TRACT_ID,
                'nhgis_puma_gisjoin': self.PUMA_ID,
            }
            file_path = os.path.join(self.truth_data_dir, self.geospatial_lookup_file_name)
            geospatial_data = pl.read_csv(file_path, columns=list(geo_cols.keys()), infer_schema_length=None)
            geospatial_data = geospatial_data.rename(geo_cols)
            geospatial_data = geospatial_data.lazy()
            self.fkt = self.fkt.join(geospatial_data, on=self.TRACT_ID)
        else:
            # Pull the columns required to do the matching plus the annual energy total as a safety blanket
            # TODO this is a superset for convienience - slim down later
            geog_cols = [self.TRACT_ID_AS_SIM, self.COUNTY_ID_AS_SIM, self.STATE_ID_AS_SIM, self.CEN_DIV_AS_SIM, self.CZ_ASHRAE_AS_SIM]
            other_cols = [self.BLDG_ID, self.SAMPLING_REGION, self.BLDG_TYPE, self.HVAC_SYS,
                          self.SH_FUEL, self.SIZE_BIN, self.FLR_AREA, self.TOT_EUI]
            csdf = base_sim_outs.select(pl.col(other_cols + geog_cols))

            # Rename the as-simulated geography columns
            geog_aliases = {
                self.TRACT_ID_AS_SIM: self.TRACT_ID,
                self.COUNTY_ID_AS_SIM: self.COUNTY_ID,
                self.STATE_ID_AS_SIM: self.STATE_ID,
                self.CEN_DIV_AS_SIM: self.CEN_DIV,
                self.CZ_ASHRAE_AS_SIM: self.CZ_ASHRAE,
            }
            csdf = csdf.rename(geog_aliases)

            # raise Exception(f"columns in base_sim_outs are {list(base_sim_outs.columns)} and we are looking for {list([self.BLDG_ID, self.STATE_ID, self.COUNTY_ID, self.TRACT_ID, self.SAMPLING_REGION, self.CZ_ASHRAE, self.BLDG_TYPE, self.HVAC_SYS, self.SH_FUEL, self.SIZE_BIN, self.FLR_AREA, self.TOT_EUI, self.CEN_DIV])}")

            # If anything in this selection is null we're smoked so check twice and fail never
            null_total = csdf.null_count().collect().select(pl.sum_horizontal(pl.all())).to_series().sum()
            if null_total != 0:
                raise RuntimeError('Null data appears in the apportionment truth data polars frame. Please resolve')

            # Cast building type to String
            csdf = csdf.with_columns(pl.col(self.BLDG_TYPE).cast(pl.String))

            # Cast sqft to int32
            csdf = csdf.with_columns(pl.col(self.FLR_AREA).cast(pl.Int32))

            # Create the joined hvac system type and fuel type variable used for sampling bin generation and processing
            csdf = csdf.with_columns(
                pl.concat_str([pl.col(self.HVAC_SYS), pl.col(self.SH_FUEL)], separator='_').alias('hvac_and_fueltype')
            )

            # Create a apportionment group id which will be shared for iteration by both the target (apportionment data) and
            # domain (csdf data).
            # TODO make the apportionment data object a lazy df nativly
            APPO_GROUP_ID = 'appo_group_id'
            apportionment.data.loc[:, 'hvac_and_fueltype'] = apportionment.data.loc[:, 'system_type'] + '_' + apportionment.data.loc[:, 'heating_fuel']
            appo_group_df = apportionment.data.copy(deep=True).loc[
                :, ['sampling_region', 'building_type', 'size_bin', 'hvac_and_fueltype']
            ]
            appo_group_df = appo_group_df.drop_duplicates(keep='first').sort_values(
                by=['sampling_region', 'building_type', 'size_bin', 'hvac_and_fueltype']
            ).reset_index(drop=True).reset_index(names=APPO_GROUP_ID)
            appo_group_df = pl.DataFrame(appo_group_df).lazy()

            # Join apportionment group id into comstock data
            csdf = csdf.join(
                appo_group_df,
                left_on=[self.SAMPLING_REGION, self.BLDG_TYPE, self.SIZE_BIN, 'hvac_and_fueltype'],
                right_on=['sampling_region', 'building_type', 'size_bin', 'hvac_and_fueltype']
            )
            if csdf.select(pl.col(APPO_GROUP_ID).is_null().any()).collect().item() != False:
                raise RuntimeError('Not all combinations of sampling region, bt, and size bin could be matched.')

            # Join apportionment group id into comstock data
            tdf = pl.DataFrame(apportionment.data.copy(deep=True)).lazy()
            tdf = tdf.join(appo_group_df, on=['sampling_region', 'building_type', 'size_bin', 'hvac_and_fueltype'])

            # Identify combination in the truth data not supported by the current sample.
            csdf_groups = pl.Series(csdf.select(pl.col(APPO_GROUP_ID)).unique().collect()).to_list()
            truth_groups = pl.Series(appo_group_df.select(pl.col(APPO_GROUP_ID)).unique().collect()).to_list()
            missing_groups = set(truth_groups) - set(csdf_groups)
            unable_to_match = tdf.filter(pl.col(APPO_GROUP_ID).is_in(missing_groups)).select(pl.len()).collect().item()
            total_to_match = tdf.select(pl.len()).collect().item()
            pct_unmatched = (unable_to_match / total_to_match) * 100
            logger.info(f'Unable to match {unable_to_match:,} out of {total_to_match:,} truth data ({pct_unmatched:.2f}%).')
            if pct_unmatched > 25:
                logger.error(f'The percent of unmatched truth data is very high ({pct_unmatched:.2f}%), consider this when reviewing results.')

            # Provide detailed additional info on missing buckets for review if desired
            logger.info(f'Writing QAQC / Debugging files to {self.output_dir["fs_path"]}')
            file_path = f'{self.output_dir["fs_path"]}/missing_truth_data_buildings.log'
            with self.output_dir['fs'].open(file_path, 'w') as f:
                f.write('The following is a breakdown of missing truth data buildings by bucket attributes:\n')
                for attribute in ['sampling_region', 'building_type', 'size_bin', 'hvac_and_fueltype']:
                    f.write(f'\nAttribute: {attribute}:\n')
                    f.write(f'{pl.Series(tdf.filter(pl.col(APPO_GROUP_ID).is_in(missing_groups)).select(pl.col(attribute).value_counts(sort=True)).collect()).to_list()}'
                        .replace("}, {", "\n\t").replace("[{", "\t").replace("}]", ""))
            attrs = ['sampling_region', 'building_type', 'size_bin', 'hvac_and_fueltype']
            file_path = f'{self.output_dir["fs_path"]}/potential_apportionment_group_optimization.csv'
            with self.output_dir['fs'].open(file_path, 'wb') as f:
                tdf.select([pl.col(col) for col in attrs]).group_by([pl.col(col) for col in attrs]).len().sort(pl.col('len'), descending=True).collect().write_csv(f)
            file_path = f'{self.output_dir["fs_path"]}/debugging_missing_apportionment_groups.csv'
            with self.output_dir['fs'].open(file_path, 'wb') as f:
                tdf.filter(pl.col(APPO_GROUP_ID).is_in(missing_groups)).select([pl.col(col) for col in attrs]).group_by([pl.col(col) for col in attrs]).len().sort(pl.col('len'), descending=True).collect().write_csv(f)

            # Drop unsupported truth data and add an index
            tdf = tdf.filter(pl.col(APPO_GROUP_ID).is_in(missing_groups).not_())
            tdf = tdf.with_row_index()

            # Drop unsupported very-small schools while ensuring at least 3 samples per apportionment group
            # Note we can just drop here because the csdf lazyframe isn't used elsewhere
            # This returns all apportionment groups with three or more schools over 2k square feet, making them 'ok' to
            # remove schools under 2k sqft from them.
            row_count_before = csdf.select(pl.len()).collect().item()
            appo_groups_to_apply_drop_to = pl.Series(
                csdf.select(
                    self.BLDG_TYPE, APPO_GROUP_ID, self.FLR_AREA
                ).filter(
                    (pl.col(self.BLDG_TYPE).is_in(['PrimarySchool', 'SecondarySchool'])) &
                    (pl.col(self.FLR_AREA) > 2001)
                ).group_by(
                    APPO_GROUP_ID
                ).count(
                ).filter(
                    pl.col('count') > 2
                ).select(
                    APPO_GROUP_ID
                ).collect()
            ).to_list()
            # Keep all rows not in the list of above apportionment groups OR over 2k sqft
            csdf = csdf.filter(
                (~pl.col(APPO_GROUP_ID).is_in(appo_groups_to_apply_drop_to)) |
                (pl.col(self.FLR_AREA) > 2001)
            )
            row_count_after = csdf.select(pl.len()).collect().item()
            logger.info(f'Removed {row_count_before - row_count_after} very small schools from cs results')

            # Create a dictionary defining how many elements of which apportionment groups to sample
            samples_per_group = tdf.group_by(APPO_GROUP_ID).len().collect().to_pandas()
            samples_per_group = samples_per_group.set_index(APPO_GROUP_ID).to_dict()['len']

            # Create a dictionary identifying the tdf indicies associated with each apportionment group
            tdf_ids_per_group = tdf.select(pl.col('index'), pl.col(APPO_GROUP_ID)).group_by(pl.col(APPO_GROUP_ID)).agg(pl.col('index')).collect().to_pandas()
            tdf_ids_per_group = tdf_ids_per_group.set_index(APPO_GROUP_ID).to_dict()['index']

            # Create a dictionary of which comstock building ids are associated with each apportionment group
            cs_ids_per_group = csdf.select(pl.col(self.BLDG_ID), pl.col(APPO_GROUP_ID)).group_by(pl.col(APPO_GROUP_ID)).agg(pl.col(self.BLDG_ID)).collect().to_pandas()
            cs_ids_per_group = cs_ids_per_group.set_index(APPO_GROUP_ID).to_dict()[self.BLDG_ID]
            assert(set(samples_per_group.keys()) == set(cs_ids_per_group.keys()))

            # Iterativly sample the groups
            # Keeping apportionment group id for debugging if needed later... Otherwise unnessecary
            logger.info('Apportioning comstock building models for each building in the bootstrapped truth dataset')
            sampled_appo_id = list()
            sampled_td_id = list()
            sampled_cs_id = list()
            for group_id in samples_per_group.keys():
                to_sample = samples_per_group[group_id]
                sampled_appo_id.extend(np.repeat(group_id, to_sample).tolist())
                sampled_td_id.extend(tdf_ids_per_group[group_id].tolist())
                sampled_cs_id.extend(np.random.choice(cs_ids_per_group[group_id], to_sample).tolist())

            # Create the new sampled dataframe (foreign key table)
            fkdf = pd.DataFrame({APPO_GROUP_ID: sampled_appo_id, 'tdf_id': sampled_td_id, self.BLDG_ID: sampled_cs_id})
            fkt = pl.DataFrame(fkdf).lazy()

            # Join tdf onto the sampled results with all upgrades
            logger.info('Joining truth dataset information onto the sampled forign key table')
            fkt = fkt.join(tdf.select(
                pl.col('index').alias('tdf_id').cast(pl.Int64),
                pl.col('tract').alias(self.TRACT_ID),
                pl.col('county').alias(self.COUNTY_ID),
                pl.col('state').alias(self.STATE_ID),
                pl.col('cz').alias(self.CZ_ASHRAE_CEC_MIXED),
                pl.col('cen_div').alias(self.CEN_DIV),
                pl.col('sqft').alias('truth_sqft'),
                pl.col('tract_assignment_type').alias('in.tract_assignment_type'),
                pl.col('building_type').alias(self.BLDG_TYPE)
            ), on=pl.col('tdf_id'))

            # Pull in the sqft calculate weights
            area_by_id = base_sim_outs.select(pl.col(self.FLR_AREA), pl.col(self.BLDG_ID), pl.col(self.UPGRADE_ID))
            area_by_id = area_by_id.filter(pl.col(self.UPGRADE_ID) == 0).drop([self.UPGRADE_ID])
            fkt = fkt.join(area_by_id, on=[pl.col(self.BLDG_ID)])
            logger.info('Calculating apportioned weights')
            bs_coef = apportionment.bootstrap_coefficient
            fkt = fkt.with_columns((pl.col('truth_sqft') / (pl.col(self.FLR_AREA) * bs_coef)).alias(self.BLDG_WEIGHT))

            # Add state abbreviations to the fkt for use in partitioning
            fkt = fkt.with_columns(
                pl.col(self.STATE_ID).replace(self.STATE_NHGIS_TO_ABBRV).alias(self.STATE_ABBRV)
            )

            # Map the mixed ASHRAE and CEC climate zones back to ASHRAE climate zones
            fkt = fkt.with_columns(
                pl.col(self.CZ_ASHRAE_CEC_MIXED).replace(self.MIXED_CZ_TO_ASHRAE_CZ).alias(self.CZ_ASHRAE)
            )

            # Drop unwanted columns from the foreign key table and persist
            fkt = fkt.drop('tdf_id', APPO_GROUP_ID, 'truth_sqft', 'in.tract_assignment_type', self.FLR_AREA)

            # Cache the allocated weights for reuse, with the provenance that lets another
            # run on this sample (or anyone plotting this run) reuse exactly this draw.
            fkt_df = fkt.collect()
            sample_hash, sample_rows = self.sample_fingerprint()
            if sample_hash is None:
                logger.warning(f'{os.path.join(self.data_dir, self.buildstock_file_name)} is not on disk, '
                               'so this draw carries no sample fingerprint and cannot be reused or shared')
            self.allocation = allocation.new_provenance(
                drawn_for=self.comstock_run_name, drawn_for_version=str(self.comstock_run_version),
                estimate_version=str(apportionment.stock_estimation_version),
                bootstrap_coefficient=int(bs_coef), sample_hash=sample_hash or '',
                sample_rows=int(sample_rows or 0),
                n_models_drawn=int(fkt_df.get_column(self.BLDG_ID).n_unique()),
                n_models_available=int(csdf.select(pl.col(self.BLDG_ID)).unique().collect().height),
                n_rows=int(fkt_df.height))
            self.allocation_reconciliation = None
            allocation.write_allocation(fkt_df, fkt_file_path, self.allocation, fs=self.output_dir['fs'])
            logger.info(f'Caching allocated weights to: {fkt_file_path} -- {self.allocation.describe()}')

            # Scan the fkt
            self.fkt = pl.scan_parquet(fkt_file_path, storage_options=self.output_dir['storage_options'])

            self.APPORTIONED = True

            logger.info('Successfully completed the apportionment sampling postprocessing')

    def get_sim_outs_for_upgrade(self, upgrade_id):
        # Ensure this is a valid upgrade ID
        avail_up_ids = pl.Series(self.data.select(pl.col(self.UPGRADE_ID)).unique().collect()).to_list()
        if upgrade_id not in avail_up_ids:
            raise Exception(f"Requested simulation outputs for upgrade_id={upgrade_id} not in self.data. Choose from: {avail_up_ids}")

        # Add the upgrade ID to the fkt, which is identical for every upgrade
        sim_outs = self.data.clone()
        sim_outs = sim_outs.filter((pl.col(self.UPGRADE_ID) == upgrade_id))

        return sim_outs

    def add_weighted_area_energy_savings_columns(self, input_lf):

        assert isinstance(input_lf, pl.LazyFrame)
        # Area - create weighted column
        new_area_col = self.col_name_to_weighted(self.FLR_AREA)
        input_lf = input_lf.with_columns(
                (pl.col(self.FLR_AREA) * pl.col(self.BLDG_WEIGHT)).alias(new_area_col))

        #generate the weighted columns with conventions for Emission, Utility, Energy Enduse group.
        old_unit_to_new_unit = {
            'co2e_kg': self.weighted_ghg_units, #Emission, default : co2e_kg -> co2e_mmt
            'usd': self.weighted_utility_units, #Utility, default : usd -> billion_usd
            'kwh': self.weighted_energy_units, #Energy and Enduse Groups, default : kwh -> tbtu
            'kw': self.weighted_demand_units, #(Peak) Demand, default : kw -> gw (gigawatt)
            'gj': 'kbtu' # Thermal Loads, default : gj -> kbtu
        }

        # Get the list of existing column names
        existing_col_names = input_lf.collect_schema().names()  # Requires collecting LazyFrame
        # Load components are reported only by special runs; skip them quietly otherwise
        load_cols = self.load_component_cols() if self.run_has_load_components(existing_col_names) else []
        logger.debug('Converting units in the weighted columns')
        for col in (self.GHG_FUEL_COLS +
                    [self.ANN_GHG_EGRID, self.ANN_GHG_CAMBIUM] +
                    [self.ANN_PEAK_ELEC_DEMAND_KW] +
                    self.COLS_TOT_ANN_ENGY +
                    self.COLS_GEN_ANN_ENGY +
                    self.COLS_ENDUSE_ANN_ENGY +
                    self.COLS_GROCERY_REFRIG_DEFROST_ENDUSE +
                    self.COLS_ENDUSE_GROUP_TOT_ANN_ENGY +
                    self.COLS_ENDUSE_GROUP_ANN_ENGY +
                    load_cols):

            if not col in existing_col_names:
                logger.warning(f'Missing column needed for adding weighted columns: {col}')
                continue
            # assert col in input_lf.columns, f'Missing column needed for adding weighted columns: {col}' # TODO ANDREW handle this

            #based on the unit, we use different conv factor and convert the value to the new column
            old_unit = self.units_from_col_name(col)

            if old_unit not in old_unit_to_new_unit.keys():
                raise Exception(f"The unit {old_unit} is not in the old_unit_to_new_unit mapping for column: {col}")

            new_col = self.col_name_to_weighted(col, old_unit_to_new_unit[old_unit])
            conv_fact = self.conv_fact(old_unit, old_unit_to_new_unit[old_unit])
            input_lf = input_lf.with_columns(
                (pl.col(col) * pl.col(self.BLDG_WEIGHT) * conv_fact).alias(new_col))
            logger.debug(f'{col} * {self.BLDG_WEIGHT} * {conv_fact} -> {new_col}')

        assert isinstance(input_lf, pl.LazyFrame)

        logger.debug('Adding weighted savings columns')
        # Based on the unweighted savings columns, generate the weighted savings columns.
        # This also runs for a baseline-only export (all zeros), so the exported schema does
        # not depend on whether upgrades were processed alongside the baseline.
        for unweighted_saving_cols, weighted_saving_cols in self.unweighted_weighted_map.items():
            # logger.info(f'Handling {unweighted_saving_cols} to {weighted_saving_cols}')
            if weighted_saving_cols in existing_col_names:
                logger.info(f'Already added weighted savings column: {weighted_saving_cols}')
                continue

            # Check if the unweighted savings column actually exists before trying to use it
            if unweighted_saving_cols not in existing_col_names:
                logger.debug(f'Skipping {unweighted_saving_cols} as it does not exist')
                continue

            old_unit = self.units_from_col_name(unweighted_saving_cols)
            new_unit = self.units_from_col_name(weighted_saving_cols)
            conv_fact = self.conv_fact(old_unit, new_unit)
            input_lf: pl.LazyFrame = input_lf.with_columns((pl.col(unweighted_saving_cols) * pl.col(self.BLDG_WEIGHT) * conv_fact).alias(weighted_saving_cols))
            logger.debug(f'Adding {unweighted_saving_cols} * {self.BLDG_WEIGHT} * {conv_fact} -> {weighted_saving_cols}')

        assert isinstance(input_lf, pl.LazyFrame)

        # Create weighted emissions for each enduse group
        # TODO once end-use emissions are reported, sum those columns directly
        logger.debug('Adding enduse group emissions columns')
        # Ensure a combined total emissions column with egrid exists so later
        # code can reference it safely. If it doesn't exist, build it from any
        # available weighted emissions component columns or create a zero column.
        total_col = 'calc.weighted.emissions.total_with_egrid..co2e_mmt'
        try:
            lf_cols = getattr(input_lf, 'columns', None)
            if lf_cols is None:
                lf_cols = input_lf.collect_schema().names()
        except Exception:
            lf_cols = []

        if total_col not in lf_cols:
            comp_candidates = [
                'calc.weighted.emissions.electricity.egrid_2021_subregion..co2e_mmt',
                'calc.weighted.emissions.natural_gas..co2e_mmt',
                'calc.weighted.emissions.fuel_oil..co2e_mmt',
                'calc.weighted.emissions.propane..co2e_mmt',
                'calc.weighted.emissions.district_heating..co2e_mmt',
                'calc.weighted.emissions.district_cooling..co2e_mmt',
            ]
            present = [c for c in comp_candidates if c in lf_cols]
            if present:
                expr = None
                for c in present:
                    expr = pl.col(c) if expr is None else expr + pl.col(c)
                input_lf = input_lf.with_columns([expr.alias(total_col)])
            else:
                input_lf = input_lf.with_columns([pl.lit(0.0).alias(total_col)])
        for col in (self.COLS_ENDUSE_GROUP_ANN_ENGY + self.COLS_ENDUSE_GROUP_TOT_ANN_ENGY):
            fuel, enduse_gp = col.replace('calc.enduse_group.', '').replace('.energy_consumption..kwh', '').split('.')
            tot_engy = f'calc.weighted.{fuel}.total.energy_consumption..tbtu'
            enduse_gp_engy = f'calc.weighted.enduse_group.{fuel}.{enduse_gp}.energy_consumption..tbtu'
            tot_ghg = f'calc.weighted.emissions.{fuel}..co2e_mmt'
            enduse_gp_ghg_col = f'calc.weighted.enduse_group.{fuel}.{enduse_gp}.emissions..co2e_mmt'

            if fuel == 'electricity':
                enduse_gp_ghg_col = f'calc.weighted.enduse_group.{fuel}.{enduse_gp}.emissions.egrid_2021_subregion..co2e_mmt'
                tot_ghg = 'calc.weighted.emissions.electricity.egrid_2021_subregion..co2e_mmt'
            elif fuel == 'propane':
                tot_ghg = 'calc.weighted.emissions.propane..co2e_mmt'
            elif fuel == 'fuel_oil':
                tot_ghg = 'calc.weighted.emissions.fuel_oil..co2e_mmt'
            elif fuel == 'site_energy':
                tot_ghg = f'calc.weighted.emissions.total_with_egrid..co2e_mmt'

            # enduse group emissions = total emissions * (enduse group energy / total energy)
            input_lf = input_lf.with_columns([
                pl.when((pl.col(tot_engy) > 0))  # Avoid divide-by-zero
                .then((pl.col(tot_ghg).mul(pl.col(enduse_gp_engy)).truediv(pl.col(tot_engy))))
                .otherwise(0.0)
                .alias(enduse_gp_ghg_col)
            ])

        assert isinstance(input_lf, pl.LazyFrame)

        return input_lf

    def add_weighted_utility_cost_savings_columns(self, input_lf, baseline_lf, geo_agg_cols):
        # the data contains the weighted extracted utility bills for the apportioned tract
        # This method will calculate the weighted utility cost savings by each metric - min, median_low, median_high, mean, max, and state average
        # Each scenario's electricity bills use the rates that apply to that scenario's own peak demand and annual use, so an
        # upgrade can change the applicable rates, or move a building to or from the state-average bill; savings compare the
        # two bills as computed.

        logger.debug('Adding weighted utility cost savings')

        assert isinstance(input_lf, pl.LazyFrame)

        result_cols = self.UTIL_ELEC_BILL_COSTS + self.COST_STATE_UTIL_COSTS + [self.UTIL_BILL_TOTAL_MEAN]
        abs_svgs_cols = {}
        pct_svgs_cols = {}

        val_cols = []

        for col in result_cols:
            weighted_col = self.col_name_to_weighted(col, self.weighted_utility_units)
            val_cols.append(weighted_col)
            abs_svgs_cols[weighted_col] = self.col_name_to_savings(weighted_col, None)
            pct_svgs_cols[weighted_col] = self.col_name_to_percent_savings(weighted_col, 'percent')
            # mapping for column name to intensity savings column name
            intensity_col = self.col_name_to_area_intensity(col)
            val_cols.append(intensity_col)
            abs_svgs_cols[intensity_col] = self.col_name_to_savings(intensity_col, None)
            pct_svgs_cols[intensity_col] = self.col_name_to_percent_savings(intensity_col, 'percent')

        if baseline_lf is None:
            # this is baseline data, add empty savings cols and return
            for weighted_col in (list(abs_svgs_cols.values()) + list(pct_svgs_cols.values())):
                input_lf = input_lf.with_columns(pl.lit(0.0).alias(weighted_col))
            return input_lf

        # Join the baseline values on by building and geography, then derive both the
        # absolute and percent savings in a single pass.
        #
        # This previously built the two savings frames with pl.concat(how='horizontal')
        # over separately sorted upgrade and baseline frames, then joined both back on.
        # That aligned rows by position rather than by key, and because horizontal
        # concat is a fully materializing barrier that polars cannot common-
        # subexpression across, each of the four references replanned the tract-level
        # scan and group_by behind these frames. Joining on the keys is both cheaper
        # and correct if the two sides ever stop lining up row for row.
        join_cols = [self.BLDG_ID] + geo_agg_cols

        base_vals = baseline_lf.select(val_cols + join_cols).rename(
            {col: f'{col}_base' for col in val_cols}
        ).cast({self.BLDG_ID: pl.Int64})

        input_lf = input_lf.cast({self.BLDG_ID: pl.Int64})
        input_lf = input_lf.join(base_vals, how='left', on=join_cols)

        # Percent savings are filled to 0.0 where the baseline is null or the division
        # produced NaN. Absolute savings are deliberately left unfilled, and a zero
        # baseline still yields an infinite percent, both matching prior behavior.
        input_lf = input_lf.with_columns(
            [(pl.col(f'{col}_base') - pl.col(col)).alias(abs_svgs_cols[col]) for col in val_cols]
            + [((pl.col(f'{col}_base') - pl.col(col)) / pl.col(f'{col}_base') * 100)
               .fill_nan(0.0).fill_null(0.0).alias(pct_svgs_cols[col]) for col in val_cols]
        )

        input_lf = input_lf.drop([f'{col}_base' for col in val_cols])

        return input_lf

    def add_unweighted_savings_columns(self):

        assert isinstance(self.data, pl.DataFrame)

        # Calculate savings for each group of columns using the appropriate units
        for col_group in self.UNWTD_COL_GROUPS:

            val_cols = []
            abs_svgs_cols = {}
            pct_svgs_cols = {}

            for col in col_group['cols']:
                # Mapping from column name to raw savings column name
                val_cols.append(col)
                abs_svgs_cols[col] = self.col_name_to_savings(col, None)
                pct_svgs_cols[col] = self.col_name_to_percent_savings(col, 'percent')
                # Mapping for column name to intensity savings column name
                intensity_col = self.col_name_to_area_intensity(col)
                val_cols.append(intensity_col)
                abs_svgs_cols[intensity_col] = self.col_name_to_savings(intensity_col, None)
                pct_svgs_cols[intensity_col] = self.col_name_to_percent_savings(intensity_col, 'percent')

                # Save a map of columns to create weighted savings for later in processing
                # after weights are assigned.
                self.unweighted_weighted_map.update({
                    self.col_name_to_savings(col, None): self.col_name_to_weighted_savings(col, col_group['weighted_units'])
                    })

            # Keep the building ID and upgrade name columns to use as the index
            val_and_id_cols = val_cols + [self.BLDG_ID, self.UPGRADE_NAME]

            # Get the baseline results
            base_vals = self.data.filter(pl.col(self.UPGRADE_NAME) == self.BASE_NAME).select(val_and_id_cols).sort(self.BLDG_ID).clone()

            # Caculate the savings for each upgrade, including the baseline
            up_abs_svgs = []
            up_pct_svgs = []

            for upgrade_name, up_res in self.data.group_by(self.UPGRADE_NAME):
                upgrade_name = upgrade_name[0]
                up_vals = up_res.select(val_and_id_cols).sort(self.BLDG_ID).clone()

                # Check that building_ids have same order in both DataFrames before division
                base_val_ids = base_vals.get_column(self.BLDG_ID)
                up_val_ids = up_vals.get_column(self.BLDG_ID)
                assert up_val_ids.to_list() == base_val_ids.to_list()

                # Calculate the absolute and percent savings
                abs_svgs = (base_vals[val_cols] - up_vals[val_cols])

                pct_svgs = ((base_vals[val_cols] - up_vals[val_cols]) / base_vals[val_cols]) * 100
                pct_svgs = pct_svgs.fill_null(0.0)
                pct_svgs = pct_svgs.fill_nan(0.0)

                abs_svgs = abs_svgs.with_columns([
                    base_val_ids,
                    pl.lit(upgrade_name).alias(self.UPGRADE_NAME)
                ])
                abs_svgs = abs_svgs.with_columns(pl.col(self.UPGRADE_NAME))

                pct_svgs = pct_svgs.with_columns([
                    base_val_ids,
                    pl.lit(upgrade_name).alias(self.UPGRADE_NAME)
                ])
                pct_svgs = pct_svgs.with_columns(pl.col(self.UPGRADE_NAME))

                abs_svgs = abs_svgs.rename(abs_svgs_cols)
                pct_svgs = pct_svgs.rename(pct_svgs_cols)

                up_abs_svgs.append(abs_svgs)
                up_pct_svgs.append(pct_svgs)

            up_abs_svgs = pl.concat(up_abs_svgs)
            up_pct_svgs = pl.concat(up_pct_svgs)

            # Join the savings columns onto the results
            self.data = self.data.join(up_abs_svgs, how='left', on=[self.UPGRADE_NAME, self.BLDG_ID])
            self.data = self.data.join(up_pct_svgs, how='left', on=[self.UPGRADE_NAME, self.BLDG_ID])

    def remove_sightglass_column_units(self):
        # SightGlass requires that the energy_consumption, energy_consumption_intensity,
        # energy_savings, and energy_savings_intensity columns have no units on the
        # column names. This method removes the units from the appropriate column names.

        def rmv_units(c):
            return c.replace(f'..{self.units_from_col_name(c)}', '')

        crnms = {}  # Column renames
        og_cols = self.data.columns
        for col in (self.COLS_TOT_ANN_ENGY + self.COLS_ENDUSE_ANN_ENGY + self.COLS_GEN_ANN_ENGY):
            # energy_consumption
            if col in og_cols: crnms[col] = rmv_units(col)

            # energy_consumption_intensity
            col_int = self.col_name_to_eui(col)
            if col_int in og_cols: crnms[col_int] = rmv_units(col_int)

            # energy_savings
            col_svg = self.col_name_to_savings(col)
            if col_svg in og_cols: crnms[col_svg] = rmv_units(col_svg)

            # energy_savings_intensity
            col_svg_int = self.col_name_to_eui(col_svg)
            if col_svg_int in og_cols: crnms[col_svg_int] = rmv_units(col_svg_int)

        # peak_demand
        col_peak = 'out.electricity.total.peak_demand..kw'
        if col_peak in og_cols: crnms[col_peak] = rmv_units(col_peak)

        logger.debug('remove_sightglass_column_units')
        for old, new in crnms.items():
            assert old.startswith(new)
            logger.debug(f'{old} -> {new}')

        self.data = self.data.rename(crnms)

    def add_sightglass_column_units(self, lazyframe):
        # SightGlass requires that the energy_consumption, energy_consumption_intensity,
        # energy_savings, and energy_savings_intensity columns have no units on the
        # column names. This method adds those units back to the appropriate column names,
        # which is useful for plotting.

        def rmv_units(c):
            return c.replace(f'..{self.units_from_col_name(c)}', '')

        crnms = {}  # Column renames
        og_cols = lazyframe.columns
        for col in (self.COLS_TOT_ANN_ENGY + self.COLS_ENDUSE_ANN_ENGY + self.COLS_GEN_ANN_ENGY):
            # energy_consumption
            if rmv_units(col) in og_cols: crnms[rmv_units(col)] = col

            # energy_consumption_intensity
            col_int = self.col_name_to_eui(col)
            if rmv_units(col_int) in og_cols: crnms[rmv_units(col_int)] = col_int

            # energy_savings
            col_svg = self.col_name_to_savings(col)
            if rmv_units(col_svg) in og_cols: crnms[rmv_units(col_svg)] = col_svg

            # energy_savings_intensity
            col_svg_int = self.col_name_to_eui(col_svg)
            if rmv_units(col_svg_int) in og_cols: crnms[rmv_units(col_svg_int)] = col_svg_int

        # peak_demand
        c_peak = 'out.electricity.total.peak_demand..kw'
        if rmv_units(c_peak) in og_cols: crnms[rmv_units(c_peak)] = c_peak

        logger.debug('add_sightglass_column_units')
        for old, new in crnms.items():
            assert new.startswith(old)
            logger.debug(f'{old} -> {new}')

        lazyframe = lazyframe.rename(crnms)
        return lazyframe

    def get_comstock_unscaled_monthly_energy_consumption(self):
        """
        From the ComStock run, get the monthly timeseries data into monthly natural gas and electricity energy consumption for each state.
        Scale the monthly consumption to national scale.
        First, scale each building type up to match CBECS sqft for that building type.
        Second, scale the total energy for that total sqft up to match the total of CBECS for ALL building types.
        Return:
            comstock_monthly_consumption (pd.DataFrame): Table of natural gas and electricity consumption by state and month.
        """
        if self.athena_table_name is None:
            logger.debug('No athena_table_name was provided, not attempting to query monthly data from Athena.')
            return True

        # Load or query timeseries ComStock results by state and building type
        file_name = f'comstock_monthly_natural_gas_and_electricity_by_state_and_bldg_type.csv'
        file_path = os.path.join(self.data_dir, file_name)
        if not os.path.exists(file_path):
            # Query Athena for ComStock results
            logger.info('Querying Athena for ComStock monthly energy data by state and building type, this will take several minutes.')
            query = f"""
                SELECT
                "upgrade",
                "month",
                "state_id",
                "building_type",
                sum("total_site_gas_kbtu") AS "total_site_gas_kbtu",
                sum("total_site_electricity_kwh") AS "total_site_electricity_kwh"
                FROM
                (
                    SELECT
                    EXTRACT(MONTH from "time") as "month",
                    SUBSTRING("build_existing_model.county_id", 2, 2) AS "state_id",
                    "build_existing_model.create_custom_building_from_spec_bldg_type_a" as "building_type",
                    "upgrade",
                    "total_site_gas_kbtu",
                    "total_site_electricity_kwh"
                    FROM
                    "{self.athena_table_name}_timeseries"
                    JOIN "{self.athena_table_name}_baseline"
                    ON "{self.athena_table_name}_timeseries"."building_id" = "{self.athena_table_name}_baseline"."building_id"
                    WHERE "build_existing_model.building_type" IS NOT NULL
                )
                GROUP BY
                "upgrade",
                "month",
                "state_id",
                "building_type"
            """
            comstock_unscaled_data = self.athena_client.execute(query)
            comstock_unscaled_data.to_csv(file_path, index=False)

        # Read data from disk
        comstock_unscaled = pl.read_csv(file_path)

        # Rename columns
        comstock_unscaled = comstock_unscaled.rename({'month': 'Month', 'state_id': 'FIPS Code'})

        # Rename upgrade values
        upgrade_data = self.data.select([self.UPGRADE_ID, self.UPGRADE_NAME])
        print(upgrade_data.head())
        upgrade_name_map = dict(zip(upgrade_data[self.UPGRADE_ID], upgrade_data[self.UPGRADE_NAME]))
        comstock_unscaled = comstock_unscaled.with_columns(
            pl.col('upgrade').replace(upgrade_name_map).alias('upgrade_name'),
        )
        print(comstock_unscaled.head())
        #Rename Building_Types
        def rename_buildingtypes(building_type):
            building_type = building_type.replace('_',' ').replace(' ', '')
            return building_type

        comstock_unscaled = comstock_unscaled.with_columns(
            pl.col('building_type').map_elements(lambda x: rename_buildingtypes(x), return_dtype=pl.Utf8).alias('building_type'),
        )

        self.monthly_data = comstock_unscaled

        return comstock_unscaled

    def get_scaled_comstock_monthly_consumption_by_state(self, input_lf):

        if self.monthly_data is None:
            logger.info('No monthly_data exists, not attempting to scale monthly data.')
            return True

        # Load or query monthly ComStock energy consumption by state and building type
        monthly = self.monthly_data

        # Get the scaling factors to take the results of this ComStock run to the national scale
        comstock_scaling_factors: pl.LazyFrame = input_lf.clone().group_by(self.BLDG_TYPE).agg(pl.col(self.BLDG_WEIGHT).mean()).collect()
        #comstock_scaling_factors only have two columns. not costly.
        comstock_scaling_factors = dict(comstock_scaling_factors.iter_rows())

        # Assign the correct per-building-type scaling factor to ComStock monthly data
        monthly = monthly.with_columns((pl.col(self.BLDG_TYPE).replace(comstock_scaling_factors, default=None)).alias('Scaling Factor'))

        # Scale the ComStock energy consumption
        monthly = monthly.with_columns(
            (pl.col('total_site_electricity_kwh').mul(pl.col('Scaling Factor'))).alias('Electricity consumption (kWh)'),
        )

        monthly = monthly.with_columns(
            (pl.col('total_site_gas_kbtu').mul(pl.col('Scaling Factor'))).alias('Natural gas consumption (thous Btu)'),
        )

        # Aggregate ComStock by state and month, combining all building types
        vals = ['Electricity consumption (kWh)', 'Natural gas consumption (thous Btu)']
        cols_to_drop = [self.BLDG_TYPE, 'total_site_electricity_kwh', 'total_site_gas_kbtu', 'Scaling Factor']

        idx = ['FIPS Code', 'Month', 'upgrade', 'upgrade_name']
        monthly = monthly.group_by(idx).sum().drop(cols_to_drop)

        # Add a dataset label column
        monthly = monthly.with_columns([
            pl.lit(self.dataset_name).alias(self.DATASET)
        ])

        # load the state id table
        file_path = os.path.join(self.truth_data_dir, 'state_region_division_table.csv')
        if not os.path.exists(file_path):
            raise AssertionError('State metadata not found, download truth data')
        else:
            state_table = pl.read_csv(file_path)

        # Rename columns
        state_table = state_table.rename({'State': self.STATE_NAME, 'State Code': self.STATE_ABBRV})

        # Append the state metadata
        cols = ['FIPS Code', self.STATE_ABBRV, 'Division']
        monthly = monthly.join(state_table.select(cols), on='FIPS Code', how='left')

        # # Get the energy consumption of the buildings NOT covered by ComStock from CBECS
        # cbecs_gap_elec_tbtu, cbecs_gap_gas_tbtu = self.get_comstock_to_whole_stock_energy_gaps()

        # Using ComStock's existing distribution of energy consumption by state and month,
        # add the energy consumption of the buildings NOT covered by ComStock.
        # This will be called the ComStock Gap Model.
        # Because of the way the stacked bar plots are created, ComStock Gap = ComStock + ComStock Gap
        # comstock_elec_tbtu = comstock['Electricity consumption (kWh)'].sum() * self.kWh_to_kBtu * self.kBtu_to_TBtu
        # comstock_gas_tbtu = comstock['Natural gas consumption (thous Btu)'].sum() * self.kBtu_to_TBtu
        # elec_scale = (cbecs_gap_elec_tbtu + comstock_elec_tbtu) / comstock_elec_tbtu
        # gas_scale = (cbecs_gap_gas_tbtu + comstock_gas_tbtu) / comstock_gas_tbtu
        # comstock_gap = comstock.copy()
        # comstock_gap['Dataset'] = 'ComStock Gap Model'
        # comstock_gap['Electricity consumption (kWh)'] = comstock_gap['Electricity consumption (kWh)'] * elec_scale
        # comstock_gap['Natural gas consumption (thous Btu)'] = comstock_gap['Natural gas consumption (thous Btu)'] * gas_scale


        # self.monthly_data_gap = comstock_gap
        self.monthly_data = monthly
        return True

    def create_long_energy_data(self):
        # Convert energy and emissions data into long format, with a row for each fuel/enduse group combo

        engy_cols = []
        emis_cols = []
        for col in (self.COLS_ENDUSE_GROUP_ANN_ENGY):
            fuel, enduse_gp = col.replace('calc.enduse_group.', '').replace('.energy_consumption..kwh', '').split('.')
            pre = f'calc.weighted.enduse_group.{fuel}.{enduse_gp}'
            enduse_gp_engy = f'{pre}.energy_consumption..tbtu'
            engy_cols.append(enduse_gp_engy)
            # Find the corresponding emissions column
            for c in self.data.columns:
                if c.startswith(f'{pre}.emissions'):
                    emis_cols.append(c)

        # Convert energy columns to long form
        engy_var_col = 'calc.weighted.enduse_group.fuel.enduse_group.energy_consumption..units'
        pre = 'calc.weighted.enduse_group.'
        suf = '..tbtu'
        engy_val_col = f'calc.weighted.energy_consumption..{self.weighted_energy_units}'
        engy = self.data.melt(id_vars=[self.BLDG_ID, self.UPGRADE_ID], value_vars=engy_cols, variable_name=engy_var_col, value_name=engy_val_col)
        engy = engy.with_columns(
            pl.col(engy_var_col).str.strip_prefix(pre).str.strip_suffix(suf).str.split('.').list.get(0).alias('fuel'),
            pl.col(engy_var_col).str.strip_prefix(pre).str.strip_suffix(suf).str.split('.').list.get(1).alias('enduse_group'),
        )

        # Convert emissions columns to long form
        emis_var_col = 'calc.weighted.enduse_group.fuel.enduse_group.emissions..units'
        pre = 'calc.weighted.enduse_group.'
        emis_val_col = f'calc.weighted.emissions..{self.weighted_ghg_units}'
        emis = self.data.melt(id_vars=[self.BLDG_ID, self.UPGRADE_ID], value_vars=emis_cols, variable_name=emis_var_col, value_name=emis_val_col)
        emis = emis.with_columns(
            pl.col(emis_var_col).str.strip_prefix(pre).str.split('.').list.get(0).alias('fuel'),
            pl.col(emis_var_col).str.strip_prefix(pre).str.split('.').list.get(1).alias('enduse_group'),
        )

        # Join long form energy and emissions
        join_cols = [self.BLDG_ID, self.UPGRADE_ID, 'fuel', 'enduse_group']
        engy_emis = engy.join(emis, how='left', on=join_cols)
        # Fill blank emissions (for district heating and cooling) with zeroes
        # TODO remove if emissions cols for district heating and cooling get added
        engy_emis = engy_emis.with_columns(
            pl.col(emis_val_col).fill_null(0.0)
        )
        # Remove rows with zero energy for the fuel/end use group combo to make file shorter
        engy_emis = engy_emis.filter((pl.col(engy_val_col) > 0))
        engy_emis = engy_emis.select(join_cols + [engy_val_col, emis_val_col])
        engy_emis = engy_emis.sort(by=join_cols)

        # Check that the long and wide sums match by fuel and for the total
        fuels_to_check = engy_emis.get_column('fuel').unique().to_list() + ['total']
        for fuel in fuels_to_check:
            # Define column names
            tot_engy_col = f'calc.weighted.{fuel}.total.energy_consumption..tbtu'
            tot_ghg_col = f'calc.weighted.emissions.{fuel}..co2e_mmt'
            if fuel == 'electricity':
                tot_ghg_col = 'calc.weighted.emissions.electricity.egrid_2021_subregion..co2e_mmt'
            elif fuel == 'total':
                tot_engy_col = self.col_name_to_weighted(self.ANN_TOT_ENGY_KBTU, self.weighted_energy_units)
                tot_ghg_col = self.col_name_to_weighted(self.ANN_GHG_EGRID, self.weighted_ghg_units)

            # Energy check
            if fuel == 'total':
                tot_engy_long = engy_emis.select(pl.sum(engy_val_col)).item()
            else:
                tot_engy_long = engy_emis.filter((pl.col('fuel') == fuel)).select(pl.sum(engy_val_col)).item()
            tot_engy_wide = self.data.select(pl.sum(tot_engy_col)).item()
            logger.debug(f'{fuel} long energy {tot_engy_long}')
            logger.debug(f'{fuel} wide energy {tot_engy_wide}')
            assert round(tot_engy_long, 1) == round(tot_engy_wide, 1), f'For {fuel}, long energy {tot_engy_long} does not match wide energy {tot_emis_wide}'
            # Emissions check
            if fuel == 'total':
                tot_emis_long = engy_emis.select(pl.sum(emis_val_col)).item()
            else:
                tot_emis_long = engy_emis.filter((pl.col('fuel') == fuel)).select(pl.sum(emis_val_col)).item()
            tot_emis_wide = self.data.select(pl.sum(tot_ghg_col)).item()
            logger.debug(f'{fuel} long emissions {tot_emis_long}')
            logger.debug(f'{fuel} wide emissions {tot_emis_wide}')
            assert round(tot_emis_long, 1) == round(tot_emis_wide, 1), f'For {fuel}, long emissions {tot_engy_long} do not match wide emissions {tot_emis_wide}'

        # Assign
        self.data_long = engy_emis

    def create_and_export_long_loads_data(self, geo_data):
        for load_col in self.load_component_cols():
            if load_col not in self.data.columns:
                logger.info("No load columns available, skipping long loads data export.")
                return

        def add_climate_zone_group(df):
            cz_groups = {
                '1A': 'Hot (Zones 1-3)',
                '2A': 'Hot (Zones 1-3)',
                '2B': 'Hot (Zones 1-3)',
                '3A': 'Hot (Zones 1-3)',
                '3B': 'Hot (Zones 1-3)',
                '3C': 'Hot (Zones 1-3)',
                '4A': 'Mixed (Zone 4)',
                '4B': 'Mixed (Zone 4)',
                '4C': 'Mixed (Zone 4)',
                '5A': 'Cold (Zones 5-8)',
                '5B': 'Cold (Zones 5-8)',
                '6A': 'Cold (Zones 5-8)',
                '6B': 'Cold (Zones 5-8)',
                '7':  'Cold (Zones 5-8)',
                '7A': 'Cold (Zones 5-8)',
                '7B': 'Cold (Zones 5-8)',
                '8': 'Cold (Zones 5-8)',
                '8A': 'Cold (Zones 5-8)',
            }

            df = df.with_columns((pl.col(self.CZ_ASHRAE).cast(pl.Utf8).replace(cz_groups, default=None)).alias('Climate Zone Group'))
            df = df.with_columns(pl.col('Climate Zone Group').cast(pl.Categorical))
            return df

        # add climate zone groups
        geo_data = add_climate_zone_group(geo_data)

        # convert load component data to long format, with a row for each fuel/enduse/load component group combo
        load_cols = self.load_component_cols()
        load_intensity_cols = []
        for col in load_cols:
            col = col.replace('gj', 'kbtu')
            intensity_col = self.col_name_to_area_intensity(col).replace('out.','calc.')
            load_intensity_cols.append(intensity_col)

        # convert load intensity columns to long format
        load_var_col = 'calc.loads_intensity.period.component..units'
        load_val_col = 'calc.loads_intensity.component..kbtu_per_ft2'
        pre = 'calc.loads_intensity.'
        loads_int_long = geo_data.melt(id_vars=[self.BLDG_ID, self.UPGRADE_ID, self.STATE_ID, 'Climate Zone Group', self.BLDG_TYPE_GROUP], value_vars=load_intensity_cols, variable_name=load_var_col, value_name=load_val_col)
        loads_int_long = loads_int_long.with_columns(
            pl.col(load_var_col).str.strip_prefix(pre).str.split('.').list.get(0).alias('period'),
            pl.col(load_var_col).str.strip_prefix(pre).str.split('.').list.get(1).alias('component')
        )

        # convert weighted load columns to long format
        weighted_load_cols = []
        for col in load_cols:
            weighted_col = self.col_name_to_weighted(col, 'kbtu')
            weighted_load_cols.append(weighted_col)

        var_col = 'calc.weighted.loads.period.component..units'
        val_col = 'calc.weighted.loads.component..kbtu'
        pre = 'calc.weighted.loads.'
        loads_long = geo_data.melt(id_vars=[self.BLDG_ID, self.UPGRADE_ID, self.STATE_ID, 'Climate Zone Group', self.BLDG_TYPE_GROUP], value_vars=weighted_load_cols, variable_name=var_col, value_name=val_col)
        loads_long = loads_long.with_columns(
            pl.col(var_col).str.strip_prefix(pre).str.split('.').list.get(0).alias('period'),
            pl.col(var_col).str.strip_prefix(pre).str.split('.').list.get(1).alias('component')
        )

        # join intensity and loads cols
        join_cols = [self.BLDG_ID, self.UPGRADE_ID, self.STATE_ID, 'Climate Zone Group', self.BLDG_TYPE_GROUP, 'period', 'component']

        loads_long = loads_long.join(loads_int_long, how='left', on=join_cols)
        loads_long = loads_long.select(join_cols + [load_val_col, val_col])
        loads_long = loads_long.sort(by=self.BLDG_ID)
        # print(loads_long.head)
        loads_data_long = loads_long

        file_name = f'load_components_long.csv'
        file_path = os.path.abspath(os.path.join(self.output_dir["fs_path"], file_name))
        logger.info(f'Exporting to: {file_path}')
        loads_data_long.write_csv(file_path)

        # return loads_data_long

    def export_to_csv_long(self):
        # Exports comstock data to CSV in long format, with rows for each fuel/enduse group combo

        if self.data_long is None:
            self.create_long_energy_data()

        # Save files - separate building energy from characteristics for file size
        # up_ids = self.data.get_column(self.UPGRADE_ID).unique().to_list()
        # up_ids.sort()
        # logger.error(f'Got here {up_ids}')
        # for up_id in up_ids:
        #     logger.error('Got here')
        #     file_name = f'upgrade{up_id:02d}_energy_long.csv'
        #     file_path = os.path.abspath(os.path.join(self.output_dir["fs_path"], file_name))
        #     logger.info(f'Exporting to: {file_path}')
        #     self.data.filter(pl.col(self.UPGRADE_ID) == up_id).write_csv(file_path)

        for cached_parquet in self.cached_parquet:
            file_name = f'{cached_parquet}_energy_long.csv'
            file_path = os.path.abspath(os.path.join(self.output_dir["fs_path"], file_name))
            logger.info(f'Exporting to: {file_path}')
            self.data_long.write_csv(file_path)


    def combine_emissions_cols(self):
        # Create combined emissions columns

        # Fill empty emissions columns with zeroes before summing
        for c in self.data.columns:
            if 'out.emissions.' in c:
                self.data = self.data.with_columns([pl.col(c).fill_null(0.0)])

        # Create two combined emissions columns
        self.data = self.data.with_columns(pl.sum_horizontal(self.COLS_GHG_EGRID).alias(self.ANN_GHG_EGRID))
        self.data = self.data.with_columns(pl.sum_horizontal(self.COLS_GHG_CAMBIUM).alias(self.ANN_GHG_CAMBIUM))

        col_names = [self.ANN_GHG_EGRID, self.ANN_GHG_CAMBIUM]
        self.convert_units(col_names)

    def combine_utility_cols(self):
        # Create combined utility column for mean electricity rate

        ## Fill empty emissions columns with zeroes before summing
        #for c in self.data.columns:
        #    if 'out.emissions.' in c:
        #        self.data = self.data.with_columns([pl.col(c).fill_null(0.0)])

        # Create two combined emissions columns
        self.data = self.data.with_columns(pl.sum_horizontal(self.COLS_UTIL_BILLS).alias(self.UTIL_BILL_TOTAL_MEAN))

        col_names = [self.UTIL_BILL_TOTAL_MEAN]
        self.convert_units(col_names)


    def convert_units(self, col_names):
        # Read the column definitions
        col_def_path = os.path.join(RESOURCE_DIR, COLUMN_DEFINITION_FILE_NAME)
        col_defs = pd.read_csv(col_def_path)

        for col in col_names:
            # Check for unit conversion
            orig_units_per_name = self.units_from_col_name(col)
            col = col.replace(f'..{orig_units_per_name}', '')
            orig_units = col_defs.loc[col_defs['new_col_name'] == col, 'original_units'].item()
            assrt_msg = f'Units in column name {orig_units_per_name} dont match units in column definition {orig_units}'
            assert orig_units == orig_units_per_name, assrt_msg
            new_units = col_defs.loc[col_defs['new_col_name'] == col, 'new_units'].item()
            if pd.isna(orig_units):
                logger.debug('-- Unitless, no unit conversion necessary')
            elif orig_units == new_units:
                logger.debug(f"-- Keeping original units {orig_units}")
            else:
                # Convert the column
                cf = self.conv_fact(orig_units, new_units)
                self.data = self.data.with_columns([(pl.col(col) * cf)])
                logger.info(f"-- Converted units from {orig_units} to {new_units} by multiplying by {cf}")

    def export_data_and_enumeration_dictionary(self):

        assert isinstance(self.data, pl.LazyFrame)

        # Read column definitions
        col_def_path = os.path.join(RESOURCE_DIR, COLUMN_DEFINITION_FILE_NAME)
        col_defs = pl.read_csv(col_def_path)

        # Read enumeration definitions
        enum_def_path = os.path.join(RESOURCE_DIR, ENUM_DEFINITION_FILE_NAME)
        enum_defs = pl.read_csv(enum_def_path)

        # Data dictionary
        col_dicts = []
        all_enums = []
        for col in self.data.columns:
            if col.startswith('applicability.'):
                continue  # measure-within-upgrade applicability column names are dynamic, don't check
            col = col.replace(f'..{self.units_from_col_name(col)}', '')
            try:
                col_def = col_defs.row(by_predicate=(pl.col('new_col_name') == col), named=True)
            except pl.exceptions.NoRowsReturnedError:
                logger.error(f'No definition for {col} in {col_def_path}')
                continue
            except pl.exceptions.TooManyRowsReturnedError:
                logger.error(f'Multiple matches for {col} in {col_def_path}')
                continue

            col_enums = []
            if col_def['data_type'] == 'string':
                str_enums = []
                for enum in self.data.select(col).unique().collect().to_series().to_list():
                    if enum is None:
                        continue  # Don't define blank enumerations
                    try:
                        float(enum)  # Don't define numeric enumerations
                    except ValueError as valerr:
                        if enum == '':
                            continue
                        str_enums.append(str(enum))
                if len(str_enums) > 50:
                    logger.debug(f'Not defining enumerations for {col}, see column definition for pattern')
                    col_enums = str_enums[0:10] + ['...too many to list']
                elif 'utility_bills.' in col:
                    pass  # Don't define utility rate names
                else:
                    col_enums = str_enums
                    all_enums.extend(str_enums)
            col_dicts.append({
                'field_name': col_def['new_col_name'],
                'field_location': 'metadata',
                'data_type': col_def['data_type'],
                'units': col_def['new_units'],
                'field_description': col_def['field_description'],
                'allowable_enumeration': '|'.join(col_enums),
                'in_full_metadata_file': col_def['full_metadata'],
                'in_basic_metadata_file': col_def['basic_metadata']
            })

        data_dictionary = pl.from_dicts(col_dicts)

        # Enumeration dictionary
        enum_dicts = []
        for enum in sorted(set(all_enums)):
            enum_def = enum_defs.filter(pl.col('enumeration') == enum)
            if not len(enum_def) == 1:
                logger.error(f'Found {len(enum_def)} enumeration_definitions for: "{enum}"')
                continue
            enum_def = enum_defs.row(by_predicate=(pl.col('enumeration') == enum), named=True)
            enum_dicts.append({
                'enumeration': enum,
                'enumeration_description': enum_def['enumeration_description']
            })

        if enum_dicts:
            enum_dictionary = pl.from_dicts(enum_dicts)
        else:
            enum_dictionary = pl.DataFrame()

        # Save files
        file_name = f'data_dictionary.tsv'
        file_path = os.path.abspath(os.path.join(self.output_dir["fs_path"], file_name))
        logger.info(f'Exporting data dictionary to: {file_path}')
        data_dictionary.write_csv(file_path, separator='\t')

        file_name = f'enumeration_dictionary.tsv'
        file_path = os.path.abspath(os.path.join(self.output_dir["fs_path"], file_name))
        logger.info(f'Exporting enumeration dictionary to: {file_path}')
        enum_dictionary.write_csv(file_path, separator='\t')


    def sightGlass_metadata_check(self, comstock_data: pl.LazyFrame):
        # Actually I think this function should be a part of utility class, not the main class.
        # Check that the metadata columns are present in the data
        # when the columns are in memory
        err_log = ""

        #df.rows(named=True) = [{'foo': 1, 'bar': 1, 'ham': 0}]

        null_count_per_column: dict = comstock_data.null_count().collect().rows(named=True)[0]

        #check if there are null values in row_segment as polars LazyFrame
        for coln, null_count in null_count_per_column.items():
            if coln.startswith("out.qoi.") or coln.startswith("out.utility_bills.") or coln.startswith('applicability.upgrade_add_pvwatts'):
                continue
            if null_count > 0:
                err_log += f"Null values found in column {coln} with {null_count} null count.\n"

        SIGHTGLASS_REQUIRED_COLS = [self.BLDG_ID, self.UPGRADE_ID,
                                     self.UPGRADE_APPL, self.FLR_AREA, self.BLDG_WEIGHT]

        for col in SIGHTGLASS_REQUIRED_COLS:
            if col not in comstock_data.columns:
                err_log += f'{col} not found in data, which is needed for sightglass\n'

        #Skip pattern, may need delete later:
        pattern = r'out\.electricity\.total\.[a-zA-Z]{3}\.energy_consumption'

        for c in comstock_data.columns:
            if re.search('[^a-z0-9._]', c):
                # (f'Column {c} violates name rules: may only contain . _ 0-9 lowercaseletters (no spaces)')
                err_log += f'Column {c} violates name rules: may only contain . _ 0-9 lowercaseletters (no spaces)\n'

        #Actually that's the perfect case to use regex to check the summary.
        TOTAL_PATTERN = r'out\.([a-zA-Z_]+)\.total\.energy_consumption\.\.kwh'
        ENDUSE_PATTERN = r'out\.([a-zA-Z_]+)\.(?!total)([a-zA-Z_]+)\.energy_consumption\.\.kwh'
        MONTH_PATTERN = r'out\.electricity\.total\.([a-zA-Z]{3})\.energy_consumption'

        #Get the sum of the data
        sum_table: pl.DataFrame = comstock_data.sum().collect().rows(named=True)[0]

        #Find the sum of total culmns for each type fuels, and for each fuel type find the sum of different
        #enduse columns. And record them in a dictionary like: {fuel_type: total_energy}
        fuel_total, end_use_total, month_total = {}, {}, {}
        for c in comstock_data.columns:
            if re.match(TOTAL_PATTERN, c):
                fuel_type = re.match(TOTAL_PATTERN, c).group(1)
                if c == self.ANN_TOT_ENGY_KBTU:
                    #absolutely we don't need the total to be added into the
                    #sum again out.site_energy.total.energy_consumption..kwh should be the sum
                    #of all the other energy's type sum.
                    continue
                fuel_total[fuel_type] = sum_table[c]
            elif re.match(ENDUSE_PATTERN, c):
                fuel_type = re.match(ENDUSE_PATTERN, c).group(1)
                end_use_total[fuel_type] = end_use_total.get(fuel_type, 0) + sum_table[c]
            elif re.match(MONTH_PATTERN, c):
                month = re.match(MONTH_PATTERN, c).group(1)
                month_total[month] = sum_table[c]

        logger.info(f"Fuel total: {fuel_total}, Enduse total: {end_use_total}, Month total: {month_total}")
        # Check that the total site energy is the sum of the fuel totals
        for fuel, total in end_use_total.items():
            if not total == pytest.approx(fuel_total[fuel], rel=0.01):
                err_log += f'Fuel total for {fuel} does not match sum of enduse columns\n'
        if not sum(fuel_total.values()) == pytest.approx(sum_table[self.ANN_TOT_ENGY_KBTU], rel=0.01):
            err_log += f'Site total {sum(fuel_total.values())} does not match sum of fuel totals {sum_table[self.ANN_TOT_ENGY_KBTU]}\n'
        if not sum(month_total.values()) == pytest.approx(sum_table[self.ANN_TOT_ELEC_KBTU], rel=0.01):
            err_log += 'Electricity total does not match sum of month totals\n'

        if err_log:
            raise ValueError(err_log)


    @staticmethod
    def create_sightglass_tables(
        s3_location: str,
        dataset_name: str,
        database_name: str = "vizstock",
        glue_service_role: str = "vizstock-glue-service-role",
        ):
        fs, fs_path = url_to_fs(s3_location)

        glue = boto3.client("glue", region_name="us-west-2")

        crawler_name_base = f"vizstock_{dataset_name}"
        tbl_prefix_base = f"{dataset_name}"

        crawler_params = {
            "Role": glue_service_role,
            "DatabaseName": database_name,
            "Targets": {},
            "SchemaChangePolicy": {
                "UpdateBehavior": "UPDATE_IN_DATABASE",
                "DeleteBehavior": "DELETE_FROM_DATABASE",
            }
        }

        # Crawl each metadata target separately to create a
        # unique table name for each metadata folder
        logger.info(f"Creating crawlers for metadata")
        md_agg_paths = fs.ls(f"{s3_location}") #{fs_path}/metadata_and_annual_results_aggregates/
        md_paths = fs.ls(f"{fs_path}/metadata_and_annual_results/")

        for md_path in md_agg_paths + md_paths:
            md_geog = md_path.split('/')[-1]
            if '_aggregates' in md_path:
                crawler_name = f'{crawler_name_base}_md_agg_{md_geog}'
                tbl_prefix = f'{tbl_prefix_base}_md_agg_{md_geog}_'
            else:
                crawler_name = f'{crawler_name_base}_md_{md_geog}'
                tbl_prefix = f'{tbl_prefix_base}_md_{md_geog}_'

            crawler_params["Name"] = crawler_name
            crawler_params["TablePrefix"] = tbl_prefix
            crawler_params["Targets"]["S3Targets"] = [{
                "Path": f"s3://{md_path}/full/parquet",
                "SampleSize": 1
            }]

            try:
                _ = glue.get_crawler(Name=crawler_name)
            except glue.exceptions.EntityNotFoundException as ex:
                logger.info(f"Creating Crawler {crawler_name}")
                glue.create_crawler(**crawler_params)
            else:
                logger.info(f"Updating Crawler {crawler_name}")
                glue.update_crawler(**crawler_params)

            logger.info(f"Running Crawler {crawler_name} on: {md_path}")

            expected_table_name = f"{tbl_prefix}{md_geog}"
            logger.info(f"Expected Athena table: {expected_table_name} in database {database_name}")

            glue.start_crawler(Name=crawler_name)
            time.sleep(10)

            crawler_info = glue.get_crawler(Name=crawler_name)
            while crawler_info["Crawler"]["State"] != "READY":
                time.sleep(10)
                crawler_info = glue.get_crawler(Name=crawler_name)
                logger.info(f"Crawler state: {crawler_info['Crawler']['State']}")
            glue.delete_crawler(Name=crawler_name)
            logger.info(f"Deleting Crawler {crawler_name}")

        return dataset_name

    @staticmethod
    def fix_timeseries_tables(dataset_name: str, database_name: str = "vizstock"):
        logger.info("Updating timeseries table schemas")

        glue = boto3.client("glue", region_name="us-west-2")
        tbl_prefix = f"{dataset_name}_"
        get_tables_kw = {"DatabaseName": database_name, "Expression": f"{tbl_prefix}*"}
        tbls_resp = glue.get_tables(**get_tables_kw)
        tbl_list = tbls_resp["TableList"]

        while "NextToken" in tbls_resp:
            tbls_resp = glue.get_tables(NextToken=tbls_resp["NextToken"], **get_tables_kw)
            tbl_list.extend(tbls_resp["TableList"])

        for tbl in tbl_list:

            # Skip timeseries views that may exist, including ones created by this script
            if tbl.get("TableType") == "VIRTUAL_VIEW":
                continue

            table_name = tbl['Name']
            if not '_timeseries' in table_name:
                continue

            # Check the dtype of the 'upgrade' column.
            # Must be 'bigint' to match the metadata schema so joined queries work.
            do_tbl_update = False
            for part_key in tbl["PartitionKeys"]:
                if part_key["Name"] == "upgrade" and part_key["Type"] != "bigint":
                    do_tbl_update = True
                    part_key["Type"] = "bigint"

            if not do_tbl_update:
                logger.debug(f"Skipping {table_name} because it already has correct partition dtypes")
                continue

            # Delete the automatically-created partition index.
            # While the index exists, dtypes for the columns in the index cannot be modified.
            indexes_resp = glue.get_partition_indexes(
                DatabaseName=database_name,
                TableName=table_name
            )
            for index in indexes_resp['PartitionIndexDescriptorList']:
                index_name = index['IndexName']
                index_keys = index['Keys']
                logger.debug(f'Deleting index {index_name} with keys {index_keys} in {table_name}')
                glue.delete_partition_index(
                    DatabaseName=database_name,
                    TableName=table_name,
                    IndexName=index_name
                )

            # Wait for index deletion to complete
            index_deleted = False
            for i in range(0, 60):
                indexes_resp = glue.get_partition_indexes(
                    DatabaseName=database_name,
                    TableName=table_name
                )
                if len(indexes_resp['PartitionIndexDescriptorList']) == 0:
                    index_deleted = True
                    break
                logger.debug('Waiting 10 seconds to check index deletion status')
                time.sleep(10)
            if not index_deleted:
                raise RuntimeError(f'Did not delete index in 600 seconds, stopping.')

            # Change the dtype of the 'upgrade' partition column to bigint
            tbl_input = {}
            for k, v in tbl.items():
                if k in (
                    "Name",
                    "Description",
                    "Owner",
                    "Retention",
                    "StorageDescriptor",
                    "PartitionKeys",
                    "TableType",
                    "Parameters",
                ):
                    tbl_input[k] = v
            logger.debug(f"Updating dtype of upgrade column in {table_name} to bigint")
            glue.update_table(DatabaseName=database_name, TableInput=tbl_input)

            # Recreate the index
            key_names = [k['Name'] for k in index_keys]
            logger.debug(f"Creating index with columns: {key_names} in {table_name}")
            glue.create_partition_index(
                # CatalogId='string',
                DatabaseName=database_name,
                TableName=table_name,
                PartitionIndex={
                    'Keys': key_names,
                    'IndexName': 'vizstock_partition_index'
                }
            )

            # Wait for index creation to complete
            index_created = False
            for i in range(0, 60):
                indexes_resp = glue.get_partition_indexes(
                    DatabaseName=database_name,
                    TableName=table_name
                )
                for index in indexes_resp['PartitionIndexDescriptorList']:
                    index_status = index['IndexStatus']
                    if index_status == 'ACTIVE':
                        index_created = True
                if index_created:
                    break
                else:
                    logger.debug('Waiting 10 seconds to check index creation status')
                    time.sleep(10)
            if not index_created:
                raise RuntimeError(f'Did not create index in 600 seconds, stopping.')

    @staticmethod
    def column_filter(col):
        return not (
            col.name.endswith(".co2e_kg")
            or col.name.find("out.electricity.pv") > -1
            or col.name.find("out.electricity.purchased") > -1
            or col.name.find("out.electricity.net") > -1
            or col.name.find(".net.") > -1
            or col.name.find("applicability.") > -1
            or col.name.find("out.qoi.") > -1
            or col.name.find("out.emissions.") > -1
            or col.name.find("out.params.") > -1
            or col.name.find("out.utility_bills.") > -1
            or col.name.find("calc.") > -1
            or col.name.startswith("in.ejscreen")
            or col.name.startswith("in.cejst")
            or col.name.startswith("in.cluster_id")
            or col.name.startswith("in.size_bin_id")
            or col.name.startswith("in.sampling_region_id")
            or col.name.startswith("out.district_heating.interior_equipment")
            or col.name.startswith("out.district_heating.cooling")
            or col.name.endswith("_applicable")
            or col.name.startswith("out.electricity.total.apr")
            or col.name.startswith("out.electricity.total.aug")
            or col.name.startswith("out.electricity.total.dec")
            or col.name.startswith("out.electricity.total.feb")
            or col.name.startswith("out.electricity.total.jan")
            or col.name.startswith("out.electricity.total.jul")
            or col.name.startswith("out.electricity.total.jun")
            or col.name.startswith("out.electricity.total.mar")
            or col.name.startswith("out.electricity.total.may")
            or col.name.startswith("out.electricity.total.nov")
            or col.name.startswith("out.electricity.total.oct")
            or col.name.startswith("out.electricity.total.sep")
            or col.name == "in.airtightness..m3_per_m2_h"  # Skip BIGINT airtightness column TODO: fix upstream in postproc
        )

    @staticmethod
    def create_column_alias(col_name):

        # accept SQLAlchemy Column / ColumnElement or plain str
        if not isinstance(col_name, str):
            # prefer .name, then .key; fallback to str (last resort)
            name = getattr(col_name, "name", None) or getattr(col_name, "key", None)
            if not name:
                name = str(col_name)
            col_name = name

        # 1) name normalizations
        normalized = (
            col_name
            .replace("gas", "natural_gas")
            .replace("fueloil", "fuel_oil")
            .replace("districtheating", "district_heating")
            .replace("districtcooling", "district_cooling")
        )

        # 2) regex patterns
        m1 = re.search(
            r"^(electricity|natural_gas|fuel_oil|propane|district_heating|district_cooling|other_fuel)_(\w+)_(kwh|therm|mbtu|kbtu)$",
            normalized,
        )
        m2 = re.search(
            r"^total_site_(electricity|natural_gas|fuel_oil|propane|district_heating|district_cooling|other_fuel)_(kwh|therm|mbtu|kbtu)$",
            normalized,
        )
        m3 = re.search(r"^(total)_(site_energy)_(kwh|therm|mbtu|kbtu)$", normalized)
        m4 = re.search(
            r"^total_net_site_(electricity|natural_gas|fuel_oil|propane|district_heating|district_cooling|other_fuel)_(kwh|therm|mbtu|kbtu)$",
            normalized,
        )
        m5 = re.search(
            r"^total_purchased_site_(electricity|natural_gas|fuel_oil|propane|district_heating|district_cooling|other_fuel)_(kwh|therm|mbtu|kbtu)$",
            normalized,
        )

        if not (m1 or m2 or m3 or m4 or m5):
            # Not an energy column we care about
            return 1.0, normalized

        if m1:
            fueltype, enduse, fuel_units = m1.groups()
        elif m2:
            fueltype, fuel_units = m2.groups()
            enduse = "total"
        elif m3:
            enduse, fueltype, fuel_units = m3.groups()  # "total","site_energy",units
            # If you prefer "site_energy" to be reported as a pseudo-fuel, keep as-is.
            # Otherwise map to a specific convention here.
        elif m4:
            fueltype, fuel_units = m4.groups()
            enduse = "net"
        else:  # m5
            fueltype, fuel_units = m5.groups()
            enduse = "purchased"

        # 3) build alias
        col_alias = f"out.{fueltype}.{enduse}.energy_consumption"

        # Created using OpenStudio unit conversion library
        energy_unit_conv_to_kwh = {
            "mbtu": 293.0710701722222,
            "m_btu": 293.0710701722222,
            "therm": 29.307107017222222,
            "kbtu": 0.2930710701722222,
        }

        # 4) conversion factor to kWh
        if fuel_units == "kwh":
            conv_factor = 1.0
        else:
            try:
                conv_factor = energy_unit_conv_to_kwh[fuel_units]
            except KeyError:
                raise ValueError(f"Unhandled energy unit: {fuel_units!r} in column {col_name!r}")

        return conv_factor, col_alias

    @staticmethod
    def timeseries_view_columns(cols):
        """The SELECT list of a timeseries view: each crawled column renamed to the
        published spelling and converted to kWh.

        `create_column_alias` returns the factor as kWh PER UNIT of the source
        column (kBtu -> 0.29307), so the conversion multiplies. It used to divide,
        which put every kBtu column 11.6x too high, every therm column 858x too low
        and every MBtu column 85,891x too low; kWh columns were unaffected.
        """
        cols_aliased = []
        for col in cols:

            # rename
            conv_factor, col_alias = ComStock.create_column_alias(col)
            if (col.name == col_alias) & (conv_factor==1): # and conversion factor is 1
                cols_aliased.append(col)
            elif (col.name != col_alias) & (conv_factor==1): #name different, conversion factor 1
                cols_aliased.append(col.label(col_alias)) #TODO: return both alias and new units
            else: # name and conversion different: source units -> kWh
                cols_aliased.append((col * conv_factor).label(col_alias)) #TODO: return both alias and new units

            if col.name == 'timestamp': #timestamp
                # Convert bigint to timestamp type if necessary
                if str(col.type) == 'BIGINT':
                    # Pandas uses nanosecond resolution integer timestamps.
                    # Presto expects second resolution values in from_unixtime.
                    # Must divide values by 1e9 to go from nanoseconds to seconds.
                    cols_aliased.append(sa.func.from_unixtime(col / 1e9).label('timestamp')) #NOTE: syntax for adding unit conversions
                else:
                    cols_aliased.append(col)
        return cols_aliased

    @staticmethod
    def create_views(
            dataset_name: str, database_name: str = "vizstock", workgroup: str = ATHENA_WORKGROUP
        ):
            glue = boto3.client("glue", region_name="us-west-2")

            logger.info(f'Creating views for {dataset_name}')

            # Get a list of metadata tables
            get_md_tables_kw = {
                "DatabaseName": database_name,
                "Expression": f"{dataset_name}_md_.*",
            }
            tbls_resp = glue.get_tables(**get_md_tables_kw)
            tbl_list = tbls_resp["TableList"]
            while "NextToken" in tbls_resp:
                tbls_resp = glue.get_tables(NextToken=tbls_resp["NextToken"], **get_md_tables_kw)
                tbl_list.extend(tbls_resp["TableList"])
            md_tbls = [x["Name"] for x in tbl_list if x["TableType"] != "VIRTUAL_VIEW"]

            # Create a view for each metadata table
            for metadata_tblname in md_tbls:
                # Connect to the metadata table
                engine = create_engine(
                    f"awsathena+rest://:@athena.us-west-2.amazonaws.com:443/{database_name}?work_group={workgroup}"
                )
                meta = sa.MetaData()
                metadata_tbl = sa.Table(metadata_tblname, meta, autoload_with=engine)
                logger.info(f"Loaded metadata table: {metadata_tblname}")

                # Extract the partition columns from the table name
                bys = []
                if 'by' in metadata_tblname:
                    bys = metadata_tblname.replace(f'{dataset_name}_md_', '')
                    bys = bys.replace(f'agg_', '').replace(f'by_', '').replace(f'_parquet', '').split('_and_')
                    logger.debug(f"Partition identifiers = {', '.join(bys)}")

                # Select columns for the metadata, aliasing partition columns
                cols = []
                for col in metadata_tbl.columns:
                    cols.append(col)

                    continue

                # Remove everything but the input characteristics and output energy columns from the view
                cols = list(filter(ComStock.column_filter, cols))

                # Alias the out.foo columns to remove units
                # TODO: add this to timeseries stuff
                cols_aliased = []
                for col in cols:
                    if col.name.startswith("out.") and col.name.find("..") > -1:
                        unitless_name = col.name.split('..')[0]
                        cols_aliased.append(col.label(unitless_name))
                        # logger.debug(f'Aliasing {col.name} to {unitless_name}')
                    elif col.name == 'in.sqft..ft2':
                        unitless_name = 'in.sqft' # Special requirement for SightGlass
                        cols_aliased.append(col.label(unitless_name))
                        # logger.debug(f'Aliasing {col.name} to {unitless_name}')
                    else:
                        cols_aliased.append(col)
                cols = cols_aliased

                # Cast in.foo BIGINT and BOOLEAN columns to STRING for SightGlass JSON serialization
                cols_cast = []
                for col in cols:
                    if col.name.startswith('in.') and (str(col.type) == 'BIGINT' or str(col.type) == 'BOOLEAN'):
                        logger.debug(f'Casting {col.name} from {col.type} to VARCHAR for SightGlass compatibility')
                        cols_cast.append(sa.cast(col, sa.String).label(col.name))
                    else:
                        cols_cast.append(col)
                cols = cols_cast

                # Check columns
                col_type_errs = 0
                for c in cols:
                    # Column name length for postgres compatibility
                    if len(c.name) > 63:
                        col_type_errs += 1
                        logger.error(f'column: `{c.name}` must be < 64 chars for SightGlass postgres storage')

                    # in.foo columns may not be bigints or booleans because they cannot be serialized to JSON
                    # when determining the unique set of filter values for SightGlass
                    if c.name.startswith('in.') and (str(c.type) == 'BIGINT' or (str(c.type) == 'BOOLEAN')):
                        col_type_errs += 1
                        logger.error(f'in.foo column {c.name} may not be a BIGINT or BOOLEAN for SightGlass to work')

                    # Expected bigint columns in SightGlass
                    expected_bigints = ['metadata_index', 'upgrade', 'bldg_id']
                    if c.name in expected_bigints:
                        if not str(c.type) == 'BIGINT':
                            col_type_errs += 1
                            logger.error(f'Column {c} must be a BIGINT, but found {c.type}')

                if col_type_errs > 0:
                    raise RuntimeError(f'{col_type_errs} were found in columns, correct these in metadata before proceeding.')

                # For PUMAs, need to create one view for each census region
                if 'puma' in bys:
                    regions = ("South", "Midwest", "Northeast", "West")
                    for region in regions:
                        q = sa.select(*cols).where(metadata_tbl.c["in.census_region_name"].in_([region]))
                        view_name = metadata_tblname.replace('_by_state_and_puma_parquet', '_puma')
                        view_name = f"{view_name}_{region.lower()}_vu"
                        db_plus_vu = f'{database_name}_{view_name}'
                        if len(db_plus_vu) > 63:
                            raise RuntimeError(f'db + view: `{db_plus_vu}` must be < 64 chars for SightGlass postgres storage')
                        view = sa.Table(view_name, meta)
                        create_view = CreateView(view, q, or_replace=True)
                        logger.info(f"Creating metadata view: {view_name}, partitioned by {bys}")
                        with engine.begin() as conn:
                            conn.execute(create_view)

                else:
                    q = sa.select(*cols)
                    view_name = metadata_tblname.replace('_parquet', '')
                    view_name = f"{view_name}_vu"
                    db_plus_vu = f'{database_name}_{view_name}'
                    #if len(db_plus_vu) > 63: #TODO: add name truncation if we need to use this method for sightglass
                    #    raise RuntimeError(f'db + view: `{db_plus_vu}` must be < 64 chars for SightGlass postgres storage')
                    view = sa.Table(view_name, meta)
                    create_view = CreateView(view, q, or_replace=True)
                    logger.info(f"Creating metadata view: {view_name}, partitioned by {bys}")
                    with engine.begin() as conn:
                        conn.execute(create_view)

            # Get a list of timeseries tables
            get_ts_tables_kw = {
                "DatabaseName": database_name,
                "Expression": f"{dataset_name}_timeseries*",
            }
            tbls_resp = glue.get_tables(**get_ts_tables_kw)
            tbl_list = tbls_resp["TableList"]
            while "NextToken" in tbls_resp:
                tbls_resp = glue.get_tables(NextToken=tbls_resp["NextToken"], **get_ts_tables_kw)
                tbl_list.extend(tbls_resp["TableList"])
            ts_tbls = [x["Name"] for x in tbl_list if x["TableType"] != "VIRTUAL_VIEW"]

            # Create a view for each timeseries table, removing the emissions columns
            for ts_tblname in ts_tbls:
                engine = create_engine(
                    f"awsathena+rest://:@athena.us-west-2.amazonaws.com:443/{database_name}?work_group={workgroup}"
                )
                meta = sa.MetaData()
                ts_tbl = sa.Table(ts_tblname, meta, autoload_with=engine)
                cols = ComStock.timeseries_view_columns(
                    list(filter(ComStock.column_filter, ts_tbl.columns)))

                q = sa.select(*cols)
                view_name = f"{ts_tblname}_vu"

                db_plus_vu = f'{database_name}_{view_name}'
                if len(db_plus_vu) > 63:
                    raise RuntimeError(f'db + view: `{db_plus_vu}` must be < 64 chars for SightGlass postgres storage')
                view = sa.Table(view_name, meta)
                create_view = CreateView(view, q, or_replace=True)
                logger.info(f"Creating timeseries view: {view_name}")
                with engine.begin() as conn:
                    conn.execute(create_view)
                logger.debug('Columns in view:')
                for c in cols:
                    logger.debug(c)

        # get weighted load profiles

    def determine_state_or_county_timeseries_table(self, location_input, location_name=None):
        """
        Determine if location input represents state or county request(s).

        Args:
            location_input: Either a single location ID string or tuple/list of location IDs
            location_name (str, optional): The location name (e.g., 'Minnesota', 'Boston')

        Returns:
            str: 'state' for state-level locations, 'county' for county-level locations
        """

        # Handle single location (string)
        if isinstance(location_input, str):
            if len(location_input) == 2 and location_input.isalpha():
                # State ID: 2-letter alphabetic code (e.g., 'MN', 'CA', 'TX')
                return 'state'
            elif location_input.startswith('G') and len(location_input) > 2:
                # County ID: starts with 'G' followed by numbers (e.g., 'G123456')
                return 'county'
            else:
                # Handle other potential formats - default to state
                logger.warning(f"Warning: Unrecognized location ID format: {location_input}, defaulting to state")
                return 'state'

        # Handle multiple locations (tuple or list)
        elif isinstance(location_input, (tuple, list)):
            # Check all locations and determine if any counties are present
            for location_id in location_input:
                if self.determine_state_or_county_timeseries_table(location_id) == 'county':
                    return 'county'  # Use county table if any counties present
            return 'state'  # All are states

        else:
            logger.warning(f"Warning: Unexpected location input type: {type(location_input)}, defaulting to state")
            return 'state'

    def get_weighted_load_profiles_from_s3(self, df, upgrade_num, location_input, upgrade_name):
        """
        This method retrieves weighted timeseries profiles from s3/athena.
        Returns dataframe with weighted kWh columns for baseline and upgrade.

        Args:
            location_input: Either a single location ID (e.g., 'MN') or tuple/list of location IDs (e.g., ('MA', 'NH'))
        """

        # Normalize location_input to a list for consistent processing
        if isinstance(location_input, str):
            location_list = [location_input]
        elif isinstance(location_input, (tuple, list)):
            location_list = list(location_input)
        else:
            raise ValueError(f"Unexpected location_input type: {type(location_input)}")

        # Determine table type based on the ENTIRE request set, not just this location
        # If ANY location in timeseries_locations_to_plot is a county, use county table for ALL
        requires_county_table = False
        for loc_key in self.timeseries_locations_to_plot.keys():
            if self.determine_state_or_county_timeseries_table(loc_key) == 'county':
                requires_county_table = True
                break

        # Set up table configuration based on whether counties are needed anywhere
        if requires_county_table:
            agg = 'county'
            metadata_table_suffix = '_md_agg_by_state_and_county_vu'
            weight_view_table = f'{self.comstock_run_name}_md_agg_by_state_and_county_vu'
        else:
            agg = 'state'
            metadata_table_suffix = '_md_agg_national_by_state_vu'
            weight_view_table = f'{self.comstock_run_name}_md_agg_national_by_state_vu'

        # Initialize Athena client
        athena_client = BuildStockQuery(workgroup=ATHENA_WORKGROUP,
                                    db_name='enduse',
                                    table_name=self.comstock_run_name,
                                    buildstock_type='comstock',
                                    skip_reports=True,
                                    metadata_table_suffix=metadata_table_suffix,
                                    )

        # Create upgrade ID to name mapping from existing data
        upgrade_name_mapping = self.data.select(self.UPGRADE_ID, self.UPGRADE_NAME).unique().collect().sort(self.UPGRADE_ID).to_dict(as_series=False)
        dict_upid_to_upname = dict(zip(upgrade_name_mapping[self.UPGRADE_ID], upgrade_name_mapping[self.UPGRADE_NAME]))
        if getattr(self, 'upgrade_aliases', False):
            aliases = self.upgrade_alias_map()
            dict_upid_to_upname = {up_id: aliases.get(name, name) for up_id, name in dict_upid_to_upname.items()}

        # Determine geographic types for all locations
        state_locations = []
        county_locations = []

        for location_id in location_list:
            location_geo_type = self.determine_state_or_county_timeseries_table(location_id)
            if location_geo_type == 'state':
                state_locations.append(location_id)
            else:
                county_locations.append(location_id)

        # Build applicability query for all locations
        builder = ComStockQueryBuilder(self.comstock_run_name)

        # Determine column type based on primary geographic type
        primary_geo_type = self.determine_state_or_county_timeseries_table(location_input)

        query_params = {
            'upgrade_ids': upgrade_num,
            'columns': [
                self.DATASET,
                f'"{self.STATE_NAME}"' if primary_geo_type == 'state' else f'"{self.COUNTY_ID}"',
                self.BLDG_ID,
                self.UPGRADE_ID,
                self.UPGRADE_APPL
            ],
            'weight_view_table': weight_view_table
        }

        # Add geographic filters for all locations
        if state_locations and county_locations:
            # Mixed - need to query both separately and combine
            # For now, use the primary type's approach
            if primary_geo_type == 'state':
                query_params['state'] = state_locations if len(state_locations) > 1 else state_locations[0]
            else:
                query_params['county'] = county_locations if len(county_locations) > 1 else county_locations[0]
        elif state_locations:
            query_params['state'] = state_locations if len(state_locations) > 1 else state_locations[0]
        elif county_locations:
            query_params['county'] = county_locations if len(county_locations) > 1 else county_locations[0]

        applicability_query = builder.get_applicability_query(**query_params)

        # Execute query to get applicable buildings
        applic_df = athena_client.execute(applicability_query)
        applic_bldgs_list = list(applic_df[self.BLDG_ID].unique())
        applic_bldgs_list = [int(x) for x in applic_bldgs_list]

        # Create location description string for logging messages
        location_desc = f"locations {location_list}" if len(location_list) > 1 else f"{primary_geo_type} {location_list[0]}"

        # Check if any applicable buildings were found
        if len(applic_bldgs_list) == 0:
            print(f"Warning: No applicable buildings found for {location_desc} and upgrade(s) {upgrade_num}. Returning empty DataFrames.")
            return pd.DataFrame(), pd.DataFrame()

        # Build geographic restrictions for all locations
        geo_restrictions = []
        if state_locations:
            geo_restrictions.append((self.STATE_ABBRV, state_locations))
        if county_locations:
            geo_restrictions.append((self.COUNTY_ID, county_locations))

        # Initialize variables before loop to avoid NameError if loop doesn't execute
        df_base_ts_agg_weighted = None
        df_up_ts_agg_weighted = None

        # End uses to query: only those the run's timeseries table has. A table has no column for an end use that
        # none of its models reported (a sample with no cooling towers has no electricity_heat_rejection_kwh), and
        # asking for one fails the query. Those end uses come back as zeros, which is what the models used.
        ts_enduses = list(self.END_USES_TIMESERIES_DICT.values()) + ["total_site_electricity_kwh"]
        ts_table_cols = set(athena_client.ts_table.columns.keys()) if athena_client.ts_table is not None else None
        absent_enduses = [] if ts_table_cols is None else [c for c in ts_enduses if c not in ts_table_cols]
        query_enduses = [c for c in ts_enduses if c not in absent_enduses]
        if absent_enduses:
            logger.info(f'{self.comstock_run_name}_timeseries has no column for {absent_enduses}; '
                        'they are set to zero in the timeseries plots.')

        # loop through upgrades
        for upgrade_id in df[self.UPGRADE_ID].unique():

            # if there are upgrades, restrict baseline to match upgrade applicability
            if (upgrade_id in (0, "0")) and (df[self.UPGRADE_ID].nunique() > 1):

                # Create query builder and generate query
                builder = ComStockQueryBuilder(self.comstock_run_name)

                # Build restrictions list including all geographic locations
                restrictions = [(self.BLDG_ID, applic_bldgs_list)]
                restrictions.extend(geo_restrictions)

                query = builder.get_timeseries_aggregation_query(
                    upgrade_id=upgrade_id,
                    enduses=query_enduses,
                    restrictions=restrictions,
                    timestamp_grouping='hour',
                    weight_view_table=weight_view_table
                )

                location_desc = f"locations {location_list}" if len(location_list) > 1 else f"{primary_geo_type} {location_list[0]}"
                logger.info(f"Getting weighted baseline load profile for {location_desc} and upgrade id {upgrade_id} with {len(applic_bldgs_list)} applicable buildings (using {agg} table).")

                # Execute query
                df_base_ts_agg_weighted = athena_client.execute(query)
                for col in absent_enduses:
                    df_base_ts_agg_weighted[col] = 0.0
                df_base_ts_agg_weighted[self.UPGRADE_NAME] = dict_upid_to_upname[0]

            else:
                # baseline load data when no upgrades are present, or upgrade load data
                # create query builder and generate query for upgrade data
                builder = ComStockQueryBuilder(self.comstock_run_name)

                # Build restrictions list including all geographic locations (same as baseline)
                restrictions = [('bldg_id', applic_bldgs_list)]
                restrictions.extend(geo_restrictions)

                query = builder.get_timeseries_aggregation_query(
                    upgrade_id=upgrade_id,
                    enduses=query_enduses,
                    restrictions=restrictions,
                    timestamp_grouping='hour',
                    weight_view_table=weight_view_table
                )

                df_up_ts_agg_weighted = athena_client.execute(query)
                for col in absent_enduses:
                    df_up_ts_agg_weighted[col] = 0.0
                df_up_ts_agg_weighted[self.UPGRADE_NAME] = dict_upid_to_upname[int(upgrade_num[0])]


        # Initialize default values in case no data was processed
        df_base_ts_agg_weighted = pd.DataFrame() if 'df_base_ts_agg_weighted' not in locals() else df_base_ts_agg_weighted
        df_up_ts_agg_weighted = pd.DataFrame() if 'df_up_ts_agg_weighted' not in locals() else df_up_ts_agg_weighted

        return df_base_ts_agg_weighted, df_up_ts_agg_weighted
