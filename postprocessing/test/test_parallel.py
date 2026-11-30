# ComStock™, Copyright (c) 2025 Alliance for Sustainable Energy, LLC. All rights reserved.
# See top level LICENSE.txt file for license terms.
"""comstockpostproc.parallel: per-upgrade steps in worker processes. The workers are real
spawned processes, as on Windows, so each test that starts them takes a few seconds."""

import os
import time
import types

import pytest

from comstockpostproc import parallel


class Toy:
    """Stands in for ComStock: a step that changes the object's column map."""

    def __init__(self):
        self.unweighted_weighted_map = {'kept': 'kept'}
        self.calls = []

    def step(self, upgrade_id, scale=1, sleep=0.0):
        if upgrade_id == 99:
            raise ValueError('upgrade 99 failed')
        time.sleep(sleep)
        self.unweighted_weighted_map[f'col{upgrade_id}'] = upgrade_id
        self.calls.append(upgrade_id)
        return upgrade_id * scale, os.getpid()


def test_one_worker_runs_everything_here(monkeypatch):
    monkeypatch.setenv('CSPP_WORKERS', '1')
    toy = Toy()
    out = parallel.run_per_upgrade(toy, 'step', [(0, {}), (2, {'scale': 10}), (1, {})])
    assert list(out) == [0, 2, 1]
    assert [r for r, _ in out.values()] == [(0, os.getpid()), (20, os.getpid()), (1, os.getpid())]
    assert toy.calls == [0, 2, 1]
    assert all(m is toy.unweighted_weighted_map for _, m in out.values())


def test_in_process_overrides_the_setting(monkeypatch):
    monkeypatch.setenv('CSPP_WORKERS', '4')
    toy = Toy()
    parallel.run_per_upgrade(toy, 'step', [(0, {}), (1, {})], in_process=True)
    assert toy.calls == [0, 1]


def test_fixed_workers_run_in_other_processes_and_leave_the_object_alone(monkeypatch):
    monkeypatch.setenv('CSPP_WORKERS', '2')
    toy = Toy()
    out = parallel.run_per_upgrade(toy, 'step', [(3, {'scale': 2}), (1, {}), (2, {})])
    assert list(out) == [3, 1, 2]                                  # the callers' order
    assert [r[0] for r, _ in out.values()] == [6, 1, 2]
    assert {pid for (_, pid), _ in out.values()} - {os.getpid()}  # ran elsewhere
    assert toy.calls == [] and toy.unweighted_weighted_map == {'kept': 'kept'}
    # Each returned map is the worker's copy after that upgrade: what was there plus its column
    assert out[3][1]['kept'] == 'kept' and out[3][1]['col3'] == 3


def test_auto_runs_everything_here_outside_a_kestrel_job(monkeypatch):
    monkeypatch.delenv('CSPP_WORKERS', raising=False)
    monkeypatch.setattr(parallel, 'auto_starts_workers', lambda: False)
    toy = Toy()
    out = parallel.run_per_upgrade(toy, 'step', [(0, {}), (1, {}), (2, {})])
    assert toy.calls == [0, 1, 2]                                  # no pilot worker either
    assert {pid for (_, pid), _ in out.values()} == {os.getpid()}


@pytest.mark.parametrize('cluster, host, job, expected', [
    ('kestrel', 'x1006c0s0b1n0', '20104017', True),     # a batch job or salloc on a compute node
    ('kestrel', 'x1006c0s0b1n0', '', False),            # a compute node outside a job
    ('kestrel', 'kl1', '20104017', False),              # a login node
    ('', 'my-laptop', '20104017', False),               # off Kestrel, even with a Slurm job id
])
def test_auto_starts_workers_only_in_a_kestrel_job(monkeypatch, cluster, host, job, expected):
    from comstockpostproc import kestrel
    monkeypatch.setenv('NLR_CLUSTER', cluster)
    monkeypatch.delenv('NREL_CLUSTER', raising=False)
    monkeypatch.setenv('SLURM_JOB_ID', job)
    monkeypatch.setattr(kestrel.socket, 'gethostname', lambda: host)
    assert parallel.auto_starts_workers() is expected


def test_auto_runs_a_quick_step_here_after_the_pilot(monkeypatch):
    monkeypatch.delenv('CSPP_WORKERS', raising=False)
    monkeypatch.setattr(parallel, 'auto_starts_workers', lambda: True)
    toy = Toy()
    out = parallel.run_per_upgrade(toy, 'step', [(0, {}), (1, {}), (2, {})])
    # The pilot is the first non-baseline upgrade, in a worker; the rest ran here
    assert out[1][0][1] != os.getpid()
    assert toy.calls == [0, 2]
    assert list(out) == [0, 1, 2]


def test_auto_sizes_a_pool_for_a_slow_step(monkeypatch):
    monkeypatch.delenv('CSPP_WORKERS', raising=False)
    monkeypatch.setattr(parallel, 'auto_starts_workers', lambda: True)
    monkeypatch.setattr(parallel, 'MIN_SAVING_SECONDS', float('-inf'))   # pool however small the gain
    monkeypatch.setattr(parallel, 'available_cpus', lambda: 8)
    monkeypatch.setattr(parallel, 'available_memory', lambda: 64 * parallel.GIB)
    toy = Toy()
    out = parallel.run_per_upgrade(toy, 'step', [(u, {'sleep': 0.2}) for u in range(4)])
    assert toy.calls == []
    assert len({pid for (_, pid), _ in out.values()}) >= 2        # the pilot's worker and the pool's


def test_a_failure_in_a_worker_raises_here(monkeypatch):
    monkeypatch.setenv('CSPP_WORKERS', '2')
    with pytest.raises(ValueError, match='upgrade 99 failed'):
        parallel.run_per_upgrade(Toy(), 'step', [(1, {}), (99, {}), (2, {})])


def test_an_unguarded_driver_runs_here(monkeypatch, tmp_path):
    script = tmp_path / 'driver.py'
    script.write_text('import comstockpostproc\nmain()\n', encoding='utf-8')
    monkeypatch.setitem(__import__('sys').modules, '__main__', types.SimpleNamespace(__file__=str(script)))
    monkeypatch.setenv('CSPP_WORKERS', '2')
    toy = Toy()
    parallel.run_per_upgrade(toy, 'step', [(0, {}), (1, {})])
    assert toy.calls == [0, 1]


def test_size_pool_takes_the_tighter_of_cpus_and_memory():
    gib = parallel.GIB
    # 104 CPUs allow 26; 200 GiB free * 0.9 / (10 GiB * 1.3) allows 13
    assert parallel.size_pool(69, 10 * gib, 200 * gib, 104)[0] == 13
    # A laptop: 20 CPUs allow 5; 12 GiB free at 4 GiB per worker allows 2
    assert parallel.size_pool(69, 4 * gib, 12 * gib, 20)[0] == 2
    # Never more workers than upgrades, never fewer than one
    assert parallel.size_pool(3, 1 * gib, 500 * gib, 104)[0] == 3
    assert parallel.size_pool(69, 50 * gib, 10 * gib, 104)[0] == 1
    # Unknown memory: one at a time
    assert parallel.size_pool(69, None, 100 * gib, 104)[0] == 1


def _pools(task_s, n, workers, startup_s):
    alone, pooled = parallel.expected_seconds(task_s, n, workers, startup_s)
    return workers > 1 and alone - pooled >= parallel.MIN_SAVING_SECONDS


def test_the_pool_is_used_when_it_saves_time_in_total():
    # Measured on Kestrel, 10k_6 (69 upgrades after the pilot)
    assert _pools(21, 69, 4, 10)        # bills: 21 s each, 4 workers by memory
    assert _pools(11, 69, 26, 10)       # simulation outputs: quick each, but 13 min in all
    assert _pools(14, 69, 26, 10)       # S3 export
    # A step that reused its caches, or a run with few upgrades, stays in this process
    assert not _pools(0.5, 69, 26, 10)
    assert not _pools(21, 3, 4, 10)
    assert not _pools(300, 5, 1, 10)    # one worker is no gain
    # A slow worker start-up (a laptop's antivirus, a busy file system) counts against it
    assert not _pools(5, 20, 4, 90)
    alone, pooled = parallel.expected_seconds(21, 69, 4, 10)
    assert alone == 21 * 69 and pooled == 10 + 21 * parallel.CONTENTION * 18


def test_inactive_file_cache_counts_as_free(tmp_path):
    stat = tmp_path / 'memory.stat'
    stat.write_text('anon 100\nfile 900\nactive_file 300\ninactive_file 600\n', encoding='utf-8')
    assert parallel._stat_value(str(stat), 'inactive_file') == 600
    assert parallel._stat_value(str(stat), 'total_inactive_file') == 0
    assert parallel._stat_value(str(tmp_path / 'missing'), 'inactive_file') == 0


def test_configured_workers(monkeypatch):
    for raw, want in (('', None), ('auto', None), ('AUTO', None), ('3', 3), ('0', 1), ('x', None)):
        monkeypatch.setenv('CSPP_WORKERS', raw)
        assert parallel.configured_workers() == want


def test_this_machine_is_measurable():
    assert parallel.available_cpus() >= 1
    free = parallel.available_memory()
    assert free is None or free > 0
    peak = parallel.peak_memory()
    assert peak is None or peak > 0
