# ComStock™, Copyright (c) 2025 Alliance for Sustainable Energy, LLC. All rights reserved.
# See top level LICENSE.txt file for license terms.
"""Tests of run_local_models.py.

No test starts OpenStudio. The tests use a small made-up repository folder and a stand-in for
subprocess.run that writes the two files a model run gives: out.osw and run/data_point_out.json.
"""
import csv
import json
import subprocess
import zipfile
from pathlib import Path

import pytest

import check_drawn_values as chk
import run_local_models as rlm

REPO_DIR = Path(__file__).resolve().parents[2]
LOOKUP_FILE = REPO_DIR / 'resources' / 'options_lookup.tsv'
TEST_SAMPLE = REPO_DIR / 'samples' / 'crop-custom-sample-test.csv'

LOOKUP_ROWS = [
    'Parameter Name\tOption Name\tMeasure Dir\tMeasure Arg 1',
    'building_type\tstrip_mall\tcreate_custom_building_from_spec\tbuilding_type=StripMall',
    'county_id\tG01\tcreate_custom_building_from_spec\tweather_file_name=G01.epw',
    'county_id\tG02\tcreate_custom_building_from_spec\tweather_file_name=G02.epw',
    'county_id\tG03\tcreate_custom_building_from_spec\tweather_file_name=G03.epw',
]
SAMPLE_ROWS = [
    # Building, building_type, county_id, building_area, window_wall_ratio
    ['1', 'strip_mall', 'G01', '3500', '_1pct'],
    ['2', 'strip_mall', 'G02', '7500', '0.092'],
    ['5', 'strip_mall', 'G01', '3001_8000', '26_50pct'],
]
VALUES = {1: (3500.0, 0.0101), 2: (7500.0, 0.0895), 5: (5500.0, 0.3795)}  # floor area and WWR of the stand-in


def write_file(path, text=''):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(text, encoding='utf-8')
    return path


def write_sample(path, rows=SAMPLE_ROWS):
    with open(path, 'w', newline='', encoding='utf-8') as f:
        writer = csv.writer(f)
        writer.writerow(['Building', 'building_type', 'county_id', 'building_area', 'window_wall_ratio'])
        writer.writerows(rows)
    return path


@pytest.fixture
def repo(tmp_path):
    """A small repository folder with what the script reads."""
    repo = tmp_path / 'repo'
    write_file(repo / 'resources' / 'Gemfile', "gem 'tbd'\n")
    write_file(repo / 'resources' / 'options_lookup.tsv', '\n'.join(LOOKUP_ROWS) + '\n')
    write_file(repo / 'resources' / 'buildstock.rb', '# ruby\n')
    write_file(repo / 'resources' / 'measures' / 'a_measure' / 'measure.rb')
    write_file(repo / 'resources' / 'measures' / 'a_measure' / 'tests' / 'a_test.rb')
    write_file(repo / 'resources' / 'tests' / 'data.osm')
    for name, class_name in (('BuildExistingModel', 'BuildExistingModel'),
                             ('comstock_sensitivity_reports', 'ComStockSensitivityReports'),
                             ('qoi_report', 'QOIReport')):
        write_file(repo / 'measures' / name / 'measure.rb')
        write_file(repo / 'measures' / name / 'measure.xml', f'<measure><class_name>{class_name}</class_name></measure>')
        write_file(repo / 'measures' / name / 'tests' / 'a_test.rb')
    write_file(repo / '.custom_gems' / 'Gemfile', "gem 'tbd'\n")
    (repo / '.custom_gems' / 'ruby').mkdir()
    for stem in ('empty', 'G01', 'G02'):
        for extension in rlm.WEATHER_EXTENSIONS:
            write_file(repo / 'weather' / (stem + extension), stem)
    (repo / 'weather' / 'G02.stat').unlink()
    return repo


def stand_in(fail=(), silent=()):
    """A stand-in for subprocess.run. It records each command and writes the files of a model run."""
    calls = []

    def run(command, **kwargs):
        calls.append((command, kwargs))
        if command[1:] == ['--version']:
            return subprocess.CompletedProcess(command, 0, stdout='9.9.9+abc\n', stderr='')
        model_dir = Path(kwargs['cwd'])
        osw = json.loads((model_dir / 'in.osw').read_text(encoding='utf-8'))
        building_id = osw['steps'][0]['arguments']['building_id']
        if building_id in silent:
            return subprocess.CompletedProcess(command, 1)
        out = dict(osw, started_at='20261215T100000Z', completed_at='20261215T100100Z')
        if building_id in fail:
            out['completed_status'] = 'Fail'
            out['steps'][0]['result'] = {'step_result': 'Fail', 'step_errors': ['no lookup row']}
        else:
            out['completed_status'] = 'Success'
            out['steps'][0]['result'] = {'step_result': 'Success'}
            area, wwr = VALUES[building_id]
            data_point = {
                'BuildExistingModel': {
                    'building_id': building_id, 'create_custom_building_from_spec_total_bldg_floor_area': area,
                },
                'ComStockSensitivityReports': {'com_report_wwr': wwr},
                'not_a_measure': 'text',
            }
            write_file(model_dir / 'run' / 'data_point_out.json', json.dumps(data_point))
        write_file(model_dir / 'out.osw', json.dumps(out))
        return subprocess.CompletedProcess(command, 0)

    run.calls = calls
    return run


def read_results(path):
    with open(path, newline='', encoding='utf-8') as f:
        reader = csv.DictReader(f)
        return list(reader), reader.fieldnames


# --- names ---

def test_result_columns_are_the_columns_of_the_check_script():
    assert rlm.result_column(
        'BuildExistingModel.create_custom_building_from_spec_total_bldg_floor_area'
    ) == chk.AREA_COLUMN
    assert rlm.result_column('ComStockSensitivityReports.com_report_wwr') == chk.WWR_COLUMN
    assert rlm.result_column('SimulationOutputReport.total_site_energy_mbtu') == 'simulation_output_report.total_site_energy_mbtu'


def test_default_measures_are_in_the_repository_and_give_the_wwr_column():
    for measure in [rlm.BUILD_MEASURE] + rlm.DEFAULT_REPORTING_MEASURES:
        assert (REPO_DIR / 'measures' / measure / 'measure.rb').is_file()
    class_name = rlm.measure_class_name(REPO_DIR / 'measures' / 'comstock_sensitivity_reports')
    assert rlm.result_column(f'{class_name}.com_report_wwr') == chk.WWR_COLUMN


def test_model_name():
    assert rlm.model_name('7') == 'bldg0000007'
    assert rlm.model_name(1234567) == 'bldg1234567'


# --- sample and weather ---

def test_weather_files_of_sample(tmp_path, repo):
    rows = rlm.read_sample(write_sample(tmp_path / 'sample.csv'))
    assert rlm.weather_files_of_sample(rows, repo / 'resources' / 'options_lookup.tsv') == ['G01.epw', 'G02.epw']


def test_weather_files_of_the_test_sample_of_the_repository():
    rows = rlm.read_sample(TEST_SAMPLE)
    assert rlm.weather_files_of_sample(rows, LOOKUP_FILE) == [
        'G1800910.epw', 'G2600770.epw', 'G2601250.epw', 'G2601630.epw'
    ]


def test_sample_without_a_weather_file_is_an_error(tmp_path, repo):
    rows = rlm.read_sample(write_sample(tmp_path / 'sample.csv', [['1', 'strip_mall', 'G99', '3500', '_1pct']]))
    with pytest.raises(ValueError, match='weather file'):
        rlm.weather_files_of_sample(rows, repo / 'resources' / 'options_lookup.tsv')


@pytest.mark.parametrize('rows, message', [
    ([], 'no model'),
    ([['1', 'strip_mall', 'G01', '3500', '_1pct'], ['1', 'strip_mall', 'G02', '3500', '_1pct']], 'more than once'),
])
def test_bad_sample_is_an_error(tmp_path, rows, message):
    with pytest.raises(ValueError, match=message):
        rlm.read_sample(write_sample(tmp_path / 'sample.csv', rows))


def test_copy_weather_from_a_folder(tmp_path, repo):
    found, missing = rlm.copy_weather(repo / 'weather', ['G01.epw', 'G02.epw'], tmp_path / 'target')
    assert found == sorted(path.name for path in (tmp_path / 'target').iterdir())
    assert found == ['G01.ddy', 'G01.epw', 'G01.stat', 'G02.ddy', 'G02.epw', 'empty.ddy', 'empty.epw', 'empty.stat']
    assert missing == ['G02.stat']
    assert (tmp_path / 'target' / 'G01.epw').read_text(encoding='utf-8') == 'G01'


def test_copy_weather_from_a_zip_gives_the_files_of_the_folder(tmp_path, repo):
    with zipfile.ZipFile(tmp_path / 'weather.zip', 'w') as zf:
        for path in (repo / 'weather').iterdir():
            zf.write(path, f'folder/{path.name}')
        zf.writestr('folder/G77.epw', 'not needed')
    found, missing = rlm.copy_weather(tmp_path / 'weather.zip', ['G01.epw', 'G02.epw'], tmp_path / 'from_zip')
    rlm.copy_weather(repo / 'weather', ['G01.epw', 'G02.epw'], tmp_path / 'from_folder')
    assert missing == ['G02.stat']
    assert not (tmp_path / 'from_zip' / 'G77.epw').exists()
    for name in found:
        assert (tmp_path / 'from_zip' / name).read_bytes() == (tmp_path / 'from_folder' / name).read_bytes()


def test_copy_weather_without_an_epw_is_an_error(tmp_path, repo):
    with pytest.raises(FileNotFoundError, match='G03.epw'):
        rlm.copy_weather(repo / 'weather', ['G03.epw'], tmp_path / 'target')
    with pytest.raises(FileNotFoundError, match='not a folder or a zip'):
        rlm.copy_weather(tmp_path / 'nothing', ['G01.epw'], tmp_path / 'target2')


# --- workflow file and output folder ---

def test_make_osw(tmp_path):
    osw = rlm.make_osw('12', ['comstock_sensitivity_reports', 'qoi_report'], tmp_path / 'measures', tmp_path / 'weather')
    assert osw['id'] == 'bldg0000012up00'
    assert osw['steps'][0] == {
        'measure_dir_name': 'BuildExistingModel',
        'arguments': {'number_of_buildings_represented': 1, 'building_id': 12},
        'measure_type': 'ModelMeasure',
    }
    assert [step['measure_dir_name'] for step in osw['steps'][1:]] == ['comstock_sensitivity_reports', 'qoi_report']
    assert all(step['measure_type'] == 'ReportingMeasure' for step in osw['steps'][1:])
    assert osw['measure_paths'] == [(tmp_path / 'measures').as_posix()]
    assert osw['file_paths'] == [(tmp_path / 'weather').as_posix()]
    assert osw['weather_file'] == 'empty.epw'


def test_prepare_makes_what_the_models_read(tmp_path, repo):
    sample = write_sample(tmp_path / 'sample.csv')
    output = tmp_path / 'output'
    rows = rlm.prepare(sample, output, repo / 'weather', ['comstock_sensitivity_reports'], repo)
    assert [row['Building'] for row in rows] == ['1', '2', '5']
    assert (output / 'lib' / 'housing_characteristics' / 'buildstock.csv').read_bytes() == sample.read_bytes()
    assert (output / 'lib' / 'resources' / 'options_lookup.tsv').is_file()
    assert (output / 'lib' / 'resources' / 'measures' / 'a_measure' / 'measure.rb').is_file()
    assert sorted(path.name for path in (output / 'measures').iterdir()) == ['BuildExistingModel', 'comstock_sensitivity_reports']
    assert not list(output.rglob('tests'))
    assert (output / 'weather' / 'G02.epw').is_file()
    for building_id in (1, 2, 5):
        osw = json.loads((output / rlm.model_name(building_id) / 'in.osw').read_text(encoding='utf-8'))
        assert osw['steps'][0]['arguments']['building_id'] == building_id
        assert Path(osw['measure_paths'][0]) == output / 'measures'


def test_prepare_does_not_change_a_folder_that_exists(tmp_path, repo):
    sample = write_sample(tmp_path / 'sample.csv')
    output = tmp_path / 'output'
    write_file(output / 'old.txt', 'old')
    with pytest.raises(FileExistsError):
        rlm.prepare(sample, output, repo / 'weather', [], repo)
    assert [path.name for path in output.iterdir()] == ['old.txt']


def test_prepare_removes_its_folder_after_an_error(tmp_path, repo):
    sample = write_sample(tmp_path / 'sample.csv', [['1', 'strip_mall', 'G03', '3500', '_1pct']])
    with pytest.raises(FileNotFoundError, match='G03.epw'):
        rlm.prepare(sample, tmp_path / 'output', repo / 'weather', [], repo)
    assert not (tmp_path / 'output').exists()


def test_prepare_with_an_unknown_measure_is_an_error(tmp_path, repo):
    with pytest.raises(FileNotFoundError, match='no_measure'):
        rlm.prepare(write_sample(tmp_path / 'sample.csv'), tmp_path / 'output', repo / 'weather', ['no_measure'], repo)
    assert not (tmp_path / 'output').exists()


# --- gems ---

def test_check_gems(tmp_path, repo):
    gemfile = repo / 'resources' / 'Gemfile'
    rlm.check_gems(repo / '.custom_gems', gemfile)
    (repo / '.custom_gems' / 'Gemfile').write_bytes(b"gem 'tbd'\r\n")
    rlm.check_gems(repo / '.custom_gems', gemfile)  # only the line ending differs
    (repo / '.custom_gems' / 'Gemfile').write_text("gem 'tbd', '= 1'\n", encoding='utf-8')
    with pytest.raises(RuntimeError, match='not equal'):
        rlm.check_gems(repo / '.custom_gems', gemfile)
    with pytest.raises(FileNotFoundError, match='no installed gems'):
        rlm.check_gems(tmp_path / 'no_gems', gemfile)


# --- run ---

def test_run_models_writes_the_results_and_the_record(tmp_path, repo):
    sample = write_sample(tmp_path / 'sample.csv')
    output = tmp_path / 'output'
    run = stand_in(fail={2}, silent={5})
    results = rlm.run_models(sample, output, repo / 'weather', openstudio='os.exe', repo_dir=repo, jobs=2, run=run)
    assert [result['building_id'] for result in results] == [1, 2, 5]
    assert [result['completed_status'] for result in results] == ['Success', 'Fail', '']

    rows, columns = read_results(output / 'results.csv')
    assert columns[:len(rlm.FIRST_COLUMNS)] == rlm.FIRST_COLUMNS
    assert chk.AREA_COLUMN in columns and chk.WWR_COLUMN in columns
    assert 'build_existing_model.building_id' not in columns
    assert [row['building_id'] for row in rows] == ['1', '2', '5']
    assert float(rows[0][chk.AREA_COLUMN]) == 3500.0 and float(rows[0][chk.WWR_COLUMN]) == 0.0101
    assert rows[1][chk.AREA_COLUMN] == '' and 'no lookup row' in rows[1]['step_failures']
    assert rows[2]['completed_status'] == '' and rows[2]['started_at'] == ''

    record = json.loads((output / 'run_record.json').read_text(encoding='utf-8'))
    assert record['openstudio_version'] == '9.9.9+abc'
    assert record['models'] == 3 and record['models_completed'] == 1
    assert record['reporting_measures'] == ['comstock_sensitivity_reports']
    assert record['reporting_measure_classes'] == ['ComStockSensitivityReports']
    assert record['sample_file'] == 'sample.csv'


def test_run_models_uses_the_command_of_buildstockbatch(tmp_path, repo):
    run = stand_in()
    rlm.run_models(write_sample(tmp_path / 'sample.csv'), tmp_path / 'output', repo / 'weather',
                   openstudio='os.exe', repo_dir=repo, run=run)
    commands = [(command, kwargs) for command, kwargs in run.calls if command[1:] != ['--version']]
    assert len(commands) == 3
    gems = repo / '.custom_gems'
    for command, kwargs in commands:
        assert command == ['os.exe', '--bundle', str(gems / 'Gemfile'), '--bundle_path', str(gems),
                           '--bundle_without', 'test', 'run', '-w', 'in.osw', '--debug']
    assert sorted(Path(kwargs['cwd']).name for _, kwargs in commands) == ['bldg0000001', 'bldg0000002', 'bldg0000005']
    for model in ('bldg0000001', 'bldg0000002', 'bldg0000005'):
        assert (tmp_path / 'output' / model / 'openstudio_output.log').is_file()


def test_relative_folders_give_absolute_paths_to_openstudio(tmp_path, repo, monkeypatch):
    # OpenStudio reads a relative path of in.osw from the model folder, and each command runs in the model folder.
    sample = write_sample(tmp_path / 'sample.csv')
    (tmp_path / 'start').mkdir()
    monkeypatch.chdir(tmp_path / 'start')
    run = stand_in()
    rlm.run_models(sample, '../output', '../repo/weather', openstudio='os.exe', gems_dir='../repo/.custom_gems',
                   repo_dir='../repo', run=run)
    osw = json.loads((tmp_path / 'output' / 'bldg0000001' / 'in.osw').read_text(encoding='utf-8'))
    for path in osw['measure_paths'] + osw['file_paths']:
        assert Path(path).is_absolute()
    assert Path(osw['measure_paths'][0]) == tmp_path / 'output' / 'measures'
    assert Path(osw['file_paths'][0]) == tmp_path / 'output' / 'weather'
    command, kwargs = run.calls[-1]
    gems = (tmp_path / 'repo' / '.custom_gems').resolve()
    assert command[2] == str(gems / 'Gemfile') and command[4] == str(gems)
    assert Path(kwargs['cwd']).is_absolute()


def test_run_models_stops_before_the_output_folder_if_the_gems_are_missing(tmp_path, repo):
    (repo / '.custom_gems' / 'Gemfile').unlink()
    with pytest.raises(FileNotFoundError, match='no installed gems'):
        rlm.run_models(write_sample(tmp_path / 'sample.csv'), tmp_path / 'output', repo / 'weather',
                       openstudio='os.exe', repo_dir=repo, run=stand_in())
    assert not (tmp_path / 'output').exists()


def test_a_model_that_passes_the_time_limit_has_no_status(tmp_path, repo):
    def run(command, **kwargs):
        if command[1:] == ['--version']:
            return subprocess.CompletedProcess(command, 0, stdout='9.9.9', stderr='')
        raise subprocess.TimeoutExpired(command, kwargs['timeout'])

    sample = write_sample(tmp_path / 'sample.csv', SAMPLE_ROWS[:1])
    results = rlm.run_models(sample, tmp_path / 'output', repo / 'weather', openstudio='os.exe', repo_dir=repo,
                             minutes=3, run=run)
    assert results[0]['completed_status'] == ''
    log = (tmp_path / 'output' / 'bldg0000001' / 'openstudio_output.log').read_text(encoding='utf-8')
    assert 'Stopped after 3 minutes' in log


def test_results_file_is_good_for_the_check_script(tmp_path, repo):
    sample = write_sample(tmp_path / 'sample.csv')
    rlm.run_models(sample, tmp_path / 'output', repo / 'weather', openstudio='os.exe', repo_dir=repo, run=stand_in())
    entries = chk.check(sample, tmp_path / 'output' / 'results.csv', lookup_file=LOOKUP_FILE)
    assert [entry['building_id'] for entry in entries] == [1, 2, 5]
    assert [entry['problems'] for entry in entries] == [[], [], []]


def test_main_reports_an_error_and_gives_exit_code_1(tmp_path, capsys):
    code = rlm.main([str(tmp_path / 'no_sample.csv'), '--output', str(tmp_path / 'output'),
                     '--gems', str(tmp_path / 'no_gems')])
    assert code == 1
    assert 'Error:' in capsys.readouterr().err
    assert not (tmp_path / 'output').exists()
