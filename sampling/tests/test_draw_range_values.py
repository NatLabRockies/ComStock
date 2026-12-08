# ComStock™, Copyright (c) 2025 Alliance for Sustainable Energy, LLC. All rights reserved.
# See top level LICENSE.txt file for license terms.
"""Tests of draw_range_values.py: the values of each range, the lookup rows, and the draw."""
import csv
import hashlib
import json
import re
import zipfile
from fractions import Fraction
from pathlib import Path

import pytest

import draw_range_values as drv
import make_crop_tsv_zip as mk

REPO_DIR = Path(__file__).resolve().parents[2]
LOOKUP_FILE = REPO_DIR / 'resources' / 'options_lookup.tsv'
N_VALUES = (1, 3, 5, 7, 9, 25)
ODD_N_VALUES = N_VALUES
RANGES = [(parameter, option) for parameter, spec in drv.PARAMETERS.items() for option in spec['ranges']]


def present_options(parameter):
    spec = drv.PARAMETERS[parameter]
    return spec['fixed'] + list(spec['ranges'])


def lookup_bytes_without_value_rows(eol):
    """The lookup file of the repository with only the present (named) rows of the two parameters.

    The tests start from this, so they do not depend on which value rows the repository file has.
    """
    kept = []
    for line in LOOKUP_FILE.read_bytes().replace(b'\r\n', b'\n').splitlines(keepends=True):
        fields = line.rstrip(b'\n').split(b'\t')
        parameter = fields[0].decode('ascii')
        if parameter in drv.PARAMETERS and fields[1].decode('ascii') not in present_options(parameter):
            continue
        kept.append(line)
    return b''.join(kept).replace(b'\n', eol)


def rows_of(raw, parameter):
    """(line index, fields) of each row of a parameter in lookup bytes."""
    return [
        (index, line.rstrip(b'\r\n').decode('ascii').split('\t'))
        for index, line in enumerate(raw.splitlines(keepends=True))
        if line.split(b'\t')[0] == parameter.encode('ascii')
    ]


@pytest.fixture
def present_lookup(tmp_path):
    path = tmp_path / 'present_lookup.tsv'
    path.write_bytes(lookup_bytes_without_value_rows(b'\n'))
    return path


@pytest.fixture
def lookup_n5(tmp_path):
    path = tmp_path / 'options_lookup.tsv'
    path.write_bytes(lookup_bytes_without_value_rows(b'\n'))
    drv.add_lookup_rows(path, 5)
    return path


# ---------------------------------------------------------------------------------------------
# The range table
# ---------------------------------------------------------------------------------------------

@pytest.mark.parametrize('parameter', drv.PARAMETERS)
def test_range_table_has_the_options_of_the_lookup_file(present_lookup, parameter):
    assert drv.read_lookup_options(present_lookup, parameter) == present_options(parameter)


@pytest.mark.parametrize('parameter', drv.PARAMETERS)
def test_range_table_has_the_options_of_the_tsv_zip(parameter):
    with zipfile.ZipFile(mk.zip_path(mk.TARGET_VERSION)) as z:
        header = z.read(f'tsvs-{mk.TARGET_VERSION}/{parameter}.tsv').split(b'\n', 1)[0].decode('utf-8').rstrip('\r')
    options = [column[len('Option='):] for column in header.split('\t') if column.startswith('Option=')]
    assert options == present_options(parameter)


def test_number_of_ranges():
    # 16 floor area ranges and 5 WWR ranges have a list, so the lookup file gets 21 x N rows.
    assert len(RANGES) == 21


# ---------------------------------------------------------------------------------------------
# The values of a range
# ---------------------------------------------------------------------------------------------

@pytest.mark.parametrize('n', N_VALUES)
@pytest.mark.parametrize('parameter,option', RANGES)
def test_values_are_in_the_range_and_rise(parameter, option, n):
    low, high = (Fraction(limit) for limit in drv.PARAMETERS[parameter]['ranges'][option])
    values = [Fraction(value) for value in drv.range_values(parameter, option, n)]
    assert len(values) == n
    assert all(low <= value <= high for value in values)
    assert all(a < b for a, b in zip(values, values[1:]))


def test_examples_of_the_handoff():
    assert drv.range_values('building_area', '3001_8000', 5) == ['3500', '4500', '5500', '6500', '7500']
    assert drv.range_values('window_wall_ratio', '26_50pct', 5) == ['0.284', '0.332', '0.38', '0.428', '0.476']
    assert drv.range_values('building_area', 'over_1mil', 5) == ['1020000', '1060000', '1100000', '1140000', '1180000']


@pytest.mark.parametrize('n', ODD_N_VALUES)
@pytest.mark.parametrize('parameter,option', RANGES)
def test_odd_n_keeps_the_present_value(present_lookup, parameter, option, n):
    argument = drv.PARAMETERS[parameter]['argument']
    present = {
        fields[1]: fields[3][len(argument) + 1:]
        for _, fields in rows_of(present_lookup.read_bytes(), parameter)
    }
    assert drv.range_values(parameter, option, n)[(n - 1) // 2] == present[option]


@pytest.mark.parametrize('n', N_VALUES)
def test_text_form(n):
    values = drv.all_values(n)
    for option_values in values['building_area'].values():
        assert all(re.fullmatch(r'[1-9]\d*', value) for value in option_values)
    for option_values in values['window_wall_ratio'].values():
        # A fraction above 0 and below 1, 3 decimals at most, and no trailing zero.
        assert all(re.fullmatch(r'0\.\d{0,2}[1-9]', value) for value in option_values)


def test_format_value():
    assert drv.format_value('building_area', Fraction('5500.5')) == '5500'
    assert drv.format_value('building_area', Fraction('3500.9')) == '3500'
    assert drv.format_value('window_wall_ratio', Fraction('0.380')) == '0.38'
    assert drv.format_value('window_wall_ratio', Fraction(19, 50)) == '0.38'
    assert drv.format_value('window_wall_ratio', Fraction('0.0604')) == '0.06'
    assert drv.format_value('window_wall_ratio', Fraction('0.1236')) == '0.124'


def test_no_two_values_have_the_same_text():
    # 2 to 10 % has 80 steps of 0.001, so 200 values cannot all differ.
    with pytest.raises(ValueError, match='too many'):
        drv.range_values('window_wall_ratio', '2_10pct', 200)
    with pytest.raises(ValueError):
        drv.range_values('building_area', '3001_8000', 0)


# ---------------------------------------------------------------------------------------------
# The lookup rows
# ---------------------------------------------------------------------------------------------

@pytest.mark.parametrize('eol', [b'\n', b'\r\n'], ids=['lf', 'crlf'])
def test_lookup_rows(tmp_path, eol):
    path = tmp_path / 'options_lookup.tsv'
    before = lookup_bytes_without_value_rows(eol)
    path.write_bytes(before)

    added = drv.add_lookup_rows(path, 5)
    assert {parameter: len(values) for parameter, values in added.items()} == {'building_area': 80, 'window_wall_ratio': 25}
    after = path.read_bytes()
    after_lines = after.splitlines(keepends=True)
    assert len(after_lines) == len(before.splitlines()) + 21 * 5

    # The line ending of the file stays.
    assert all(line.endswith(eol) for line in after_lines)
    assert after.count(b'\r') == (len(after_lines) if eol == b'\r\n' else 0)

    new_indexes = set()
    for parameter, spec in drv.PARAMETERS.items():
        rows = rows_of(after, parameter)
        present = present_options(parameter)
        # The present rows come first and the new rows directly after them, from low to high.
        assert [fields[1] for _, fields in rows[:len(present)]] == present
        new_rows = rows[len(present):]
        assert [index for index, _ in rows] == list(range(rows[0][0], rows[0][0] + len(rows)))
        assert [fields[1] for _, fields in new_rows] == [value for option in spec['ranges'] for value in drv.range_values(parameter, option, 5)]
        for index, fields in new_rows:
            # The option name and the measure argument have equal text.
            assert fields == [parameter, fields[1], 'create_custom_building_from_spec', f'{spec["argument"]}={fields[1]}']
            new_indexes.add(index)

    # Without the new rows the file is equal to the file before, byte for byte.
    assert b''.join(line for index, line in enumerate(after_lines) if index not in new_indexes) == before

    # A second run adds nothing and does not change the file.
    assert drv.add_lookup_rows(path, 5) == {'building_area': [], 'window_wall_ratio': []}
    assert path.read_bytes() == after
    assert drv.missing_lookup_rows(path, 5) == {'building_area': [], 'window_wall_ratio': []}


def test_lookup_rows_of_a_second_n_keep_the_first(lookup_n5):
    before = lookup_n5.read_bytes()
    added = drv.add_lookup_rows(lookup_n5, 7)
    # The centre value of each range is in the two lists, so 7 - 1 values of each range are new.
    assert {parameter: len(values) for parameter, values in added.items()} == {'building_area': 96, 'window_wall_ratio': 30}
    after = lookup_n5.read_bytes()
    assert set(before.splitlines()) <= set(after.splitlines())
    assert drv.missing_lookup_rows(lookup_n5, 5) == drv.missing_lookup_rows(lookup_n5, 7) == {'building_area': [], 'window_wall_ratio': []}
    for parameter in drv.PARAMETERS:
        options = drv.read_lookup_options(lookup_n5, parameter)
        present = present_options(parameter)
        assert options[:len(present)] == present
        values = [Fraction(option) for option in options[len(present):]]
        assert values == sorted(values) and len(set(values)) == len(values)


def test_lookup_command(present_lookup):
    assert drv.main(['lookup', '--check', '--lookup-file', str(present_lookup)]) == 1
    assert drv.main(['lookup', '--lookup-file', str(present_lookup)]) == 0
    assert drv.main(['lookup', '--check', '--lookup-file', str(present_lookup)]) == 0


def test_unknown_option_in_the_lookup_file_is_an_error(present_lookup):
    raw = present_lookup.read_bytes()
    present_lookup.write_bytes(raw.replace(b'window_wall_ratio\t_1pct\t', b'window_wall_ratio\tall_glass\t'))
    with pytest.raises(RuntimeError, match='all_glass'):
        drv.add_lookup_rows(present_lookup, 5)


def test_repository_lookup_file_has_the_rows_of_the_default_n():
    # A sample drawn with the default N must run with the lookup file of the same commit.
    assert drv.missing_lookup_rows(LOOKUP_FILE, drv.DEFAULT_N) == {'building_area': [], 'window_wall_ratio': []}
    for parameter in drv.PARAMETERS:
        assert drv.read_lookup_options(LOOKUP_FILE, parameter)[:len(present_options(parameter))] == present_options(parameter)


# ---------------------------------------------------------------------------------------------
# The draw
# ---------------------------------------------------------------------------------------------

HEADER = ['Building', 'building_type', 'building_area', 'note', 'window_wall_ratio', 'year_built', 'tract']
ROWS = 600


def write_sample(path, eol='\n'):
    """A sample file with each option of the two inputs, and fields that need quotes."""
    areas = present_options('building_area')
    ratios = present_options('window_wall_ratio')
    notes = ['plain', 'has, a comma', 'has "quotes"', 'NA', '', '9']
    with open(path, 'w', newline='', encoding='utf-8') as f:
        writer = csv.writer(f, lineterminator=eol)
        writer.writerow(HEADER)
        for i in range(ROWS):
            writer.writerow([
                str(i + 1), 'small_office', areas[i % len(areas)], notes[i % len(notes)],
                ratios[(i // 3) % len(ratios)], 'NA', f'G{i:010d}'
            ])
    return path


def read_rows(path):
    with open(path, newline='', encoding='utf-8') as f:
        return list(csv.reader(f))


@pytest.fixture
def sample(tmp_path):
    return write_sample(tmp_path / 'buildstock_test.csv')


@pytest.mark.parametrize('eol', ['\n', '\r\n'], ids=['lf', 'crlf'])
def test_draw(tmp_path, lookup_n5, eol):
    sample = write_sample(tmp_path / 'buildstock_test.csv', eol)
    before_bytes = sample.read_bytes()
    record = drv.draw(str(sample), seed=11, lookup_file=str(lookup_n5))
    output = tmp_path / 'buildstock_test_crop_n5_seed11.csv'
    assert sample.read_bytes() == before_bytes  # the input does not change
    assert output.read_bytes().count(b'\r\n') == (ROWS + 1 if eol == '\r\n' else 0)
    assert output.read_bytes().count(b'\n') == ROWS + 1

    before, after = read_rows(sample), read_rows(output)
    assert len(after) == len(before) == ROWS + 1
    assert after[0] == before[0] == HEADER
    values = drv.all_values(5)
    for old, new in zip(before[1:], after[1:]):
        for index, column in enumerate(HEADER):
            if column not in drv.PARAMETERS:
                assert new[index] == old[index]
            elif old[index] in drv.PARAMETERS[column]['fixed']:
                assert new[index] == old[index]
            else:
                assert new[index] in values[column][old[index]]

    for parameter in drv.PARAMETERS:
        index = HEADER.index(parameter)
        drawn = {row[index] for row in after[1:]}
        # Each value of the new file has a lookup row.
        assert drawn <= set(drv.read_lookup_options(lookup_n5, parameter))
        # With 600 rows each value of each list has a model.
        assert drawn == set(drv.PARAMETERS[parameter]['fixed']) | {v for option_values in values[parameter].values() for v in option_values}

    # The record file has the settings and the model count of each range before and of each value after.
    record_file = tmp_path / 'buildstock_test_crop_n5_seed11.record.json'
    assert json.loads(record_file.read_text(encoding='utf-8')) == record
    assert (record['seed'], record['n'], record['rows']) == (11, 5, ROWS)
    assert record['input_file'] == 'buildstock_test.csv' and record['output_file'] == output.name
    assert record['input_sha256'] == hashlib.sha256(before_bytes).hexdigest()
    assert record['output_sha256'] == hashlib.sha256(output.read_bytes()).hexdigest()
    for parameter in drv.PARAMETERS:
        index = HEADER.index(parameter)
        counts = record['model_counts'][parameter]
        assert list(counts) == present_options(parameter)
        for option, entry in counts.items():
            assert entry['models'] == sum(1 for row in before[1:] if row[index] == option)
            assert sum(entry['values'].values()) == entry['models']
            for value, count in entry['values'].items():
                assert count == sum(1 for old, new in zip(before[1:], after[1:]) if old[index] == option and new[index] == value)


def test_equal_seed_gives_equal_file(tmp_path, sample, lookup_n5):
    outputs = {}
    for name, seed in (('a', 3), ('b', 3), ('c', 4)):
        outputs[name] = tmp_path / f'{name}.csv'
        drv.draw(str(sample), seed=seed, output_file=str(outputs[name]), lookup_file=str(lookup_n5))
    assert outputs['a'].read_bytes() == outputs['b'].read_bytes()
    assert outputs['a'].read_bytes() != outputs['c'].read_bytes()


def test_draw_command(tmp_path, sample, lookup_n5):
    assert drv.main(['draw', str(sample), '--seed', '5', '--lookup-file', str(lookup_n5)]) == 0
    assert (tmp_path / 'buildstock_test_crop_n5_seed5.csv').is_file()
    assert (tmp_path / 'buildstock_test_crop_n5_seed5.record.json').is_file()


def test_draw_does_not_overwrite(tmp_path, sample, lookup_n5):
    output = tmp_path / 'out.csv'
    output.write_text('keep me')
    with pytest.raises(FileExistsError):
        drv.draw(str(sample), seed=1, output_file=str(output), lookup_file=str(lookup_n5))
    assert output.read_text() == 'keep me'

    output.unlink()
    record_file = tmp_path / 'out.record.json'
    record_file.write_text('keep me')
    with pytest.raises(FileExistsError):
        drv.draw(str(sample), seed=1, output_file=str(output), lookup_file=str(lookup_n5))
    assert record_file.read_text() == 'keep me' and not output.exists()


def test_draw_needs_the_lookup_rows(tmp_path, sample, present_lookup, lookup_n5):
    output = tmp_path / 'out.csv'
    with pytest.raises(RuntimeError, match='lookup --n 5'):
        drv.draw(str(sample), seed=1, output_file=str(output), lookup_file=str(present_lookup))
    # Rows for 5 values are not the rows for 7 values.
    with pytest.raises(RuntimeError, match='lookup --n 7'):
        drv.draw(str(sample), seed=1, n=7, output_file=str(output), lookup_file=str(lookup_n5))
    assert not output.exists()


def test_a_drawn_sample_is_not_drawn_again(tmp_path, sample, lookup_n5):
    first = tmp_path / 'first.csv'
    drv.draw(str(sample), seed=1, output_file=str(first), lookup_file=str(lookup_n5))
    second = tmp_path / 'second.csv'
    with pytest.raises(ValueError, match='already drawn'):
        drv.draw(str(first), seed=1, output_file=str(second), lookup_file=str(lookup_n5))
    assert not second.exists() and not (tmp_path / 'second.record.json').exists()


def test_sample_needs_the_two_columns(tmp_path, lookup_n5):
    sample = tmp_path / 'no_wwr.csv'
    sample.write_text('Building,building_area\n1,3001_8000\n', encoding='utf-8')
    output = tmp_path / 'out.csv'
    with pytest.raises(ValueError, match='window_wall_ratio'):
        drv.draw(str(sample), seed=1, output_file=str(output), lookup_file=str(lookup_n5))
    assert not output.exists()
