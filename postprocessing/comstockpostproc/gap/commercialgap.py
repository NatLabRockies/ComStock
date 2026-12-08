import os
import json
import logging
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime, timezone

import boto3
import botocore
import numpy as np
import pandas as pd
import polars as pl
import matplotlib.pyplot as plt
import matplotlib.dates as mdates

from comstockpostproc.naming_mixin import NamingMixin
from comstockpostproc.cbecs import CBECS
from comstockpostproc.units_mixin import UnitsMixin
from comstockpostproc.s3_utilities_mixin import S3UtilitiesMixin
from comstockpostproc.gap.eia861 import EIA861, clean_861_sales
from comstockpostproc.gap.eia930 import EIA930
from comstockpostproc.gap.losses import LossProfile
from comstockpostproc.gap.allocation import fractions, allocate
from comstockpostproc.gap.cache import load_or_build
from comstockpostproc.gap.clock import TS, BA, COUNTY, MWH, hourly_timestamps, check_hourly, to_hour_beginning
from comstockpostproc.gap.ba_geography import BAGeography
from comstockpostproc.gap.comprofile import CommercialProfile
from comstockpostproc.gap.resprofile import ResidentialProfile
from comstockpostproc.gap.indprofile import IndustrialProfile
from comstockpostproc.gap.industrial_eer import EERIndustrialProfile
from comstockpostproc.gap.gap_plotting_mixin import GapPlottingMixin
from comstockpostproc.gap.versioning import (GAP_MODEL_VERSION, MANIFEST_NAME, OEDI_BUCKET, oedi_gap_prefix, oedi_gap_url,
                                             output_version_tag)
from comstockpostproc.gap.summary_report import GapSummaryReport, EIA930 as EIA930_COL

logging.basicConfig(level=logging.INFO)
logger = logging.getLogger(__name__)

# mapping of StockE building types to CBECS types
STOCKE_TO_CBECS = {
    'assembly': 'Other public assembly',
    'car_wash': 'Vehicle service/repair shop',
    'casino': 'Entertainment/culture',
    'distribution': 'Distribution/shipping center',
    'education': 'Multi-grade school (any K-12)',
    'entertainment': 'Entertainment/culture',
    'funeral_home': 'Other service',
    'general': 'Other',
    'grocery': 'Grocery store/food market',
    'gym': 'Recreation',
    'hospital': 'Hospital/inpatient health',
    'hotel': 'Hotel/resort',
    'hotel_casino': 'Hotel/resort',
    'industrial_other': 'Vehicle storage/maintenance',
    'institutional_dorm': 'Dormitory/fraternity/sorority',
    'institutional_healthcare': 'Nursing home/assisted living',
    'large_venue': 'Other public assembly',
    'laundry': 'Other service',
    'medical_office': 'Medical office (diagnostic)',
    'motel': 'Motel/inn/bed and breakfast',
    'office': 'Administrative/professional office',
    'office_residential': 'Mixed-use office',
    'outpatient': 'Clinic/other outpatient health',
    'parking': 'Vehicle storage/maintenance',
    'primary_school': 'Elementary school',
    'prison': 'Other public order and safety',
    'public_owned': 'Government office',
    'public_safety': 'Fire station/police station',
    'qsr': 'Fast food',
    'restaurant': 'Restaurant/cafeteria',
    'retail': 'Retail store',
    'retail_residential': 'Mixed-use office',
    'rnd': 'Laboratory',
    'secondary_school': 'High school',
    'self_storage': 'Public rental storage units',
    'service_station': 'Vehicle service/repair shop',
    'showroom': 'Other retail',
    'strip_mall': 'Strip shopping mall',
    'telco_dc_other': 'Other public order and safety',
    'trade': 'Other retail',
    'university': 'College/university',
    'warehouse': 'Non-refrigerated warehouse',
    'warehouse_refrigerated': 'Refrigerated warehouse'
}

# StockE types that ComStock samples, which are not part of the gap. Keys are StockE type names (see STOCKE_TO_CBECS);
# values are the ComStock types they are sampled as. Only office is mapped to all three office sizes.
COMSTOCK_TYPES = {
    'office': 'SmallOffice/MediumOffice/LargeOffice',
    'restaurant': 'FullServiceRestaurant',
    'qsr': 'QuickServiceRestaurant',
    'retail': 'RetailStandalone',
    'strip_mall': 'RetailStripmall',
    'hotel': 'LargeHotel',
    'motel': 'SmallHotel',
    'hospital': 'Hospital',
    'outpatient': 'Outpatient',
    'primary_school': 'PrimarySchool',
    'secondary_school': 'SecondarySchool',
    'warehouse': 'Warehouse',
    'distribution': 'Warehouse',
    'grocery': 'Grocery',
}
# ComStock samples only grocery of at least this floor area (StockE drops smaller ones, mostly convenience stores),
# so smaller grocery stays in the gap. Mirrors GROCERY_MIN_SQFT in comstock-estimation stocke/vocab/v3.py.
GROCERY_MIN_SQFT = 8001

GAP_KWH_COL = 'out.electricity.total.energy_consumption..kwh'


class CommercialGap(S3UtilitiesMixin, UnitsMixin, NamingMixin, GapPlottingMixin):
    def __init__(self,
                 truth_data_version='v01',
                 reload_from_saved=True,
                 resstock_version='2024_amy2018_release_2',
                 comstock_version='amy2018_r3_2025',
                 basis_lrd_name='First Energy PA',
                 industrial_model='lrd',
                 industrial_coefficients_path=None,
                 res_allocation_method='EIA',
                 com_allocation_method='EIA',
                 gap_allocation_method='CBECS',
                 trim_negative_gap=True,
                 remove_losses=True,
                 loss_load_squared_fraction=0.7,
                 ):
        """
        A class to calculate Commercial Gap Model

        Args:
            truth_data_version (String): The version of truth data. 'v01'
            reload_from_saved (Bool): reload from processed data if available
            resstock_version (String): version of ResStock to query
            comstock_version (String): version of ComStock to query
            basis_lrd_name (String): name of LRD utility to use as basis for Industrial profile (industrial_model 'lrd')
            industrial_model (String): 'lrd' (one shape from public utility load research data, applied to every BA) or 'eer'
                (state model fitted to restricted Evolved Energy Research data, see industrial_eer.py; not publishable until EER signs off)
            industrial_coefficients_path (String): fitted coefficient JSON for industrial_model 'eer' (kept in the restricted folder)
            res_allocation_method (String): method to allocate residential demand profiles to BA.
            com_allocation_method (String): method to allocate commercial demand profiles to BA.
            gap_allocation_method (String): one of ['CBECS', 'BAGeo']. The method used to allocate BA-level gap profiles to County-level.
                'BAGeo' allocates gap demand to county by the fraction of commercial building area in each county and BA as determined by the BA geography mapping
                    (i.e. combining Electric Retail Service Territories shapefiles by BA, de-overlapping them, then overlaying Structures data and summing total
                    Commercial structures areas contained in each shape).
                'CBECS' allocates gap demand by using CBECS reported electricity EUI by building type and climate division, mapping the CBECS building types to the
                    types found in the StockE dataset, and computing the total annual electricity consumption of the StockE buildings. StockE buildings are assigned
                    to a BA using the ComStock tract to utility_id map, and matching utility_id to BA from EIA861 Sales, Short, and Advanced Metering forms. The
                    total estimated annual energy can then be summed by county and BA, and the fraction of the total BA consumption determined for each county it serves.
            trim_negative_gap (Bool): whether to allow negative gap values. If True, negative values are set to 0. If False, negative values are kept as is.
            remove_losses (Bool): subtract T&D losses (EIA-861 Operational Data) and Transportation sales from EIA-930 demand, so the gap holds
                commercial sales only. If False, losses and transportation stay in the gap (the behaviour before 2026-12).
            loss_load_squared_fraction (Float): share of each BA's annual losses that scales with load squared; the rest scales with load. See LossProfile.

        Attributes:
            data (polars.DataFrame): hourly commercial gap by county [TS, COUNTY, MWH], COUNTY as nhgis county gisjoin.
            gap_ba_profiles, gap_ba_unclipped, total_ba_profiles and the component profiles ({com,res,ind,loss,trn}_ba_profiles):
                hourly frames by BA [TS, BA, MWH], components aligned to the EIA-930 BA set.
        All profiles, including the county output, are hour-ending Eastern Standard Time, the same clock as the ComStock OEDI timeseries (see clock.py).
        """
        self.truth_data_version = truth_data_version
        self.reload_from_saved = reload_from_saved
        self.resstock_version = resstock_version
        self.comstock_version = comstock_version
        self.basis_lrd_name = basis_lrd_name
        self.res_allocation_method = res_allocation_method
        self.com_allocation_method = com_allocation_method
        self.gap_allocation_method = gap_allocation_method
        self.trim_negative_gap = trim_negative_gap
        self.remove_losses = remove_losses
        self.loss_load_squared_fraction = loss_load_squared_fraction
        self.gap_ba_profiles = None
        self.industrial_model = industrial_model
        self.industrial_coefficients_path = industrial_coefficients_path
        if industrial_model == 'lrd':
            self.industrial_version = IndustrialProfile.version_for(basis_lrd_name)
            self.industrial_publishable = IndustrialProfile.PUBLISHABLE
        elif industrial_model == 'eer':
            self.industrial_version = EERIndustrialProfile.version_of(industrial_coefficients_path)
            self.industrial_publishable = EERIndustrialProfile.PUBLISHABLE
        else:
            raise ValueError(f"industrial_model must be 'lrd' or 'eer', got {industrial_model}")
        self.version_tag = output_version_tag(comstock_version, resstock_version, self.industrial_version)

        # each combination of component versions gets its own output folder; see versioning.py
        current_dir = os.path.dirname(os.path.abspath(__file__))
        self.output_dir = os.path.join(current_dir, 'output', 'commercial_gap_model', self.version_tag)
        self.plot_dir = os.path.join(self.output_dir, 'comparison_plots')
        self.truth_data_dir = os.path.join(current_dir, '..', '..', 'truth_data', self.truth_data_version)
        self.processed_dir = os.path.join(self.truth_data_dir, 'gap_processed')
        for p in [self.truth_data_dir, self.processed_dir, self.output_dir, self.plot_dir]:
            os.makedirs(p, exist_ok=True)

        self.s3_client = boto3.client('s3', config=botocore.client.Config(max_pool_connections=50))

        self.data = self.commercial_electric_gap_by_county()

    def save_gap_profiles(self, file_format='csv'):
        """
        Save the county gap profiles to output_dir/by_county/upgrade=0/county={county}/, in kWh.
        file_format 'csv' writes one up0-{county}-gap.csv per county (columns timestamp, out.electricity.total.energy_consumption..kwh,
        upgrade, in.county); 'parquet' writes a hive-partitioned parquet dataset with the same columns.
        """
        out = self.data.select(pl.col(TS).alias('timestamp'), (pl.col(MWH) * 1e3).alias(GAP_KWH_COL),
                               pl.lit(0).alias('upgrade'), pl.col(COUNTY).alias('in.county'), pl.col(COUNTY).alias('county'))
        root = os.path.join(self.output_dir, 'by_county', 'upgrade=0')
        if file_format == 'parquet':
            logger.info(f'Saving gap profiles as parquet partitioned by county to {root}')
            out.write_parquet(root, partition_by='county')
            return
        if file_format != 'csv':
            raise ValueError(f"file_format must be 'csv' or 'parquet', got {file_format}")
        for (county,), df in out.partition_by('county', as_dict=True, maintain_order=True).items():
            col_dir = os.path.join(root, f'county={county}')
            os.makedirs(col_dir, exist_ok=True)
            df.drop('county').sort('timestamp').write_csv(os.path.join(col_dir, f'up0-{county}-gap.csv'),
                                                          datetime_format='%Y-%m-%d %H:%M:%S')
        logger.info(f'Saved gap profiles for {out["county"].n_unique()} counties to {root}')

    def ba_components_wide(self):
        """EIA-930 demand, every component and the gap by BA and hour, one column each (MWh)."""
        parts = {'eia930_mwh': self.total_ba_profiles, 'comstock_mwh': self.com_ba_profiles, 'resstock_mwh': self.res_ba_profiles,
                 'industrial_mwh': self.ind_ba_profiles}
        if self.remove_losses:
            parts |= {'losses_mwh': self.loss_ba_profiles, 'transportation_mwh': self.trn_ba_profiles}
        parts |= {'gap_unclipped_mwh': self.gap_ba_unclipped, 'gap_mwh': self.gap_ba_profiles}
        wide = None
        for col, df in parts.items():
            part = df.select(TS, BA, pl.col(MWH).alias(col))
            wide = part if wide is None else wide.join(part, on=[TS, BA], how='left')
        return wide.sort(BA, TS)

    def save_ba_profiles(self):
        """Save the BA gap and its components to output_dir/by_ba/gap_components_by_ba.parquet (MWh per hour)."""
        path = os.path.join(self.output_dir, 'by_ba', 'gap_components_by_ba.parquet')
        os.makedirs(os.path.dirname(path), exist_ok=True)
        self.ba_components_wide().write_parquet(path)
        logger.info(f'Saved BA gap components to {path}')

    def manifest(self):
        """Versions, options and clock of this run. Written next to the outputs and uploaded with them."""
        try:
            import subprocess
            commit = subprocess.run(['git', 'rev-parse', '--short', 'HEAD'], cwd=os.path.dirname(os.path.abspath(__file__)),
                                    capture_output=True, text=True, timeout=10).stdout.strip() or None
        except Exception:
            commit = None
        return {
            'gap_model_version': GAP_MODEL_VERSION,
            'version_tag': self.version_tag,
            'year': 2018,
            'versions': {'comstock': self.comstock_version, 'resstock': self.resstock_version,
                         'industrial': self.industrial_version, 'truth_data': self.truth_data_version},
            'publishable': self.industrial_publishable,
            'options': {'res_allocation_method': self.res_allocation_method, 'com_allocation_method': self.com_allocation_method,
                        'gap_allocation_method': self.gap_allocation_method, 'trim_negative_gap': self.trim_negative_gap,
                        'remove_losses': self.remove_losses, 'loss_load_squared_fraction': self.loss_load_squared_fraction},
            'clock': 'Eastern Standard Time (UTC-5, no daylight saving), hour ending; 2018-01-01 01:00 to 2019-01-01 00:00',
            'units': {'by_county': 'kWh per hour', 'by_ba': 'MWh per hour'},
            'definition': 'gap = EIA-930 demand - T&D losses - transportation sales - ResStock - ComStock - industrial, by BA, '
                          'allocated to counties' + (' ; negative hours set to 0' if self.trim_negative_gap else ''),
            'git_commit': commit,
            'created_utc': datetime.now(timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ'),
        }

    def write_manifest(self):
        """Write gap_model_manifest.json with the run's versions and a file count per output folder."""
        m = self.manifest()
        contents = {}
        for root, _, files in os.walk(self.output_dir):
            rel = os.path.relpath(root, self.output_dir).replace('\\', '/')
            top = rel.split('/')[0]
            n = len([f for f in files if f != MANIFEST_NAME])
            if n:
                contents[top] = contents.get(top, 0) + n
        m['contents'] = {k: f'{v} files' for k, v in sorted(contents.items())}
        with open(os.path.join(self.output_dir, MANIFEST_NAME), 'w') as f:
            json.dump(m, f, indent=2)
        return m

    def summary_report(self):
        """Write the summary report (metrics, tables, figures, HTML) to output_dir/summary. Returns the metrics."""
        self.commercial_gap_by_ba()
        components = {EIA930_COL: self.total_ba_profiles, 'comstock': self.com_ba_profiles, 'resstock': self.res_ba_profiles,
                      'industrial': self.ind_ba_profiles}
        if self.remove_losses:
            components['losses_transportation'] = (pl.concat([self.loss_ba_profiles, self.trn_ba_profiles])
                                                   .group_by(TS, BA).agg(pl.col(MWH).sum()))
        sales = (self.eia861_reported_sales().filter(pl.col('BA Code').is_not_null())
                 .group_by(pl.col('BA Code').alias(BA)).agg(pl.col('COMMERCIAL_Sales_MWh').sum().alias('commercial_sales_mwh')))
        report = GapSummaryReport(components, self.gap_ba_unclipped, self.gap_ba_profiles, self.data, self.county_fractions,
                                  sales, self.manifest(), self.output_dir)
        return report.build()

    def write_outputs(self, file_format='csv', report=True, plot_bas=('PJM', 'ERCO', 'CISO')):
        """Write every output of the run to output_dir: county and BA profiles, comparison plots, summary report, manifest."""
        if not self.industrial_publishable:
            with open(os.path.join(self.output_dir, 'RESTRICTED_DO_NOT_SHARE.txt'), 'w') as f:
                f.write(f'This gap run uses the industrial model {self.industrial_version}, derived from restricted Evolved Energy Research '
                        'data. Do not publish or share these files until EER signs off on the model.\n')
        self.save_gap_profiles(file_format=file_format)
        self.save_ba_profiles()
        if plot_bas:
            self.plot_profiles('BA', list(plot_bas))
        self.annual_comparison_plot()
        self.monthly_comparison_plot()
        if report:
            self.summary_report()
        return self.write_manifest()

    def upload_to_oedi(self, dry_run=True, aws_profile=None, overwrite=False, max_workers=16):
        """
        Upload this run's output folder to the ComStock release on OEDI:
            s3://oedi-data-lake/nrel-pds-building-stock/end-use-load-profiles-for-us-building-stock/{year}/comstock_{weather}_release_{n}/commercial_gap_model/
        with {year}, {weather} and {n} from comstock_version (e.g. 'amy2018_r3_2025' -> 2025/comstock_amy2018_release_3).

        The manifest is uploaded last, so an interrupted upload has no manifest. If the folder already holds a manifest,
        the upload stops unless overwrite=True. Remote files that this run does not write are reported, not deleted.

        Args:
            dry_run (Bool): list what would be uploaded and check the remote folder, without writing. Default True.
            aws_profile (String): AWS profile with write access to the OEDI bucket; None uses the default credentials.
            overwrite (Bool): replace an existing gap model upload in the release folder.
        Returns:
            dict with the S3 url, file count and bytes.
        """
        if not self.industrial_publishable:
            raise RuntimeError(f'The industrial model {self.industrial_version} is not cleared for publication (PUBLISHABLE is False); '
                               'the gap would let a third party derive it. Do not upload.')
        local_manifest = os.path.join(self.output_dir, MANIFEST_NAME)
        if not os.path.exists(local_manifest):
            raise FileNotFoundError(f'No {MANIFEST_NAME} in {self.output_dir}; run write_outputs() first.')
        with open(local_manifest) as f:
            if json.load(f)['version_tag'] != self.version_tag:
                raise ValueError(f'{local_manifest} is for another run')

        prefix, url = oedi_gap_prefix(self.comstock_version), oedi_gap_url(self.comstock_version)
        files = []
        for root, _, names in os.walk(self.output_dir):
            for n in names:
                path = os.path.join(root, n)
                key = prefix + os.path.relpath(path, self.output_dir).replace('\\', '/')
                files.append((path, key))
        files.sort(key=lambda pk: pk[1].endswith(MANIFEST_NAME))  # manifest last
        n_bytes = sum(os.path.getsize(p) for p, _ in files)
        logger.info(f'{"[dry run] " if dry_run else ""}Uploading {len(files):,} files ({n_bytes / 1e9:.2f} GB) from {self.output_dir} to {url}')

        session = boto3.Session(profile_name=aws_profile)
        s3 = session.client('s3', config=botocore.client.Config(max_pool_connections=max_workers + 4))
        try:
            remote = []
            for page in s3.get_paginator('list_objects_v2').paginate(Bucket=OEDI_BUCKET, Prefix=prefix):
                remote += [o['Key'] for o in page.get('Contents', [])]
        except (botocore.exceptions.BotoCoreError, botocore.exceptions.ClientError) as e:
            if not dry_run:
                raise
            logger.warning(f'[dry run] could not list {url}: {e}')
            remote = None
        if remote:
            existing = [k for k in remote if k == prefix + MANIFEST_NAME]
            if existing:
                body = json.loads(s3.get_object(Bucket=OEDI_BUCKET, Key=existing[0])['Body'].read())
                msg = (f"{url} already holds a gap model upload ({body.get('version_tag')}, gap model {body.get('gap_model_version')}, "
                       f"created {body.get('created_utc')}).")
                if not overwrite:
                    raise FileExistsError(msg + ' Pass overwrite=True to replace it.')
                logger.warning(msg + ' It will be overwritten.')
            stale = sorted(set(remote) - {k for _, k in files})
            if stale:
                logger.warning(f'{len(stale)} files in {url} are not part of this run and stay there, e.g. {stale[:5]}')

        if dry_run:
            for p, k in files[:10] + ([] if len(files) <= 10 else files[-1:]):
                logger.info(f'[dry run] {p} -> s3://{OEDI_BUCKET}/{k}')
            return {'url': url, 'files': len(files), 'bytes': n_bytes, 'uploaded': False}

        content_types = {'.csv': 'text/csv', '.json': 'application/json', '.html': 'text/html', '.md': 'text/markdown',
                         '.png': 'image/png', '.parquet': 'application/octet-stream'}

        def put(pk):
            path, key = pk
            extra = {'ContentType': content_types.get(os.path.splitext(path)[1], 'application/octet-stream')}
            s3.upload_file(path, OEDI_BUCKET, key, ExtraArgs=extra)

        body, manifest = files[:-1], files[-1]
        with ThreadPoolExecutor(max_workers=max_workers) as pool:
            for i, _ in enumerate(pool.map(put, body), 1):
                if i % 500 == 0:
                    logger.info(f'Uploaded {i:,} of {len(files):,} files')
        put(manifest)
        logger.info(f'Uploaded {len(files):,} files to {url}')
        return {'url': url, 'files': len(files), 'bytes': n_bytes, 'uploaded': True}

    @staticmethod
    def align_component_to_bas(component, bas, name):
        """
        Restrict a component [TS, BA, MWH] to the EIA-930 BA set. BAs the component has no data for count as 0
        (e.g. a BA with no EIA-861 industrial sales) and get zero rows; component BAs with no EIA-930 demand are dropped.
        Both are logged with their energy so nothing disappears silently.
        """
        bas = pl.Series(BA, bas)
        extra = component.filter(~pl.col(BA).is_in(bas.implode()))
        if extra.height:
            names = sorted(extra[BA].unique().to_list())
            logger.warning(f"{name}: {len(names)} BAs have no EIA-930 demand and are dropped "
                           f"({extra[MWH].sum():,.0f} MWh): {', '.join(names)}")
        missing = bas.filter(~bas.is_in(component[BA].unique().implode())).sort().to_list()
        out = component.filter(pl.col(BA).is_in(bas.implode())).select(TS, BA, MWH)
        if missing:
            logger.info(f"{name}: no profile for {len(missing)} EIA-930 BAs, counted as 0: {', '.join(missing)}")
            zeros = (pl.DataFrame({BA: missing}).join(hourly_timestamps().to_frame(), how='cross')
                     .select(TS, BA, pl.lit(0.0).alias(MWH)))
            out = pl.concat([out, zeros])
        return out.sort(BA, TS)

    def commercial_gap_by_ba(self):
        """
        Commercial Gap by BA = EIA930 demand - T&D losses - (ResStock adjusted + ComStock + Industrial estimate + Transportation sales).
        Computed once and cached on the instance; all component frames are kept as attributes for plotting.
        """
        if self.gap_ba_profiles is not None:
            return self.gap_ba_profiles

        self.total_ba_profiles = EIA930().data
        check_hourly(self.total_ba_profiles, 'EIA930 total', BA)
        bas = self.total_ba_profiles[BA].unique().sort().to_list()

        components = {
            'com_ba_profiles': ('ComStock', CommercialProfile(comstock_version=self.comstock_version, allocation_method=self.com_allocation_method,
                                                              reload_from_saved=self.reload_from_saved).data),
            'res_ba_profiles': ('ResStock adjusted', ResidentialProfile(resstock_version=self.resstock_version, allocation_method=self.res_allocation_method,
                                                                        reload_from_saved=self.reload_from_saved).data),
            'ind_ba_profiles': ('Industrial', self.industrial_profiles()),
        }
        if self.remove_losses:
            components['loss_ba_profiles'] = ('T&D losses', LossProfile(total_ba_profiles=self.total_ba_profiles,
                                                                        load_squared_fraction=self.loss_load_squared_fraction).data)
            components['trn_ba_profiles'] = ('Transportation', self.ba_transportation_profiles())

        aligned = []
        for attr, (name, df) in components.items():
            check_hourly(df, name, BA)
            df = self.align_component_to_bas(df, bas, name)
            setattr(self, attr, df)
            aligned.append(df)

        subtracted = pl.concat(aligned).group_by(TS, BA).agg(pl.col(MWH).sum().alias('_sub'))
        gap = (self.total_ba_profiles.join(subtracted, on=[TS, BA], how='left')
               .select(TS, BA, (pl.col(MWH) - pl.col('_sub').fill_null(0.0)).alias(MWH))
               .sort(BA, TS))
        self.gap_ba_unclipped = gap

        negative = (gap.filter(pl.col(MWH) < 0).group_by(BA)
                    .agg(pl.len().alias('hours'), (-pl.col(MWH).sum()).alias('mwh'))
                    .sort('mwh', descending=True))
        total_negative = negative['mwh'].sum()
        if total_negative > 0:
            logger.info(f'Negative gap hours by BA ({total_negative:,.0f} MWh total): '
                        + ', '.join(f'{ba}: {h} h / {mwh:,.0f} MWh' for ba, h, mwh in negative.iter_rows()))

        if self.trim_negative_gap:
            gap = gap.with_columns(pl.col(MWH).clip(lower_bound=0.0))
            logger.info(f'Trimmed negative gap values to 0, adding {total_negative:,.0f} MWh to the gap.')

        self.gap_ba_profiles = gap
        return gap

    def industrial_profiles(self):
        """Industrial estimate by BA [TS, BA, MWH] from the selected industrial model."""
        if self.industrial_model == 'eer':
            return EERIndustrialProfile(self.industrial_coefficients_path).data
        return IndustrialProfile(basis_lrd_name=self.basis_lrd_name, reload_from_saved=self.reload_from_saved).data

    def ba_transportation_profiles(self):
        """
        EIA-861 Transportation sales by BA (rail and transit), spread evenly over the year. Small, but without it
        transportation load would be counted as commercial gap.
        """
        sales = (clean_861_sales(EIA861(segment='Transportation', measure='Sales').data)
                 .filter(pl.col('BA Code').is_not_null())
                 .group_by(pl.col('BA Code').alias(BA)).agg(pl.col('TRANSPORTATION_Sales_MWh').sum().alias('sales')))
        timestamps = hourly_timestamps()
        return (sales.join(timestamps.to_frame(), how='cross')
                .select(TS, BA, (pl.col('sales') / len(timestamps)).alias(MWH))
                .sort(BA, TS))

    def ba_county_fractions_from_bageo(self):
        """BA -> county fractions from the commercial Structures floor area in each BA territory and county."""
        areas = BAGeography().bldg_areas_long('All Commercial').with_columns(
            # county census FIPS to nhgis county gisjoin: SSCCC -> GSS0CCC0
            pl.format('G{}0{}0', pl.col('county_fips').str.slice(0, 2), pl.col('county_fips').str.slice(2)).alias(COUNTY))
        return fractions(areas, BA, COUNTY, 'area')

    def commercial_electric_gap_by_county(self):
        """
        Allocate the BA commercial gap profiles to counties.
        """
        gap = self.commercial_gap_by_ba()

        if self.gap_allocation_method == 'BAGeo':
            fracs = self.ba_county_fractions_from_bageo()
        elif self.gap_allocation_method == 'CBECS':
            fracs = self.ba_county_fractions_from_cbecs()
        else:
            raise ValueError(f'Cannot allocate gap profiles to counties with method {self.gap_allocation_method} - not supported.')

        gap_bas = gap.select(pl.col(BA).unique())
        dropped = fracs.join(gap_bas, on=BA, how='anti')[BA].unique().sort().to_list()
        if dropped:
            logger.info(f"Dropping {', '.join(dropped)} from BA county fractions (no gap profile)")
            fracs = fracs.join(gap_bas, on=BA, how='semi')
        self.county_fractions = fracs

        # BAs with a gap but no county fractions would lose their gap energy - report it
        lost = (gap.join(fracs.select(pl.col(BA).unique()), on=BA, how='anti')
                .group_by(BA).agg(pl.col(MWH).sum()).sort(BA))
        if lost.height:
            logger.warning(f"{lost.height} BAs have no county fractions; their gap ({lost[MWH].sum():,.0f} MWh) is not allocated: "
                           + ', '.join(f'{ba} ({mwh:,.0f} MWh)' for ba, mwh in lost.iter_rows()))

        return allocate(gap.join(fracs.select(pl.col(BA).unique()), on=BA, how='semi'), fracs, BA, COUNTY, MWH, 'Gap to county')

    def commercial_gas_gap_by_state(self):
        # TODO
        return None

    def load_all_com_bldgs(self):
        path = self.download_truth_data_file(f'truth_data/{self.truth_data_version}/StockE/all_bldgs_with_tracts_for_gap.parquet')
        return pl.read_parquet(path)

    def cbecs_electric_euis(self, min_respondents=5):
        """
        Weighted CBECS 2018 electricity EUI (kWh/ft2) by CBECS building type and census division, as the ratio of weighted sums
        sum(w * kWh) / sum(w * ft2). Cells with fewer than `min_respondents` buildings use the type's national value.

        Returns:
            polars DataFrame with columns [CBECS_BLDG_TYPE, CEN_DIV, EUI], one row for every type x division combination.
        """
        EUI = self.col_name_to_eui(self.ANN_TOT_ELEC_KBTU)
        cbecs = (CBECS(cbecs_year=2018, truth_data_version=self.truth_data_version, reload_from_csv=False).data
                 .select(self.CBECS_BLDG_TYPE, self.CEN_DIV,
                         (pl.col(self.BLDG_WEIGHT) * pl.col(self.ANN_TOT_ELEC_KBTU).fill_null(0.0).fill_nan(0.0)).alias('w_kwh'),
                         (pl.col(self.BLDG_WEIGHT) * pl.col(self.FLR_AREA)).alias('w_sqft'))
                 .collect())

        national = cbecs.filter(pl.col(self.CBECS_BLDG_TYPE).is_not_null()).group_by(self.CBECS_BLDG_TYPE).agg(
            (pl.col('w_kwh').sum() / pl.col('w_sqft').sum()).alias('national_eui'))
        cells = cbecs.group_by(self.CBECS_BLDG_TYPE, self.CEN_DIV).agg(
            (pl.col('w_kwh').sum() / pl.col('w_sqft').sum()).alias('cell_eui'), pl.len().alias('n'))
        divisions = cbecs.select(pl.col(self.CEN_DIV).drop_nulls().unique())

        euis = (national.join(divisions, how='cross')
                .join(cells, on=[self.CBECS_BLDG_TYPE, self.CEN_DIV], how='left')
                .with_columns((pl.col('n').fill_null(0) >= min_respondents).alias('use_cell')))
        n_national = euis.filter(~pl.col('use_cell')).height
        logger.info(f'CBECS electric EUIs: {n_national} of {euis.height} type/division cells use the national value '
                    f'(fewer than {min_respondents} respondents).')
        return (euis.select(self.CBECS_BLDG_TYPE, self.CEN_DIV,
                            pl.when(pl.col('use_cell')).then(pl.col('cell_eui')).otherwise(pl.col('national_eui')).alias(EUI))
                .sort(self.CBECS_BLDG_TYPE, self.CEN_DIV))

    def correct_cbecs_other_eui(self, df):
        """
        Buildings with 'Other' type in CBECS have an unusually large electric EUI - similar to Laboratories or Restaurants. This type is mapped to the 'general' type in the buildings data, which makes up a significant portion of the square footage in certain counties, and since this type isn't mapped to a ComStock building type, this unfairly skews the 'gap' energy consumption by county.
        Instead, we assume that buildings categorized as 'general' in the buildings data are just mis-categorized of other types, and further that the distribution of those unknown types matches the distribution of correctly-categorized buildings for that state.
        So for each building with type 'general', apply the floor-area-weighted mean EUI of the buildings of known types in that state
        (their EUIs already include the national fills, see ba_county_fractions_from_cbecs).
        """
        logger.info("Adjusting 'general' building EUI based on state distribution of known-type buildings")
        EUI = self.col_name_to_eui(self.ANN_TOT_ELEC_KBTU)
        is_other = pl.col(self.CBECS_BLDG_TYPE) == 'Other'
        known = pl.col(self.CBECS_BLDG_TYPE).ne_missing('Other') & pl.col(EUI).is_not_null()
        state_eui = (df.filter(known).group_by('state')
                     .agg(((pl.col('sqft') * pl.col(EUI)).sum() / pl.col('sqft').sum()).alias('_state_eui')))
        return (df.join(state_eui, on='state', how='left')
                .with_columns(pl.when(is_other).then(pl.col('_state_eui')).otherwise(pl.col(EUI)).alias(EUI))
                .with_columns(pl.when(is_other).then(pl.col('sqft') * pl.col(EUI)).otherwise(pl.col(self.ANN_TOT_ELEC_KBTU))
                              .alias(self.ANN_TOT_ELEC_KBTU))
                .drop('_state_eui'))

    def ba_county_fractions_from_cbecs(self):
        """
        BA -> county fractions [BA, COUNTY, FRACTION] of the estimated annual electricity of the gap (not ComStock-modeled)
        commercial buildings: StockE buildings by tract and type, times weighted CBECS electric EUIs by type and census
        division, assigned to BAs through the tract -> utility -> BA map.
        """
        return load_or_build(self.processed_dir, f'gap_county_fractions_from_CBECS_{self.comstock_version}',
                             {'comstock_version': self.comstock_version, 'com_allocation_method': self.com_allocation_method,
                              'comstock_types': sorted(COMSTOCK_TYPES), 'grocery_min_sqft': GROCERY_MIN_SQFT},
                             self._ba_county_fractions_from_cbecs, reload=self.reload_from_saved)

    def _ba_county_fractions_from_cbecs(self):
        not_stocke = [t for t in COMSTOCK_TYPES if t not in STOCKE_TO_CBECS]
        if not_stocke:
            raise ValueError(f'ComStock type keys that are not StockE types: {not_stocke}')
        EUI = self.col_name_to_eui(self.ANN_TOT_ELEC_KBTU)
        ELEC = self.ANN_TOT_ELEC_KBTU

        # state -> census division
        path = self.download_truth_data_file(f'truth_data/{self.truth_data_version}/EIA/CBECS/state_region_division_table.csv')
        state_table = (pl.read_csv(path, infer_schema_length=0)
                       .select(pl.col('FIPS Code').str.zfill(2), pl.col('State').alias(self.STATE_NAME),
                               pl.col('State Code').alias(self.STATE_ABBRV), pl.col('Division').alias(self.CEN_DIV)))

        bldgs = (self.load_all_com_bldgs()
                 .with_columns(pl.col('state').str.slice(1, 2).alias('FIPS Code'))
                 .join(state_table, on='FIPS Code', how='left')
                 .rename({'tract': self.TRACT_ID, 'county': self.COUNTY_ID})
                 .with_columns(pl.col('building_type').cast(pl.String)
                               .replace_strict(STOCKE_TO_CBECS, default=None, return_dtype=pl.String).alias(self.CBECS_BLDG_TYPE)))
        unmapped = bldgs.filter(pl.col(self.CBECS_BLDG_TYPE).is_null())
        if unmapped.height:
            logger.warning(f"StockE building types with no CBECS mapping (excluded, {unmapped['sqft'].sum():,.0f} ft2): "
                           f"{sorted(unmapped['building_type'].cast(pl.String).unique().to_list())}")
        missing_div = bldgs.filter(pl.col(self.CEN_DIV).is_null()).height
        if missing_div:
            logger.warning(f'{missing_div} StockE buildings have no census division (state FIPS not in the state table) and are excluded.')

        # weighted CBECS electric EUIs by type and division, national value where a cell is thin or empty
        bldgs = (bldgs.join(self.cbecs_electric_euis(), on=[self.CBECS_BLDG_TYPE, self.CEN_DIV], how='left')
                 .with_columns((pl.col(EUI) * pl.col('sqft')).alias(ELEC)))
        no_eui = bldgs.filter(pl.col(self.CBECS_BLDG_TYPE).is_not_null() & pl.col(self.CEN_DIV).is_not_null() & pl.col(EUI).is_null())
        if no_eui.height:
            raise ValueError(f'{no_eui.height} mapped StockE buildings have no CBECS EUI; types: '
                             f'{sorted(no_eui[self.CBECS_BLDG_TYPE].unique().to_list())}')

        bldgs = self.correct_cbecs_other_eui(bldgs)

        # BAs and utilities onto buildings; utilities serving more than one BA in a state split the building's energy by customer share
        tract_map = CommercialProfile(comstock_version=self.comstock_version, allocation_method=self.com_allocation_method,
                                      reload_from_saved=True).tract_utility_ba_map()
        bldgs = (bldgs.join(tract_map, on=self.TRACT_ID, how='left', suffix='_map')
                 .with_columns(pl.col(ELEC) * pl.col('ba_share').fill_null(1.0)))

        # some tracts don't map to a utility and/or a BA code - report how much this is
        na = bldgs.filter(pl.col('BA Code').is_null())
        logger.info(f"{na.height} buildings in {na[self.TRACT_ID].n_unique()} tracts could not be mapped to a Balancing Authority. "
                    f"These represent {100 * na['sqft'].sum() / bldgs['sqft'].sum():.3f}% of total floor area and "
                    f"{100 * na[ELEC].sum() / bldgs[ELEC].sum():.3f}% of estimated total electric energy.")

        # the gap buildings: StockE types ComStock doesn't sample, plus grocery below ComStock's size floor
        modeled = pl.col('building_type').cast(pl.String).is_in(list(COMSTOCK_TYPES))
        small_grocery = (pl.col('building_type').cast(pl.String) == 'grocery') & (pl.col('sqft') < GROCERY_MIN_SQFT)
        gap_bldgs = (bldgs.filter(pl.col('BA Code').is_not_null() & (~modeled | small_grocery) & pl.col(ELEC).is_not_null())
                     .select(pl.col('BA Code').alias(BA), pl.col(self.COUNTY_ID).alias(COUNTY), ELEC))
        return fractions(gap_bldgs, BA, COUNTY, ELEC)

    def eia861_reported_sales(self):
        """Cleaned EIA-861 annual sales by sector for the lower 48 + DC (AK and HI have no BAs in the gap)."""
        return (clean_861_sales(EIA861(segment=['Industrial', 'Commercial', 'Residential', 'Transportation'], measure='Sales').data)
                .filter(~pl.col('State').is_in(['AK', 'HI'])))

    def annual_comparison_plot(self):
        """
        Creates an annual comparison stacked barchart of reported EIA sector totals compared to modeled profile totals
        """
        logger.info('Creating Annual Comparison chart.')

        TOTAL = 'EIA930 total MWh'
        IND = 'EIA861 Industrial'
        COM = 'EIA861 Commercial'
        RES = 'EIA861 Residential'
        TRN = 'EIA861 Transportation'
        LOSS = 'T&D Losses (EIA861)'
        GAP = 'Reported Gap'
        COM_M = 'ComStock Total'
        RES_M = 'ResStock Adjusted Total'
        IND_M = 'Industrial Estimated Total'
        TRN_M = 'Transportation'
        LOSS_M = 'T&D Losses'
        GAP_M = 'Commercial Gap'
        UGAP_M = 'Uncategorized Gap'

        gap = self.commercial_gap_by_ba()

        def total(df):
            return df[MWH].sum() if df is not None else 0.0

        sales = self.eia861_reported_sales().select(pl.col('INDUSTRIAL_Sales_MWh', 'COMMERCIAL_Sales_MWh', 'RESIDENTIAL_Sales_MWh',
                                                           'TRANSPORTATION_Sales_MWh').sum()).row(0, named=True)
        loss_total = total(self.loss_ba_profiles) if self.remove_losses else 0.0
        reported = {
            TOTAL: total(self.total_ba_profiles),
            IND: sales['INDUSTRIAL_Sales_MWh'],
            COM: sales['COMMERCIAL_Sales_MWh'],
            RES: sales['RESIDENTIAL_Sales_MWh'],
            TRN: sales['TRANSPORTATION_Sales_MWh'],
            LOSS: loss_total,
        }
        reported[GAP] = reported[TOTAL] - sum(reported[k] for k in [IND, COM, RES, TRN, LOSS])

        modeled = {
            COM_M: total(self.com_ba_profiles),
            RES_M: total(self.res_ba_profiles),
            IND_M: total(self.ind_ba_profiles),
            TRN_M: total(self.trn_ba_profiles) if self.remove_losses else 0.0,
            LOSS_M: loss_total,
        }
        modeled[GAP_M] = reported[COM] - modeled[COM_M]
        modeled[UGAP_M] = total(gap) - modeled[GAP_M]

        reported_categories = [IND, RES, COM, TRN, LOSS, GAP]
        modeled_categories = [IND_M, RES_M, COM_M, TRN_M, LOSS_M, GAP_M, UGAP_M]

        self.annual_comparison = pl.DataFrame({'category': list(reported) + list(modeled),
                                               'value': list(reported.values()) + list(modeled.values())})
        with pl.Config(tbl_rows=-1, float_precision=0):
            logger.info(f'Annual comparison (MWh):\n{self.annual_comparison}')

        # value: [bar color, text color]
        colors = {
            IND: ['orange', 'white'], IND_M: ['orange', 'white'],
            RES: ['purple', 'white'], RES_M: ['purple', 'white'],
            COM: ['green', 'white'], COM_M: ['green', 'white'],
            TRN: ['steelblue', 'white'], TRN_M: ['steelblue', 'white'],
            LOSS: ['saddlebrown', 'white'], LOSS_M: ['saddlebrown', 'white'],
            GAP_M: ['lightgreen', 'black'], GAP: ['grey', 'black'], UGAP_M: ['grey', 'black'],
        }

        fig, ax = plt.subplots(figsize=(12, 8))
        x = np.arange(2)
        for xi, values, categories in [(x[0], reported, reported_categories), (x[1], modeled, modeled_categories)]:
            bottom = 0
            for category in categories:
                value = values[category]
                ax.bar(xi, value, width=0.4, bottom=bottom, label=category, color=colors[category][0], edgecolor='black')
                ax.text(xi, bottom + value / 2, category, ha='center', va='center', fontsize=10, color=colors[category][1])
                bottom += value

        ax.set_xticks(x)
        ax.set_xticklabels(['Reported', 'Modeled'])
        ax.set_ylabel('Annual Electricity Consumption (MWh)')
        ax.set_title('Annual Electricity Consumption Comparison')
        plt.tight_layout()
        plt.savefig(os.path.join(self.plot_dir, f'{ax.title.get_text()}.png'), dpi=600, bbox_inches='tight')
        plt.close(fig)

    def monthly_comparison_plot(self):
        """
        Generates a stacked bar chart comparing EIA reported to modeled sector monthly totals
        """
        TOTAL = 'EIA930 total MWh'
        IND = 'EIA861 Industrial'
        COM = 'EIA861 Commercial'
        RES = 'EIA861 Residential'
        GAP = 'Reported Gap'
        REPORTED = [IND, RES, COM, GAP]
        COM_M = 'ComStock Total'
        RES_M = 'ResStock Adjusted Total'
        IND_M = 'Industrial Estimated Total'
        TRN_M = 'Transportation'
        LOSS_M = 'T&D Losses'
        GAP_M = 'Commercial Gap'
        UGAP_M = 'Uncategorized Gap'
        MODELED = [IND_M, RES_M, COM_M, TRN_M, LOSS_M, GAP_M, UGAP_M]

        self.commercial_gap_by_ba()

        def monthly(df, name):
            # months of the hour-beginning time, so the midnight hour counts in the month it belongs to
            if df is None:
                return pl.DataFrame({'Month': list(range(1, 13)), name: [0.0] * 12}, schema={'Month': pl.Int64, name: pl.Float64})
            return (df.group_by(to_hour_beginning().dt.month().cast(pl.Int64).alias('Month'))
                    .agg(pl.col(MWH).sum().alias(name)))

        sales = (EIA861(type='Monthly', segment=['Industrial', 'Commercial', 'Residential'], measure='Sales').data
                 .filter(~pl.col('State').is_in(['AK', 'HI']))
                 .group_by(pl.col('Month').cast(pl.Int64))
                 .agg(pl.col('INDUSTRIAL_Sales_MWh').sum().alias(IND), pl.col('COMMERCIAL_Sales_MWh').sum().alias(COM),
                      pl.col('RESIDENTIAL_Sales_MWh').sum().alias(RES)))

        frames = [monthly(self.total_ba_profiles, TOTAL), sales,
                  monthly(self.com_ba_profiles, COM_M), monthly(self.res_ba_profiles, RES_M), monthly(self.ind_ba_profiles, IND_M),
                  monthly(self.trn_ba_profiles if self.remove_losses else None, TRN_M),
                  monthly(self.loss_ba_profiles if self.remove_losses else None, LOSS_M)]
        table = frames[0]
        for f in frames[1:]:
            table = table.join(f, on='Month', how='inner')
        table = (table.sort('Month')
                 # reported: the remainder after the sector sales also takes out the transportation and loss estimates
                 .with_columns((pl.col(TOTAL) - pl.col(IND) - pl.col(COM) - pl.col(RES) - pl.col(TRN_M) - pl.col(LOSS_M)).alias(GAP),
                               (pl.col(COM) - pl.col(COM_M)).alias(GAP_M))
                 .with_columns((pl.col(TOTAL) - pl.sum_horizontal(COM_M, RES_M, IND_M, TRN_M, LOSS_M, GAP_M)).alias(UGAP_M)))
        self.monthly_comparison = table
        t = table.to_pandas()
        month_names = [pd.Timestamp(2018, m, 1).strftime('%b') for m in t['Month']]

        fig, ax = plt.subplots(figsize=(12, 6))
        bar_width = 0.4
        x = np.arange(len(t.index))
        colors = dict(zip(REPORTED, ['orange', 'purple', 'green', 'grey']))
        colors.update(dict(zip(MODELED, ['orange', 'purple', 'green', 'steelblue', 'saddlebrown', 'lightgreen', 'grey'])))

        bottom = np.zeros(len(t.index))
        for col in REPORTED:
            ax.bar(x - bar_width / 2, t[col], width=bar_width, bottom=bottom, label=col, color=colors[col], edgecolor='black', hatch='xx')
            bottom += t[col].to_numpy()
        bottom = np.zeros(len(t.index))
        for col in MODELED:
            ax.bar(x + bar_width / 2, t[col], width=bar_width, bottom=bottom, label=col, color=colors[col], edgecolor='black')
            bottom += t[col].to_numpy()

        ax.set_xticks(x)
        ax.set_xticklabels(month_names)
        ax.set_ylabel('Monthly Electricity Consumption (MWh)')
        ax.set_title('Monthly Electricity Consumption Comparison')
        ax.legend(loc='upper left', bbox_to_anchor=(1, 1), fontsize=12)
        ax.axhline(0, color='black', linewidth=0.8)
        ax.grid(axis='y', linestyle='--', alpha=0.7)
        plt.tight_layout()
        plt.savefig(os.path.join(self.plot_dir, f'{ax.title.get_text()}.png'), dpi=600, bbox_inches='tight')
        plt.close(fig)

    def ba_profile_table(self, ba):
        """One BA's EIA-930 total and components as a wide pandas frame indexed by time (for plotting)."""
        parts = {
            'EIA 930 Total': self.total_ba_profiles,
            'Other Commercial + Uncategorized': self.gap_ba_profiles,
            'ComStock': self.com_ba_profiles,
            'ResStock': self.res_ba_profiles,
            'Industrial': self.ind_ba_profiles,
        }
        if self.remove_losses:
            parts['T&D Losses + Transportation'] = pl.concat([self.loss_ba_profiles, self.trn_ba_profiles]).group_by(TS, BA).agg(pl.col(MWH).sum())
        long = pl.concat([df.filter(pl.col(BA) == ba).select(TS, pl.lit(name).alias('part'), MWH) for name, df in parts.items()])
        wide = long.pivot(on='part', index=TS, values=MWH).sort(TS).to_pandas().set_index(TS)
        wide.index.name = None
        if 'T&D Losses + Transportation' not in wide.columns:
            wide['T&D Losses + Transportation'] = 0.0
        return wide[['EIA 930 Total', 'Other Commercial + Uncategorized', 'ComStock', 'ResStock', 'Industrial', 'T&D Losses + Transportation']]

    def plot_profiles(self, aggregation_type, aggregation_key):
        """
        plots all profiles for representative weeks of the year, for a given aggregation type and key
        Args:
            aggregation_type (String): ['BA'] (county and state plots are not implemented)
            aggregation_key (String or List): BA Code, or 'All' or list
        """

        def plot_for_dates(df, key, colors, fig_name):
            dates = {
                'Winter': ['2018-01-15', '2018-01-22'],
                'Spring': ['2018-04-15', '2018-04-22'],
                'Summer': ['2018-07-02', '2018-07-09'],
                'Fall': ['2018-10-15', '2018-10-22'],
            }

            fig, ax = plt.subplots(2, 2, figsize=(14, 10))
            ax = ax.flatten()

            df = df.drop(columns=['EIA 930 Total'], errors='ignore')
            max_val = max(df['ResStock'].loc[start:end].max() for start, end in dates.values())

            for i, (season, date_range) in enumerate(dates.items()):
                data = df.loc[date_range[0]:date_range[1]]
                for col in data.columns:
                    alpha = 1 if col == 'Other Commercial + Uncategorized' else 0.5
                    color = 'black' if col == 'Other Commercial + Uncategorized' else colors[col]
                    ax[i].plot(data.index, data[col], label=col, alpha=alpha, color=color)
                ax[i].xaxis.set_major_formatter(mdates.DateFormatter('%b-%d'))
                ax[i].set_xlabel('Date')
                ax[i].set_xlim(pd.to_datetime(date_range[0]).replace(hour=0, minute=0), pd.to_datetime(date_range[1]).replace(hour=23, minute=0))
                ax[i].set_ylabel('Electricity Demand (MW)')
                ax[i].set_ylim(0, 1.1 * max_val)
                ax[i].set_title(f"{season}: {pd.to_datetime(date_range[0]).strftime('%B %d')} - {pd.to_datetime(date_range[1]).strftime('%d')}")
                ax[i].grid(True)

            handles, labels = ax[0].get_legend_handles_labels()
            fig.legend(handles, labels, loc='upper center', bbox_to_anchor=(0.5, 0.95), fontsize=14, ncol=5)
            fig.suptitle(f'{key} Electric Load Weekly Profiles', fontsize=16)
            plt.savefig(os.path.join(self.plot_dir, fig_name), dpi=600, bbox_inches='tight')
            plt.close(fig)

        def plot_stacked_area_for_days(df, key, colors):
            dates = {
                'Winter': '2018-01-15',
                'Spring': '2018-04-15',
                'Summer': '2018-07-02',
                'Fall': '2018-10-19',
            }

            fig, ax = plt.subplots(2, 2, figsize=(14, 10))
            ax = ax.flatten()

            stacks = ['T&D Losses + Transportation', 'Industrial', 'ResStock', 'ComStock', 'Other Commercial + Uncategorized']
            color_list = [colors[x] for x in stacks]
            data_to_stack = df[stacks]
            data_to_line = df[['EIA 930 Total']]
            max_val = data_to_line.loc[data_to_line.index.floor('D').isin([pd.to_datetime(v) for v in dates.values()])].values.max()

            for i, (season, date) in enumerate(dates.items()):
                day_data = data_to_stack.loc[date]
                ax[i].stackplot(day_data.index, day_data.T, labels=day_data.columns, colors=color_list, alpha=0.8)
                ax[i].plot(data_to_line.loc[date].index, data_to_line.loc[date], label='EIA 930 Total', color='blue', alpha=1)
                ax[i].xaxis.set_major_formatter(mdates.DateFormatter('%H:%M'))
                ax[i].set_ylabel('Electricity Consumption (MWh)')
                ax[i].set_title(f"{season}: {pd.to_datetime(date).strftime('%B %d (%A)')}")
                ax[i].set_ylim(0, 1.1 * max_val)
                ax[i].set_xlim(pd.to_datetime(date).replace(hour=0, minute=0), pd.to_datetime(date).replace(hour=23, minute=0))

            handles, labels = ax[0].get_legend_handles_labels()
            fig.legend(handles, labels, loc='upper center', bbox_to_anchor=(0.5, 0.95), fontsize=10, ncol=5)
            fig.suptitle(f'{key} Electricity Profile Components', fontsize=16)
            fig.tight_layout(rect=[0, 0, 1, 0.96])
            plt.savefig(os.path.join(self.plot_dir, f'{key} Component Profile.png'), dpi=600, bbox_inches='tight')
            plt.close(fig)

        if aggregation_type != 'BA':
            raise ValueError(f"plot_profiles supports aggregation_type 'BA' only, got {aggregation_type}")

        bas = self.commercial_gap_by_ba()[BA].unique().sort().to_list()
        if aggregation_key == 'All':
            keys_to_plot = bas
        elif isinstance(aggregation_key, list):
            keys_to_plot = [key for key in bas if key in aggregation_key]
        elif isinstance(aggregation_key, str) and aggregation_key in bas:
            keys_to_plot = [aggregation_key]
        else:
            logger.error(f'BA {aggregation_key} not found in gap profiles')
            return None

        colors = {
            'EIA 930 Total': 'blue',
            'Other Commercial + Uncategorized': 'grey',
            'ComStock': 'green',
            'ResStock': 'purple',
            'Industrial': 'orange',
            'T&D Losses + Transportation': 'saddlebrown',
        }
        for key in keys_to_plot:
            logger.info(f'Plotting profiles for BA {key}')
            df = self.ba_profile_table(key)
            plot_stacked_area_for_days(df, key, colors)
            plot_for_dates(df, key, colors, f'{key} {aggregation_type} Profiles.png')
