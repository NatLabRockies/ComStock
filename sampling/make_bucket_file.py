# ComStock™, Copyright (c) 2025 Alliance for Sustainable Energy, LLC. All rights reserved.
# See top level LICENSE.txt file for license terms.
"""Make a bucket definition file with a chosen number of models for each segment.

The bucket definition files of ComStock have 1 or 12 rows for each segment. A CROP run can need
another count, or only some building types: the pilot has 24 models for each small_office segment.
The script reads a test bucket definition file (one row for each segment), keeps the segments of
the given building types, and writes each one the given number of times:

    python make_bucket_file.py sample_input_20260919-1409_8634.csv --building-type small_office \
        --per-segment 24 --output output-buildstocks/crop_pilot_bucket_small_office_24x950.csv

The rows of one segment are adjacent and the segments keep their order, as in the production
bucket definition file. Building is numbered from 0. For tsv_sampling.py, n_samples is the row
count of the new file, and n_buckets is a number that divides it (the count for each segment does).
The script does not overwrite a file. Uses the standard library only.
"""
import argparse
import csv
import sys

ID_COLUMN = 'Building'
TYPE_COLUMN = 'building_type'


def bucket_rows(source_rows, columns, building_types, per_segment):
    """The rows of the new file, without the Building number: each segment `per_segment` times."""
    if per_segment < 1:
        raise ValueError('The number of models for each segment must be 1 or more')
    segment_columns = [column for column in columns if column != ID_COLUMN]
    known_types = {row[TYPE_COLUMN] for row in source_rows}
    for building_type in building_types or []:
        if building_type not in known_types:
            raise ValueError(f'The file has no building type {building_type}: {", ".join(sorted(known_types))}')
    segments = []
    seen = set()
    for row in source_rows:
        if building_types and row[TYPE_COLUMN] not in building_types:
            continue
        segment = tuple(row[column] for column in segment_columns)
        if segment in seen:
            raise ValueError(f'The file has more than one row for the segment {segment}: give a test bucket '
                             'definition file, with one row for each segment')
        seen.add(segment)
        segments.append(segment)
    return [list(segment) for segment in segments for _ in range(per_segment)]


def make_bucket_file(source, output, building_types, per_segment):
    """Write the new bucket definition file and return (segments, rows)."""
    with open(source, newline='', encoding='utf-8') as f:
        reader = csv.DictReader(f)
        columns = reader.fieldnames or []
        for column in (ID_COLUMN, TYPE_COLUMN):
            if column not in columns:
                raise ValueError(f'{source} has no column {column}')
        source_rows = list(reader)
    rows = bucket_rows(source_rows, columns, building_types, per_segment)
    with open(output, 'x', newline='', encoding='utf-8') as f:
        writer = csv.writer(f, lineterminator='\n')
        writer.writerow(columns)
        for number, row in enumerate(rows):
            values = iter(row)
            writer.writerow([number if column == ID_COLUMN else next(values) for column in columns])
    return len(rows) // per_segment, len(rows)


def main(argv=None):
    parser = argparse.ArgumentParser(description='Make a bucket definition file with N models for each segment')
    parser.add_argument('source', help='Test bucket definition file, e.g. sample_input_20260919-1409_8634.csv')
    parser.add_argument('--building-type', action='append', dest='building_types',
                        help='Value of the column building_type, e.g. small_office. Give it again for more '
                             'types. Default: each building type of the file.')
    parser.add_argument('--per-segment', type=int, required=True, help='Number of models for each segment')
    parser.add_argument('--output', required=True, help='The new bucket definition file. It must not exist.')
    args = parser.parse_args(argv)
    try:
        segments, rows = make_bucket_file(args.source, args.output, args.building_types, args.per_segment)
    except (ValueError, OSError) as error:
        print(f'Error: {error}', file=sys.stderr)
        return 1
    print(f'{segments} segments x {args.per_segment} = {rows} rows -> {args.output}')
    print(f'Sampler: python tsv_sampling.py <tsv_version> <sim_year> {rows} {args.per_segment} <hvac_sizing> -r -p {args.output}')
    return 0


if __name__ == '__main__':
    sys.exit(main())
