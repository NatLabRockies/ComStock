# ComStock™, Copyright (c) 2025 Alliance for Sustainable Energy, LLC. All rights reserved.
# See top level LICENSE.txt file for license terms.
"""Uploading a release's building energy models (comstockpostproc.model_transfer), against fake run folders
and a folder standing in for S3. No Slurm, no AWS.

Pins: the models mirror the published dataset, one per row of its metadata files with weight: the row's
own simulation's model where it succeeded, and the building's baseline model, byte for byte, where the
dataset gives the row the baseline's results (the upgrade did not apply, or its simulation failed); a
published applicability that does not match the run is a problem; each model goes up once, gzipped, under
upgrade=N/bldgNNNNNNN-upN.osm.gz (the upgrade ID unpadded; a key with a padded one is not a model); a second
pass reads no tar; a stopped pass carries on; refused keys stop
the transfer before any tar is read; the verification fails on a missing, changed or unexpected model, on one
no logged pass compared with its tar (which the next pass reads again), on a row of the dataset in no run and
on a plan problem; in a job array, task i handles run i and one task verifies the release.
"""
import functools
import gzip
import hashlib
import io
import json
import os
import shutil
import tarfile
import zipfile

import botocore.exceptions
import polars as pl
import pytest

from comstockpostproc import kestrel
from comstockpostproc import model_transfer as mt

BUCKET = 'test-bucket'
RELEASE = f's3://{BUCKET}/release_x'
DESTINATION = f'{RELEASE}/building_energy_models/'
METADATA = f'{RELEASE}/metadata/upgrade0_agg_basic.parquet'


# ---- A folder standing in for S3 -------------------------------------------------------------------------
def _client_error(code):
    return botocore.exceptions.ClientError({'Error': {'Code': code, 'Message': code}}, 'Test')


class DirStore:
    """S3Store's calls on a local folder: <root>/<bucket>/<key>. ETags are MD5s, as with SSE-S3."""

    def __init__(self, root, fail_put=None, public=True):
        self.root, self.fail_put, self.public = str(root), fail_put, public

    def _path(self, bucket, key):
        return os.path.join(self.root, bucket, *key.split('/'))

    def identity(self):
        return 'account 000000000000, user/test'

    def get_object(self, bucket, key):
        try:
            with open(self._path(bucket, key), 'rb') as f:
                return f.read()
        except FileNotFoundError:
            raise _client_error('NoSuchKey') from None

    def put_object(self, bucket, key, body, md5):
        if self.fail_put:
            raise _client_error(self.fail_put)
        body = bytes(body)
        assert hashlib.md5(body).digest() == md5
        path = self._path(bucket, key)
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path + f'.{os.getpid()}.part', 'wb') as f:
            f.write(body)
        os.replace(path + f'.{os.getpid()}.part', path)
        return hashlib.md5(body).hexdigest()

    def head_object(self, bucket, key):
        try:
            data = self.get_object(bucket, key)
        except botocore.exceptions.ClientError:
            return None
        return len(data), hashlib.md5(data).hexdigest()

    def public_head(self, bucket, key):
        return None if self.public else 'AccessDenied'

    def list_objects(self, bucket, prefix):
        top = os.path.join(self.root, bucket)
        keys = []
        for folder, _, files in os.walk(top):
            for name in files:
                key = os.path.relpath(os.path.join(folder, name), top).replace(os.sep, '/')
                if key.startswith(prefix) and not key.endswith('.part'):
                    keys.append(key)
        for key in sorted(keys):
            data = self.get_object(bucket, key)
            yield key, len(data), hashlib.md5(data).hexdigest()

    def list_folder(self, bucket, prefix):
        folders, files = set(), []
        for key, size, etag in self.list_objects(bucket, prefix):
            rest = key[len(prefix):]
            if '/' in rest:
                folders.add(prefix + rest.split('/', 1)[0] + '/')
            else:
                files.append((key, size, etag))
        return sorted(folders), files

    def read_parquet(self, bucket, key, columns):
        try:
            data = self.get_object(bucket, key)
        except botocore.exceptions.ClientError:
            raise FileNotFoundError(f's3://{bucket}/{key}') from None
        # through the ranged reads that S3Store.read_parquet makes
        return mt._parquet_columns(mt._RangeFile(lambda first, last: data[first:last + 1], len(data)), columns)


def _put(store, url, data):
    bucket, _, key = url[len('s3://'):].partition('/')
    store.put_object(bucket, key, data, hashlib.md5(data).digest())


def _objects(store, prefix='release_x/building_energy_models/'):
    return {k[len(prefix):]: store.get_object(BUCKET, k) for k, _, _ in store.list_objects(BUCKET, prefix)}


# ---- Fake runs -------------------------------------------------------------------------------------------
def _osm(bldg_id, upgrade):
    head = f'OS:Version,\n  {{{bldg_id:07d}-{upgrade}}};\n'
    return (head + f'! building {bldg_id}, upgrade {upgrade}\n' * 300).encode()


def _data_point(osm, compression=zipfile.ZIP_DEFLATED):
    buf = io.BytesIO()
    with zipfile.ZipFile(buf, 'w', compression=compression) as zf:
        zf.writestr('out.osw', '{"completed_status": "Success"}')
        if osm is not None:
            zf.writestr('in.osm', osm)
        zf.writestr('run.log', 'x' * 500)
    return buf.getvalue()


def make_run(root, name, sims, jobs=2, archives=None):
    """A buildstockbatch output folder. sims: {(bldg_id, upgrade): status}; archives: {(bldg_id, upgrade):
    data_point.zip bytes, or None for none}, else every simulation but a failed one has a model."""
    folder = os.path.join(root, name)
    out = os.path.join(folder, 'results', 'simulation_output')
    os.makedirs(out)
    archives = archives or {}
    keys = sorted(sims)
    for job in range(1, jobs + 1):
        mine = keys[job - 1::jobs]
        with open(os.path.join(folder, f'job{job:03d}.json'), 'w') as f:
            json.dump({'job_num': job, 'n_datapoints': len(mine),
                       'batch': [[b, None if u == 0 else u - 1] for b, u in mine]}, f)
        with tarfile.open(os.path.join(out, f'simulations_job{job}.tar.gz'), 'w:gz') as tar:
            for b, u in mine:
                base = f'./up{u:02d}/bldg{b:07d}'
                for name_, data in ((f'{base}/run/results.json', b'{}'),
                                    (f'{base}/run/data_point.zip', archives.get((b, u), _data_point(_osm(b, u))))):
                    if data is None or (name_.endswith('.zip') and sims[(b, u)] == 'Fail' and (b, u) not in archives):
                        continue
                    info = tarfile.TarInfo(name_)
                    info.size = len(data)
                    tar.addfile(info, io.BytesIO(data))
    parquet = os.path.join(folder, 'results', 'parquet')
    for upgrade in sorted({u for _, u in keys}):
        rows = [(b, sims[(b, u)]) for b, u in keys if u == upgrade]
        df = pl.DataFrame({'building_id': [b for b, _ in rows], 'completed_status': [s for _, s in rows]})
        if upgrade == 0:
            df = df.with_columns(pl.lit(None, pl.Int64).alias('apply_upgrade.applicable'))
            path = os.path.join(parquet, 'baseline', 'results_up00.parquet')
        else:
            df = df.with_columns((pl.col('completed_status') != 'Invalid').alias('apply_upgrade.applicable'))
            path = os.path.join(parquet, 'upgrades', f'upgrade={upgrade}', f'results_up{upgrade:02d}.parquet')
        os.makedirs(os.path.dirname(path), exist_ok=True)
        df.write_parquet(path)
    return folder


# The published dataset: building 2 has two rows, 5 has weight 0, 6 is not listed. The rows of BASELINE_ROWS
# hold the baseline's results (the upgrade did not apply, or its simulation failed), so their applicability
# is False, as postprocessing publishes it.
META_BLDGS = [1, 2, 2, 3, 4, 5, 7, 8]
META_WEIGHTS = [1.5, 2.0, 1.0, 3.0, 1.0, 0.0, 2.0, 2.0]
BASELINE_ROWS = {(2, 2), (3, 2), (4, 1)}


def _metadata(upgrade):
    return pl.DataFrame({'bldg_id': META_BLDGS, 'weight': META_WEIGHTS,
                         'applicability': [(b, upgrade) not in BASELINE_ROWS for b in META_BLDGS]})


def _put_metadata(store, upgrade, df):
    buf = io.BytesIO()
    df.write_parquet(buf)
    _put(store, METADATA.replace('upgrade0_', f'upgrade{upgrade}_'), buf.getvalue())


@pytest.fixture
def release(tmp_path):
    """Two runs, the release metadata on 'S3', and the store. Run A: buildings 1-6, upgrades 0-3; run B:
    buildings 7-8, upgrades 0-2. The release: buildings 1-4 and 7-8, upgrades 0-2 (there is no upgrade3
    file)."""
    store = DirStore(tmp_path / 's3')
    sims_a = {(b, u): 'Success' for b in range(1, 7) for u in range(4)}
    sims_a[(2, 2)] = 'Invalid'   # did not apply: the row gets building 2's baseline model
    sims_a[(3, 2)] = 'Invalid'   # did not apply, and its own archive has no in.osm, which is not needed
    sims_a[(4, 1)] = 'Fail'      # failed, with no archive: the row gets building 4's baseline model
    run_a = make_run(tmp_path / 'runs', 'run_a', sims_a, archives={(3, 2): _data_point(None)})
    sims_b = {(b, u): 'Success' for b in (7, 8) for u in range(3)}
    run_b = make_run(tmp_path / 'runs', 'run_b', sims_b, jobs=1)
    for upgrade in range(3):
        _put_metadata(store, upgrade, _metadata(upgrade))
    return dict(store=store, runs=[run_a, run_b], logs=str(tmp_path / 'logs'), tmp=tmp_path)


def _transfer(release, **kwargs):
    kwargs.setdefault('mode', 'transfer')
    kwargs.setdefault('tar_workers', 1)
    kwargs.setdefault('decompressor', 'python')
    store = kwargs.pop('store', release['store'])
    return mt.transfer_models_to_s3(kwargs.pop('runs', release['runs']), DESTINATION, METADATA,
                                    log_dir=release['logs'], store_factory=lambda: store, **kwargs)


def _json(*parts):
    with open(os.path.join(*parts), encoding='utf-8') as f:
        return json.load(f)


def _plan(release, run='run_a'):
    plan = pl.read_parquet(os.path.join(release['logs'], run, 'plan.parquet'))
    return {(r['bldg_id'], r['upgrade']): r for r in plan.iter_rows(named=True)}


EXPECTED_A = {(b, u) for b in range(1, 5) for u in range(3)}  # every row of the dataset for run A's buildings
EXPECTED_B = {(b, u) for b in (7, 8) for u in range(3)}


def _key(b, u):
    return mt.MODEL_KEY.format(bldg_id=b, upgrade=u)


def _model_osm(b, u):
    """The model a row of the dataset gets."""
    return _osm(b, 0 if (b, u) in BASELINE_ROWS else u)


# ---- The model's key -------------------------------------------------------------------------------------
def test_a_model_key_writes_the_upgrade_id_unpadded():
    assert _key(1, 0) == 'upgrade=0/bldg0000001-up0.osm.gz'
    assert _key(1234567, 9) == 'upgrade=9/bldg1234567-up9.osm.gz'
    assert _key(12, 10) == 'upgrade=10/bldg0000012-up10.osm.gz'
    rows = pl.DataFrame({'bldg_id': [1, 1234567, 12], 'upgrade': [0, 9, 10]})
    assert rows.select(key=mt._model_key_expr())['key'].to_list() == [_key(1, 0), _key(1234567, 9), _key(12, 10)]


def test_a_key_with_a_padded_upgrade_id_is_not_taken_for_a_model(tmp_path):
    store = DirStore(tmp_path)
    for key in ('upgrade=0/bldg0000001-up0.osm.gz', 'upgrade=00/bldg0000001-up00.osm.gz',
                'upgrade=10/bldg0000001-up10.osm.gz'):
        _put(store, DESTINATION + key, b'model')
    models, others = mt.list_models(store, BUCKET, 'release_x/building_energy_models/')
    assert sorted(models.select('upgrade', 'bldg_id').rows()) == [(0, 1), (10, 1)]
    assert others == ['release_x/building_energy_models/upgrade=00/bldg0000001-up00.osm.gz']


# ---- The model -------------------------------------------------------------------------------------------
@pytest.mark.parametrize('compression', [zipfile.ZIP_DEFLATED, zipfile.ZIP_STORED])
def test_model_gzip_is_the_osm(compression):
    osm = _osm(12, 3)
    gz, size = mt.model_gzip(_data_point(osm, compression))
    assert gzip.decompress(gz) == osm and size == len(osm)  # gzip checks the CRC and size it carries
    assert gz == mt.model_gzip(_data_point(osm, compression))[0]  # the same bytes every time


def test_model_gzip_refuses_what_is_not_a_model():
    with pytest.raises(mt.ModelError) as e:
        mt.model_gzip(_data_point(None))
    assert e.value.outcome == 'no osm'
    with pytest.raises(mt.ModelError) as e:
        mt.model_gzip(b'not a zip')
    assert e.value.outcome == 'bad zip'
    damaged = bytearray(_data_point(_osm(1, 0)))
    info = zipfile.ZipFile(io.BytesIO(bytes(damaged))).getinfo('in.osm')
    damaged[info.header_offset + 30 + len('in.osm') + 20] ^= 0xFF  # one byte of its compressed data
    with pytest.raises(mt.ModelError) as e:
        mt.model_gzip(bytes(damaged))
    assert e.value.outcome == 'bad osm'


# ---- The published dataset ---------------------------------------------------------------------------------
def test_metadata_is_read_column_by_column():
    n = 10000  # a few MB: pyarrow reads the last 64 kB at once for the footer
    wide = pl.DataFrame({'bldg_id': range(n), 'weight': [1.0] * n, 'applicability': [True] * n,
                         **{f'out.column_{i}': [hashlib.md5(f'{i} {j}'.encode()).hexdigest() for j in range(n)]
                            for i in range(30)}})
    buf = io.BytesIO()
    wide.write_parquet(buf)
    data = buf.getvalue()
    fetched = []

    def fetch(first, last):
        fetched.append(last + 1 - first)
        return data[first:last + 1]
    df = mt._parquet_columns(mt._RangeFile(fetch, len(data)), ['bldg_id', 'weight', 'applicability', 'not there'])
    assert df.columns == ['bldg_id', 'weight', 'applicability'] and df.equals(wide.select(df.columns))
    assert sum(fetched) < len(data) / 4  # the footer and three small columns, not the file


def test_release_metadata_is_the_baseline_file(release):
    with pytest.raises(ValueError, match='upgrade0_agg_basic'):
        mt.read_release_rows(f'{RELEASE}/metadata/baseline.parquet', release['store'])
    rows, upgrades = mt.read_release_rows(METADATA, release['store'])
    assert upgrades == {0, 1, 2} and rows.height == 18  # 6 buildings with weight, 3 upgrades
    published = {(b, u): a for b, u, a in rows.select('bldg_id', 'upgrade', 'published_applicable').iter_rows()}
    assert published[(2, 2)] is False and published[(2, 1)] is True and published[(4, 1)] is False


def test_upgrade_file_without_applicability_is_refused(release):
    _put_metadata(release['store'], 1, _metadata(1).drop('applicability'))
    with pytest.raises(ValueError, match='applicability'):
        _transfer(release, mode='plan')


# ---- Plan, transfer, verification -----------------------------------------------------------------------
def test_plan_mirrors_the_published_dataset(release):
    assert _transfer(release, mode='plan') == 0
    assert _objects(release['store']) == {}
    rows = _plan(release)
    assert {k for k, r in rows.items() if r['upload']} == EXPECTED_A
    for b, u in EXPECTED_A:
        row = rows[(b, u)]
        if (b, u) in BASELINE_ROWS:
            assert row['source'] == mt.BASELINE and row['member'] == f'up00/bldg{b:07d}/run/data_point.zip'
            assert row['source_job'] == rows[(b, 0)]['job']
        else:
            assert row['source'] == mt.OWN and row['source_job'] == row['job']
            assert row['member'] == f'up{u:02d}/bldg{b:07d}/run/data_point.zip'
    assert rows[(5, 0)]['reason'] == mt.NOT_IN_RELEASE and rows[(6, 1)]['reason'] == mt.NOT_IN_RELEASE
    assert rows[(1, 3)]['reason'] == mt.UPGRADE_NOT_IN_RELEASE
    summary = _json(release['logs'], 'run_a', 'plan.json')
    assert summary['models_to_upload'] == 12 and summary['published_rows'] == 12 and summary['problems'] == {}
    assert summary['by_source'] == {'own': 9, 'baseline_not_applicable': 2, 'baseline_failed': 1}
    assert summary['buildings_in_release'] == 4 and summary['release_buildings'] == 6
    assert 'problems      none' in open(os.path.join(release['logs'], 'run_a', 'plan.txt')).read()


def test_plan_without_not_applicable(release):
    assert _transfer(release, mode='plan', include_not_applicable=False) == 0
    rows = _plan(release)
    assert rows[(2, 2)]['reason'] == rows[(3, 2)]['reason'] == mt.NOT_APPLICABLE
    assert rows[(4, 1)]['reason'] == mt.FAILED
    assert {k for k, r in rows.items() if r['upload']} == EXPECTED_A - BASELINE_ROWS


def test_published_applicability_that_does_not_match_the_run_is_a_problem(release):
    # upgrade 2 publishes building 2 as applicable, though the upgrade did not apply to it in the run; in
    # upgrade 1 building 2's two rows disagree
    _put_metadata(release['store'], 2, _metadata(2).with_columns(
        pl.when(pl.col('bldg_id') == 2).then(True).otherwise(pl.col('applicability')).alias('applicability')))
    _put_metadata(release['store'], 1, _metadata(1).with_columns(
        applicability=pl.Series([True, True, False, True, False, True, True, True])))
    assert _transfer(release, mode='plan') == 1
    assert _json(release['logs'], 'run_a', 'plan.json')['problems'] == {mt.APPLICABILITY_MISMATCH: 2}
    rows = _plan(release)
    assert rows[(2, 2)]['reason'] == rows[(2, 1)]['reason'] == mt.APPLICABILITY_MISMATCH


def test_published_applicability_written_as_text(release):
    _put_metadata(release['store'], 2, _metadata(2).with_columns(pl.col('applicability').cast(pl.String)))
    assert _transfer(release, mode='plan') == 0


def test_row_missing_from_an_upgrade_file_gets_no_model(release):
    _put_metadata(release['store'], 1, _metadata(1).filter(pl.col('bldg_id') != 3))
    assert _transfer(release) == 0
    assert _plan(release)[(3, 1)]['reason'] == mt.NOT_IN_UPGRADE_FILE
    assert _key(3, 1) not in _objects(release['store']) and _key(3, 0) in _objects(release['store'])


def test_transfer_uploads_and_verifies(release):
    assert _transfer(release) == 0
    objects = _objects(release['store'])
    assert set(objects) == {_key(b, u) for b, u in EXPECTED_A | EXPECTED_B}
    for b, u in EXPECTED_A | EXPECTED_B:
        assert gzip.decompress(objects[_key(b, u)]) == _model_osm(b, u)
    for b, u in BASELINE_ROWS:
        assert objects[_key(b, u)] == objects[_key(b, 0)]  # the baseline model, byte for byte
    run_a = _json(release['logs'], 'run_a', 'verification.json')
    assert run_a['result'] == 'PASS' and run_a['ok'] == 12 and run_a['baseline'] == 3
    assert _json(release['logs'], 'run_a', 'status.json')['state'] == 'PASS'
    rel = _json(release['logs'], 'release_verification.json')
    assert rel['result'] == 'PASS' and rel['expected'] == 18 and rel['ok'] == 18
    outcomes = mt.read_outcomes(os.path.join(release['logs'], 'run_a', 'tars'))
    assert dict(outcomes.group_by('outcome').len().iter_rows()) == {'uploaded': 12}
    assert dict(outcomes.group_by('source').len().iter_rows()) == {mt.OWN: 9, mt.BASELINE: 3}


def test_second_pass_reads_no_tar_and_a_lost_model_is_uploaded_again(release, monkeypatch):
    assert _transfer(release) == 0
    read = []
    real = mt.process_tar
    monkeypatch.setattr(mt, 'process_tar', lambda task, store=None: read.append(task['job']) or real(task, store))
    assert _transfer(release) == 0
    assert read == []
    os.remove(release['store']._path(BUCKET, 'release_x/building_energy_models/' + _key(2, 1)))
    assert _transfer(release) == 0
    assert len(read) == 1
    outcomes = mt.read_outcomes(os.path.join(release['logs'], 'run_a', 'tars'))
    job = outcomes.filter((pl.col('bldg_id') == 2) & (pl.col('upgrade') == 1))['job'][0]
    counts = dict(outcomes.filter(pl.col('job') == job).group_by('outcome').len().iter_rows())
    assert counts[mt.UPLOADED] == 1 and counts[mt.PRESENT] >= 1
    assert _json(release['logs'], 'release_verification.json')['result'] == 'PASS'
    # a lost model of a row given the baseline's results comes back from the tar of the baseline simulation
    os.remove(release['store']._path(BUCKET, 'release_x/building_energy_models/' + _key(4, 1)))
    assert _transfer(release) == 0
    outcomes = mt.read_outcomes(os.path.join(release['logs'], 'run_a', 'tars'))
    row = outcomes.filter((pl.col('bldg_id') == 4) & (pl.col('upgrade') == 1)).row(0, named=True)
    base = outcomes.filter((pl.col('bldg_id') == 4) & (pl.col('upgrade') == 0)).row(0, named=True)
    assert row['outcome'] == mt.UPLOADED and row['source'] == mt.BASELINE and row['status'] == 'Fail'
    assert row['job'] == base['job'] and row['md5'] == base['md5']


def test_refused_keys_stop_before_any_tar_is_read(release):
    refusing = DirStore(release['tmp'] / 's3', fail_put='AccessDenied')
    assert _transfer(release, store=refusing) == 1
    status = _json(release['logs'], 'run_a', 'status.json')
    assert status['state'] == 'FAIL' and 'cannot write' in status['message']
    assert not os.path.exists(os.path.join(release['logs'], 'run_a', 'tars', 'job1.parquet'))
    assert _objects(release['store']) == {}


def test_models_nobody_can_read_stop_the_transfer(release):
    private = DirStore(release['tmp'] / 's3', public=False)
    assert _transfer(release, store=private, public_read_check=True) == 1
    assert 'anonymous request' in _json(release['logs'], 'run_a', 'status.json')['message']


def test_verification_fails_on_unexpected_and_changed_models(release):
    store = release['store']
    _put(store, DESTINATION + _key(5, 0), b'a model of a building with no weight')
    _put(store, DESTINATION + 'README.txt', b'not a model')
    assert _transfer(release) == 1
    run_a = _json(release['logs'], 'run_a', 'verification.json')
    assert run_a['result'] == 'FAIL' and run_a['unexpected'] == 1 and run_a['missing'] == 0
    unexpected = pl.read_csv(os.path.join(release['logs'], 'run_a', 'unexpected.csv'))
    assert unexpected['key'].to_list() == ['release_x/building_energy_models/' + _key(5, 0)]
    rel = _json(release['logs'], 'release_verification.json')
    assert rel['result'] == 'FAIL' and rel['other_keys'] == 1
    # a model changed on S3 after it was uploaded
    _put(store, DESTINATION + _key(1, 0), gzip.compress(b'something else'))
    assert _transfer(release, mode='verify') == 1
    assert _json(release['logs'], 'run_a', 'verification.json')['differs'] == 1


def test_models_no_logged_pass_compared_are_checked_against_their_tars(release, monkeypatch):
    assert _transfer(release) == 0
    shutil.rmtree(release['logs'])  # the logs are lost, and something else put the upgrade's own model
    _put(release['store'], DESTINATION + _key(2, 2), gzip.compress(_osm(2, 2)))  # under a row given the baseline's
    assert _transfer(release, mode='verify') == 1
    run_a = _json(release['logs'], 'run_a', 'verification.json')
    assert run_a['result'] == 'FAIL' and run_a['unchecked'] == 12 and run_a['ok'] == 0
    read = []
    real = mt.process_tar
    monkeypatch.setattr(mt, 'process_tar', lambda task, store=None: read.append(task['job']) or real(task, store))
    assert _transfer(release) == 0
    assert sorted(read) == [1, 1, 2]  # every tar of both runs is read again
    objects = _objects(release['store'])
    assert objects[_key(2, 2)] == objects[_key(2, 0)]
    outcomes = mt.read_outcomes(os.path.join(release['logs'], 'run_a', 'tars'))
    assert dict(outcomes.group_by('outcome').len().iter_rows()) == {mt.PRESENT: 11, mt.REPLACED: 1}
    assert _json(release['logs'], 'release_verification.json')['result'] == 'PASS'


def test_bad_model_is_missing_with_its_reason(release, tmp_path):
    damaged = bytearray(_data_point(_osm(9, 0)))
    info = zipfile.ZipFile(io.BytesIO(bytes(damaged))).getinfo('in.osm')
    damaged[info.header_offset + 30 + len('in.osm') + 20] ^= 0xFF
    run = make_run(tmp_path / 'more', 'run_c', {(9, 0): 'Success', (9, 1): 'Success'}, jobs=1,
                   archives={(9, 0): bytes(damaged)})
    meta = pl.DataFrame({'bldg_id': [9], 'weight': [1.0], 'applicability': [True]})
    path = tmp_path / 'meta' / 'upgrade0_agg_basic.parquet'
    path.parent.mkdir()
    meta.write_parquet(path)
    shutil.copy(path, path.parent / 'upgrade1_agg_basic.parquet')
    code = mt.transfer_models_to_s3([run], DESTINATION, str(path), log_dir=release['logs'], tar_workers=1,
                                    decompressor='python', store_factory=lambda: release['store'])
    assert code == 1
    result = _json(release['logs'], 'run_c', 'verification.json')
    assert result['missing'] == 1 and result['missing_by_last_outcome'] == {'bad osm': 1}
    assert set(_objects(release['store'])) == {_key(9, 1)}


def test_lost_tar_is_a_problem(release):
    os.remove(os.path.join(release['runs'][1], 'results', 'simulation_output', 'simulations_job1.tar.gz'))
    assert _transfer(release, mode='plan') == 1
    assert _json(release['logs'], 'run_b', 'plan.json')['problems'] == {mt.NO_TAR: 6}


def test_dataset_rows_in_no_run_fail_the_release(release):
    assert _transfer(release, runs=release['runs'][:1]) == 1
    assert _json(release['logs'], 'run_a', 'verification.json')['result'] == 'PASS'
    rel = _json(release['logs'], 'release_verification.json')
    assert rel['result'] == 'FAIL' and any('6 rows of the published dataset (2 buildings) are in none of the runs'
                                           in p for p in rel['problems'])


def test_job_array_task_handles_its_run_and_one_task_verifies_the_release(release, monkeypatch):
    monkeypatch.setenv('SLURM_ARRAY_JOB_ID', '77')
    monkeypatch.setenv('SLURM_ARRAY_TASK_ID', '2')
    assert _transfer(release) == 0
    assert not os.path.exists(os.path.join(release['logs'], 'run_a'))
    assert not os.path.exists(os.path.join(release['logs'], 'release_verification.json'))  # run_a is to come
    monkeypatch.setenv('SLURM_ARRAY_TASK_ID', '1')
    assert _transfer(release) == 0
    assert _json(release['logs'], 'release_verification.json')['result'] == 'PASS'
    os.remove(os.path.join(release['logs'], 'release_verification.json'))
    assert _transfer(release) == 0  # the release was verified by this array already
    assert not os.path.exists(os.path.join(release['logs'], 'release_verification.json'))
    monkeypatch.setenv('SLURM_ARRAY_TASK_ID', '3')
    with pytest.raises(ValueError, match="array='1-2'"):
        _transfer(release)


@pytest.mark.parametrize('job', [1, 2])  # job 1 holds the baselines, and so the rows given their results
def test_tars_limits_the_transfer_and_the_check(release, job):
    assert _transfer(release, tars=[job], runs=release['runs'][:1]) == 0
    from_job = {k for k, r in _plan(release).items() if r['upload'] and r['source_job'] == job}
    assert from_job and set(_objects(release['store'])) == {_key(b, u) for b, u in from_job}
    assert (BASELINE_ROWS <= from_job) == (job == 1)
    assert not os.path.exists(os.path.join(release['logs'], 'release_verification.json'))


def test_a_test_pass_does_not_count_as_its_run_done(release, monkeypatch):
    """The test step (task 1, tars=[1]) and then the upload array: the run the test touched is to come until the
    upload's task for it ends, so a task that ends earlier does not verify the release without it."""
    monkeypatch.setenv('SLURM_ARRAY_JOB_ID', '70')
    monkeypatch.setenv('SLURM_ARRAY_TASK_ID', '1')
    assert _transfer(release, tars=[1]) == 0
    status = _json(release['logs'], 'run_a', 'status.json')
    assert status['state'] == 'PASS' and status['tars'] == [1]
    read = []
    real = mt.process_tar
    monkeypatch.setattr(mt, 'process_tar',
                        lambda task, store=None: read.append((task['run'], task['job'])) or real(task, store))
    monkeypatch.setenv('SLURM_ARRAY_JOB_ID', '71')
    monkeypatch.setenv('SLURM_ARRAY_TASK_ID', '2')  # run_b's task ends while run_a's is still going
    assert _transfer(release) == 0
    assert not os.path.exists(os.path.join(release['logs'], 'release_verification.json'))
    monkeypatch.setenv('SLURM_ARRAY_TASK_ID', '1')
    assert _transfer(release) == 0
    assert read == [('run_b', 1), ('run_a', 2)]  # the test's tar is not read again
    assert _json(release['logs'], 'run_a', 'status.json')['tars'] is None
    assert _json(release['logs'], 'release_verification.json')['result'] == 'PASS'
    # a status written before passes recorded their tars counts as a pass over every tar, as it did
    path = os.path.join(release['logs'], 'run_a', 'status.json')
    status = _json(path)
    del status['tars']
    with open(path, 'w', encoding='utf-8') as f:
        json.dump(status, f)
    os.remove(os.path.join(release['logs'], 'release_verification.json'))
    monkeypatch.setenv('SLURM_ARRAY_JOB_ID', '72')
    monkeypatch.setenv('SLURM_ARRAY_TASK_ID', '2')  # run_b's task again, in another array
    assert _transfer(release) == 0
    assert _json(release['logs'], 'release_verification.json')['result'] == 'PASS'


def test_stopped_tar_keeps_what_an_earlier_pass_did(tmp_path):
    stop = tmp_path / 'STOP'
    stop.write_text('')
    model = ('up00/bldg0000001/run/data_point.zip', 1, 0, _key(1, 0), 'Success', mt.OWN)
    earlier = dict.fromkeys(mt.OUTCOME_SCHEMA)
    earlier.update(bldg_id=1, upgrade=0, job=1, model=_key(1, 0), status='Success', source=mt.OWN,
                   outcome=mt.UPLOADED, md5='a' * 32, s3_etag='a' * 32)
    other = ('up01/bldg0000001/run/data_point.zip', 1, 1, _key(1, 1), 'Success', mt.OWN)
    task = dict(run='r', job=1, tar=str(tmp_path / 'none.tar.gz'), tar_bytes=1, bucket=BUCKET, prefix='p/',
                models=[model, other], present={_key(1, 0): (10, 'a' * 32)}, earlier={_key(1, 0): earlier},
                overwrite=False, decompressor='python', upload_threads=2, log_dir=str(tmp_path),
                stop_file=str(stop))
    summary = mt.process_tar(task, DirStore(tmp_path / 's3'))
    assert summary['error'] == mt.STOPPED and summary['outcomes'] == {mt.UPLOADED: 1, mt.STOPPED: 1}


class KmsDirStore(DirStore):
    """ETags that are not the MD5 of the object, as with KMS encryption."""

    @staticmethod
    def _tag(data):
        return hashlib.md5(b'kms' + bytes(data)).hexdigest()

    def put_object(self, bucket, key, body, md5):
        super().put_object(bucket, key, body, md5)
        return self._tag(body)

    def head_object(self, bucket, key):
        head = super().head_object(bucket, key)
        return head and (head[0], self._tag(self.get_object(bucket, key)))

    def list_objects(self, bucket, prefix):
        for key, size, _ in super().list_objects(bucket, prefix):
            yield key, size, self._tag(self.get_object(bucket, key))


def test_etags_that_are_not_md5s(release):
    store = KmsDirStore(release['tmp'] / 's3')
    assert _transfer(release, store=store) == 0
    assert _json(release['logs'], 'run_a', 'verification.json')['ok'] == 12
    os.remove(store._path(BUCKET, 'release_x/building_energy_models/' + _key(2, 1)))
    assert _transfer(release, store=store) == 0
    outcomes = mt.read_outcomes(os.path.join(release['logs'], 'run_a', 'tars'))
    job = outcomes.filter((pl.col('bldg_id') == 2) & (pl.col('upgrade') == 1))['job'][0]
    counts = dict(outcomes.filter(pl.col('job') == job).group_by('outcome').len().iter_rows())
    assert mt.REPLACED not in counts and counts[mt.UPLOADED] == 1  # the others are known from the logs


@pytest.mark.parametrize('job', [1, 2])
def test_truncated_tar(release, job):
    # whichever tar the test upload tries first, the run's other tar still goes up, and the bad one is logged
    tar = os.path.join(release['runs'][0], 'results', 'simulation_output', f'simulations_job{job}.tar.gz')
    with open(tar, 'rb') as f:
        data = f.read()
    with open(tar, 'wb') as f:
        f.write(data[:len(data) * 2 // 3])
    assert _transfer(release, runs=release['runs'][:1]) == 1
    summary = _json(release['logs'], 'run_a', 'tars', f'job{job}.json')
    assert summary['error'] and set(summary['outcomes']) == {mt.TAR_UNREADABLE}
    assert _json(release['logs'], 'run_a', 'tars', f'job{3 - job}.json')['error'] is None
    result = _json(release['logs'], 'run_a', 'verification.json')
    assert result['result'] == 'FAIL' and set(result['missing_by_last_outcome']) == {mt.TAR_UNREADABLE}
    assert result['ok'] == len(_objects(release['store'])) > 0


@pytest.mark.skipif(shutil.which('gzip') is None, reason='no gzip on the PATH')
def test_gzip_decompressor(release):
    assert _transfer(release, decompressor='gzip') == 0
    summary = _json(release['logs'], 'run_a', 'tars', 'job1.json')
    assert summary['decompressor'] == 'gzip' and summary['decompressor_exit'] == 0 and summary['error'] is None


def test_worker_processes(release):
    factory = functools.partial(DirStore, release['tmp'] / 's3')
    code = mt.transfer_models_to_s3(release['runs'], DESTINATION, METADATA, log_dir=release['logs'],
                                    tar_workers=2, decompressor='python', store_factory=factory)
    assert code == 0
    assert set(_objects(release['store'])) == {_key(b, u) for b, u in EXPECTED_A | EXPECTED_B}


def test_old_function_calls_the_new_one(monkeypatch):
    from comstockpostproc.utils import hpc
    seen = []
    monkeypatch.setattr(mt, 'transfer_models_to_s3', lambda *args, **kwargs: seen.append(args) or 0)
    with pytest.warns(DeprecationWarning):
        assert hpc.transfer_model_files_to_s3('run.yml', DESTINATION, f'{RELEASE}/metadata/') == 0
    assert seen == [(['run.yml'], DESTINATION, METADATA)]


# ---- The Kestrel job -------------------------------------------------------------------------------------
def test_kestrel_job_array_and_machine_keys():
    options, _ = kestrel.job_arguments(dict(account='eusscom', aws='machine', array='1-4'))
    assert options == ['--account', 'eusscom', '--array', '1-4', '--aws-keys', 'machine']
    options, _ = kestrel.job_arguments(dict(account='eusscom', aws='/path/keys.sh'))
    assert options == ['--account', 'eusscom', '--aws-keys', '/path/keys.sh']
    with pytest.raises(ValueError, match="'machine'"):
        kestrel.job_arguments(dict(account='eusscom', aws=1))
