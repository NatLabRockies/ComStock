# ComStock™, Copyright (c) 2025 Alliance for Sustainable Energy, LLC. All rights reserved.
# See top level LICENSE.txt file for license terms.
"""Tests of the ymls of the CROP test runs on Kestrel (ymls/crop-kestrel-*.yml).

buildstockbatch checks a yml on Kestrel (buildstock_kestrel --validateonly). These tests check, on
a local computer, what links a yml to this repository and to the other two ymls: the image and
the Gemfile, the upgrade options and the lookup file, the measures, and the test sample. They read
the ymls as text, so they need no yaml library.
"""
import csv
import re
from pathlib import Path

import pytest

REPO_DIR = Path(__file__).resolve().parents[2]
YML_DIR = REPO_DIR / 'ymls'
CHECK_YML = 'crop-kestrel-check-9.yml'
STOCK_YML = 'crop-kestrel-smoke-stock-100.yml'
CUSTOM_YML = 'crop-kestrel-smoke-custom-100.yml'
YMLS = [CHECK_YML, STOCK_YML, CUSTOM_YML]
TEST_SAMPLE = REPO_DIR / 'samples' / 'crop-custom-sample-test.csv'
# The two rules of buildstockbatch for an output directory: its schema and hpc.py (Kestrel).
OUTPUT_DIR_RULE = r'^(.*\/)?[a-z][a-z0-9_]*\/?$'
KESTREL_OUTPUT_RULE = r'/(kfs\d/)?(scratch|projects)'
# The folder of the CROP project on Kestrel.
PROJECT_DIR = '/kfs2/projects/crop'
# The settings of the project, from the first CROP test run that worked on Kestrel. Each has one
# value in the three ymls.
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


def test_the_ymls_are_the_three_test_runs():
    assert sorted(path.name for path in YML_DIR.glob('crop-kestrel-*.yml')) == sorted(YMLS)


@pytest.mark.parametrize('key', PROJECT_SETTINGS)
def test_the_three_runs_have_the_same_project_settings(key):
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


@pytest.mark.xfail(reason='The image of the first CROP test run on Kestrel has comstock-typical adca4dea, and '
                          'resources/Gemfile has c444e474ca3c: see "Test runs on Kestrel" in sampling/README.md')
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
    assert value(name, 'output_directory').startswith(PROJECT_DIR + '/runs/tests/')
    assert value(name, 'weather_files_path').startswith(PROJECT_DIR + '/weather/')
    assert value(name, 'sys_image_dir').startswith(PROJECT_DIR + '/')
    # A run sample is in the samples folder of the project; the test sample is in the clone.
    assert value(name, 'sample_file').startswith((PROJECT_DIR + '/samples/', PROJECT_DIR + '/repos/ComStock/samples/'))


def test_each_run_has_its_own_output_directory_name():
    # The name is also the folder of the run under the S3 prefix, which the three ymls share.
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
