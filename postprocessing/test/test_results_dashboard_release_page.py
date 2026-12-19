# ComStock™, Copyright (c) 2025 Alliance for Sustainable Energy, LLC. All rights reserved.
# See top level LICENSE.txt file for license terms.
"""The release page and its package: the same assessment drawn for readers of a release. No Athena.

dashboard.build(..., release=True) writes the page from the metrics the standard
page reads; release_package.build() writes it into the folder published with the
release, with the data behind it. These tests pin what differs: the release under
review drawn last, no measures, the AMI regions named by utility or city and
state, the page's own header, and a package whose files, dictionary and
provenance agree.
"""

import base64
import hashlib
import io
import json
import re
import shutil
import subprocess
from pathlib import Path

import botocore.exceptions
import pandas as pd
import pytest

from comstockpostproc.results_dashboard import dashboard, distributions, release_package
from comstockpostproc.results_dashboard.ami_shapes import daily_shape_comparison, published_daily_shape

# The fixture's region keys, which name utilities and a city: not inside another
# word (keepBox), but caught inside a file or key name (ami_profiles_pepco).
UTILITY_KEYS = re.compile(r"(?<![a-z])(pepco|epb|seattle)(?![a-z])", re.I)
# The keys as keys, lower case: the published names ("Pepco (DC, MD)") never are.
RAW_KEYS = re.compile(r"(?<![A-Za-z])(pepco|epb|seattle)(?![A-Za-z])")


def _assessment(tmp_path, display_order, regions=("pepco",)):
    m = tmp_path / "metrics"
    m.mkdir()
    (tmp_path / "manifest.json").write_text(json.dumps({
        "runs": [{"key": "r1_2026", "label": "2026 R1", "md_table": "r1_md", "color": "#0072B2"},
                 {"key": "r3_2025", "label": "2025 R3", "md_table": "r3_md", "color": "#E69F00"}],
        "primary_run": "r1_2026",
        "display_order": display_order,
        "references": {"cbecs_2018_wide": "C:/somewhere/CBECS wide.csv"},
        "created": "2026-12-07T12:00:00",
    }), encoding="utf-8")
    (tmp_path / "coverage.json").write_text(json.dumps(
        {"ami_regions_compared": list(regions)}), encoding="utf-8")
    # A measure table, so the release page has measures to drop.
    pd.DataFrame({"upgrade": ["4"], "upgrade_name": ["HP RTU"]}).to_csv(
        m / "measures_summary.csv", index=False)
    return tmp_path


def _with_data(tmp_path):
    """An assessment with a row or two in each file the package publishes."""
    assess = _assessment(tmp_path, ["r3_2025", "r1_2026"], regions=("pepco", "epb"))
    m = assess / "metrics"
    man = json.loads((assess / "manifest.json").read_text(encoding="utf-8"))
    man["runs"][0].update(md_table="comstock_amy2018_r1_2026_md_agg_national_parquet",
                          ts_table="comstock_amy2018_r1_2026_ts_by_state", database="buildstock_sdr")
    man.update(fresh_queries=True, truth_data={"cbecs_year": 2018, "cbecs_truth_data_version": "v01",
                                               "ami_truth_data_version": "v01"})
    (assess / "manifest.json").write_text(json.dumps(man), encoding="utf-8")
    (assess / "coverage.json").write_text(json.dumps({
        "ami_regions_compared": ["pepco", "epb"],
        "ami_headline_region": "pepco",
        "ami_headline_region_note": "Headline AMI metrics are for pepco alone, the best-sampled region.",
        "region": "pepco",
        "regions": {k: {"region": k, "compared_types": ["large_office"],
                        "ami_meter_counts": {"large_office": 9}, "comstock_model_counts": {"large_office": 40}}
                    for k in ("pepco", "epb", "seattle")},
        "category_audit": {"x": 1}, "failures_notes": {"r1_2026": "internal"},
    }), encoding="utf-8")
    annual = dict(cbecs_se=1.0, cbecs_rse_pct=5.0, cbecs_ci95_low=18.0, cbecs_ci95_high=22.0,
                  dimension="building_type", comstock_eui=50.0, cbecs_eui=48.0, eui_pct_diff=4.2,
                  within_cbecs_ci95=True)
    pd.DataFrame([
        dict(run="r1_2026", category="All", metric="electricity.total", comstock_value=21.0,
             cbecs_value=20.0, provenance="measured", pct_diff=5.0, **annual),
        dict(run="r1_2026", category="All", metric="sqft", comstock_value=1e9, cbecs_value=1e9,
             provenance="measured", pct_diff=0.0, **annual),
        dict(run="r1_2026", category="All", metric="propane.total", comstock_value=0.5,
             cbecs_value=float("nan"), provenance="measured", pct_diff=float("nan"),
             **{**annual, "cbecs_ci95_low": float("nan"), "cbecs_ci95_high": float("nan")}),
    ]).to_csv(m / "annual_vs_cbecs_by_building_type.csv", index=False)
    # A flat 2026 R1 day against meters that use twice as much before noon: a sixth of the day's
    # electricity is in other hours (16.67%). 2025 R3 has the meters' shape, and its rows carry no
    # meter values, so it is measured against those on 2026 R1's rows.
    meters = [0.002 if h < 12 else 0.001 for h in range(24)]
    for k in ("pepco", "epb"):
        pd.DataFrame([dict(run=run, building_type="large_office", season="Summer", day_type="Weekday",
                           hour=h, comstock_kwh_per_sf=0.001 if run == "r1_2026" else meters[h],
                           eu_fans=0.0002, ami_kwh_per_sf=meters[h] if run == "r1_2026" else float("nan"),
                           ami_sample_uncertainty=0.1, rel_err=-0.09, comstock_annual_kwh_per_sf=10.0,
                           ami_annual_kwh_per_sf=11.0)
                      for run in ("r1_2026", "r3_2025") for h in range(24)]
                     ).to_csv(m / f"ami_profiles_{k}.csv", index=False)
        pd.DataFrame([dict(run="r1_2026", building_type="large_office", hours=1, comstock_kwh_per_sf=0.003,
                           ami_kwh_per_sf=0.0031, ami_unc=0.1)]).to_csv(m / f"ami_ldc_{k}.csv", index=False)
        pd.DataFrame([dict(building_type="large_office", region=k, daytype_shape_rmse_pts=0.5)]
                     ).to_csv(m / f"ami_shape_metrics_{k}.csv", index=False)
    pd.DataFrame([dict(building_type="large_office", region=k, shape_rmse_pts=0.4, overnight_delta_pp=1.0,
                       n_daytypes=6, consistency="systematic") for k in ("pepco", "epb")]
                 ).to_csv(m / "ami_cross_region_agreement.csv", index=False)
    pd.DataFrame([dict(run="r1_2026", btype="All", dimension="none", category="All", metric="lpd",
                       wmean=0.8, p50=0.7, n_models=100, coverage_pct=100.0, p10=0.5, p90=1.1)]
                 ).to_csv(m / "design_params.csv", index=False)
    pd.DataFrame([dict(metric="lpd", name="Lighting power density", group="Loads", unit="W/ft²", kind="mean",
                       note="Normalized by floor area.", coverage_basis="floor area", absent_note="")]
                 ).to_csv(m / "design_params_meta.csv", index=False)
    pd.DataFrame([dict(dataset=d, dimension="building_type", category="LargeOffice", btype="All",
                       metric="electricity", basis="count", p05=1.0, p25=2.0, p50=3.0, p75=4.0, p95=5.0,
                       mean=3.1, n_models=40, thin=False, weighted_total=1000.0, kde="[1,2]", outliers="[9]")
                  for d in ("CBECS 2018", "r1_2026")]).to_csv(m / "eui_quantiles.csv", index=False)
    return assess


def _page(path):
    text = path.read_text(encoding="utf-8")
    payload = dashboard.read_payload(text)
    h1 = re.search(r"<h1>(.*?)</h1>", text).group(1)
    sub = re.search(r'<p class="sub">(.*?)</p>', text).group(1)
    return payload, h1, sub


def _text(path):
    """A file's text as a reader can get it. A page carries its data compressed, so a check
    of a page's words reads its data unpacked as well."""
    text = Path(path).read_text(encoding="utf-8")
    return text + "\n" + dashboard.payload_json(text) if Path(path).suffix == ".html" else text


def test_the_release_under_review_is_drawn_last_whatever_the_driver_order(tmp_path):
    assess = _assessment(tmp_path, ["r1_2026", "r3_2025"])
    payload, _, _ = _page(dashboard.build(assess, tmp_path / "release_dashboard.html", release=True))
    assert payload["displayOrder"] == ["r3_2025", "r1_2026"]
    assert payload["release"] is True


def test_the_release_page_carries_no_measures_and_states_each_ami_region(tmp_path):
    assess = _assessment(tmp_path, ["r3_2025", "r1_2026"])
    payload, _, _ = _page(dashboard.build(assess, tmp_path / "release_dashboard.html", release=True))
    assert payload["measures"] is None
    assert payload["amiRegionInfo"] == {"Pepco (DC, MD)": {"states": ["DC", "MD"], "counties": 2,
                                                          "year": 2019}}
    assert payload["amiRegionsNamed"] is True


def test_the_release_page_names_the_release_and_what_it_is_compared_with(tmp_path):
    assess = _assessment(tmp_path, ["r3_2025", "r1_2026"], regions=("pepco", "epb"))
    _, h1, sub = _page(dashboard.build(assess, tmp_path / "release_dashboard.html", release=True))
    assert h1 == "ComStock 2026 R1: comparison with CBECS 2018 and metered data"
    assert sub.startswith("Annual energy against CBECS 2018; hourly electricity against AMI data "
                          "from 2 regions")
    assert "generated 2026-12-07" in sub


def test_the_standard_page_is_unchanged_but_lists_runs_in_display_order(tmp_path):
    assess = _assessment(tmp_path, ["r3_2025", "r1_2026"])
    payload, h1, sub = _page(dashboard.build(assess, tmp_path / "dashboard.html"))
    assert h1 == "ComStock results dashboard"
    assert sub.startswith("2025 R3 vs 2026 R1 · generated 2026-12-07")
    assert "release" not in payload
    assert payload["measures"] is not None
    assert payload["displayOrder"] == ["r3_2025", "r1_2026"]
    assert "amiShapeMatch" not in payload


def test_a_faded_box_is_explained_with_the_sample_size_the_pipeline_uses(tmp_path):
    """A box on a small sample is drawn faded. The legend key and the note that say why
    take the sample size from the pipeline, and the page has one wording for it."""
    assess = _assessment(tmp_path, ["r3_2025", "r1_2026"])
    for release in (True, False):
        path = dashboard.build(assess, tmp_path / f"page_{release}.html", release=release)
        payload, _, _ = _page(path)
        assert payload["distThinModels"] == distributions.THIN_MODELS
        script = path.read_text(encoding="utf-8")
        assert script.count("Faded box: sample of fewer than ${D.distThinModels} buildings") == 1
        assert script.count("A faded box has a sample of fewer than ${D.distThinModels} buildings") == 1
        # The earlier words for the same thing are gone.
        for old in ("thin cell", "indicative only", "few survey responses"):
            assert old not in script, old


def test_ami_regions_go_by_utility_and_state_or_by_state_alone(tmp_path):
    assess = _with_data(tmp_path)
    text = _text(dashboard.build(assess, tmp_path / "release.html", release=True))
    # Every place the page holds a region, it holds the region's name, never its key.
    assert not RAW_KEYS.search(text), RAW_KEYS.search(text)
    payload, _, _ = _page(tmp_path / "release.html")
    assert list(payload["amiProfiles"]) == ["EPB (TN)", "Pepco (DC, MD)"]
    assert payload["coverage"]["ami_headline_region"] == "Pepco (DC, MD)"
    assert "Pepco (DC, MD) alone" in payload["coverage"]["ami_headline_region_note"]
    # Only the compared regions, and none of the internal quality entries.
    assert set(payload["coverage"]["regions"]) == {"EPB (TN)", "Pepco (DC, MD)"}
    assert "category_audit" not in payload["coverage"] and "failures_notes" not in payload["coverage"]
    assert payload["amiShape"] == {} and payload["failures"] == []
    # A release that may not name the utilities names the states alone, everywhere.
    text = _text(dashboard.build(assess, tmp_path / "states.html", release=True, name_ami_regions=False))
    assert not UTILITY_KEYS.search(text), UTILITY_KEYS.search(text)
    states, _, _ = _page(tmp_path / "states.html")
    assert list(states["amiProfiles"]) == ["District of Columbia and Maryland", "Tennessee"]
    assert states["amiRegionsNamed"] is False


def test_the_ami_shape_difference_is_the_share_of_the_day_in_other_hours():
    def day(run, comstock, meters=None):
        return [dict(run=run, building_type="large_office", season="Summer", day_type="Weekday", hour=h,
                     comstock_kwh_per_sf=comstock[h], ami_kwh_per_sf=meters[h] if meters else float("nan"))
                for h in range(24)]
    meters = [2.0 if h < 12 else 1.0 for h in range(24)]
    rows = day("r1", [1.0] * 24, meters) + day("r3", [3 * v for v in meters])
    out = daily_shape_comparison(pd.DataFrame(rows)).set_index("run")
    # A flat day against meters that use twice as much before noon has a sixth of its electricity in
    # other hours. The meters' shape at any level is 0%, and a run whose rows carry no meter values is
    # measured against the meters on the other run's rows.
    assert out.loc["r1", "shape_difference_pct"] == pytest.approx(100 / 6)
    assert out.loc["r3", "shape_difference_pct"] == pytest.approx(0.0)
    assert out.loc["r1", "panels"] == 1
    # Base load as a share of peak: the flat day's base is its peak; the meters' is half of theirs, at
    # any level.
    assert out.loc["r1", "comstock_base_to_peak_pct"] == pytest.approx(100.0)
    assert out.loc["r3", "comstock_base_to_peak_pct"] == pytest.approx(50.0)
    assert list(out["ami_base_to_peak_pct"]) == pytest.approx([50.0, 50.0])
    # As published: two decimals, and ComStock's share minus the meters' in percentage points.
    published = published_daily_shape(out.reset_index()).set_index("run")
    assert published.loc["r1", "shape_difference_pct"] == 16.67
    assert dict(published["base_to_peak_difference_pp"]) == {"r1": 50.0, "r3": 0.0}
    # A day missing an hour is not compared.
    short = pd.DataFrame([r for r in rows if not (r["run"] == "r3" and r["hour"] == 5)])
    assert list(daily_shape_comparison(short)["run"]) == ["r1"]


def test_the_daily_shape_measures_by_season_and_day_type_average_to_the_all_types_value():
    def day(season, comstock, meters):
        return [dict(run="r1", building_type="large_office", season=season, day_type="Weekday", hour=h,
                     comstock_kwh_per_sf=comstock[h], ami_kwh_per_sf=meters[h]) for h in range(24)]
    meters = [2.0 if h < 12 else 1.0 for h in range(24)]
    # A flat summer day against those meters, and a winter day with the meters' own shape.
    prof = pd.DataFrame(day("Summer", [1.0] * 24, meters) + day("Winter", meters, meters))
    by_day = daily_shape_comparison(prof, by_day_type=True)
    assert list(by_day.columns) == ["run", "building_type", "season", "day_type", "shape_difference_pct",
                                    "comstock_base_to_peak_pct", "ami_base_to_peak_pct"]
    got = by_day.set_index("season")
    assert got.loc["Summer", "shape_difference_pct"] == pytest.approx(100 / 6)
    assert got.loc["Winter", "shape_difference_pct"] == pytest.approx(0.0)
    assert got.loc["Summer", "comstock_base_to_peak_pct"] == pytest.approx(100.0)
    assert got.loc["Winter", "comstock_base_to_peak_pct"] == pytest.approx(50.0)
    # The all-types value is the mean of these rows.
    mean = daily_shape_comparison(prof).iloc[0]
    assert mean["panels"] == 2
    for c in ("shape_difference_pct", "comstock_base_to_peak_pct", "ami_base_to_peak_pct"):
        assert mean[c] == pytest.approx(by_day[c].mean()), c
    # As published, each row carries its own difference in percentage points.
    assert dict(published_daily_shape(by_day).set_index("season")["base_to_peak_difference_pp"]) == {
        "Summer": 50.0, "Winter": 0.0}
    # Nothing to compare gives the same columns, empty.
    none = daily_shape_comparison(prof.assign(ami_kwh_per_sf=float("nan")), by_day_type=True)
    assert none.empty and list(none.columns) == list(by_day.columns)


def test_the_release_page_and_its_csv_give_the_same_daily_shape_values(tmp_path):
    assess = _with_data(tmp_path)
    payload, _, _ = _page(dashboard.build(assess, tmp_path / "release.html", release=True))
    # The cross-region consistency table is not on the release page; this replaces it there.
    assert payload["amiAgreement"] == []
    page = {(r["run"], r["region"]): r["shape_difference_pct"] for r in payload["amiShapeMatch"]}
    assert page == {("r1_2026", "EPB (TN)"): 16.67, ("r1_2026", "Pepco (DC, MD)"): 16.67,
                    ("r3_2025", "EPB (TN)"): 0.0, ("r3_2025", "Pepco (DC, MD)"): 0.0}
    out = release_package.build(assess, tmp_path / "comparison_plots")
    csv = pd.read_csv(out / "data" / "ami_shape_by_region.csv")
    measures = ["shape_difference_pct", "comstock_base_to_peak_pct", "ami_base_to_peak_pct",
                "base_to_peak_difference_pp"]
    assert list(csv.columns) == ["building_type", "region", "release", *measures, "day_types"]
    # By region name, the older release first, as the page draws them.
    assert list(zip(csv["region"], csv["release"])) == [
        ("EPB (TN)", "2025 R3"), ("EPB (TN)", "2026 R1"), ("Pepco (DC, MD)", "2025 R3"), ("Pepco (DC, MD)", "2026 R1")]
    release = {"r1_2026": "2026 R1", "r3_2025": "2025 R3"}
    for col in measures:
        assert dict(zip(zip(csv["release"], csv["region"]), csv[col])) == {
            (release[r["run"]], r["region"]): r[col] for r in payload["amiShapeMatch"]}, col
    # The flat 2026 R1 day's base is its peak; 2025 R3 and the meters use twice as much before noon.
    # The page's second table shows the last of the three: ComStock's share minus the meters'.
    b2p = {r["run"]: tuple(r[c] for c in measures[1:]) for r in payload["amiShapeMatch"]}
    assert b2p == {"r1_2026": (100.0, 50.0, 50.0), "r3_2025": (50.0, 50.0, 0.0)}
    assert set(csv["day_types"]) == {1}
    # A building type's view has the same measures for each season and day type, and they have a
    # file of their own. The fixture has one season and day type, so each row is also the mean.
    by_day = pd.read_csv(out / "data" / "ami_shape_by_region_and_day_type.csv")
    assert list(by_day.columns) == ["building_type", "region", "season", "day_type", "release", *measures]
    assert set(zip(by_day["season"], by_day["day_type"])) == {("Summer", "Weekday")}
    on_page = {(release[r["run"]], r["region"], r["season"], r["day_type"]): tuple(r[c] for c in measures)
               for r in payload["amiShapeByDayType"]}
    assert on_page == {(r["release"], r["region"], r["season"], r["day_type"]): tuple(r[c] for c in measures)
                       for r in by_day.to_dict("records")}
    assert {k[:2]: v for k, v in on_page.items()} == {
        (r["release"], r["region"]): tuple(r[c] for c in measures) for r in csv.to_dict("records")}


def test_every_ami_region_has_a_name_that_is_not_a_whole_state():
    labels = dashboard.ami_region_labels(dashboard.AMI_REGION_DEFS)
    assert labels["pepco"] == "Pepco (DC, MD)"
    assert labels["maine"] == "Portland (ME)"   # Cumberland County, not the state
    assert len(set(labels.values())) == len(labels)
    names = {d["name"] for d in dashboard.AMI_REGION_DEFS.values()}
    assert not names & set(dashboard.STATE_NAMES.values())
    # Listed as a reader reads them, whatever the case.
    assert sorted(["PGE (OR)", "Portland (ME)", "Pepco (DC, MD)"], key=dashboard.label_order) == [
        "Pepco (DC, MD)", "PGE (OR)", "Portland (ME)"]


def test_published_tables_map_to_their_oedi_locations():
    root = "s3://oedi-data-lake/nrel-pds-building-stock/end-use-load-profiles-for-us-building-stock/"
    # The Glue locations of both releases' tables, looked up 2026-12-09.
    assert dashboard.oedi_location("comstock_amy2018_r1_2026_md_agg_national_parquet") == (
        root + "2026/comstock_amy2018_release_1/", "metadata_and_annual_results_aggregates/national/full/parquet/")
    assert dashboard.oedi_location("buildstock_sdr.comstock_amy2018_r3_2025_md_agg_by_state_and_county_parquet") == (
        root + "2025/comstock_amy2018_release_3/",
        "metadata_and_annual_results_aggregates/by_state_and_county/full/parquet/")
    assert dashboard.oedi_location("comstock_amy2018_r3_2025_ts_by_state") == (
        root + "2025/comstock_amy2018_release_3/", "timeseries_individual_buildings/by_state/")
    # A crawled run, or any other table, has none.
    assert dashboard.oedi_location("sdr_2026_r1_combined_md_agg_national_by_state_parquet") is None
    assert dashboard.oedi_location("comstock_amy2018_r1_2026_baseline") is None


def test_the_release_package_publishes_what_the_page_shows_and_documents_it(tmp_path):
    assess = _with_data(tmp_path)
    out = release_package.build(assess, tmp_path / "comparison_plots")
    data = out / "data"
    for name in ("comparison_dashboard.html", "README.md", "data_dictionary.tsv", "provenance.json"):
        assert (out / name).exists(), name
    written = {p.name: pd.read_csv(p) for p in data.glob("*.csv")}
    assert {"annual_vs_cbecs.csv", "ami_hourly_profiles.csv", "ami_shape_by_region.csv",
            "ami_shape_by_region_and_day_type.csv", "design_parameters.csv", "eui_distributions.csv",
            "ami_regions.csv"} <= set(written)

    # Every published column is in the dictionary, and nothing else is.
    dic = pd.read_csv(out / "data_dictionary.tsv", sep="\t")
    for name, df in written.items():
        assert list(dic.loc[dic["field_location"] == f"data/{name}", "field_name"]) == list(df.columns), name

    # What the page leaves out, the files leave out.
    assert "consistency" not in written["ami_shape_by_region.csv"].columns
    assert not {"p10", "p50", "p90"} & set(written["design_parameters.csv"].columns)
    assert not {"kde", "outliers"} & set(written["eui_distributions.csv"].columns)
    assert "rel_err" not in written["ami_hourly_profiles.csv"].columns
    a = written["annual_vs_cbecs.csv"].set_index("metric")
    assert a.loc["propane.total", "cbecs_value_type"] == "ComStock only"
    assert a.loc["electricity.total", "cbecs_value_type"] == "measured"
    assert set(written["ami_hourly_profiles.csv"]["release"]) == {"2026 R1", "2025 R3"}
    assert set(written["ami_hourly_profiles.csv"]["building_type"]) == {"LargeOffice"}

    # Regions by name and state, with the counties that make them up; no region key
    # and no local path anywhere in the folder.
    regions = written["ami_regions.csv"].set_index("region")
    assert list(regions.index) == ["EPB (TN)", "Pepco (DC, MD)"]
    assert regions.loc["Pepco (DC, MD)", "counties"] == "G1100010; G2400330"
    # The time zone of the meters: the ComStock total is summed in EST and moved to it.
    assert regions["utc_offset_hours"].to_dict() == {"EPB (TN)": -5, "Pepco (DC, MD)": -5}
    assert set(written["ami_hourly_profiles.csv"]["region"]) == {"EPB (TN)", "Pepco (DC, MD)"}
    for p in out.rglob("*"):
        if p.is_file():
            text = _text(p)
            assert not RAW_KEYS.search(text), (p.name, RAW_KEYS.search(text))
            for word in ("somewhere", "c:/", "c:\\"):
                assert word not in text.lower(), (p.name, word)

    prov = json.loads((out / "provenance.json").read_text(encoding="utf-8"))
    assert prov["releases"][0]["oedi"]["dataset"].endswith("/2026/comstock_amy2018_release_1/")
    # Enough to run the same queries again: the database, whether they all ran
    # for this assessment, and the versions of the reference data.
    assert prov["releases"][0]["athena_database"] == "buildstock_sdr"
    assert prov["assessment_fresh_queries"] is True
    assert prov["references"]["truth_data"] == {"cbecs_year": 2018, "cbecs_truth_data_version": "v01",
                                                "ami_truth_data_version": "v01"}
    assert prov["references"]["ami"]["regions"] == ["EPB (TN)", "Pepco (DC, MD)"]
    assert prov["references"]["ami"]["regions_named"] is True
    listed = {f["path"]: f["sha256"] for f in prov["files"]}
    for p in [*data.glob("*.csv"), out / "README.md", out / "comparison_dashboard.html"]:
        rel = p.relative_to(out).as_posix()
        assert listed[rel] == hashlib.sha256(p.read_bytes()).hexdigest(), rel
    readme = (out / "README.md").read_text(encoding="utf-8")
    assert all(f"data/{name}" in readme for name in written)
    assert "A region covers 1 to 2 counties, not a whole state" in readme
    # The percentile rule, so that a reader can calculate the same percentiles and
    # knows why some natural gas percentiles are exactly 0.
    assert "Buildings with the same EUI are sorted heaviest first" in readme
    # This assessment has no interval of the CBECS intensities (it was made before they
    # existed): the columns are left out, not published blank, and the README does not name them.
    assert not [c for c in written["annual_vs_cbecs.csv"].columns if c.startswith(("cbecs_eui_", "within_cbecs_eui"))]
    assert "EUI confidence intervals" not in readme
    # Nor a count of the surveyed buildings.
    assert "cbecs_sample_size" not in written["annual_vs_cbecs.csv"].columns
    assert "**Sample size.**" not in readme


EUI_INTERVAL_COLUMNS = ["cbecs_eui_standard_error", "cbecs_eui_rse_pct", "cbecs_eui_ci95_low",
                        "cbecs_eui_ci95_high", "within_cbecs_eui_ci95"]


def _with_eui_intervals(tmp_path):
    """_with_data, with the interval of each CBECS intensity, the tests of each cell and the
    surveyed buildings behind each CBECS value, as the annual leg now writes them."""
    assess = _with_data(tmp_path)
    m = assess / "metrics"
    one = pd.read_csv(m / "annual_vs_cbecs_by_building_type.csv")
    energy = one["metric"] == "electricity.total"
    one["cbecs_eui_se"] = [1.5 if e else float("nan") for e in energy]
    one["cbecs_eui_rse_pct"] = [3.125 if e else float("nan") for e in energy]
    one["cbecs_eui_ci95_low"] = [45.06 if e else float("nan") for e in energy]
    one["cbecs_eui_ci95_high"] = [50.94 if e else float("nan") for e in energy]
    one["within_cbecs_eui_ci95"] = pd.array([True if e else pd.NA for e in energy], dtype="boolean")
    one["cbecs_sample_size"] = pd.array([120 if pd.notna(v) else pd.NA for v in one["cbecs_value"]],
                                        dtype="Int64")
    one.to_csv(m / "annual_vs_cbecs_by_building_type.csv", index=False)
    pd.DataFrame([
        dict(run="r1_2026", building_type="LargeOffice", category="Pacific", metric="electricity.total",
             comstock_value=2.1, cbecs_value=2.0, cbecs_ci95_low=1.5, cbecs_ci95_high=2.5,
             dimension="building_type_x_census_division", comstock_eui=50.0, cbecs_eui=48.0,
             eui_pct_diff=4.2, pct_diff=5.0, cbecs_eui_ci95_low=40.0, cbecs_eui_ci95_high=56.0,
             within_cbecs_ci95=True, within_cbecs_eui_ci95=True, cbecs_sample_size=12),
        dict(run="r1_2026", building_type="LargeOffice", category="Pacific", metric="sqft",
             comstock_value=4e7, cbecs_value=4e7, cbecs_ci95_low=3e7, cbecs_ci95_high=5e7,
             dimension="building_type_x_census_division", pct_diff=0.0,
             within_cbecs_ci95=True, cbecs_sample_size=12),
    ]).to_csv(m / "annual_vs_cbecs_by_building_type_and_census_division.csv", index=False)
    return assess


def test_the_package_publishes_the_interval_of_each_cbecs_intensity(tmp_path):
    out = release_package.build(_with_eui_intervals(tmp_path), tmp_path / "comparison_plots")
    annual = pd.read_csv(out / "data" / "annual_vs_cbecs.csv")
    # After the EUI columns that were there, which keep their names and their order.
    at = list(annual.columns).index("eui_pct_difference")
    assert list(annual.columns[at + 1:]) == [*EUI_INTERVAL_COLUMNS, "cbecs_sample_size"]
    row = annual.set_index("metric")
    assert row.loc["electricity.total", EUI_INTERVAL_COLUMNS].tolist() == [1.5, 3.125, 45.06, 50.94, True]
    assert row.loc["sqft", EUI_INTERVAL_COLUMNS].isna().all()
    # The surveyed buildings: a whole number, and blank where CBECS has no value (propane).
    count = pd.read_csv(out / "data" / "annual_vs_cbecs.csv", dtype=str, keep_default_na=False
                        ).set_index("metric")["cbecs_sample_size"]
    assert count.to_dict() == {"electricity.total": "120", "sqft": "120", "propane.total": ""}

    pair = pd.read_csv(out / "data" / "annual_vs_cbecs_by_building_type_and_breakdown.csv")
    new = ["within_cbecs_ci95", "within_cbecs_eui_ci95", "cbecs_sample_size"]
    # After the columns the file has always had, in that order.
    assert list(pair.columns[-5:]) == ["cbecs_eui_ci95_low", "cbecs_eui_ci95_high", *new]
    pair = pair.set_index("metric")
    assert pair.loc["electricity.total", ["cbecs_eui_ci95_low", "cbecs_eui_ci95_high"]].tolist() == [40.0, 56.0]
    assert pair.loc["sqft", ["cbecs_eui_ci95_low", "cbecs_eui_ci95_high"]].isna().all()
    assert pair.loc["electricity.total", new].tolist() == [True, True, 12]
    # The floor area has a test of its total and no intensity to test.
    assert pair.loc["sqft", "within_cbecs_ci95"] and pd.isna(pair.loc["sqft", "within_cbecs_eui_ci95"])

    # The dictionary has each new column once for each file, with its unit.
    dic = pd.read_csv(out / "data_dictionary.tsv", sep="\t", keep_default_na=False)
    for name in ("annual_vs_cbecs.csv", "annual_vs_cbecs_by_building_type_and_breakdown.csv"):
        described = dic.loc[dic["field_location"] == f"data/{name}", "field_name"]
        assert list(described) == list(pd.read_csv(out / "data" / name).columns), name
        text = dic[dic["field_location"] == f"data/{name}"].set_index("field_name")
        assert text.loc["cbecs_sample_size", "data_type"] == "integer"
        assert "fewer than 20 responding buildings" in text.loc["cbecs_sample_size", "field_description"]
        for test in ("within_cbecs_ci95", "within_cbecs_eui_ci95"):
            assert text.loc[test, "field_description"].endswith("Blank where there is no interval."), (name, test)
            # a test against the sampling error only, never the accuracy of an EIA end use (owner, 12-14)
            assert release_package.SAMPLING_ONLY in text.loc[test, "field_description"], (name, test)
    units = dic[dic["field_location"] == "data/annual_vs_cbecs.csv"].set_index("field_name")["units"]
    assert units[EUI_INTERVAL_COLUMNS].tolist() == ["kBtu/ft2", "%", "kBtu/ft2", "kBtu/ft2", ""]

    readme = (out / "README.md").read_text(encoding="utf-8")
    assert "**EUI confidence intervals.**" in readme and "`within_cbecs_eui_ci95`" in readme
    # How to use the count and the blank tests, in words a program can follow.
    assert "**Sample size.** `cbecs_sample_size` is the number of CBECS buildings" in readme
    assert "are then blank, not False" in readme and "fewer than 20 responding buildings [2]" in readme
    # The page has the interval too: its whiskers on the intensities are the published columns.
    payload, _, _ = _page(out / "comparison_dashboard.html")
    drawn = next(r for r in payload["byDim"]["building_type"] if r["metric"] == "electricity.total")
    assert (drawn["cbecs_eui_ci95_low"], drawn["cbecs_eui_ci95_high"]) == (45.06, 50.94)
    cell = next(r for r in payload["byPair"]["census_division"] if r["metric"] == "electricity.total")
    assert (cell["cbecs_eui_ci95_low"], cell["cbecs_eui_ci95_high"]) == (40.0, 56.0)


def test_the_whiskers_have_a_key_and_show_on_the_intensities(tmp_path):
    """The key of the CBECS whisker is in the legends of the tabs that draw the bars, and the
    page has one wording for it. The intensities are no longer drawn without whiskers."""
    assess = _assessment(tmp_path, ["r3_2025", "r1_2026"])
    for release in (True, False):
        script = dashboard.build(assess, tmp_path / f"page_{release}.html", release=release).read_text(
            encoding="utf-8")
        assert script.count('CI_LABEL="CBECS 95% confidence interval"') == 1
        # In the legend of the Annual tab and in the legend of the Overview's bars.
        assert script.count("${ciKey()}") == 2
        assert script.count("${typeBarsLegend()}") == 2
        # An interval is read for the total or for the intensity that the bars show.
        assert script.count("[ciLow, ciHigh]=cbecsInterval(m, mode, scale);") == 2
        for old in ("whiskers show on totals only", 'if(mode==="total"){ ciLow=', "interval, on totals."):
            assert old not in script, old


def test_the_overview_cards_test_the_total_and_the_intensity(tmp_path):
    """A national card gives the test of the total and the test of the intensity, and the page
    and the README say which interval to use where ComStock has the CBECS floor area by design."""
    assess = _with_eui_intervals(tmp_path)
    m = assess / "metrics"
    one = pd.read_csv(m / "annual_vs_cbecs_by_building_type.csv")
    national = one["category"] == "All"
    # Inside the interval of the total, outside the interval of the intensity.
    one.loc[national & (one["metric"] == "electricity.total"), "within_cbecs_eui_ci95"] = False
    # The floor area of a building type is the CBECS floor area, as the national floor area is.
    office = one[national & (one["metric"] == "sqft")].assign(category="LargeOffice")
    pd.concat([one, office], ignore_index=True).to_csv(m / "annual_vs_cbecs_by_building_type.csv", index=False)

    out = release_package.build(assess, tmp_path / "comparison_plots")
    payload, _, _ = _page(out / "comparison_dashboard.html")
    card = next(r for r in payload["byDim"]["building_type"]
                if r["category"] == "All" and r["metric"] == "electricity.total")
    assert (card["within_cbecs_ci95"], card["within_cbecs_eui_ci95"]) == (True, False)
    area = next(r for r in payload["byDim"]["building_type"] if r["category"] == "All" and r["metric"] == "sqft")
    assert area["within_cbecs_eui_ci95"] is None        # no intensity: the card has the total's test alone

    page = (out / "comparison_dashboard.html").read_text(encoding="utf-8")
    assert 'r.within_cbecs_eui_ci95===true||r.within_cbecs_eui_ci95===false' in page
    assert '${c.euiTested?"total: ":""}${verdict(c.outside,c.tested)}' in page
    assert "${verdict(c.euiOutside,true)}" in page
    assert "totals and ${nEuiOut} of" in page and "To test a difference, use the" in page
    # The floor-area note of the page and of the README names that interval, in the same words.
    test = "Test it with the confidence interval of the intensity"
    assert test in " ".join(page.split())
    readme = " ".join((out / "README.md").read_text(encoding="utf-8").split())
    assert ("therefore a difference in intensity. Test it with the confidence interval of the intensity "
            "(`within_cbecs_eui_ci95`).") in readme

    # An assessment that predates the interval of the intensity: the README does not name a test.
    old = tmp_path / "old"
    old.mkdir()
    before = _with_data(old)
    one = pd.read_csv(before / "metrics" / "annual_vs_cbecs_by_building_type.csv")
    office = one[(one["category"] == "All") & (one["metric"] == "sqft")].assign(category="LargeOffice")
    pd.concat([one, office], ignore_index=True).to_csv(
        before / "metrics" / "annual_vs_cbecs_by_building_type.csv", index=False)
    readme = (release_package.build(before, old / "comparison_plots") / "README.md").read_text(encoding="utf-8")
    assert "By design, ComStock 2026 R1 has the same floor area as CBECS" in readme
    assert test not in readme


def test_the_release_page_says_where_its_code_is(tmp_path, monkeypatch):
    out = _built(tmp_path, monkeypatch)
    payload, _, _ = _page(out / "comparison_dashboard.html")
    assert payload["code"] == {"repository": "https://github.com/NatLabRockies/ComStock",
                               "folder": "postprocessing/comstockpostproc/results_dashboard",
                               "commit": "0123456789abcdef", "uncommitted_changes": False}
    # The same commit as provenance.json, whose `code` entry has the keys it always had.
    prov = json.loads((out / "provenance.json").read_text(encoding="utf-8"))
    assert list(prov["code"]) == ["repository", "commit", "uncommitted_changes", "comstockpostproc_version",
                                  "results_dashboard_version"]
    assert prov["code"]["commit"] == payload["code"]["commit"]
    assert prov["code"]["repository"] == payload["code"]["repository"]
    # The folder that the page names is the folder this code is in.
    here = Path(release_package.__file__).resolve().parent
    assert release_package.CODE_FOLDER.split("/")[-2:] == [here.parent.name, here.name]
    readme = (out / "README.md").read_text(encoding="utf-8")
    assert f"{release_package.REPOSITORY}, in `{release_package.CODE_FOLDER}`" in readme
    # The About tab makes its links from these values. The page loads nothing from another site.
    page = (out / "comparison_dashboard.html").read_text(encoding="utf-8")
    assert "<tr><td>Code</td>" in page and "${repo}/tree/${sha}/${code.folder}" in page
    assert not re.search(r"<(script|img|iframe)[^>]+src=[\"']?https?:", page)
    assert not re.search(r"<link[^>]+href=[\"']?https?:", page) and "@import" not in page
    # A page that is not the release page has no code entry.
    (tmp_path / "standard").mkdir()
    standard, _, _ = _page(dashboard.build(_assessment(tmp_path / "standard", ["r3_2025", "r1_2026"]),
                                           tmp_path / "standard.html"))
    assert "code" not in standard


def test_the_page_carries_its_data_compressed_and_unpacks_them_unchanged(tmp_path):
    """The page carries its data gzip-compressed and base64-encoded, and a short script unpacks
    them in the browser before dashboard.js runs. The 2026 R1 page was 30 MB, and on a slow
    connection it showed only its header for about a minute: readers took it for a broken page.
    The data are the same, and the same assessment gives the same page, byte for byte."""
    assess = _with_data(tmp_path)
    for release in (True, False):
        path = dashboard.build(assess, tmp_path / f"page_{release}.html", release=release)
        text = path.read_text(encoding="utf-8")
        found = re.findall(r'<script id="dashboard-data" type="text/plain" data-encoding="gzip, base64">'
                           r'([A-Za-z0-9+/=]+)</script>', text)
        assert len(found) == 1
        assert "window.__DASHBOARD__ = {" not in text
        # The release page keeps every AMI row whole, for the CSV button of its charts.
        expected = dashboard.build_payload(assess, ami_keep_all=release)
        if release:
            expected = dashboard._release_payload(expected)
        assert dashboard.read_payload(text) == json.loads(json.dumps(expected, allow_nan=False))
        assert len(found[0]) < len(dashboard.payload_json(text)) / 2
        # dashboard.js is in the page as text, and the loader runs it when it has the data.
        assert '<script id="dashboard-app" type="text/plain">' in text
        assert (text.index('id="dashboard-data"') < text.index('id="dashboard-app"')
                < text.index('new DecompressionStream("gzip")'))
        assert 'app.textContent = document.getElementById("dashboard-app").textContent' in text
        again = tmp_path / f"again_{release}"
        again.mkdir()
        assert dashboard.build(assess, again / path.name, release=release).read_bytes() == path.read_bytes()


def test_the_page_says_that_it_is_loading_and_why_it_cannot_open(tmp_path):
    """Until its first tab replaces the message, the page says that its data are loading. A
    browser without JavaScript, or too old to unpack the data, gets a message that says why."""
    assess = _assessment(tmp_path, ["r3_2025", "r1_2026"])
    release = dashboard.build(assess, tmp_path / "release.html", release=True).read_text(encoding="utf-8")
    standard = dashboard.build(assess, tmp_path / "standard.html").read_text(encoding="utf-8")
    loading = '<div id="view"><p class="loading" id="loading" role="status">{}</p></div>'
    assert loading.format("Loading the comparison data…") in release
    assert loading.format("Loading the dashboard data…") in standard
    for text in (release, standard):
        assert "<noscript>" in text and "This page needs JavaScript." in text
        # The loader and the About tab name the browsers the README names.
        words = " ".join(text.split())
        assert f"This page needs a newer web browser: {release_package.BROWSERS}." in words
        assert words.count(release_package.BROWSERS) == 2


def test_the_release_page_saves_itself_and_says_how_to_download_the_data(tmp_path):
    """A reader who opened the page from the OEDI file viewer did not know how to keep it. The
    release page has a link that saves it, and its About tab and the README say how to open the
    page, save it and download the data."""
    out = release_package.build(_with_data(tmp_path), tmp_path / "comparison_plots")
    page = (out / "comparison_dashboard.html").read_text(encoding="utf-8")
    assert ('<a id="download" class="dl" href="comparison_dashboard.html" download="comparison_dashboard.html"'
            in page)
    folder = "s3://oedi-data-lake/" + OEDI_PREFIX
    viewer = "https://data.openei.org/s3_viewer?bucket=oedi-data-lake&prefix=" + OEDI_PREFIX.replace("/", "%2F")
    assert release_package.publish_destination(out) == folder
    # With the two places that say what changed in the release: its README beside the folder,
    # and its release notes at the GitHub tag "2026-1".
    release_readme = ("https://oedi-data-lake.s3.amazonaws.com/" + OEDI_PREFIX.removesuffix("comparison_plots/")
                      + "README.md")
    notes = "https://github.com/NatLabRockies/ComStock/releases/tag/2026-1"
    assert dashboard.read_payload(page)["oediFolder"] == {"s3": folder, "viewer": viewer,
                                                          "readme": release_readme, "release_notes": notes}
    assert "<h2>Download the page and the data</h2>" in page
    # The local folder as a path, so the space before it does not read as a typing error.
    assert "aws s3 cp --no-sign-request --recursive ${esc(s3)} ./${esc(folderName)}/" in page

    readme = (out / "README.md").read_text(encoding="utf-8")
    assert readme.index("## How to open and download") < readme.index("## Files")
    size = (out / "comparison_dashboard.html").stat().st_size
    assert f"It is one file of {size / 1e6:.1f} MB." in readme
    assert f"[OEDI file viewer]({viewer})" in readme
    assert f"aws s3 cp --no-sign-request --recursive {folder} ./comparison_plots/" in readme
    assert "The command has two locations: the folder on OEDI, then `./comparison_plots/`" in readme
    assert f"[release notes]({notes})" in readme and f"[README of the release]({release_readme})" in readme
    assert f"The page needs a recent web browser: {release_package.BROWSERS}." in readme
    # A list, not a table: the table of files stays the only table that lists files.
    section = readme[readme.index("## How to open and download"):readme.index("## Files")]
    assert not [line for line in section.splitlines() if line.lstrip().startswith("|")]

    # The standard page is not published: no link that saves it, and no folder.
    (tmp_path / "standard").mkdir()
    standard = dashboard.build(_assessment(tmp_path / "standard", ["r3_2025", "r1_2026"]), tmp_path / "standard.html")
    text = standard.read_text(encoding="utf-8")
    assert 'id="download"' not in text and "oediFolder" not in dashboard.read_payload(text)


CSV_EXPORT_JS = Path(dashboard.__file__).parent / "resources" / "csv_export.js"
# The published files that a chart of the release page is drawn from: each chart's CSV button saves
# lines of one of them.
CHART_FILES = {"annual_vs_cbecs.csv", "annual_vs_cbecs_by_building_type_and_breakdown.csv", "eui_distributions.csv",
               "eui_histograms.csv", "heating_fuel_shares.csv", "design_parameters.csv", "ami_hourly_profiles.csv",
               "ami_load_duration_curves.csv"}
# Floats that Python (and thus pandas) and JavaScript write differently: "1e-05" and "0.00001",
# "100.0" and "100", "-0.0" and "0", "1e+16" and "10000000000000000".
TRICKY_FLOATS = [8.54211e-06, 1e-05, 0.0001, 1e-07, 0.0, -0.0, 100.0, 4500000000.0, 1000000000000000.0, 1e16,
                 -3.5e-07, 1.5e21, 0.30000000000000004, 123456.7, 5e-324, 1.7976931348623157e308]


def _with_chart_data(tmp_path):
    """_with_data, with rows in the other files that a chart of the release page is drawn from, and
    values that Python and JavaScript write differently."""
    assess = _with_data(tmp_path)
    m = assess / "metrics"
    pd.DataFrame([dict(dataset=d, run=run, btype="All", dimension=dim, category=cat, fuel=fuel, area=area,
                       area_share_pct=share, n=n, cell_n=40, thin=thin)
                  for d, run in (("cbecs", "cbecs_2018"), ("comstock", "r1_2026"), ("comstock", "r3_2025"))
                  for dim, cat, thin in (("none", "National", False),
                                         ("census_division", 'Pacific, "test"', True))
                  for fuel, area, share, n in (("Natural gas", 4500000000.0, 57.9129, 2220),
                                               ("Electricity", 1e16, 8.54211e-06, 0))]
                 ).to_csv(m / "heating_fuel.csv", index=False)
    pd.DataFrame([dict(dataset=d, building_type="LargeOffice", metric="electricity", basis="count", bin_left=left,
                       bin_right=left + 10.0, weighted_share=share, clip_value=300.0, share_above_clip=1e-05)
                  for d in ("CBECS 2018", "r1_2026", "r3_2025")
                  for left, share in ((0.0, -0.0), (10.0, 0.30000000000000004))]
                 ).to_csv(m / "eui_histograms.csv", index=False)
    pd.DataFrame([dict(run=run, building_type="LargeOffice", dimension="building_type_x_vintage", category=cat,
                       metric="electricity.total", comstock_value=v, cbecs_value=1.5e21, pct_diff=-3.5e-07,
                       provenance="measured", n_models=12)
                  for run in ("r1_2026", "r3_2025")
                  for cat, v in (("Before 1946", 1e-07), ("1946 to 1959", 123456.7))]
                 ).to_csv(m / "annual_vs_cbecs_by_building_type_and_vintage.csv", index=False)
    return assess


def _node_csv(page: Path, tmp_path: Path, body: str):
    """Runs the page's CSV export (resources/csv_export.js) in Node on the page's data, as the page
    does: the AMI rows and the packed tables unpacked, then csvExport. body is the body of a function
    of M (the module), D (the data) and ex (the exporter). What it returns comes back as JSON."""
    data = tmp_path / "page_data.json"
    data.write_text(dashboard.payload_json(page.read_text(encoding="utf-8")), encoding="utf-8")
    script = tmp_path / "run_csv_export.js"
    script.write_text(
        "const M = require(process.argv[2]);\n"
        "const D = JSON.parse(require('fs').readFileSync(process.argv[3], 'utf8'));\n"
        "M.unpackAmi(D);\n"
        "const ex = M.csvExport(D, {designParams: M.unpackFrame(D.designParams),\n"
        "  quantiles: M.unpackFrame(D.quantiles), heatingFuel: M.unpackFrame(D.heatingFuel)});\n"
        f"const out = (() => {{ {body} }})();\n"
        "process.stdout.write(JSON.stringify(out));\n", encoding="utf-8")
    done = subprocess.run([shutil.which("node"), str(script), str(CSV_EXPORT_JS), str(data)],
                          capture_output=True, text=True, encoding="utf-8")
    assert done.returncode == 0, done.stderr
    return json.loads(done.stdout)


@pytest.mark.skipif(shutil.which("node") is None, reason="needs Node.js to run the page's script")
def test_the_csv_button_of_a_chart_saves_lines_of_the_published_file(tmp_path):
    """Each chart of the release page has a CSV button. It saves the rows that the chart is drawn
    from as lines of the published file that has them: the same header, order and text, so that a
    reader finds the same numbers in both (2026 R1 review, 12-15). Over all of a file's rows, the
    page's code thus writes the published file again, byte for byte."""
    out = release_package.build(_with_chart_data(tmp_path), tmp_path / "comparison_plots")
    page = out / "comparison_dashboard.html"
    payload, _, _ = _page(page)
    assert set(payload["csvFiles"]) == CHART_FILES
    assert payload["csvFiles"]["ami_hourly_profiles.csv"]["parts"] == ["EPB (TN)", "Pepco (DC, MD)"]
    published = {f: (out / "data" / f).read_bytes().decode("utf-8") for f in CHART_FILES}
    assert _node_csv(page, tmp_path, "return Object.fromEntries(Object.keys(D.csvFiles).map(f => [f, ex.fullText(f)]));"
                     ) == published
    # The values that the two languages write differently are in the files, as Python writes them.
    assert "1e+16" in published["heating_fuel_shares.csv"] and "8.54211e-06" in published["heating_fuel_shares.csv"]
    assert '"Pacific, ""test"""' in published["heating_fuel_shares.csv"]
    assert ",-0.0," in published["eui_histograms.csv"] and "1e-07" in published[
        "annual_vs_cbecs_by_building_type_and_breakdown.csv"]

    # A chart's rows: the header, then each row once, in the order of the file, whatever the order
    # the chart gives them in. A row of another file is left out, and rows of no file give nothing.
    saved = _node_csv(page, tmp_path, """
        const epb = D.amiProfiles["EPB (TN)"], rows = epb.slice().reverse();
        return {epb: ex.text(rows.concat(rows.slice(0, 3))),
                mixed: ex.text([epb[0], D.byDim.building_type[0]]),
                none: ex.text([{run: "r1_2026"}]),
                file: ex.fileOf([D.byDim.building_type[0]])};""")
    lines = published["ami_hourly_profiles.csv"].splitlines()
    epb = [lines[0]] + [x for x in lines[1:] if x.startswith("EPB (TN),")]
    assert len(epb) == 49
    assert saved["epb"] == {"file": "ami_hourly_profiles.csv", "rows": 48, "text": "\n".join(epb) + "\n"}
    assert saved["mixed"] == {"file": "ami_hourly_profiles.csv", "rows": 1, "text": "\n".join(epb[:2]) + "\n"}
    assert saved["none"] is None and saved["file"] == "annual_vs_cbecs.csv"


@pytest.mark.skipif(shutil.which("node") is None, reason="needs Node.js to run the page's script")
def test_the_page_writes_floats_as_python_writes_them(tmp_path):
    """The page writes a float as pandas does, which is Python's repr, and names a saved file by the
    published file and the chart's title."""
    out = release_package.build(_with_data(tmp_path), tmp_path / "comparison_plots")
    pandas_text = pd.DataFrame({"x": TRICKY_FLOATS}).to_csv(index=False, lineterminator="\n").split("\n")[1:-1]
    assert pandas_text == [repr(v) for v in TRICKY_FLOATS]
    got = _node_csv(out / "comparison_dashboard.html", tmp_path, f"""
        return {{floats: {json.dumps(TRICKY_FLOATS)}.map(M.pyFloat),
                 name: M.csvFileName("ami_hourly_profiles.csv",
                   "Large Office — EPB (TN) — Summer Weekday mean hourly electricity, kWh/ft² per hour"),
                 cells: [M.csvValue(null, "float"), M.csvValue(40.0, "int"), M.csvValue(1, "bool"),
                         M.csvValue(0, "bool"), M.csvValue('a "b", c', "str")]}};""")
    assert got["floats"] == pandas_text
    assert got["name"] == ("ami_hourly_profiles - Large Office - EPB (TN) - Summer Weekday mean hourly "
                           "electricity, kWh per ft2 per hour.csv")
    assert got["cells"] == ["", "40", "True", "False", '"a ""b"", c"']


def test_only_the_release_page_has_the_csv_button(tmp_path):
    """The standard page publishes no files, and a release page built without the package's files
    has no button either. The README and the About tab say what the button saves."""
    assess = _with_data(tmp_path)
    for path in (dashboard.build(assess, tmp_path / "standard.html"),
                 dashboard.build(assess, tmp_path / "release.html", release=True)):
        assert "csvFiles" not in _page(path)[0]
    out = release_package.build(assess, tmp_path / "comparison_plots")
    assert "csvFiles" in _page(out / "comparison_dashboard.html")[0]
    assert "Click *CSV* above the figure on the page." in (out / "README.md").read_text(encoding="utf-8")


def test_a_known_issue_goes_with_the_releases_that_have_it():
    """2025 Releases 1 to 3 counted some buildings two or three times. A reader asked why 2025 R3
    has more floor area than CBECS: the page and the README give the reason and its link for
    those releases only."""
    root = "s3://oedi-data-lake/nrel-pds-building-stock/end-use-load-profiles-for-us-building-stock/"
    for n in (1, 2, 3):
        (issue,) = dashboard.known_issues({"dataset": f"{root}2025/comstock_amy2018_release_{n}/"})
        assert issue["topic"] == "floor_area" and "dataset" not in issue
        assert issue["url"].endswith("/2025_releases_1_2_3_building_weights_known_issue.html")
    for dataset in (f"{root}2026/comstock_amy2018_release_1/", f"{root}2024/comstock_amy2018_release_2/"):
        assert dashboard.known_issues({"dataset": dataset}) == []
    assert dashboard.known_issues(None) == [] and dashboard.known_issues({}) == []

    published = [{"label": "2026 R1", "role": "release under review",
                  "oedi": {"dataset": f"{root}2026/comstock_amy2018_release_1/"}},
                 {"label": "2025 R3", "role": "comparison release",
                  "oedi": {"dataset": f"{root}2025/comstock_amy2018_release_3/"}}]
    rows = [("2026 R1", "All", 0.0), ("2026 R1", "Office", 0.1),
            ("2025 R3", "All", 5.4), ("2025 R3", "Office", 4.6), ("2025 R3", "Warehouse", 6.2)]
    annual = pd.DataFrame([dict(release=r, breakdown="building_type", metric="sqft", category=c,
                                pct_difference=p) for r, c, p in rows])
    text = release_package._other_floor_area_text(annual, published, "2026 R1")
    # One sentence: the size, the cause, and the link for the rest.
    assert text == ("The floor area of ComStock 2025 R3 is 5.4% above CBECS nationally because a postprocessing "
                    "error in the 2025 releases counted some buildings two or three times (see the "
                    f"[known issue]({dashboard.KNOWN_ISSUES[0]['url']})).")
    # Nothing to say for a release with the CBECS floor area, or for one with no known issue.
    level = annual.assign(pct_difference=annual["pct_difference"].where(annual["release"] != "2025 R3", 0.2))
    assert release_package._other_floor_area_text(level, published, "2026 R1") == ""
    unknown = [published[0], {**published[1], "oedi": {}}]
    assert "known issue" not in release_package._other_floor_area_text(annual, unknown, "2026 R1")


def test_the_readme_names_the_climate_zones_and_the_types_not_modeled(tmp_path):
    """Readers asked which climate zones the breakdown uses and which building types ComStock
    leaves out. The README and the page say both, say what an end-use difference is for, and say
    that the interval of an end use is the sampling error only (owner, 12-14)."""
    out = release_package.build(_with_data(tmp_path), tmp_path / "comparison_plots")
    readme = " ".join((out / "README.md").read_text(encoding="utf-8").split())
    assert ("**Climate zones** are the ASHRAE/IECC 2006 climate zones of the county that each "
            "ComStock model is simulated in") in readme
    # The zone is the county's, not the weather file's: one weather file can serve counties in two
    # zones (owner, 12-14). The same words in the dictionary and on the About tab.
    dictionary = (out / "data_dictionary.tsv").read_text(encoding="utf-8")
    assert dictionary.count("climate zone of the county that each model is simulated in") == 3
    flat_page = " ".join((out / "comparison_dashboard.html").read_text(encoding="utf-8").split())
    assert "of the county that each ComStock model is simulated in." in flat_page
    for text in (readme, dictionary, flat_page):
        assert "weather file that each" not in text
    assert f"[building types that ComStock does not model]({release_package.NOT_MODELED_TYPES})" in readme
    assert release_package.END_USE_DIFFERENCE in readme and "where to investigate" not in readme
    assert f"{release_package.END_USE_INTERVAL} {release_package.END_USE_DIFFERENCE}" in readme
    page = (out / "comparison_dashboard.html").read_text(encoding="utf-8")
    assert release_package.NOT_MODELED_TYPES in page and "where to\n" not in page
    assert "find where to investigate" not in " ".join(page.split())
    # the same words on the page (dashboard.js END_USE_INTERVAL), in the Annual and About tabs
    assert release_package.END_USE_INTERVAL in " ".join(page.split())
    assert page.count("${END_USE_INTERVAL} ${END_USE_DIFFERENCE}") == 2
    # and in short under each end-use chart (HATCH_NOTE)
    assert ("Their whiskers show only the sampling error of the survey, not how well EIA's models "
            "estimate the end use.") in " ".join(page.split())


# ---------------------------------------------------------------------------
# publishing the package
# ---------------------------------------------------------------------------
OEDI_PREFIX = ("nrel-pds-building-stock/end-use-load-profiles-for-us-building-stock/2026/"
               "comstock_amy2018_release_1/comparison_plots/")


class _FakeS3:
    """S3 for publish(), as model_transfer.S3Store gives it: objects in a dict,
    `public` reads them as an anonymous reader does."""

    def __init__(self, objects=None):
        # (bucket, key) -> {"Body", "ContentType"}, and "ETag" for an object that was uploaded in parts
        self.objects = dict(objects or {})
        self.puts = []
        self.gets = []
        self.public_read = True
        s3 = self

        class Client:
            def put_object(self, Bucket, Key, Body, ContentType, ContentMD5):
                assert base64.b64decode(ContentMD5) == hashlib.md5(Body).digest()
                s3.objects[(Bucket, Key)] = {"Body": Body, "ContentType": ContentType}
                s3.puts.append(Key)

            def head_object(self, Bucket, Key):
                o = s3.objects.get((Bucket, Key))
                if o is None:
                    raise botocore.exceptions.ClientError({"Error": {"Code": "404"}}, "HeadObject")
                return {"ContentLength": len(o["Body"]), "ContentType": o["ContentType"],
                        "ETag": f'"{o.get("ETag") or hashlib.md5(o["Body"]).hexdigest()}"'}

            def get_object(self, Bucket, Key):
                s3.gets.append(Key)
                return {"Body": io.BytesIO(s3.objects[(Bucket, Key)]["Body"])}

        class Public(Client):
            def head_object(self, Bucket, Key):
                if not s3.public_read:
                    raise botocore.exceptions.ClientError({"Error": {"Code": "403"}}, "HeadObject")
                return super().head_object(Bucket, Key)

        self.client, self.public = Client(), Public()

    def identity(self):
        return "account 000000000000, test"

    def list_objects(self, bucket, prefix):
        for (b, k), o in sorted(self.objects.items()):
            if b == bucket and k.startswith(prefix):
                yield k, len(o["Body"]), o.get("ETag") or hashlib.md5(o["Body"]).hexdigest()


def _built(tmp_path, monkeypatch, uncommitted=False):
    """A package built from a known commit, with or without uncommitted changes."""
    monkeypatch.setattr(release_package, "_git_state",
                        lambda: {"commit": "0123456789abcdef", "uncommitted_changes": uncommitted})
    return release_package.build(_with_data(tmp_path), tmp_path / "comparison_plots")


def test_a_publishing_plan_names_the_release_prefix_and_changes_nothing(tmp_path, monkeypatch):
    out = _built(tmp_path, monkeypatch)
    s3 = _FakeS3()
    report = release_package.publish(out, store=s3)
    assert report["destination"] == "s3://oedi-data-lake/" + OEDI_PREFIX
    assert report["problems"] == [] and s3.puts == []
    files = {f["path"]: f for f in report["files"]}
    assert files["comparison_dashboard.html"]["content_type"] == "text/html; charset=utf-8"
    assert files["data/annual_vs_cbecs.csv"]["content_type"] == "text/csv; charset=utf-8"
    assert files["data_dictionary.tsv"]["content_type"] == "text/tab-separated-values; charset=utf-8"
    assert files["provenance.json"]["key"] == OEDI_PREFIX + "provenance.json"
    assert {f["state"] for f in report["files"]} == {"new"}


def test_an_upload_writes_each_file_with_its_type_provenance_last_and_verifies(tmp_path, monkeypatch):
    out = _built(tmp_path, monkeypatch)
    s3 = _FakeS3()
    report = release_package.publish(out, mode="upload", store=s3)
    assert report["problems"] == []
    # An upload that stops part way leaves no provenance.json.
    assert s3.puts[-1] == OEDI_PREFIX + "provenance.json"
    assert len(s3.puts) == len(report["files"]) == len(set(s3.puts))
    page = s3.objects[("oedi-data-lake", OEDI_PREFIX + "comparison_dashboard.html")]
    assert page["ContentType"] == "text/html; charset=utf-8"
    assert page["Body"] == (out / "comparison_dashboard.html").read_bytes()
    assert release_package.publish(out, mode="verify", store=s3)["problems"] == []
    assert {f["state"] for f in release_package.publish(out, store=s3)["files"]} == {"same"}


def test_an_upload_stops_before_writing_when_the_package_is_not_what_was_built(tmp_path, monkeypatch):
    out = _built(tmp_path, monkeypatch)
    readme = out / "README.md"
    readme.write_text(readme.read_text(encoding="utf-8") + "an edit", encoding="utf-8")
    (out / "notes.txt").write_text("a draft", encoding="utf-8")
    problems = release_package.package_problems(out)
    assert any(p.startswith("README.md changed after the build") for p in problems)
    assert any("notes.txt" in p for p in problems)
    s3 = _FakeS3()
    with pytest.raises(RuntimeError, match="nothing uploaded"):
        release_package.publish(out, mode="upload", store=s3)
    assert s3.puts == []


def test_an_upload_stops_on_uncommitted_code_or_files_already_at_the_destination(tmp_path, monkeypatch):
    out = _built(tmp_path, monkeypatch, uncommitted=True)
    s3 = _FakeS3({("oedi-data-lake", OEDI_PREFIX + "old_plot.png"): {"Body": b"png", "ContentType": "image/png"}})
    with pytest.raises(RuntimeError, match="uncommitted changes") as err:
        release_package.publish(out, mode="upload", store=s3)
    assert "old_plot.png" in str(err.value)
    assert s3.puts == []
    # A trial upload to a private prefix may take a package built from changed code.
    report = release_package.publish(out, mode="upload", store=s3, allow_uncommitted=True,
                                     destination="s3://eulp/tmp/package_trial/")
    assert report["problems"] == []
    assert s3.puts and all(k.startswith("tmp/package_trial/") for k in s3.puts)


def test_folder_placeholders_of_the_s3_console_do_not_stop_an_upload(tmp_path, monkeypatch):
    """The S3 console writes an empty object whose key ends in "/" for each folder that is made in it."""
    out = _built(tmp_path, monkeypatch)
    placeholders = [OEDI_PREFIX, OEDI_PREFIX + "data/"]
    s3 = _FakeS3({("oedi-data-lake", k): {"Body": b"", "ContentType": "application/x-directory"}
                  for k in placeholders})
    report = release_package.publish(out, store=s3)
    assert report["problems"] == [] and report["other_objects"] == []
    assert report["folder_placeholders"] == placeholders
    report = release_package.publish(out, mode="upload", store=s3)
    assert report["problems"] == [] and len(s3.puts) == len(report["files"])
    assert all(("oedi-data-lake", k) in s3.objects for k in placeholders)        # nothing is deleted
    # An empty file, and a key that ends in "/" but holds data, are still files beside the package.
    s3.objects[("oedi-data-lake", OEDI_PREFIX + "empty.txt")] = {"Body": b"", "ContentType": "text/plain"}
    s3.objects[("oedi-data-lake", OEDI_PREFIX + "odd/")] = {"Body": b"data", "ContentType": "text/plain"}
    report = release_package.publish(out, store=s3)
    assert report["other_objects"] == [OEDI_PREFIX + "empty.txt", OEDI_PREFIX + "odd/"]
    assert report["folder_placeholders"] == placeholders
    assert len(report["problems"]) == 1 and "holds 2 file(s)" in report["problems"][0]
    with pytest.raises(RuntimeError, match="nothing uploaded"):
        release_package.publish(out, mode="upload", store=s3)


def test_a_file_that_was_uploaded_in_parts_is_read_and_compared(tmp_path, monkeypatch):
    """The S3 console and the AWS CLI write a large file in parts. Its tag is then not the MD5 of its bytes."""
    out = _built(tmp_path, monkeypatch)
    s3 = _FakeS3()
    release_package.publish(out, mode="upload", store=s3)
    assert release_package.publish(out, mode="verify", store=s3)["problems"] == [] and s3.gets == []
    page = s3.objects[("oedi-data-lake", OEDI_PREFIX + "comparison_dashboard.html")]
    readme = s3.objects[("oedi-data-lake", OEDI_PREFIX + "README.md")]
    page["ETag"] = readme["ETag"] = "0123456789abcdef0123456789abcdef-2"
    states = {f["path"]: f["state"] for f in release_package.publish(out, store=s3)["files"]}
    assert set(states.values()) == {"same"}
    assert sorted(s3.gets) == [OEDI_PREFIX + "README.md", OEDI_PREFIX + "comparison_dashboard.html"]
    assert release_package.publish(out, mode="verify", store=s3)["problems"] == []
    # The same number of bytes, but not the same bytes.
    readme["Body"] = readme["Body"][:-1] + (b"?" if readme["Body"][-1:] != b"?" else b"!")
    states = {f["path"]: f["state"] for f in release_package.publish(out, store=s3)["files"]}
    assert states.pop("README.md") == "replaced" and set(states.values()) == {"same"}
    assert (release_package.publish(out, mode="verify", store=s3)["problems"]
            == ["README.md differs from the file in the folder"])


def test_verify_reads_the_published_files_as_a_reader_does(tmp_path, monkeypatch):
    out = _built(tmp_path, monkeypatch)
    s3 = _FakeS3()
    release_package.publish(out, mode="upload", store=s3)
    s3.objects[("oedi-data-lake", OEDI_PREFIX + "comparison_dashboard.html")]["ContentType"] = "binary/octet-stream"
    del s3.objects[("oedi-data-lake", OEDI_PREFIX + "README.md")]
    problems = release_package.publish(out, mode="verify", store=s3)["problems"]
    assert any(p.startswith("comparison_dashboard.html is served as 'binary/octet-stream'") for p in problems)
    assert "README.md is missing" in problems
    s3.public_read = False
    problems = release_package.publish(out, mode="verify", store=s3)["problems"]
    assert any(p.startswith("data_dictionary.tsv cannot be read by anyone") for p in problems)


def test_a_run_that_is_not_a_published_release_needs_a_destination(tmp_path, monkeypatch):
    monkeypatch.setattr(release_package, "_git_state",
                        lambda: {"commit": "0123456789abcdef", "uncommitted_changes": False})
    assess = _with_data(tmp_path)
    man = json.loads((assess / "manifest.json").read_text(encoding="utf-8"))
    man["runs"][0].update(md_table="sdr_2026_r1_combined_md_agg_national_by_state_parquet",
                          ts_table="sdr_2026_r1_combined_timeseries")
    (assess / "manifest.json").write_text(json.dumps(man), encoding="utf-8")
    out = release_package.build(assess, tmp_path / "comparison_plots")
    assert release_package.publish_destination(out) is None
    with pytest.raises(ValueError, match="give `destination`"):
        release_package.publish(out, store=_FakeS3())
