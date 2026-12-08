import os
import logging

import polars as pl

from comstockpostproc.gap.eia861 import EIA861, clean_861_sales, read_excel_raw, header_rows
from comstockpostproc.gap.clock import TS, BA, MWH, check_hourly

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
            total_ba_profiles (polars.DataFrame): EIA-930 hourly demand [TS, BA, MWH] on the gap clock, used for the loss shape and the cross-check.
            truth_data_version (String): truth data version
            year (Int): EIA-861 data year
            load_squared_fraction (Float): k above, between 0 (losses proportional to load) and 1 (proportional to load squared)

        Attributes:
            data (polars.DataFrame): hourly losses [TS, BA, MWH]
            annual_by_ba (polars.DataFrame): annual losses, retail sales, EIA-930 demand and the 930-minus-sales difference by BA
        """
        if not 0.0 <= load_squared_fraction <= 1.0:
            raise ValueError(f'load_squared_fraction must be between 0 and 1, got {load_squared_fraction}')
        self.truth_data_version = truth_data_version
        self.year = year
        self.k = load_squared_fraction
        current_dir = os.path.dirname(os.path.abspath(__file__))
        self.truth_data_dir = os.path.join(current_dir, '..', '..', 'truth_data', self.truth_data_version)

        check_hourly(total_ba_profiles, 'EIA930 total', BA, year)
        annual = self.annual_losses_by_ba()
        self.annual_by_ba = self.cross_check(annual, total_ba_profiles)
        self.data = self.hourly_losses(annual, total_ba_profiles)

    def load_operational_data(self):
        """Utility x state losses and retail sales from EIA-861 Operational Data (sheet 'States')."""
        path = os.path.join(self.truth_data_dir, f'Operational_Data_{self.year}.xlsx')
        if not os.path.exists(path):
            raise FileNotFoundError(
                f'{path} not found. It is in the EIA-861 {self.year} archive '
                f'(https://www.eia.gov/electricity/data/eia861/archive/zip/f861{self.year}.zip).')
        raw = read_excel_raw(path, 'States')
        names = [u.split('\n')[0].strip() for u in header_rows(raw, 3)[2]]
        df = raw.slice(3).rename(dict(zip(raw.columns, names)))
        return (df.filter(pl.col('Data Year') == str(self.year))
                .select(pl.col('Utility Number').cast(pl.Int64), 'Utility Name', 'State',
                        pl.col('Retail Sales', 'Total Energy Losses').cast(pl.Float64, strict=False).fill_null(0.0)))

    def annual_losses_by_ba(self):
        ops = self.load_operational_data()
        state_losses = ops.group_by('State').agg(pl.col('Total Energy Losses').sum())

        sales = clean_861_sales(EIA861(segment='Total', measure='Sales').data).filter(pl.col('BA Code').is_not_null())
        state_ba_sales = sales.group_by('State', 'BA Code').agg(pl.col('TOTAL_Sales_MWh').sum())
        state_sales = state_ba_sales.group_by('State').agg(pl.col('TOTAL_Sales_MWh').sum())

        ratio = (state_sales.join(state_losses, on='State', how='inner')
                 .select('State', (pl.col('Total Energy Losses') / pl.col('TOTAL_Sales_MWh')).alias('ratio'))
                 .filter(pl.col('ratio').is_finite()))
        median = ratio['ratio'].median()
        lo, hi = ratio.sort('ratio').row(0), ratio.sort('ratio').row(-1)
        logger.info('T&D loss ratio (losses per MWh of retail sales) by state: '
                    f'median {median:.3f}, min {lo[1]:.3f} ({lo[0]}), max {hi[1]:.3f} ({hi[0]})')
        no_ratio = state_sales.join(ratio, on='State', how='anti')['State'].sort().to_list()
        if no_ratio:
            logger.warning(f'No loss data for states {no_ratio}; using the national median ratio {median:.3f}')
            ratio = pl.concat([ratio, pl.DataFrame({'State': no_ratio, 'ratio': [median] * len(no_ratio)})])
        self.loss_ratio_by_state = ratio.sort('State')

        return (state_ba_sales.join(ratio, on='State', how='left')
                .group_by(pl.col('BA Code').alias(BA))
                .agg((pl.col('TOTAL_Sales_MWh') * pl.col('ratio')).sum().alias('losses_mwh'),
                     pl.col('TOTAL_Sales_MWh').sum().alias('retail_sales_mwh'))
                .sort(BA))

    def cross_check(self, annual, total_ba_profiles):
        """Compare losses to EIA-930 demand minus EIA-861 retail sales; flag BAs where they disagree."""
        out = (total_ba_profiles.group_by(BA).agg(pl.col(MWH).sum().alias('eia930_mwh'))
               .join(annual, on=BA, how='left')
               .with_columns((pl.col('eia930_mwh') - pl.col('retail_sales_mwh')).alias('demand_minus_sales_mwh'))
               .with_columns((pl.col('losses_mwh') / pl.col('demand_minus_sales_mwh')).alias('losses_over_difference'))
               .select(BA, 'losses_mwh', 'retail_sales_mwh', 'eia930_mwh', 'demand_minus_sales_mwh', 'losses_over_difference')
               .sort(BA))
        r = pl.col('losses_over_difference')
        flagged = out.filter((r > 1.0) | (r < 0.4) | pl.col('losses_mwh').is_null())
        if flagged.height:
            with pl.Config(tbl_rows=-1, float_precision=3):
                logger.warning('BAs where reported losses disagree with EIA-930 demand minus EIA-861 sales (ratio outside 0.4-1.0, or no data):\n'
                               + str(flagged.select(BA, 'eia930_mwh', 'retail_sales_mwh', 'losses_mwh', 'losses_over_difference')))
        demand, sales, losses = out.select(pl.col('eia930_mwh', 'retail_sales_mwh', 'losses_mwh').sum()).row(0)
        logger.info(f'Losses {losses:,.0f} MWh = {100 * losses / demand:.1f}% of EIA-930 demand; '
                    f'EIA-930 demand minus EIA-861 sales = {100 * (demand - sales) / demand:.1f}%')
        return out

    def hourly_losses(self, annual, total_ba_profiles):
        k = self.k
        d = pl.col(MWH)
        w = (1.0 - k) * d + k * d.pow(2) / d.mean().over(BA)
        return (total_ba_profiles.join(annual.select(BA, 'losses_mwh'), on=BA, how='inner')
                .with_columns(w.alias('_w'))
                .select(TS, BA, (pl.col('_w') / pl.col('_w').sum().over(BA) * pl.col('losses_mwh')).alias(MWH))
                .sort(BA, TS))
