# ComStock™, Copyright (c) 2025 Alliance for Sustainable Energy, LLC. All rights reserved.
# See top level LICENSE.txt file for license terms.
"""The release comparison package: the release page and the data behind it.

    release_package.build(<assessment dir>, <package folder>)

writes one folder, uploaded as it is to the release's OEDI prefix under the
name PUBLISH_FOLDER:

    comparison_dashboard.html   the release page: one file, no network requests
    README.md                   how to open and download, what is compared, the files,
                                sources, limits, citations
    data/*.csv                  the numbers behind the page's figures
    data_dictionary.tsv         every column of every CSV: type, units, description
    provenance.json             the published tables read, the code, the dates, checksums

    release_package.publish(<package folder>, mode="plan" | "upload" | "verify")

checks the folder against its provenance.json and lists what an upload would
write ("plan"), uploads it to the release's OEDI prefix ("upload"), or checks
what is there ("verify"). README, "Publishing the release package", gives the
whole procedure.

Everything comes from the assessment's metrics/ folder: no queries. The CSVs
leave out what the page leaves out (the internal quality statistics and the
unweighted spreads) and name the AMI regions
as the page does, so the page and its data cannot disagree.
"""

from __future__ import annotations

import base64
import hashlib
import json
import logging
import re
import subprocess
from dataclasses import dataclass, replace
from datetime import datetime
from pathlib import Path
from typing import Callable
from urllib.parse import urlencode

import pandas as pd

from ..__version__ import __version__ as COMSTOCKPOSTPROC_VERSION
from . import dashboard
from ._version import __version__ as DASHBOARD_VERSION
from .ami_shapes import REGIONS as AMI_REGION_DEFS
from .ami_shapes import BASE_PEAK_HOURS, BASE_TO_PEAK_DIFFERENCE, daily_shape_comparison, published_daily_shape
from .metrics_def import (
    ALL_KWH_METRICS,
    BLDG_TYPE_TO_SNAKE,
    DERIVED,
    DIMENSIONS,
    ENDUSE_STACK_ORDER,
    SIZE_BIN_LABELS,
)

logger = logging.getLogger(__name__)

# The folder's name in the release's OEDI prefix, beside metadata_and_annual_results/.
PUBLISH_FOLDER = "comparison_plots"
PAGE_NAME = "comparison_dashboard.html"
# AMI regions go by their utility or city and states, "Pepco (DC, MD)": no region
# is a whole state, so a state alone would misdescribe it (owner, 2026-12-09).
# False names them by their states alone, for a publication that may not name the
# utilities whose meters were shared.
NAME_AMI_REGIONS = True
# Where the code that makes the package is: the public repository, and this
# module's folder in it. The page's About tab, README.md and provenance.json
# name them, with the commit of the build (_code).
REPOSITORY = "https://github.com/NatLabRockies/ComStock"
CODE_FOLDER = "postprocessing/comstockpostproc/results_dashboard"
# The OEDI file viewer: the page readers open the published folder in.
OEDI_VIEWER = "https://data.openei.org/s3_viewer"
# What the page needs from a browser: DecompressionStream, which unpacks its data
# (dashboard.pack_payload). The page and the README give the same versions.
BROWSERS = "Chrome or Edge 80 or later, Firefox 113 or later, or Safari 16.4 or later"
# What a CBECS end-use difference is good for. "Find where to investigate" left a reader asking
# "investigate what?" (2026 R1 review, 12-14). The page's About and Annual tabs say the same.
END_USE_DIFFERENCE = ("An end-use difference can show which model inputs to examine, for example the "
                      "lighting power for a difference in lighting energy. It is not a measured target that "
                      "ComStock must match.")
# What a CBECS interval measures: the sampling error of the survey, never the error of EIA's
# end-use models. The owner asked to say so (12-14), so that the interval of an end use is not read
# as its accuracy. The page's About and Annual tabs say the same, and the dictionary's tests.
END_USE_INTERVAL = ("The CBECS confidence interval shows only the sampling error of the survey. For an end use, "
                    "it does not show how well EIA's models estimate that end use.")
# The ComStock documentation's list of the building types that ComStock does not model, for the
# sentence that the comparison uses only the modeled types (page About tab and README).
NOT_MODELED_TYPES = ("https://natlabrockies.github.io/ComStock.github.io/docs/resources/explanations/"
                     "building_types_not_included.html")

SNAKE_TO_TYPE = {v: k for k, v in BLDG_TYPE_TO_SNAKE.items()}
CBECS = "CBECS 2018"

# What the CBECS side of an annual row is.
VALUE_TYPES = {
    "disaggregated": "EIA end-use estimate",
    "measured": "measured",
    "measured (sum of the fuels CBECS surveys)": "measured (sum of the fuels CBECS surveys)",
    "ComStock only": "ComStock only",
    "ComStock only (all fuels)": "ComStock only (all fuels)",
}
METRIC_VALUE_TYPE = {k: v[1] for k, v in {**ALL_KWH_METRICS, **DERIVED}.items()} | {"sqft": "measured"}

FUEL_TEXT = {
    "electricity": "Electricity", "natural_gas": "Natural gas", "fuel_oil": "Fuel oil",
    "propane": "Propane", "district_heating": "District heating",
    "district_cooling": "District cooling", "site_energy": "Site energy, all fuels",
    "all_fuel": "All fuels",
}
END_USE_TEXT = {
    "total": "all end uses", "heating": "space heating", "cooling": "space cooling",
    "fans": "fans", "pumps": "pumps", "heat_recovery": "heat recovery",
    "heat_rejection": "heat rejection", "interior_lighting": "interior lighting",
    "exterior_lighting": "exterior lighting", "interior_equipment": "interior equipment",
    "water_systems": "water heating", "refrigeration": "refrigeration",
    "lighting_combined": "interior and exterior lighting",
}


METRIC_NOTES = {
    # CBECS reports lighting as one end use; annual.py files it under interior lighting.
    "electricity.interior_lighting": ". The CBECS value is all lighting, interior and exterior. To "
                                     "compare lighting, use electricity.lighting_combined.",
}


def metric_text(metric: str) -> str:
    """A metric name in words: electricity.cooling -> 'Electricity: space cooling'."""
    if metric == "sqft":
        return "Floor area (ft2)"
    if metric == "site_energy.cbecs_fuels":
        return ("Site energy from the fuels CBECS surveys: electricity, natural gas, fuel oil "
                "and district heating")
    fuel, _, use = metric.partition(".")
    return f"{FUEL_TEXT.get(fuel, fuel)}: {END_USE_TEXT.get(use, use.replace('_', ' '))}" \
           + METRIC_NOTES.get(metric, "")


def _value_type(df, ctx):
    """What the CBECS side of each annual row is; ComStock only where CBECS has no estimate at all."""
    has = set(df.loc[df["cbecs_value"].notna(), "metric"])
    return df["metric"].map(lambda m: VALUE_TYPES.get(METRIC_VALUE_TYPE.get(m), METRIC_VALUE_TYPE.get(m))
                            if m in has else "ComStock only")


@dataclass(frozen=True)
class Col:
    """One published column: where it comes from, and what the dictionary says of it."""
    name: str
    src: str | Callable  # source column, or f(source frame, context) -> values
    dtype: str           # string, float, integer or boolean
    units: str
    text: str
    enum: bool = False      # list the values it takes in the dictionary
    optional: bool = False  # left out, rather than blank, when the source lacks it
    # For a computed column (src a function): the one source column it is computed from. The
    # release page's CSV button maps that column's values to this one's (_page_csv).
    key: str | None = None


@dataclass(frozen=True)
class PageRows:
    """Where the release page holds the rows of a published file, for the CSV button of the charts
    that are drawn from it (resources/csv_export.js): a table of the page's data (a key of the
    payload), whole or in parts. parts gives the part keys in the order of the file. part_field is
    the source column that a part key gives, for page rows that do not have it."""
    table: str
    parts: Callable | None = None   # f(context) -> the part keys
    part_field: str | None = None


@dataclass(frozen=True)
class DataFile:
    name: str
    title: str
    read: Callable       # f(context) -> the source frame, or None when absent
    cols: tuple
    page: PageRows | None = None    # where the release page holds its rows, if a chart draws them


class _Context:
    """The assessment's run labels and region names, shared by every file."""

    def __init__(self, assess: Path, name_ami_regions: bool):
        self.metrics = assess / "metrics"
        self.manifest = json.loads((assess / "manifest.json").read_text(encoding="utf-8"))
        self.coverage = json.loads((assess / "coverage.json").read_text(encoding="utf-8"))
        runs = self.manifest.get("runs", [])
        self.labels = {r["key"]: r.get("label") or r["key"] for r in runs}
        self.primary = self.manifest.get("primary_run") or (runs[0]["key"] if runs else None)
        # Releases as the page draws them: the driver's order, the release under review last.
        order = self.manifest.get("display_order") or [r["key"] for r in runs]
        self.release_order = [k for k in order if k != self.primary] + [self.primary]
        self.compared = list(self.coverage.get("ami_regions_compared")
                             or sorted(p.stem.replace("ami_profiles_", "")
                                       for p in self.metrics.glob("ami_profiles_*.csv")))
        self.named = name_ami_regions
        self.regions = dashboard.ami_region_labels(self.compared, named=name_ami_regions)
        # In the order of their names: the order of the keys would spell out the utilities'.
        self.compared.sort(key=lambda k: dashboard.label_order(self.regions[k]))

    def label(self, key) -> str:
        """A region's name, for a key outside the compared list too (a known key's name never
        depends on which other regions are present)."""
        return self.regions.get(key) or dashboard.ami_region_labels([key], named=self.named)[key]

    def release(self, key) -> str:
        return self.labels.get(key, key)

    def dataset(self, key) -> str:
        return CBECS if str(key).lower() in ("cbecs", "cbecs 2018", "cbecs_2018") else f"ComStock {self.release(key)}"

    def csv(self, name: str) -> pd.DataFrame | None:
        p = self.metrics / name
        return pd.read_csv(p) if p.exists() else None

    def per_region(self, prefix: str) -> pd.DataFrame | None:
        frames = [f.assign(region=self.regions[k]) for k in self.compared
                  for f in [self.csv(f"{prefix}{k}.csv")] if f is not None]
        return pd.concat(frames, ignore_index=True) if frames else None


def _concat(frames) -> pd.DataFrame | None:
    frames = [f for f in frames if f is not None]
    return pd.concat(frames, ignore_index=True) if frames else None


def _btype(df, ctx):
    return df["building_type"].map(lambda t: SNAKE_TO_TYPE.get(t, t))


def _release_of(df, ctx):
    return df["run"].map(ctx.release) if "run" in df.columns else ctx.release(ctx.primary)


# Seasons and day types in the order the page draws them.
_SEASONS = ("Summer", "Winter", "Shoulder")
_DAY_TYPES = ("Weekday", "Weekend")


def _shape(ctx, by_day_type: bool = False) -> pd.DataFrame | None:
    """The AMI tab's tables: ami_shapes.daily_shape_comparison for each release,
    building type and region, from the rows of ami_hourly_profiles.csv. The
    all-types view has the mean over season and day types; a building type's view
    has each of them on its own row (by_day_type)."""
    prof = ctx.per_region("ami_profiles_")
    if prof is None:
        return None
    prof["run"] = prof["run"].fillna(ctx.primary) if "run" in prof.columns else ctx.primary
    # The page computes these from its embedded profiles, which carry six significant
    # figures (dashboard._clean). From the same figures here, a value on a rounding tie
    # cannot come out 0.01 apart in the two.
    for c in ("comstock_kwh_per_sf", "ami_kwh_per_sf"):
        if c in prof.columns:
            prof[c] = prof[c].map(dashboard._clean).astype(float)
    out = daily_shape_comparison(prof, by_day_type=by_day_type)
    if out.empty:
        return None
    # Rounded as the page rounds them, so the two cannot differ in a digit either shows.
    out = published_daily_shape(out)

    def rank(order):
        return lambda s: s.map(lambda v: order.index(v) if v in order else len(order))
    keys = {"region": lambda s: s.str.casefold(), "run": rank(ctx.release_order),
            "season": rank(_SEASONS), "day_type": rank(_DAY_TYPES)}
    by = ["building_type", "region", *(["season", "day_type"] if by_day_type else []), "run"]
    return out.sort_values(by, kind="stable", key=lambda s: keys[s.name](s) if s.name in keys else s
                           ).reset_index(drop=True)


def _months(season):
    return lambda df, ctx: df["seasons"].map(lambda s: "; ".join(str(m) for m in s.get(season, [])))


def _national(df, ctx):
    return df["dimension"].replace({"none": "national"})


# ---- columns used in more than one file -------------------------------------
RELEASE = Col("release", lambda df, ctx: df["run"].map(ctx.release), "string", "",
              "ComStock release.", enum=True, key="run")
DATASET = Col("dataset", lambda df, ctx: df["dataset"].map(ctx.dataset), "string", "",
              "Source of the row: CBECS 2018 or a ComStock release.", enum=True, key="dataset")
BREAKDOWN = Col("breakdown", "dimension", "string", "",
                "What the stock is divided by: building_type, census_division, vintage, size_bin "
                "(floor area) or climate_zone (the ASHRAE/IECC 2006 climate zone of the county that "
                "each model is simulated in; ComStock only, because CBECS has no climate zone).", enum=True)
CATEGORY = Col("category", "category", "string", "",
               "The group within the breakdown: a building type, census division, vintage, floor-area "
               f"bin ({', '.join(SIZE_BIN_LABELS)} ft2; 1k-5k is over 1,000 and up to 5,000 ft2) or "
               "climate zone. All is the whole stock.")
BUILDING_TYPE = Col("building_type", "building_type", "string", "",
                    "ComStock building type, as in the published in.comstock_building_type. All is every "
                    "building type.", enum=True)
REGION = Col("region", "region", "string", "",
             "AMI region: the county or counties of the compared meters, not a whole state. "
             "ami_regions.csv gives the counties and states of each region. The ComStock values use the "
             "models in the same counties.", enum=True)
SEASON = Col("season", "season", "string", "", "Summer, Shoulder or Winter; months by region in "
             "ami_regions.csv.", enum=True)
DAY_TYPE = Col("day_type", "day_type", "string", "", "Weekday or Weekend.", enum=True)
AMI_UNC = ("Half-width of the 80% confidence interval of the metered mean, as a fraction of it "
           "(0.1 = plus or minus 10%), from the number of meters. Blank where it was not measured.")


def _shape_cols(scope: str, same: str) -> tuple:
    """The daily load-shape measures. scope says what one row's mean day covers;
    same, what the meters' share has in common with ComStock's."""
    return (
        Col("shape_difference_pct", "shape_difference_pct", "float", "%",
            "Share of the day's electricity that ComStock uses in different hours than the meters. Each "
            "mean day is divided by its own daily total. The value is half of the sum of the 24 absolute "
            "hourly differences. 0 means the same shape, and 100 means a day with no hour in common. Floor "
            "area has no effect. " + scope),
        Col("comstock_base_to_peak_pct", "comstock_base_to_peak_pct", "float", "%",
            f"The base load of ComStock as a share of its peak: the mean of the {BASE_PEAK_HOURS} lowest "
            f"hours of the mean day, as a percentage of the mean of the {BASE_PEAK_HOURS} highest hours. "
            "Floor area has no effect. " + scope),
        Col("ami_base_to_peak_pct", "ami_base_to_peak_pct", "float", "%",
            f"The base load of the meters as a share of their peak, on the same basis {same} "
            "comstock_base_to_peak_pct."),
        Col(BASE_TO_PEAK_DIFFERENCE, BASE_TO_PEAK_DIFFERENCE, "float", "percentage points",
            "comstock_base_to_peak_pct minus ami_base_to_peak_pct. A negative value means a peakier day "
            "than the meters: the base load of ComStock is a smaller share of its peak. A positive value "
            "means a flatter day. A value further from zero means worse alignment."),
    )

ANNUAL = (
    Col("metric", "metric", "string", "", "Fuel and end use, or sqft for floor area. Listed in README.md.",
        enum=True),
    Col("cbecs_value_type", _value_type, "string", "",
        "What the CBECS value is: measured (consumption reported by the survey), EIA end-use estimate "
        "(EIA's modeled split of a measured total), or ComStock only (CBECS has no estimate).",
        enum=True, key="metric"),
    Col("comstock_value", "comstock_value", "float", "TBtu; ft2 for sqft",
        "ComStock annual site energy, or floor area, for the group."),
    Col("cbecs_value", "cbecs_value", "float", "TBtu; ft2 for sqft",
        "CBECS 2018 estimate for the same group. Blank where CBECS has none."),
)
CBECS_CI = (
    Col("cbecs_ci95_low", "cbecs_ci95_low", "float", "TBtu; ft2 for sqft",
        "Lower end of the 95% confidence interval of the CBECS estimate, from EIA's replicate weights."),
    Col("cbecs_ci95_high", "cbecs_ci95_high", "float", "TBtu; ft2 for sqft",
        "Upper end of the 95% confidence interval of the CBECS estimate."),
)
DIFFS = (
    Col("pct_difference", "pct_diff", "float", "%", "100 x (ComStock - CBECS) / CBECS."),
)
EUI = (
    Col("comstock_eui", "comstock_eui", "float", "kBtu/ft2", "ComStock energy use intensity: "
        "comstock_value over the group's ComStock floor area. Blank for sqft."),
    Col("cbecs_eui", "cbecs_eui", "float", "kBtu/ft2", "CBECS energy use intensity."),
    Col("eui_pct_difference", "eui_pct_diff", "float", "%", "100 x (ComStock EUI - CBECS EUI) / CBECS EUI."),
)
# The interval of the CBECS intensity. Left out of a package made from an assessment
# that does not have it (one made before these columns existed).
NO_EUI_CI = ("Blank where the EUI is blank or zero, and where the replicate weights cannot give an interval: "
             "a replicate weight gives the group no floor area, or every replicate weight gives the same "
             "EUI. A group that has one surveyed building is such a group.")
EUI_CI = (
    Col("cbecs_eui_ci95_low", "cbecs_eui_ci95_low", "float", "kBtu/ft2",
        "Lower end of the 95% confidence interval of the CBECS EUI: cbecs_eui minus 1.96 standard errors, "
        "and not below 0. The EUI is a ratio, energy over floor area. Its standard error comes from the "
        "ratio calculated again with each of EIA's replicate weights. " + NO_EUI_CI, optional=True),
    Col("cbecs_eui_ci95_high", "cbecs_eui_ci95_high", "float", "kBtu/ft2",
        "Upper end of the 95% confidence interval of the CBECS EUI: cbecs_eui plus 1.96 standard errors. "
        "Blank where cbecs_eui_ci95_low is blank.", optional=True),
)
# The two tests against the CBECS intervals. Blank, never False, where there is no interval.
# Each says what the interval leaves out (END_USE_INTERVAL), so that a test is not read as
# the accuracy of an EIA end-use estimate (owner, 12-14).
SAMPLING_ONLY = ("The interval is the sampling error of the survey only. Where cbecs_value_type is EIA end-use "
                 "estimate, it does not include the error of EIA's end-use models. ")
WITHIN_CI = Col("within_cbecs_ci95", "within_cbecs_ci95", "boolean", "",
                "True where the ComStock value is inside the CBECS 95% confidence interval. " + SAMPLING_ONLY
                + "Blank where there is no interval.")
WITHIN_EUI_CI = Col("within_cbecs_eui_ci95", "within_cbecs_eui_ci95", "boolean", "",
                    "True where the ComStock EUI is inside the 95% confidence interval of the CBECS EUI. "
                    + SAMPLING_ONLY + "Blank where there is no interval.", optional=True)
# EIA withholds a published CBECS estimate below this many responding buildings.
EIA_MIN_SAMPLE = 20
SAMPLE_SIZE = Col("cbecs_sample_size", "cbecs_sample_size", "integer", "",
                  "Number of CBECS 2018 respondents (surveyed buildings) behind cbecs_value and its intervals. "
                  "Blank where cbecs_value is blank. EIA does not publish a CBECS estimate that rests on fewer "
                  f"than {EIA_MIN_SAMPLE} responding buildings. Use a smaller group as weak evidence, of "
                  "agreement and of a difference alike.", optional=True)
QUANTILES = (
    Col("p05", "p05", "float", "kBtu/ft2", "5th percentile of the buildings' annual EUI."),
    Col("p25", "p25", "float", "kBtu/ft2", "25th percentile."),
    Col("p50", "p50", "float", "kBtu/ft2", "Median."),
    Col("p75", "p75", "float", "kBtu/ft2", "75th percentile."),
    Col("p95", "p95", "float", "kBtu/ft2", "95th percentile."),
    Col("mean", "mean", "float", "kBtu/ft2", "Weighted mean."),
)
FUEL = Col("fuel", "metric", "string", "", "Energy the EUI counts: electricity, natural_gas or "
           "site_energy (all fuels).", enum=True)
WEIGHTING = Col("weighting", "basis", "string", "",
                "count: each building counts once (the typical building). area: weighted by floor area "
                "(where the floor area and most of the energy are).", enum=True)


def _ami_regions(ctx) -> pd.DataFrame | None:
    rows = []
    for k in ctx.compared:
        d = AMI_REGION_DEFS.get(k) or {}
        types = ((ctx.coverage.get("regions") or {}).get(k) or {}).get("compared_types") or []
        rows.append({"region": ctx.regions[k], "states": "; ".join(d.get("states") or []),
                     "counties": "; ".join(d.get("counties") or []),
                     "utc_offset": d.get("utc_offset"),
                     "year": d.get("year"), "seasons": d.get("seasons") or {},
                     "types": "; ".join(SNAKE_TO_TYPE.get(t, t) for t in types)})
    return pd.DataFrame(rows) if rows else None


def _ami_samples(ctx) -> pd.DataFrame | None:
    rows = []
    for k in ctx.compared:
        o = (ctx.coverage.get("regions") or {}).get(k) or {}
        meters, models = o.get("ami_meter_counts") or {}, o.get("comstock_model_counts") or {}
        for t in o.get("compared_types") or []:
            rows.append({"region": ctx.regions[k], "building_type": t,
                         "meters": meters.get(t), "models": models.get(t)})
    return pd.DataFrame(rows) if rows else None


def _end_use_cols():
    # A run in which nothing metered an end use has no column for it.
    return tuple(Col(f"comstock_{eu}_kwh_per_ft2", f"eu_{eu}", "float", "kWh/ft2",
                     f"ComStock mean hourly electricity for {END_USE_TEXT.get(eu, eu.replace('_', ' '))}.",
                     optional=True)
                 for eu in ENDUSE_STACK_ORDER)


# What the file by building type and breakdown divides each building type by, in the order of its rows.
PAIR_BREAKDOWNS = ("census_division", "vintage", "size_bin")

FILES = (
    DataFile(
        "annual_vs_cbecs.csv",
        "Annual energy and floor area against CBECS 2018, by one breakdown at a time",
        lambda ctx: _concat(ctx.csv(f"annual_vs_cbecs_by_{d}.csv") for d in DIMENSIONS),
        (RELEASE, BREAKDOWN, CATEGORY, *ANNUAL,
         Col("cbecs_standard_error", "cbecs_se", "float", "TBtu; ft2 for sqft",
             "Standard error of the CBECS estimate, from EIA's replicate weights."),
         Col("cbecs_rse_pct", "cbecs_rse_pct", "float", "%", "Relative standard error: 100 x standard "
             "error / estimate."),
         *CBECS_CI, *DIFFS, WITHIN_CI,
         *EUI,
         Col("cbecs_eui_standard_error", "cbecs_eui_se", "float", "kBtu/ft2",
             "Standard error of the CBECS EUI, from EIA's replicate weights. " + NO_EUI_CI, optional=True),
         Col("cbecs_eui_rse_pct", "cbecs_eui_rse_pct", "float", "%", "Relative standard error of the CBECS "
             "EUI: 100 x cbecs_eui_standard_error / cbecs_eui.", optional=True),
         *EUI_CI, WITHIN_EUI_CI, SAMPLE_SIZE),
        PageRows("byDim", lambda ctx: list(DIMENSIONS))),
    DataFile(
        "annual_vs_cbecs_by_building_type_and_breakdown.csv",
        "The same, for each building type within each census division, vintage and floor-area bin",
        lambda ctx: _concat(ctx.csv(f"annual_vs_cbecs_by_building_type_and_{d}.csv") for d in PAIR_BREAKDOWNS),
        (RELEASE, BUILDING_TYPE,
         Col("breakdown", lambda df, ctx: df["dimension"].str.replace("^building_type_x_", "", regex=True),
             "string", "", "What each building type is divided by: census_division, vintage or size_bin "
             "(floor area).", enum=True, key="dimension"),
         CATEGORY, *ANNUAL, *CBECS_CI, *DIFFS, *EUI, *EUI_CI,
         # After the columns this file has always had. An assessment made before these
         # columns existed has none of them, and the package leaves them out.
         replace(WITHIN_CI, optional=True), WITHIN_EUI_CI, SAMPLE_SIZE),
        PageRows("byPair", lambda ctx: list(PAIR_BREAKDOWNS))),
    DataFile(
        "eui_distributions.csv",
        "Distribution of building energy use intensity: percentiles by breakdown",
        lambda ctx: ctx.csv("eui_quantiles.csv"),
        (DATASET, BREAKDOWN, CATEGORY,
         Col("building_type", "btype", "string", "", BUILDING_TYPE.text, enum=True),
         FUEL, WEIGHTING, *QUANTILES,
         Col("sample_size", "n_models", "integer", "",
             "Buildings behind the row: ComStock models, or CBECS respondents."),
         Col("small_sample", "thin", "boolean", "", "True where fewer than 10 buildings are behind the row."),
         Col("weighted_total", "weighted_total", "float", "buildings, or ft2 for area weighting",
             "Total weight behind the row: buildings represented, or floor area.")),
        PageRows("quantiles")),
    DataFile(
        "eui_histograms.csv",
        "Distribution of building energy use intensity: histograms by building type",
        lambda ctx: ctx.csv("eui_histograms.csv"),
        (DATASET, BUILDING_TYPE, FUEL, WEIGHTING,
         Col("bin_left", "bin_left", "float", "kBtu/ft2", "Lower edge of the bin."),
         Col("bin_right", "bin_right", "float", "kBtu/ft2", "Upper edge of the bin."),
         Col("weighted_share", "weighted_share", "float", "fraction",
             "Share of the weight in the bin. EUIs above clip_value are counted in the last bin."),
         Col("clip_value", "clip_value", "float", "kBtu/ft2", "Upper edge of the last bin."),
         Col("share_above_clip", "share_above_clip", "float", "fraction",
             "Share of the weight above clip_value.")),
        PageRows("histograms")),
    DataFile(
        "heating_fuel_shares.csv",
        "Main heating fuel: share of heated floor area",
        lambda ctx: ctx.csv("heating_fuel.csv"),
        (Col("dataset", lambda df, ctx: df["run"].map(ctx.dataset), "string", "", DATASET.text, enum=True,
             key="run"),
         Col("building_type", "btype", "string", "", BUILDING_TYPE.text, enum=True),
         Col("breakdown", _national, "string", "", "national, or census_division.", enum=True,
             key="dimension"),
         Col("category", "category", "string", "", "National, or the census division."),
         Col("fuel", "fuel", "string", "", "Main heating fuel.", enum=True),
         Col("heated_floor_area", "area", "float", "ft2", "Heated floor area with this main heating fuel."),
         Col("share_pct", "area_share_pct", "float", "%",
             "Share of the group's heated floor area with a known main heating fuel."),
         Col("records", "n", "integer", "",
             "ComStock models, or CBECS respondents, with this fuel in the group. A ComStock model that "
             "has weight in more than one census division is counted in each of those divisions, and one "
             "time in the national row. Thus the division rows do not add up to the national row."),
         Col("group_records", "cell_n", "integer", "", "ComStock models, or CBECS respondents, in the group."),
         Col("small_sample", "thin", "boolean", "",
             "True where fewer than 30 CBECS respondents are behind the group.")),
        PageRows("heatingFuel")),
    DataFile(
        "design_parameters.csv",
        "Design and operating parameters of the ComStock models: weighted means",
        lambda ctx: ctx.csv("design_params.csv"),
        (RELEASE,
         Col("building_type", "btype", "string", "", BUILDING_TYPE.text, enum=True),
         Col("breakdown", _national, "string", "",
             "national, or what the stock is divided by: building_type, vintage, census_division, state, "
             "hvac_system or climate_zone (the ASHRAE/IECC 2006 climate zone of the county that each "
             "model is simulated in).", enum=True, key="dimension"),
         Col("category", "category", "string", "", "The group within the breakdown; All for national."),
         Col("parameter", "metric", "string", "", "Parameter key; defined in design_parameter_definitions.csv.",
             enum=True),
         Col("mean", "wmean", "float", "see design_parameter_definitions.csv",
             "Mean over the models that have the parameter, weighted as that file's weighted_by says."),
         Col("models", "n_models", "integer", "", "Models with the parameter in the group."),
         Col("coverage_pct", "coverage_pct", "float", "%",
             "Share of the group, by the same weight, whose models have the parameter.")),
        PageRows("designParams")),
    DataFile(
        "design_parameter_definitions.csv",
        "What each design parameter is",
        lambda ctx: ctx.csv("design_params_meta.csv"),
        (Col("parameter", "metric", "string", "", "Parameter key, as in design_parameters.csv."),
         Col("name", "name", "string", "", "Parameter name."),
         Col("group", "group", "string", "", "Group the page shows it under.", enum=True),
         Col("unit", "unit", "string", "", "Unit of the mean."),
         Col("weighted_by", "coverage_basis", "string", "", "What the mean is weighted by."),
         Col("note", "note", "string", "", "How the parameter is computed."))),
    DataFile(
        "ami_regions.csv",
        "AMI regions: where and when the meters are, and how their seasons are defined",
        _ami_regions,
        (REGION,
         Col("states", "states", "string", "", "States the region's counties are in."),
         Col("counties", "counties", "string", "",
             "The region's counties, as NHGIS GISJOIN codes: in.nhgis_county_gisjoin in the published "
             "annual results by county. The ComStock side of the comparison is drawn from these counties."),
         Col("utc_offset_hours", "utc_offset", "integer", "hours",
             "Standard time of the region's meters, in hours from UTC (-5 is Eastern Standard Time). The "
             "published ComStock timeseries are in Eastern Standard Time. The ComStock models of the "
             "region are summed in Eastern Standard Time, and the total is then moved by the difference "
             "to this time zone."),
         Col("meter_data_year", "year", "integer", "", "Calendar year of the meter data. ComStock uses 2018 "
             "weather."),
         Col("summer_months", _months("Summer"), "string", "", "Months counted as summer (1 = January)."),
         Col("shoulder_months", _months("Shoulder"), "string", "", "Months counted as shoulder season."),
         Col("winter_months", _months("Winter"), "string", "", "Months counted as winter."),
         Col("building_types_compared", "types", "string", "",
             "Building types with enough meters to compare."))),
    DataFile(
        "ami_sample_sizes.csv",
        "AMI meters and ComStock models behind each region's comparison",
        _ami_samples,
        (REGION, Col("building_type", _btype, "string", "", BUILDING_TYPE.text, enum=True),
         Col("meters", "meters", "integer", "", "Lowest number of meters that report in an hour of the "
             "year. Hours with fewer than 3 meters are not compared, so a value below 3 means that "
             "some hours are left out."),
         Col("comstock_models", "models", "integer", "",
             "ComStock models of the release under review in the region's counties."))),
    DataFile(
        "ami_hourly_profiles.csv",
        "Mean hourly electricity by season and day type, ComStock against AMI",
        lambda ctx: ctx.per_region("ami_profiles_"),
        (REGION, Col("release", _release_of, "string", "", RELEASE.text, enum=True, key="run"),
         Col("building_type", _btype, "string", "", BUILDING_TYPE.text, enum=True, key="building_type"),
         SEASON, DAY_TYPE,
         Col("hour", "hour", "integer", "", "Hour of the day, 0 to 23, in the local standard time of the "
             "region's meters. ComStock's 15-minute results are summed into the hour that begins at this "
             "time. ComStock is summed in Eastern Standard Time, and the total is then moved to the time "
             "zone of the meters (utc_offset_hours in ami_regions.csv)."),
         Col("comstock_kwh_per_ft2", "comstock_kwh_per_sf", "float", "kWh/ft2",
             "ComStock mean electricity in the hour, per ft2 of floor area."),
         Col("ami_kwh_per_ft2", "ami_kwh_per_sf", "float", "kWh/ft2",
             "Metered mean electricity in the hour, per ft2 of the floor area recorded for the meters."),
         Col("ami_relative_uncertainty_80pct", "ami_sample_uncertainty", "float", "fraction", AMI_UNC),
         Col("comstock_annual_kwh_per_ft2", "comstock_annual_kwh_per_sf", "float", "kWh/ft2",
             "ComStock annual electricity per ft2 for the building type in the region: the divisor of the "
             "page's annual normalization."),
         Col("ami_annual_kwh_per_ft2", "ami_annual_kwh_per_sf", "float", "kWh/ft2",
             "Metered annual electricity per ft2 for the building type in the region."),
         *_end_use_cols()),
        PageRows("amiProfiles", lambda ctx: [ctx.regions[k] for k in ctx.compared], "region")),
    DataFile(
        "ami_load_duration_curves.csv",
        "Load duration curves: the year's hourly electricity, highest hour first",
        lambda ctx: ctx.per_region("ami_ldc_"),
        (REGION, Col("release", _release_of, "string", "", RELEASE.text, enum=True, key="run"),
         Col("building_type", _btype, "string", "", BUILDING_TYPE.text, enum=True, key="building_type"),
         Col("hour_rank", "hours", "integer", "", "Rank of the hour when the year's hours are sorted from "
             "the highest load (1). A subset of ranks is given."),
         Col("comstock_kwh_per_ft2", "comstock_kwh_per_sf", "float", "kWh/ft2",
             "ComStock electricity in the hour of that rank."),
         Col("ami_kwh_per_ft2", "ami_kwh_per_sf", "float", "kWh/ft2", "Metered electricity in the hour of "
             "that rank."),
         Col("ami_relative_uncertainty_80pct", "ami_unc", "float", "fraction", AMI_UNC)),
        PageRows("amiLdc", lambda ctx: [ctx.regions[k] for k in ctx.compared], "region")),
    DataFile(
        "ami_shape_by_region.csv",
        "The daily load shape of ComStock compared with the meters, by building type, region and release",
        _shape,
        (Col("building_type", _btype, "string", "", BUILDING_TYPE.text, enum=True),
         REGION,
         Col("release", _release_of, "string", "", RELEASE.text, enum=True),
         *_shape_cols("Mean over the season and day types compared.", "and the same season and day types as"),
         Col("day_types", "panels", "integer", "", "Season and day-type combinations compared: those "
             "where ComStock and the meters both have all 24 hours."))),
    DataFile(
        "ami_shape_by_region_and_day_type.csv",
        "The daily load shape of ComStock compared with the meters, by building type, region, season, "
        "day type and release",
        lambda ctx: _shape(ctx, by_day_type=True),
        (Col("building_type", _btype, "string", "", BUILDING_TYPE.text, enum=True),
         REGION, SEASON, DAY_TYPE,
         Col("release", _release_of, "string", "", RELEASE.text, enum=True),
         *_shape_cols("For the one season and day type.", "as"))),
)


def _present(f: DataFile, src: pd.DataFrame) -> list[Col]:
    """The file's columns this source can fill."""
    return [c for c in f.cols if not (c.optional and not callable(c.src) and c.src not in src.columns)]


def _frame(src: pd.DataFrame, f: DataFile, ctx: _Context) -> pd.DataFrame:
    out = pd.DataFrame(index=src.index)
    for c in _present(f, src):
        if callable(c.src):
            out[c.name] = c.src(src, ctx)
        else:
            out[c.name] = src[c.src] if c.src in src.columns else pd.NA
        if c.dtype == "integer":
            out[c.name] = pd.to_numeric(out[c.name], errors="coerce").round().astype("Int64")
    return out.reset_index(drop=True)


def _sig6(df: pd.DataFrame) -> pd.DataFrame:
    """Floats to 6 significant figures, as the page rounds them, written in plain notation."""
    out = df.copy()
    for c in out.columns:
        if pd.api.types.is_float_dtype(out[c]):
            out[c] = out[c].map(lambda v: float(f"{v:.6g}") if pd.notna(v) else v)
    return out


def _csv_format(s: pd.Series) -> str:
    """How to_csv writes a column, for the page that writes the same lines (csv_export.js
    csvValue): float (Python's repr), int, bool (True or False) or str. Blank is blank in each."""
    if pd.api.types.is_bool_dtype(s):
        return "bool"
    if pd.api.types.is_float_dtype(s):
        return "float"
    if pd.api.types.is_integer_dtype(s):
        return "int"
    vals = [v for v in s if not pd.isna(v)]
    for fmt, test in (("bool", pd.api.types.is_bool), ("float", pd.api.types.is_float),
                      ("int", pd.api.types.is_integer)):
        if vals and all(test(v) for v in vals):
            return fmt
    return "str"


def _text(v) -> str:
    """A value of a text column as to_csv writes it (before quoting)."""
    return "" if pd.isna(v) else str(v)


def _page_csv(frames: dict, ctx: _Context) -> dict:
    """What the release page needs to save the rows of a chart as lines of a published file
    (resources/csv_export.js). For each file that a chart is drawn from: where the page holds its
    rows (DataFile.page), and for each column the field of a page row that it comes from, how
    to_csv writes it, and for a computed column the map from the values of its source column
    (Col.key) to its own. Each map is taken from the file's own rows, so the page writes the
    text that the file has. frames: file name -> (DataFile, source frame, published frame)."""
    out = {}
    for name, (f, src, df) in frames.items():
        if f.page is None:
            continue
        pub = _sig6(df)
        cols = []
        for c in _present(f, src):
            col = {"name": c.name, "format": _csv_format(pub[c.name])}
            if not callable(c.src):
                col["src"] = c.src
            elif c.key in src.columns:
                pairs = {}
                for k, v in zip(src[c.key], pub[c.name]):
                    if pairs.setdefault(_text(k), _text(v)) != _text(v):
                        raise ValueError(f"{name}: {c.name} is not one value for each {c.key} ({_text(k)!r})")
                col.update(src=c.key, map=pairs)
            else:
                # Computed from nothing in the row (a release with no run column): one value for the file.
                values = {_text(v) for v in pub[c.name]}
                if len(values) != 1:
                    raise ValueError(f"{name}: {c.name} needs Col.key to be written by the page")
                col["value"] = values.pop()
            cols.append(col)
        out[name] = {"table": f.page.table,
                     "parts": [str(p) for p in f.page.parts(ctx)] if f.page.parts else None,
                     "partField": f.page.part_field, "columns": cols}
    return out


def _git_state() -> dict:
    """The ComStock commit this code is at, and whether its package has changes on top of it."""
    pkg = Path(__file__).resolve().parent.parent

    def git(*args):
        return subprocess.run(["git", *args], cwd=pkg, capture_output=True, text=True,
                              timeout=60, check=True).stdout.strip()
    try:
        return {"commit": git("rev-parse", "HEAD"),
                "uncommitted_changes": bool(git("status", "--porcelain", "--untracked-files=no", "--", "."))}
    except (OSError, subprocess.SubprocessError):
        return {"commit": None, "uncommitted_changes": None}


def _code() -> dict:
    """The code behind a package: the repository, the commit and the versions.
    Read once for a build, so the page and provenance.json name the same commit."""
    return {"repository": REPOSITORY, **_git_state(),
            "comstockpostproc_version": COMSTOCKPOSTPROC_VERSION,
            "results_dashboard_version": DASHBOARD_VERSION}


def _sha256(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as fh:
        for chunk in iter(lambda: fh.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def _dictionary(written: dict) -> pd.DataFrame:
    rows = []
    for f in FILES:
        df = written.get(f.name)
        if df is None:
            continue
        for c in (c for c in f.cols if c.name in df.columns):
            enums = ""
            if c.enum:
                vals = [str(v) for v in pd.unique(df[c.name].dropna())]
                enums = "; ".join(sorted(vals, key=str.lower)) if len(vals) <= 60 else ""
            rows.append({"field_name": c.name, "field_location": f"data/{f.name}",
                         "data_type": c.dtype, "units": c.units, "field_description": c.text,
                         "allowable_enumerations": enums})
    return pd.DataFrame(rows)


def _published(ctx: _Context) -> list[dict]:
    out = []
    for r in ctx.manifest.get("runs", []):
        loc = dashboard.run_oedi(r)
        out.append({
            "key": r["key"], "label": r.get("label"),
            "role": "release under review" if r["key"] == ctx.primary else "comparison release",
            "athena_tables": {k: r.get(k) for k in ("md_table", "md_county_table", "ts_table") if r.get(k)},
            "athena_database": r.get("database"),
            "oedi": loc,
        })
    return out


def _oedi_folder(published: list[dict]) -> dict | None:
    """Where the package is published: the s3:// folder (as publish_destination gives it from
    provenance.json) and its page in the OEDI file viewer. None for a run that is not a
    published release.

    Also the two places that say what changed in the release, which the page links for a
    reader comparing it with an earlier release (2026 R1 review, 12-14): the README of the
    release, beside this folder on OEDI, and its release notes on GitHub. The release notes
    are at the tag "<year>-<release number>" (2026-1 for 2026 R1)."""
    for r in published:
        dataset = (r.get("oedi") or {}).get("dataset")
        if r.get("role") == "release under review" and dataset:
            s3 = f"{dataset.rstrip('/')}/{PUBLISH_FOLDER}/"
            bucket, _, prefix = s3.removeprefix("s3://").partition("/")
            root = dataset.removeprefix("s3://").partition("/")[2]
            tag = re.search(r"/(\d{4})/[a-z]+_(?:amy|tmy)\d{4}_release_(\d+)/?$", dataset)
            return {"s3": s3, "viewer": f"{OEDI_VIEWER}?{urlencode({'bucket': bucket, 'prefix': prefix})}",
                    "readme": f"https://{bucket}.s3.amazonaws.com/{root.rstrip('/')}/README.md",
                    "release_notes": f"{REPOSITORY}/releases/tag/{tag[1]}-{tag[2]}" if tag else None}
    return None


def _or_list(items) -> str:
    items = [str(i) for i in items]
    return items[0] if len(items) == 1 else f"{', '.join(items[:-1])} or {items[-1]}"


def _county_span(ctx) -> str:
    """How many counties the compared regions cover, as the page's About tab says it."""
    n = [len((AMI_REGION_DEFS.get(k) or {}).get("counties") or []) for k in ctx.compared]
    n = [c for c in n if c]
    if not n:
        return ""
    lo, hi = min(n), max(n)
    return f"{lo} to {hi} counties" if lo != hi else f"{lo} count{'y' if lo == 1 else 'ies'}"


def _floor_area_text(annual: pd.DataFrame | None, primary: str) -> str:
    """Floor area against CBECS, as the page's About tab says it (floorAreaText)."""
    if annual is None:
        return ""
    sq = annual[(annual["release"] == primary) & (annual["breakdown"] == "building_type")
                & (annual["metric"] == "sqft")]
    nat = sq.loc[sq["category"] == "All", "pct_difference"].dropna()
    typ = sq.loc[sq["category"] != "All", "pct_difference"].dropna()
    if nat.empty:
        return ""
    if not typ.empty and max(abs(nat.iloc[0]), typ.abs().max()) < 0.5:
        # The survey error of the floor area is then in the two totals alike. It is in the interval
        # of a total, and it cannot make the totals differ: the interval of the EUI is the one to
        # test a difference with. Said only where the assessment has that interval.
        # Short, as on the page (owner, 12-14): the reason above stays out of the text.
        test = ("Test it with the confidence interval of the intensity (`within_cbecs_eui_ci95`). "
                if "cbecs_eui_ci95_low" in annual.columns else "")
        return (f"By design, ComStock {primary} has the same floor area as CBECS for each building type: its "
                "weights are scaled to the CBECS floor area. A difference in total energy, by building type or "
                f"for the whole stock, is therefore a difference in intensity. {test}In other breakdowns, such "
                "as vintage or census division, the floor area can differ, so compare the intensity as well.")
    n = nat.iloc[0]
    span = f" ({typ.min():+.1f}% to {typ.max():+.1f}% by building type)" if len(typ) > 1 else ""
    return (f"The floor area of ComStock {primary} is {abs(n):.1f}% {'above' if n >= 0 else 'below'} CBECS "
            f"nationally{span}. A difference in total energy includes the difference in floor area. "
            "Compare the intensity as well as the totals.")


def _other_floor_area_text(annual: pd.DataFrame | None, published: list[dict], primary: str) -> str:
    """The floor area of each other release against CBECS, where it differs, with the known issue
    that explains the difference (dashboard.known_issues), as the page's About tab says it
    (floorAreaText). A reader asked why 2025 R3 does not have the CBECS floor area (12-14)."""
    if annual is None:
        return ""
    out = []
    for p in published:
        label = p["label"]
        if p["role"] == "release under review" or label == primary:
            continue
        sq = annual[(annual["release"] == label) & (annual["breakdown"] == "building_type")
                    & (annual["metric"] == "sqft")]
        nat = sq.loc[sq["category"] == "All", "pct_difference"].dropna()
        typ = sq.loc[sq["category"] != "All", "pct_difference"].dropna()
        if nat.empty or max(abs(nat.iloc[0]), typ.abs().max() if not typ.empty else 0.0) < 0.5:
            continue
        n = nat.iloc[0]
        issue = next((i for i in dashboard.known_issues(p.get("oedi")) if i["topic"] == "floor_area"), None)
        out.append(f"The floor area of ComStock {label} is {abs(n):.1f}% {'above' if n >= 0 else 'below'} "
                   "CBECS nationally"
                   + (f" because {issue['cause']} (see the [known issue]({issue['url']}))" if issue else "")
                   + ".")
    return " ".join(out)


def _how_to_open(page_bytes: int | None, folder: dict | None, chart_csv: bool = False) -> list[str]:
    """The README's lines on how to open the page, save it and download the data. A reader
    who opened the page from the OEDI file viewer took a slow page for a broken one, and did
    not know how to keep a copy (2026 R1, 12-12). The page's About tab says the same.
    chart_csv: the page's figures have a CSV button (_page_csv)."""
    size = f" It is one file of {page_bytes / 1e6:.1f} MB." if page_bytes else ""
    opened = (f"Click `{PAGE_NAME}` in the [OEDI file viewer]({folder['viewer']}). The page opens in your "
              "web browser." if folder else f"Open `{PAGE_NAME}` in a web browser.")
    L = ["## How to open and download", "",
         f"- **Open the page.** {opened}{size} The page shows \"Loading the comparison data…\" until it "
         "is ready.",
         f"- **Save the page.** Click *Download this page* at the top of the page. You can also right-click "
         f"`{PAGE_NAME}` in the file viewer and select *Save link as*. The saved page works without a "
         "network connection.",
         f"- **Web browser.** The page needs a recent web browser: {BROWSERS}.",
         "- **Download the data.** To download a CSV file, click it in `data/` in the file viewer."]
    if folder:
        L[-1] += (" To download all the files at once, use the AWS command line interface. It needs no AWS "
                  "account:")
        # The local folder written as a path, with the sentence after it: a reader took the space
        # before a bare folder name for a typing error (2026 R1 review, 12-14).
        L += ["", "  ```", f"  aws s3 cp --no-sign-request --recursive {folder['s3']} ./{PUBLISH_FOLDER}/",
              "  ```", "",
              f"  The command has two locations: the folder on OEDI, then `./{PUBLISH_FOLDER}/`, the folder on "
              "your computer that the files are copied to."]
    if chart_csv:
        L.append("- **Download the data of one figure.** Click *CSV* above the figure on the page. The saved CSV "
                 "file has the rows of the data file that the figure is drawn from, with the same columns and "
                 "values.")
    return L + [""]


def _changes_text(folder: dict | None) -> str:
    """Where to read what changed in the release, for a reader who compares it with an earlier
    release, as the page's Overview says it (changesText). Empty for a package that is not
    published, which has neither link."""
    notes, readme = (folder or {}).get("release_notes"), (folder or {}).get("readme")
    if not (notes or readme):
        return ""
    return ("Many model inputs and methods changed between the ComStock releases."
            + (f" For every change, read the [release notes]({notes}) on GitHub." if notes else "")
            + (f" For a summary of the main changes, read the [README of the release]({readme})." if readme
               else ""))


def _readme(ctx: _Context, written: dict, published: list[dict], named: bool,
            page_bytes: int | None = None, folder: dict | None = None, chart_csv: bool = False) -> str:
    primary = ctx.release(ctx.primary)
    others = [p["label"] for p in published if p["role"] != "release under review"]
    regions = [ctx.regions[k] for k in ctx.compared]
    years = sorted({(AMI_REGION_DEFS.get(k) or {}).get("year") for k in ctx.compared} - {None})
    annual = written.get("annual_vs_cbecs.csv")
    changes = _changes_text(folder) if others else ""
    floor_area = " ".join(t for t in (_floor_area_text(annual, primary),
                                      _other_floor_area_text(annual, published, primary)) if t)
    L = [f"# ComStock {primary}: comparison with CBECS 2018 and metered data", ""]
    L += [f"This folder compares ComStock {primary} with two independent references. ComStock is a model of "
          "the U.S. commercial building stock [1]. The 2018 Commercial Buildings Energy Consumption Survey "
          "(CBECS) is the reference for annual energy use, floor area and main heating fuel [2]. Metered "
          "electricity data from advanced metering infrastructure (AMI) are the reference for hourly load "
          "shapes [5]."
          + (f" ComStock {' and '.join(others)} is included for comparison." if others else "")
          + (f" {changes}" if changes else ""),
          "",
          f"To see the comparisons, open `{PAGE_NAME}` in a web browser. The page is a single file and needs "
          "no network connection. Its About tab describes the references and their limits. The `data/` "
          "folder contains the numbers behind the figures, and `data_dictionary.tsv` describes every "
          "column.", ""]
    L += _how_to_open(page_bytes, folder, chart_csv)
    L += ["## Files", "", "| File | Contents | Rows |", "|---|---|---|",
          f"| `{PAGE_NAME}` | The comparison dashboard | |"]
    for f in FILES:
        if f.name in written:
            L.append(f"| `data/{f.name}` | {f.title} | {len(written[f.name]):,} |")
    L += ["| `data_dictionary.tsv` | Every column of every CSV: type, units and description | |",
          "| `provenance.json` | The published tables read, the code that read them, dates and checksums | |",
          ""]
    L += ["## How the comparisons are made", "",
          "- **% difference** is 100 x (ComStock - CBECS) / CBECS. Annual energy is site energy in TBtu. "
          "Energy use intensity (EUI) is in kBtu/ft2 per year.",
          "- **CBECS confidence intervals** (95%) come from the replicate weights that EIA supplies. A "
          "ComStock value inside the interval agrees with the survey within the precision of the survey.",
          *(["- **EUI confidence intervals.** A CBECS EUI has its own interval (`cbecs_eui_ci95_low`, "
             "`cbecs_eui_ci95_high`). The EUI is energy over floor area, and it is calculated again with "
             "each replicate weight, as each total is. This interval is usually narrower than the interval "
             "of the total: a sample that has more floor area also has more energy, so part of the "
             "sampling error cancels in the ratio. A ComStock value can therefore be inside the interval "
             "of the total and outside the interval of the EUI (`within_cbecs_ci95`, "
             "`within_cbecs_eui_ci95`). A group that has one surveyed building has no EUI interval."]
            if annual is not None and "cbecs_eui_ci95_low" in annual.columns else []),
          *(["- **Sample size.** `cbecs_sample_size` is the number of CBECS buildings in the survey sample "
             "behind each CBECS value. Where too few buildings are behind a CBECS EUI above zero to measure "
             "its error, for example one building, the EUI has no interval. The tests `within_cbecs_ci95` "
             "and `within_cbecs_eui_ci95` are then blank, not False. EIA does not publish a CBECS estimate "
             f"that rests on fewer than {EIA_MIN_SAMPLE} responding buildings [2]. Use such a group as weak "
             "evidence, of agreement and of a difference alike."]
            if annual is not None and "cbecs_sample_size" in annual.columns else []),
          "- **CBECS end uses** are EIA model estimates, not measurements (`cbecs_value_type`). The CBECS "
          f"fuel totals come mainly from billing records. {END_USE_INTERVAL} {END_USE_DIFFERENCE}",
          "- **Distributions** have two weightings: by building count (a typical building) or by floor "
          "area (where the floor area and most of the energy are).",
          "- **Percentiles** are weighted. The buildings are sorted by EUI. Each building is at the "
          "midpoint of its own weight on the scale of cumulative weight, and a percentile between two "
          "buildings is interpolated. Buildings with the same EUI are sorted heaviest first, and a "
          "percentile between two of them is that EUI. The largest group with the same EUI is the "
          "buildings without natural gas (0 kBtu/ft2), in ComStock and in CBECS. Therefore some natural "
          "gas percentiles are exactly 0.",
          *([f"- **Floor area.** {floor_area}"] if floor_area else []),
          "- **Climate zones** are the ASHRAE/IECC 2006 climate zones of the county that each ComStock "
          "model is simulated in (`in.as_simulated_ashrae_iecc_climate_zone_2006`). CBECS has no climate zone.",
          "- **AMI profiles** are mean hourly electricity per ft2 for each season and day type, in the "
          "local standard time of the region's meters. The dashboard compares normalized profiles: each "
          "profile is divided by its "
          "annual total or its daily total. The reason is that the recorded floor area of a metered "
          "building is not always reliable. The CSVs give kWh/ft2 and the annual totals, so you can "
          "calculate each view.",
          "- **Load-shape difference** (`ami_shape_by_region.csv`) is the share of the day's electricity that "
          "ComStock uses in different hours than the meters. Each mean day is divided by its daily total. "
          "The measure is half of the sum of the 24 absolute hourly differences. The file gives its mean "
          "over the seasons and day types compared. 0% means the same shape.",
          f"- **Base load as a share of peak** (same file) is the mean of the {BASE_PEAK_HOURS} lowest hours "
          f"of the mean day, as a percentage of the mean of the {BASE_PEAK_HOURS} highest hours. The file "
          f"gives it for ComStock and for the meters. `{BASE_TO_PEAK_DIFFERENCE}` is the ComStock share "
          "minus the share of the meters, in percentage points. A negative value means a peakier day than "
          "the meters, and a positive value means a flatter day. A value further from zero means worse "
          "alignment.",
          "- **By season and day type.** `ami_shape_by_region_and_day_type.csv` gives the two measures for "
          "each season and day type. `ami_shape_by_region.csv` gives their mean over the seasons and day "
          "types compared.", ""]
    L += ["## Limits of the references", "",
          "CBECS is the national sample survey of commercial buildings by EIA: 6,436 buildings in 2018, "
          "with weights that represent about 5.9 million buildings [2, 3]. It is a reference with its own "
          "uncertainty, not the ground truth:", "",
          "- Every estimate has sampling error. The error increases when fewer responding buildings are "
          "behind the estimate.",
          "- Consumption totals come mainly from the billing records of energy suppliers, and about a "
          "quarter of the electricity and natural gas values are imputed [3]. EIA estimates the end uses "
          "with models [4].",
          "- CBECS covers buildings over 1,000 ft2 that have at least half of their floor area in "
          "commercial use [2]. This folder uses only the building types that ComStock models. The ComStock "
          f"documentation lists the [building types that ComStock does not model]({NOT_MODELED_TYPES}). The "
          "folder uses the public-use microdata, and tabulations from the microdata can differ slightly from "
          "the published EIA tables. The microdata have no climate zone, so the climate-zone rows are "
          "ComStock only.", ""]
    if regions:
        span = _county_span(ctx)
        L += [f"The AMI data are interval electricity readings from utility meters on commercial buildings in "
              f"{len(regions)} regions. The End-Use Load Profiles project assembled them to calibrate and "
              f"validate ComStock [5]. The meter data are not part of this folder.", "",
              "- The recorded building type and floor area of a metered building are not always reliable.",
              f"- ComStock uses 2018 weather. The meter data are from "
              f"{_or_list(years) if years else 'other years'}, and `ami_regions.csv` gives the year of each "
              "region. The comparison applies no weather normalization. Each dataset is averaged over its "
              "own year, so part of a difference can come from the weather.",
              "- The published ComStock timeseries are in Eastern Standard Time. For each region, the "
              "ComStock models are summed in Eastern Standard Time, and the total is then moved to the "
              "local standard time of the region's meters (`ami_regions.csv`). ComStock simulates some "
              "models of a region with a weather station in another time zone. The hours of those models "
              "are off by the difference, usually one hour.",
              "- A building type is compared in a region only where at least 3 meters report in 95% of the "
              "hours. Hours with fewer than 3 meters are left out. `ami_sample_sizes.csv` gives the "
              "lowest number of meters that report in an hour of the year, so it can be below 3. The "
              "metered means have 80% confidence intervals. The two load-shape measures use the mean "
              "profiles only, not those intervals.",
              "- The data are for electricity only.",
              "- The name of each region is " + ("a utility or city, then the state or states of its meters"
                                                 if named else "the state or states of its meters") + "."
              + (f" A region covers {span}, not a whole state (`ami_regions.csv` lists the counties)." if span
                 else "")
              + " The ComStock side of each comparison uses the models in the same counties.", ""]
    L += ["## Sources", ""]
    for p in published:
        o = p["oedi"]
        where = (f"OEDI data lake, `{o['dataset']}`: " + ", ".join(f"`{v}`" for k, v in o.items() if k != "dataset")
                 if o else ", ".join(f"`{t}`" for t in p["athena_tables"].values()))
        L.append(f"- ComStock {p['label']} ({p['role']}): {where}")
    L += ["- CBECS 2018: EIA public-use microdata [2].",
          "- AMI: utility meter data assembled for the End-Use Load Profiles project [5].", ""]
    if annual is not None:
        kinds = annual.drop_duplicates("metric").set_index("metric")["cbecs_value_type"]
        L += ["## Annual metrics", "",
              "The `metric` column of the annual files. Energy is site energy in TBtu.", "",
              "| metric | What it is | CBECS value |", "|---|---|---|"]
        L += [f"| `{m}` | {metric_text(m)} | {kinds.get(m, '')} |" for m in annual["metric"].unique()]
        L.append("")
    L += ["## References", ""]
    for i, (ref, url) in enumerate(REFERENCES, 1):
        L.append(f"{i}. {ref} {url}")
    L += ["", "## Provenance", "",
          f"Made with ComStock's postprocessing (comstockpostproc {COMSTOCKPOSTPROC_VERSION}) from the "
          f"assessment of {ctx.manifest.get('created', '')[:10]}. The code is in the ComStock repository on "
          f"GitHub, {REPOSITORY}, in `{CODE_FOLDER}`. `provenance.json` gives the code commit, the "
          "tables read, and a SHA-256 checksum for each file.", ""]
    return "\n".join(L)


# The About tab's references (dashboard.js ABOUT_REFS), in the same order.
REFERENCES = (
    ("Parker, A., et al. 2023. ComStock Reference Documentation: Version 1. NREL/TP-5500-83819. Golden, CO: "
     "National Renewable Energy Laboratory.", "https://www.osti.gov/biblio/1967948"),
    ("U.S. Energy Information Administration (EIA). 2022. 2018 Commercial Buildings Energy Consumption "
     "Survey (CBECS): final results and public-use microdata.",
     "https://www.eia.gov/consumption/commercial/data/2018/"),
    ("EIA. 2023. 2018 CBECS Methodology: response rates and data quality.",
     "https://www.eia.gov/consumption/commercial/data/2018/index.php?view=methodology"),
    ("EIA. 2023. 2018 CBECS Methodology: end-use consumption estimates.",
     "https://www.eia.gov/consumption/commercial/reports/2018/estimated-end-use.php"),
    ("Wilson, E. J. H., et al. 2022. End-Use Load Profiles for the U.S. Building Stock: Methodology and "
     "Results of Model Calibration, Validation, and Uncertainty Quantification. NREL/TP-5500-80889. Golden, "
     "CO: National Renewable Energy Laboratory.", "https://doi.org/10.2172/1854582"),
)


def build(assess: Path, out_dir: Path, name_ami_regions: bool = NAME_AMI_REGIONS) -> Path:
    """Write the release package for one assessment into out_dir and return out_dir."""
    assess, out_dir = Path(assess), Path(out_dir)
    ctx = _Context(assess, name_ami_regions)
    data = out_dir / "data"
    data.mkdir(parents=True, exist_ok=True)
    code = _code()
    published = _published(ctx)
    folder = _oedi_folder(published)
    # The files first: the page's CSV button writes their lines (_page_csv).
    frames = {}
    for f in FILES:
        src = f.read(ctx)
        if src is not None and not src.empty:
            frames[f.name] = (f, src, _frame(src, f, ctx))
    page_csv = _page_csv(frames, ctx)
    page = dashboard.build(assess, out_dir / PAGE_NAME, release=True, name_ami_regions=name_ami_regions,
                           code={**code, "folder": CODE_FOLDER}, oedi_folder=folder, csv_files=page_csv)

    written = {}
    for f in FILES:
        target = data / f.name
        if f.name not in frames:
            target.unlink(missing_ok=True)
            continue
        df = frames[f.name][2]
        _sig6(df).to_csv(target, index=False, lineterminator="\n")
        written[f.name] = df
    _dictionary(written).to_csv(out_dir / "data_dictionary.tsv", sep="\t", index=False, lineterminator="\n")

    (out_dir / "README.md").write_text(_readme(ctx, written, published, name_ami_regions,
                                               page_bytes=page.stat().st_size, folder=folder,
                                               chart_csv=bool(page_csv)),
                                       encoding="utf-8", newline="\n")
    files = [page, out_dir / "README.md", *(data / n for n in written), out_dir / "data_dictionary.tsv"]
    # The folder is uploaded as it is: anything else in it would be published too.
    ours = {p.resolve() for p in files} | {(out_dir / "provenance.json").resolve()}
    stray = sorted(p.relative_to(out_dir).as_posix() for p in out_dir.rglob("*")
                   if p.is_file() and p.resolve() not in ours)
    if stray:
        logger.warning("release package %s holds files this build did not write, which an upload of "
                       "the folder would publish: %s", out_dir, ", ".join(stray))
    provenance = {
        "title": f"ComStock {ctx.release(ctx.primary)}: comparison with CBECS 2018 and metered data",
        "created": datetime.now().isoformat(timespec="seconds"),
        "assessment_created": ctx.manifest.get("created"),
        # True: every number came from a query run for that assessment, none from
        # results cached on the machine that built it. None: an older assessment.
        "assessment_fresh_queries": ctx.manifest.get("fresh_queries"),
        "publish_folder": PUBLISH_FOLDER,
        "code": code,
        "releases": published,
        "references": {"cbecs": "EIA 2018 CBECS public-use microdata",
                       "ami": {"regions": [ctx.regions[k] for k in ctx.compared],
                               "regions_named": bool(name_ami_regions)},
                       # what cspp.load_cbecs and cspp.load_ami were given
                       "truth_data": ctx.manifest.get("truth_data") or {}},
        "files": [{"path": p.relative_to(out_dir).as_posix(), "bytes": p.stat().st_size,
                   "sha256": _sha256(p)} for p in files],
    }
    (out_dir / "provenance.json").write_text(json.dumps(provenance, indent=2), encoding="utf-8", newline="\n")
    return out_dir


# ---------------------------------------------------------------------------
# publishing the package
# ---------------------------------------------------------------------------
# What S3 serves each file as. boto3's upload_file sends binary/octet-stream, and
# a page served as that is downloaded instead of opened in the browser.
CONTENT_TYPES = {".html": "text/html; charset=utf-8", ".csv": "text/csv; charset=utf-8",
                 ".md": "text/markdown; charset=utf-8",
                 ".tsv": "text/tab-separated-values; charset=utf-8", ".json": "application/json"}
PUBLISH_MODES = ("plan", "upload", "verify")


def _content_type(rel: str) -> str:
    return CONTENT_TYPES.get(Path(rel).suffix.lower(), "application/octet-stream")


def _read_provenance(folder: Path) -> dict:
    path = Path(folder) / "provenance.json"
    if not path.is_file():
        raise FileNotFoundError(f"{path} not found: build the package first (release_page=True)")
    return json.loads(path.read_text(encoding="utf-8"))


def publish_destination(folder) -> str | None:
    """The s3:// prefix a package goes to: the OEDI dataset of the release under
    review, as provenance.json records it, plus PUBLISH_FOLDER. None for a run
    that is not a published release."""
    prov = _read_provenance(folder)
    for r in prov.get("releases", []):
        dataset = (r.get("oedi") or {}).get("dataset")
        if r.get("role") == "release under review" and dataset:
            return f"{dataset.rstrip('/')}/{prov.get('publish_folder') or PUBLISH_FOLDER}/"
    return None


def package_problems(folder, allow_uncommitted: bool = False) -> list[str]:
    """Why a built package must not be published as it is; [] when it may be.

    The folder must hold exactly the files its provenance.json lists, each with
    the size and checksum recorded at the build. The build must name its code
    commit and have had no uncommitted changes, so that the published
    provenance points at code anyone can check out (`allow_uncommitted` for a
    trial upload to a private prefix).
    """
    folder = Path(folder)
    prov = _read_provenance(folder)
    listed = {f["path"]: f for f in prov.get("files", [])}
    problems = []
    for rel, f in listed.items():
        p = folder / rel
        if not p.is_file():
            problems.append(f"{rel} is in provenance.json but not in the folder")
        elif p.stat().st_size != f.get("bytes") or _sha256(p) != f.get("sha256"):
            problems.append(f"{rel} changed after the build: its checksum is not the one in provenance.json")
    stray = sorted(rel for rel in (p.relative_to(folder).as_posix() for p in folder.rglob("*") if p.is_file())
                   if rel not in listed and rel != "provenance.json")
    if stray:
        problems.append("the folder holds files the build did not write: " + ", ".join(stray))
    code = prov.get("code") or {}
    if not code.get("commit"):
        problems.append("provenance.json names no code commit: the package was built outside a git checkout")
    elif code.get("uncommitted_changes") is not False and not allow_uncommitted:
        problems.append(f"the package was built from code with uncommitted changes on top of "
                        f"{code['commit'][:8]}: commit them, then build the package again")
    return problems


def _holds(body: bytes, size, etag, read: Callable[[], bytes]) -> bool:
    """Whether a published object with this size and tag holds exactly `body`.

    The tag of an object that was written in one request is the MD5 of its
    bytes, and publish() writes each file that way. The S3 console and the AWS
    CLI write a large file in parts. Then the tag has the form <hash>-<parts>
    and is not a checksum of the bytes, so the object is read (`read()`
    returns its bytes) and compared.
    """
    if size != len(body):
        return False
    etag = str(etag or "").strip('"')
    return read() == body if "-" in etag else etag == hashlib.md5(body).hexdigest()


def publish(folder, mode: str = "plan", destination: str | None = None, store=None,
            allow_uncommitted: bool = False) -> dict:
    """Upload a built package to its release's OEDI prefix, or check one.

    mode "plan" (the default) changes nothing. It checks the folder against its
    provenance.json (package_problems) and lists each file with its key, its
    content type and its state at the destination: new, same or replaced.
    "upload" does the same checks and stops on any problem. Otherwise it writes
    every file with its content type (CONTENT_TYPES) and an MD5 that S3 checks,
    provenance.json last, so that an upload that stops part way has no
    provenance. Then it verifies. "verify" compares the files at the
    destination with the folder, read as a reader reads them: anonymously in a
    public bucket.

    The destination is publish_destination(folder); `destination` (an s3://
    prefix) replaces it, for example a private prefix to look at the page
    first. An upload also stops when the destination holds files that the
    package does not have, because they would stay published beside it. An
    empty object whose key ends in "/" is not such a file: the S3 console
    writes one for each folder that is made in it, and the report names it in
    folder_placeholders. It never deletes anything. `store` stands in for S3
    in tests (see model_transfer.S3Store). Returns the report: mode,
    destination, files, other_objects, folder_placeholders, problems.
    """
    if mode not in PUBLISH_MODES:
        raise ValueError(f"mode is one of {', '.join(PUBLISH_MODES)}, not {mode!r}")
    folder = Path(folder)
    prov = _read_provenance(folder)
    dest = destination or publish_destination(folder)
    if not dest or not str(dest).startswith("s3://"):
        raise ValueError(f"no s3:// destination (got {dest!r}). provenance.json gives the release under review "
                         "no OEDI location, so give `destination`.")
    bucket, _, prefix = str(dest)[len("s3://"):].partition("/")
    prefix = prefix.strip("/") + "/" if prefix.strip("/") else ""
    rels = [f["path"] for f in prov.get("files", [])] + ["provenance.json"]
    if store is None:
        from ..model_transfer import S3Store
        store = S3Store()
    report = {"mode": mode, "destination": f"s3://{bucket}/{prefix}", "problems": [], "other_objects": [],
              "folder_placeholders": [],
              "files": [{"path": rel, "key": prefix + rel, "content_type": _content_type(rel),
                         "bytes": (folder / rel).stat().st_size if (folder / rel).is_file() else None}
                        for rel in rels]}
    if mode != "verify":
        report["problems"] += package_problems(folder, allow_uncommitted)
    try:
        listed = list(store.list_objects(bucket, prefix))
        # The S3 console writes an empty object whose key ends in "/" for each folder that is made in
        # it. That is a placeholder, not a file that would stay published beside the package.
        report["folder_placeholders"] = sorted(key for key, size, _etag in listed if key.endswith("/") and not size)
        there = {key: (size, etag) for key, size, etag in listed if key not in report["folder_placeholders"]}
    except Exception as exc:                                      # noqa: BLE001
        there = None
        report["problems"].append(f"could not list {report['destination']}: {type(exc).__name__}: {exc}")
    if there is not None:
        keys = {f["key"] for f in report["files"]}
        report["other_objects"] = sorted(set(there) - keys)
        if report["other_objects"]:
            shown = ", ".join(report["other_objects"][:10])
            more = len(report["other_objects"]) - 10
            report["problems"].append(
                f"{report['destination']} holds {len(report['other_objects'])} file(s) that the package does "
                f"not have, which would stay published beside it: {shown}"
                + (f" and {more} more" if more > 0 else ""))
        for f in report["files"]:
            p = folder / f["path"]
            f["state"] = ("new" if f["key"] not in there
                          else "same" if p.is_file() and _holds(
                              p.read_bytes(), *there[f["key"]],
                              lambda key=f["key"]: store.client.get_object(Bucket=bucket, Key=key)["Body"].read())
                          else "replaced")
    if mode == "upload":
        if report["problems"]:
            raise RuntimeError("nothing uploaded: " + "; ".join(report["problems"]))
        logger.info("AWS identity: %s", store.identity())
        for f in report["files"]:
            body = (folder / f["path"]).read_bytes()
            store.client.put_object(Bucket=bucket, Key=f["key"], Body=body, ContentType=f["content_type"],
                                    ContentMD5=base64.b64encode(hashlib.md5(body).digest()).decode())
            logger.info("uploaded s3://%s/%s (%d bytes)", bucket, f["key"], len(body))
    if mode in ("upload", "verify"):
        report["problems"] += _published_problems(folder, bucket, prefix, rels, store)
    _log_publish(report)
    return report


def _published_problems(folder: Path, bucket: str, prefix: str, rels: list, store) -> list[str]:
    """What is wrong with the files at s3://bucket/prefix compared with the
    folder: missing, different, served as the wrong type, or (in a public
    bucket) not readable by anyone. [] when nothing is."""
    import botocore.exceptions

    from ..model_transfer import PUBLIC_BUCKETS
    public = bucket in PUBLIC_BUCKETS
    client = store.public if public else store.client
    problems = []
    for rel in rels:
        if not (folder / rel).is_file():
            problems.append(f"{rel} is not in the folder, so it cannot be compared")
            continue
        try:
            head = client.head_object(Bucket=bucket, Key=prefix + rel)
        except botocore.exceptions.ClientError as e:
            code = str(e.response.get("Error", {}).get("Code", ""))
            problems.append(f"{rel} is missing" if code in ("404", "NoSuchKey", "NotFound")
                            else f"{rel} cannot be read by anyone ({code})" if public
                            else f"{rel} cannot be read ({code})")
            continue
        body = (folder / rel).read_bytes()
        if not _holds(body, head.get("ContentLength"), head.get("ETag"),
                      lambda key=prefix + rel: client.get_object(Bucket=bucket, Key=key)["Body"].read()):
            problems.append(f"{rel} differs from the file in the folder")
        if head.get("ContentType") != _content_type(rel):
            problems.append(f"{rel} is served as {head.get('ContentType')!r}, not {_content_type(rel)!r}")
    return problems


def _log_publish(report: dict) -> None:
    logger.info("release package, %s: %s", report["mode"], report["destination"])
    for f in report["files"]:
        logger.info("  %-50s %10s bytes  %-42s %s", f["path"], f["bytes"], f["content_type"], f.get("state", ""))
    for key in report.get("folder_placeholders", []):
        logger.info("  folder placeholder at the destination (an empty object, not a file): %s", key)
    for p in report["problems"]:
        logger.warning("  problem: %s", p)
    if not report["problems"]:
        logger.info("  no problems")
