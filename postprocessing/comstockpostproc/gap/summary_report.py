"""
Summary report of a Commercial Gap model run: descriptive statistics, tables and figures that show what the gap is
made of and where it is not plausible (negative before trimming).

Written to {output_dir}/summary/:
    gap_model_summary.html   self-contained report (figures embedded), the file to open
    gap_model_summary.md     the same text and tables, with links to figures/
    metrics.json             headline numbers, for comparing runs
    tables/*.csv             national annual and monthly totals, BA and county statistics
    figures/*.png

All profiles are on the gap clock: hour-ending Eastern Standard Time (UTC-5, no daylight saving). Hour-of-day and
calendar groupings use the hour-beginning time, so hour 0 is 00:00-01:00 EST and every day has hours 0-23.
"""
import base64
import html
import json
import logging
import os

import matplotlib
import matplotlib.pyplot as plt
import numpy as np
import polars as pl
from matplotlib.colors import LinearSegmentedColormap
from matplotlib.ticker import MaxNLocator

from comstockpostproc.gap.allocation import FRACTION
from comstockpostproc.gap.clock import TS, BA, COUNTY, MWH, to_hour_beginning

logger = logging.getLogger(__name__)

# wide-frame column names: (column, label). Stacking order of the components is bottom to top.
EIA930 = 'eia930'
GAP = 'gap'
GAP_RAW = 'gap_unclipped'
COMPONENTS = [('losses_transportation', 'T&D losses + transportation'), ('industrial', 'Industrial'),
              ('resstock', 'ResStock'), ('comstock', 'ComStock')]
LABELS = dict(COMPONENTS) | {EIA930: 'EIA-930 demand', GAP: 'Commercial gap', GAP_RAW: 'Commercial gap before trimming'}

# categorical palette (validated for adjacent-pair colour-vision-deficiency separation, light surface);
# the gap is always slot 1, so it keeps its colour in every figure
COLORS = {GAP: '#257de0', 'comstock': '#f47230', 'resstock': '#00b894', 'industrial': '#f2a600', 'losses_transportation': '#ee7fac'}
INK = '#1f1f1f'
INK_2 = '#6b6b6b'
GRID = '#e3e3e3'
BLUE_RAMP = LinearSegmentedColormap.from_list('gap_blue', ['#cce3fd', '#9dc8f7', '#6aabf1', '#338ced', '#2370cd', '#1757ac', '#0e3d7e'])
SEASONS = {'Winter (Dec-Feb)': [12, 1, 2], 'Spring (Mar-May)': [3, 4, 5], 'Summer (Jun-Aug)': [6, 7, 8], 'Fall (Sep-Nov)': [9, 10, 11]}
SEASON_COLORS = ['#257de0', '#00b894', '#f47230', '#6a4ce2']
NEG_BINS = np.arange(0, 105, 5)


def _style(ax, ylabel=None, xlabel=None):
    ax.spines[['top', 'right']].set_visible(False)
    ax.spines[['left', 'bottom']].set_color(INK_2)
    ax.tick_params(colors=INK_2, labelcolor=INK)
    ax.grid(axis='y', color=GRID, linewidth=0.8)
    ax.set_axisbelow(True)
    if ylabel:
        ax.set_ylabel(ylabel, color=INK)
    if xlabel:
        ax.set_xlabel(xlabel, color=INK)


def _fmt(v, digits=1):
    if v is None or (isinstance(v, float) and not np.isfinite(v)):
        return ''
    if isinstance(v, (int, np.integer)):
        return f'{v:,}'
    if isinstance(v, float):
        return f'{v:,.{digits}f}'
    return str(v)


def _rows(df):
    return [[_fmt(v, 3 if isinstance(v, float) and abs(v) < 10 else 1) for v in r] for r in df.iter_rows()]


def write_report(out_dir, fig_dir, basename, title, sections):
    """
    Write {basename}.md (figures linked from figures/) and a self-contained {basename}.html (figures embedded) from
    sections: [(heading, [blocks])], where a block is ('p', text), ('table', polars frame, caption or None)
    or ('fig', file name in fig_dir, caption or None).
    """
    lines = [f'# {title}', '']
    for heading, blocks in sections:
        lines += [f'## {heading}', '']
        for b in blocks:
            if b[0] == 'p':
                lines += [b[1], '']
            elif b[0] == 'table':
                _, df, cap = b
                if cap:
                    lines += [f'*{cap}*', '']
                lines += ['| ' + ' | '.join(df.columns) + ' |', '|' + '---|' * df.width]
                lines += ['| ' + ' | '.join(r) + ' |' for r in _rows(df)]
                lines += ['']
            else:
                _, name, cap = b
                lines += [f'![{name}](figures/{name})', '']
                if cap:
                    lines += [f'*{cap}*', '']
    with open(os.path.join(out_dir, f'{basename}.md'), 'w', encoding='utf-8') as f:
        f.write('\n'.join(lines))

    css = ('body{font-family:Segoe UI,Helvetica,Arial,sans-serif;color:#1f1f1f;max-width:1100px;margin:2em auto;padding:0 1em;line-height:1.45}'
           'h1{font-size:1.5em}h2{font-size:1.2em;border-bottom:1px solid #e3e3e3;padding-bottom:.2em;margin-top:2em}'
           'table{border-collapse:collapse;margin:.5em 0 1em;font-size:.9em}th,td{border:1px solid #e3e3e3;padding:.25em .6em;text-align:right}'
           'th{background:#f5f5f5}td:first-child,th:first-child{text-align:left}img{max-width:100%;margin:.5em 0}'
           '.cap{color:#6b6b6b;font-size:.9em;margin-top:0}')
    out = [f'<!DOCTYPE html><html><head><meta charset="utf-8"><title>{html.escape(title)}</title><style>{css}</style></head><body>',
           f'<h1>{html.escape(title)}</h1>']
    for heading, blocks in sections:
        out.append(f'<h2>{html.escape(heading)}</h2>')
        for b in blocks:
            if b[0] == 'p':
                out.append(f'<p>{html.escape(b[1])}</p>')
            elif b[0] == 'table':
                _, df, cap = b
                if cap:
                    out.append(f'<p class="cap">{html.escape(cap)}</p>')
                out.append('<table><tr>' + ''.join(f'<th>{html.escape(c)}</th>' for c in df.columns) + '</tr>'
                           + ''.join('<tr>' + ''.join(f'<td>{html.escape(v)}</td>' for v in r) + '</tr>' for r in _rows(df))
                           + '</table>')
            else:
                _, name, cap = b
                with open(os.path.join(fig_dir, name), 'rb') as f:
                    data = base64.b64encode(f.read()).decode()
                out.append(f'<img alt="{html.escape(name)}" src="data:image/png;base64,{data}">')
                if cap:
                    out.append(f'<p class="cap">{html.escape(cap)}</p>')
    out.append('</body></html>')
    with open(os.path.join(out_dir, f'{basename}.html'), 'w', encoding='utf-8') as f:
        f.write('\n'.join(out))


class GapSummaryReport:
    def __init__(self, components, gap_unclipped, gap, county_gap, county_fractions, commercial_sales_by_ba, manifest, output_dir):
        """
        Args:
            components (dict): {column: long frame [TS, BA, MWH]} for EIA930 and every component column in COMPONENTS
                (losses_transportation may be missing when losses are not removed).
            gap_unclipped, gap: BA gap [TS, BA, MWH] before and after trimming negative hours.
            county_gap: published county gap [TS, COUNTY, MWH]; county_fractions: BA -> county [BA, COUNTY, FRACTION].
            commercial_sales_by_ba: EIA-861 commercial sales [BA, 'commercial_sales_mwh'].
            manifest (dict): versions and options of the run (see CommercialGap.manifest).
            output_dir: run output folder; the report goes to output_dir/summary.
        """
        self.manifest = manifest
        self.out_dir = os.path.join(output_dir, 'summary')
        self.fig_dir = os.path.join(self.out_dir, 'figures')
        self.table_dir = os.path.join(self.out_dir, 'tables')
        for p in [self.out_dir, self.fig_dir, self.table_dir]:
            os.makedirs(p, exist_ok=True)

        wide = None
        for col, df in list(components.items()) + [(GAP_RAW, gap_unclipped), (GAP, gap)]:
            part = df.select(TS, BA, pl.col(MWH).alias(col))
            wide = part if wide is None else wide.join(part, on=[TS, BA], how='full', coalesce=True)
        for col, _ in COMPONENTS:
            if col not in wide.columns:
                wide = wide.with_columns(pl.lit(0.0).alias(col))
        hb = to_hour_beginning()
        self.ba = (wide.with_columns(pl.col(pl.Float64).fill_null(0.0))
                   .with_columns(hb.dt.date().alias('date'), hb.dt.hour().alias('hour'), hb.dt.month().alias('month'),
                                 (hb.dt.weekday() >= 6).alias('weekend'))
                   .sort(BA, TS))
        self.value_cols = [EIA930] + [c for c, _ in COMPONENTS] + [GAP_RAW, GAP]
        self.national = (self.ba.group_by(TS, 'date', 'hour', 'month', 'weekend').agg(pl.col(self.value_cols).sum()).sort(TS))
        self.county_gap = county_gap
        self.county_fractions = county_fractions
        self.sales = commercial_sales_by_ba
        self.metrics = {}
        self.sections = []  # (title, [blocks]) where a block is ('p', text) | ('table', frame, caption) | ('fig', file, caption)

    # ------------------------------------------------------------------ metrics and tables
    def national_annual(self):
        tot = self.national.select(pl.col(self.value_cols).sum()).row(0, named=True)
        rows = [(LABELS[c], tot[c] / 1e6, 100 * tot[c] / tot[EIA930]) for c in self.value_cols]
        trimmed = tot[GAP] - tot[GAP_RAW]
        rows.append(('Negative gap trimmed to 0 (added to the gap)', trimmed / 1e6, 100 * trimmed / tot[EIA930]))
        t = pl.DataFrame(rows, schema=['quantity', 'TWh', 'percent_of_eia930'], orient='row')
        self.metrics['annual_twh'] = {c: tot[c] / 1e6 for c in self.value_cols}
        self.metrics['annual_twh']['trimmed'] = trimmed / 1e6
        self.metrics['gap_share_of_eia930'] = tot[GAP] / tot[EIA930]
        return t

    def national_hourly_stats(self):
        n = self.national
        g = n[GAP]
        i_max, i_min, i_930 = g.arg_max(), g.arg_min(), n[EIA930].arg_max()
        stats = {
            'mean_gw': g.mean() / 1e3, 'peak_gw': g.max() / 1e3, 'min_gw': g.min() / 1e3,
            'load_factor': g.mean() / g.max(),
            'peak_hour_ending_est': str(n[TS][i_max]), 'min_hour_ending_est': str(n[TS][i_min]),
            'eia930_peak_gw': n[EIA930][i_930] / 1e3, 'eia930_peak_hour_ending_est': str(n[TS][i_930]),
            'gap_at_eia930_peak_gw': g[i_930] / 1e3, 'gap_share_at_eia930_peak': g[i_930] / n[EIA930][i_930],
            'national_hours_negative_before_trimming': int((n[GAP_RAW] < 0).sum()),
        }
        self.metrics['national_hourly'] = stats
        return stats

    def ba_table(self):
        by_ba = (self.ba.group_by(BA).agg(
            pl.col(EIA930).sum().alias('eia930_mwh'), pl.col('comstock').sum().alias('comstock_mwh'),
            pl.col(GAP_RAW).sum().alias('gap_unclipped_mwh'), pl.col(GAP).sum().alias('gap_mwh'),
            (pl.col(GAP_RAW) < 0).sum().alias('negative_hours'),
            pl.col(GAP_RAW).filter(pl.col(GAP_RAW) < 0).sum().alias('negative_mwh'),
            (pl.col(GAP).max()).alias('gap_peak_mw'), pl.len().alias('hours'))
            .join(self.sales, on=BA, how='left')
            .with_columns((100 * pl.col('negative_hours') / pl.col('hours')).alias('negative_hours_pct'),
                          (100 * pl.col('gap_unclipped_mwh') / pl.col('eia930_mwh')).alias('gap_unclipped_pct_of_eia930'),
                          (100 * pl.col('gap_mwh') / pl.col('eia930_mwh')).alias('gap_pct_of_eia930'),
                          (pl.col('comstock_mwh') / pl.col('commercial_sales_mwh')).alias('comstock_over_861_commercial'),
                          ((pl.col('comstock_mwh') + pl.col('gap_mwh')) / pl.col('commercial_sales_mwh')).alias('comstock_plus_gap_over_861_commercial'))
            .drop('hours')
            .sort('negative_hours_pct', descending=True))
        return by_ba

    def county_table(self):
        """Per-county statistics; negative hours are those of the county gap before trimming (BA unclipped gap x fractions)."""
        raw = (self.ba.lazy().select(TS, BA, GAP_RAW)
               .join(self.county_fractions.lazy(), on=BA, how='inner')
               .group_by(COUNTY, TS).agg((pl.col(GAP_RAW) * pl.col(FRACTION)).sum().alias('g'))
               .group_by(COUNTY).agg((pl.col('g') < 0).mean().alias('negative_share'),
                                     pl.col('g').filter(pl.col('g') < 0).sum().alias('negative_mwh'))
               .collect())
        pub = self.county_gap.group_by(COUNTY).agg(pl.col(MWH).sum().alias('gap_mwh'), pl.col(MWH).max().alias('gap_peak_mw'))
        n_bas = self.county_fractions.group_by(COUNTY).agg(pl.col(BA).n_unique().alias('n_bas'))
        return (pub.join(raw, on=COUNTY, how='left').join(n_bas, on=COUNTY, how='left')
                .with_columns((100 * pl.col('negative_share').fill_null(0)).alias('negative_hours_pct'))
                .drop('negative_share')
                .sort('gap_mwh', descending=True))

    def monthly_table(self):
        return (self.national.group_by('month').agg(
            pl.col(EIA930).sum().alias('eia930_mwh'), pl.col(GAP).sum().alias('gap_mwh'), pl.col(GAP_RAW).sum().alias('gap_unclipped_mwh'))
            .join(self.ba.filter(pl.col(GAP_RAW) < 0).group_by('month').agg(pl.col(GAP_RAW).sum().alias('negative_mwh'),
                                                                           pl.len().alias('negative_ba_hours')), on='month', how='left')
            .with_columns(pl.col('negative_mwh', 'negative_ba_hours').fill_null(0),
                          (100 * pl.col('gap_mwh') / pl.col('eia930_mwh')).alias('gap_pct_of_eia930'))
            .sort('month'))

    # ------------------------------------------------------------------ figures
    def _save(self, fig, name):
        path = os.path.join(self.fig_dir, name)
        fig.savefig(path, dpi=150, bbox_inches='tight', facecolor='white')
        plt.close(fig)
        return name

    def fig_negative_distribution(self, ba_t, county_t):
        fig, axes = plt.subplots(1, 2, figsize=(11, 4), sharex=True)
        for ax, vals, unit in [(axes[0], ba_t['negative_hours_pct'], 'balancing authorities'),
                               (axes[1], county_t['negative_hours_pct'], 'counties')]:
            ax.hist(vals.to_numpy(), bins=NEG_BINS, color=COLORS[GAP], edgecolor='white', linewidth=1.5)
            _style(ax, ylabel=f'Number of {unit}', xlabel='Hours with a negative gap before trimming (% of 8,760)')
            ax.set_title(f'{len(vals):,} {unit}, median {vals.median():.1f}%', color=INK, fontsize=11, loc='left')
            ax.yaxis.set_major_locator(MaxNLocator(integer=True))
        fig.suptitle('How often the gap is negative', color=INK, fontsize=13, x=0.01, ha='left')
        fig.tight_layout()
        return self._save(fig, 'negative_hours_distribution.png')

    def fig_daily_profile(self):
        n = self.national.with_columns((pl.col(GAP) / 1e3).alias('gw'), (pl.col(GAP_RAW) / 1e3).alias('gw_raw'))
        fig, axes = plt.subplots(1, 3, figsize=(15, 4.4), sharey=True)
        hours = np.arange(24)

        ax = axes[0]
        q = n.group_by('hour').agg(pl.col('gw').mean().alias('mean'), pl.col('gw').quantile(0.1).alias('p10'),
                                   pl.col('gw').quantile(0.9).alias('p90'), pl.col('gw_raw').mean().alias('raw')).sort('hour')
        ax.fill_between(hours, q['p10'], q['p90'], color=COLORS[GAP], alpha=0.18, linewidth=0, label='10th-90th percentile')
        ax.plot(hours, q['mean'], color=COLORS[GAP], lw=2, label='Mean')
        ax.plot(hours, q['raw'], color=INK_2, lw=1.5, ls='--', label='Mean before trimming')
        ax.set_title('All days', color=INK, fontsize=11, loc='left')
        ax.legend(frameon=False, fontsize=9)

        ax = axes[1]
        for (season, months), c in zip(SEASONS.items(), SEASON_COLORS):
            s = n.filter(pl.col('month').is_in(months)).group_by('hour').agg(pl.col('gw').mean()).sort('hour')
            ax.plot(hours, s['gw'], color=c, lw=2, label=season)
        ax.set_title('By season', color=INK, fontsize=11, loc='left')
        ax.legend(frameon=False, fontsize=9)

        ax = axes[2]
        for wk, c, lab in [(False, COLORS[GAP], 'Weekdays'), (True, COLORS['comstock'], 'Weekends')]:
            s = n.filter(pl.col('weekend') == wk).group_by('hour').agg(pl.col('gw').mean()).sort('hour')
            ax.plot(hours, s['gw'], color=c, lw=2, label=lab)
        ax.set_title('Weekdays and weekends', color=INK, fontsize=11, loc='left')
        ax.legend(frameon=False, fontsize=9)

        for i, ax in enumerate(axes):
            _style(ax, ylabel='National commercial gap (GW)' if i == 0 else None, xlabel='Hour of day (hour beginning, EST)')
            ax.set_xticks(range(0, 24, 3))
            ax.set_xlim(0, 23)
        axes[0].set_ylim(bottom=0)
        fig.suptitle('Average national daily profile of the commercial gap', color=INK, fontsize=13, x=0.01, ha='left')
        fig.tight_layout()
        return self._save(fig, 'national_daily_gap_profile.png')

    def _peak_days(self):
        n = self.national
        i = n[EIA930].arg_max()
        annual = n['date'][i]
        alt_months, alt_name = ([12, 1, 2], 'Winter') if n['month'][i] in (5, 6, 7, 8, 9) else ([6, 7, 8], 'Summer')
        alt = n.filter(pl.col('month').is_in(alt_months))
        alt_day = alt['date'][alt[EIA930].arg_max()]
        return [('Annual peak day', annual), (f'{alt_name} peak day', alt_day)]

    def fig_peak_day_stack(self):
        days = self._peak_days()
        stack = [c for c, _ in COMPONENTS] + [GAP]
        fig, axes = plt.subplots(1, 2, figsize=(14, 5), sharey=True)
        for ax, (title, day) in zip(axes, days):
            d = self.national.filter(pl.col('date') == day).sort('hour')
            ys = [d[c].to_numpy() / 1e3 for c in stack]
            ax.stackplot(d['hour'].to_numpy(), ys, labels=[LABELS[c] for c in stack], colors=[COLORS[c] for c in stack],
                         edgecolor='white', linewidth=1)
            ax.plot(d['hour'], d[EIA930] / 1e3, color=INK, lw=2, label=LABELS[EIA930])
            _style(ax, xlabel='Hour of day (hour beginning, EST)')
            ax.set_xticks(range(0, 24, 3))
            ax.set_xlim(0, 23)
            ax.set_title(f"{title}: {day.strftime('%A %d %B %Y')}", color=INK, fontsize=11, loc='left')
            gap_share = d[GAP].sum() / d[EIA930].sum()
            ax.text(0.01, 0.98, f'Gap is {gap_share:.1%} of demand on this day', transform=ax.transAxes, color=INK, fontsize=9, va='top')
        axes[0].set_ylabel('National demand (GW)', color=INK)
        handles, labels = axes[0].get_legend_handles_labels()
        fig.legend(handles[::-1], labels[::-1], loc='center left', bbox_to_anchor=(1.0, 0.5), frameon=False)
        fig.suptitle('Components of national demand on peak days (the stack is above the demand line where negative gap was trimmed)',
                     color=INK, fontsize=12, x=0.01, ha='left')
        fig.tight_layout()
        self.metrics['peak_days'] = {t: str(d) for t, d in days}
        return self._save(fig, 'peak_day_components.png')

    def fig_heatmap(self):
        h = (self.national.group_by('month', 'hour').agg((pl.col(GAP).mean() / 1e3).alias('gw')).sort('month', 'hour')
             .pivot(on='hour', index='month', values='gw').sort('month'))
        m = h.drop('month').to_numpy()
        fig, ax = plt.subplots(figsize=(11, 4.2))
        im = ax.imshow(m, aspect='auto', cmap=BLUE_RAMP, origin='upper')
        ax.set_yticks(range(12), ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'])
        ax.set_xticks(range(0, 24, 3))
        ax.set_xlabel('Hour of day (hour beginning, EST)', color=INK)
        ax.tick_params(colors=INK_2, labelcolor=INK)
        for s in ax.spines.values():
            s.set_visible(False)
        cb = fig.colorbar(im, ax=ax, pad=0.01)
        cb.set_label('Mean national gap (GW)', color=INK)
        cb.outline.set_visible(False)
        ax.set_title('Mean national commercial gap by month and hour', color=INK, fontsize=12, loc='left')
        fig.tight_layout()
        return self._save(fig, 'gap_month_hour_heatmap.png')

    def fig_monthly(self, monthly):
        fig, ax = plt.subplots(figsize=(10, 4))
        x = monthly['month'].to_numpy()
        ax.bar(x, monthly['gap_mwh'] / 1e6, color=COLORS[GAP], width=0.7, label='Commercial gap (published)')
        ax.bar(x, monthly['negative_mwh'] / 1e6, color=COLORS['losses_transportation'], width=0.7,
               label='Negative gap trimmed to 0 (sum of negative BA-hours)')
        ax.axhline(0, color=INK_2, lw=0.8)
        _style(ax, ylabel='TWh')
        ax.set_xticks(x, ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'])
        ax.legend(frameon=False, fontsize=9)
        ax.set_title('Monthly commercial gap energy and trimmed negative energy', color=INK, fontsize=12, loc='left')
        fig.tight_layout()
        return self._save(fig, 'monthly_gap.png')

    def fig_duration(self):
        fig, ax = plt.subplots(figsize=(10, 4))
        x = np.arange(1, self.national.height + 1)
        for col, c, ls in [(GAP, COLORS[GAP], '-'), (GAP_RAW, INK_2, '--')]:
            ax.plot(x, np.sort(self.national[col].to_numpy())[::-1] / 1e3, color=c, ls=ls, lw=2, label=LABELS[col])
        ax.axhline(0, color=INK_2, lw=0.8)
        _style(ax, ylabel='National commercial gap (GW)', xlabel='Hours of the year, highest to lowest')
        ax.set_xlim(1, len(x))
        ax.legend(frameon=False, fontsize=9)
        ax.set_title('Load duration curve of the national commercial gap', color=INK, fontsize=12, loc='left')
        fig.tight_layout()
        return self._save(fig, 'gap_duration_curve.png')

    def fig_ba_scatter(self, ba_t):
        d = ba_t.filter(pl.col('eia930_mwh') > 0)
        fig, ax = plt.subplots(figsize=(9, 5.5))
        size = 20 + 400 * d['eia930_mwh'] / d['eia930_mwh'].max()
        ax.scatter(d['gap_unclipped_pct_of_eia930'], d['negative_hours_pct'], s=size, color=COLORS[GAP], alpha=0.75,
                   edgecolor='white', linewidth=1.5)
        labeled = (d.sort('negative_hours_pct', descending=True).head(8)[BA].to_list()
                   + d.sort('eia930_mwh', descending=True).head(5)[BA].to_list())
        for i, r in enumerate(d.filter(pl.col(BA).is_in(labeled)).sort('negative_hours_pct').iter_rows(named=True)):
            ax.annotate(r[BA], (r['gap_unclipped_pct_of_eia930'], r['negative_hours_pct']), xytext=(6, 5 if i % 2 else -11),
                        textcoords='offset points', fontsize=8, color=INK)
        ax.axvline(0, color=INK_2, lw=0.8)
        _style(ax, ylabel='Hours with a negative gap (%)', xlabel='Annual gap before trimming (% of EIA-930 demand)')
        ax.grid(axis='x', color=GRID, linewidth=0.8)
        ax.set_title('Balancing authorities: small annual gap means many negative hours (marker area ~ demand)',
                     color=INK, fontsize=11, loc='left')
        fig.tight_layout()
        return self._save(fig, 'ba_gap_share_vs_negative_hours.png')

    def fig_ba_861(self, ba_t):
        d = ba_t.filter(pl.col('commercial_sales_mwh') > 0).sort('comstock_plus_gap_over_861_commercial')
        fig, ax = plt.subplots(figsize=(8, max(5, 0.2 * d.height)))
        y = np.arange(d.height)
        ax.barh(y + 0.2, d['comstock_plus_gap_over_861_commercial'], height=0.4, color=COLORS[GAP], label='(ComStock + gap) / EIA-861 commercial')
        ax.barh(y - 0.2, d['comstock_over_861_commercial'], height=0.4, color=COLORS['comstock'], label='ComStock / EIA-861 commercial')
        ax.axvline(1, color=INK, lw=1)
        ax.set_yticks(y, d[BA].to_list(), fontsize=8)
        _style(ax, xlabel='Ratio to EIA-861 commercial sales in the BA')
        ax.grid(axis='y', visible=False)
        ax.grid(axis='x', color=GRID, linewidth=0.8)
        ax.legend(frameon=False, fontsize=9, loc='lower right')
        ax.set_title('Modeled commercial electricity compared with EIA-861 commercial sales', color=INK, fontsize=11, loc='left')
        fig.tight_layout()
        return self._save(fig, 'ba_commercial_vs_eia861.png')

    # ------------------------------------------------------------------ report
    def build(self):
        matplotlib.use('Agg')
        logger.info(f'Building gap summary report in {self.out_dir}')
        annual = self.national_annual()
        hourly = self.national_hourly_stats()
        ba_t = self.ba_table()
        county_t = self.county_table()
        monthly = self.monthly_table()

        neg = self.ba.filter(pl.col(GAP_RAW) < 0)
        n_ba_hours = self.ba.height
        ba_pct = ba_t['negative_hours_pct']
        self.metrics['negative'] = {
            'ba_hours': neg.height, 'ba_hours_total': n_ba_hours, 'ba_hours_pct': 100 * neg.height / n_ba_hours,
            'negative_twh': neg[GAP_RAW].sum() / 1e6,
            'bas_with_negative_hours': int((ba_t['negative_hours'] > 0).sum()), 'bas': ba_t.height,
            'bas_negative_annual_gap': int((ba_t['gap_unclipped_mwh'] < 0).sum()),
            'ba_negative_hours_pct_quantiles': {f'p{q}': float(np.percentile(ba_pct.to_numpy(), q)) for q in (10, 25, 50, 75, 90)},
            'counties': county_t.height,
            'counties_with_negative_hours': int((county_t['negative_hours_pct'] > 0).sum()),
            'county_negative_hours_pct_quantiles': {f'p{q}': float(np.percentile(county_t['negative_hours_pct'].to_numpy(), q))
                                                   for q in (10, 25, 50, 75, 90)},
        }
        small = ba_t.filter(pl.col('gap_unclipped_pct_of_eia930') < 10)
        self.metrics['negative']['share_in_bas_with_annual_gap_under_10pct'] = small['negative_hours'].sum() / max(neg.height, 1)

        annual.write_csv(os.path.join(self.table_dir, 'national_annual.csv'))
        monthly.write_csv(os.path.join(self.table_dir, 'national_monthly.csv'))
        ba_t.write_csv(os.path.join(self.table_dir, 'ba_statistics.csv'))
        county_t.write_csv(os.path.join(self.table_dir, 'county_statistics.csv'))
        (self.national.select(TS, *self.value_cols).write_csv(os.path.join(self.table_dir, 'national_hourly_mwh.csv'),
                                                              datetime_format='%Y-%m-%d %H:%M:%S'))

        figs = {
            'daily': self.fig_daily_profile(), 'peak': self.fig_peak_day_stack(), 'heat': self.fig_heatmap(),
            'monthly': self.fig_monthly(monthly), 'duration': self.fig_duration(),
            'negdist': self.fig_negative_distribution(ba_t, county_t), 'scatter': self.fig_ba_scatter(ba_t), 'ba861': self.fig_ba_861(ba_t),
        }

        m, nm, h = self.manifest, self.metrics['negative'], hourly
        v = m['versions']
        self.sections = [
            ('Run', [
                ('table', pl.DataFrame([('Gap model version', m['gap_model_version']), ('Output version tag', m['version_tag']),
                                        ('ComStock', v['comstock']), ('ResStock', v['resstock']), ('Industrial model', v['industrial']),
                                        ('Truth data', v['truth_data']), ('Year', str(m['year'])),
                                        ('Options', ', '.join(f'{k}={val}' for k, val in m['options'].items())),
                                        ('Code commit', m.get('git_commit') or 'unknown'), ('Created (UTC)', m['created_utc'])],
                                       schema=['item', 'value'], orient='row'), None),
                ('p', 'All hourly values are on Eastern Standard Time (UTC-5, no daylight saving), hour ending. '
                      'Hour-of-day groupings below use the hour-beginning time. 1 MWh in one hour is an average of 1 MW.'),
            ]),
            ('National annual totals', [
                ('p', f"The published commercial gap is {self.metrics['annual_twh'][GAP]:,.1f} TWh, "
                      f"{100 * self.metrics['gap_share_of_eia930']:.1f}% of EIA-930 demand. Of this, "
                      f"{self.metrics['annual_twh']['trimmed']:,.1f} TWh comes from setting negative BA-hours to zero."),
                ('table', annual, 'National annual totals (sum over balancing authorities).'),
                ('table', monthly.select('month', (pl.col('gap_mwh') / 1e6).alias('gap_TWh'),
                                         (pl.col('gap_unclipped_mwh') / 1e6).alias('gap_before_trimming_TWh'),
                                         (pl.col('negative_mwh') / 1e6).alias('trimmed_TWh'), 'negative_ba_hours', 'gap_pct_of_eia930'),
                 'Monthly national gap.'),
                ('fig', figs['monthly'], None),
            ]),
            ('National hourly profile', [
                ('p', f"Mean {h['mean_gw']:.1f} GW, peak {h['peak_gw']:.1f} GW at {h['peak_hour_ending_est']} (hour ending, EST), "
                      f"minimum {h['min_gw']:.1f} GW at {h['min_hour_ending_est']}; load factor {h['load_factor']:.2f}. "
                      f"At the EIA-930 national peak ({h['eia930_peak_gw']:.0f} GW, {h['eia930_peak_hour_ending_est']}) the gap is "
                      f"{h['gap_at_eia930_peak_gw']:.1f} GW, {100 * h['gap_share_at_eia930_peak']:.1f}% of demand. "
                      f"The national gap before trimming is negative in {h['national_hours_negative_before_trimming']:,} hours."),
                ('fig', figs['daily'], 'Average national daily profile. A commercial load is expected to be higher in the '
                                       'day than at night; a flat or inverted shape points to errors in the components.'),
                ('fig', figs['heat'], None),
                ('fig', figs['duration'], None),
                ('fig', figs['peak'], 'The stacked areas are the components; the black line is EIA-930 demand.'),
            ]),
            ('Negative gap', [
                ('p', f"Before trimming, the gap is negative in {nm['ba_hours']:,} of {nm['ba_hours_total']:,} BA-hours "
                      f"({nm['ba_hours_pct']:.1f}%), a total of {nm['negative_twh']:,.1f} TWh. {nm['bas_with_negative_hours']} of "
                      f"{nm['bas']} balancing authorities have at least one negative hour, and {nm['bas_negative_annual_gap']} have a "
                      f"negative annual gap. Balancing authorities whose annual gap is under 10% of their demand hold "
                      f"{100 * nm['share_in_bas_with_annual_gap_under_10pct']:.0f}% of the negative BA-hours. "
                      f"{nm['counties_with_negative_hours']:,} of {nm['counties']:,} counties have negative hours before trimming "
                      f"(median {nm['county_negative_hours_pct_quantiles']['p50']:.1f}% of hours)."),
                ('fig', figs['negdist'], 'County values are the county gap before trimming: the unclipped BA gap times the '
                                         'BA-to-county fractions, summed over the BAs that serve the county.'),
                ('fig', figs['scatter'], None),
                ('table', ba_t.select(BA, (pl.col('eia930_mwh') / 1e6).alias('eia930_TWh'), 'gap_unclipped_pct_of_eia930',
                                      'negative_hours', 'negative_hours_pct', (pl.col('negative_mwh') / 1e6).alias('negative_TWh'))
                 .head(15), 'The 15 balancing authorities with the most negative hours. All BAs are in tables/ba_statistics.csv.'),
            ]),
            ('Commercial sales check', [
                ('p', 'ComStock plus the gap is the modeled commercial electricity in a balancing authority. A ratio far from 1 '
                      'shows that EIA-861 sales are assigned to a different footprint than EIA-930 demand, or that ComStock is '
                      'too high or too low there.'),
                ('fig', figs['ba861'], None),
            ]),
            ('Counties', [
                ('table', county_t.select(COUNTY, (pl.col('gap_mwh') / 1e3).alias('gap_GWh'), 'gap_peak_mw', 'negative_hours_pct', 'n_bas')
                 .head(20), 'The 20 counties with the largest gap. All counties are in tables/county_statistics.csv.'),
            ]),
        ]
        with open(os.path.join(self.out_dir, 'metrics.json'), 'w') as f:
            json.dump({'version_tag': m['version_tag'], 'gap_model_version': m['gap_model_version'], **self.metrics}, f, indent=2, default=str)
        write_report(self.out_dir, self.fig_dir, 'gap_model_summary', f"Commercial gap model summary: {m['version_tag']}", self.sections)
        logger.info(f"Gap summary report written to {os.path.join(self.out_dir, 'gap_model_summary.html')}")
        return self.metrics
