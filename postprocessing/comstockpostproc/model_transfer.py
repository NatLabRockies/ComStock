# ComStock™, Copyright (c) 2025 Alliance for Sustainable Energy, LLC. All rights reserved.
# See top level LICENSE.txt file for license terms.
"""Upload a release's building energy models from its runs' folders on Kestrel to S3, and check that every
model of the release got there.

A release is made of several buildstockbatch runs (2026 R1: four). Its building energy models are one
gzipped OpenStudio model (the simulation's in.osm) per simulation, at

    <destination>upgrade=N/bldgNNNNNNN-upN.osm.gz

for example upgrade=0/bldg0000001-up0.osm.gz: the upgrade ID unpadded, as the OEDI building stock README asks
of releases published from 2026, and the building ID with seven digits. 2025 R3 and earlier releases wrote the
upgrade ID with two digits (upgrade=00/bldg0000001-up00.osm.gz); the two forms differ only below upgrade 10.
For each run, transfer_models_to_s3:

1. Plans. The models mirror the published dataset: one model per row of its metadata files
   (upgrade<N>_agg_basic.parquet, rows with weight > 0), each the model behind that row's numbers. Where the
   upgrade's simulation succeeded, the row holds that simulation's results, and its model goes up. Where the
   upgrade did not apply, or its simulation failed, postprocessing gave the row the building's baseline
   results, so the row gets the building's baseline model: the same bytes as its upgrade=0 file. A failed
   simulation's own model never goes up. Every simulation of the run, and every row of the dataset for the
   run's buildings, gets a line in the plan: the model to upload and the simulation it comes from, or why
   there is none. The applicability each row publishes is checked against the run's result for it.
2. Transfers. Each simulations_jobN.tar.gz is read once, from start to end, and the models it holds are
   gzipped in memory and uploaded with their MD5, which S3 checks on arrival; a baseline model goes to each
   of its keys from the tar that holds the baseline simulation. Nothing is written to disk but the logs. A
   tar whose models are all on S3 already, as a logged pass left them, is not read again, so a transfer that
   stopped (a time limit, an error) carries on where it was when it is started again. A model on S3 that no
   logged pass compared with its tar (its log is gone, or something else put it there) sends its tar to be
   read again, and is replaced if its bytes differ.
3. Verifies. The destination is listed again and held against the plan and the logs: every model must be
   there, with the bytes a logged pass of this transfer uploaded or compared with its tar (for a row given
   the baseline's results, the bytes of the building's upgrade=0 model), and nothing else may be there for
   the run's buildings.

Once every run has been through, the release is verified as a whole: every row of the published dataset is
in exactly one run, and the destination holds the release's models and nothing else.

Everything is logged under log_dir: for each run, plan.parquet (every simulation and its decision), plan.txt
and plan.json, tars/jobN.parquet and tars/jobN.json (every model of a tar and what became of it),
verification.txt and .json, missing.csv and unexpected.csv, status.json and transfer.log; for the release,
release_verification.txt and .json, release_missing.csv and release_unexpected.csv. README.md, "NREL Staff -
Uploading a release's building energy models", has the steps.
"""
import base64
import dataclasses
import datetime
import gzip
import hashlib
import io
import json
import logging
import multiprocessing
import os
import re
import shutil
import socket
import struct
import subprocess
import tarfile
import tempfile
import threading
import time
import zipfile
import zlib
from collections import Counter, deque
from concurrent.futures import ProcessPoolExecutor, ThreadPoolExecutor, as_completed

import boto3
import botocore.exceptions
import polars as pl
import pyarrow.parquet as pq
import yaml
from botocore import UNSIGNED
from botocore.config import Config

logger = logging.getLogger(__name__)

PP_DIR = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))  # postprocessing/

# A model's key below the destination. The upgrade ID is unpadded (upgrade=0, -up0), as in every other folder of
# a release; a key with a padded ID (upgrade=00/...-up00, 2025 R3's form) is not taken for a model.
MODEL_KEY = 'upgrade={upgrade}/bldg{bldg_id:07d}-up{upgrade}.osm.gz'
MODEL_KEY_RE = re.compile(r'upgrade=(\d+)/bldg(\d+)-up(\d+)\.osm\.gz')
DATA_POINT = 'up{upgrade:02d}/bldg{bldg_id:07d}/run/data_point.zip'  # a simulation's archive in its tar
OSM_NAME = 'in.osm'  # the model, inside data_point.zip
TAR_NAME = 'simulations_job{job}.tar.gz'
JOB_FILE_RE = re.compile(r'job(\d+)\.json')
SUCCESS, INVALID, FAIL = 'Success', 'Invalid', 'Fail'  # completed_status; Invalid: the upgrade did not apply
STATUS_COL, APPLICABLE_COL = 'completed_status', 'apply_upgrade.applicable'
PUBLISHED_APPLICABLE_COL = 'applicability'  # apply_upgrade.applicable in the published metadata; False for Fail
OWN, BASELINE = 'own', 'baseline'  # a model's source: the row's own simulation, or the building's baseline one
MODES = ('plan', 'transfer', 'verify')
DECOMPRESSORS = ('auto', 'pigz', 'gzip', 'python')
PUBLIC_BUCKETS = ('oedi-data-lake',)  # read by anyone: a model written there must be readable anonymously

# Why there is no model to upload for a simulation, or for a row of the dataset. PROBLEMS: the run cannot
# give the dataset its models.
NOT_IN_RELEASE = 'building not in the release'
UPGRADE_NOT_IN_RELEASE = 'upgrade not in the release'
NOT_IN_UPGRADE_FILE = "the building has no row in the upgrade's published file"
NOT_APPLICABLE = 'upgrade did not apply'  # with include_not_applicable=False
FAILED = 'simulation failed'  # with include_not_applicable=False
NO_RESULT = 'no result: its job was lost'
NO_JOB = 'in no job file'
NO_TAR = 'its tar is missing'
BASELINE_FAILED = 'baseline failed, yet the building is in the release'
UNKNOWN_STATUS = 'a result the dataset cannot have used (not Success, Invalid or Fail)'
APPLICABILITY_MISMATCH = "the published applicability does not match the run's result"
PROBLEMS = (NO_RESULT, NO_JOB, NO_TAR, BASELINE_FAILED, UNKNOWN_STATUS, APPLICABILITY_MISMATCH)

# What became of a model a tar was read for (tars/jobN.parquet)
UPLOADED, REPLACED, PRESENT = 'uploaded', 'replaced', 'present'  # replaced: S3 had other bytes under its key
DONE_OUTCOMES = (UPLOADED, REPLACED, PRESENT)
UPLOAD_FAILED = 'upload failed'
STOPPED, TAR_UNREADABLE, MISSING_FROM_TAR = 'stopped', 'tar unreadable', 'missing from tar'
# ModelError outcomes: 'bad zip', 'no osm', 'bad osm'

FATAL_S3_ERRORS = frozenset({
    'AccessDenied', 'AllAccessDisabled', 'AccountProblem', 'ExpiredToken', 'InvalidAccessKeyId',
    'InvalidClientTokenId', 'InvalidToken', 'NoSuchBucket', 'SignatureDoesNotMatch', 'TokenRefreshRequired',
    'UnrecognizedClientException',
})
GZIP_HEADER = b'\x1f\x8b\x08\x00\x00\x00\x00\x00\x00\xff'  # deflate, no name, mtime 0: the same bytes every time
READ_SIZE = 1 << 20
STOP_CHECK_EVERY = 500  # tar members between two looks for the STOP file

PLAN_SCHEMA = {'bldg_id': pl.Int64, 'upgrade': pl.Int64, 'job': pl.Int64}
OUTCOME_SCHEMA = {  # job: the tar the model was read from; status: the row's simulation's
    'bldg_id': pl.Int64, 'upgrade': pl.Int64, 'job': pl.Int64, 'model': pl.String, 'status': pl.String,
    'source': pl.String, 'outcome': pl.String, 'bytes': pl.Int64, 'osm_bytes': pl.Int64, 'md5': pl.String,
    's3_etag': pl.String, 'attempts': pl.Int64, 'error': pl.String,
}
LISTING_SCHEMA = {'bldg_id': pl.Int64, 'upgrade': pl.Int64, 'size': pl.Int64, 'etag': pl.String}


class FatalS3Error(RuntimeError):
    """S3 refused the keys or the bucket: every other upload would be refused the same way."""

    def __init__(self, code, key, message=''):
        super().__init__(code, key, message)
        self.code, self.key, self.message = code, key, message

    def __str__(self):
        return f'S3 answered {self.code} for {self.key}' + (f': {self.message}' if self.message else '')


class TransferRefused(RuntimeError):
    """The transfer cannot go on: the reason is in the message."""


class ModelError(Exception):
    """A simulation's archive does not hold a usable model. outcome is the short name in the tar's log."""

    def __init__(self, outcome, detail):
        super().__init__(detail)
        self.outcome = outcome


# ---- S3 -----------------------------------------------------------------------------------------------
def split_s3(url):
    """('bucket', 'prefix/') of an s3:// URL of a folder; the prefix is '' for a whole bucket."""
    if not url.startswith('s3://'):
        raise ValueError(f'{url} is not an s3:// URL')
    bucket, _, prefix = url[len('s3://'):].partition('/')
    if not bucket:
        raise ValueError(f'{url} names no bucket')
    return bucket, (prefix.strip('/') + '/') if prefix.strip('/') else ''


def _etag(value):
    return (value or '').strip('"').lower()


def _error_code(error):
    return error.response.get('Error', {}).get('Code', '') if hasattr(error, 'response') else ''


class S3Store:
    """The S3 calls of a transfer, in one place so that tests can stand in for S3.

    Reads from a public bucket (PUBLIC_BUCKETS) fall back to anonymous requests when the keys may not read
    it, so the keys need only write to the destination. The clients are made on first use, once per process.
    """

    def __init__(self):
        self._lock = threading.Lock()
        self._clients = {}

    def _get(self, kind):
        with self._lock:  # boto3 does not make clients thread-safely
            if kind not in self._clients:
                session = boto3.session.Session()
                region = session.region_name or 'us-west-2'
                if kind == 'sts':
                    client = session.client('sts', region_name=region)
                else:
                    unsigned = {'signature_version': UNSIGNED} if kind == 'public' else {}
                    client = session.client('s3', region_name=region, config=Config(
                        retries={'max_attempts': 10, 'mode': 'adaptive'}, max_pool_connections=64,
                        connect_timeout=20, read_timeout=120, **unsigned))
                self._clients[kind] = client
            return self._clients[kind]

    @property
    def client(self):
        return self._get('s3')

    @property
    def public(self):
        return self._get('public')

    def _read(self, bucket, call):
        try:
            return call(self.client)
        except botocore.exceptions.ClientError as e:
            if _error_code(e) in ('AccessDenied', 'AllAccessDisabled') and bucket in PUBLIC_BUCKETS:
                return call(self.public)
            raise

    def identity(self):
        ident = self._get('sts').get_caller_identity()
        return f"account {ident['Account']}, {ident['Arn'].split(':', 5)[-1]}"

    def get_object(self, bucket, key):
        return self._read(bucket, lambda c: c.get_object(Bucket=bucket, Key=key)['Body'].read())

    def put_object(self, bucket, key, body, md5):
        """Uploads body, which S3 refuses unless it arrives with this MD5 (a digest). Returns its ETag."""
        answer = self.client.put_object(Bucket=bucket, Key=key, Body=body, ContentType='application/gzip',
                                        ContentMD5=base64.b64encode(md5).decode())
        return _etag(answer.get('ETag'))

    def head_object(self, bucket, key):
        """(size, etag), or None when there is no such object."""
        try:
            head = self._read(bucket, lambda c: c.head_object(Bucket=bucket, Key=key))
        except botocore.exceptions.ClientError as e:
            if _error_code(e) in ('404', 'NoSuchKey', 'NotFound'):
                return None
            raise
        return head['ContentLength'], _etag(head.get('ETag'))

    def public_head(self, bucket, key):
        """None when anyone can read the object, else the error code an anonymous request gets."""
        try:
            self.public.head_object(Bucket=bucket, Key=key)
        except botocore.exceptions.ClientError as e:
            return _error_code(e) or 'error'
        return None

    def list_objects(self, bucket, prefix):
        """(key, size, etag) of every object under prefix."""
        def pages(client):
            return list(client.get_paginator('list_objects_v2').paginate(Bucket=bucket, Prefix=prefix))
        for page in self._read(bucket, pages):
            for o in page.get('Contents', []):
                yield o['Key'], o['Size'], _etag(o.get('ETag'))

    def list_folder(self, bucket, prefix):
        """(sub-prefixes, [(key, size, etag) of the objects]) directly under prefix."""
        def pages(client):
            return list(client.get_paginator('list_objects_v2').paginate(Bucket=bucket, Prefix=prefix,
                                                                          Delimiter='/'))
        folders, files = [], []
        for page in self._read(bucket, pages):
            folders += [p['Prefix'] for p in page.get('CommonPrefixes', [])]
            files += [(o['Key'], o['Size'], _etag(o.get('ETag'))) for o in page.get('Contents', [])]
        return folders, files

    def read_parquet(self, bucket, key, columns):
        """Those of the columns that a parquet object has, as a DataFrame. Only the file's footer and those
        columns are fetched, not the whole file."""
        head = self.head_object(bucket, key)
        if head is None:
            raise FileNotFoundError(f's3://{bucket}/{key} does not exist')

        def fetch(first, last):
            return self._read(bucket, lambda c: c.get_object(Bucket=bucket, Key=key,
                                                              Range=f'bytes={first}-{last}')['Body'].read())
        return _parquet_columns(_RangeFile(fetch, head[0]), columns)


class _RangeFile(io.RawIOBase):
    """A read-only, seekable file whose every read is fetch(first byte, last byte): a ranged GET of an S3
    object, so that a parquet reader fetches only what it reads."""

    def __init__(self, fetch, size):
        super().__init__()
        self._fetch, self._size, self._pos = fetch, size, 0

    def readable(self):
        return True

    def seekable(self):
        return True

    def tell(self):
        return self._pos

    def seek(self, offset, whence=io.SEEK_SET):
        start = {io.SEEK_SET: 0, io.SEEK_CUR: self._pos, io.SEEK_END: self._size}[whence]
        self._pos = max(0, start + offset)
        return self._pos

    def readinto(self, buffer):
        n = min(len(buffer), self._size - self._pos)
        if n <= 0:
            return 0
        data = self._fetch(self._pos, self._pos + n - 1)
        buffer[:len(data)] = data
        self._pos += len(data)
        return len(data)


def _parquet_columns(source, columns):
    """Those of the columns that a parquet file (a path or a file object) has, as a DataFrame."""
    parquet = pq.ParquetFile(source)
    names = set(parquet.schema_arrow.names)
    return pl.from_arrow(parquet.read(columns=[c for c in columns if c in names]))


def put_model(store, bucket, key, body, md5, attempts=4):
    """Uploads one model, trying again after errors S3 may not repeat. Returns (attempts, the ETag S3 gave).

    Raises FatalS3Error when S3 refuses the keys or the bucket, which would refuse every other model too.
    """
    for attempt in range(1, attempts + 1):
        try:
            return attempt, store.put_object(bucket, key, body, md5)
        except botocore.exceptions.ClientError as e:
            code = _error_code(e)
            if code in FATAL_S3_ERRORS:
                raise FatalS3Error(code, key, e.response.get('Error', {}).get('Message', '')) from e
            if attempt == attempts:
                raise
        except (botocore.exceptions.BotoCoreError, OSError):
            if attempt == attempts:
                raise
        time.sleep(min(30, 2 ** attempt))


def _same_bytes(etag, md5_hex, earlier):
    """Whether an object on S3 with this ETag holds the gzip with this MD5: its ETag is that MD5 (S3-managed
    encryption), or an earlier pass uploaded those same bytes and S3 gave it this ETag (any encryption)."""
    return etag == md5_hex or bool(earlier and earlier.get('md5') == md5_hex and earlier.get('s3_etag') == etag)


# ---- The model in a simulation's archive -----------------------------------------------------------------
def _raw_member(buf, info):
    """The compressed bytes of a zip member, as they are stored."""
    off = info.header_offset
    if buf[off:off + 4] != b'PK\x03\x04':
        raise ModelError('bad zip', f'no local header for {info.filename}')
    name_len, extra_len = struct.unpack_from('<HH', buf, off + 26)
    start = off + 30 + name_len + extra_len
    if start + info.compress_size > len(buf):
        raise ModelError('bad zip', f'{info.filename} is cut short')
    return memoryview(buf)[start:start + info.compress_size]


def model_gzip(zip_bytes):
    """(gzip bytes, model size) of the in.osm in a data_point.zip.

    A zip stores in.osm as a deflate stream, which is what a .gz holds too, so the stream is put in a gzip
    wrapper as it is, with the zip's CRC and size, instead of being decompressed and compressed again. It is
    still decompressed once, to check it against that CRC and size. Raises ModelError.
    """
    try:
        zf = zipfile.ZipFile(io.BytesIO(zip_bytes))
    except (zipfile.BadZipFile, OSError) as e:
        raise ModelError('bad zip', str(e)) from e
    try:
        info = zf.getinfo(OSM_NAME)
    except KeyError:
        raise ModelError('no osm', f'data_point.zip has no {OSM_NAME}') from None
    if info.flag_bits & 0x1:
        raise ModelError('bad zip', f'{OSM_NAME} is encrypted')
    if info.file_size == 0:
        raise ModelError('bad osm', f'{OSM_NAME} is empty')
    if info.compress_type == zipfile.ZIP_DEFLATED:
        raw = _raw_member(zip_bytes, info)
        inflate, crc, size = zlib.decompressobj(-zlib.MAX_WBITS), 0, 0
        try:
            for i in range(0, len(raw), READ_SIZE):
                out = inflate.decompress(raw[i:i + READ_SIZE])
                crc, size = zlib.crc32(out, crc), size + len(out)
            out = inflate.flush()
        except zlib.error as e:
            raise ModelError('bad osm', f'{OSM_NAME} does not decompress: {e}') from e
        crc, size = zlib.crc32(out, crc), size + len(out)
        if not inflate.eof or inflate.unused_data or crc != info.CRC or size != info.file_size:
            raise ModelError('bad osm', f'{OSM_NAME} does not match its CRC and size in data_point.zip')
        trailer = struct.pack('<II', info.CRC & 0xFFFFFFFF, info.file_size & 0xFFFFFFFF)
        return b''.join((GZIP_HEADER, raw, trailer)), info.file_size
    try:
        osm = zf.read(OSM_NAME)  # checks the CRC
    except (zipfile.BadZipFile, NotImplementedError, zlib.error, EOFError) as e:
        raise ModelError('bad osm', str(e)) from e
    return gzip.compress(osm, compresslevel=6, mtime=0), len(osm)


# ---- Reading a tar from start to end ---------------------------------------------------------------------
def resolve_decompressor(setting):
    """The program that decompresses the tars: pigz, else gzip (another process, beside Python's work on the
    stream), else Python's own."""
    if setting not in DECOMPRESSORS:
        raise ValueError(f'decompressor is one of {", ".join(DECOMPRESSORS)}, not {setting!r}')
    if setting == 'auto':
        return next((p for p in ('pigz', 'gzip') if shutil.which(p)), 'python')
    if setting != 'python' and not shutil.which(setting):
        raise ValueError(f'decompressor {setting!r} is not on the PATH')
    return setting


def _open_stream(path, decompressor):
    """(stream of the decompressed tar, process or None, its stderr file or None)."""
    if decompressor == 'python':
        return gzip.open(path, 'rb'), None, None
    if not os.path.isfile(path):
        raise FileNotFoundError(f'no such tar: {path}')
    errors = tempfile.TemporaryFile()
    proc = subprocess.Popen([shutil.which(decompressor), '-dc', path], stdout=subprocess.PIPE, stderr=errors,
                            bufsize=READ_SIZE)
    return proc.stdout, proc, errors


def _close_stream(stream, proc, errors, drained):
    """Closes a stream from _open_stream. Returns (exit code, stderr) of its process, or (None, '')."""
    if proc is None:
        stream.close()
        return None, ''
    if not drained and proc.poll() is None:
        proc.kill()  # stopped early: it would wait forever to write the rest
    stream.close()
    code = proc.wait()
    errors.seek(0)
    text = errors.read().decode(errors='replace').strip()[-500:]
    errors.close()
    return code, text


def _drain(stream):
    """Reads a stream to its end, so that the decompressor checks the whole tar and exits."""
    while stream.read(READ_SIZE):
        pass


def _members(tar):
    """The members of a tar opened as a stream, without keeping them all in memory."""
    while True:
        member = tar.next()
        if member is None:
            return
        tar.members.clear()  # a stream's TarFile keeps every member it read; a run's tar has ~10^5
        yield member


def _member_name(member):
    return member.name[2:] if member.name.startswith('./') else member.name


# ---- One tar (in a worker process) -----------------------------------------------------------------------
_WORKER = {}


def _init_worker(store_factory):
    _WORKER['store'] = store_factory()


def _write_atomically(path, write):
    tmp = f'{path}.{os.getpid()}.tmp'
    write(tmp)
    os.replace(tmp, path)


def _write_json(path, data):
    with open(path, 'w', encoding='utf-8') as f:
        json.dump(data, f, indent=2, default=str)
        f.write('\n')


def _now():
    return datetime.datetime.now(datetime.timezone.utc).strftime('%Y-%m-%d %H:%M:%S UTC')


def process_tar(task, store=None):
    """Reads one tar once, start to end, and uploads the models of the task's list that it holds.

    The list names, for each model, the data_point.zip it comes from; a baseline simulation's model goes to
    its own key and to those of the rows the dataset gives the baseline's results to. Writes tars/jobN.parquet
    (one row per model of the list) and tars/jobN.json (the tar's summary) and returns the summary. A model
    that is on S3 already with the same bytes is not uploaded again. Raises FatalS3Error, after writing both
    files, when S3 refuses the keys.
    """
    store = store or _WORKER['store']
    targets = {}  # data_point.zip member -> [(member, bldg_id, upgrade, key, status, source), ...]
    for model in task['models']:
        targets.setdefault(model[0], []).append(model)
    present, earlier = task['present'], task['earlier']
    bucket, prefix, overwrite = task['bucket'], task['prefix'], task['overwrite']
    threads = max(1, int(task['upload_threads']))
    rows, seen = [], set()
    error = fatal = None
    members = 0
    code, stderr, drained = None, '', False
    started = time.monotonic()

    def row_for(model, **values):
        _, bldg_id, upgrade, key, status, source = model
        row = dict.fromkeys(OUTCOME_SCHEMA)
        row.update(bldg_id=bldg_id, upgrade=upgrade, job=task['job'], model=key, status=status, source=source,
                   **values)
        return row

    def collect(item):
        row, future = item
        try:
            row['attempts'], row['s3_etag'] = future.result()
        except FatalS3Error as e:
            row.update(outcome=UPLOAD_FAILED, error=str(e))
            rows.append(row)
            return e
        except Exception as e:  # noqa: BLE001 - recorded, and the verification finds the model missing
            row.update(outcome=UPLOAD_FAILED, error=f'{type(e).__name__}: {e}')
        rows.append(row)
        return None

    if os.path.exists(task['stop_file']):
        error = STOPPED
    else:
        try:
            stream, proc, errors = _open_stream(task['tar'], task['decompressor'])
            try:
                with tarfile.open(fileobj=stream, mode='r|', bufsize=READ_SIZE) as tar, \
                        ThreadPoolExecutor(threads) as pool:
                    inflight = deque()
                    try:
                        for member in _members(tar):
                            members += 1
                            if fatal or (members % STOP_CHECK_EVERY == 0 and os.path.exists(task['stop_file'])):
                                error = STOPPED
                                break
                            name = _member_name(member)
                            dests = targets.get(name)
                            if dests is None or name in seen or not member.isfile():
                                continue
                            seen.add(name)
                            try:
                                gz, osm_bytes = model_gzip(tar.extractfile(member).read())
                            except ModelError as e:
                                rows.extend(row_for(d, outcome=e.outcome, error=str(e)) for d in dests)
                                continue
                            md5 = hashlib.md5(gz).digest()
                            for model in dests:
                                row = row_for(model, bytes=len(gz), osm_bytes=osm_bytes, md5=md5.hex())
                                have = present.get(model[3])
                                if have and not overwrite and _same_bytes(have[1], md5.hex(), earlier.get(model[3])):
                                    row.update(outcome=PRESENT, s3_etag=have[1])
                                    rows.append(row)
                                    continue
                                row['outcome'] = REPLACED if have else UPLOADED
                                inflight.append((row, pool.submit(put_model, store, bucket, prefix + model[3], gz,
                                                                  md5)))
                                while len(inflight) >= 2 * threads:
                                    fatal = collect(inflight.popleft()) or fatal
                    finally:
                        while inflight:
                            fatal = collect(inflight.popleft()) or fatal
                    if error is None and fatal is None:
                        _drain(stream)
                        drained = True
            finally:
                code, stderr = _close_stream(stream, proc, errors, drained)
        except (tarfile.TarError, EOFError, zlib.error, OSError) as e:
            error = f'{type(e).__name__}: {e}' + (f" ({task['decompressor']}: {stderr})" if stderr else '')
    if fatal and not error:
        error = STOPPED
    warning = None
    if drained and code not in (None, 0):
        # Every member was read and each model checked against its own CRC, so the uploads stand
        warning = f"{task['decompressor']} exited with code {code} at the end of the tar: {stderr}"

    # The models of the list that were not reached, and why. One that an earlier pass uploaded, and that is
    # still on S3 as that pass left it, keeps that pass's line.
    unreached = STOPPED if error == STOPPED else (TAR_UNREADABLE if error else MISSING_FROM_TAR)
    for name, dests in targets.items():
        if name in seen:
            continue
        for model in dests:
            before, have = earlier.get(model[3]), present.get(model[3])
            if error and before and have and before.get('s3_etag') == have[1]:
                rows.append(dict(before))
            else:
                rows.append(row_for(model, outcome=unreached, error=error or f'the tar has no {name}'))

    seconds = time.monotonic() - started
    summary = dict(
        run=task['run'], job=task['job'], tar=task['tar'], tar_bytes=task['tar_bytes'], models=len(task['models']),
        archives=len(targets),
        outcomes=dict(Counter(r['outcome'] for r in rows)), members_read=members, seconds=round(seconds, 1),
        mb_per_s=round(task['tar_bytes'] / 1e6 / max(seconds, 1e-3), 1), decompressor=task['decompressor'],
        decompressor_exit=code, error=error, warning=warning, host=socket.gethostname(), finished=_now(),
    )
    out = os.path.join(task['log_dir'], f"job{task['job']}")
    _write_atomically(out + '.parquet', pl.DataFrame(rows, schema=OUTCOME_SCHEMA).write_parquet)
    _write_atomically(out + '.json', lambda p: _write_json(p, summary))
    if fatal:
        raise fatal
    return summary


# ---- A run's simulations ---------------------------------------------------------------------------------
@dataclasses.dataclass(frozen=True)
class Run:
    name: str
    folder: str  # buildstockbatch's output_directory
    project_file: str | None = None

    @property
    def tar_dir(self):
        return os.path.join(self.folder, 'results', 'simulation_output')


def resolve_run(entry):
    """A Run from a buildstockbatch project file (its output_directory) or from an output folder."""
    path = os.path.expanduser(str(entry))
    project_file = None
    if os.path.isfile(path) and path.endswith(('.yml', '.yaml')):
        with open(path, encoding='utf-8') as f:
            folder = (yaml.safe_load(f) or {}).get('output_directory')
        if not folder:
            raise ValueError(f'{path} has no output_directory')
        project_file, folder = path, os.path.expanduser(folder)
        if not os.path.isabs(folder):
            folder = os.path.join(os.path.dirname(os.path.abspath(path)), folder)
    else:
        folder = path
    folder = os.path.normpath(folder)
    if not os.path.isdir(os.path.join(folder, 'results', 'simulation_output')):
        raise FileNotFoundError(f'{folder} is not a buildstockbatch output folder: it has no '
                                'results/simulation_output')
    return Run(os.path.basename(folder), folder, project_file)


def read_job_map(folder):
    """(bldg_id, upgrade, job) of every simulation, from the run's job*.json files.

    buildstockbatch writes job001.json, job002.json, ... with "batch": [[building id, upgrade index], ...];
    the index is None for the baseline, else the upgrade number less 1. Job N's archive is
    results/simulation_output/simulations_jobN.tar.gz.
    """
    files = sorted((int(m.group(1)), os.path.join(folder, n)) for n in os.listdir(folder)
                   if (m := JOB_FILE_RE.fullmatch(n)))
    if not files:
        raise FileNotFoundError(f'{folder} has no job*.json files, so which tar holds which simulation is unknown')
    bldgs, upgrades, jobs = [], [], []
    for number, path in files:
        with open(path, encoding='utf-8') as f:
            job = json.load(f)
        job_num = int(job.get('job_num', number))
        for bldg_id, index in job['batch']:
            bldgs.append(int(bldg_id))
            upgrades.append(0 if index is None else int(index) + 1)
            jobs.append(job_num)
    sims = pl.DataFrame({'bldg_id': bldgs, 'upgrade': upgrades, 'job': jobs}, schema=PLAN_SCHEMA)
    twice = sims.filter(pl.struct('bldg_id', 'upgrade').is_duplicated())
    if twice.height:
        raise ValueError(f'{twice.height:,} simulations are in more than one job file of {folder}, '
                         f'for example {twice.row(0, named=True)}')
    return sims


def read_run_results(folder):
    """(bldg_id, upgrade, status, applicable) of every simulation in the run's results parquet files."""
    parquet = os.path.join(folder, 'results', 'parquet')
    files = [(0, os.path.join(parquet, 'baseline', 'results_up00.parquet'))]
    upgrades_dir = os.path.join(parquet, 'upgrades')
    for name in sorted(os.listdir(upgrades_dir)) if os.path.isdir(upgrades_dir) else []:
        m = re.fullmatch(r'upgrade=(\d+)', name)
        if m:
            sub = os.path.join(upgrades_dir, name)
            files += [(int(m.group(1)), os.path.join(sub, f)) for f in sorted(os.listdir(sub))
                      if f.endswith('.parquet')]
    frames = []
    for upgrade, path in files:
        if not os.path.isfile(path):
            raise FileNotFoundError(f'{path} is missing: the run has not been postprocessed by buildstockbatch')
        schema = pl.read_parquet_schema(path)
        for col in ('building_id', STATUS_COL):
            if col not in schema:
                raise ValueError(f'{path} has no {col} column')
        has_applicable = APPLICABLE_COL in schema
        df = pl.read_parquet(path, columns=['building_id', STATUS_COL] + ([APPLICABLE_COL] if has_applicable else []))
        frames.append(df.select(
            pl.col('building_id').cast(pl.Int64).alias('bldg_id'),
            pl.lit(upgrade, pl.Int64).alias('upgrade'),
            pl.col(STATUS_COL).cast(pl.String).alias('status'),
            (pl.col(APPLICABLE_COL).cast(pl.Boolean) if has_applicable else pl.lit(None, pl.Boolean))
            .alias('applicable'),
        ))
    results = pl.concat(frames)
    twice = results.filter(pl.struct('bldg_id', 'upgrade').is_duplicated())
    if twice.height:
        raise ValueError(f'{twice.height:,} simulations have two rows in the results of {folder}, '
                         f'for example {twice.row(0, named=True)}')
    return results


# ---- The release ---------------------------------------------------------------------------------------
def release_files(source, store):
    """{upgrade: file} of the release's published metadata: source, the baseline's file, whose name shows its
    upgrade (upgrade0_agg_basic.parquet), and the files beside it named for another upgrade (upgrade<N>_...)."""
    if source.startswith('s3://'):
        folder, name = source.rsplit('/', 1)
    else:
        folder, name = os.path.split(os.path.abspath(source))
    m = re.search(r'upgrade(0+)(?!\d)', name)
    if not m:
        raise ValueError(f"{source}: give the baseline's metadata file, named for upgrade 0 (for example "
                         'upgrade0_agg_basic.parquet), so that the file of each upgrade is found beside it')
    pattern = re.compile(re.escape(name[:m.start(1)]) + r'(\d+)' + re.escape(name[m.end(1):]))
    if source.startswith('s3://'):
        bucket, prefix = split_s3(folder)
        files = {k[len(prefix):]: f'{folder}/{k[len(prefix):]}' for k, _, _ in store.list_folder(bucket, prefix)[1]}
    else:
        files = {n: os.path.join(folder, n) for n in os.listdir(folder)}
    found = {int(x.group(1)): path for n, path in files.items() if (x := pattern.fullmatch(n))}
    if 0 not in found:
        raise FileNotFoundError(f'{source} does not exist')
    return found


def _read_columns(source, store, columns):
    if source.startswith('s3://'):
        bucket, _, key = source[len('s3://'):].partition('/')
        return store.read_parquet(bucket, key, columns)
    return _parquet_columns(source, columns)


def _as_bool(df, col):
    """A published True/False column as Boolean, written as booleans, numbers or text."""
    if df.schema[col] == pl.String:
        text = pl.col(col).str.strip_chars().str.to_lowercase()
        return pl.when(text.is_in(['true', '1'])).then(True).when(text.is_in(['false', '0'])).then(False)
    return pl.col(col).cast(pl.Boolean)


def read_release_rows(source, store):
    """(rows, upgrades): the rows of the published dataset, one per building and upgrade with weight > 0,
    with the applicability published for them (None when a building's rows disagree), and its upgrades.

    source is the baseline's metadata file (upgrade0_agg_basic.parquet); each upgrade's file is beside it.
    """
    files = release_files(source, store)

    def one(item):
        upgrade, path = item
        df = _read_columns(path, store, ['bldg_id', 'weight', PUBLISHED_APPLICABLE_COL])
        for col in ('bldg_id', 'weight') + ((PUBLISHED_APPLICABLE_COL,) if upgrade else ()):
            if col not in df.columns:
                raise ValueError(f'{path} has no {col} column')
        applicable = (_as_bool(df, PUBLISHED_APPLICABLE_COL) if PUBLISHED_APPLICABLE_COL in df.columns
                      else pl.lit(None, pl.Boolean))
        return (df.filter(pl.col('weight') > 0)
                .group_by(pl.col('bldg_id').cast(pl.Int64))
                .agg(low=applicable.min(), high=applicable.max())
                .select('bldg_id', pl.lit(upgrade, pl.Int64).alias('upgrade'),
                        pl.when(pl.col('low') == pl.col('high')).then(pl.col('low')).alias('published_applicable')))

    with ThreadPoolExecutor(8) as pool:
        rows = pl.concat(list(pool.map(one, sorted(files.items()))))
    if rows.filter(pl.col('upgrade') == 0).is_empty():
        raise ValueError(f'{source} lists no building with weight')
    return rows.sort('upgrade', 'bldg_id'), frozenset(files)


# ---- Plan ------------------------------------------------------------------------------------------------
@dataclasses.dataclass
class _Context:
    mode: str
    bucket: str
    prefix: str
    release_source: str
    release_rows: pl.DataFrame  # bldg_id, upgrade, published_applicable: the rows of the published dataset
    release_ids: pl.Series  # the buildings of the baseline's file
    release_upgrades: frozenset
    include_not_applicable: bool
    tars: frozenset | None
    tar_workers: object
    upload_threads: int
    decompressor: str
    overwrite: bool
    public_check: bool
    store_factory: object
    store: object
    log_dir: str

    @property
    def destination(self):
        return f's3://{self.bucket}/{self.prefix}'


def _digits(col, width):
    return pl.col(col).cast(pl.String).str.zfill(width)


def _model_key_expr():
    """MODEL_KEY as a polars expression over the columns bldg_id and upgrade."""
    upgrade = pl.col('upgrade').cast(pl.String)
    return pl.format('upgrade={}/bldg{}-up{}.osm.gz', upgrade, _digits('bldg_id', 7), upgrade)


def build_plan(run, ctx):
    """(plan, summary): a row for every simulation of the run and every row of the published dataset for the
    run's buildings, with the model to upload under its key and the simulation it comes from (source,
    source_job, member), or the reason there is none."""
    sims = read_job_map(run.folder)
    results = read_run_results(run.folder)
    plan = sims.join(results, on=['bldg_id', 'upgrade'], how='full', coalesce=True)
    run_bldgs = plan['bldg_id'].unique()
    published = (ctx.release_rows.filter(pl.col('bldg_id').is_in(run_bldgs.implode()))
                 .with_columns(published=pl.lit(True)))
    plan = (plan.join(published, on=['bldg_id', 'upgrade'], how='full', coalesce=True)
            .with_columns(pl.col('published').fill_null(False)))
    base = plan.filter(pl.col('upgrade') == 0).select('bldg_id', base_job='job', base_status='status')
    plan = plan.join(base, on='bldg_id', how='left')
    tar_bytes = {}
    for job in pl.concat([plan['job'], plan['base_job']]).drop_nulls().unique().to_list():
        path = os.path.join(run.tar_dir, TAR_NAME.format(job=job))
        if os.path.isfile(path):
            tar_bytes[job] = os.path.getsize(path)

    # The source of a row's model mirrors postprocessing (ComStock.load_data): a simulation that succeeded
    # keeps its own results; one the upgrade did not apply to, or that failed, gets the baseline's results.
    status = pl.col('status')
    from_baseline = pl.col('source') == BASELINE
    plan = plan.with_columns(
        source=pl.when((pl.col('upgrade') == 0) | (status == SUCCESS)).then(pl.lit(OWN))
        .when(status.is_in([INVALID, FAIL])).then(pl.lit(BASELINE))
        .otherwise(pl.lit(None, pl.String)),
        # what the published applicability must then be: the simulation's own for one that succeeded, else False
        run_applicable=pl.when(status == SUCCESS).then(pl.col('applicable').fill_null(True))
        .when(status.is_in([INVALID, FAIL])).then(pl.lit(False))
        .otherwise(pl.lit(None, pl.Boolean)),
    ).with_columns(
        source_job=pl.when(from_baseline).then('base_job').otherwise('job'),
        source_status=pl.when(from_baseline).then('base_status').otherwise('status'),
    )
    in_release = pl.col('bldg_id').is_in(ctx.release_ids.implode())
    mismatch = ((pl.col('upgrade') > 0)
                & ~pl.col('published_applicable').eq_missing(pl.col('run_applicable')))
    reason = (
        pl.when(~pl.col('published') & ~in_release).then(pl.lit(NOT_IN_RELEASE))
        .when(~pl.col('upgrade').is_in(sorted(ctx.release_upgrades))).then(pl.lit(UPGRADE_NOT_IN_RELEASE))
        .when(~pl.col('published')).then(pl.lit(NOT_IN_UPGRADE_FILE))
        .when(status.is_null()).then(pl.lit(NO_RESULT))
        .when(pl.col('job').is_null()).then(pl.lit(NO_JOB))
        .when((pl.col('upgrade') == 0) & (status != SUCCESS)).then(pl.lit(BASELINE_FAILED))
        .when(pl.col('source').is_null()).then(pl.lit(UNKNOWN_STATUS))
        .when(mismatch).then(pl.lit(APPLICABILITY_MISMATCH))
        .when(pl.lit(not ctx.include_not_applicable) & (status == INVALID)).then(pl.lit(NOT_APPLICABLE))
        .when(pl.lit(not ctx.include_not_applicable) & (status == FAIL)).then(pl.lit(FAILED))
        .when(pl.col('source_status').is_null()).then(pl.lit(NO_RESULT))  # the building's baseline
        .when(pl.col('source_status') != SUCCESS).then(pl.lit(BASELINE_FAILED))
        .when(pl.col('source_job').is_null()).then(pl.lit(NO_JOB))
        .when(~pl.col('source_job').is_in(sorted(tar_bytes))).then(pl.lit(NO_TAR))
        .otherwise(pl.lit(None, pl.String))
    )
    plan = (plan.with_columns(reason=reason)
            .with_columns(upload=pl.col('reason').is_null(), model=_model_key_expr(),
                          member=pl.format('up{}/bldg{}/run/data_point.zip',
                                           pl.when(from_baseline).then(pl.lit('00')).otherwise(_digits('upgrade', 2)),
                                           _digits('bldg_id', 7)))
            .sort('bldg_id', 'upgrade'))

    upload = plan.filter('upload')
    reasons = dict(plan.filter(~pl.col('upload')).group_by('reason').len().sort('len', descending=True).iter_rows())
    jobs = upload['source_job'].unique().to_list()
    simulated = plan.filter(pl.col('job').is_not_null() | status.is_not_null())
    summary = dict(
        run=run.name, folder=run.folder, project_file=run.project_file, simulations=simulated.height,
        buildings=run_bldgs.len(), upgrades=sorted(simulated['upgrade'].unique().to_list()),
        buildings_in_release=int(run_bldgs.is_in(ctx.release_ids.implode()).sum()),
        release_buildings=ctx.release_ids.len(), published_rows=published.height, models_to_upload=upload.height,
        by_source={'own': upload.filter(pl.col('source') == OWN).height,
                   'baseline_not_applicable': upload.filter(from_baseline & (status == INVALID)).height,
                   'baseline_failed': upload.filter(from_baseline & (status == FAIL)).height},
        not_uploaded=reasons, problems={r: n for r, n in reasons.items() if r in PROBLEMS},
        tars=len(jobs), tar_bytes=sum(tar_bytes[j] for j in jobs), include_not_applicable=ctx.include_not_applicable,
        release_metadata=ctx.release_source, destination=ctx.destination,
    )
    return plan, summary


SOURCE_TEXT = {
    'own': "the row's own simulation (it succeeded)",
    'baseline_not_applicable': "the building's baseline model: the upgrade did not apply",
    'baseline_failed': "the building's baseline model: the upgrade's simulation failed",
}


def _plan_text(s):
    lines = [f"Plan for {s['run']}", f"  folder        {s['folder']}"]
    if s['project_file']:
        lines.append(f"  project file  {s['project_file']}")
    lines += [
        f"  simulations   {s['simulations']:,}: {s['buildings']:,} buildings, {len(s['upgrades'])} upgrade numbers "
        f"({min(s['upgrades'])}-{max(s['upgrades'])}, 0 is the baseline)",
        f"  in release    {s['buildings_in_release']:,} of the run's buildings "
        f"(the release metadata lists {s['release_buildings']:,} in all), in {s['published_rows']:,} rows of the "
        "published dataset",
        f"  to upload     {s['models_to_upload']:,} models from {s['tars']} tars "
        f"({s['tar_bytes'] / 1e12:.2f} TB to read)",
    ]
    for source, n in s['by_source'].items():
        lines.append(f"                  {n:>11,}  {SOURCE_TEXT[source]}")
    lines.append(f"  not uploaded  {sum(s['not_uploaded'].values()):,}")
    for reason, n in s['not_uploaded'].items():
        lines.append(f"                  {n:>11,}  {reason}{'  <- PROBLEM' if reason in PROBLEMS else ''}")
    lines.append(f"  problems      {sum(s['problems'].values()) if s['problems'] else 'none'}")
    return '\n'.join(lines)


# ---- What is on S3 -------------------------------------------------------------------------------------
def list_models(store, bucket, prefix, bldg_ids=None, threads=32):
    """(models on S3: a DataFrame of bldg_id, upgrade, size, etag; every other key under the prefix).

    With bldg_ids, only those buildings' models are kept, and other keys are not collected.
    """
    folders, files = store.list_folder(bucket, prefix)
    keep = None if bldg_ids is None else set(bldg_ids)
    others = [] if keep is not None else [k for k, _, _ in files]

    def one(folder):
        cols, other = ([], [], [], []), []
        for key, size, etag in store.list_objects(bucket, folder):
            rel = key[len(prefix):]
            m = MODEL_KEY_RE.fullmatch(rel)
            if m and rel == MODEL_KEY.format(bldg_id=int(m.group(2)), upgrade=int(m.group(1))):
                bldg_id = int(m.group(2))
                if keep is None or bldg_id in keep:
                    for c, v in zip(cols, (bldg_id, int(m.group(1)), size, etag)):
                        c.append(v)
            elif keep is None:
                other.append(key)
        return cols, other

    data = {k: [] for k in LISTING_SCHEMA}
    with ThreadPoolExecutor(max(1, min(threads, len(folders)))) as pool:
        for cols, other in pool.map(one, folders):
            for name, values in zip(LISTING_SCHEMA, cols):
                data[name] += values
            others += other
    return pl.DataFrame(data, schema=LISTING_SCHEMA), others


# ---- Transfer ------------------------------------------------------------------------------------------
def read_outcomes(tars_log):
    """What became of each model the tars were read for, as the latest pass that read it left it: the tar logs
    are read oldest first, so that a later pass wins."""
    paths = [os.path.join(tars_log, n) for n in os.listdir(tars_log)
             if re.fullmatch(r'job\d+\.parquet', n)] if os.path.isdir(tars_log) else []
    if not paths:
        return pl.DataFrame(schema=OUTCOME_SCHEMA)
    paths.sort(key=lambda p: (os.path.getmtime(p), p))
    return pl.concat([pl.read_parquet(p).select(list(OUTCOME_SCHEMA)) for p in paths]).unique(
        ['bldg_id', 'upgrade'], keep='last', maintain_order=True)


def _tar_tasks(ctx, run, plan, listing, tars_log):
    """One task per tar that holds the source of a model that is not on S3 as a logged pass of this transfer
    left it (_check: missing, changed since, never compared with its tar, or not the baseline model it should
    be), or of any model with overwrite; largest first. A model the dataset gives the baseline to comes from
    the tar of the baseline simulation."""
    upload = plan.filter('upload')
    if ctx.tars is not None:
        upload = upload.filter(pl.col('source_job').is_in(sorted(ctx.tars)))
    outcomes = read_outcomes(tars_log)
    checked = _check(upload, listing, outcomes)
    done = outcomes.filter(pl.col('outcome').is_in(DONE_OUTCOMES))
    tasks = []
    for (job,), group in checked.group_by(['source_job']):
        to_read = group if ctx.overwrite else group.filter(pl.col('state') != 'ok')
        if to_read.is_empty():
            continue  # every model from this tar is on S3 as a logged pass left it: the tar is not read again
        on_s3 = group.filter(pl.col('state') != 'missing')
        path = os.path.join(run.tar_dir, TAR_NAME.format(job=job))
        tasks.append(dict(
            run=run.name, job=job, tar=path, tar_bytes=os.path.getsize(path), missing=group.height - on_s3.height,
            to_check=int((to_read['state'] != 'missing').sum()), bucket=ctx.bucket, prefix=ctx.prefix,
            models=list(group.select('member', 'bldg_id', 'upgrade', 'model', 'status', 'source').iter_rows()),
            to_read=set(to_read['model'].to_list()),
            present={m: (s, e) for m, s, e in on_s3.select('model', 'size', 'etag').iter_rows()},
            earlier={r['model']: r for r in done.filter(pl.col('job') == job).iter_rows(named=True)},
            overwrite=ctx.overwrite, decompressor=ctx.decompressor, upload_threads=ctx.upload_threads,
            log_dir=tars_log, stop_file=os.path.join(os.path.dirname(tars_log), 'STOP'),
        ))
    return sorted(tasks, key=lambda t: (-t['tar_bytes'], t['job']))


def _first_model(task, decompressor):
    """(model, gzip bytes) of the first model the task is to upload or check that its tar holds, or None. A model
    on S3 with the right bytes is never taken, so the test upload rewrites nothing the pass would not."""
    # one of the keys a data_point.zip goes to is enough here
    models = {m[0]: m for m in task['models'] if m[3] in task['to_read']}
    stream, proc, errors = _open_stream(task['tar'], decompressor)
    try:
        with tarfile.open(fileobj=stream, mode='r|', bufsize=READ_SIZE) as tar:
            for member in _members(tar):
                model = models.get(_member_name(member))
                if model is None or not member.isfile():
                    continue
                try:
                    return model, model_gzip(tar.extractfile(member).read())[0]
                except ModelError:
                    continue
    finally:
        _close_stream(stream, proc, errors, drained=False)
    return None


def _canary(ctx, tasks, tries=3):
    """Uploads one model and reads it back, before any tar is read through. The model is one the pass is to
    upload or check anyway, from the first of the first few tars that yields one; a tar that cannot be read is
    left to the transfer, which logs it."""
    found = None
    for task in tasks[:tries]:
        try:
            found = _first_model(task, ctx.decompressor)
        except (tarfile.TarError, EOFError, zlib.error, OSError) as e:
            logger.warning('%s: job %s could not be read for the test upload (%s: %s)', task['run'], task['job'],
                           type(e).__name__, e)
            continue
        if found:
            break
    if found is None:
        raise TransferRefused(f"none of the first {min(tries, len(tasks))} tars to read yields a model of the plan: "
                              f"nothing to try the upload with (e.g. {tasks[0]['tar']})")
    model, gz = found
    key = ctx.prefix + model[3]
    md5 = hashlib.md5(gz).digest()
    try:
        _, etag = put_model(ctx.store, ctx.bucket, key, gz, md5)
    except FatalS3Error as e:
        raise TransferRefused(f'these AWS keys cannot write to {ctx.destination}: {e}. Use keys that may, or '
                              'upload to a prefix they may write to (README)') from e
    head = ctx.store.head_object(ctx.bucket, key)
    if head is None or head[0] != len(gz) or head[1] != etag:
        raise TransferRefused(f's3://{ctx.bucket}/{key} was uploaded, but reads back as {head}, not '
                              f'{len(gz)} bytes with ETag {etag}')
    notes = ['its ETag is its MD5' if etag == md5.hex() else
             'its ETag is not its MD5 (KMS encryption?), so a later pass knows the models from these logs']
    if ctx.public_check:
        code = ctx.store.public_head(ctx.bucket, key)
        if code:
            raise TransferRefused(
                f's3://{ctx.bucket}/{key} was uploaded, but an anonymous request to read it gets {code}: the models '
                f'would be listed in {ctx.bucket} without anyone being able to download them. Upload them with keys '
                'whose objects the bucket makes public, or to a staging prefix (README)')
        notes.append('anyone can read it')
    logger.info('%s: test upload of s3://%s/%s (%s bytes) read back: %s', tasks[0]['run'], ctx.bucket, key,
                f'{len(gz):,}', '; '.join(notes))


def _workers(setting, n_tasks):
    if setting == 'auto':
        try:
            cpus = len(os.sched_getaffinity(0))
        except AttributeError:
            cpus = os.cpu_count() or 4
        setting = max(1, cpus // 4)  # a worker keeps about 3 cores busy: Python, the decompressor, uploads
    return max(1, min(int(setting), n_tasks))


def _job_end():
    end = os.environ.get('SLURM_JOB_END_TIME')
    if not end or not end.isdigit():
        return ''
    return '; the job ends at ' + datetime.datetime.fromtimestamp(int(end)).strftime('%H:%M')


def transfer_run(ctx, run, plan, listing, run_log):
    """Reads the tars that hold models still missing from S3 and uploads them. Returns the tars' summaries."""
    tars_log = os.path.join(run_log, 'tars')
    os.makedirs(tars_log, exist_ok=True)
    tasks = _tar_tasks(ctx, run, plan, listing, tars_log)
    if not tasks:
        logger.info('%s: every model of the plan is on S3 already, as a logged pass left it; no tar to read',
                    run.name)
        return []
    total = sum(t['tar_bytes'] for t in tasks)
    to_do, to_check = sum(t['missing'] for t in tasks), sum(t['to_check'] for t in tasks)
    logger.info('%s: %d tars to read (%.2f TB) for %s models missing from S3%s, decompressed with %s',
                run.name, len(tasks), total / 1e12, f'{to_do:,}',
                f' and {to_check:,} on S3 to compare with their tar' if to_check else '', ctx.decompressor)
    stop_file = tasks[0]['stop_file']
    if os.path.exists(stop_file):
        os.remove(stop_file)
    _canary(ctx, tasks)
    workers = _workers(ctx.tar_workers, len(tasks))
    logger.info('%s: %d tars at a time, %d uploads at a time each. To stop early, create the file %s',
                run.name, workers, ctx.upload_threads, stop_file)
    summaries, outcomes, fatal, done, started = [], Counter(), None, 0, time.monotonic()

    def progress(task, summary):
        nonlocal done
        summaries.append(summary)
        outcomes.update(summary.get('outcomes', {}))
        done += task['tar_bytes']
        elapsed = max(time.monotonic() - started, 1e-3)
        rate = done / elapsed
        counts = ', '.join(f'{n:,} {o}' for o, n in sorted(summary.get('outcomes', {}).items()))
        trouble = summary.get('error') or summary.get('warning')
        logger.info('%s: tar %d/%d (job %s) in %.1f min, %.0f MB/s: %s%s. Read %.2f of %.2f TB at %.2f GB/s; '
                    'about %.0f min to go%s', run.name, len(summaries), len(tasks), task['job'],
                    summary.get('seconds', 0) / 60, summary.get('mb_per_s', 0), counts or 'nothing',
                    f' ({trouble})' if trouble else '', done / 1e12, total / 1e12, rate / 1e9,
                    (total - done) / rate / 60 if rate else 0, _job_end())

    if workers == 1:
        for task in tasks:
            try:
                summary = process_tar(task, ctx.store)
            except FatalS3Error as e:
                fatal = e
                break
            except Exception as e:  # noqa: BLE001 - one tar's failure must not stop the others
                logger.exception('%s: job %s could not be read', run.name, task['job'])
                summary = dict(job=task['job'], error=f'{type(e).__name__}: {e}')
            progress(task, summary)
    else:
        with ProcessPoolExecutor(workers, mp_context=multiprocessing.get_context('spawn'),
                                 initializer=_init_worker, initargs=(ctx.store_factory,)) as pool:
            futures = {pool.submit(process_tar, task): task for task in tasks}
            for future in as_completed(futures):
                if future.cancelled():
                    continue
                task = futures[future]
                try:
                    summary = future.result()
                except FatalS3Error as e:
                    if fatal is None:
                        fatal = e
                        logger.error('%s: %s. Stopping the other tars', run.name, e)
                        with open(stop_file, 'w', encoding='utf-8') as f:
                            f.write(f'written by the transfer: {e}\n')
                        for other in futures:
                            other.cancel()
                    continue
                except Exception as e:  # noqa: BLE001 - one tar's failure must not stop the others
                    logger.error('%s: job %s could not be read: %s: %s', run.name, task['job'], type(e).__name__, e)
                    summary = dict(job=task['job'], error=f'{type(e).__name__}: {e}')
                progress(task, summary)
    if fatal:
        if os.path.exists(stop_file):
            os.remove(stop_file)
        raise TransferRefused(f'S3 refused an upload: {fatal}')
    if os.path.exists(stop_file):
        logger.warning('%s: stopped early, because %s exists', run.name, stop_file)
    seconds = time.monotonic() - started
    logger.info('%s: read %d tars (%.2f TB) in %.2f h at %.2f GB/s: %s', run.name, len(summaries), done / 1e12,
                seconds / 3600, done / 1e9 / max(seconds, 1e-3),
                ', '.join(f'{n:,} {o}' for o, n in sorted(outcomes.items())) or 'no models')
    return summaries


# ---- Verification --------------------------------------------------------------------------------------
def _check(expected, listing, outcomes):
    """The expected models with what S3 has (size, etag) and a state. Only 'ok' passes, and a transfer pass
    reads the tar of every model that is not 'ok':
    - 'ok': on S3 with the bytes the latest logged pass uploaded or found there, from the tar and simulation
      the plan names
    - 'missing'
    - 'differs': on S3, with other bytes than that pass left there
    - 'not baseline': a row the dataset gives the baseline to, logged with other bytes than the building's
      upgrade=0 model
    - 'unchecked': on S3, but no logged pass compared it with the tar the plan names (its log is gone, or
      something other than this transfer put it there)
    """
    done = (outcomes.filter(pl.col('outcome').is_in(DONE_OUTCOMES))
            .select('bldg_id', 'upgrade', 'md5', 's3_etag', logged_job='job', logged_source='source'))
    last = outcomes.select('bldg_id', 'upgrade', last_outcome='outcome', last_error='error')
    baseline = done.filter(pl.col('upgrade') == 0).select('bldg_id', baseline_md5='md5')
    df = (expected.join(listing, on=['bldg_id', 'upgrade'], how='left')
          .join(done, on=['bldg_id', 'upgrade'], how='left')
          .join(last, on=['bldg_id', 'upgrade'], how='left')
          .join(baseline, on='bldg_id', how='left'))
    planned = ((pl.col('logged_job') == pl.col('source_job'))
               & (pl.col('logged_source') == pl.col('source'))).fill_null(False)
    same = planned & ((pl.col('etag') == pl.col('s3_etag')).fill_null(False)
                      | (pl.col('etag') == pl.col('md5')).fill_null(False))
    not_baseline = (planned & (pl.col('source') == BASELINE)
                    & (pl.col('md5') != pl.col('baseline_md5')).fill_null(False))
    return df.with_columns(state=pl.when(pl.col('size').is_null() | (pl.col('size') <= 0)).then(pl.lit('missing'))
                           .when(not_baseline).then(pl.lit('not baseline'))
                           .when(same).then(pl.lit('ok'))
                           .when(planned).then(pl.lit('differs'))
                           .otherwise(pl.lit('unchecked')))


BAD_STATES = ('missing', 'differs', 'not baseline', 'unchecked')


def _upgrade_table(checked, unexpected):
    counts = checked.group_by('upgrade').agg(
        expected=pl.len(), baseline=(pl.col('source') == BASELINE).sum(), ok=(pl.col('state') == 'ok').sum(),
        missing=(pl.col('state') == 'missing').sum(), differs=pl.col('state').is_in(['differs', 'not baseline']).sum(),
        unchecked=(pl.col('state') == 'unchecked').sum())
    extra = unexpected.group_by('upgrade').agg(unexpected=pl.len())
    table = counts.join(extra, on='upgrade', how='full', coalesce=True).fill_null(0).sort('upgrade')
    cols = ('expected', 'baseline', 'ok', 'missing', 'differs', 'unchecked', 'unexpected')
    lines = ['  upgrade' + ''.join(f'  {c:>10}' for c in cols),
             "           (expected: one model per row of the dataset; baseline: of which the building's baseline",
             '           model; ok: on S3 with the bytes this transfer uploaded or found there)']
    for r in table.iter_rows(named=True):
        lines.append(f"  {r['upgrade']:>7}" + ''.join(f'  {r[c]:>10,}' for c in cols))
    return lines


def _verify(title, expected, listing, outcomes, others, notes, problems, out_dir, file_prefix, ctx):
    """Holds the expected models against the listing; writes <file_prefix>verification.txt and .json,
    <file_prefix>missing.csv and <file_prefix>unexpected.csv. Returns (passed, summary)."""
    checked = _check(expected, listing, outcomes)
    unexpected = listing.join(expected, on=['bldg_id', 'upgrade'], how='anti')
    states = dict(checked.group_by('state').len().iter_rows())
    bad = checked.filter(pl.col('state').is_in(BAD_STATES))
    missing = bad.filter(pl.col('state') == 'missing')
    passed = not (bad.height or unexpected.height or others or problems)
    by_outcome = dict(missing.with_columns(pl.col('last_outcome').fill_null('its tar was never read'))
                      .group_by('last_outcome').len().sort('len', descending=True).iter_rows())
    summary = dict(
        title=title, checked=_now(), result='PASS' if passed else 'FAIL', destination=ctx.destination,
        expected=checked.height, baseline=checked.filter(pl.col('source') == BASELINE).height,
        ok=states.get('ok', 0), unchecked=states.get('unchecked', 0), missing=missing.height,
        differs=states.get('differs', 0), not_baseline=states.get('not baseline', 0), unexpected=unexpected.height,
        other_keys=len(others), problems=problems, notes=notes, missing_by_last_outcome=by_outcome,
    )
    lines = [
        f"{title}: {summary['result']} ({summary['checked']})",
        f"  destination  {ctx.destination}",
        f"  expected     {checked.height:,} models, {summary['baseline']:,} of them the building's baseline model",
        f"  ok           {summary['ok']:,}  (on S3 with the bytes this transfer uploaded or found there)",
        f"  missing      {missing.height:,}" + (
            '  (last outcome: ' + ', '.join(f'{k} {v:,}' for k, v in by_outcome.items()) + ')' if by_outcome else ''),
        f"  differs      {summary['differs']:,}  (on S3, but not the bytes this transfer left there)",
    ]
    if summary['not_baseline']:
        lines.append(f"  not baseline {summary['not_baseline']:,}  (rows given the baseline's results whose model is "
                     "not the building's upgrade=0 model)")
    if summary['unchecked']:
        lines.append(f"  unchecked    {summary['unchecked']:,}  (on S3, but no logged pass compared them with their "
                     "tar: a transfer pass does)")
    lines.append(f"  unexpected   {unexpected.height:,}  (models on S3 that are not to be uploaded)")
    if others:
        lines.append(f"  other keys   {len(others):,}  (not named like a model), e.g. {others[0]}")
    lines += [f'  PROBLEM      {p}' for p in problems] + [f'  note         {n}' for n in notes]
    lines += ['', *_upgrade_table(checked, unexpected)]
    text = '\n'.join(lines)
    base = os.path.join(out_dir, file_prefix)
    with open(base + 'verification.txt', 'w', encoding='utf-8') as f:
        f.write(text + '\n')
    _write_json(base + 'verification.json', summary)
    cols = [c for c in ('run', 'bldg_id', 'upgrade', 'job', 'status', 'source', 'source_job', 'state', 'last_outcome',
                        'last_error', 'model') if c in bad.columns]
    bad.select(cols).with_columns(key=pl.lit(ctx.prefix) + pl.col('model')).write_csv(base + 'missing.csv')
    unexpected.with_columns(key=pl.lit(ctx.prefix) + _model_key_expr()).write_csv(base + 'unexpected.csv')
    if others:
        with open(base + 'other_keys.txt', 'w', encoding='utf-8') as f:
            f.write('\n'.join(others) + '\n')
    (logger.info if passed else logger.error)('%s', text)
    return passed, summary


def verify_run(ctx, run, plan, summary, listing, run_log):
    expected, scope, notes = plan.filter('upload'), listing, []
    if ctx.tars is not None:
        tars = sorted(ctx.tars)
        expected = expected.filter(pl.col('source_job').is_in(tars))
        # the keys of the models from these tars, and of the simulations in them that have no model to upload
        in_tars = plan.filter(pl.when(pl.col('upload')).then(pl.col('source_job').is_in(tars))
                              .otherwise(pl.col('job').is_in(tars).fill_null(False))).select('bldg_id', 'upgrade')
        scope = listing.join(in_tars, on=['bldg_id', 'upgrade'], how='semi')
        notes.append(f'only the models of tars {tars} are checked (tars=...)')
    problems = [f'{n:,} simulations or rows of the dataset: {r}' for r, n in summary['problems'].items()]
    outcomes = read_outcomes(os.path.join(run_log, 'tars'))
    return _verify(f'Verification of {run.name}', expected, scope, outcomes, [], notes, problems, run_log, '', ctx)


def verify_release(ctx, runs):
    """Every row of the published dataset in exactly one run, and the destination holding the release's models
    and nothing else. Writes release_verification.* in the log folder. Returns True when it passes."""
    logger.info('Verifying the release: %d runs, %s rows of the published dataset (%s buildings), at %s', len(runs),
                f'{ctx.release_rows.height:,}', f'{ctx.release_ids.len():,}', ctx.destination)
    expected, outcomes, owners, covered, problems = [], [], [], [], []
    for run in runs:
        plan, summary = build_plan(run, ctx)
        expected.append(plan.filter('upload').with_columns(run=pl.lit(run.name)))
        outcomes.append(read_outcomes(os.path.join(ctx.log_dir, run.name, 'tars')))
        simulated = plan.filter(pl.col('job').is_not_null() | pl.col('status').is_not_null())
        owners.append(simulated.select('bldg_id').unique().with_columns(run=pl.lit(run.name)))
        covered.append(plan.filter('published').select('bldg_id', 'upgrade'))
        problems += [f'{run.name}: {n:,} simulations or rows of the dataset: {r}'
                     for r, n in summary['problems'].items()]
    owners = pl.concat(owners)
    twice = owners.filter(pl.col('bldg_id').is_duplicated())
    if twice.height:
        problems.append(f"{twice['bldg_id'].n_unique():,} buildings are in more than one run, e.g. "
                        f"{twice['bldg_id'][0]}")
    orphans = ctx.release_rows.join(pl.concat(covered), on=['bldg_id', 'upgrade'], how='anti')
    if orphans.height:
        some = orphans['bldg_id'].unique().sort().head(5).to_list()
        problems.append(f"{orphans.height:,} rows of the published dataset ({orphans['bldg_id'].n_unique():,} "
                        f'buildings) are in none of the runs, e.g. buildings {some}: is a run missing from the list?')
        orphans.write_csv(os.path.join(ctx.log_dir, 'release_rows_without_run.csv'))
    listing, others = list_models(ctx.store, ctx.bucket, ctx.prefix)
    expected = pl.concat(expected).unique(['bldg_id', 'upgrade'], keep='first', maintain_order=True)
    outcomes = pl.concat(outcomes).unique(['bldg_id', 'upgrade'], keep='last', maintain_order=True)
    notes = [f"runs: {', '.join(r.name for r in runs)}",
             f'the published dataset has {ctx.release_rows.height:,} rows: {expected.height:,} have a model to upload'
             + ('' if ctx.include_not_applicable else
                " (include_not_applicable=False: rows given the baseline's results have none)")]
    passed, _ = _verify('Verification of the release', expected, listing, outcomes, others, notes, problems,
                        ctx.log_dir, 'release_', ctx)
    return passed


# ---- One run, and the whole transfer -----------------------------------------------------------------------
def _status_path(ctx, run):
    return os.path.join(ctx.log_dir, run.name, 'status.json')


def _write_status(ctx, run, state, message=''):
    """The run's result, for _release_ready. tars: None after a pass over every tar, else the tars it read."""
    _write_json(_status_path(ctx, run), dict(
        run=run.name, mode=ctx.mode, state=state, message=message, finished=_now(), host=socket.gethostname(),
        slurm_job_id=os.environ.get('SLURM_JOB_ID'), array_job_id=os.environ.get('SLURM_ARRAY_JOB_ID'),
        array_task_id=os.environ.get('SLURM_ARRAY_TASK_ID'), destination=ctx.destination,
        tars=None if ctx.tars is None else sorted(ctx.tars)))


def _do_run(ctx, run):
    """Plans, transfers (mode 'transfer') and verifies one run. Returns True when it passes."""
    run_log = os.path.join(ctx.log_dir, run.name)
    os.makedirs(run_log, exist_ok=True)
    handler = logging.FileHandler(os.path.join(run_log, 'transfer.log'), encoding='utf-8')
    handler.setFormatter(logging.Formatter('%(asctime)s %(levelname)s %(message)s'))
    logger.addHandler(handler)
    try:
        logger.info('%s: %s pass on %s (Slurm job %s); logs in %s', run.name, ctx.mode, socket.gethostname(),
                    os.environ.get('SLURM_JOB_ID', 'none'), run_log)
        plan, summary = build_plan(run, ctx)
        _write_atomically(os.path.join(run_log, 'plan.parquet'), plan.write_parquet)
        listing, _ = list_models(ctx.store, ctx.bucket, ctx.prefix, bldg_ids=plan['bldg_id'].unique().to_list())
        there = plan.filter('upload').join(listing, on=['bldg_id', 'upgrade'], how='semi').height
        text = _plan_text(summary) + f"\n  on S3 now     {there:,} of the models to upload, under {ctx.destination}"
        summary['on_s3_before'] = there
        with open(os.path.join(run_log, 'plan.txt'), 'w', encoding='utf-8') as f:
            f.write(text + '\n')
        _write_json(os.path.join(run_log, 'plan.json'), summary)
        logger.info('%s', text)
        if ctx.mode == 'plan':
            return not summary['problems']
        if ctx.mode == 'transfer':
            try:
                transfer_run(ctx, run, plan, listing, run_log)
            except TransferRefused as e:
                logger.error('%s: %s', run.name, e)
                _write_status(ctx, run, 'FAIL', str(e))
                return False
            listing, _ = list_models(ctx.store, ctx.bucket, ctx.prefix, bldg_ids=plan['bldg_id'].unique().to_list())
        passed, _ = verify_run(ctx, run, plan, summary, listing, run_log)
        _write_status(ctx, run, 'PASS' if passed else 'FAIL')
        return passed
    except Exception as e:
        logger.exception('%s: the %s pass stopped', run.name, ctx.mode)
        if ctx.mode != 'plan':
            _write_status(ctx, run, 'FAIL', f'{type(e).__name__}: {e}')
        return False
    finally:
        logger.removeHandler(handler)
        handler.close()


def _runs_for_this_task(runs):
    """The runs this process handles: all of them, or, in a Slurm job array, the run of its task (task i
    handles runs[i - 1])."""
    task = os.environ.get('SLURM_ARRAY_TASK_ID')
    if task is None:
        return runs
    index = int(task)
    if not 1 <= index <= len(runs):
        raise ValueError(f'this is task {index} of a job array, but there are {len(runs)} runs: number the array '
                         f"from 1 to {len(runs)}, array='1-{len(runs)}'")
    return [runs[index - 1]]


def _release_ready(ctx, runs):
    """Whether every run has been through, so that the release can be verified now, and by this process.

    In a job array, each task looks once its own run is done, and the first to find every run done (this
    array's tasks, or a pass of another job that passed) verifies the release. A pass that read only some tars
    (tars=..., the test step) leaves its run to come: the test before an upload does not count as the run.
    """
    array = os.environ.get('SLURM_ARRAY_JOB_ID')
    waiting = []
    for run in runs:
        try:
            with open(_status_path(ctx, run), encoding='utf-8') as f:
                status = json.load(f)
        except (OSError, ValueError):
            waiting.append(run.name)
            continue
        if status.get('tars') is not None:  # a status written before passes recorded their tars has none
            waiting.append(f"{run.name} (so far only a pass over tars {status['tars']})")
        elif array is not None and status.get('array_job_id') != array and status.get('state') != 'PASS':
            waiting.append(run.name)
    if waiting:
        logger.info("The release is verified once every run has been through; still to come: %s. (Or run again "
                    "with mode='verify'.)", ', '.join(waiting))
        return False
    if array is None:
        return True
    try:  # one task of the array verifies the release
        os.close(os.open(os.path.join(ctx.log_dir, f'.release_verified_by_{array}'),
                         os.O_CREAT | os.O_EXCL | os.O_WRONLY))
    except FileExistsError:
        return False
    return True


def transfer_models_to_s3(runs, destination, release_metadata, mode='transfer', include_not_applicable=True,
                          tars=None, log_dir=None, tar_workers='auto', upload_threads=8, decompressor='auto',
                          overwrite=False, public_read_check='auto', store_factory=S3Store):
    """Uploads the building energy models of a release's runs to S3 and verifies them (module docstring).

    :param runs: the runs of the release: buildstockbatch output folders or project files (.yml). In a Slurm
        job array, task i handles runs[i - 1], and the last task to finish also verifies the release.
    :param destination: s3:// folder of the models, e.g. s3://<bucket>/<release>/building_energy_models/
    :param release_metadata: the release's published baseline metadata file, upgrade0_agg_basic.parquet (s3://
        or local), with the file of each upgrade beside it: each has bldg_id, weight and (for an upgrade)
        applicability columns, and a model is uploaded for each of their rows with weight > 0
    :param mode: 'plan' (count only), 'transfer' (upload what is missing, then verify) or 'verify'
    :param include_not_applicable: True: a row the dataset gives the baseline's results (the upgrade did not
        apply, or its simulation failed) gets the building's baseline model, as the dataset does. False: such
        rows get no model; only the simulations an upgrade applied to, and that succeeded, are uploaded
    :param tars: None for every tar, or job numbers to read only those tars (a test)
    :param log_dir: default postprocessing/output/model_transfer/<release name>/
    :param tar_workers: tars read at a time ('auto': a quarter of the cores)
    :param upload_threads: uploads at a time per tar
    :param decompressor: 'auto' (pigz, else gzip, else Python), 'pigz', 'gzip' or 'python'
    :param overwrite: read every tar and upload every model again, even when it is on S3
    :param public_read_check: 'auto' (for the public OEDI bucket), True or False: after the first upload, check
        that an anonymous request can read it, and stop if not
    :param store_factory: makes the S3 calls; tests replace it
    :return: 0 when everything this call checked passed, else 1 (a job's exit code)
    """
    if mode not in MODES:
        raise ValueError(f"mode is one of {', '.join(MODES)}, not {mode!r}")
    if isinstance(runs, (str, os.PathLike)):
        runs = [runs]
    all_runs = [resolve_run(r) for r in runs]
    if not all_runs:
        raise ValueError('runs is empty')
    names = Counter(r.name for r in all_runs)
    if any(n > 1 for n in names.values()):
        raise ValueError(f'two runs have the same folder name: {[k for k, n in names.items() if n > 1]}')
    bucket, prefix = split_s3(destination)
    if not prefix:
        raise ValueError(f'{destination}: give the folder of the models, not a whole bucket')
    if tar_workers != 'auto' and int(tar_workers) < 1:
        raise ValueError(f"tar_workers is 'auto' or a number of tars, not {tar_workers!r}")
    mine = _runs_for_this_task(all_runs)
    if log_dir is None:
        parts = [p for p in prefix.split('/') if p]
        name = parts[-2] if len(parts) > 1 and parts[-1] == 'building_energy_models' else parts[-1]
        log_dir = os.path.join(PP_DIR, 'output', 'model_transfer', name)
    os.makedirs(log_dir, exist_ok=True)
    if logger.getEffectiveLevel() > logging.INFO:
        logger.setLevel(logging.INFO)
    store = store_factory()
    try:
        who = store.identity()
    except Exception as e:  # noqa: BLE001 - said once, plainly, instead of a traceback from the first S3 call
        raise RuntimeError(f'No usable AWS credentials ({type(e).__name__}: {e}). On Kestrel, KESTREL_JOB '
                           "aws='machine' gives the job the buildstock machine keys") from e
    logger.info('AWS identity: %s', who)
    rows, upgrades = read_release_rows(release_metadata, store)
    release_ids = rows.filter(pl.col('upgrade') == 0)['bldg_id'].unique().sort()
    applicable = dict(rows.filter(pl.col('upgrade') > 0).group_by('published_applicable').len().iter_rows())
    logger.info("Release metadata %s: %s buildings with weight; upgrades %d-%d (%d files), %s rows in all; the "
                "upgrades' rows: %s applicable, %s not (given the baseline's results)", release_metadata,
                f'{release_ids.len():,}', min(upgrades), max(upgrades), len(upgrades), f'{rows.height:,}',
                f'{applicable.get(True, 0):,}', f'{applicable.get(False, 0):,}')
    ctx = _Context(
        mode=mode, bucket=bucket, prefix=prefix, release_source=release_metadata, release_rows=rows,
        release_ids=release_ids, release_upgrades=upgrades, include_not_applicable=include_not_applicable,
        tars=None if tars is None else frozenset(int(t) for t in tars), tar_workers=tar_workers,
        upload_threads=int(upload_threads),
        decompressor=resolve_decompressor(decompressor) if mode == 'transfer' else decompressor,
        overwrite=overwrite, public_check=(bucket in PUBLIC_BUCKETS if public_read_check == 'auto'
                                           else bool(public_read_check)),
        store_factory=store_factory, store=store, log_dir=log_dir)
    passed = [_do_run(ctx, run) for run in mine]
    if mode == 'plan':
        pass
    elif ctx.tars is not None:
        logger.info('tars=... reads only some tars, so the release as a whole is not verified')
    elif _release_ready(ctx, all_runs):
        try:
            passed.append(verify_release(ctx, all_runs))
        except Exception:
            logger.exception('The release could not be verified')
            passed.append(False)
    logger.info('%s. Logs: %s', 'PASS' if all(passed) else 'FAIL', log_dir)
    return 0 if all(passed) else 1
