"""
Parquet cache for processed gap model frames.

Each cached frame is `{name}.parquet` with a sidecar `{name}.meta.json` holding the parameters it was built from and
its schema. A cached frame is reused only if the stored parameters equal the requested ones and CACHE_VERSION matches,
so changing a source version, year or option rebuilds it instead of silently reusing stale data.
"""
import json
import logging
import os

import polars as pl

logger = logging.getLogger(__name__)

# bump when the layout or content of cached frames changes for the same parameters
CACHE_VERSION = 2


def _meta_path(path):
    return path[:-len('.parquet')] + '.meta.json'


def load_or_build(processed_dir, name, params, build, reload=True, save=True):
    """
    Return the cached frame `name` if `reload` and its parameters match `params`; otherwise call `build()`
    (which must return a polars DataFrame) and cache the result when `save`.
    """
    path = os.path.join(processed_dir, f'{name}.parquet')
    meta = {'cache_version': CACHE_VERSION, 'params': {k: _jsonable(v) for k, v in params.items()}}
    if reload and os.path.exists(path) and os.path.exists(_meta_path(path)):
        with open(_meta_path(path)) as f:
            stored = json.load(f)
        if {k: stored.get(k) for k in meta} == meta:
            logger.info(f'Reloading {name} from {path}')
            return pl.read_parquet(path)
        logger.info(f'Cached {name} was built with different parameters ({stored.get("params")}); rebuilding.')
    df = build()
    if save:
        os.makedirs(processed_dir, exist_ok=True)
        df.write_parquet(path)
        meta['schema'] = {c: str(t) for c, t in df.schema.items()}
        meta['rows'] = df.height
        with open(_meta_path(path), 'w') as f:
            json.dump(meta, f, indent=1)
    return df


def _jsonable(v):
    if isinstance(v, (list, tuple)):
        return [_jsonable(x) for x in v]
    if isinstance(v, (str, int, float, bool)) or v is None:
        return v
    return str(v)
