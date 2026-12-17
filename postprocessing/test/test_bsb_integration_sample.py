"""The buildstockbatch integration sample must only use parameter|option pairs that options_lookup.tsv defines.

buildstockbatch rejects a sample with an unknown column before any simulation runs.
"""
import csv
from pathlib import Path

REPO = Path(__file__).resolve().parents[2]


def test_bsb_integration_sample_matches_options_lookup():
    options = {}
    with open(REPO / 'resources' / 'options_lookup.tsv', newline='') as f:
        for row in csv.reader(f, delimiter='\t'):
            if len(row) >= 2:
                options.setdefault(row[0], set()).add(row[1])

    with open(REPO / 'samples' / 'bsb-integration-test.csv', newline='') as f:
        rows = list(csv.DictReader(f))
    assert rows

    unknown_columns = [c for c in rows[0] if c != 'Building' and c not in options]
    assert not unknown_columns, f'columns not in options_lookup.tsv: {unknown_columns}'

    unknown_options = sorted(
        # A '*' option accepts any value, as in buildstockbatch's validate_buildstock_csv.
        {(c, v) for row in rows for c, v in row.items() if c != 'Building' and '*' not in options[c] and v not in options[c]}
    )
    assert not unknown_options, f'parameter|option pairs not in options_lookup.tsv: {unknown_options}'
