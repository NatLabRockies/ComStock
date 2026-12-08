# ComStock™, Copyright (c) 2025 Alliance for Sustainable Energy, LLC. All rights reserved.
# See top level LICENSE.txt file for license terms.
"""Draw a floor area and a window-to-wall ratio inside the range that the sampler drew.

In a ComStock sample, building_area and window_wall_ratio are the names of ranges, and
options_lookup.tsv gives one fixed value for each range (3001_8000 is always 5,500 ft2). For the
CROP custom sample this script replaces the range name with one value of a list of N values at
equal distances in the range, each with an equal chance. The sampler and join_geospatial.py run
first and do not change.

Two subcommands, run from the sampling folder:

    python draw_range_values.py lookup [--n 5]
        Add one row to resources/options_lookup.tsv for each value of each list. The present rows
        stay, so a ComStock sample and a custom sample run with one lookup file. Run it one time
        for each N and commit the file; every custom sample with that N uses the same rows.

    python draw_range_values.py draw output-buildstocks/final/<sample>.csv --seed <integer> [--n 5]
        Write a new sample file with the drawn values and a record file next to it.

Uses the standard library only.
"""
import argparse
import csv
import hashlib
import itertools
import json
import os
import platform
import random
import subprocess
import sys
import tempfile
from datetime import datetime, timezone
from fractions import Fraction

DEFAULT_N = 5
"""Number of values for each range. An odd number keeps the present value of the range in the list."""

SAMPLING_DIR = os.path.dirname(os.path.abspath(__file__))
REPO_DIR = os.path.dirname(SAMPLING_DIR)
LOOKUP_FILE = os.path.join(REPO_DIR, 'resources', 'options_lookup.tsv')
MEASURE_DIR = 'create_custom_building_from_spec'

PARAMETERS = {
    'building_area': {
        'argument': 'total_bldg_floor_area',
        'decimals': 0,  # a whole number of ft2
        'fixed': ['_1000'],
        'ranges': {
            '1001_3000': ('1001', '3000'),
            '3001_8000': ('3001', '8000'),
            '8001_12000': ('8001', '12000'),
            '12001_30000': ('12001', '30000'),
            '30001_40000': ('30001', '40000'),
            '40001_52000': ('40001', '52000'),
            '52001_64000': ('52001', '64000'),
            '64001_70000': ('64001', '70000'),
            '70001_80000': ('70001', '80000'),
            '80001_100000': ('80001', '100000'),
            '100001_150000': ('100001', '150000'),
            '150001_200000': ('150001', '200000'),
            '200001_400000': ('200001', '400000'),
            '400001_600000': ('400001', '600000'),
            '600001_1mil': ('600001', '1000000'),
            # The name has no upper limit. This one keeps the present value, 1,100,000 ft2, in the centre.
            'over_1mil': ('1000001', '1200000'),
        },
    },
    'window_wall_ratio': {
        'argument': 'wwr',
        'decimals': 3,  # a fraction, not a percentage
        'fixed': ['_1pct'],
        'ranges': {
            '2_10pct': ('0.02', '0.10'),
            '11_25pct': ('0.11', '0.25'),
            '26_50pct': ('0.26', '0.50'),
            '51_75pct': ('0.51', '0.75'),
            '76_100pct': ('0.76', '1.00'),
        },
    },
}
"""The two sampled inputs that get values, in the order of the draw.

'ranges' gives the lower and upper limit of each range option, as its name gives them. 'fixed'
options have no list: a model with one of them keeps the option name in the sample file.
"""


def format_value(parameter, value):
    """The text of a value, equal in the sample file and in the lookup file.

    buildstockbatch and BuildExistingModel compare the two as text, so 0.38 and 0.380 do not match.
    Floor area: the decimals are removed. Window-to-wall ratio: 3 decimals at most, no trailing zero.
    """
    decimals = PARAMETERS[parameter]['decimals']
    if decimals == 0:
        return str(int(value))
    scaled = round(Fraction(value) * 10 ** decimals)
    text = f'{scaled // 10 ** decimals}.{scaled % 10 ** decimals:0{decimals}d}'
    return text.rstrip('0').rstrip('.')


def range_values(parameter, option, n):
    """The n values of one range, as text, from low to high.

    Value k is low + (k - 0.5) * (high - low) / n for k = 1 to n. Fractions keep the arithmetic
    exact, so 0.26 + 2.5 * 0.048 is 0.38 and not 0.38000000000000006.
    """
    if n < 1:
        raise ValueError(f'The number of values must be 1 or more, not {n}.')
    low, high = (Fraction(limit) for limit in PARAMETERS[parameter]['ranges'][option])
    values = [format_value(parameter, low + Fraction(2 * k - 1, 2 * n) * (high - low)) for k in range(1, n + 1)]
    if len(set(values)) != n:
        raise ValueError(f'{n} values are too many for {parameter} {option}: two of them have the same text.')
    for value in values:
        if not low <= Fraction(value) <= high:
            raise ValueError(f'{parameter} {option}: the value {value} is outside the range.')
        if parameter == 'window_wall_ratio' and not 0 < Fraction(value) < 1:
            # A ratio of 0 makes the measure use the default of the building type.
            raise ValueError(f'{parameter} {option}: the value {value} is not between 0 and 1.')
    return values


def all_values(n):
    """parameter -> range option -> list of the n values as text."""
    return {
        parameter: {option: range_values(parameter, option, n) for option in spec['ranges']}
        for parameter, spec in PARAMETERS.items()
    }


def lookup_row(parameter, value):
    """One options_lookup.tsv row, without the line ending."""
    return f'{parameter}\t{value}\t{MEASURE_DIR}\t{PARAMETERS[parameter]["argument"]}={value}'


def _fields(line):
    return line.rstrip(b'\r\n').split(b'\t')


def _parameter_block(lines, parameter):
    """Indexes of the first and the last row of a parameter. Its rows must be next to each other."""
    name = parameter.encode('ascii')
    indexes = [i for i, line in enumerate(lines) if _fields(line)[0] == name]
    if not indexes:
        raise RuntimeError(f'The lookup file has no row for the parameter {parameter}.')
    if indexes != list(range(indexes[0], indexes[-1] + 1)):
        raise RuntimeError(f'The rows of {parameter} are not next to each other in the lookup file.')
    return indexes[0], indexes[-1]


def read_lookup_options(lookup_file, parameter):
    """The option names that have a row for this parameter, in file order."""
    with open(lookup_file, 'rb') as f:
        lines = f.read().splitlines(keepends=True)
    first, last = _parameter_block(lines, parameter)
    return [_fields(line)[1].decode('ascii') for line in lines[first:last + 1]]


def missing_lookup_rows(lookup_file, n):
    """parameter -> the values of the n-value lists that have no lookup row, from low to high."""
    missing = {}
    for parameter, by_option in all_values(n).items():
        present = set(read_lookup_options(lookup_file, parameter))
        missing[parameter] = [value for values in by_option.values() for value in values if value not in present]
    return missing


def add_lookup_rows(lookup_file, n):
    """Add the lookup rows of the n-value lists that the file does not have yet.

    The new rows go directly after the present rows of the parameter, with the line ending that the
    file has. No present row changes or moves, except that rows of values from an earlier run are
    kept in order of value together with the new ones. A second run with the same n adds nothing.

    :return: parameter -> the values that got a row
    :rtype: dict
    """
    with open(lookup_file, 'rb') as f:
        lines = f.read().splitlines(keepends=True)
    added = missing_lookup_rows(lookup_file, n)
    for parameter, new_values in added.items():
        if not new_values:
            continue
        spec = PARAMETERS[parameter]
        named = set(spec['ranges']) | set(spec['fixed'])
        first, last = _parameter_block(lines, parameter)
        block = lines[first:last + 1]
        eol = b'\r\n' if block[0].endswith(b'\r\n') else b'\n'
        if not block[-1].endswith(b'\n'):
            block[-1] += eol  # the parameter is at the end of a file with no final line ending
        named_rows, value_rows = [], []
        for line in block:
            option = _fields(line)[1].decode('ascii')
            if option in named:
                named_rows.append(line)
                continue
            try:
                value_rows.append((Fraction(option), line))  # a row of an earlier run
            except ValueError:
                raise RuntimeError(f'The lookup file has an option {option!r} of {parameter} that this script does not know.')
        if len(named_rows) != len(named):
            raise RuntimeError(f'The lookup file does not have one row for each present option of {parameter}.')
        value_rows += [(Fraction(value), lookup_row(parameter, value).encode('ascii') + eol) for value in new_values]
        lines[first:last + 1] = named_rows + [line for _, line in sorted(value_rows)]

    if any(added.values()):
        # Write a new file and move it over the old one, so a failure cannot leave half a lookup file.
        fd, tmp_path = tempfile.mkstemp(dir=os.path.dirname(os.path.abspath(lookup_file)), suffix='.tmp')
        try:
            with os.fdopen(fd, 'wb') as f:
                f.write(b''.join(lines))
            os.replace(tmp_path, lookup_file)
        except Exception:
            os.remove(tmp_path)
            raise
    return added


def _sha256(path):
    digest = hashlib.sha256()
    with open(path, 'rb') as f:
        for chunk in iter(lambda: f.read(1024 * 1024), b''):
            digest.update(chunk)
    return digest.hexdigest()


def _script_commit():
    """The commit of this script, and True if the script or the lookup file differ from that commit."""
    try:
        commit = subprocess.run(
            ['git', '-C', REPO_DIR, 'rev-parse', 'HEAD'], capture_output=True, text=True, check=True
        ).stdout.strip()
        status = subprocess.run(
            ['git', '-C', REPO_DIR, 'status', '--porcelain', '--', os.path.abspath(__file__), LOOKUP_FILE],
            capture_output=True, text=True, check=True
        ).stdout.strip()
        return commit, bool(status)
    except (OSError, subprocess.CalledProcessError):
        return None, None


def _line_ending(path):
    with open(path, 'rb') as f:
        return '\r\n' if f.readline().endswith(b'\r\n') else '\n'


def _check_output(sample_file, output_file, columns, values):
    """Read the two files again and compare them: the row count, every other field, and each drawn value."""
    rows = 0
    with open(sample_file, newline='', encoding='utf-8') as fin, open(output_file, newline='', encoding='utf-8') as fout:
        before_rows, after_rows = csv.reader(fin), csv.reader(fout)
        if next(before_rows) != next(after_rows):
            raise RuntimeError('The header of the new sample file differs from the input.')
        for before, after in itertools.zip_longest(before_rows, after_rows):
            if before is None or after is None:
                raise RuntimeError('The row count of the new sample file differs from the input.')
            rows += 1
            if len(before) != len(after):
                raise RuntimeError(f'Row {rows}: the number of fields differs from the input.')
            for index, (old, new) in enumerate(zip(before, after)):
                parameter = columns.get(index)
                if parameter is None or old in PARAMETERS[parameter]['fixed']:
                    if old != new:
                        raise RuntimeError(f'Row {rows}, column {index + 1}: {new!r} differs from the input {old!r}.')
                elif new not in values[parameter][old]:
                    raise RuntimeError(f'Row {rows}: {parameter} = {new!r} is not a value of the range {old}.')
    return rows


def default_output_file(sample_file, n, seed):
    stem, extension = os.path.splitext(sample_file)
    return f'{stem}_crop_n{n}_seed{seed}{extension}'


def record_file_of(output_file):
    return os.path.splitext(output_file)[0] + '.record.json'


def draw(sample_file, seed, n=DEFAULT_N, output_file=None, lookup_file=LOOKUP_FILE):
    """Write a copy of a sample file with a drawn value in place of each range name.

    Only the columns building_area and window_wall_ratio change. The rows, their order, and every
    other field stay as they are. An equal input, seed, and n give an equal output file.

    :param sample_file: the sample file of join_geospatial.py (output-buildstocks/final/...)
    :param seed: seed of the draw; it goes in the record file
    :param n: number of values for each range
    :param output_file: default: the input name with _crop_n<n>_seed<seed>, in the folder of the input
    :param lookup_file: the options_lookup.tsv that the run will use; each value must have a row in it
    :return: the content of the record file, which is written next to the output file
    :rtype: dict
    """
    output_file = output_file or default_output_file(sample_file, n, seed)
    record_file = record_file_of(output_file)
    for path in (output_file, record_file):
        if os.path.exists(path):
            raise FileExistsError(f'{path} exists. This script does not overwrite a file.')

    missing = missing_lookup_rows(lookup_file, n)
    if any(missing.values()):
        count = sum(len(values) for values in missing.values())
        raise RuntimeError(
            f'{lookup_file} has no row for {count} of the values for n = {n}. '
            f'Run "python draw_range_values.py lookup --n {n}" first, and use that lookup file for the run.'
        )

    values = all_values(n)
    # option -> value in the new file -> model count. A fixed option keeps its name as the value.
    counts = {}
    for parameter, spec in PARAMETERS.items():
        counts[parameter] = {option: {option: 0} for option in spec['fixed']}
        for option in spec['ranges']:
            counts[parameter][option] = {value: 0 for value in values[parameter][option]}

    # random() gives the same numbers for a seed in every Python version; choice() and randrange() may not.
    rng = random.Random(seed)
    fout = open(output_file, 'x', newline='', encoding='utf-8')  # 'x' does not open a file that exists
    try:
        with fout, open(sample_file, newline='', encoding='utf-8') as fin:
            reader = csv.reader(fin)
            writer = csv.writer(fout, lineterminator=_line_ending(sample_file))
            header = next(reader)
            for parameter in PARAMETERS:
                if header.count(parameter) != 1:
                    raise ValueError(f'{sample_file} must have one column {parameter}; it has {header.count(parameter)}.')
            columns = {header.index(parameter): parameter for parameter in PARAMETERS}
            writer.writerow(header)
            for row_number, row in enumerate(reader, start=1):
                if len(row) != len(header):
                    raise ValueError(f'Row {row_number} has {len(row)} fields; the header has {len(header)}.')
                for index, parameter in columns.items():
                    option = row[index]
                    if option in values[parameter]:
                        row[index] = values[parameter][option][int(rng.random() * n)]
                    elif option not in PARAMETERS[parameter]['fixed']:
                        raise ValueError(
                            f'Row {row_number} (Building {row[0]}): {parameter} = {option!r} is not a range name. '
                            'Is this sample file already drawn?'
                        )
                    counts[parameter][option][row[index]] += 1
                writer.writerow(row)
        rows = _check_output(sample_file, output_file, columns, values)
    except Exception:
        os.remove(output_file)  # do not leave a sample file that is not complete or not checked
        raise

    commit, dirty = _script_commit()
    record = {
        'script': 'sampling/draw_range_values.py',
        'script_commit': commit,
        'script_or_lookup_differs_from_commit': dirty,
        'python_version': platform.python_version(),
        'created_utc': datetime.now(timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ'),
        'seed': seed,
        'n': n,
        'input_file': os.path.basename(sample_file),
        'input_sha256': _sha256(sample_file),
        'output_file': os.path.basename(output_file),
        'output_sha256': _sha256(output_file),
        'rows': rows,
        'model_counts': {
            parameter: {
                option: {'models': sum(by_value.values()), 'values': by_value}
                for option, by_value in by_option.items()
            }
            for parameter, by_option in counts.items()
        },
    }
    with open(record_file, 'x', encoding='utf-8') as f:
        json.dump(record, f, indent=2)
        f.write('\n')
    return record


def parse_arguments(argv=None):
    parser = argparse.ArgumentParser(
        description='Draw a floor area and a window-to-wall ratio in the range of the sampled option (CROP custom sample)'
    )
    subparsers = parser.add_subparsers(dest='command', required=True)

    lookup = subparsers.add_parser('lookup', help='Add the lookup rows of the values to options_lookup.tsv')
    lookup.add_argument('--n', type=int, default=DEFAULT_N, help=f'Number of values for each range (default {DEFAULT_N})')
    lookup.add_argument('--lookup-file', default=LOOKUP_FILE, help='Default: resources/options_lookup.tsv of this repository')
    lookup.add_argument('--check', action='store_true', help='Change nothing; exit with 1 if a row is missing')

    drawer = subparsers.add_parser('draw', help='Write a sample file with drawn values and its record file')
    drawer.add_argument('sample_file', help='Sample file of join_geospatial.py, e.g. output-buildstocks/final/<name>.csv')
    drawer.add_argument('--seed', type=int, required=True, help='Seed of the draw (an integer); it goes in the record file')
    drawer.add_argument('--n', type=int, default=DEFAULT_N, help=f'Number of values for each range (default {DEFAULT_N})')
    drawer.add_argument('--output', default=None, help='Default: the input name with _crop_n<n>_seed<seed>, in the same folder')
    drawer.add_argument('--lookup-file', default=LOOKUP_FILE, help='Default: resources/options_lookup.tsv of this repository')
    return parser.parse_args(argv)


def main(argv=None):
    args = parse_arguments(argv)
    if args.command == 'lookup':
        if args.check:
            missing = missing_lookup_rows(args.lookup_file, args.n)
            for parameter, values in missing.items():
                print(f'{parameter}: {len(values)} rows missing for n = {args.n}')
            return 1 if any(missing.values()) else 0
        added = add_lookup_rows(args.lookup_file, args.n)
        for parameter, values in added.items():
            print(f'{parameter}: {len(values)} rows added for n = {args.n}')
        return 0

    record = draw(args.sample_file, args.seed, n=args.n, output_file=args.output, lookup_file=args.lookup_file)
    output_file = args.output or default_output_file(args.sample_file, args.n, args.seed)
    print(f'Wrote {output_file} ({record["rows"]} rows, seed {args.seed}, n = {args.n})')
    print(f'Wrote {record_file_of(output_file)}')
    for parameter, by_option in record['model_counts'].items():
        print(f'{parameter}: models for each option')
        for option, entry in by_option.items():
            print(f'  {option:>15}  {entry["models"]:>7}  {" ".join(str(count) for count in entry["values"].values())}')
    return 0


if __name__ == '__main__':
    sys.exit(main())
