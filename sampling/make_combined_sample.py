# ComStock™, Copyright (c) 2025 Alliance for Sustainable Energy, LLC. All rights reserved.
# See top level LICENSE.txt file for license terms.
"""Make the sample file of the combined CROP test run: several parts in one file, for one run.

One buildstockbatch run has one sample file and one upgrade list. This script puts the models of
several test runs into one sample file, so one submission on Kestrel gives them all. The models
are in two groups, and each group has four parts:

    types            Models of other building types, from a custom sample with these building
                     types (drawn values of the floor area and the window-to-wall ratio).
    repeat           Models of the custom pilot sample (small_office) with no change and with their
                     Building number. Their results compare with the pilot run: the same model in
                     a second run.
    <group>_copy     Some models of the group a second time, with a new Building number: the same
                     model two times in one run.
    <group>_hardsize Some models of the group with baseline_hvac_sizing = hardsize: the sizing mode
                     of the ComStock runs, against autosize of the CROP samples.
    <group>_paired   Copies of some models of the group with another value in one column (Section
                     5.5 of the CROP plan): each input one step up and one step down.

Building numbers. A repeat model keeps its number. Each other part has its own block of numbers
(OFFSETS): the offset + the number in the source sample, and for the paired parts the offset + 1,
2, ... The parts file gives the part, the source and the base model of each model.

A step of a paired model goes to a value that the source sample has in that column for the same
building type: the value nearest to the target (PAIRED_INPUTS), in the direction of the step. So
each value has a lookup row and is in the range of the building type. A step with no such value
is left out, and the record file counts it.

    python make_combined_sample.py --types-sample output-buildstocks/final/<other types>_crop_n5_seed<seed>.csv \
        --pilot-sample output-buildstocks/final/crop_pilot_small_office_22800_custom.csv \
        --output output-buildstocks/final/<name>.csv

With --count-only it prints the model count of each part and writes no file. Before it writes the
sample file, the script checks the rows as buildstockbatch checks a sample file (subset_sample.py).
It writes a parts file (<name>.parts.csv) and a record file next to the output, and it does not
overwrite a file. Uses the standard library only.
"""
import argparse
import csv
import json
import os
import re
import sys
from collections import Counter
from datetime import datetime, timezone

from draw_range_values import LOOKUP_FILE, _line_ending, _sha256, record_file_of
from subset_sample import DEFAULT_MINIMUM, DEFAULT_STRATIFY, ID_COLUMN, TYPE_COLUMN, lookup_problems, select

# The ComStock building types of the CROP tool but small_office, which the pilot has.
DEFAULT_BUILDING_TYPES = [
    'medium_office', 'primary_school', 'secondary_school', 'retail', 'strip_mall', 'small_hotel', 'warehouse',
    'quick_service_restaurant', 'full_service_restaurant',
]
PILOT_BUILDING_TYPE = 'small_office'
SIZING_COLUMN = 'baseline_hvac_sizing'
AUTOSIZE, HARDSIZE = 'autosize', 'hardsize'

# The sizes of the combined run. For the group "types" each number is for one building type.
DEFAULT_PER_TYPE = None  # each model of the types sample
DEFAULT_TYPES_COPIES = 50
DEFAULT_TYPES_HARDSIZE = 50
DEFAULT_TYPES_PAIRED = 10
DEFAULT_REPEAT = 2850  # 3 models of each of the 950 segments of the pilot
DEFAULT_REPEAT_COPIES = 300
DEFAULT_REPEAT_HARDSIZE = 600
DEFAULT_REPEAT_PAIRED = 200

GROUPS = ('types', 'repeat')
KINDS = ('copy', 'hardsize', 'paired')
PARTS = [group if kind is None else f'{group}_{kind}' for group in GROUPS for kind in (None,) + KINDS]
# The first Building number of each part, minus 1 for a paired part. Each part has a block of BLOCK numbers.
BLOCK = 100000
OFFSETS = {'repeat': 0, 'types': 100000, 'repeat_copy': 200000, 'repeat_paired': 300000, 'repeat_hardsize': 400000,
           'types_copy': 500000, 'types_hardsize': 600000, 'types_paired': 700000}
# buildstockbatch names the folder of a model bldg<7 digits>.
HIGHEST_BUILDING = 9999999

# The inputs of the paired models: the sample columns of the 8 tool inputs that no upgrade changes
# (hand-off of Stage 3, Section 7.1). 'ratio': the target is the value times or divided by the
# step. 'add': the target is the value plus or minus the step.
PAIRED_INPUTS = {
    'building_area': ('ratio', 1.3),
    'number_stories': ('add', 1),
    'aspect_ratio': ('add', 1),
    'window_wall_ratio': ('add', 0.1),
    'weekday_start_time': ('add', 2),
    'weekday_duration': ('add', 2),
    'weekend_start_time': ('add', 2),
    'weekend_duration': ('add', 2),
}
DIRECTIONS = ('down', 'up')
# The two option names of draw_range_values.py that are a fixed value.
FIXED_VALUES = {'_1000': 1000.0, '_1pct': 0.01}
NUMBER = re.compile(r'\d+(\.\d+)?')
# Start time plus duration of a day type is 24 h at most, as in the sampling files.
DAY_PAIRS = {
    'weekday_start_time': 'weekday_duration', 'weekday_duration': 'weekday_start_time',
    'weekend_start_time': 'weekend_duration', 'weekend_duration': 'weekend_start_time',
}
HOURS_OF_A_DAY = 24

PARTS_HEADER = ['Building', 'part', 'building_type', 'source_file', 'source_building', 'base_building',
                'changed_column', 'direction', 'source_value', 'value']


def parts_file_of(output_file):
    return os.path.splitext(output_file)[0] + '.parts.csv'


def read_sample(sample_file):
    """The header and the rows of a sample file."""
    with open(sample_file, newline='', encoding='utf-8') as f:
        reader = csv.reader(f)
        header = next(reader)
        rows = list(reader)
    for number, row in enumerate(rows, start=1):
        if len(row) != len(header):
            raise ValueError(f'{sample_file}: row {number} has {len(row)} fields; the header has {len(header)}.')
    return header, rows


def number_of(text):
    """The number of a sample value, or None for a value that is no number (a range name, NA)."""
    if text in FIXED_VALUES:
        return FIXED_VALUES[text]
    # float() reads a range name such as 3001_8000 as a number, so take only digits and one point.
    return float(text) if NUMBER.fullmatch(text) else None


def column_values(header, rows, column):
    """number -> text, for each value of a column that is a number. Two texts of one number: the more frequent one."""
    index = header.index(column)
    texts = {}
    for text, _ in Counter(row[index] for row in rows).most_common():
        number = number_of(text)
        if number is not None:
            texts.setdefault(number, text)
    return texts


def step_value(number, numbers, kind, step, direction):
    """The number of `numbers` nearest to the target of a step, in the direction of the step. None: no such number."""
    sign = 1 if direction == 'up' else -1
    target = number * step ** sign if kind == 'ratio' else number + sign * step
    side = [other for other in numbers if (other - number) * sign > 0]
    if not side:
        return None
    return min(side, key=lambda other: (abs(other - target), abs(other - number)))


def paired_rows(header, base_rows, values):
    """The paired models of the base rows: for each input and each direction, a copy with one other value.

    :param values: column -> {number: text}, the values that a step can go to (column_values)
    :return: (rows with the Building number of the base row, their entries of the parts file, the steps left out)
    """
    id_index = header.index(ID_COLUMN)
    rows, entries, left_out = [], [], Counter()
    for base in base_rows:
        for column, (kind, step) in PAIRED_INPUTS.items():
            index = header.index(column)
            number = number_of(base[index])
            for direction in DIRECTIONS:
                if number is None:
                    left_out[f'{column} {direction}: the value of the model is no number'] += 1
                    continue
                new = step_value(number, values[column], kind, step, direction)
                if new is None:
                    left_out[f'{column} {direction}: the sample has no value in this direction'] += 1
                    continue
                if column in DAY_PAIRS:
                    other = number_of(base[header.index(DAY_PAIRS[column])])
                    if other is None or new + other > HOURS_OF_A_DAY:
                        left_out[f'{column} {direction}: start time plus duration is more than 24 h'] += 1
                        continue
                row = list(base)
                row[index] = values[column][new]
                rows.append(row)
                entries.append({'source_building': base[id_index], 'changed_column': column, 'direction': direction,
                                'source_value': base[index], 'value': row[index]})
    return rows, entries, left_out


def renumber(header, row, building):
    row = list(row)
    row[header.index(ID_COLUMN)] = str(building)
    return row


def rows_of(header, rows, buildings):
    """The rows with these Building numbers, in the order of the file."""
    id_index = header.index(ID_COLUMN)
    return [row for row in rows if int(row[id_index]) in buildings]


def pick(header, rows, building_type, count, stratify, minimum):
    """Rows of one building type: `count` of them, with each value of the column `stratify` in proportion.

    :param count: None for each row of the building type. A count above the row count gives each row.
    :return: (the rows in the order of the file, for each value its number of models and rows)
    """
    type_index, value_index = header.index(TYPE_COLUMN), header.index(stratify)
    of_type = [row for row in rows if row[type_index] == building_type]
    count = len(of_type) if count is None else min(count, len(of_type))
    if not count:
        return [], {}
    values = {row[value_index] for row in of_type}
    # A small count cannot give each value its minimum.
    selected, strata = select(header, of_type, building_type, count, stratify, min(minimum, count // len(values)))
    return rows_of(header, of_type, selected), strata


def combine(types_sample, pilot_sample, building_types=None, per_type=DEFAULT_PER_TYPE,
            types_copies=DEFAULT_TYPES_COPIES, types_hardsize=DEFAULT_TYPES_HARDSIZE, types_paired=DEFAULT_TYPES_PAIRED,
            repeat=DEFAULT_REPEAT, repeat_copies=DEFAULT_REPEAT_COPIES, repeat_hardsize=DEFAULT_REPEAT_HARDSIZE,
            repeat_paired=DEFAULT_REPEAT_PAIRED, stratify=DEFAULT_STRATIFY, minimum=DEFAULT_MINIMUM):
    """The rows of the combined sample and their entries of the parts file.

    :return: (header, rows, entries, summary)
    """
    building_types = DEFAULT_BUILDING_TYPES if building_types is None else building_types
    header, types_rows = read_sample(types_sample)
    pilot_header, pilot_rows = read_sample(pilot_sample)
    if pilot_header != header:
        raise ValueError('The two sample files do not have the same columns in the same order.')
    if max(repeat_copies, repeat_hardsize, repeat_paired) > repeat:
        raise ValueError('The copies, the hardsize models and the base models of the paired models come from the '
                         'repeat models: give a larger --repeat.')
    id_index, type_index = header.index(ID_COLUMN), header.index(TYPE_COLUMN)
    if (types_hardsize or repeat_hardsize) and SIZING_COLUMN not in header:
        raise ValueError(f'The sample files have no column {SIZING_COLUMN}.')
    for sample_file, sample_rows in ((types_sample, types_rows), (pilot_sample, pilot_rows)):
        if any(not 0 <= int(row[id_index]) < BLOCK for row in sample_rows):
            raise ValueError(f'{sample_file} has a Building number that is not from 0 to {BLOCK - 1}.')
    found = {part: ([], []) for part in PARTS}
    summary = {'parts': {part: {} for part in PARTS}}
    paired_count = Counter()

    def add(part, source_file, building_type, new_rows, new_entries):
        rows, entries = found[part]
        for row, entry in zip(new_rows, new_entries):
            rows.append(row)
            entries.append({'Building': row[id_index], 'part': part, 'building_type': building_type,
                            'source_file': os.path.basename(source_file), 'base_building': '', 'changed_column': '',
                            'direction': '', 'source_value': '', 'value': '', **entry})

    def add_group(group, source_file, building_type, source_rows, count, copies, hardsize, paired):
        """The models of one building type of a group, and the copies, hardsize models and paired models of them."""
        models, strata = pick(header, source_rows, building_type, count, stratify, minimum)
        available = sum(1 for row in source_rows if row[type_index] == building_type)

        def in_run(row):
            return str(OFFSETS[group] + int(row[id_index]))

        add(group, source_file, building_type, [renumber(header, row, in_run(row)) for row in models],
            [{'source_building': row[id_index]} for row in models])
        summary['parts'][group][building_type] = {'selected': len(models), 'of': available,
                                                  'models_of_each_value': strata}

        part = f'{group}_copy'
        chosen, strata = pick(header, models, building_type, copies, stratify, minimum)
        add(part, source_file, building_type,
            [renumber(header, row, OFFSETS[part] + int(row[id_index])) for row in chosen],
            [{'source_building': row[id_index], 'base_building': in_run(row)} for row in chosen])
        summary['parts'][part][building_type] = {'selected': len(chosen), 'models_of_each_value': strata}

        part = f'{group}_hardsize'
        chosen, strata = pick(header, models, building_type, hardsize, stratify, minimum)
        new_rows = []
        for row in chosen:
            sizing_index = header.index(SIZING_COLUMN)
            if row[sizing_index] != AUTOSIZE:
                raise ValueError(f'Building {row[id_index]} of {source_file} has {SIZING_COLUMN} = {row[sizing_index]}'
                                 f', not {AUTOSIZE}.')
            row = renumber(header, row, OFFSETS[part] + int(row[id_index]))
            row[sizing_index] = HARDSIZE
            new_rows.append(row)
        add(part, source_file, building_type, new_rows,
            [{'source_building': row[id_index], 'base_building': in_run(row), 'changed_column': SIZING_COLUMN,
              'source_value': AUTOSIZE, 'value': HARDSIZE} for row in chosen])
        summary['parts'][part][building_type] = {'selected': len(chosen), 'models_of_each_value': strata}

        part = f'{group}_paired'
        bases, strata = pick(header, models, building_type, paired, stratify, minimum)
        of_type = [row for row in source_rows if row[type_index] == building_type]
        values = {column: column_values(header, of_type, column) for column in PAIRED_INPUTS}
        variants, variant_entries, left_out = paired_rows(header, bases, values)
        first = paired_count[part] + 1
        paired_count[part] += len(variants)
        add(part, source_file, building_type,
            [renumber(header, row, OFFSETS[part] + first + number) for number, row in enumerate(variants)],
            [{**entry, 'base_building': str(OFFSETS[group] + int(entry['source_building']))}
             for entry in variant_entries])
        summary['parts'][part][building_type] = {
            'base_models': len(bases), 'selected': len(variants), 'models_of_each_value': strata,
            'models_of_each_step': dict(sorted(Counter(
                f'{entry["changed_column"]} {entry["direction"]}' for entry in variant_entries).items())),
            'steps_left_out': dict(sorted(left_out.items())),
        }

    for building_type in building_types:
        if not any(row[type_index] == building_type for row in types_rows):
            raise ValueError(f'{types_sample} has no row with {TYPE_COLUMN} = {building_type}.')
        add_group('types', types_sample, building_type, types_rows, per_type, types_copies, types_hardsize,
                  types_paired)
    if not any(row[type_index] == PILOT_BUILDING_TYPE for row in pilot_rows):
        raise ValueError(f'{pilot_sample} has no row with {TYPE_COLUMN} = {PILOT_BUILDING_TYPE}.')
    if repeat > sum(1 for row in pilot_rows if row[type_index] == PILOT_BUILDING_TYPE):
        raise ValueError(f'{pilot_sample} has fewer than {repeat} rows with {TYPE_COLUMN} = {PILOT_BUILDING_TYPE}.')
    add_group('repeat', pilot_sample, PILOT_BUILDING_TYPE, pilot_rows, repeat, repeat_copies, repeat_hardsize,
              repeat_paired)

    rows = [row for part in PARTS for row in found[part][0]]
    entries = [entry for part in PARTS for entry in found[part][1]]
    buildings = [int(row[id_index]) for row in rows]
    if len(set(buildings)) != len(buildings):
        raise RuntimeError('A Building number is in two rows of the combined sample.')
    for part in PARTS:
        if any(not OFFSETS[part] <= int(entry['Building']) < OFFSETS[part] + BLOCK for entry in found[part][1]):
            raise RuntimeError(f'The part {part} has more models than its block of {BLOCK} Building numbers.')
    if buildings and max(buildings) > HIGHEST_BUILDING:
        raise RuntimeError(f'A Building number is above {HIGHEST_BUILDING}.')
    summary['paired_inputs'] = {column: {'kind': kind, 'step': step} for column, (kind, step) in PAIRED_INPUTS.items()}
    summary['rows'] = len(rows)
    summary['rows_of_each_part'] = {part: len(found[part][0]) for part in PARTS}
    summary['rows_of_each_building_type'] = dict(sorted(Counter(row[type_index] for row in rows).items()))
    summary['steps_left_out'] = sum(sum(of_type['steps_left_out'].values())
                                    for group in GROUPS for of_type in summary['parts'][f'{group}_paired'].values())
    return header, rows, entries, summary


def make_combined_sample(types_sample, pilot_sample, output_file, lookup_file=LOOKUP_FILE, **settings):
    """Write the combined sample file, its parts file and its record file.

    :return: the content of the record file
    :rtype: dict
    """
    parts_file, record_file = parts_file_of(output_file), record_file_of(output_file)
    for path in (output_file, parts_file, record_file):
        if os.path.exists(path):
            raise FileExistsError(f'{path} exists. This script does not overwrite a file.')
    header, rows, entries, summary = combine(types_sample, pilot_sample, **settings)
    problems = lookup_problems(header, rows, lookup_file)
    if problems:
        raise ValueError(f'buildstockbatch will not accept these rows with {lookup_file}:\n' + '\n'.join(problems))

    eol = _line_ending(pilot_sample)
    with open(output_file, 'x', newline='', encoding='utf-8') as f:  # 'x' does not open a file that exists
        writer = csv.writer(f, lineterminator=eol)
        writer.writerow(header)
        writer.writerows(rows)
    with open(parts_file, 'x', newline='', encoding='utf-8') as f:
        writer = csv.DictWriter(f, fieldnames=PARTS_HEADER, lineterminator=eol)
        writer.writeheader()
        writer.writerows(entries)
    record = {
        'script': 'sampling/make_combined_sample.py',
        'created_utc': datetime.now(timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ'),
        'types_sample': os.path.basename(types_sample),
        'types_sample_sha256': _sha256(types_sample),
        'pilot_sample': os.path.basename(pilot_sample),
        'pilot_sample_sha256': _sha256(pilot_sample),
        'output_file': os.path.basename(output_file),
        'output_sha256': _sha256(output_file),
        'parts_file': os.path.basename(parts_file),
        'parts_sha256': _sha256(parts_file),
        'lookup_file_of_check': os.path.basename(lookup_file),
        'building_numbers': {
            part: (f'{OFFSETS[part]} + 1, 2, ...' if part.endswith('_paired')
                   else 'the number in the pilot sample' if part == 'repeat'
                   else f'{OFFSETS[part]} + the number in the source sample') for part in PARTS},
        **summary,
    }
    with open(record_file, 'x', encoding='utf-8') as f:
        json.dump(record, f, indent=2)
        f.write('\n')
    return record


def count_argument(text):
    """A model count, or "all"."""
    return None if text == 'all' else int(text)


def parse_arguments(argv=None):
    parser = argparse.ArgumentParser(description='Make the sample file of the combined CROP test run')
    parser.add_argument('--types-sample', required=True,
                        help='Custom sample with the other building types, e.g. the file of draw_range_values.py draw')
    parser.add_argument('--pilot-sample', required=True, help='Custom sample of the pilot (small_office)')
    parser.add_argument('--output', help='The new sample file. It must not exist.')
    parser.add_argument('--count-only', action='store_true', help='Print the model counts and write no file')
    parser.add_argument('--building-types', nargs='+', default=DEFAULT_BUILDING_TYPES,
                        help='Building types of the group "types" (default: the other types of the CROP tool)')
    parser.add_argument('--per-type', type=count_argument, default=DEFAULT_PER_TYPE,
                        help='Models of each building type, or "all" (default: all models of the types sample)')
    parser.add_argument('--types-copies', type=int, default=DEFAULT_TYPES_COPIES,
                        help=f'Models of each building type with a second copy (default {DEFAULT_TYPES_COPIES})')
    parser.add_argument('--types-hardsize', type=int, default=DEFAULT_TYPES_HARDSIZE,
                        help=f'Models of each building type with a hardsize model (default {DEFAULT_TYPES_HARDSIZE})')
    parser.add_argument('--types-paired', type=int, default=DEFAULT_TYPES_PAIRED,
                        help='Models of each building type that are the base of paired models '
                             f'(default {DEFAULT_TYPES_PAIRED})')
    parser.add_argument('--repeat', type=int, default=DEFAULT_REPEAT,
                        help=f'Pilot models of the part "repeat" (default {DEFAULT_REPEAT})')
    parser.add_argument('--repeat-copies', type=int, default=DEFAULT_REPEAT_COPIES,
                        help=f'Repeat models with a second copy (default {DEFAULT_REPEAT_COPIES})')
    parser.add_argument('--repeat-hardsize', type=int, default=DEFAULT_REPEAT_HARDSIZE,
                        help=f'Repeat models with a hardsize model (default {DEFAULT_REPEAT_HARDSIZE})')
    parser.add_argument('--repeat-paired', type=int, default=DEFAULT_REPEAT_PAIRED,
                        help=f'Repeat models that are the base of paired models (default {DEFAULT_REPEAT_PAIRED})')
    parser.add_argument('--stratify', default=DEFAULT_STRATIFY,
                        help=f'Column of which each value gets models in proportion (default {DEFAULT_STRATIFY})')
    parser.add_argument('--minimum', type=int, default=DEFAULT_MINIMUM,
                        help=f'Lowest number of models for each value of that column (default {DEFAULT_MINIMUM})')
    parser.add_argument('--lookup-file', default=LOOKUP_FILE, help='Default: resources/options_lookup.tsv of this repository')
    args = parser.parse_args(argv)
    if not args.count_only and not args.output:
        parser.error('give --output, or --count-only')
    return args


def print_summary(summary):
    for part, count in summary['rows_of_each_part'].items():
        print(f'  {count:>6}  {part}')
    for building_type, count in summary['rows_of_each_building_type'].items():
        print(f'  {count:>6}  {building_type}')
    bases = sum(of_type['base_models'] for group in GROUPS for of_type in summary['parts'][f'{group}_paired'].values())
    print(f'  paired: {bases} base models, {summary["steps_left_out"]} steps left out')


def main(argv=None):
    args = parse_arguments(argv)
    settings = {'building_types': args.building_types, 'per_type': args.per_type, 'types_copies': args.types_copies,
                'types_hardsize': args.types_hardsize, 'types_paired': args.types_paired, 'repeat': args.repeat,
                'repeat_copies': args.repeat_copies, 'repeat_hardsize': args.repeat_hardsize,
                'repeat_paired': args.repeat_paired, 'stratify': args.stratify, 'minimum': args.minimum}
    if args.count_only:
        _, _, _, summary = combine(args.types_sample, args.pilot_sample, **settings)
        print(f'{summary["rows"]} models')
    else:
        summary = make_combined_sample(args.types_sample, args.pilot_sample, args.output,
                                       lookup_file=args.lookup_file, **settings)
        print(f'Wrote {args.output} ({summary["rows"]} models)')
        print(f'Wrote {parts_file_of(args.output)}')
        print(f'Wrote {record_file_of(args.output)}')
    print_summary(summary)
    return 0


if __name__ == '__main__':
    sys.exit(main())
