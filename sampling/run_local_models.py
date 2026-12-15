# ComStock™, Copyright (c) 2025 Alliance for Sustainable Energy, LLC. All rights reserved.
# See top level LICENSE.txt file for license terms.
"""Build and simulate the models of a sample file with the OpenStudio CLI, without buildstockbatch.

This is for a test of a few baseline models on a local computer. For each model of the sample file
the script writes a workflow file with the steps that buildstockbatch writes (BuildExistingModel,
then the reporting measures) and runs it with the command that buildstockbatch uses. It needs
OpenStudio and the custom gems, but not buildstockbatch, symbolic links or an administrator right.
Run it from the sampling folder:

    python run_local_models.py <sample file> --output <new folder> --weather <folder or zip>

It does not do the rest of buildstockbatch: it does not check the sample file against
options_lookup.tsv before the run (BuildExistingModel stops a model that has a value with no lookup
row), it applies no upgrade, and it writes no timeseries.

The output folder gets:

    lib/, measures/, weather/   what the models read: a copy of resources/ (without the tests
                                folders), the sample file as buildstock.csv, the measures of the
                                workflow, and the weather files of the models
    bldg0000001/ ...            one folder for each model: in.osw, out.osw, openstudio_output.log, run/
    results.csv                 one row for each model, with the column names of a buildstockbatch
                                results file
    run_record.json             the commit, the OpenStudio version, the sample file and the model count

The exit code is 1 if a model did not complete. Uses the standard library only.
"""
import argparse
import concurrent.futures
import csv
import datetime
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import time
import zipfile
from pathlib import Path

REPO_DIR = Path(__file__).resolve().parents[1]
BUILD_MEASURE = 'BuildExistingModel'
DEFAULT_REPORTING_MEASURES = ['comstock_sensitivity_reports']
WEATHER_ARGUMENT = 'weather_file_name='
EMPTY_WEATHER = 'empty.epw'  # the weather file of the workflow file; the model gets its own from the lookup
WEATHER_EXTENSIONS = ['.epw', '.ddy', '.stat']
FIRST_COLUMNS = ['building_id', 'started_at', 'completed_at', 'completed_status', 'run_seconds', 'step_failures']
DEFAULT_JOBS = 4
DEFAULT_MINUTES = 60


def result_column(name):
    """The column name that buildstockbatch gives a result (to_camelcase in its postprocessing.py)."""
    name = re.sub('(.)([A-Z][a-z]+)', r'\1_\2', name)
    return re.sub('([a-z0-9])([A-Z])', r'\1_\2', name).lower()


def read_sample(sample_file):
    with open(sample_file, newline='', encoding='utf-8') as f:
        reader = csv.DictReader(f)
        rows = list(reader)
        columns = reader.fieldnames or []
    if 'Building' not in columns:
        raise ValueError(f'{sample_file} has no column Building.')
    if not rows:
        raise ValueError(f'{sample_file} has no model.')
    ids = [int(row['Building']) for row in rows]
    if len(set(ids)) != len(ids):
        raise ValueError(f'{sample_file} has a building ID more than once.')
    return rows


def weather_files_of_sample(rows, lookup_file):
    """The .epw names that the lookup file gives for the values of the sample, in sorted order."""
    names_by_option = {}
    with open(lookup_file, newline='', encoding='utf-8') as f:
        for row in csv.reader(f, delimiter='\t', quoting=csv.QUOTE_NONE):
            for field in row[3:]:
                if field.startswith(WEATHER_ARGUMENT) and len(field) > len(WEATHER_ARGUMENT):
                    names_by_option[(row[0], row[1])] = field[len(WEATHER_ARGUMENT):]
    names = set()
    for row in rows:
        for parameter, option in row.items():
            if (parameter, option) in names_by_option:
                names.add(names_by_option[(parameter, option)])
    if not names:
        raise ValueError(f'No value of the sample file has a weather file in {lookup_file}.')
    return sorted(names)


def copy_weather(weather, names, target_dir):
    """Copy the weather files of the models, with their .ddy and .stat files, from a folder or a zip."""
    weather = Path(weather)
    wanted = [EMPTY_WEATHER] + [name for name in names if name != EMPTY_WEATHER]
    files = [Path(name).with_suffix(extension).name for name in wanted for extension in WEATHER_EXTENSIONS]
    target_dir.mkdir(parents=True)
    found = set()
    if weather.is_dir():
        for name in files:
            if (weather / name).is_file():
                shutil.copyfile(weather / name, target_dir / name)
                found.add(name)
    elif weather.is_file():
        with zipfile.ZipFile(weather) as zf:
            members = {Path(info.filename).name: info for info in zf.infolist() if not info.is_dir()}
            for name in files:
                if name in members:
                    with zf.open(members[name]) as source, open(target_dir / name, 'wb') as target:
                        shutil.copyfileobj(source, target)
                    found.add(name)
    else:
        raise FileNotFoundError(f'{weather} is not a folder or a zip file of weather files.')
    missing = [name for name in files if name not in found]
    missing_epw = [name for name in missing if name.endswith('.epw')]
    if missing_epw:
        raise FileNotFoundError(f'{weather} does not have {", ".join(missing_epw)}.')
    return sorted(found), missing


def check_gems(gems_dir, gemfile):
    """The custom gems must be installed from the present Gemfile."""
    install = (
        'Install the gems as AGENTS.md describes ("Ruby measures"): copy resources/Gemfile to '
        '.custom_gems/Gemfile and run "bundle _2.4.10_ install" with the three BUNDLE variables.'
    )
    copied = Path(gems_dir) / 'Gemfile'
    if not copied.is_file() or not (Path(gems_dir) / 'ruby').is_dir():
        raise FileNotFoundError(f'{gems_dir} has no installed gems. {install}')
    if copied.read_bytes().replace(b'\r\n', b'\n') != Path(gemfile).read_bytes().replace(b'\r\n', b'\n'):
        raise RuntimeError(f'{copied} is not equal to {gemfile}. {install}')


def openstudio_version(openstudio, run=subprocess.run):
    try:
        done = run([str(openstudio), '--version'], capture_output=True, text=True, check=True, timeout=120)
    except (OSError, subprocess.SubprocessError) as error:
        raise RuntimeError(f'"{openstudio} --version" did not run ({error}). Give the program with --openstudio.')
    return done.stdout.strip()


def measure_class_name(measure_dir):
    text = (Path(measure_dir) / 'measure.xml').read_text(encoding='utf-8')
    found = re.search(r'<class_name>\s*([^<\s]+)\s*</class_name>', text)
    if not found:
        raise ValueError(f'{measure_dir}/measure.xml has no class_name.')
    return found.group(1)


def make_osw(building_id, reporting_measures, measures_dir, weather_dir):
    """The workflow file of one baseline model, as the commercial_default generator of buildstockbatch
    writes it. The paths are absolute, because the model folder has no links to the folders."""
    steps = [{
        'measure_dir_name': BUILD_MEASURE,
        'arguments': {'number_of_buildings_represented': 1, 'building_id': int(building_id)},
        'measure_type': 'ModelMeasure',
    }]
    for measure in reporting_measures:
        steps.append({'measure_dir_name': measure, 'arguments': {}, 'measure_type': 'ReportingMeasure'})
    return {
        'id': model_name(building_id) + 'up00',
        'steps': steps,
        'created_at': datetime.datetime.now().isoformat(),
        'measure_paths': [Path(measures_dir).as_posix()],
        'file_paths': [Path(weather_dir).as_posix()],
        'weather_file': EMPTY_WEATHER,
    }


def model_name(building_id):
    return f'bldg{int(building_id):07d}'


def prepare(sample_file, output_dir, weather, reporting_measures, repo_dir=REPO_DIR):
    """Make the output folder with all that the models read. Returns the rows of the sample file."""
    # Absolute, because OpenStudio reads a relative path of a workflow file from the folder of that file.
    repo_dir, output_dir = Path(repo_dir).resolve(), Path(output_dir).resolve()
    rows = read_sample(sample_file)
    for measure in [BUILD_MEASURE] + list(reporting_measures):
        if not (repo_dir / 'measures' / measure / 'measure.rb').is_file():
            raise FileNotFoundError(f'{repo_dir / "measures" / measure} is not a measure.')
    names = weather_files_of_sample(rows, repo_dir / 'resources' / 'options_lookup.tsv')
    if output_dir.exists():
        raise FileExistsError(f'{output_dir} exists. Give a new folder: a run does not change an old one.')
    output_dir.mkdir(parents=True)
    try:
        no_tests = shutil.ignore_patterns('tests')
        shutil.copytree(repo_dir / 'resources', output_dir / 'lib' / 'resources', ignore=no_tests)
        characteristics_dir = output_dir / 'lib' / 'housing_characteristics'
        characteristics_dir.mkdir()
        shutil.copyfile(sample_file, characteristics_dir / 'buildstock.csv')
        for measure in [BUILD_MEASURE] + list(reporting_measures):
            shutil.copytree(repo_dir / 'measures' / measure, output_dir / 'measures' / measure, ignore=no_tests)
        _, missing = copy_weather(weather, names, output_dir / 'weather')
        if missing:
            print(f'Not in {weather} (a model can need them): {", ".join(missing)}')
        for row in rows:
            model_dir = output_dir / model_name(row['Building'])
            model_dir.mkdir()
            osw = make_osw(row['Building'], reporting_measures, output_dir / 'measures', output_dir / 'weather')
            (model_dir / 'in.osw').write_text(json.dumps(osw, indent=4), encoding='utf-8')
    except BaseException:
        shutil.rmtree(output_dir, ignore_errors=True)  # this call made the folder, so it can remove it
        raise
    return rows


def run_model(model_dir, openstudio, gems_dir, minutes, run=subprocess.run):
    """Run the workflow of one model with the command of buildstockbatch. Returns the seconds it took."""
    command = [
        str(openstudio), '--bundle', str(Path(gems_dir) / 'Gemfile'), '--bundle_path', str(gems_dir),
        '--bundle_without', 'test', 'run', '-w', 'in.osw', '--debug',
    ]
    start = time.monotonic()
    with open(Path(model_dir) / 'openstudio_output.log', 'w', encoding='utf-8') as log:
        try:
            run(command, cwd=str(model_dir), stdout=log, stderr=subprocess.STDOUT, timeout=minutes * 60)
        except subprocess.TimeoutExpired:
            log.write(f'\nStopped after {minutes} minutes.\n')
        except OSError as error:
            log.write(f'\nThe command did not start: {error}\n')
    return round(time.monotonic() - start, 1)


def _read_json(path):
    try:
        with open(path, encoding='utf-8') as f:
            return json.load(f)
    except (OSError, json.JSONDecodeError):
        return None


def collect(model_dir, building_id):
    """The results of one model: the status of out.osw and each value of run/data_point_out.json."""
    result = {'building_id': int(building_id), 'completed_status': ''}
    out_osw = _read_json(Path(model_dir) / 'out.osw')
    if isinstance(out_osw, dict):
        for key in ('started_at', 'completed_at', 'completed_status'):
            result[key] = out_osw.get(key) or ''
        failures = []
        for step in out_osw.get('steps', []):
            step_result = step.get('result') or {}
            if step_result.get('step_result', 'Success') != 'Success':
                failures.append({
                    'measure_dir_name': step.get('measure_dir_name'), 'step_errors': step_result.get('step_errors')
                })
        if failures:
            result['step_failures'] = json.dumps(failures)
    data_point = _read_json(Path(model_dir) / 'run' / 'data_point_out.json')
    if isinstance(data_point, dict):
        for measure, values in data_point.items():
            if isinstance(values, dict):
                for key, value in values.items():
                    column = result_column(f'{measure}.{key}')
                    if column != 'build_existing_model.building_id':
                        result[column] = value
    return result


def write_results(results, results_file):
    others = sorted({column for result in results for column in result} - set(FIRST_COLUMNS))
    with open(results_file, 'w', newline='', encoding='utf-8') as f:
        writer = csv.DictWriter(f, fieldnames=FIRST_COLUMNS + others, restval='')
        writer.writeheader()
        writer.writerows(sorted(results, key=lambda result: result['building_id']))


def _git(repo_dir, *arguments):
    try:
        done = subprocess.run(['git', '-C', str(repo_dir)] + list(arguments), capture_output=True, text=True, check=True)
    except (OSError, subprocess.SubprocessError):
        return None
    return done.stdout.strip()


def run_models(sample_file, output_dir, weather, reporting_measures=None, openstudio=None, gems_dir=None,
               jobs=DEFAULT_JOBS, minutes=DEFAULT_MINUTES, repo_dir=REPO_DIR, run=subprocess.run):
    """Build and simulate each model of the sample file. Returns one result for each model."""
    # Absolute paths, because each model runs in its own folder.
    repo_dir, output_dir = Path(repo_dir).resolve(), Path(output_dir).resolve()
    reporting_measures = list(DEFAULT_REPORTING_MEASURES if reporting_measures is None else reporting_measures)
    openstudio = str(openstudio or os.environ.get('OPENSTUDIO_EXE', 'openstudio'))
    found = shutil.which(openstudio)
    if found:
        openstudio = str(Path(found).resolve())
    gems_dir = Path(gems_dir or repo_dir / '.custom_gems').resolve()
    check_gems(gems_dir, repo_dir / 'resources' / 'Gemfile')
    version = openstudio_version(openstudio, run)
    rows = prepare(sample_file, output_dir, weather, reporting_measures, repo_dir)

    def one_model(row):
        model_dir = output_dir / model_name(row['Building'])
        seconds = run_model(model_dir, openstudio, gems_dir, minutes, run)
        result = collect(model_dir, row['Building'])
        result['run_seconds'] = seconds
        print(f'{model_name(row["Building"])}: {result["completed_status"] or "no status"} in {seconds:.0f} s', flush=True)
        return result

    with concurrent.futures.ThreadPoolExecutor(max_workers=max(1, jobs)) as pool:
        results = list(pool.map(one_model, rows))
    write_results(results, output_dir / 'results.csv')

    status = _git(repo_dir, 'status', '--porcelain')
    record = {
        'script_commit': _git(repo_dir, 'rev-parse', 'HEAD'),
        'script_commit_has_changes': None if status is None else bool(status),
        'openstudio_version': version,
        'created_utc': datetime.datetime.now(datetime.timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ'),
        'sample_file': Path(sample_file).name,
        'sample_sha256': hashlib.sha256(Path(sample_file).read_bytes()).hexdigest(),
        'reporting_measures': reporting_measures,
        'reporting_measure_classes': [
            measure_class_name(output_dir / 'measures' / measure) for measure in reporting_measures
        ],
        'models': len(results),
        'models_completed': sum(result['completed_status'] == 'Success' for result in results),
    }
    (output_dir / 'run_record.json').write_text(json.dumps(record, indent=2) + '\n', encoding='utf-8')
    return results


def parse_arguments(argv=None):
    parser = argparse.ArgumentParser(
        description='Build and simulate the models of a sample file with the OpenStudio CLI, without buildstockbatch'
    )
    parser.add_argument('sample_file', help='The sample file, e.g. ../samples/crop-custom-sample-test.csv')
    parser.add_argument('--output', required=True, help='The output folder. It must not exist.')
    parser.add_argument('--weather', default=str(REPO_DIR / 'weather'),
                        help='A folder or a zip file with the weather files (default: the weather folder of this repository)')
    parser.add_argument('--reporting-measure', action='append', dest='reporting_measures', metavar='NAME',
                        help='A folder name in measures/. Give it once for each measure. '
                             f'Default: {" ".join(DEFAULT_REPORTING_MEASURES)}')
    parser.add_argument('--openstudio', help='The OpenStudio program (default: OPENSTUDIO_EXE, or openstudio)')
    parser.add_argument('--gems', help='The folder of the installed custom gems (default: .custom_gems of this repository)')
    parser.add_argument('--jobs', type=int, default=DEFAULT_JOBS, help=f'Models that run at one time (default {DEFAULT_JOBS})')
    parser.add_argument('--minutes', type=int, default=DEFAULT_MINUTES,
                        help=f'Stop a model after this number of minutes (default {DEFAULT_MINUTES})')
    return parser.parse_args(argv)


def main(argv=None):
    args = parse_arguments(argv)
    try:
        results = run_models(
            args.sample_file, args.output, args.weather, reporting_measures=args.reporting_measures,
            openstudio=args.openstudio, gems_dir=args.gems, jobs=args.jobs, minutes=args.minutes,
        )
    except (OSError, RuntimeError, ValueError) as error:
        print(f'Error: {error}', file=sys.stderr)
        return 1
    completed = sum(result['completed_status'] == 'Success' for result in results)
    print(f'{completed} of {len(results)} models completed. Results: {Path(args.output) / "results.csv"}')
    return 0 if completed == len(results) else 1


if __name__ == '__main__':
    sys.exit(main())
