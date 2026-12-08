# ComStock™, Copyright (c) 2025 Alliance for Sustainable Energy, LLC. All rights reserved.
# See top level LICENSE.txt file for license terms.
"""Tests of check_drawn_values.py and of the sample file of the local model test.

No run output is in the repository, so the results files of these tests are made up. Their
column names are the names in postprocessing/comstockpostproc/resources/comstock_column_definitions.csv.
"""
import csv
import gzip
from pathlib import Path

import pytest

import check_drawn_values as chk
import draw_range_values as drv

REPO_DIR = Path(__file__).resolve().parents[2]
LOOKUP_FILE = REPO_DIR / 'resources' / 'options_lookup.tsv'
TEST_SAMPLE = REPO_DIR / 'samples' / 'crop-custom-sample-test.csv'
TEST_YML = REPO_DIR / 'ymls' / 'crop-custom-sample-test.yml'

SAMPLE_ROWS = [
    # Building, building_type, building_area, window_wall_ratio
    ['1', 'strip_mall', '3500', '_1pct'],
    ['2', 'strip_mall', '7500', '0.092'],
    ['3', 'small_hotel', '3001_8000', '26_50pct'],
]
GOOD_RESULTS = [
    # building_id, completed_status, floor area, window-to-wall ratio
    ['1', 'Success', '3500.0', '0.0101'],
    ['2', 'Success', '7500', '0.0895'],
    ['3', 'Success', '5500.0', '0.3795'],
]


def write_sample(path, rows=SAMPLE_ROWS):
    with open(path, 'w', newline='', encoding='utf-8') as f:
        writer = csv.writer(f)
        writer.writerow(['Building', 'building_type', 'building_area', 'window_wall_ratio'])
        writer.writerows(rows)
    return path


def write_results(path, rows=GOOD_RESULTS, header=None):
    opener = gzip.open if str(path).endswith('.gz') else open
    with opener(path, 'wt', newline='', encoding='utf-8') as f:
        writer = csv.writer(f)
        writer.writerow(header or [chk.ID_COLUMN, chk.STATUS_COLUMN, chk.AREA_COLUMN, chk.WWR_COLUMN])
        writer.writerows(rows)
    return path


def problems(tmp_path, results, **kwargs):
    sample = write_sample(tmp_path / 'sample.csv')
    entries = chk.check(sample, write_results(tmp_path / 'results.csv', results), lookup_file=LOOKUP_FILE, **kwargs)
    return {entry['building_id']: entry['problems'] for entry in entries}


def test_good_run(tmp_path):
    assert problems(tmp_path, GOOD_RESULTS) == {1: [], 2: [], 3: []}


def test_results_can_be_gzip(tmp_path, capsys):
    sample = write_sample(tmp_path / 'sample.csv')
    results = write_results(tmp_path / 'results_up00.csv.gz')
    assert chk.main([str(sample), str(results), '--lookup-file', str(LOOKUP_FILE)]) == 0
    assert '3 of 3 models' in capsys.readouterr().out


def test_a_range_name_is_compared_with_its_present_value(tmp_path):
    # Model 3 has the names 3001_8000 and 26_50pct, so the run must give 5,500 ft2 and 0.38.
    results = GOOD_RESULTS[:2] + [['3', 'Success', '6500.0', '0.3795']]
    assert problems(tmp_path, results)[3] == ['building_area result 6500 is not 5500']


def test_wrong_floor_area(tmp_path):
    results = [['1', 'Success', '5500.0', '0.0101']] + GOOD_RESULTS[1:]
    assert problems(tmp_path, results) == {1: ['building_area result 5500 is not 3500'], 2: [], 3: []}


def test_window_wall_ratio_tolerance(tmp_path):
    results = GOOD_RESULTS[:1] + [['2', 'Success', '7500', '0.06']] + GOOD_RESULTS[2:]
    assert problems(tmp_path, results)[2] == ['window_wall_ratio result 0.06 is not 0.092']
    assert problems(tmp_path, results, wwr_tolerance=0.05)[2] == []


def test_failed_model_and_missing_model(tmp_path, capsys):
    results = [['1', 'Fail', '', ''], ['3', 'Success', '5500.0', '0.3795']]
    assert problems(tmp_path, results) == {
        1: ['status Fail', 'no building_area result', 'no window_wall_ratio result'],
        2: ['no result row'],
        3: [],
    }
    assert chk.main([str(tmp_path / 'sample.csv'), str(tmp_path / 'results.csv'), '--lookup-file', str(LOOKUP_FILE)]) == 1
    assert '1 of 3 models' in capsys.readouterr().out


def test_value_with_no_lookup_row(tmp_path):
    sample = write_sample(tmp_path / 'sample.csv', [['1', 'strip_mall', '3501', '_1pct']])
    results = write_results(tmp_path / 'results.csv', [['1', 'Success', '3501', '0.01']])
    assert chk.check(sample, results, lookup_file=LOOKUP_FILE)[0]['problems'] == ['building_area 3501 has no lookup row']


def test_missing_results_column_names_similar_columns(tmp_path):
    sample = write_sample(tmp_path / 'sample.csv')
    header = [chk.ID_COLUMN, chk.STATUS_COLUMN, chk.AREA_COLUMN, 'some_report.wwr_of_model']
    results = write_results(tmp_path / 'results.csv', header=header)
    with pytest.raises(ValueError, match='some_report.wwr_of_model'):
        chk.check(sample, results, lookup_file=LOOKUP_FILE)
    assert chk.check(sample, results, lookup_file=LOOKUP_FILE, wwr_column='some_report.wwr_of_model')[0]['problems'] == []


# ---------------------------------------------------------------------------------------------
# The sample file of the local model test
# ---------------------------------------------------------------------------------------------

def read_test_sample():
    with open(TEST_SAMPLE, newline='', encoding='utf-8') as f:
        return list(csv.DictReader(f))


def test_local_test_sample_has_low_high_and_present_values():
    rows = read_test_sample()
    assert [row['Building'] for row in rows] == [str(i) for i in range(1, 10)]
    assert [row['building_type'] for row in rows] == ['strip_mall'] * 8 + ['small_hotel']
    values = drv.all_values(5)
    areas = [row['building_area'] for row in rows]
    ratios = [row['window_wall_ratio'] for row in rows]
    # The lowest and the highest value of a range, for each of the two inputs.
    assert {values['building_area']['3001_8000'][0], values['building_area']['3001_8000'][-1]} <= set(areas)
    assert {values['window_wall_ratio']['2_10pct'][0], values['window_wall_ratio']['2_10pct'][-1]} <= set(ratios)
    # A fixed option keeps its name, and one model has the present values as numbers.
    assert '_1pct' in ratios
    assert ('5500', '0.18') in zip(areas, ratios)
    # The hotel has the lowest value of its range.
    assert areas[8] == values['building_area']['1001_3000'][0]


def test_local_test_sample_passes_the_check_of_buildstockbatch():
    # buildstockbatch stops if a column is not a parameter of the lookup file, or if a value is not
    # an option of its parameter. A parameter with a * row takes any value.
    options, any_value = {}, set()
    with open(LOOKUP_FILE, newline='', encoding='utf-8') as f:
        for row in csv.reader(f, delimiter='\t', quoting=csv.QUOTE_NONE):
            if len(row) > 1 and row[0] and row[0] != 'Parameter Name':
                options.setdefault(row[0], set()).add(row[1])
                if row[1] == '*':
                    any_value.add(row[0])
    rows = read_test_sample()
    assert [column for column in rows[0] if column != 'Building' and column not in options] == []
    bad = [
        (row['Building'], column, value)
        for row in rows for column, value in row.items()
        if column != 'Building' and column not in any_value and value not in options[column]
    ]
    assert bad == []
    for value in ''.join(''.join(row.values()) for row in rows):
        assert value not in '|&()'


def test_local_test_yml_names_the_sample():
    text = TEST_YML.read_text(encoding='utf-8')
    assert f'sample_file: ../samples/{TEST_SAMPLE.name}' in text
