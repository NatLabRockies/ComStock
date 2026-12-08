"""Shared helpers to allocate state-level hourly profiles to Balancing Authorities."""
import logging
import numpy as np
import pandas as pd

logger = logging.getLogger(__name__)


def state_ba_fractions(df, state_col, value_col, ba_col='BA Code'):
    """
    Fraction of each state's `value_col` in each BA, as a (state x BA) DataFrame whose rows sum to 1.
    Rows with no BA must be removed by the caller (and their share logged) before calling.
    """
    if df[ba_col].isna().any():
        raise ValueError('state_ba_fractions: rows without a BA must be removed first')
    by_state_ba = df.groupby([state_col, ba_col])[value_col].sum().unstack(ba_col, fill_value=0.0)
    totals = by_state_ba.sum(axis=1)
    empty = totals[totals <= 0].index.tolist()
    if empty:
        logger.warning(f'States with no {value_col} in any BA (not allocated): {empty}')
        by_state_ba = by_state_ba.drop(index=empty)
        totals = totals.drop(index=empty)
    return by_state_ba.div(totals, axis=0)


def allocate_state_profiles_to_ba(state_profiles, fractions, name):
    """
    Allocate wide hourly state profiles (columns = states) to BAs with a (state x BA) fraction table.
    Energy is conserved for every state that has both a profile and fractions; any state missing from
    either side is logged with its energy.
    """
    states = [s for s in state_profiles.columns if s in fractions.index]
    no_fracs = [s for s in state_profiles.columns if s not in fractions.index]
    if no_fracs:
        lost = state_profiles[no_fracs].sum()
        logger.warning(f"{name}: states with a profile but no BA fractions (not allocated): "
                       + ', '.join(f'{s} ({v:,.0f})' for s, v in lost.items()))
    no_profile = [s for s in fractions.index if s not in state_profiles.columns]
    if no_profile:
        logger.info(f'{name}: states with BA fractions but no profile: {no_profile}')

    fr = fractions.loc[states]
    ba_profiles = state_profiles[states].dot(fr)
    if not np.isclose(ba_profiles.to_numpy().sum(), state_profiles[states].to_numpy().sum(), rtol=1e-9):
        raise ValueError(f'{name}: state to BA allocation does not conserve energy')
    ba_profiles = ba_profiles.loc[:, (fr != 0).any(axis=0)]
    ba_profiles.columns.name = None
    return ba_profiles
