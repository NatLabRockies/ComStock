import os
import logging
import numpy as np
import pandas as pd
import polars as pl
import matplotlib.pyplot as plt
import matplotlib.dates as mdates
from sklearn.metrics import mean_absolute_error, mean_squared_error, r2_score
from sklearn.linear_model import LinearRegression
from sklearn.ensemble import HistGradientBoostingRegressor
from comstockpostproc.gap.eia861 import EIA861, clean_861_sales
from comstockpostproc.gap.clock import TS, BA, MWH, hourly_timestamps
from comstockpostproc.gap.cache import load_or_build
from comstockpostproc.gap.lrd import LoadResearchData
from comstockpostproc.gap.versioning import slug

logging.basicConfig(level=logging.INFO)
logger = logging.getLogger(__name__)

# dates of 2018 major holidays
MAJ_HOLIDAYS = [
    '2018-01-01', '2018-05-28', 
    '2018-07-04', '2018-09-03',
    '2018-11-22', '2018-11-23',
    '2018-12-24', '2018-12-25',
]

class IndustrialProfile():
    # The industrial profile is subtracted from public EIA-930 demand next to public ComStock and ResStock profiles,
    # so it can be derived from the published gap. Only set this True for a model whose output may be published
    # (the current model is built from public utility load research data). See industrial_eer.py for one that is not.
    PUBLISHABLE = True

    @staticmethod
    def version_for(basis_lrd_name):
        """Version label of the industrial model, used in gap output folder names and the manifest."""
        return f'lrd_{slug(basis_lrd_name)}'

    def __init__(self, truth_data_version='v01', reload_from_saved=True, save_processed=True, basis_lrd_name='First Energy PA', validation_plots=False):
        """
        A class to produce estimated industrial electrical load profiles by Balancing Authority
            Parameters:
                basis_lrd_name (String): name of LRD source to generate Industrial Profiles from
                validation_plots (Bool): plot the model against the source, AES Ohio and PG&E LRD when profiles are generated
        """

        self.truth_data_version = truth_data_version
        self.basis_lrd_name = basis_lrd_name
        self.reload_from_saved = reload_from_saved
        self.save_processed = save_processed
        self.validation_plots = validation_plots
        current_dir = os.path.dirname(os.path.abspath(__file__))
        self.truth_data_dir = os.path.join(current_dir, '..','..','truth_data', self.truth_data_version)
        self.processed_dir = os.path.join(self.truth_data_dir, 'gap_processed')
        self.output_dir = os.path.join(current_dir, 'output')

        # data (polars.DataFrame): hourly industrial estimate by BA [TS, BA, MWH] on the gap clock
        name = f"ba_ind_profiles_lrd_{self.basis_lrd_name.replace(' ', '_').replace('&', 'and')}"
        self.data = load_or_build(self.processed_dir, name, {'basis_lrd_name': basis_lrd_name}, self.ba_ind_profiles,
                                  reload=reload_from_saved, save=save_processed)

    def add_model_parameters(self, df):
        """
        Adds regression parameters to dataframe..
            Parameters:
                df (DataFrame): Timeseries LRD data with DateTime index
            
            Returns:
                df (DataFrame) Dataframe with 'hour', 'cos_hour' and 'wknd_or_maj_hol' columns added.
        """
        # calendar features from the hour-beginning time, so the hour ending at midnight belongs to the day it ends
        hb = df.index - pd.Timedelta(hours=1)

        # hour of day
        df['hour'] = hb.hour

        # day of week
        df['dow'] = hb.weekday

        # cos of hour
        df['cos_hour'] = np.cos(2 * np.pi * df['hour'] / 24)

        # weekend or major holiday
        wknd = hb.weekday.isin([5, 6]).astype(int)
        hol = hb.strftime('%Y-%m-%d').isin(MAJ_HOLIDAYS).astype(int)
        df['wknd_or_maj_hol'] = wknd | hol

        self.model_parameters = ['hour', 'dow', 'wknd_or_maj_hol', 'cos_hour']

        return df
    
    def create_linear_model(self, df):
        """
        Creates linear regression model from timeseries data
            Parameters:
                df (DataFrame): Timeseries data with 'hour', 'cos_hour', 'wknd_or_maj_hol', 'target' columns
                
            Returns:
                model (LinearRegression): Regression model
        """
        # train model on whole year of data
        x_train = df[self.model_parameters]
        y_train = df['target']

        model = LinearRegression()
        model.fit(x_train, y_train)

        return model
    
    def create_hgbr_model(self, df):
        """
        Creates a Histogram Gradiant-boosting Regressor model from timeseries data
        https://scikit-learn.org/stable/modules/generated/sklearn.ensemble.HistGradientBoostingRegressor.html
            Parameters:
                df (DataFrame): Timeseries data with 'hour', 'dow', 'wknd_or_maj_hol', 'cos_hour', 'target' columns

            Returns:
                model (HIstGradiantBoostingRegressor): Regression model
        """

        # trained on the whole year: there is no hold-out, so fit statistics from apply_regression on this data are in-sample
        X = df[self.model_parameters]
        Y = df['target']

        model = HistGradientBoostingRegressor(max_iter=500, random_state=42)
        model.fit(X, Y)

        return model
    
    def apply_regression(self, df, model):
        """
        Applies regression model to predict unitized load from hour of day and day of year
        Parameters:
            df (DataFrame): Timeseries dataframe with DateTime index
            model (LinearRegression) regression model
            
        Returns:
            df (DataFrame): dataframe with 'predicted' column
        """
        df = self.add_model_parameters(df)
        df['predicted'] = model.predict(df[
            [
                'hour',
                'dow',
                'wknd_or_maj_hol',
                'cos_hour'
            ]
        ])

        self.mae = mean_absolute_error(df['target'], df['predicted'])
        self.mse = mean_squared_error(df['target'], df['predicted'])
        self.r_sq = r2_score(df['target'], df['predicted'])

        return df
    
    def ba_ind_profiles(self):
        """
        Generates estimated load profiles for industrial sector by Balancing Authority
        """

        # load LRD
        lrd_data = LoadResearchData(utility_name=self.basis_lrd_name).data
        
        # select industrial profiles
        ind_lrd = lrd_data.filter(like='Industrial_Total_kWh')

        # unitize profiles and take mean
        ind_lrd_unit = ind_lrd.div(ind_lrd.sum(axis=0), axis=1)
        ind_lrd_unit['target'] = ind_lrd_unit.mean(axis=1)

        # generate regression model from selected lrd
        ind_lrd_unit = self.add_model_parameters(ind_lrd_unit)
        model = self.create_hgbr_model(ind_lrd_unit)

        # in-sample fit on the source LRD
        self.apply_regression(ind_lrd_unit, model)
        logger.info(f'Industrial model in-sample fit on {self.basis_lrd_name}: R2 {self.r_sq:.3f}')

        if self.validation_plots:
            self.plot_validation(ind_lrd_unit, model)

        # load total industrial sales by BA from EIA 861 (same filters and BA crosswalk as the other components)
        ind_ba_sales = (clean_861_sales(EIA861(segment='Industrial', measure='Sales').data)
                        .filter(pl.col('BA Code').is_not_null())
                        .group_by(pl.col('BA Code').alias(BA)).agg(pl.col('INDUSTRIAL_Sales_MWh').sum().alias('sales')))

        # unitized profile for the gap year, renormalized so each BA's annual total equals its EIA-861 sales
        timestamps = hourly_timestamps()
        features = self.add_model_parameters(pd.DataFrame(index=pd.DatetimeIndex(timestamps.to_pandas())))
        unitized = model.predict(features[self.model_parameters])
        unitized = pl.DataFrame({TS: timestamps, 'share': unitized / unitized.sum()})

        return (ind_ba_sales.join(unitized, how='cross')
                .select(TS, BA, (pl.col('share') * pl.col('sales')).alias(MWH))
                .sort(BA, TS))

    def plot_validation(self, ind_lrd_unit, model):
        """Plot the model against the source LRD and the AES Ohio and PG&E LRD (also loads those datasets)."""
        self.run_regression_and_plot_sample_weeks(self.apply_regression(ind_lrd_unit, model), model, f'{self.basis_lrd_name} Industrial Load')

        aes_ohio_lrd = LoadResearchData(utility_name='AES Ohio').data
        aes_ohio_ind = aes_ohio_lrd['Industrial'].to_frame()
        aes_ohio_ind_unit = aes_ohio_ind.div(aes_ohio_ind.sum(axis=0), axis=1)
        aes_ohio_ind_unit.rename(columns={'Industrial': 'target'}, inplace=True)
        aes_ohio_ind_unit_out = self.apply_regression(aes_ohio_ind_unit, model)
        self.run_regression_and_plot_sample_weeks(aes_ohio_ind_unit_out, model, 'AES Ohio Industrial Load')

        pge_lrd = LoadResearchData(utility_name='PG&E').data
        pge_unit = pge_lrd.div(pge_lrd.sum(axis=0), axis=1)
        pge_unit['target'] = pge_unit.mean(axis=1)
        pge_unit_out = self.apply_regression(pge_unit, model)
        self.run_regression_and_plot_sample_weeks(pge_unit_out, model, 'PG&E Industrial Load')

    def run_regression_and_plot_sample_weeks(self, lrd_df, model, name):
        """
        Plots the predicted vs actual values for representative weeks of the year
            Parameters:
                lrd_df (DataFrame): Timeseries dataframe with DateTime index
                model (RegressionModel): regression model (e.g., LinearRegression, HistGradientBoostingRegressor)
        """
        params = self.model_parameters

        # representative dates
        dates = {
            'Winter': ['2018-01-15', '2018-01-22'],
            'Spring': ['2018-04-15', '2018-04-22'],
            'Summer': ['2018-07-02', '2018-07-09'],
            'Fall': ['2018-10-15', '2018-10-22'],
        }

        # create figure and axes
        fig, ax = plt.subplots(2, 2, figsize=(14,10))
        ax = ax.flatten()
        
        slices = [lrd_df['target'].loc[start: end] for start, end in dates.values()]
        max_value = max([s.max() for s in slices])

        for i, (season ,date_range) in enumerate(dates.items()):
            # select data for chosen range
            data = lrd_df.loc[date_range[0]: date_range[1]]

            # prepare features
            x_range = data[params]
            y_pred = model.predict(x_range)

            # plot actual vs predicted values
            ax[i].plot(data.index, data['target'], label='Actual', color='blue')
            ax[i].plot(data.index, y_pred, label='Predicted', color='orange', linestyle='--')
            ax[i].xaxis.set_major_formatter(mdates.DateFormatter('%b-%d'))
            ax[i].set_xlim(pd.to_datetime(date_range[0]).replace(hour=0, minute=0), pd.to_datetime(date_range[1]).replace(hour=23, minute=0))
            # ax[i].set_xlabel('Date')
            ax[i].set_ylabel('Annual Unitized Load')
            ax[i].set_ylim(0, max_value * 1.1)
            ax[i].set_title(f"{season}: {pd.to_datetime(date_range[0]).strftime('%B %d')} - {pd.to_datetime(date_range[1]).strftime('%d')}")
            # ax[i].set_title(f'{season}: {date_range[0]} - {date_range[1]}')
            # ax[i].legend()
            ax[i].grid(True)
            for label in ax[i].get_xticklabels():
                label.set_horizontalalignment('left')

        handles, labels = ax[0].get_legend_handles_labels()
        fig.legend(handles, labels, loc='upper center', ncol=2, fontsize=10, bbox_to_anchor=(0.5, 0.95),)
        fig.suptitle(f'{name} - Actual vs Predicted', fontsize=16)
        fig.tight_layout(rect=[0, 0, 1, 0.96])
        fig_name = f'{name}_IndProfile.png'
        fig_path = os.path.join(self.output_dir, fig_name)
        plt.savefig(fig_path, dpi=600, bbox_inches='tight')
        plt.close()
