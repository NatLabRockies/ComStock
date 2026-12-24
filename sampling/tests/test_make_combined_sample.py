# ComStock™, Copyright (c) 2025 Alliance for Sustainable Energy, LLC. All rights reserved.
# See top level LICENSE.txt file for license terms.
"""Tests of make_combined_sample.py: the parts, the Building numbers, the steps of the paired models, and the files."""
import csv
import hashlib
import json

import pytest

import make_combined_sample as mcs

INPUTS = list(mcs.PAIRED_INPUTS)
HEADER = ['Building', 'building_type', 'hvac_system_type'] + INPUTS + [mcs.SIZING_COLUMN, 'tract']
SYSTEMS = ['PSZ-AC with gas coil', 'PSZ-HP']
AREAS = ['_1000', '1200', '1600', '2000', '2800']
RATIOS = ['_1pct', '0.06', '0.18', '0.284', '0.38']
STARTS = ['6.0', '8.0', '10.0', '12.0']
DURATIONS = ['8.0', '10.0', '12.0', '14.0']


def sample_row(number, building_type, tract='G0100010020100'):
    """A row with each value of each input, in a fixed pattern."""
    return [str(number), building_type, SYSTEMS[number % 2], AREAS[number % 5], str(1 + number % 3),
            str(1 + number % 2), RATIOS[number % 5], STARTS[number % 4], DURATIONS[(number // 4) % 4],
            STARTS[(number // 2) % 4], DURATIONS[number % 4], mcs.AUTOSIZE, tract]


def pilot_rows(count=40):
    return [sample_row(number, 'small_office') for number in range(1, count + 1)]


def types_rows():
    """12 retail rows, 4 warehouse rows and 4 small_office rows. The pilot has the same Building numbers."""
    return [sample_row(number, 'retail' if number <= 12 else 'warehouse' if number <= 16 else 'small_office',
                       'a, "quoted" tract') for number in range(1, 21)]


def write_sample(path, rows, eol='\n', header=HEADER):
    with open(path, 'w', newline='', encoding='utf-8') as f:
        writer = csv.writer(f, lineterminator=eol)
        writer.writerow(header)
        writer.writerows(rows)
    return path


def read_rows(path):
    with open(path, newline='', encoding='utf-8') as f:
        return list(csv.reader(f))


@pytest.fixture
def lookup(tmp_path):
    lines = ['Parameter Name\tOption Name\tMeasure Dir\tMeasure Arg 1']
    options = {
        'building_type': ['small_office', 'retail', 'warehouse'], 'hvac_system_type': SYSTEMS, 'building_area': AREAS,
        'number_stories': ['1', '2', '3'], 'aspect_ratio': ['1', '2'], 'window_wall_ratio': RATIOS,
        'weekday_start_time': STARTS, 'weekday_duration': DURATIONS, 'weekend_start_time': STARTS,
        'weekend_duration': DURATIONS, mcs.SIZING_COLUMN: [mcs.AUTOSIZE, mcs.HARDSIZE],
    }
    lines += [f'{parameter}\t{option}\tm\ta=1' for parameter, names in options.items() for option in names]
    lines += ['tract\t*']
    path = tmp_path / 'options_lookup.tsv'
    path.write_text('\n'.join(lines) + '\n', encoding='utf-8')
    return path


@pytest.fixture
def samples(tmp_path):
    return (write_sample(tmp_path / 'types.csv', types_rows()), write_sample(tmp_path / 'pilot.csv', pilot_rows()))


SETTINGS = {'building_types': ['retail', 'warehouse'], 'per_type': 6, 'types_copies': 2, 'types_hardsize': 3,
            'types_paired': 2, 'repeat': 20, 'repeat_copies': 4, 'repeat_hardsize': 5, 'repeat_paired': 6}
SOURCES = {'types.csv': types_rows, 'pilot.csv': pilot_rows}


def combined(samples, **changes):
    return mcs.combine(*samples, **{**SETTINGS, **changes})


def source_of(entry):
    return {row[0]: row for row in SOURCES[entry['source_file']]()}[entry['source_building']]


def group_of(part):
    return part.split('_')[0]


def test_number_of_reads_numbers_and_the_two_fixed_options():
    assert mcs.number_of('5500') == 5500
    assert mcs.number_of('0.332') == 0.332
    assert mcs.number_of('_1000') == 1000
    assert mcs.number_of('_1pct') == 0.01
    for text in ('3001_8000', '26_50pct', 'NA', '15_25', 'over_25'):
        assert mcs.number_of(text) is None


def test_column_values_keep_the_text_of_the_sample():
    header = ['Building', 'weekday_start_time']
    rows = [['1', '8.0'], ['2', '8.0'], ['3', '8'], ['4', 'NA'], ['5', '_1pct']]
    assert mcs.column_values(header, rows, 'weekday_start_time') == {8.0: '8.0', 0.01: '_1pct'}


@pytest.mark.parametrize('number, kind, step, direction, expected', [
    (5500, 'ratio', 1.3, 'up', 7500),       # target 7,150
    (5500, 'ratio', 1.3, 'down', 4500),     # target 4,231
    (7500, 'ratio', 1.3, 'up', None),       # no higher value
    (0.38, 'add', 0.1, 'up', 0.476),
    (0.38, 'add', 0.1, 'down', 0.284),
    (0.06, 'add', 0.1, 'down', 0.01),       # the target is below each value: the lowest one
    (0.01, 'add', 0.1, 'down', None),
    (1, 'add', 1, 'up', 2),
    (1, 'add', 1, 'down', None),
])
def test_step_goes_to_the_value_nearest_to_the_target_in_its_direction(number, kind, step, direction, expected):
    numbers = {'ratio': [3500, 4500, 5500, 6500, 7500], 'add': [0.01, 0.06, 0.284, 0.332, 0.38, 0.428, 0.476, 1, 2]}
    if number in (1,):
        numbers = {'add': [1, 2, 3]}
    assert mcs.step_value(number, numbers[kind], kind, step, direction) == expected


def test_step_never_stays_at_the_value_of_the_model():
    # The target of a small step is nearest to the value itself.
    assert mcs.step_value(10.0, [9.0, 10.0, 20.0], 'add', 0.1, 'up') == 20.0


def test_each_part_has_a_block_of_building_numbers():
    assert mcs.PARTS == ['types', 'types_copy', 'types_hardsize', 'types_paired',
                         'repeat', 'repeat_copy', 'repeat_hardsize', 'repeat_paired']
    assert sorted(mcs.OFFSETS) == sorted(mcs.PARTS)
    offsets = sorted(mcs.OFFSETS.values())
    assert all(second - first >= mcs.BLOCK for first, second in zip(offsets, offsets[1:]))
    assert mcs.OFFSETS['repeat'] == 0  # a repeat model keeps its number of the pilot
    assert offsets[-1] + mcs.BLOCK - 1 <= mcs.HIGHEST_BUILDING


def test_parts_have_their_counts_and_their_building_numbers(samples):
    header, rows, entries, summary = combined(samples)
    assert header == HEADER
    assert len(rows) == len(entries) == summary['rows']
    parts = [entry['part'] for entry in entries]
    assert parts == sorted(parts, key=mcs.PARTS.index)  # the order of the file
    counts = summary['rows_of_each_part']
    assert list(counts) == mcs.PARTS and sum(counts.values()) == summary['rows']
    # warehouse has only 4 rows.
    assert (counts['types'], counts['types_copy'], counts['types_hardsize']) == (6 + 4, 2 + 2, 3 + 3)
    assert (counts['repeat'], counts['repeat_copy'], counts['repeat_hardsize']) == (20, 4, 5)
    assert summary['parts']['types']['warehouse'] == {**summary['parts']['types']['warehouse'], 'selected': 4, 'of': 4}
    assert summary['parts']['types']['retail'] == {**summary['parts']['types']['retail'], 'selected': 6, 'of': 12}
    assert [int(row[0]) for row in rows] == [int(entry['Building']) for entry in entries]
    assert len({row[0] for row in rows}) == len(rows)
    for entry in entries:
        offset = mcs.OFFSETS[entry['part']]
        assert offset <= int(entry['Building']) < offset + mcs.BLOCK
        assert entry['building_type'] == source_of(entry)[1]
    for part in ('types_paired', 'repeat_paired'):
        numbers = [int(entry['Building']) for entry in entries if entry['part'] == part]
        assert numbers and numbers == list(range(mcs.OFFSETS[part] + 1, mcs.OFFSETS[part] + 1 + len(numbers)))


def test_building_number_of_a_model_comes_from_its_source_number(samples):
    _, _, entries, _ = combined(samples)
    in_run = {part: {entry['Building'] for entry in entries if entry['part'] == part} for part in mcs.GROUPS}
    for entry in entries:
        part, group = entry['part'], group_of(entry['part'])
        base = str(mcs.OFFSETS[group] + int(entry['source_building']))
        if part in mcs.GROUPS:
            assert (entry['Building'], entry['base_building']) == (base, '')
        else:
            assert entry['base_building'] == base and base in in_run[group]  # the base model is in the run
            if not part.endswith('_paired'):
                assert int(entry['Building']) == mcs.OFFSETS[part] + int(entry['source_building'])


def test_types_group_has_only_the_building_types_asked_for(samples):
    _, rows, entries, summary = combined(samples)
    for row, entry in zip(rows, entries):
        assert (row[1] in ('retail', 'warehouse')) == (group_of(entry['part']) == 'types')
        assert (row[1] == 'small_office') == (group_of(entry['part']) == 'repeat')
    by_type = summary['rows_of_each_building_type']
    assert sorted(by_type) == ['retail', 'small_office', 'warehouse'] and sum(by_type.values()) == summary['rows']
    with pytest.raises(ValueError, match='no row'):
        combined(samples, building_types=['hospital'])


def test_a_model_is_its_source_row_but_for_the_building_number_and_one_column(samples):
    _, rows, entries, _ = combined(samples)
    sizing = HEADER.index(mcs.SIZING_COLUMN)
    for row, entry in zip(rows, entries):
        source = source_of(entry)
        different = [index for index in range(1, len(HEADER)) if row[index] != source[index]]
        if entry['part'] == 'repeat':
            assert row == source
        elif entry['part'].endswith('_hardsize'):
            assert different == [sizing] and row[sizing] == mcs.HARDSIZE and source[sizing] == mcs.AUTOSIZE
            assert (entry['changed_column'], entry['source_value'], entry['value']) == (
                mcs.SIZING_COLUMN, mcs.AUTOSIZE, mcs.HARDSIZE)
        elif entry['part'].endswith('_paired'):
            assert different == [HEADER.index(entry['changed_column'])]
        else:
            assert different == [] and entry['changed_column'] == ''
        assert (row[0] == source[0]) == (entry['part'] == 'repeat')


def test_a_hardsize_model_needs_an_autosize_model(tmp_path, samples):
    rows = pilot_rows()
    for row in rows:
        row[HEADER.index(mcs.SIZING_COLUMN)] = mcs.HARDSIZE
    with pytest.raises(ValueError, match='not autosize'):
        mcs.combine(samples[0], write_sample(tmp_path / 'hardsize_pilot.csv', rows), **SETTINGS)
    header = [column for column in HEADER if column != mcs.SIZING_COLUMN]
    index = HEADER.index(mcs.SIZING_COLUMN)
    files = [write_sample(tmp_path / f'no_sizing_{name}.csv', [row[:index] + row[index + 1:] for row in make()],
                          header=header) for name, make in (('types', types_rows), ('pilot', pilot_rows))]
    with pytest.raises(ValueError, match='no column'):
        mcs.combine(*files, **SETTINGS)
    _, rows, _, summary = mcs.combine(*files, **{**SETTINGS, 'types_hardsize': 0, 'repeat_hardsize': 0})
    assert summary['rows_of_each_part']['repeat_hardsize'] == summary['rows_of_each_part']['types_hardsize'] == 0


def test_a_paired_model_has_another_value_of_its_building_type_in_one_column(samples):
    _, rows, entries, summary = combined(samples)
    for part, bases in (('types_paired', 2 + 2), ('repeat_paired', 6)):
        paired = [(row, entry) for row, entry in zip(rows, entries) if entry['part'] == part]
        of_types = summary['parts'][part].values()
        assert paired and len(paired) == sum(of_type['selected'] for of_type in of_types)
        assert len({entry['source_building'] for _, entry in paired}) == bases
        assert sum(of_type['base_models'] for of_type in of_types) == bases
        for row, entry in paired:
            base = source_of(entry)
            index = HEADER.index(entry['changed_column'])
            assert (entry['source_value'], entry['value']) == (base[index], row[index])
            old, new = mcs.number_of(base[index]), mcs.number_of(row[index])
            assert new > old if entry['direction'] == 'up' else new < old
            same_type = [other for other in SOURCES[entry['source_file']]() if other[1] == base[1]]
            assert row[index] in {other[index] for other in same_type}  # a value of that building type


def test_each_step_is_a_paired_model_or_is_counted_as_left_out(samples):
    _, _, _, summary = combined(samples)
    left_out = 0
    for part in ('types_paired', 'repeat_paired'):
        for paired in summary['parts'][part].values():
            assert sum(paired['models_of_each_step'].values()) == paired['selected']
            steps = paired['base_models'] * len(mcs.PAIRED_INPUTS) * len(mcs.DIRECTIONS)
            assert paired['selected'] + sum(paired['steps_left_out'].values()) == steps
            left_out += sum(paired['steps_left_out'].values())
    assert summary['steps_left_out'] == left_out
    reasons = summary['parts']['repeat_paired']['small_office']['steps_left_out']
    assert any('no value in this direction' in reason for reason in reasons)


def test_a_day_of_a_paired_model_has_24_hours_at_most(samples):
    # 12.0 + 14.0 is more than 24: the pattern of the rows gives such steps.
    _, rows, entries, summary = combined(samples, repeat=40, repeat_paired=40)
    assert any('24 h' in reason for reason in summary['parts']['repeat_paired']['small_office']['steps_left_out'])
    changed = 0
    for row, entry in zip(rows, entries):
        if entry['changed_column'] in mcs.DAY_PAIRS:
            changed += 1
            other = mcs.DAY_PAIRS[entry['changed_column']]
            assert float(row[HEADER.index(entry['changed_column'])]) + float(row[HEADER.index(other)]) <= 24
    assert changed


def test_a_value_that_is_no_number_gives_no_paired_model(tmp_path, samples):
    rows = pilot_rows()
    for row in rows:
        row[HEADER.index('building_area')] = '1001_3000'  # a range name, as in a stock sample
    pilot = write_sample(tmp_path / 'stock_pilot.csv', rows)
    _, _, entries, summary = mcs.combine(samples[0], pilot, **SETTINGS)
    assert not [entry for entry in entries
                if entry['part'] == 'repeat_paired' and entry['changed_column'] == 'building_area']
    left_out = summary['parts']['repeat_paired']['small_office']['steps_left_out']
    assert left_out['building_area up: the value of the model is no number'] == 6


def test_the_copies_and_the_base_models_are_repeat_models(samples):
    for name in ('repeat_copies', 'repeat_hardsize', 'repeat_paired'):
        with pytest.raises(ValueError, match='larger --repeat'):
            combined(samples, repeat=3, **{name: 4})
    with pytest.raises(ValueError, match='fewer than 41'):
        combined(samples, repeat=41)


def test_a_count_above_the_models_of_a_building_type_gives_each_model(samples):
    _, _, _, summary = combined(samples, per_type=None, types_copies=100, types_hardsize=100, types_paired=100)
    for part in ('types', 'types_copy', 'types_hardsize'):
        assert {name: of_type['selected'] for name, of_type in summary['parts'][part].items()} == {
            'retail': 12, 'warehouse': 4}
    assert summary['parts']['types_paired']['warehouse']['base_models'] == 4


def test_a_count_below_the_number_of_hvac_system_types_is_possible(samples):
    _, _, _, summary = combined(samples, types_copies=1, types_hardsize=0, types_paired=1, repeat_copies=1,
                                repeat_hardsize=0, repeat_paired=0)
    counts = summary['rows_of_each_part']
    assert (counts['types_copy'], counts['types_hardsize'], counts['repeat_copy'], counts['repeat_hardsize'],
            counts['repeat_paired']) == (2, 0, 1, 0, 0)
    assert summary['parts']['types_paired']['retail']['base_models'] == 1


def test_samples_must_have_the_same_columns_and_building_numbers_of_a_block(tmp_path, samples):
    other = tmp_path / 'other.csv'
    with open(other, 'w', newline='', encoding='utf-8') as f:
        csv.writer(f).writerows([HEADER[:-1]] + [row[:-1] for row in pilot_rows()])
    with pytest.raises(ValueError, match='same columns'):
        mcs.combine(samples[0], other, **SETTINGS)
    rows = pilot_rows()
    rows[0][0] = str(mcs.BLOCK)
    with pytest.raises(ValueError, match='Building number'):
        mcs.combine(samples[0], write_sample(tmp_path / 'high.csv', rows), **SETTINGS)


@pytest.mark.parametrize('eol', ['\n', '\r\n'])
def test_files_of_a_run_of_the_script(tmp_path, lookup, eol):
    types = write_sample(tmp_path / 'types.csv', types_rows(), eol)
    pilot = write_sample(tmp_path / 'pilot.csv', pilot_rows(), eol)
    output = tmp_path / 'combined.csv'
    record = mcs.make_combined_sample(types, pilot, output, lookup_file=lookup, **SETTINGS)
    header, rows, entries, summary = mcs.combine(types, pilot, **SETTINGS)
    assert read_rows(output) == [header] + rows
    parts = read_rows(tmp_path / 'combined.parts.csv')
    assert parts[0] == mcs.PARTS_HEADER
    assert parts[1:] == [[entry[column] for column in mcs.PARTS_HEADER] for entry in entries]
    assert output.read_bytes().count(b'\r\n') == (len(rows) + 1 if eol == '\r\n' else 0)
    assert json.loads((tmp_path / 'combined.record.json').read_text(encoding='utf-8')) == record
    assert record['rows'] == summary['rows'] == len(rows)
    assert record['output_sha256'] == hashlib.sha256(output.read_bytes()).hexdigest()
    assert record['parts_sha256'] == hashlib.sha256((tmp_path / 'combined.parts.csv').read_bytes()).hexdigest()
    assert record['pilot_sample_sha256'] == hashlib.sha256(pilot.read_bytes()).hexdigest()
    assert sorted(record['building_numbers']) == sorted(mcs.PARTS)
    with pytest.raises(FileExistsError):
        mcs.make_combined_sample(types, pilot, output, lookup_file=lookup, **SETTINGS)


def test_no_file_for_rows_that_buildstockbatch_will_not_accept(tmp_path, samples, lookup):
    lookup.write_text(lookup.read_text(encoding='utf-8').replace(f'{mcs.SIZING_COLUMN}\t{mcs.HARDSIZE}\tm\ta=1\n', ''),
                      encoding='utf-8')
    output = tmp_path / 'combined.csv'
    with pytest.raises(ValueError, match=f'Option {mcs.HARDSIZE} of column {mcs.SIZING_COLUMN}'):
        mcs.make_combined_sample(*samples, output, lookup_file=lookup, **SETTINGS)
    assert not output.exists() and not (tmp_path / 'combined.parts.csv').exists()


def test_count_only_writes_no_file(tmp_path, samples, capsys):
    before = sorted(path.name for path in tmp_path.iterdir())
    files = ['--types-sample', str(samples[0]), '--pilot-sample', str(samples[1])]
    sizes = ['--building-types', 'retail', 'warehouse', '--per-type', 'all', '--types-copies', '2',
             '--types-hardsize', '3', '--types-paired', '0', '--repeat', '20', '--repeat-copies', '4',
             '--repeat-hardsize', '5', '--repeat-paired', '0']
    assert mcs.main(files + ['--count-only'] + sizes) == 0
    assert sorted(path.name for path in tmp_path.iterdir()) == before
    # 12 + 4 models of the two types with 4 copies and 6 hardsize models, and 20 + 4 + 5 pilot models.
    assert capsys.readouterr().out.startswith('55 models\n')
    with pytest.raises(SystemExit):
        mcs.main(files)  # no --output and no --count-only


def test_default_sizes_are_those_of_the_combined_run():
    assert len(mcs.DEFAULT_BUILDING_TYPES) == len(set(mcs.DEFAULT_BUILDING_TYPES)) == 9
    assert mcs.PILOT_BUILDING_TYPE not in mcs.DEFAULT_BUILDING_TYPES
    args = mcs.parse_arguments(['--types-sample', 'a.csv', '--pilot-sample', 'b.csv', '--count-only'])
    assert args.per_type is None and args.building_types == mcs.DEFAULT_BUILDING_TYPES
    assert (args.types_copies, args.types_hardsize, args.types_paired) == (50, 50, 10)
    assert (args.repeat, args.repeat_copies, args.repeat_hardsize, args.repeat_paired) == (2850, 300, 600, 200)
