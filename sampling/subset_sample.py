# ComStock™, Copyright (c) 2025 Alliance for Sustainable Energy, LLC. All rights reserved.
# See top level LICENSE.txt file for license terms.
"""Take a small part of a sample file for a test run: a number of models of one building type.

The script takes models of each value of one column (default: hvac_system_type) in proportion to
its row count, with a minimum for each value, so a small test run has every HVAC system type of
the building type. Inside a value it takes rows at equal distances in the order of the Building
number. The rows, their order, and their fields stay as they are.

The selection reads only the columns Building, building_type and the column of --stratify. A sample
with range names and its copy with drawn values (draw_range_values.py) are equal in these columns,
so one command for each file gives the same models:

    python subset_sample.py output-buildstocks/final/<sample>.csv --building-type small_office \
        --count 100 --output output-buildstocks/final/<name>.csv

Before it writes the file, the script checks the rows as buildstockbatch checks a sample file: each
column must be a parameter of options_lookup.tsv, and each value must be an option of it. It writes
a record file next to the output. Uses the standard library only.
"""
import argparse
import csv
import json
import os
import sys
from datetime import datetime, timezone

from draw_range_values import LOOKUP_FILE, _line_ending, _sha256, record_file_of

ID_COLUMN = 'Building'
TYPE_COLUMN = 'building_type'
DEFAULT_STRATIFY = 'hvac_system_type'
DEFAULT_MINIMUM = 2


def lookup_options(lookup_file):
    """parameter -> the set of its option names in the lookup file."""
    options = {}
    with open(lookup_file, newline='', encoding='utf-8') as f:
        for row in csv.reader(f, delimiter='\t', quoting=csv.QUOTE_NONE):
            if len(row) >= 2 and row[0] and row[0] != 'Parameter Name':
                options.setdefault(row[0], set()).add(row[1])
    return options


def lookup_problems(header, rows, lookup_file=LOOKUP_FILE):
    """The problems that buildstockbatch reports for a sample file (validate_buildstock_csv).

    Each column but Building must be a parameter of the lookup file. Each value must be an option
    of its parameter, if the parameter has no row with the option `*`.
    """
    options = lookup_options(lookup_file)
    problems = []
    for index, column in enumerate(header):
        if column == ID_COLUMN:
            continue
        if column not in options:
            problems.append(f'Column {column} is not a parameter of the lookup file')
            continue
        if '*' in options[column]:
            continue
        for value in sorted({row[index] for row in rows}):
            if value not in options[column]:
                problems.append(f'Option {value} of column {column} is not in the lookup file')
    return problems


def quotas(sizes, count, minimum=DEFAULT_MINIMUM):
    """How many models to take of each value: in proportion to its row count, with a minimum.

    :param sizes: value -> row count
    :param count: number of models to take in total
    :param minimum: lowest number for each value (or its row count, if that is lower)
    :return: value -> number of models, with the sum `count`
    """
    total = sum(sizes.values())
    if count > total:
        raise ValueError(f'The sample has {total} rows of this building type; {count} is too many.')
    lowest = {name: min(minimum, size) for name, size in sizes.items()}
    if sum(lowest.values()) > count:
        raise ValueError(f'{len(sizes)} values with a minimum of {minimum} need more than {count} models.')
    quota = {name: min(size, max(lowest[name], round(count * size / total))) for name, size in sizes.items()}
    # Rounding can give a sum that is not `count`. Take the difference from the largest value that can change.
    while sum(quota.values()) != count:
        step = 1 if sum(quota.values()) < count else -1
        limit = sizes if step > 0 else lowest
        free = [name for name in quota if quota[name] != limit[name]]
        quota[max(free, key=lambda name: (quota[name], name))] += step
    return quota


def select(header, rows, building_type, count, stratify=DEFAULT_STRATIFY, minimum=DEFAULT_MINIMUM):
    """The Building numbers of the models to take, and for each value its number of models and rows."""
    for column in (ID_COLUMN, TYPE_COLUMN, stratify):
        if header.count(column) != 1:
            raise ValueError(f'The sample must have one column {column}; it has {header.count(column)}.')
    id_index, type_index, value_index = (header.index(column) for column in (ID_COLUMN, TYPE_COLUMN, stratify))
    buildings = {}
    for row in rows:
        if row[type_index] == building_type:
            buildings.setdefault(row[value_index], []).append(int(row[id_index]))
    if not buildings:
        raise ValueError(f'The sample has no row with {TYPE_COLUMN} = {building_type}.')
    quota = quotas({name: len(ids) for name, ids in buildings.items()}, count, minimum)
    selected = set()
    for name, ids in buildings.items():
        ids = sorted(ids)
        selected.update(ids[k * len(ids) // quota[name]] for k in range(quota[name]))
    if len(selected) != count:
        raise RuntimeError(f'{len(selected)} models selected, not {count}. Is a Building number in two rows?')
    return selected, {name: {'selected': quota[name], 'of': len(ids)} for name, ids in sorted(buildings.items())}


def subset(sample_file, output_file, building_type, count, stratify=DEFAULT_STRATIFY, minimum=DEFAULT_MINIMUM,
           lookup_file=LOOKUP_FILE):
    """Write the selected rows of a sample file to a new file, with a record file next to it.

    :return: the content of the record file
    :rtype: dict
    """
    record_file = record_file_of(output_file)
    for path in (output_file, record_file):
        if os.path.exists(path):
            raise FileExistsError(f'{path} exists. This script does not overwrite a file.')
    with open(sample_file, newline='', encoding='utf-8') as f:
        reader = csv.reader(f)
        header = next(reader)
        rows = list(reader)
    for number, row in enumerate(rows, start=1):
        if len(row) != len(header):
            raise ValueError(f'Row {number} has {len(row)} fields; the header has {len(header)}.')
    selected, strata = select(header, rows, building_type, count, stratify, minimum)
    id_index = header.index(ID_COLUMN)
    taken = [row for row in rows if int(row[id_index]) in selected]
    problems = lookup_problems(header, taken, lookup_file)
    if problems:
        raise ValueError(f'buildstockbatch will not accept these rows with {lookup_file}:\n' + '\n'.join(problems))

    with open(output_file, 'x', newline='', encoding='utf-8') as f:  # 'x' does not open a file that exists
        writer = csv.writer(f, lineterminator=_line_ending(sample_file))
        writer.writerow(header)
        writer.writerows(taken)
    record = {
        'script': 'sampling/subset_sample.py',
        'created_utc': datetime.now(timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ'),
        'input_file': os.path.basename(sample_file),
        'input_sha256': _sha256(sample_file),
        'output_file': os.path.basename(output_file),
        'output_sha256': _sha256(output_file),
        'building_type': building_type,
        'rows': len(taken),
        'rows_of_building_type_in_input': sum(stratum['of'] for stratum in strata.values()),
        'stratify': stratify,
        'minimum': minimum,
        'models_of_each_value': strata,
        'lookup_file_of_check': os.path.basename(lookup_file),
        'buildings': sorted(selected),
    }
    with open(record_file, 'x', encoding='utf-8') as f:
        json.dump(record, f, indent=2)
        f.write('\n')
    return record


def parse_arguments(argv=None):
    parser = argparse.ArgumentParser(description='Take a number of models of one building type from a sample file')
    parser.add_argument('sample_file', help='Sample file, e.g. output-buildstocks/final/<name>.csv')
    parser.add_argument('--building-type', required=True, help='Value of the column building_type, e.g. small_office')
    parser.add_argument('--count', type=int, required=True, help='Number of models to take')
    parser.add_argument('--output', required=True, help='The new sample file. It must not exist.')
    parser.add_argument('--stratify', default=DEFAULT_STRATIFY,
                        help=f'Column of which each value gets models in proportion (default {DEFAULT_STRATIFY})')
    parser.add_argument('--minimum', type=int, default=DEFAULT_MINIMUM,
                        help=f'Lowest number of models for each value of that column (default {DEFAULT_MINIMUM})')
    parser.add_argument('--lookup-file', default=LOOKUP_FILE, help='Default: resources/options_lookup.tsv of this repository')
    return parser.parse_args(argv)


def main(argv=None):
    args = parse_arguments(argv)
    record = subset(args.sample_file, args.output, args.building_type, args.count, stratify=args.stratify,
                    minimum=args.minimum, lookup_file=args.lookup_file)
    print(f'Wrote {args.output} ({record["rows"]} of {record["rows_of_building_type_in_input"]} '
          f'{args.building_type} rows)')
    print(f'Wrote {record_file_of(args.output)}')
    for name, stratum in record['models_of_each_value'].items():
        print(f'  {stratum["selected"]:>4} of {stratum["of"]:>5}  {name}')
    return 0


if __name__ == '__main__':
    sys.exit(main())
