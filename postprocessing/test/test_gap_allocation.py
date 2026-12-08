"""Unit tests for the Commercial Gap model helpers, on small synthetic data (no S3 or Athena access)."""
import numpy as np
import pandas as pd
import pytest

from comstockpostproc.gap.allocation import state_ba_fractions, allocate_state_profiles_to_ba
from comstockpostproc.gap.clock import hourly_index, check_hourly_index
from comstockpostproc.gap.eia861 import clean_861_sales, map_861_ba_to_930
from comstockpostproc.gap.commercialgap import CommercialGap
from comstockpostproc.gap.losses import LossProfile


@pytest.fixture
def index():
    return hourly_index(2018)


def test_hourly_index_is_hour_ending_8760(index):
    assert len(index) == 8760
    assert index[0] == pd.Timestamp('2018-01-01 01:00')
    assert index[-1] == pd.Timestamp('2019-01-01 00:00')


def test_check_hourly_index_rejects_shifted(index):
    df = pd.DataFrame({'A': 1.0}, index=index - pd.Timedelta(hours=1))
    with pytest.raises(ValueError, match='not on the gap clock'):
        check_hourly_index(df, 'shifted')


def test_state_ba_fractions_rows_sum_to_one():
    df = pd.DataFrame({
        'state': ['CO', 'CO', 'CO', 'WY'],
        'BA Code': ['PSCO', 'WACM', 'PSCO', 'PACE'],
        'kwh': [3.0, 1.0, 1.0, 2.0],
    })
    fr = state_ba_fractions(df, 'state', 'kwh')
    assert np.allclose(fr.sum(axis=1), 1.0)
    assert fr.loc['CO', 'PSCO'] == pytest.approx(0.8)
    assert fr.loc['WY', 'PSCO'] == 0.0


def test_state_ba_fractions_requires_ba():
    df = pd.DataFrame({'state': ['CO'], 'BA Code': [None], 'kwh': [1.0]})
    with pytest.raises(ValueError):
        state_ba_fractions(df, 'state', 'kwh')


def test_allocation_conserves_energy(index):
    rng = np.random.default_rng(0)
    profiles = pd.DataFrame({'CO': rng.random(len(index)), 'WY': rng.random(len(index)), 'UT': rng.random(len(index))}, index=index)
    fractions = pd.DataFrame({'PSCO': [0.8, 0.0], 'WACM': [0.2, 0.3], 'PACE': [0.0, 0.7]}, index=['CO', 'WY'])
    ba = allocate_state_profiles_to_ba(profiles, fractions, 'test')
    # UT has no fractions, so only CO + WY are allocated
    assert ba.to_numpy().sum() == pytest.approx(profiles[['CO', 'WY']].to_numpy().sum())
    assert ba['PSCO'].sum() == pytest.approx(0.8 * profiles['CO'].sum())
    assert set(ba.columns) == {'PSCO', 'WACM', 'PACE'}


def test_clean_861_sales_filters():
    df = pd.DataFrame({
        'Utility Number': [1, 2, 3, 99999, 5],
        'Part': ['A', 'B', 'C', 'A', 'A'],
        'Ownership': ['Investor Owned', 'Retail Power Marketer', 'Investor Owned', None, 'Behind the Meter'],
        'BA Code': ['PJM', 'PJM', 'PJM', 'PJM', 'PJM'],
        'COMMERCIAL_Sales_MWh': [10.0, 5.0, 5.0, 1.0, 2.0],
    })
    out = clean_861_sales(df)
    # Part C (delivery half) and Behind the Meter rows are removed; 99999 state adjustments are kept
    assert out['Utility Number'].tolist() == [1, 2, 99999]


def test_861_ba_crosswalk():
    codes = pd.Series(['CPLW', 'SEPA', 'PJM'])
    assert map_861_ba_to_930(codes).tolist() == ['CPLE', 'SOCO', 'PJM']


def test_align_component_fills_missing_bas_with_zero(index):
    comp = pd.DataFrame({'PJM': 1.0, 'XXX': 2.0}, index=index)
    out = CommercialGap.align_component_to_bas(comp, ['PJM', 'GVL'], 'test')
    assert list(out.columns) == ['PJM', 'GVL']
    assert (out['GVL'] == 0).all()
    assert (out['PJM'] == 1).all()


@pytest.mark.parametrize('k', [0.0, 0.7, 1.0])
def test_loss_shape_sums_to_annual(index, k):
    rng = np.random.default_rng(1)
    demand = pd.DataFrame({'PJM': 100 + 50 * rng.random(len(index)), 'ERCO': 80 + 40 * rng.random(len(index))}, index=index)
    annual = pd.DataFrame({'losses_mwh': [1000.0, 500.0]}, index=['PJM', 'ERCO'])
    lp = LossProfile.__new__(LossProfile)
    lp.k = k
    hourly = lp.hourly_losses(annual, demand)
    assert hourly['PJM'].sum() == pytest.approx(1000.0)
    assert hourly['ERCO'].sum() == pytest.approx(500.0)
    # losses are larger in higher-demand hours, and more so for larger k
    corr = np.corrcoef(hourly['PJM'], demand['PJM'])[0, 1]
    assert corr > 0.99
    if k == 0.0:
        assert np.allclose(hourly['PJM'] / demand['PJM'], 1000.0 / demand['PJM'].sum())
