"""Every measure argument a run yml passes must exist in that measure's measure.xml.

buildstockbatch does not check this; OpenStudio fails each building at the end of its run with
"Could not find argument '<name>' in argument_map".
"""
import xml.etree.ElementTree as ET
from pathlib import Path

import pytest

yaml = pytest.importorskip('yaml')

REPO = Path(__file__).resolve().parents[2]
YMLS = sorted((REPO / 'ymls').glob('*.yml'))


def _measure_arguments(measure_dir_name):
    xml = REPO / 'measures' / measure_dir_name / 'measure.xml'
    assert xml.exists(), f'no measure.xml for {measure_dir_name}'
    return {a.findtext('name') for a in ET.parse(xml).getroot().iter('argument')}


@pytest.mark.parametrize('yml', YMLS, ids=[y.name for y in YMLS])
def test_reporting_measure_arguments_exist(yml):
    cfg = yaml.safe_load(yml.read_text())
    measures = cfg.get('workflow_generator', {}).get('args', {}).get('reporting_measures', [])
    unknown = [
        (m['measure_dir_name'], arg)
        for m in measures
        for arg in (m.get('arguments') or {})
        if arg not in _measure_arguments(m['measure_dir_name'])
    ]
    assert not unknown, f'{yml.name}: arguments not in measure.xml: {unknown}'
