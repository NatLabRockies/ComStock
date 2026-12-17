"""The buildstockbatch integration sample must only use parameter|option pairs that options_lookup.tsv defines.

buildstockbatch rejects a sample with an unknown column before any simulation runs.
"""
import ast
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


def _sampled_parameters():
    # Read TSV_ARRAYS from the sampler's source so the test needs neither pandas nor buildstockbatch.
    tree = ast.parse((REPO / 'sampling' / 'tsv_sampling.py').read_text())
    for node in ast.walk(tree):
        if isinstance(node, ast.Assign) and any(getattr(t, 'id', None) == 'TSV_ARRAYS' for t in node.targets):
            return {p for group in ast.literal_eval(node.value) for p in group}
    raise AssertionError('TSV_ARRAYS not found in sampling/tsv_sampling.py')


def test_bsb_integration_sample_has_every_sampled_parameter():
    # A sample missing a parameter the sampler now draws passes buildstockbatch validation but fails every
    # building in BuildExistingModel (e.g. refrigeration_technology_level -> refrigeration_template).
    with open(REPO / 'samples' / 'bsb-integration-test.csv', newline='') as f:
        columns = set(next(csv.reader(f)))
    missing = sorted(_sampled_parameters() - columns)
    assert not missing, f'sample is missing parameters that sampling/tsv_sampling.py draws: {missing}'
