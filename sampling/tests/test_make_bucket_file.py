# ComStock™, Copyright (c) 2025 Alliance for Sustainable Energy, LLC. All rights reserved.
# See top level LICENSE.txt file for license terms.
"""Tests of make_bucket_file.py: the segments it keeps, their count, their order, and its refusals."""
import csv
from pathlib import Path

import pytest

import make_bucket_file as mbf

SAMPLING_DIR = Path(__file__).resolve().parents[1]
TEST_BUCKET_FILE = SAMPLING_DIR / 'sample_input_20260919-1409_8634.csv'
PRODUCTION_BUCKET_FILE = SAMPLING_DIR / 'sample_input_20260919-1409_103608.csv'
HEADER = ['Building', 'sampling_region', 'building_type', 'size_bin', 'heating_fuel', 'hvac_system_type']
SOURCE_ROWS = [
    ['0', '19', 'strip_mall', '0', 'NaturalGas', 'PSZ-AC with gas coil'],
    ['1', '19', 'small_office', '0', 'NaturalGas', 'PSZ-AC with gas coil'],
    ['2', '5', 'small_office', '0', 'Electricity', 'PTHP'],
    ['3', '19', 'retail', '1', 'NaturalGas', 'PSZ-AC with gas coil'],
    ['4', '19', 'small_office', '1', 'NaturalGas', 'PSZ-AC with gas coil'],
]


def write_source(path, rows=SOURCE_ROWS, eol='\r\n'):
    with open(path, 'w', newline='', encoding='utf-8') as f:
        writer = csv.writer(f, lineterminator=eol)
        writer.writerow(HEADER)
        writer.writerows(rows)
    return path


def read_rows(path):
    with open(path, newline='', encoding='utf-8') as f:
        return list(csv.reader(f))


def test_each_segment_of_the_building_type_is_written_n_times(tmp_path):
    source = write_source(tmp_path / 'source.csv')
    output = tmp_path / 'out.csv'
    assert mbf.make_bucket_file(source, output, ['small_office'], 3) == (3, 9)
    rows = read_rows(output)
    assert rows[0] == HEADER
    assert [row[0] for row in rows[1:]] == [str(number) for number in range(9)]  # Building from 0
    # The rows of a segment are adjacent, and the segments keep the order of the source.
    assert [row[1:] for row in rows[1:]] == [SOURCE_ROWS[index][1:] for index in (1, 1, 1, 2, 2, 2, 4, 4, 4)]


def test_more_building_types_and_all_building_types(tmp_path):
    source = write_source(tmp_path / 'source.csv')
    assert mbf.make_bucket_file(source, tmp_path / 'two.csv', ['retail', 'strip_mall'], 2) == (2, 4)
    assert [row[2] for row in read_rows(tmp_path / 'two.csv')[1:]] == ['strip_mall', 'strip_mall', 'retail', 'retail']
    assert mbf.make_bucket_file(source, tmp_path / 'all.csv', None, 1) == (5, 5)
    assert read_rows(tmp_path / 'all.csv') == [HEADER] + SOURCE_ROWS


def test_refusals(tmp_path):
    source = write_source(tmp_path / 'source.csv')
    output = tmp_path / 'out.csv'
    with pytest.raises(ValueError, match='no building type'):
        mbf.make_bucket_file(source, output, ['small_ofice'], 2)
    with pytest.raises(ValueError, match='1 or more'):
        mbf.make_bucket_file(source, output, ['small_office'], 0)
    assert not output.exists()
    # A file with more than one row for a segment is a production file, not a test file.
    twice = write_source(tmp_path / 'twice.csv', SOURCE_ROWS + [['5'] + SOURCE_ROWS[1][1:]])
    with pytest.raises(ValueError, match='more than one row'):
        mbf.make_bucket_file(twice, output, ['small_office'], 2)
    # It does not overwrite a file.
    mbf.make_bucket_file(source, output, ['small_office'], 2)
    with pytest.raises(FileExistsError):
        mbf.make_bucket_file(source, output, ['small_office'], 2)


def test_command_line(tmp_path, capsys):
    source = write_source(tmp_path / 'source.csv')
    output = tmp_path / 'out.csv'
    arguments = [str(source), '--building-type', 'small_office', '--per-segment', '24', '--output', str(output)]
    assert mbf.main(arguments) == 0
    assert '3 segments x 24 = 72 rows' in capsys.readouterr().out
    assert mbf.main(arguments) == 1  # the file exists
    assert 'Error' in capsys.readouterr().err


def test_twelve_for_each_segment_gives_the_production_file_of_comstock(tmp_path):
    # The production bucket definition file is the test file with each segment 12 times.
    output = tmp_path / 'production.csv'
    assert mbf.make_bucket_file(TEST_BUCKET_FILE, output, None, 12) == (8634, 103608)
    assert read_rows(output) == read_rows(PRODUCTION_BUCKET_FILE)


def test_the_pilot_bucket_file_has_24_models_for_each_small_office_segment(tmp_path):
    output = tmp_path / 'pilot.csv'
    assert mbf.make_bucket_file(TEST_BUCKET_FILE, output, ['small_office'], 24) == (950, 22800)
    rows = read_rows(output)[1:]
    assert {row[2] for row in rows} == {'small_office'}
    assert all(rows[index][1:] == rows[index - index % 24][1:] for index in range(len(rows)))
