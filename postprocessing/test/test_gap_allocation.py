"""Unit tests for the Commercial Gap model helpers, on small synthetic data (no S3 or Athena access)."""
import json
import os

import numpy as np
import polars as pl
import pytest
from datetime import datetime

from comstockpostproc.gap.allocation import fractions, allocate, FRACTION
from comstockpostproc.gap.cache import load_or_build
from comstockpostproc.gap.clock import TS, BA, STATE, MWH, hourly_timestamps, check_hourly
from comstockpostproc.gap.eia861 import EIA861, clean_861_sales, map_861_ba_to_930, header_rows, auto_cast
from comstockpostproc.gap.commercialgap import CommercialGap
from comstockpostproc.gap.losses import LossProfile


@pytest.fixture
def timestamps():
    return hourly_timestamps(2018)


def profiles(timestamps, geo_col, values):
    """Long hourly frame from {geo: array}."""
    return pl.concat([pl.DataFrame({TS: timestamps, geo_col: [g] * len(timestamps), MWH: v}) for g, v in values.items()])


def test_hourly_timestamps_are_hour_ending_8760(timestamps):
    assert len(timestamps) == 8760
    assert timestamps[0] == datetime(2018, 1, 1, 1)
    assert timestamps[-1] == datetime(2019, 1, 1, 0)


def test_check_hourly_rejects_shifted_and_incomplete(timestamps):
    good = profiles(timestamps, BA, {'PJM': np.ones(8760)})
    check_hourly(good, 'good', BA)
    shifted = good.with_columns(pl.col(TS) - pl.duration(hours=1))
    with pytest.raises(ValueError, match='not on the gap clock'):
        check_hourly(shifted, 'shifted', BA)
    with pytest.raises(ValueError, match='not on the gap clock'):
        check_hourly(good.head(8759), 'short', BA)


def test_fractions_sum_to_one_and_drop_empty():
    df = pl.DataFrame({
        STATE: ['CO', 'CO', 'CO', 'WY', 'UT'],
        BA: ['PSCO', 'WACM', 'PSCO', 'PACE', 'PACE'],
        'kwh': [3.0, 1.0, 1.0, 2.0, 0.0],
    })
    fr = fractions(df, STATE, BA, 'kwh')
    sums = fr.group_by(STATE).agg(pl.col(FRACTION).sum())
    assert np.allclose(sums[FRACTION], 1.0)
    assert fr.filter((pl.col(STATE) == 'CO') & (pl.col(BA) == 'PSCO'))[FRACTION].item() == pytest.approx(0.8)
    assert 'UT' not in fr[STATE].to_list()  # zero total: not allocated


def test_fractions_require_target():
    df = pl.DataFrame({STATE: ['CO'], BA: [None], 'kwh': [1.0]}, schema={STATE: pl.String, BA: pl.String, 'kwh': pl.Float64})
    with pytest.raises(ValueError):
        fractions(df, STATE, BA, 'kwh')


def test_allocation_conserves_energy(timestamps):
    rng = np.random.default_rng(0)
    state = profiles(timestamps, STATE, {'CO': rng.random(8760), 'WY': rng.random(8760), 'UT': rng.random(8760)})
    fr = pl.DataFrame({STATE: ['CO', 'CO', 'WY', 'WY'], BA: ['PSCO', 'WACM', 'WACM', 'PACE'], FRACTION: [0.8, 0.2, 0.3, 0.7]})
    ba = allocate(state, fr, STATE, BA, MWH, 'test')
    # UT has no fractions, so only CO + WY are allocated
    assert ba[MWH].sum() == pytest.approx(state.filter(pl.col(STATE) != 'UT')[MWH].sum())
    assert ba.filter(pl.col(BA) == 'PSCO')[MWH].sum() == pytest.approx(0.8 * state.filter(pl.col(STATE) == 'CO')[MWH].sum())
    assert set(ba[BA].unique()) == {'PSCO', 'WACM', 'PACE'}
    check_hourly(ba, 'allocated', BA)


def test_allocation_rejects_bad_fractions(timestamps):
    state = profiles(timestamps, STATE, {'CO': np.ones(8760)})
    fr = pl.DataFrame({STATE: ['CO', 'CO'], BA: ['PSCO', 'WACM'], FRACTION: [0.8, 0.3]})
    with pytest.raises(ValueError, match='do not sum to 1'):
        allocate(state, fr, STATE, BA, MWH, 'test')


def test_clean_861_sales_filters():
    df = pl.DataFrame({
        'Utility Number': [1, 2, 3, 99999, 5, 6],
        'Part': ['A', 'B', 'C', 'A', 'A', None],
        'Ownership': ['Investor Owned', 'Retail Power Marketer', 'Investor Owned', None, 'Behind the Meter', 'Municipal'],
        'BA Code': ['PJM', 'PJM', 'PJM', 'PJM', 'PJM', 'CPLW'],
        'COMMERCIAL_Sales_MWh': [10.0, 5.0, 5.0, 1.0, 2.0, 3.0],
    })
    out = clean_861_sales(df)
    # Part C (delivery half) and Behind the Meter rows are removed; 99999 state adjustments and rows with a
    # missing Part or Ownership are kept
    assert out['Utility Number'].to_list() == [1, 2, 99999, 6]
    assert out['BA Code'].to_list() == ['PJM', 'PJM', 'PJM', 'CPLE']
    assert clean_861_sales(df.lazy()).collect().height == 4


def test_861_ba_crosswalk():
    codes = pl.Series(['CPLW', 'SEPA', 'PJM'])
    assert map_861_ba_to_930(codes).to_list() == ['CPLE', 'SOCO', 'PJM']


def test_861_sales_header_names():
    raw = pl.DataFrame([
        ['Utility Characteristics', None, 'RESIDENTIAL', None, 'COMMERCIAL'],
        [None, None, 'Revenues', 'Sales', 'Sales'],
        ['Data Year', 'Data Type\nO = Observed', 'Thousand Dollars', 'Megawatthours', 'Megawatthours'],
        ['2018', 'O', '1', '2', '3'],
    ], orient='row')
    assert EIA861.sales_column_names(raw) == ['Data Year', 'Data Type', 'RESIDENTIAL_Revenues_kUSD', 'RESIDENTIAL_Sales_MWh', 'COMMERCIAL_Sales_MWh']
    assert header_rows(raw, 2)[0] == ['Utility Characteristics', 'Utility Characteristics', 'RESIDENTIAL', 'RESIDENTIAL', 'COMMERCIAL']


def test_auto_cast_like_pandas():
    df = auto_cast(pl.DataFrame({'a': ['1', '2'], 'b': ['1.5', '.'], 'c': ['x', '1'], 'd': ['3', '.']}))
    assert df.schema == pl.Schema({'a': pl.Int64, 'b': pl.Float64, 'c': pl.String, 'd': pl.Float64})
    assert df['b'].null_count() == 1


def test_cache_rebuilds_when_parameters_change(tmp_path):
    calls = []

    def build():
        calls.append(1)
        return pl.DataFrame({'x': [len(calls)]})

    a = load_or_build(str(tmp_path), 'frame', {'version': 'a'}, build)
    b = load_or_build(str(tmp_path), 'frame', {'version': 'a'}, build)
    c = load_or_build(str(tmp_path), 'frame', {'version': 'b'}, build)
    d = load_or_build(str(tmp_path), 'frame', {'version': 'b'}, build, reload=False)
    assert (a['x'].item(), b['x'].item(), c['x'].item(), d['x'].item()) == (1, 1, 2, 3)
    with open(os.path.join(tmp_path, 'frame.meta.json')) as f:
        assert json.load(f)['params'] == {'version': 'b'}


def test_align_component_fills_missing_bas_with_zero(timestamps):
    comp = profiles(timestamps, BA, {'PJM': np.ones(8760), 'XXX': np.full(8760, 2.0)})
    out = CommercialGap.align_component_to_bas(comp, ['PJM', 'GVL'], 'test')
    assert sorted(out[BA].unique().to_list()) == ['GVL', 'PJM']
    assert (out.filter(pl.col(BA) == 'GVL')[MWH] == 0).all()
    assert (out.filter(pl.col(BA) == 'PJM')[MWH] == 1).all()
    check_hourly(out, 'aligned', BA)


@pytest.mark.parametrize('k', [0.0, 0.7, 1.0])
def test_loss_shape_sums_to_annual(timestamps, k):
    rng = np.random.default_rng(1)
    pjm, erco = 100 + 50 * rng.random(8760), 80 + 40 * rng.random(8760)
    demand = profiles(timestamps, BA, {'PJM': pjm, 'ERCO': erco})
    annual = pl.DataFrame({BA: ['PJM', 'ERCO'], 'losses_mwh': [1000.0, 500.0]})
    lp = LossProfile.__new__(LossProfile)
    lp.k = k
    hourly = lp.hourly_losses(annual, demand)
    p = hourly.filter(pl.col(BA) == 'PJM').sort(TS)[MWH].to_numpy()
    assert p.sum() == pytest.approx(1000.0)
    assert hourly.filter(pl.col(BA) == 'ERCO')[MWH].sum() == pytest.approx(500.0)
    # losses are larger in higher-demand hours
    assert np.corrcoef(p, pjm)[0, 1] > 0.99
    if k == 0.0:
        assert np.allclose(p / pjm, 1000.0 / pjm.sum())
