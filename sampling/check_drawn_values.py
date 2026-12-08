# ComStock™, Copyright (c) 2025 Alliance for Sustainable Energy, LLC. All rights reserved.
# See top level LICENSE.txt file for license terms.
"""Compare the floor area and the window-to-wall ratio of the models of a run with the sample file.

For each model of the sample file, the script finds the measure argument that options_lookup.tsv
gives for its building_area and window_wall_ratio, and compares it with the result of the run:

* floor area: the argument that BuildExistingModel gave to create_custom_building_from_spec. It
  must be equal.
* window-to-wall ratio: the ratio that comstock_sensitivity_reports measured on the model. It is a
  model result, so a small difference from the argument is permitted (--wwr-tolerance).

It also lists each model that has no result or did not complete. The exit code is 1 if a model has
a problem. Run it from the sampling folder:

    python check_drawn_values.py <sample file> <results file>

The results file is the baseline results CSV of the run (results_up00.csv or results_up00.csv.gz).
Uses the standard library only.
"""
import argparse
import csv
import gzip
import sys

from draw_range_values import LOOKUP_FILE, PARAMETERS

ID_COLUMN = 'building_id'
STATUS_COLUMN = 'completed_status'
AREA_COLUMN = 'build_existing_model.create_custom_building_from_spec_total_bldg_floor_area'
WWR_COLUMN = 'com_stock_sensitivity_reports.com_report_wwr'
AREA_TOLERANCE = 0.5  # ft2
WWR_TOLERANCE = 0.02


def lookup_arguments(lookup_file, parameter):
    """option name -> the value of the measure argument that the lookup file gives for it."""
    argument = PARAMETERS[parameter]['argument'] + '='
    arguments = {}
    with open(lookup_file, newline='', encoding='utf-8') as f:
        for row in csv.reader(f, delimiter='\t', quoting=csv.QUOTE_NONE):
            if len(row) > 2 and row[0] == parameter:
                for field in row[3:]:
                    if field.startswith(argument):
                        arguments[row[1]] = float(field[len(argument):])
    return arguments


def _read_csv(path):
    opener = gzip.open if str(path).endswith('.gz') else open
    with opener(path, 'rt', newline='', encoding='utf-8') as f:
        reader = csv.DictReader(f)
        return list(reader), reader.fieldnames or []


def _number(text):
    try:
        return float(text)
    except (TypeError, ValueError):
        return None


def check(sample_file, results_file, lookup_file=LOOKUP_FILE, wwr_tolerance=WWR_TOLERANCE,
          area_tolerance=AREA_TOLERANCE, area_column=AREA_COLUMN, wwr_column=WWR_COLUMN):
    """One entry for each model of the sample file, with a list of its problems (empty if it is good)."""
    sample, sample_columns = _read_csv(sample_file)
    for column in ['Building'] + list(PARAMETERS):
        if column not in sample_columns:
            raise ValueError(f'{sample_file} has no column {column}.')
    results, result_columns = _read_csv(results_file)
    for column, words in ((ID_COLUMN, ['id']), (area_column, ['floor_area']), (wwr_column, ['wwr'])):
        if column not in result_columns:
            similar = [name for name in result_columns if any(word in name for word in words)]
            raise ValueError(
                f'{results_file} has no column {column}. Columns with a similar name: {similar or "none"}. '
                'Give the name with --area-column or --wwr-column.'
            )
    results_by_id = {int(float(row[ID_COLUMN])): row for row in results if _number(row[ID_COLUMN]) is not None}
    expected = {parameter: lookup_arguments(lookup_file, parameter) for parameter in PARAMETERS}

    entries = []
    for row in sample:
        entry = {
            'building_id': int(row['Building']),
            'building_type': row.get('building_type', ''),
            'building_area': row['building_area'],
            'window_wall_ratio': row['window_wall_ratio'],
            'area_result': None,
            'wwr_result': None,
            'problems': [],
        }
        entries.append(entry)
        for parameter in PARAMETERS:
            if row[parameter] not in expected[parameter]:
                entry['problems'].append(f'{parameter} {row[parameter]} has no lookup row')
        result = results_by_id.get(entry['building_id'])
        if result is None:
            entry['problems'].append('no result row')
            continue
        status = result.get(STATUS_COLUMN)
        if status is not None and status != 'Success':
            entry['problems'].append(f'status {status or "empty"}')
        entry['area_result'] = _number(result[area_column])
        entry['wwr_result'] = _number(result[wwr_column])
        for parameter, key, tolerance in (
            ('building_area', 'area_result', area_tolerance), ('window_wall_ratio', 'wwr_result', wwr_tolerance)
        ):
            want = expected[parameter].get(row[parameter])
            if entry[key] is None:
                entry['problems'].append(f'no {parameter} result')
            elif want is not None and abs(entry[key] - want) > tolerance:
                entry['problems'].append(f'{parameter} result {entry[key]:g} is not {want:g}')
    return entries


def parse_arguments(argv=None):
    parser = argparse.ArgumentParser(
        description='Compare the floor area and the window-to-wall ratio of the models of a run with the sample file'
    )
    parser.add_argument('sample_file', help='The sample file of the run, e.g. ../samples/crop-custom-sample-test.csv')
    parser.add_argument('results_file', help='The baseline results CSV of the run (results_up00.csv or .csv.gz)')
    parser.add_argument('--lookup-file', default=LOOKUP_FILE, help='Default: resources/options_lookup.tsv of this repository')
    parser.add_argument('--wwr-tolerance', type=float, default=WWR_TOLERANCE,
                        help=f'Permitted difference of the window-to-wall ratio (default {WWR_TOLERANCE})')
    parser.add_argument('--area-column', default=AREA_COLUMN, help=f'Results column of the floor area (default {AREA_COLUMN})')
    parser.add_argument('--wwr-column', default=WWR_COLUMN, help=f'Results column of the window-to-wall ratio (default {WWR_COLUMN})')
    return parser.parse_args(argv)


def main(argv=None):
    args = parse_arguments(argv)
    entries = check(
        args.sample_file, args.results_file, lookup_file=args.lookup_file, wwr_tolerance=args.wwr_tolerance,
        area_column=args.area_column, wwr_column=args.wwr_column
    )
    print(f'{"id":>6}  {"building type":<24} {"floor area":>12} {"result":>12}  {"WWR":>9} {"result":>8}  problems')
    for entry in entries:
        area = '' if entry['area_result'] is None else f'{entry["area_result"]:.0f}'
        wwr = '' if entry['wwr_result'] is None else f'{entry["wwr_result"]:.3f}'
        print(
            f'{entry["building_id"]:>6}  {entry["building_type"]:<24} {entry["building_area"]:>12} {area:>12}  '
            f'{entry["window_wall_ratio"]:>9} {wwr:>8}  {"; ".join(entry["problems"]) or "none"}'
        )
    bad = [entry for entry in entries if entry['problems']]
    print(f'{len(entries) - len(bad)} of {len(entries)} models have the floor area and the window-to-wall ratio of the sample file.')
    return 1 if bad else 0


if __name__ == '__main__':
    sys.exit(main())
