# ComStock™, Copyright (c) 2025 Alliance for Sustainable Energy, LLC. All rights reserved.
# See top level LICENSE.txt file for license terms.
"""Run one ComStock step for many upgrades at once, in worker processes sized to the machine.

The per-upgrade steps -- building the cached simulation outputs, the bills, the S3 export --
are independent of each other once the stock allocation is drawn, and each reads its inputs
from the run's cache files. Done one upgrade at a time they used about 8 of a Kestrel node's
104 cores for 73 minutes on the 2026 R1 full run. run_per_upgrade hands them to worker
processes instead, as many as the CPUs and the memory allow.

HOW MANY WORKERS. CSPP_WORKERS sets it: a number, or 'auto' (the default). 'auto' starts
workers only inside a Slurm job on Kestrel (a batch job or an salloc session); anywhere else --
a laptop, a workstation, a Kestrel login node -- it runs every upgrade in this process, as
before, and a number in CSPP_WORKERS is the way to use workers there. In a Kestrel job, 'auto'
runs the first upgrade alone in one worker, measures how long it took, its peak memory and how long the
worker took to start, then sizes the pool for the rest from the memory still available (the
Slurm job's memory limit) and the CPUs this process
may use (4 per worker). It then estimates the rest's time both ways -- one after another in
this process, or in the pool, with the start-up and each upgrade taking CONTENTION times as
long beside the others -- and starts the pool only when it is expected to save at least
MIN_SAVING_SECONDS. A step that reused its caches, or a run with few upgrades, therefore runs
in this process; many quick upgrades add up and go to the pool. CSPP_WORKERS=1 keeps
everything in this process, exactly as before.

PROCESSES, NOT THREADS. The steps change the ComStock object (unweighted_weighted_map grows in
the bills step and shrinks in the export), so each worker gets its own copy. The object is
light at these points: its data are lazy scans of the cache files, not loaded frames.
run_per_upgrade copies it once per worker, and the caller decides what of the workers' changes
to keep.

SPAWNED WORKERS. Each worker starts a fresh Python (the 'spawn' method, the only one Windows
has) rather than forking a process whose polars thread pool is already running. On Windows a
driver must start its work under `if __name__ == '__main__':`, as the templates do; when one
does not, the workers fail to start and the step runs in this process with a warning.
"""

from __future__ import annotations

import logging
import math
import multiprocessing
import os
import pickle
import sys
import time
from concurrent.futures import ProcessPoolExecutor, as_completed
from concurrent.futures.process import BrokenProcessPool

logger = logging.getLogger(__name__)

THREADS_PER_WORKER = 4      # polars threads a worker needs to keep pace; caps workers at cpus // 4
MEMORY_HEADROOM = 1.3       # each worker is assumed to need its pilot's peak times this
MEMORY_RESERVE = 0.10       # share of the available memory left alone
MIN_SAVING_SECONDS = 60     # workers only when they are expected to save at least this
CONTENTION = 1.25           # an upgrade's time in a worker beside others, relative to alone
                            # (bills on Kestrel, 10k_6: 21 s alone, 23-27 s beside 3 others)
GIB = 2 ** 30


# ---------------------------------------------------------------------------
# what this process may use
# ---------------------------------------------------------------------------
def configured_workers() -> int | None:
    """CSPP_WORKERS as a number of workers, or None for 'auto'."""
    raw = os.environ.get('CSPP_WORKERS', '').strip().lower()
    if raw in ('', 'auto'):
        return None
    try:
        return max(1, int(raw))
    except ValueError:
        logger.warning(f"CSPP_WORKERS={raw!r} is neither a number nor 'auto'; using 'auto'")
        return None


def auto_starts_workers() -> bool:
    """Whether CSPP_WORKERS=auto may start workers here: only inside a Slurm job on Kestrel."""
    from .kestrel import where
    return where() == 'compute' and bool(os.environ.get('SLURM_JOB_ID'))


_told_auto_is_off = False


def _say_auto_is_off() -> None:
    global _told_auto_is_off
    if not _told_auto_is_off:
        _told_auto_is_off = True
        logger.info("CSPP_WORKERS=auto: not inside a Kestrel job, so every upgrade runs in this process; "
                    "set CSPP_WORKERS to a number to use worker processes here")


def available_cpus() -> int:
    """CPUs this process may run on: the Slurm allocation or cpuset on Linux, else all of them."""
    try:
        return max(1, len(os.sched_getaffinity(0)))
    except AttributeError:          # Windows and macOS
        return max(1, os.cpu_count() or 1)


def _read_int(path: str) -> int | None:
    try:
        with open(path) as f:
            raw = f.read().strip()
    except OSError:
        return None
    if not raw or raw == 'max':
        return None
    try:
        return int(raw)
    except ValueError:
        return None


def _stat_value(path: str, key: str) -> int:
    """One counter of a cgroup memory.stat file, or 0."""
    try:
        with open(path) as f:
            for line in f:
                name, _, value = line.partition(' ')
                if name == key:
                    return int(value)
    except (OSError, ValueError):
        pass
    return 0


def _cgroup_memory_free() -> int | None:
    """Memory left under this process's cgroup limit (Slurm jobs, containers), or None.

    The cgroup's usage counts the cache of files the job read or wrote, which the kernel gives
    back under pressure. Its inactive part is counted as free, as container tools count a
    working set; otherwise a job that has written many GB looks out of memory."""
    try:
        with open('/proc/self/cgroup') as f:
            lines = f.read().splitlines()
    except OSError:
        return None
    best = None
    for line in lines:
        _, controllers, path = line.split(':', 2)
        if controllers == '':                       # cgroup v2: walk up to the tightest limit
            parts = path.strip('/').split('/') if path.strip('/') else []
            for i in range(len(parts), -1, -1):
                d = '/sys/fs/cgroup/' + '/'.join(parts[:i])
                limit, used = _read_int(f'{d}/memory.max'), _read_int(f'{d}/memory.current')
                if limit and used is not None:
                    used = max(0, used - _stat_value(f'{d}/memory.stat', 'inactive_file'))
                    free = limit - used
                    best = free if best is None else min(best, free)
        elif 'memory' in controllers.split(','):    # cgroup v1
            d = f'/sys/fs/cgroup/memory{path}'
            limit = _read_int(f'{d}/memory.limit_in_bytes')
            used = _read_int(f'{d}/memory.usage_in_bytes')
            if limit and used is not None and limit < 2 ** 60:
                used = max(0, used - _stat_value(f'{d}/memory.stat', 'total_inactive_file'))
                free = limit - used
                best = free if best is None else min(best, free)
    return best


def _windows_memory_free() -> int | None:
    import ctypes

    class MEMORYSTATUSEX(ctypes.Structure):
        _fields_ = [('dwLength', ctypes.c_ulong), ('dwMemoryLoad', ctypes.c_ulong),
                    ('ullTotalPhys', ctypes.c_ulonglong), ('ullAvailPhys', ctypes.c_ulonglong),
                    ('ullTotalPageFile', ctypes.c_ulonglong), ('ullAvailPageFile', ctypes.c_ulonglong),
                    ('ullTotalVirtual', ctypes.c_ulonglong), ('ullAvailVirtual', ctypes.c_ulonglong),
                    ('ullAvailExtendedVirtual', ctypes.c_ulonglong)]
    stat = MEMORYSTATUSEX()
    stat.dwLength = ctypes.sizeof(MEMORYSTATUSEX)
    if not ctypes.windll.kernel32.GlobalMemoryStatusEx(ctypes.byref(stat)):
        return None
    return int(stat.ullAvailPhys)


def available_memory() -> int | None:
    """Bytes of memory free for new workers, or None when it cannot be told.

    The smaller of the machine's free memory and what is left under a cgroup limit, which
    is how a Slurm job's --mem (or a whole node) is enforced on Kestrel.
    """
    free = []
    if sys.platform == 'win32':
        try:
            free.append(_windows_memory_free())
        except Exception:                           # noqa: BLE001
            pass
    else:
        try:
            with open('/proc/meminfo') as f:
                for line in f:
                    if line.startswith('MemAvailable:'):
                        free.append(int(line.split()[1]) * 1024)
                        break
        except OSError:
            try:                                    # macOS
                free.append(os.sysconf('SC_PAGE_SIZE') * os.sysconf('SC_AVPHYS_PAGES'))
            except (ValueError, OSError, AttributeError):
                pass
        free.append(_cgroup_memory_free())
    free = [f for f in free if f]
    return min(free) if free else None


def peak_memory() -> int | None:
    """This process's peak resident memory in bytes, or None."""
    if sys.platform == 'win32':
        try:
            import ctypes
            from ctypes import wintypes

            class PMC(ctypes.Structure):
                _fields_ = [('cb', wintypes.DWORD), ('PageFaultCount', wintypes.DWORD),
                            ('PeakWorkingSetSize', ctypes.c_size_t), ('WorkingSetSize', ctypes.c_size_t),
                            ('QuotaPeakPagedPoolUsage', ctypes.c_size_t), ('QuotaPagedPoolUsage', ctypes.c_size_t),
                            ('QuotaPeakNonPagedPoolUsage', ctypes.c_size_t),
                            ('QuotaNonPagedPoolUsage', ctypes.c_size_t),
                            ('PagefileUsage', ctypes.c_size_t), ('PeakPagefileUsage', ctypes.c_size_t)]
            counters = PMC()
            counters.cb = ctypes.sizeof(PMC)
            k32 = ctypes.windll.kernel32
            k32.GetCurrentProcess.restype = wintypes.HANDLE
            psapi = ctypes.windll.psapi
            psapi.GetProcessMemoryInfo.argtypes = [wintypes.HANDLE, ctypes.POINTER(PMC), wintypes.DWORD]
            if psapi.GetProcessMemoryInfo(k32.GetCurrentProcess(), ctypes.byref(counters), counters.cb):
                return int(counters.PeakWorkingSetSize)
        except Exception:                           # noqa: BLE001
            return None
        return None
    try:
        import resource
        peak = resource.getrusage(resource.RUSAGE_SELF).ru_maxrss
    except Exception:                               # noqa: BLE001
        return None
    return int(peak) if sys.platform == 'darwin' else int(peak) * 1024


def size_pool(n_tasks: int, pilot_peak: int | None, free: int | None, cpus: int) -> tuple[int, str]:
    """Workers for n_tasks given one task's peak memory, the free memory and the CPUs."""
    by_cpu = max(1, cpus // THREADS_PER_WORKER)
    if pilot_peak is None or free is None:
        return 1, 'the memory a worker needs or the memory free could not be measured'
    by_mem = int(free * (1 - MEMORY_RESERVE) // (pilot_peak * MEMORY_HEADROOM))
    n = max(1, min(n_tasks, by_cpu, by_mem))
    why = (f'{cpus} CPUs allow {by_cpu}; {free / GIB:.1f} GiB free at '
           f'{pilot_peak / GIB:.1f} GiB per worker allow {max(by_mem, 0)}')
    return n, why


def expected_seconds(task_seconds: float, n_tasks: int, workers: int,
                     startup_seconds: float) -> tuple[float, float]:
    """Estimated time for n_tasks more upgrades (in this process, in a pool of `workers`),
    from the pilot's time and its worker's start-up time."""
    here = task_seconds * n_tasks
    pooled = startup_seconds + task_seconds * CONTENTION * math.ceil(n_tasks / max(1, workers))
    return here, pooled


def _minutes(seconds: float) -> str:
    return f'{seconds:.0f} s' if seconds < 120 else f'{seconds / 60:.0f} min'


# ---------------------------------------------------------------------------
# the workers
# ---------------------------------------------------------------------------
_OBJ = None


def _init_worker(state: bytes, log_level: int) -> None:
    global _OBJ
    root = logging.getLogger()
    if not root.handlers:
        logging.basicConfig(level=log_level,
                            format='%(levelname)s:%(processName)s:%(name)s:%(message)s')
    else:
        root.setLevel(log_level)
    import polars as pl
    pl.enable_string_cache()
    _OBJ = pickle.loads(state)


def _run_task(method: str, upgrade_id, kwargs: dict):
    t0 = time.time()
    result = getattr(_OBJ, method)(upgrade_id, **kwargs)
    return result, getattr(_OBJ, 'unweighted_weighted_map', None), time.time() - t0, peak_memory()


def _picklable_state(obj) -> bytes | None:
    try:
        return pickle.dumps(obj, protocol=pickle.HIGHEST_PROTOCOL)
    except Exception as exc:                        # noqa: BLE001
        logger.warning(f'{type(obj).__name__} cannot be copied to worker processes ({exc}); '
                       'running the step in this process')
        return None


class _Pool:
    """A spawned process pool with the object loaded once per worker, and polars limited to
    its share of the CPUs. POLARS_MAX_THREADS is read when a worker imports polars, so it is
    set here only while the workers start; this process's own polars pool is already sized."""

    def __init__(self, state: bytes, workers: int, threads: int):
        self.workers, self.threads = workers, threads
        self._saved = os.environ.get('POLARS_MAX_THREADS')
        os.environ['POLARS_MAX_THREADS'] = str(threads)
        self.pool = ProcessPoolExecutor(max_workers=workers,
                                        mp_context=multiprocessing.get_context('spawn'),
                                        initializer=_init_worker,
                                        initargs=(state, logging.getLogger().getEffectiveLevel()))

    def __enter__(self):
        return self.pool

    def __exit__(self, exc_type, exc, tb):
        self.pool.shutdown(wait=True, cancel_futures=exc_type is not None)
        if self._saved is None:
            os.environ.pop('POLARS_MAX_THREADS', None)
        else:
            os.environ['POLARS_MAX_THREADS'] = self._saved
        return False


def run_per_upgrade(obj, method: str, calls, label: str = '', in_process: bool = False) -> dict:
    """Call obj.<method>(upgrade_id, **kwargs) for every (upgrade_id, kwargs) in calls.

    Returns {upgrade_id: (result, unweighted_weighted_map after that call)} in the order of
    `calls`. In this process the map is obj's own; from a worker it is the worker's copy,
    and obj is left unchanged -- the caller keeps what it needs. in_process=True runs every
    call here, for a step whose other changes to obj must be kept.

    Raises what the method raises, as the serial loop did; the other upgrades are cancelled.
    """
    calls = [(u, dict(kw or {})) for u, kw in calls]
    what = label or method
    out = {}

    def here(todo):
        for u, kw in todo:
            out[u] = (getattr(obj, method)(u, **kw), getattr(obj, 'unweighted_weighted_map', None))

    requested = configured_workers()
    if in_process or requested == 1 or len(calls) < 2:
        here(calls)
        return out
    if requested is None and not auto_starts_workers():
        _say_auto_is_off()
        here(calls)
        return out
    if not _main_is_guarded():
        logger.warning(f"{what}: the driver does not start its work under `if __name__ == '__main__':`, "
                       'which worker processes need; running in this process')
        here(calls)
        return out
    state = _picklable_state(obj)
    if state is None:
        here(calls)
        return out
    cpus = available_cpus()
    rest = calls
    if requested is None:
        # The pilot: one upgrade alone, to learn what a worker costs. A non-baseline upgrade when
        # there is one: the baseline's step processes half the rows the others do.
        pilot = next((c for c in calls if int(c[0]) != 0), calls[0])
        rest = [c for c in calls if c is not pilot]
        t0 = time.time()
        try:
            with _Pool(state, 1, max(1, cpus)) as pool:
                res, umap, secs, peak = pool.submit(_run_task, method, pilot[0], pilot[1]).result()
        except BrokenProcessPool as exc:
            raise RuntimeError(_BROKEN.format(what=what, exc=exc)) from exc
        startup = max(0.0, time.time() - t0 - secs)     # starting the worker, loading the object
        out[pilot[0]] = (res, umap)
        workers, why = size_pool(len(rest), peak, available_memory(), cpus)
        alone, pooled = expected_seconds(secs, len(rest), workers, startup)
        head = (f'{what}: upgrade {pilot[0]} took {secs:.0f} s (worker start {startup:.0f} s) and peaked '
                f'at {(peak or 0) / GIB:.1f} GiB; ')
        if workers <= 1 or alone - pooled < MIN_SAVING_SECONDS:
            logger.info(head + f'the other {len(rest)} run in this process (about {_minutes(alone)}; '
                        f'{workers} worker(s) would take about {_minutes(pooled)}; {why})')
            here(rest)
            return _ordered(out, calls)
        logger.info(head + f'{workers} worker(s) for the other {len(rest)} (about {_minutes(pooled)} '
                    f'instead of {_minutes(alone)}; {why})')
    else:
        workers = min(requested, len(calls))
        logger.info(f'{what}: {workers} worker(s) for {len(calls)} upgrades (CSPP_WORKERS={requested})')
    threads = max(1, cpus // workers)
    t0 = time.time()
    try:
        with _Pool(state, workers, threads) as pool:
            futures = {pool.submit(_run_task, method, u, kw): u for u, kw in rest}
            for i, fut in enumerate(as_completed(futures), 1):
                u = futures[fut]
                res, umap, secs, peak = fut.result()
                out[u] = (res, umap)
                logger.info(f'{what}: upgrade {u} done in {secs:.0f} s, worker peak '
                            f'{(peak or 0) / GIB:.1f} GiB ({i} of {len(rest)})')
    except BrokenProcessPool as exc:
        raise RuntimeError(_BROKEN.format(what=what, exc=exc)) from exc
    logger.info(f'{what}: {len(rest)} upgrades in {time.time() - t0:.0f} s with {workers} workers')
    return _ordered(out, calls)


def keep_map_of_last(obj, done: dict) -> None:
    """After run_per_upgrade: leave obj.unweighted_weighted_map as a serial loop would have.

    Every upgrade's step changes the map the same way, so the copy returned with the last
    upgrade is the state the loop ended in. Nothing to do when the steps ran in this process.
    """
    if not done:
        return
    umap = list(done.values())[-1][1]
    current = getattr(obj, 'unweighted_weighted_map', None)
    if umap is not None and current is not None and umap is not current:
        current.clear()
        current.update(umap)


def _ordered(out: dict, calls) -> dict:
    return {u: out[u] for u, _ in calls}


# Not retried in this process: a worker that stopped part way may have left a half-written
# cache folder behind, and a rerun reuses such a folder. Rerunning the driver rebuilds it.
_BROKEN = ('{what}: a worker process stopped without finishing ({exc}). The usual cause is '
           'running out of memory: rerun with CSPP_WORKERS set to fewer workers (1 runs every '
           'upgrade in the driver\'s own process). Delete the cache folders of the upgrades '
           'that did not finish first, as a stopped worker can leave one half written.')


def _main_is_guarded() -> bool:
    """Whether the driver script starts its work under `if __name__ == '__main__':`.

    A spawned worker imports the driver's script again to find its functions. Without that
    guard the import would run the whole driver a second time, inside the worker.
    Interactive sessions and notebooks have no script and are not re-imported.
    """
    main = sys.modules.get('__main__')
    path = getattr(main, '__file__', None)
    if not path:
        return True
    try:
        with open(path, encoding='utf-8', errors='replace') as f:
            return '__main__' in f.read()
    except OSError:
        return True
