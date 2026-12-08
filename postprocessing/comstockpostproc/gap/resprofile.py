import os
import logging
import calendar

import boto3
import botocore
import numpy as np
import pandas as pd
import polars as pl
import matplotlib.pyplot as plt
from better.model import InverseModel
from buildstock_query import BuildStockQuery

from comstockpostproc.athena_config import ATHENA_WORKGROUP
from comstockpostproc.s3_utilities_mixin import S3UtilitiesMixin
from comstockpostproc.gap.eia861 import EIA861, clean_861_sales
from comstockpostproc.gap.degreedays import DegreeDays
from comstockpostproc.gap.allocation import fractions, allocate
from comstockpostproc.gap.ba_geography import BAGeography
from comstockpostproc.gap.cache import load_or_build
from comstockpostproc.gap.clock import TS, BA, STATE, MWH, KWH, check_hourly, to_hour_beginning, fix_year_start_wrap, YEAR_START_FIX
from comstockpostproc.gap.comprofile import ROUNDED_HOUR_SQL, load_state_labels, bageo_state_ba_fractions, is_release_version
from comstockpostproc.gap.gap_plotting_mixin import GapPlottingMixin

logging.basicConfig(level=logging.INFO)
logger = logging.getLogger(__name__)

MODEL_PARAMETERS = [
    'Heating change temp (F)',
    'Cooling change temp (F)',
    'Base Load (kWh/day/customer)',
    'Heating slope (kWh/day/customer/F)',
    'Cooling slope (kWh/day/customer/F)',
    'R2',
    'RMSE',
]
PER_CUSTOMER = 'kWh per day per customer'


class ResidentialProfile(GapPlottingMixin, S3UtilitiesMixin):
    def __init__(self, truth_data_version='v01', reload_from_saved=True, save_processed=True, resstock_version='2024_amy2018_release_2', allocation_method='EIA'):
        """
        A class to generate residential hourly electricity demand profiles by Balancing Authority. Utilizes ResStock results, modified to better match historical
        aggregate load reported from EIA 861.

        Args:
            truth_data_version: The version of truth data. 'v01'
            reload_from_saved (Bool): reload from processed data if available
            save_processed (Bool): Flag to save out processed files
            resstock_version (String): The version of ResStock to query
            allocation_method (String), ['EIA', 'BAGeo'] the method to allocate residential profile from state-level to BA-level. 'EIA' uses EIA861 data mapping of
                residential sales from state to BA. 'BAGeo' uses BA geography derived from Electric Retail Service Territories and the total Residential structure floor area
                from the Structures dataset. 'EIA' is preferred

        Attributes:
            data (polars.DataFrame): hourly adjusted ResStock electricity by BA [TS, BA, MWH] on the gap clock.
        """
        self.truth_data_version = truth_data_version
        self.reload_from_saved = reload_from_saved
        self.save_processed = save_processed
        self.resstock_version = resstock_version
        self.resstock_profiles_filename = f'resstock_{self.resstock_version}_load_by_state'
        if is_release_version(resstock_version):
            # 'amy2018_r1_2025' and later OEDI releases: partitioned parquet tables, '..kwh' column names
            self.metadata_table = f'resstock_{resstock_version}_md_by_state_parquet'
            self.timeseries_table = f'resstock_{resstock_version}_ts_by_state'
            self.net_elec_col = 'out.electricity.net.energy_consumption..kwh'
            self.join_on_state = True
        else:
            self.metadata_table = f'resstock_{resstock_version}_metadata_state_vu'
            self.timeseries_table = f'resstock_{resstock_version}_by_state_vu'
            self.net_elec_col = 'out.electricity.net.energy_consumption'
            self.join_on_state = False
        self.allocation_method = allocation_method
        if allocation_method not in ('EIA', 'BAGeo'):
            raise ValueError(f'Cannot allocate residential profiles to BA with method {allocation_method} - not supported')

        current_dir = os.path.dirname(os.path.abspath(__file__))
        self.truth_data_dir = os.path.join(current_dir, '..', '..', 'truth_data', self.truth_data_version)
        self.processed_dir = os.path.join(self.truth_data_dir, 'gap_processed')
        self.output_dir = os.path.join(current_dir, 'output')

        self.s3_client = boto3.client('s3', config=botocore.client.Config(max_pool_connections=50))

        self.states_to_plot = ['CA', 'CO', 'FL', 'IL', 'MN', 'NY', 'TX', 'WA']

        self.data = load_or_build(self.processed_dir, f'res_ba_profiles_{self.allocation_method}_{self.resstock_version}',
                                  {'resstock_version': resstock_version, 'allocation_method': allocation_method, 'year_start_fix': YEAR_START_FIX},
                                  self.res_ba_profiles, reload=reload_from_saved, save=save_processed)

    def resstock_net_elec_hourly(self):
        """Queries resstock for hour-ending total net electricity by state."""
        run = BuildStockQuery(workgroup=ATHENA_WORKGROUP,
                              db_name='buildstock_sdr',
                              table_name=(self.metadata_table, self.timeseries_table, None),
                              db_schema='resstock_oedi',
                              buildstock_type='resstock',
                              skip_reports=True)
        query = f"""
        select
            {ROUNDED_HOUR_SQL} as "rounded_hour",
            sum("t2"."{self.net_elec_col}" * "t1"."weight") as "total_net_electricity",
            "t1"."state" as "state"
        from
            "{self.metadata_table}" as "t1"
        inner join
            "{self.timeseries_table}" as "t2"
        on
            "t1"."bldg_id" = "t2"."bldg_id"{' and "t1"."state" = "t2"."state"' if self.join_on_state else ''}
        where
            "t1"."upgrade" = 0 and
            "t2"."upgrade" = 0
        group by
            {ROUNDED_HOUR_SQL},
            "t1"."state"
        order by
            "rounded_hour"
        """
        logger.info('Querying Athena for timeseries ResStock results. This will take a while (approx 7min).')
        df = pl.from_pandas(run.execute(query))
        df.write_parquet(os.path.join(self.truth_data_dir, f'{self.resstock_profiles_filename}.parquet'))
        return df

    def resstock_hourly_by_state(self):
        """ResStock hourly net electricity by state [TS, STATE, KWH], from the truth data file or Athena."""
        local_path = os.path.join(self.truth_data_dir, f'{self.resstock_profiles_filename}.parquet')
        if os.path.exists(local_path):
            logger.info('Reloading ResStock timestep state profiles from truth data')
            df = pl.read_parquet(local_path)
        else:
            df = self.resstock_net_elec_hourly()
        df = (df.group_by(pl.col('rounded_hour').cast(pl.Datetime('us')).alias(TS), pl.col('state').alias(STATE))
              .agg(pl.col('total_net_electricity').sum().alias(KWH))
              .sort(STATE, TS))
        check_hourly(df, 'ResStock', STATE)
        df = fix_year_start_wrap(df, 'ResStock', KWH)
        return df

    def adjust_state_residential_profiles(self):
        """
        Uses ten years of EIA861 Monthly total reported residential electricity consumption per residential customer by state, and monthly state population-weighted
        degree-days to generate a 5-parameter change point model using the LBNL Better inverse regression model. Creates a similar 5P model for daily total ResStock demand per customer against
        daily state population-weighted degree-days. Then computes daily adjustment factors that scale the ResStock results so that the resulting 5P model matches the EIA 861 model parameters

        Returns the adjusted hourly profiles by state [TS, STATE, KWH] on the gap clock.
        """
        return load_or_build(self.processed_dir, f'res_hourly_by_state_adjusted_{self.resstock_version}',
                             {'resstock_version': self.resstock_version, 'year_start_fix': YEAR_START_FIX}, self._adjust_state_residential_profiles,
                             reload=self.reload_from_saved, save=self.save_processed)

    def _adjust_state_residential_profiles(self):
        hourly = self.resstock_hourly_by_state()

        # daily totals on hour-beginning time, so the hour ending at midnight counts in the day it belongs to
        daily = (hourly.group_by(STATE, to_hour_beginning().dt.date().alias('date')).agg(pl.col(KWH).sum())
                 .sort(STATE, 'date'))

        daily_dds = DegreeDays(freq='Daily', year=2018).data
        monthly_dds = DegreeDays(freq='Monthly', year='All').data

        # EIA 861 Monthly Residential MWh per customer by state and month, all years; and 2018 customer counts
        eiam = EIA861(type='Monthly', year='All', segment='Residential', measure=['Sales', 'Customers']).data
        eiam_per_customer = (eiam.group_by('Year', 'Month', 'State')
                             .agg((pl.col('RESIDENTIAL_Sales_MWh') / pl.col('RESIDENTIAL_Customers_ct')).sum().alias('mwh_per_customer'))
                             .rename({'Year': 'year', 'Month': 'month'}))
        customers_2018 = (eiam.filter(pl.col('Year') == 2018).group_by('Month', 'State')
                          .agg(pl.col('RESIDENTIAL_Customers_ct').sum().alias('customer_ct'))
                          .rename({'Month': 'month'}))

        # days in month (2018 calendar, as the EIA monthly totals are averaged per day of a 2018-length month)
        days_in_month = pl.DataFrame({'month': list(range(1, 13)), 'num_days': [calendar.monthrange(2018, m)[1] for m in range(1, 13)]})

        # The calibration needs daily degree days, which cover CONUS states only (DC uses MD). Other states (AK and HI,
        # in ResStock amy2018_r1_2025 and later) have no EIA-930 BA in the gap, so they are left out here.
        dd_states = set(daily_dds[STATE].unique().to_list()) | {'DC'}
        dropped = sorted(set(daily[STATE].unique().to_list()) - dd_states)
        if dropped:
            dropped_kwh = daily.filter(pl.col(STATE).is_in(dropped))[KWH].sum()
            logger.info(f'ResStock states without daily degree days, not calibrated and left out: {dropped} ({dropped_kwh / 1e9:,.1f} TWh)')
            daily = daily.filter(~pl.col(STATE).is_in(dropped))
            hourly = hourly.filter(~pl.col(STATE).is_in(dropped))

        corrections = []
        params = []
        for col in daily[STATE].unique().sort().to_list():
            state = 'MD' if col == 'DC' else col  # no degree days for DC, use Maryland instead

            # EIA: monthly kWh per day per customer against monthly average temperature
            eia_df = (eiam_per_customer.filter(pl.col('State') == col).select('year', 'month', 'mwh_per_customer')
                      .join(monthly_dds.filter(pl.col(STATE) == state).select('year', 'month', 'cdd', 'hdd'),
                            on=['year', 'month'], how='full', coalesce=True)
                      .sort('year', 'month')
                      .join(days_in_month, on='month', how='left')
                      .with_columns((pl.col('mwh_per_customer') * 1e3 / pl.col('num_days')).alias(PER_CUSTOMER),
                                    (65 + pl.col('cdd') / pl.col('num_days') - pl.col('hdd') / pl.col('num_days')).alias('avg_temp')))
            eia_model = InverseModel(eia_df['avg_temp'].to_numpy(), eia_df[PER_CUSTOMER].to_numpy(), PER_CUSTOMER)
            eia_model.fit_model()

            # ResStock: daily kWh per day per customer (2018 EIA customer counts) against daily average temperature
            res_df = (daily.filter(pl.col(STATE) == col).select('date', KWH)
                      .with_columns(pl.col('date').dt.month().cast(pl.Int64).alias('month'))
                      .join(customers_2018.filter(pl.col('State') == col).select('month', 'customer_ct'), on='month', how='left')
                      .with_columns((pl.col(KWH) / pl.col('customer_ct')).alias(PER_CUSTOMER))
                      .join(daily_dds.filter(pl.col(STATE) == state).select('date', 'cdd', 'hdd'), on='date', how='full', coalesce=True)
                      .sort('date')
                      # float: InverseModel.piecewise_linear (np.piecewise) returns the dtype of its input, so integer
                      # temperatures truncate every model prediction and scaling factor to a whole number (the pandas
                      # version did this, reading integer degree days from csv; up to ~1% per state annually, 1-4% day to day)
                      .with_columns((65 + pl.col('cdd') - pl.col('hdd')).cast(pl.Float64).alias('avg_temp')))
            res_model = InverseModel(res_df['avg_temp'].to_numpy(), res_df[PER_CUSTOMER].to_numpy(), PER_CUSTOMER)
            res_model.fit_model()

            # daily scaling factors: EIA model over ResStock model at the ResStock daily temperatures
            temps = res_df['avg_temp'].to_numpy()
            factor = InverseModel.piecewise_linear(temps, *eia_model.p) / InverseModel.piecewise_linear(temps, *res_model.p)
            corrections.append(res_df.select('date', pl.lit(col).alias(STATE), pl.Series('factor', factor)))

            for source, model in [('EIA Reported', eia_model), ('ResStock', res_model)]:
                params.append({STATE: col, 'source': source,
                               **dict(zip(MODEL_PARAMETERS, list(model.model_p) + [model.R_Squared(), model.rmse()]))})

            if state in self.states_to_plot:
                self.plot_state_models(state, col, res_model, eia_model, params[-2:], res_df, eia_df)

        self.regression_model_params = pl.DataFrame(params)

        # apply the daily factors to every hour of the (hour-beginning) day
        corrections = pl.concat(corrections)
        return (hourly.with_columns(to_hour_beginning().dt.date().alias('date'))
                .join(corrections, on=[STATE, 'date'], how='left')
                .select(TS, STATE, (pl.col(KWH) * pl.col('factor')).alias(KWH))
                .sort(STATE, TS))

    def plot_state_models(self, state, col, res_model, eia_model, params, res_df, eia_df):
        """Plot the EIA and ResStock inverse models for a state, with the 2018 monthly ResStock averages."""
        rounding = [1, 1, 2, 2, 2, 2, 3]
        model_df = pd.DataFrame({f"{col} {p['source']}": [round(p[k], r) for k, r in zip(MODEL_PARAMETERS, rounding)] for p in params},
                                index=MODEL_PARAMETERS)
        res_monthly = (res_df.group_by('month').agg(pl.col(KWH).sum(), pl.col('customer_ct').mean())
                       .join(eia_df.filter(pl.col('year') == 2018).select('month', 'avg_temp', 'num_days'), on='month')
                       .with_columns((pl.col(KWH) / pl.col('num_days') / pl.col('customer_ct')).alias(PER_CUSTOMER))
                       .sort('month'))
        self.plot_inverse_models(state, res_model, eia_model, model_df, res_monthly.to_pandas())

    def res_ba_profiles(self):
        """
        Apportions the adjusted ResStock state profiles to Balancing Authorities, with state -> BA fractions from either
        'EIA': EIA-861 residential sales by state and BA (cleaned, AK and HI excluded), or
        'BAGeo': the share of each state's residential Structures floor area in each BA territory.
        """
        adjusted = self.adjust_state_residential_profiles()

        if self.allocation_method == 'BAGeo':
            logger.info('Allocating Residential profiles from state to BA based on BA Mapping and Structures data.')
            fracs = bageo_state_ba_fractions(BAGeography(), 'Residential', load_state_labels(self, self.truth_data_version))
        else:
            logger.info('Allocating Residential profiles from state to BA based on EIA 861 reported data.')
            sales = (clean_861_sales(EIA861(type='Annual', segment='Residential', measure='Sales').data)
                     .filter(~pl.col('State').is_in(['AK', 'HI']) & pl.col('BA Code').is_not_null())
                     .rename({'State': STATE, 'BA Code': BA}))
            # TODO: include Short data?
            fracs = fractions(sales, STATE, BA, 'RESIDENTIAL_Sales_MWh')

        out = allocate(adjusted, fracs, STATE, BA, KWH, 'ResStock')
        return out.select(TS, BA, (pl.col(KWH) / 1e3).alias(MWH))  # kWh to MWh

    def monthly_by_state(self, df, value):
        """Monthly totals by state (hour-beginning months) of a long hourly frame, in MWh, as a wide pandas frame for plotting."""
        monthly = (df.group_by(STATE, to_hour_beginning().dt.month().alias('Month')).agg((pl.col(value).sum() / 1e3).alias('MWh'))
                   .pivot(on=STATE, index='Month', values='MWh').sort('Month'))
        return monthly.to_pandas().set_index('Month')

    def plot_monthly_adjustment_comparison_for_state(self, state, output_dir):
        """Plots the monthly raw and adjusted ResStock electricity by state against the monthly EIA data"""
        raw = self.monthly_by_state(self.resstock_hourly_by_state(), KWH)
        if state not in raw.columns:
            logger.error(f'{state} not found in ResStock data')
            return

        eia = (EIA861(type='Monthly', year=2018, segment='Residential', measure='Sales').data
               .filter(pl.col('State') == state).group_by('Month').agg(pl.col('RESIDENTIAL_Sales_MWh').sum().alias(state))
               .sort('Month').to_pandas().set_index('Month'))

        self.plot_side_by_side_bar_charts(raw[[state]], eia, 'ResStock Unmodified', 'EIA-861M 2018',
                                          f'{state}_resstock_vs_eia_monthly', output_dir)
        adjusted = self.monthly_by_state(self.adjust_state_residential_profiles(), KWH)
        self.plot_side_by_side_bar_charts(adjusted[[state]], eia, 'ResStock Adjusted', 'EIA-861M 2018',
                                          f'{state}_resstock_adjusted_vs_eia_monthly', output_dir)

    def plot_inverse_models(self, state, res_model, eia_model, model_df, res_monthly_df):
        """
        Plots the inverse models for the ResStock and EIA data
        """

        def plot_model(model, ax, colors=None, label=None):
            if colors is None:
                colors = ['blue', 'orange']
            temp_plot = np.linspace(np.nanmin(model.temperature), np.nanmax(model.temperature), 100)
            load_plot = InverseModel.piecewise_linear(temp_plot, *model.p)
            ax.scatter(model.temperature, model.eui, color=colors[0], alpha=0.5, s=1, label=label[0])
            ax.plot(temp_plot, load_plot, color=colors[1], linestyle='--', lw=1, label=label[1])
            ax.set_xlabel('Average Temperature (F)')
            ax.set_ylabel(model.energy_type)
            ax.set_ylim(ymin=0)

        fig, ax = plt.subplots(figsize=(14, 6))

        plot_model(res_model, ax, colors=['blue', 'darkblue'], label=['ResStock Daily Average', 'ResStock Regression Model'])
        plot_model(eia_model, ax, colors=['red', 'darkred'], label=['EIA 861 Reported Monthly', 'EIA Regression Model'])

        fig.suptitle(f'Inverse Models for ResStock and EIA 861 Residential Electricity Consumption for {state}')

        # add table of model params
        table_ax = fig.add_axes([0.1, -0.25, 0.8, 0.3])
        table_ax.axis('off')
        table_data = model_df.reset_index().values
        col_labels = ['Parameter'] + list(model_df.columns)
        table = table_ax.table(cellText=table_data, colLabels=col_labels, cellLoc='center', loc='center')
        table.auto_set_font_size(False)
        table.set_fontsize(10)
        table.auto_set_column_width(col=list(range(len(col_labels))))

        # add scatter of the monthly average data
        ax.scatter(res_monthly_df['avg_temp'], res_monthly_df[PER_CUSTOMER], color='midnightblue', marker='X', s=10,
                   label='ResStock Monthly Average')
        ax.legend()

        fig_sub_dir = os.path.abspath(os.path.join(self.output_dir, 'resprofile_plots'))
        os.makedirs(fig_sub_dir, exist_ok=True)
        plt.savefig(os.path.join(fig_sub_dir, f'{state}_inverse_model_comparison.jpg'), dpi=600, bbox_inches='tight')
        plt.close(fig)
