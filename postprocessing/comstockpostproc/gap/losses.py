import os
import logging
import numpy as np
import pandas as pd
from comstockpostproc.gap.eia861 import EIA861, clean_861_sales
from comstockpostproc.gap.clock import check_hourly_index

logger = logging.getLogger(__name__)


class LossProfile():
    def __init__(self, total_ba_profiles, truth_data_version='v01', year=2018, load_squared_fraction=0.7):
        """
        Hourly transmission and distribution losses by Balancing Authority, to subtract from EIA-930 demand.

        Annual losses: EIA-861 Operational Data reports 'Total Energy Losses' for each utility and state. Utilities that only
        sell for resale (G&T co-ops, transmission owners) report losses but have no retail rows to place them in a BA, so losses
        are summed by state and expressed per MWh of retail sales in that state. Each BA's annual loss is then
        sum over states of (state loss ratio x retail sales in that state and BA), using the cleaned EIA-861 sales (all sectors).

        Hourly shape: losses grow with load (I^2 R) on top of a no-load part (transformer cores). For each BA with demand D(t):
            w(t) = (1 - k) * D(t) + k * D(t)^2 / mean(D)
            L(t) = L_annual * w(t) / sum(w)
        where k = load_squared_fraction.

        Args:
            total_ba_profiles (DataFrame): EIA-930 hourly demand by BA (gap clock), used for the loss shape and the cross-check.
            truth_data_version (String): truth data version
            year (Int): EIA-861 data year
            load_squared_fraction (Float): k above, between 0 (losses proportional to load) and 1 (proportional to load squared)

        Attributes:
            data (DataFrame): hourly losses in MWh by BA, same index as total_ba_profiles
            annual_by_ba (DataFrame): annual losses, retail sales, EIA-930 demand and the 930-minus-sales difference by BA
        """
        if not 0.0 <= load_squared_fraction <= 1.0:
            raise ValueError(f'load_squared_fraction must be between 0 and 1, got {load_squared_fraction}')
        self.truth_data_version = truth_data_version
        self.year = year
        self.k = load_squared_fraction
        current_dir = os.path.dirname(os.path.abspath(__file__))
        self.truth_data_dir = os.path.join(current_dir, '..', '..', 'truth_data', self.truth_data_version)

        check_hourly_index(total_ba_profiles, 'EIA930 total', year)
        annual = self.annual_losses_by_ba()
        self.annual_by_ba = self.cross_check(annual, total_ba_profiles)
        self.data = self.hourly_losses(annual, total_ba_profiles)

    def load_operational_data(self):
        """Utility x state losses and retail sales from EIA-861 Operational Data (sheet 'States')."""
        filename = f'Operational_Data_{self.year}.xlsx'
        path = os.path.join(self.truth_data_dir, filename)
        if not os.path.exists(path):
            raise FileNotFoundError(
                f'{path} not found. It is in the EIA-861 {self.year} archive '
                f'(https://www.eia.gov/electricity/data/eia861/archive/zip/f861{self.year}.zip).')
        df = pd.read_excel(path, sheet_name='States', header=[0, 1, 2], na_values=['.'])
        df.columns = [c[2].split('\n')[0].strip() for c in df.columns]
        df = df[df['Data Year'] == self.year]
        df = df.astype({'Utility Number': int})
        for col in ['Retail Sales', 'Total Energy Losses']:
            df[col] = pd.to_numeric(df[col], errors='coerce').fillna(0.0)
        return df[['Utility Number', 'Utility Name', 'State', 'Retail Sales', 'Total Energy Losses']]

    def annual_losses_by_ba(self):
        ops = self.load_operational_data()
        state_losses = ops.groupby('State')['Total Energy Losses'].sum()

        sales = clean_861_sales(EIA861(segment='Total', measure='Sales').data)
        sales = sales.dropna(subset=['BA Code'])
        state_ba_sales = sales.groupby(['State', 'BA Code'])['TOTAL_Sales_MWh'].sum()
        state_sales = state_ba_sales.groupby(level='State').sum()

        ratio = (state_losses / state_sales).dropna()
        ratio = ratio[np.isfinite(ratio)]
        logger.info('T&D loss ratio (losses per MWh of retail sales) by state: '
                    f'median {ratio.median():.3f}, min {ratio.min():.3f} ({ratio.idxmin()}), max {ratio.max():.3f} ({ratio.idxmax()})')
        no_ratio = sorted(set(state_sales.index) - set(ratio.index))
        if no_ratio:
            logger.warning(f'No loss data for states {no_ratio}; using the national median ratio {ratio.median():.3f}')
            for s in no_ratio:
                ratio[s] = ratio.median()

        losses = state_ba_sales.mul(ratio, level='State')
        self.loss_ratio_by_state = ratio
        return pd.DataFrame({
            'losses_mwh': losses.groupby(level='BA Code').sum(),
            'retail_sales_mwh': state_ba_sales.groupby(level='BA Code').sum(),
        })

    def cross_check(self, annual, total_ba_profiles):
        """Compare losses to EIA-930 demand minus EIA-861 retail sales; flag BAs where they disagree."""
        out = annual.reindex(total_ba_profiles.columns)
        out['eia930_mwh'] = total_ba_profiles.sum()
        out['demand_minus_sales_mwh'] = out['eia930_mwh'] - out['retail_sales_mwh']
        out['losses_over_difference'] = out['losses_mwh'] / out['demand_minus_sales_mwh']
        flagged = out[(out['losses_over_difference'] > 1.0) | (out['losses_over_difference'] < 0.4) | out['losses_mwh'].isna()]
        if len(flagged):
            logger.warning('BAs where reported losses disagree with EIA-930 demand minus EIA-861 sales (ratio outside 0.4-1.0, or no data):\n'
                           + flagged[['eia930_mwh', 'retail_sales_mwh', 'losses_mwh', 'losses_over_difference']].round(3).to_string())
        tot = out[['eia930_mwh', 'retail_sales_mwh', 'losses_mwh']].sum()
        logger.info(f"Losses {tot['losses_mwh']:,.0f} MWh = {100 * tot['losses_mwh'] / tot['eia930_mwh']:.1f}% of EIA-930 demand; "
                    f"EIA-930 demand minus EIA-861 sales = {100 * (tot['eia930_mwh'] - tot['retail_sales_mwh']) / tot['eia930_mwh']:.1f}%")
        return out

    def hourly_losses(self, annual, total_ba_profiles):
        bas = [ba for ba in total_ba_profiles.columns if ba in annual.index]
        demand = total_ba_profiles[bas]
        weights = (1.0 - self.k) * demand + self.k * demand.pow(2) / demand.mean()
        shape = weights / weights.sum()
        return shape.mul(annual.loc[bas, 'losses_mwh'], axis=1)
