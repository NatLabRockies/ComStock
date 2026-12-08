"""
Compare two Commercial Gap model runs (for example two ComStock releases or two industrial models) from their output folders.
The report focuses on the component(s) whose hourly values differ between the runs.

Each run folder is one written by CommercialGap.write_outputs(): it needs gap_model_manifest.json,
by_ba/gap_components_by_ba.parquet and summary/metrics.json. The comparison goes to
output/commercial_gap_model/comparisons/{tag A}__vs__{tag B}/ as comparison.html (self-contained), comparison.md,
tables/*.csv and figures/*.png.

    python -m comstockpostproc.gap.compare_runs <run folder A (reference)> <run folder B (new)>
"""
import argparse
import json
import logging
import os

import matplotlib
import matplotlib.pyplot as plt
import numpy as np
import polars as pl
from matplotlib.colors import LinearSegmentedColormap, TwoSlopeNorm

from comstockpostproc.gap.clock import TS, BA, to_hour_beginning
from comstockpostproc.gap.summary_report import COLORS, INK, INK_2, GRID, _style, write_report
from comstockpostproc.gap.versioning import MANIFEST_NAME

logger = logging.getLogger(__name__)

COLS = ['eia930_mwh', 'comstock_mwh', 'resstock_mwh', 'industrial_mwh', 'losses_mwh', 'transportation_mwh', 'gap_unclipped_mwh', 'gap_mwh']
NAMES = {'eia930_mwh': 'EIA-930 demand', 'comstock_mwh': 'ComStock', 'resstock_mwh': 'ResStock', 'industrial_mwh': 'Industrial',
         'losses_mwh': 'T&D losses', 'transportation_mwh': 'Transportation', 'gap_unclipped_mwh': 'Gap before trimming',
         'gap_mwh': 'Commercial gap (published)'}
REF_COLOR, NEW_COLOR = COLORS['gap'], COLORS['comstock']
DIVERGING = LinearSegmentedColormap.from_list('blue_gray_orange', ['#1757ac', '#6aabf1', '#ececec', '#f9a77f', '#c4511a'])
MONTHS = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec']


def _load(run_dir):
    with open(os.path.join(run_dir, MANIFEST_NAME)) as f:
        manifest = json.load(f)
    with open(os.path.join(run_dir, 'summary', 'metrics.json')) as f:
        metrics = json.load(f)
    ba = pl.read_parquet(os.path.join(run_dir, 'by_ba', 'gap_components_by_ba.parquet'))
    for c in COLS:
        if c not in ba.columns:
            ba = ba.with_columns(pl.lit(0.0).alias(c))
    hb = to_hour_beginning()
    ba = ba.with_columns(hb.dt.hour().alias('hour'), hb.dt.month().alias('month'), (hb.dt.weekday() >= 6).alias('weekend'))
    return manifest, metrics, ba


class GapRunComparison:
    def __init__(self, run_a, run_b, output_dir=None, label_a=None, label_b=None):
        """run_a is the reference run, run_b the new one; differences are B - A."""
        self.man_a, self.met_a, self.ba_a = _load(run_a)
        self.man_b, self.met_b, self.ba_b = _load(run_b)
        va, vb = self.man_a['versions'], self.man_b['versions']
        differing = [k for k in sorted(set(va) | set(vb)) if va.get(k) != vb.get(k)]
        self.label_a = label_a or ' / '.join(str(va.get(k)) for k in differing) or 'run A'
        self.label_b = label_b or ' / '.join(str(vb.get(k)) for k in differing) or 'run B'
        if output_dir is None:
            # name the folder by the versions that differ only: the full tags exceed the Windows path limit
            diff = [f'{k}_{va.get(k)}_vs_{vb.get(k)}' for k in differing]
            name = '__'.join(diff) or f"{self.man_a['version_tag']}_rerun"
            output_dir = os.path.join(os.path.dirname(os.path.abspath(run_a)), 'comparisons', name)
        self.out_dir = output_dir
        self.fig_dir = os.path.join(output_dir, 'figures')
        self.table_dir = os.path.join(output_dir, 'tables')
        for p in [self.out_dir, self.fig_dir, self.table_dir]:
            os.makedirs(p, exist_ok=True)
        self.nat_a = self.ba_a.group_by(TS, 'hour', 'month', 'weekend').agg(pl.col(COLS).sum()).sort(TS)
        self.nat_b = self.ba_b.group_by(TS, 'hour', 'month', 'weekend').agg(pl.col(COLS).sum()).sort(TS)
        # components whose national hourly values differ; the figures and BA table show the first one
        j = self.nat_a.select(TS, *COLS[1:6]).join(self.nat_b.select(TS, *COLS[1:6]), on=TS, suffix='_b')
        self.changed = [c for c in COLS[1:6] if (j[c] - j[c + '_b']).abs().max() > 1e-6 * max(j[c].abs().mean(), 1.0)]
        self.comp = self.changed[0] if self.changed else 'comstock_mwh'
        self.comp_name = NAMES[self.comp]

    # ------------------------------------------------------------------ tables
    def run_table(self):
        rows = []
        for key, a, b in [('version_tag', self.man_a['version_tag'], self.man_b['version_tag']),
                          ('gap_model_version', self.man_a['gap_model_version'], self.man_b['gap_model_version']),
                          *[(f'versions.{k}', self.man_a['versions'].get(k), self.man_b['versions'].get(k)) for k in self.man_a['versions']],
                          *[(f'options.{k}', str(self.man_a['options'].get(k)), str(self.man_b['options'].get(k))) for k in self.man_a['options']],
                          ('git_commit', self.man_a.get('git_commit'), self.man_b.get('git_commit')),
                          ('created_utc', self.man_a.get('created_utc'), self.man_b.get('created_utc'))]:
            rows.append((key, str(a), str(b), '' if a == b else 'differs'))
        return pl.DataFrame(rows, schema=['item', self.label_a, self.label_b, 'note'], orient='row')

    def national_table(self):
        a = self.nat_a.select(pl.col(COLS).sum()).row(0, named=True)
        b = self.nat_b.select(pl.col(COLS).sum()).row(0, named=True)
        rows = [(NAMES[c], a[c] / 1e6, b[c] / 1e6, (b[c] - a[c]) / 1e6, 100 * (b[c] - a[c]) / a[c] if a[c] else None) for c in COLS]
        trim_a, trim_b = a['gap_mwh'] - a['gap_unclipped_mwh'], b['gap_mwh'] - b['gap_unclipped_mwh']
        rows.append(('Negative gap trimmed to 0', trim_a / 1e6, trim_b / 1e6, (trim_b - trim_a) / 1e6, 100 * (trim_b - trim_a) / trim_a if trim_a else None))
        return pl.DataFrame(rows, schema=['quantity', f'{self.label_a} TWh', f'{self.label_b} TWh', 'change TWh', 'change %'], orient='row')

    def metrics_table(self):
        na, nb = self.met_a['negative'], self.met_b['negative']
        ha, hb = self.met_a['national_hourly'], self.met_b['national_hourly']
        rows = [
            ('Gap share of EIA-930 demand (%)', 100 * self.met_a['gap_share_of_eia930'], 100 * self.met_b['gap_share_of_eia930']),
            ('Negative BA-hours', na['ba_hours'], nb['ba_hours']),
            ('Negative BA-hours (%)', na['ba_hours_pct'], nb['ba_hours_pct']),
            ('Negative energy before trimming (TWh)', na['negative_twh'], nb['negative_twh']),
            ('BAs with negative hours', na['bas_with_negative_hours'], nb['bas_with_negative_hours']),
            ('BAs with a negative annual gap', na['bas_negative_annual_gap'], nb['bas_negative_annual_gap']),
            ('Median BA share of negative hours (%)', na['ba_negative_hours_pct_quantiles']['p50'], nb['ba_negative_hours_pct_quantiles']['p50']),
            ('Counties with negative hours', na['counties_with_negative_hours'], nb['counties_with_negative_hours']),
            ('Median county share of negative hours (%)', na['county_negative_hours_pct_quantiles']['p50'], nb['county_negative_hours_pct_quantiles']['p50']),
            ('National gap mean (GW)', ha['mean_gw'], hb['mean_gw']),
            ('National gap peak (GW)', ha['peak_gw'], hb['peak_gw']),
            ('National gap peak hour (hour ending, EST)', ha['peak_hour_ending_est'], hb['peak_hour_ending_est']),
            ('National gap minimum (GW)', ha['min_gw'], hb['min_gw']),
            ('National gap load factor', ha['load_factor'], hb['load_factor']),
            ('Gap at the EIA-930 peak hour (GW)', ha['gap_at_eia930_peak_gw'], hb['gap_at_eia930_peak_gw']),
            ('National hours negative before trimming', ha['national_hours_negative_before_trimming'], hb['national_hours_negative_before_trimming']),
        ]
        out = []
        for name, a, b in rows:
            diff = b - a if isinstance(a, (int, float)) and isinstance(b, (int, float)) else None
            out.append((name, a if isinstance(a, str) else float(a), b if isinstance(b, str) else float(b), diff))
        return pl.DataFrame([(n, str(round(a, 3)) if isinstance(a, float) else a, str(round(b, 3)) if isinstance(b, float) else b,
                              '' if d is None else f'{d:+,.3f}') for n, a, b, d in out],
                            schema=['metric', self.label_a, self.label_b, 'change'], orient='row')

    def _ba_stats(self, ba):
        prof = ba.group_by(BA, 'hour').agg(pl.col(self.comp).mean())
        peak = prof.sort(self.comp, descending=True).group_by(BA).first().select(BA, pl.col('hour').alias('component_peak_hour'))
        return (ba.group_by(BA).agg(pl.col('eia930_mwh', 'gap_unclipped_mwh', 'gap_mwh').sum(), pl.col(self.comp).sum().alias('component_mwh'),
                                    (100 * (pl.col('gap_unclipped_mwh') < 0).mean()).alias('negative_hours_pct'))
                .join(peak, on=BA, how='left'))

    def ba_table(self):
        a, b = self._ba_stats(self.ba_a), self._ba_stats(self.ba_b)
        # hourly gap change: RMS of (B - A) over the hours, relative to the mean gap of A
        hourly = (self.ba_a.select(TS, BA, 'gap_unclipped_mwh').join(self.ba_b.select(TS, BA, pl.col('gap_unclipped_mwh').alias('g_b')), on=[TS, BA])
                  .group_by(BA).agg(((pl.col('g_b') - pl.col('gap_unclipped_mwh')) ** 2).mean().sqrt().alias('rms'),
                                    pl.col('gap_unclipped_mwh').abs().mean().alias('m')))
        t = (a.join(b, on=BA, how='full', coalesce=True, suffix='_b').join(hourly, on=BA, how='left'))
        return (t.select(BA, (pl.col('eia930_mwh') / 1e6).alias('eia930_TWh'),
                         (pl.col('component_mwh') / 1e6).alias('component_TWh_a'), (pl.col('component_mwh_b') / 1e6).alias('component_TWh_b'),
                         (pl.col('gap_mwh') / 1e6).alias('gap_TWh_a'), (pl.col('gap_mwh_b') / 1e6).alias('gap_TWh_b'),
                         ((pl.col('gap_mwh_b') - pl.col('gap_mwh')) / 1e6).alias('gap_change_TWh'),
                         (100 * pl.col('gap_unclipped_mwh') / pl.col('eia930_mwh')).alias('gap_unclipped_pct_a'),
                         (100 * pl.col('gap_unclipped_mwh_b') / pl.col('eia930_mwh_b')).alias('gap_unclipped_pct_b'),
                         pl.col('negative_hours_pct').alias('negative_hours_pct_a'), pl.col('negative_hours_pct_b'),
                         pl.col('component_peak_hour').alias('component_peak_hour_a'), pl.col('component_peak_hour_b'),
                         (100 * pl.col('rms') / pl.col('m')).alias('hourly_gap_change_pct'))
                .sort(pl.col('gap_change_TWh').abs(), descending=True))

    # ------------------------------------------------------------------ figures
    def _save(self, fig, name):
        fig.savefig(os.path.join(self.fig_dir, name), dpi=150, bbox_inches='tight', facecolor='white')
        plt.close(fig)
        return name

    def fig_daily(self):
        fig, axes = plt.subplots(1, 3, figsize=(15, 4.4))
        hours = np.arange(24)
        for ax, col, title, norm in [(axes[0], 'gap_mwh', 'Commercial gap (GW)', False), (axes[1], self.comp, f'{self.comp_name} (GW)', False),
                                     (axes[2], self.comp, f'{self.comp_name}, relative to its daily mean', True)]:
            for nat, label, color, ls in [(self.nat_a, self.label_a, REF_COLOR, '-'), (self.nat_b, self.label_b, NEW_COLOR, '-')]:
                p = nat.group_by('hour').agg(pl.col(col).mean()).sort('hour')[col].to_numpy()
                y = p / p.mean() if norm else p / 1e3
                ax.plot(hours, y, color=color, lw=2, ls=ls, label=label)
            _style(ax, xlabel='Hour of day (hour beginning, EST)')
            ax.set_xticks(range(0, 24, 3))
            ax.set_xlim(0, 23)
            ax.set_title(title, color=INK, fontsize=11, loc='left')
            if not norm:
                ax.set_ylim(bottom=0)
        axes[0].legend(frameon=False, fontsize=9)
        fig.suptitle('Average national daily profile, all days', color=INK, fontsize=13, x=0.01, ha='left')
        fig.tight_layout()
        return self._save(fig, 'daily_profile_comparison.png')

    def fig_monthly(self):
        fig, axes = plt.subplots(1, 2, figsize=(14, 4.2), sharey=True)
        x = np.arange(1, 13)
        for ax, col, title in [(axes[0], 'gap_mwh', 'Commercial gap'), (axes[1], self.comp, self.comp_name)]:
            for nat, label, color, dx in [(self.nat_a, self.label_a, REF_COLOR, -0.2), (self.nat_b, self.label_b, NEW_COLOR, 0.2)]:
                m = nat.group_by('month').agg(pl.col(col).sum()).sort('month')[col].to_numpy() / 1e6
                ax.bar(x + dx, m, width=0.38, color=color, label=label)
            _style(ax, ylabel='TWh' if ax is axes[0] else None)
            ax.set_xticks(x, MONTHS)
            ax.set_title(title, color=INK, fontsize=11, loc='left')
        axes[0].legend(frameon=False, fontsize=9)
        fig.suptitle('Monthly national energy', color=INK, fontsize=13, x=0.01, ha='left')
        fig.tight_layout()
        return self._save(fig, 'monthly_comparison.png')

    def fig_heatmap_change(self):
        def grid(nat):
            return (nat.group_by('month', 'hour').agg((pl.col('gap_mwh').mean() / 1e3).alias('gw')).sort('month', 'hour')
                    .pivot(on='hour', index='month', values='gw').sort('month').drop('month').to_numpy())
        d = grid(self.nat_b) - grid(self.nat_a)
        lim = max(abs(np.nanmin(d)), abs(np.nanmax(d)), 1e-6)
        fig, ax = plt.subplots(figsize=(11, 4.2))
        im = ax.imshow(d, aspect='auto', cmap=DIVERGING, norm=TwoSlopeNorm(0, -lim, lim))
        ax.set_yticks(range(12), MONTHS)
        ax.set_xticks(range(0, 24, 3))
        ax.set_xlabel('Hour of day (hour beginning, EST)', color=INK)
        for s in ax.spines.values():
            s.set_visible(False)
        cb = fig.colorbar(im, ax=ax, pad=0.01)
        cb.set_label('Change in mean national gap (GW)', color=INK)
        cb.outline.set_visible(False)
        ax.set_title(f'Change in the commercial gap by month and hour ({self.label_b} minus {self.label_a})', color=INK, fontsize=12, loc='left')
        fig.tight_layout()
        return self._save(fig, 'gap_change_heatmap.png')

    def fig_ba_scatter(self, t):
        fig, axes = plt.subplots(1, 2, figsize=(13, 5.5))
        for ax, ca, cb, title in [(axes[0], 'gap_unclipped_pct_a', 'gap_unclipped_pct_b', 'Annual gap before trimming (% of EIA-930)'),
                                  (axes[1], 'negative_hours_pct_a', 'negative_hours_pct_b', 'Hours with a negative gap (%)')]:
            d = t.filter(pl.col(ca).is_not_null() & pl.col(cb).is_not_null())
            size = 20 + 400 * d['eia930_TWh'] / d['eia930_TWh'].max()
            ax.scatter(d[ca], d[cb], s=size, color=REF_COLOR, alpha=0.75, edgecolor='white', linewidth=1.5)
            lo, hi = min(d[ca].min(), d[cb].min()), max(d[ca].max(), d[cb].max())
            ax.plot([lo, hi], [lo, hi], color=INK_2, lw=1, ls='--')
            moved = d.with_columns((pl.col(cb) - pl.col(ca)).abs().alias('_d')).sort('_d', descending=True).head(6)
            for i, r in enumerate(moved.iter_rows(named=True)):
                ax.annotate(r[BA], (r[ca], r[cb]), xytext=(6, 5 if i % 2 else -11), textcoords='offset points', fontsize=8, color=INK)
            _style(ax, ylabel=self.label_b, xlabel=self.label_a)
            ax.grid(axis='x', color=GRID, linewidth=0.8)
            ax.set_title(title, color=INK, fontsize=11, loc='left')
        fig.suptitle('Balancing authorities (marker area ~ demand; dashed line: no change)', color=INK, fontsize=12, x=0.01, ha='left')
        fig.tight_layout()
        return self._save(fig, 'ba_comparison.png')

    def fig_ba_change(self, t):
        d = t.filter(pl.col('gap_change_TWh').is_not_null()).sort('gap_change_TWh')
        fig, ax = plt.subplots(figsize=(8, max(5, 0.2 * d.height)))
        y = np.arange(d.height)
        colors = [NEW_COLOR if v >= 0 else REF_COLOR for v in d['gap_change_TWh']]
        ax.barh(y, d['gap_change_TWh'], color=colors, height=0.7)
        ax.axvline(0, color=INK, lw=1)
        ax.set_yticks(y, d[BA].to_list(), fontsize=8)
        _style(ax, xlabel=f'Change in annual published gap (TWh), {self.label_b} - {self.label_a}')
        ax.grid(axis='y', visible=False)
        ax.grid(axis='x', color=GRID, linewidth=0.8)
        ax.set_title('Change in the annual gap by balancing authority', color=INK, fontsize=11, loc='left')
        fig.tight_layout()
        return self._save(fig, 'ba_gap_change.png')

    # ------------------------------------------------------------------ report
    def build(self):
        matplotlib.use('Agg')
        runs, national, metrics, ba_t = self.run_table(), self.national_table(), self.metrics_table(), self.ba_table()
        runs.write_csv(os.path.join(self.table_dir, 'runs.csv'))
        national.write_csv(os.path.join(self.table_dir, 'national_annual.csv'))
        metrics.write_csv(os.path.join(self.table_dir, 'metrics.csv'))
        ba_t.write_csv(os.path.join(self.table_dir, 'ba_comparison.csv'))
        figs = {'daily': self.fig_daily(), 'monthly': self.fig_monthly(), 'heat': self.fig_heatmap_change(),
                'scatter': self.fig_ba_scatter(ba_t), 'bachange': self.fig_ba_change(ba_t)}

        nat = {r['quantity']: r for r in national.iter_rows(named=True)}
        gap = nat['Commercial gap (published)']
        changes = '; '.join(f"{NAMES[c]} {nat[NAMES[c]]['change TWh']:+,.1f} TWh ({nat[NAMES[c]]['change %']:+.1f}%)" for c in self.changed)             or 'no component changes'
        peak_shift = ba_t.filter(pl.col('component_peak_hour_a') != pl.col('component_peak_hour_b'))
        sections = [
            ('Runs', [('p', f'Reference run A: {self.label_a}. New run B: {self.label_b}. Changes are B - A. '
                            'Rows marked "differs" are the only inputs that changed.'),
                      ('table', runs, None)]),
            ('National annual totals', [
                ('p', f"Components that differ between the runs: {', '.join(NAMES[c] for c in self.changed) or 'none'}. Annual change: {changes}. "
                      f"The published gap changes by {gap['change TWh']:+,.1f} TWh ({gap['change %']:+.1f}%). The figures and the BA table "
                      f"below show the {self.comp_name} component. A component can change shape with no change in its annual total."),
                ('table', national, None),
                ('fig', figs['monthly'], None)]),
            ('Headline metrics', [('table', metrics, None)]),
            ('Hourly shape', [
                ('fig', figs['daily'], 'The right panel divides each profile by its own daily mean, so it compares shape only.'),
                ('fig', figs['heat'], 'Orange: the gap is larger in run B. Blue: smaller.'),
                ('p', f'The hour of the mean daily {self.comp_name} peak changes in {peak_shift.height} of {ba_t.height} balancing authorities'
                      + (f": {', '.join(f'{r[BA]} ({r['component_peak_hour_a']} to {r['component_peak_hour_b']})' for r in peak_shift.iter_rows(named=True))}."
                         if peak_shift.height else '. A clock or time zone change in the new data would show here.')),
            ]),
            ('Balancing authorities', [
                ('fig', figs['scatter'], None),
                ('fig', figs['bachange'], None),
                ('table', ba_t.select(BA, 'eia930_TWh', 'component_TWh_a', 'component_TWh_b', 'gap_TWh_a', 'gap_TWh_b', 'gap_change_TWh',
                                      'negative_hours_pct_a', 'negative_hours_pct_b', 'hourly_gap_change_pct').head(15),
                 f'The 15 balancing authorities with the largest change in the annual published gap. component = {self.comp_name}; '
                 'hourly_gap_change_pct = RMS of the hourly change in the gap before trimming / mean absolute gap of run A. '
                 'All BAs are in tables/ba_comparison.csv.')]),
        ]
        title = f'Commercial gap model comparison: {self.label_a} vs {self.label_b}'
        write_report(self.out_dir, self.fig_dir, 'comparison', title, sections)
        logger.info(f"Comparison written to {os.path.join(self.out_dir, 'comparison.html')}")
        return self.out_dir


def main(argv=None):
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument('run_a', help='reference run folder')
    p.add_argument('run_b', help='new run folder')
    p.add_argument('--output-dir', default=None)
    a = p.parse_args(argv)
    logging.basicConfig(level='INFO')
    GapRunComparison(a.run_a, a.run_b, a.output_dir).build()


if __name__ == '__main__':
    main()
