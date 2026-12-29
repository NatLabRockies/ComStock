# ComStock™, Copyright (c) 2025 Alliance for Sustainable Energy, LLC. All rights reserved.
# See top level LICENSE.txt file for license terms.
"""Tests of the ymls of the CROP runs on Kestrel (ymls/crop-kestrel-*.yml): the test runs, the pilot, and the
combined test run with its check run.

buildstockbatch checks a yml on Kestrel (buildstock_kestrel --validateonly). These tests check, on
a local computer, what links a yml to this repository and to the other ymls: the image and the
Gemfile, the upgrade options and the lookup file, the measures, the test sample, and the job
settings of the pilot. They read the ymls as text, so they need no yaml library.
"""
import csv
import math
import re
from pathlib import Path

import pytest

REPO_DIR = Path(__file__).resolve().parents[2]
YML_DIR = REPO_DIR / 'ymls'
CHECK_YML = 'crop-kestrel-check-9.yml'
STOCK_YML = 'crop-kestrel-smoke-stock-100.yml'
CUSTOM_YML = 'crop-kestrel-smoke-custom-100.yml'
TEST_YMLS = [CHECK_YML, STOCK_YML, CUSTOM_YML]
# The pilot: the check of its upgrades on the 100 models of the stock smoke run, and its two runs.
PILOT_UPGRADES_YML = 'crop-kestrel-pilot-upgrades-100.yml'
PILOT_STOCK_YML = 'crop-kestrel-pilot-stock-22800.yml'
PILOT_CUSTOM_YML = 'crop-kestrel-pilot-custom-22800.yml'
PILOT_YMLS = [PILOT_UPGRADES_YML, PILOT_STOCK_YML, PILOT_CUSTOM_YML]
# The combined test run: the models of sampling/make_combined_sample.py with the upgrades of the 2025 Release 3 data.
COMBINED_YML = 'crop-kestrel-combined-25056.yml'
# The check before the combined run: its upgrades on a small sample.
COMBINED_CHECK_YML = 'crop-kestrel-combined-check-260.yml'
COMBINED_YMLS = [COMBINED_CHECK_YML, COMBINED_YML]
YMLS = TEST_YMLS + PILOT_YMLS + COMBINED_YMLS
TEST_SAMPLE = REPO_DIR / 'samples' / 'crop-custom-sample-test.csv'
TEST_BUCKET_FILE = REPO_DIR / 'sampling' / 'sample_input_20260919-1409_8634.csv'
# A node of Kestrel has 104 cores. buildstockbatch gives a job the time of
# ceil(simulations of the job / 104) x minutes_per_sim (hpc.py of its public source).
CORES_OF_A_NODE = 104
# Mean minutes of a simulation in the two smoke runs of 2026-12-18 (baseline and 3 upgrades).
SMOKE_MINUTES_PER_SIM = 3.0
# Estimate of the mean minutes of a simulation in the combined run. It is no measurement: the pilot gives the
# small_office models (3.5 minutes with 10 upgrades), and the other building types count 2.5 times.
COMBINED_MINUTES_PER_SIM = 8.5
# The time limit of a job in the standard queue of Kestrel. comstock_hpc_training.md asks for the short or the
# standard queue.
STANDARD_QUEUE_MINUTES = 2 * 24 * 60
# The two rules of buildstockbatch for an output directory: its schema and hpc.py (Kestrel).
OUTPUT_DIR_RULE = r'^(.*\/)?[a-z][a-z0-9_]*\/?$'
KESTREL_OUTPUT_RULE = r'/(kfs\d/)?(scratch|projects)'
# The folder of the CROP project on Kestrel.
PROJECT_DIR = '/kfs2/projects/crop'
# The settings of the project, from the first CROP test run that worked on Kestrel. Each has one
# value in all ymls.
PROJECT_SETTINGS = [
    'schema_version', 'buildstock_directory', 'project_directory', 'weather_files_path', 'sys_image_dir',
    'account', 'os_version', 'os_sha', 'custom_gems', 'max_minutes_per_sim',
    'keep_individual_timeseries', 'region_name', 'bucket', 'prefix',
]


def lines_of(name):
    """The lines of a yml without comments and empty lines."""
    text = (YML_DIR / name).read_text(encoding='utf-8')
    return [line.rstrip() for line in text.splitlines() if line.strip() and not line.lstrip().startswith('#')]


def values(name, key):
    """Each value of a key, at any level: `key: value` or `- key: value`."""
    found = []
    for line in lines_of(name):
        match = re.match(rf'^\s*(?:- )?{re.escape(key)}:\s*(.*)$', line)
        if match:
            found.append(match.group(1).strip().strip("'\""))
    return found


def value(name, key):
    found = values(name, key)
    assert len(found) == 1, f'{name} has {len(found)} lines with {key}'
    return found[0]


def lookup_rows():
    """(parameter, option) -> measure folder, from resources/options_lookup.tsv."""
    rows = {}
    with open(REPO_DIR / 'resources' / 'options_lookup.tsv', newline='', encoding='utf-8') as f:
        for row in csv.reader(f, delimiter='\t', quoting=csv.QUOTE_NONE):
            if len(row) >= 3:
                rows[(row[0], row[1])] = row[2]
    return rows


def upgrade_lines(name):
    """The lines of a yml from `upgrades:` to its end."""
    lines = lines_of(name)
    return lines[lines.index('upgrades:'):]


def test_the_ymls_are_the_test_runs_and_the_pilot_runs():
    assert sorted(path.name for path in YML_DIR.glob('crop-kestrel-*.yml')) == sorted(YMLS)


@pytest.mark.parametrize('key', PROJECT_SETTINGS)
def test_the_runs_have_the_same_project_settings(key):
    assert len({value(name, key) for name in YMLS}) == 1


@pytest.mark.parametrize('name', YMLS)
def test_format_is_that_of_the_first_test_run_on_kestrel(name):
    assert value(name, 'schema_version') == '0.3'
    assert value(name, 'project_directory') == 'national'
    assert values(name, 'type') == ['precomputed', 'commercial_default']  # the sampler and the workflow generator
    assert values(name, 'version') == []  # schema 0.3 has no version of the workflow generator
    assert len(values(name, 'weather_files_path')) + len(values(name, 'weather_files_url')) == 1
    assert value(name, 'account')
    assert int(value(name, 'n_jobs')) >= 1
    assert 0.05 <= float(value(name, 'minutes_per_sim')) <= 480
    assert int(value(name, 'max_minutes_per_sim')) <= 1440
    assert int(value(name, 'time')) >= 1  # of the postprocessing job
    assert int(value(name, 'n_workers')) >= 1


def test_image_is_named_as_build_readme_says():
    # build/README.md: the image file is OpenStudio-<os_version>.<os_sha>-Apptainer.sif, os_sha is
    # the build of OpenStudio, and os_version names the gems. On Kestrel the gems come from the image.
    assert value(CHECK_YML, 'custom_gems') == 'True'
    assert re.fullmatch(r'[0-9a-f]{10}', value(CHECK_YML, 'os_sha'))
    assert re.fullmatch(r'os_\d+_\d+_\d+_ct_[0-9a-f]{8,12}', value(CHECK_YML, 'os_version'))


def test_image_has_the_comstock_typical_commit_of_the_gemfile():
    gemfile = (REPO_DIR / 'resources' / 'Gemfile').read_text(encoding='utf-8')
    refs = re.findall(r"^gem 'comstock-typical'.*ref: '([0-9a-f]{40})'", gemfile, flags=re.MULTILINE)
    assert len(refs) == 1
    image_commit = value(CHECK_YML, 'os_version').rpartition('_ct_')[2]
    assert refs[0].startswith(image_commit)


@pytest.mark.parametrize('name', YMLS)
def test_output_directory_obeys_the_rules_of_buildstockbatch(name):
    output_dir = value(name, 'output_directory')
    assert re.match(OUTPUT_DIR_RULE, output_dir)
    assert re.match(KESTREL_OUTPUT_RULE, output_dir)


@pytest.mark.parametrize('name', YMLS)
def test_paths_are_in_the_project_folder_of_crop(name):
    assert value(name, 'buildstock_directory') == PROJECT_DIR + '/repos/ComStock'
    assert value(name, 'output_directory').startswith(PROJECT_DIR + '/runs/')
    assert value(name, 'weather_files_path').startswith(PROJECT_DIR + '/weather/')
    assert value(name, 'sys_image_dir').startswith(PROJECT_DIR + '/')
    # A run sample is in the samples folder of the project; the test sample is in the clone.
    assert value(name, 'sample_file').startswith((PROJECT_DIR + '/samples/', PROJECT_DIR + '/repos/ComStock/samples/'))


def test_each_run_has_its_own_output_directory_name():
    # The name is also the folder of the run under the S3 prefix, which the ymls share.
    names = [value(name, 'output_directory').rstrip('/').rpartition('/')[2] for name in YMLS]
    assert len(set(names)) == len(YMLS)


@pytest.mark.parametrize('name', YMLS)
def test_reporting_measures_are_in_the_repository(name):
    measures = values(name, 'measure_dir_name')
    assert 'comstock_sensitivity_reports' in measures  # it gives the window-to-wall ratio of the model
    for measure in measures:
        assert (REPO_DIR / 'measures' / measure / 'measure.rb').is_file(), measure


@pytest.mark.parametrize('name', YMLS)
def test_each_upgrade_option_has_a_lookup_row_and_a_measure(name):
    rows = lookup_rows()
    for option in values(name, 'option'):
        parameter, _, option_name = option.partition('|')
        assert (parameter, option_name) in rows, f'{option} has no lookup row'
        measure = rows[(parameter, option_name)]
        assert (REPO_DIR / 'resources' / 'measures' / measure / 'measure.rb').is_file(), measure


def test_check_run_has_the_test_sample_of_the_repository_and_no_upgrade():
    sample_file = value(CHECK_YML, 'sample_file')
    assert sample_file == value(CHECK_YML, 'buildstock_directory') + '/samples/' + TEST_SAMPLE.name
    with open(TEST_SAMPLE, newline='', encoding='utf-8') as f:
        models = sum(1 for _ in csv.DictReader(f))
    assert int(value(CHECK_YML, 'n_buildings_represented')) == models
    assert values(CHECK_YML, 'upgrade_name') == []


def test_smoke_runs_differ_only_in_the_sample_and_the_output_directory():
    stock, custom = lines_of(STOCK_YML), lines_of(CUSTOM_YML)
    assert len(stock) == len(custom)
    different = [(a, b) for a, b in zip(stock, custom) if a != b]
    assert sorted(re.match(r'\s*(\w+):', a).group(1) for a, _ in different) == ['output_directory', 'sample_file']
    assert value(STOCK_YML, 'sample_file').endswith('_stock.csv')
    assert value(CUSTOM_YML, 'sample_file').endswith('_custom.csv')
    for name in (STOCK_YML, CUSTOM_YML):
        assert int(value(name, 'n_buildings_represented')) == 100
        assert 2 <= len(values(name, 'upgrade_name')) <= 3  # Section 5.1 of the CROP plan
        assert len(values(name, 'option')) == len(values(name, 'upgrade_name'))


def test_pilot_runs_differ_only_in_the_sample_and_the_output_directory():
    stock, custom = lines_of(PILOT_STOCK_YML), lines_of(PILOT_CUSTOM_YML)
    assert len(stock) == len(custom)
    different = [(a, b) for a, b in zip(stock, custom) if a != b]
    assert sorted(re.match(r'\s*(\w+):', a).group(1) for a, _ in different) == ['output_directory', 'sample_file']
    assert value(PILOT_STOCK_YML, 'sample_file').endswith('_stock.csv')
    assert value(PILOT_CUSTOM_YML, 'sample_file').endswith('_custom.csv')


def test_pilot_runs_have_24_models_for_each_small_office_segment():
    # Gate G1 of the CROP plan: the pilot has 24 models for each segment of one building type.
    with open(TEST_BUCKET_FILE, newline='', encoding='utf-8') as f:
        segments = sum(1 for row in csv.DictReader(f) if row['building_type'] == 'small_office')
    for name in (PILOT_STOCK_YML, PILOT_CUSTOM_YML):
        assert int(value(name, 'n_buildings_represented')) == 24 * segments == 22800
        assert '_small_office_22800_' in value(name, 'sample_file')


def test_pilot_upgrades_start_with_those_of_the_smoke_runs():
    # Then up01 to up03 of a pilot run compare with the smoke runs.
    smoke, pilot = upgrade_lines(STOCK_YML), upgrade_lines(PILOT_STOCK_YML)
    assert pilot[:len(smoke)] == smoke
    names = values(PILOT_STOCK_YML, 'upgrade_name')
    assert len(names) == len(set(names)) == 10  # the example of Section 5.2 of the CROP plan


def test_the_check_of_the_pilot_upgrades_has_the_models_of_the_stock_smoke_run():
    assert upgrade_lines(PILOT_UPGRADES_YML) == upgrade_lines(PILOT_STOCK_YML)
    assert value(PILOT_UPGRADES_YML, 'sample_file') == value(STOCK_YML, 'sample_file')
    assert int(value(PILOT_UPGRADES_YML, 'n_buildings_represented')) == 100
    for key in ('measure_dir_name', 'reporting_frequency', 'inc_output_variables'):
        assert values(PILOT_UPGRADES_YML, key) == values(PILOT_STOCK_YML, key)


@pytest.mark.parametrize('name', [PILOT_STOCK_YML, PILOT_CUSTOM_YML])
def test_pilot_jobs_have_the_size_of_the_hpc_document_and_enough_time(name):
    simulations = int(value(name, 'n_buildings_represented')) * (1 + len(values(name, 'upgrade_name')))
    assert simulations == 250800
    in_a_job = math.ceil(simulations / int(value(name, 'n_jobs')))
    assert 5000 <= in_a_job <= 6000  # comstock_hpc_training.md
    time_limit = math.ceil(in_a_job / CORES_OF_A_NODE) * float(value(name, 'minutes_per_sim'))
    expected = in_a_job * SMOKE_MINUTES_PER_SIM / CORES_OF_A_NODE
    # A job that reaches its time limit loses its simulations, so the limit is far above the need.
    assert time_limit >= 3 * expected
    assert int(value(name, 'max_minutes_per_sim')) < time_limit


@pytest.mark.parametrize('name, word', [(COMBINED_YML, 'combined'), (COMBINED_CHECK_YML, 'combined_check')])
def test_combined_runs_have_the_model_count_of_their_names(name, word):
    models = int(value(name, 'n_buildings_represented'))
    assert name == f'crop-kestrel-{word.replace("_", "-")}-{models}.yml'
    assert value(name, 'sample_file').endswith(f'/crop_{word}_{models}.csv')
    assert value(name, 'output_directory').endswith(f'/crop_{word}_{models}')


def test_combined_run_starts_with_the_upgrades_of_the_pilot():
    # Then up01 to up10 of the combined run compare with the pilot runs.
    pilot, combined = upgrade_lines(PILOT_CUSTOM_YML), upgrade_lines(COMBINED_YML)
    assert combined[:len(pilot)] == pilot
    names = values(COMBINED_YML, 'upgrade_name')
    # The 65 upgrades of the 2025 Release 3 data without 27 (a load study) and without 35 and 38 to 42 (not ready).
    assert len(names) == len(set(names)) == 58
    # An upgrade with two options of one parameter would apply that measure two times.
    lines = upgrade_lines(COMBINED_YML)
    starts = [index for index, line in enumerate(lines) if 'upgrade_name:' in line] + [len(lines)]
    for start, end in zip(starts, starts[1:]):
        parameters = [line.split('option:')[1].strip().partition('|')[0] for line in lines[start:end] if '- option:' in line]
        assert parameters and len(parameters) == len(set(parameters)), lines[start]


def test_the_check_of_the_combined_run_differs_only_in_the_sample_and_the_job_settings():
    check, combined = lines_of(COMBINED_CHECK_YML), lines_of(COMBINED_YML)
    assert len(check) == len(combined)
    different = [(a, b) for a, b in zip(check, combined) if a != b]
    assert sorted(re.match(r'\s*(\w+):', a).group(1) for a, _ in different) == [
        'n_buildings_represented', 'n_jobs', 'output_directory', 'sample_file']
    assert upgrade_lines(COMBINED_CHECK_YML) == upgrade_lines(COMBINED_YML)
    # The check is small: below 2 % of the simulations of the combined run.
    assert 50 * int(value(COMBINED_CHECK_YML, 'n_buildings_represented')) < int(
        value(COMBINED_YML, 'n_buildings_represented'))


@pytest.mark.parametrize('name', COMBINED_YMLS)
def test_combined_runs_have_only_annual_results(name):
    # The one setting of the workflow that differs from the pilot: no timeseries export.
    for key in ('timeseries_csv_export', 'reporting_frequency', 'inc_output_variables'):
        assert values(name, key) == []
        assert len(values(PILOT_CUSTOM_YML, key)) == 1
    assert values(name, 'measure_dir_name') == values(PILOT_CUSTOM_YML, 'measure_dir_name')


def test_combined_jobs_have_the_size_of_the_hpc_document_and_enough_time():
    simulations = int(value(COMBINED_YML, 'n_buildings_represented')) * (1 + len(values(COMBINED_YML, 'upgrade_name')))
    assert simulations == 1478304
    in_a_job = math.ceil(simulations / int(value(COMBINED_YML, 'n_jobs')))
    assert 5000 <= in_a_job <= 6000  # comstock_hpc_training.md
    time_limit = math.ceil(in_a_job / CORES_OF_A_NODE) * float(value(COMBINED_YML, 'minutes_per_sim'))
    expected = in_a_job * COMBINED_MINUTES_PER_SIM / CORES_OF_A_NODE
    # The need is an estimate, so the limit is further above it than in the pilot.
    assert 4 * expected <= time_limit <= STANDARD_QUEUE_MINUTES
    assert int(value(COMBINED_YML, 'max_minutes_per_sim')) < time_limit


def test_jobs_of_the_check_of_the_combined_run_are_short_and_have_enough_time():
    simulations = int(value(COMBINED_CHECK_YML, 'n_buildings_represented')) * (
        1 + len(values(COMBINED_CHECK_YML, 'upgrade_name')))
    assert simulations == 15340
    in_a_job = math.ceil(simulations / int(value(COMBINED_CHECK_YML, 'n_jobs')))
    time_limit = math.ceil(in_a_job / CORES_OF_A_NODE) * float(value(COMBINED_CHECK_YML, 'minutes_per_sim'))
    expected = in_a_job * COMBINED_MINUTES_PER_SIM / CORES_OF_A_NODE
    assert expected <= 120  # the check gives its answer in about 2 hours
    assert time_limit >= 4 * expected
    # One simulation that needs its limit does not stop a job.
    assert int(value(COMBINED_CHECK_YML, 'max_minutes_per_sim')) < time_limit
