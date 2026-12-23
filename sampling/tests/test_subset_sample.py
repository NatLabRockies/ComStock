# ComStock™, Copyright (c) 2025 Alliance for Sustainable Energy, LLC. All rights reserved.
# See top level LICENSE.txt file for license terms.
"""Tests of subset_sample.py: the selection of the models, the copy of the rows, and the lookup check."""
import csv
import hashlib
import json
from pathlib import Path

import pytest

import subset_sample as sub

REPO_DIR = Path(__file__).resolve().parents[2]
HEADER = ['Building', 'building_type', 'hvac_system_type', 'building_area', 'note', 'tract']
# 30 small_office rows (20, 8 and 2 of three HVAC system types) and 10 retail rows, mixed in the file.
HVAC = {'PSZ-AC with gas coil': 20, 'PSZ-HP': 8, 'PTHP': 2}


def sample_rows(area='3001_8000'):
    rows = []
    systems = [name for name, count in HVAC.items() for _ in range(count)]
    for number in range(1, 41):
        if number % 4 == 0:
            rows.append([str(number), 'retail', 'PSZ-HP', area, 'a, "quoted" note', 'G0100010020100'])
        else:
            rows.append([str(number), 'small_office', systems.pop(0), area, 'NA', 'G0100010020100'])
    return rows


def write_sample(path, rows, eol='\n'):
    with open(path, 'w', newline='', encoding='utf-8') as f:
        writer = csv.writer(f, lineterminator=eol)
        writer.writerow(HEADER)
        writer.writerows(rows)
    return path


def read_rows(path):
    with open(path, newline='', encoding='utf-8') as f:
        return list(csv.reader(f))


@pytest.fixture
def lookup(tmp_path):
    lines = ['Parameter Name\tOption Name\tMeasure Dir\tMeasure Arg 1']
    lines += [f'building_type\t{name}\tm\ta=1' for name in ('small_office', 'retail')]
    lines += [f'hvac_system_type\t{name}\tm\ta=1' for name in HVAC]
    lines += [f'building_area\t{name}\tm\ta=1' for name in ('3001_8000', '3500', '7500')]
    lines += ['note\t*', 'tract\t*']
    path = tmp_path / 'options_lookup.tsv'
    path.write_text('\n'.join(lines) + '\n', encoding='utf-8')
    return path


@pytest.fixture
def sample(tmp_path):
    return write_sample(tmp_path / 'sample.csv', sample_rows())


def test_quotas_are_in_proportion_with_a_minimum():
    # In proportion: 7, 3 and 1. The minimum makes 2 of the 1, and the largest value gives the 2 back.
    assert sub.quotas({'a': 20, 'b': 8, 'c': 2}, 10) == {'a': 5, 'b': 3, 'c': 2}
    assert sub.quotas({'a': 20, 'b': 8, 'c': 2}, 10, minimum=1) == {'a': 6, 'b': 3, 'c': 1}
    assert sub.quotas({'a': 20, 'b': 8, 'c': 2}, 30) == {'a': 20, 'b': 8, 'c': 2}


@pytest.mark.parametrize('count', range(6, 31))
def test_quotas_have_the_sum_of_the_count_and_stay_in_the_rows_of_each_value(count):
    sizes = {'a': 20, 'b': 8, 'c': 2}
    quota = sub.quotas(sizes, count)
    assert sum(quota.values()) == count
    assert all(min(2, sizes[name]) <= quota[name] <= sizes[name] for name in sizes)


def test_quotas_take_all_rows_of_a_value_with_fewer_rows_than_the_minimum():
    assert sub.quotas({'a': 20, 'b': 1}, 5) == {'a': 4, 'b': 1}


def test_quotas_refuse_a_count_that_does_not_fit():
    with pytest.raises(ValueError, match='too many'):
        sub.quotas({'a': 3, 'b': 2}, 6)
    with pytest.raises(ValueError, match='need more than'):
        sub.quotas({'a': 20, 'b': 8, 'c': 2}, 5)


def test_subset_has_models_of_each_system_type_at_equal_distances(sample, lookup, tmp_path):
    output = tmp_path / 'part.csv'
    record = sub.subset(str(sample), str(output), 'small_office', 10, lookup_file=str(lookup))
    assert record['models_of_each_value'] == {
        'PSZ-AC with gas coil': {'selected': 5, 'of': 20},
        'PSZ-HP': {'selected': 3, 'of': 8},
        'PTHP': {'selected': 2, 'of': 2},
    }
    assert record['rows'] == 10 and record['rows_of_building_type_in_input'] == 30
    rows = read_rows(output)
    assert rows[0] == HEADER
    numbers = [int(row[0]) for row in rows[1:]]
    assert numbers == sorted(numbers) == record['buildings']
    # The 20 gas coil models are the Building numbers 1 to 26 without the multiples of 4.
    gas = [number for number in range(1, 27) if number % 4]
    assert [n for n in numbers if n in gas] == [gas[0], gas[4], gas[8], gas[12], gas[16]]


def test_subset_copies_the_rows_as_they_are(sample, lookup, tmp_path):
    output = tmp_path / 'part.csv'
    sub.subset(str(sample), str(output), 'retail', 4, stratify='building_area', lookup_file=str(lookup))
    source = {row[0]: row for row in read_rows(sample)}
    rows = read_rows(output)[1:]
    assert len(rows) == 4
    for row in rows:
        assert row == source[row[0]]
        assert row[4] == 'a, "quoted" note'


def test_subset_keeps_the_line_ending(lookup, tmp_path):
    for eol, name in (('\r\n', 'crlf'), ('\n', 'lf')):
        source = write_sample(tmp_path / f'{name}.csv', sample_rows(), eol=eol)
        output = tmp_path / f'{name}_part.csv'
        sub.subset(str(source), str(output), 'small_office', 10, lookup_file=str(lookup))
        raw = output.read_bytes()
        assert raw.count(b'\n') == 11
        assert raw.count(b'\r\n') == (11 if eol == '\r\n' else 0)


def test_two_samples_that_differ_in_other_columns_give_the_same_models(sample, lookup, tmp_path):
    drawn = write_sample(tmp_path / 'drawn.csv', sample_rows(area='3500'))
    first = sub.subset(str(sample), str(tmp_path / 'a.csv'), 'small_office', 12, lookup_file=str(lookup))
    second = sub.subset(str(drawn), str(tmp_path / 'b.csv'), 'small_office', 12, lookup_file=str(lookup))
    assert first['buildings'] == second['buildings']
    assert {row[3] for row in read_rows(tmp_path / 'b.csv')[1:]} == {'3500'}


def test_equal_input_gives_equal_output(sample, lookup, tmp_path):
    for name in ('a.csv', 'b.csv'):
        sub.subset(str(sample), str(tmp_path / name), 'small_office', 10, lookup_file=str(lookup))
    assert (tmp_path / 'a.csv').read_bytes() == (tmp_path / 'b.csv').read_bytes()


def test_record_file_has_the_hashes_of_the_two_files(sample, lookup, tmp_path):
    output = tmp_path / 'part.csv'
    record = sub.subset(str(sample), str(output), 'small_office', 10, lookup_file=str(lookup))
    assert json.loads((tmp_path / 'part.record.json').read_text(encoding='utf-8')) == record
    assert record['input_sha256'] == hashlib.sha256(sample.read_bytes()).hexdigest()
    assert record['output_sha256'] == hashlib.sha256(output.read_bytes()).hexdigest()
    assert record['input_file'] == 'sample.csv' and record['output_file'] == 'part.csv'


def test_subset_does_not_overwrite_a_file(sample, lookup, tmp_path):
    output = tmp_path / 'part.csv'
    sub.subset(str(sample), str(output), 'small_office', 10, lookup_file=str(lookup))
    before = output.read_bytes()
    with pytest.raises(FileExistsError):
        sub.subset(str(sample), str(output), 'small_office', 12, lookup_file=str(lookup))
    assert output.read_bytes() == before
    output.unlink()  # the record file alone also stops the script
    with pytest.raises(FileExistsError):
        sub.subset(str(sample), str(output), 'small_office', 12, lookup_file=str(lookup))
    assert not output.exists()


def test_subset_writes_no_file_if_buildstockbatch_would_refuse_the_rows(lookup, tmp_path):
    source = write_sample(tmp_path / 'sample.csv', sample_rows(area='9999'))
    output = tmp_path / 'part.csv'
    with pytest.raises(ValueError, match='Option 9999 of column building_area'):
        sub.subset(str(source), str(output), 'small_office', 10, lookup_file=str(lookup))
    assert not output.exists() and not (tmp_path / 'part.record.json').exists()


def test_lookup_problems_are_those_of_buildstockbatch(lookup):
    header = ['Building', 'building_type', 'note', 'new_column']
    rows = [['1', 'small_office', 'any text', 'x'], ['2', 'hospital', 'NA', 'x']]
    assert sub.lookup_problems(header, rows, str(lookup)) == [
        'Option hospital of column building_type is not in the lookup file',  # not an option
        'Column new_column is not a parameter of the lookup file',
    ]  # no problem for Building, and none for note, which has a row with the option *
    assert sub.lookup_problems(header[:3], rows[:1], str(lookup)) == []


def test_subset_refuses_a_sample_without_the_building_type_or_a_column(sample, lookup, tmp_path):
    with pytest.raises(ValueError, match='no row with building_type = hospital'):
        sub.subset(str(sample), str(tmp_path / 'a.csv'), 'hospital', 2, lookup_file=str(lookup))
    with pytest.raises(ValueError, match='one column size_bin'):
        sub.subset(str(sample), str(tmp_path / 'a.csv'), 'small_office', 10, stratify='size_bin', lookup_file=str(lookup))
    assert not (tmp_path / 'a.csv').exists()


def test_test_sample_of_the_repository_passes_the_check_of_buildstockbatch():
    rows = read_rows(REPO_DIR / 'samples' / 'crop-custom-sample-test.csv')
    assert len(rows) == 10
    assert sub.lookup_problems(rows[0], rows[1:]) == []
    # A drawn value with no lookup row is a problem.
    area = rows[0].index('building_area')
    rows[1][area] = '3501'
    assert sub.lookup_problems(rows[0], rows[1:]) == ['Option 3501 of column building_area is not in the lookup file']


def test_command_line(sample, lookup, tmp_path, capsys):
    output = tmp_path / 'part.csv'
    code = sub.main([str(sample), '--building-type', 'small_office', '--count', '10', '--output', str(output),
                     '--lookup-file', str(lookup)])
    assert code == 0
    assert len(read_rows(output)) == 11
    printed = capsys.readouterr().out
    assert '10 of 30 small_office rows' in printed
    assert 'PTHP' in printed
