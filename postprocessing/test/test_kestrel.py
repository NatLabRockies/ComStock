# ComStock™, Copyright (c) 2025 Alliance for Sustainable Energy, LLC. All rights reserved.
# See top level LICENSE.txt file for license terms.
"""Running a driver on Kestrel the same way as anywhere else (comstockpostproc.kestrel). No Slurm, no AWS.

Pins: off Kestrel, on a compute node and inside a job, run_or_submit runs main() whatever KESTREL_JOB says;
on a login node it submits the driver with KESTREL_JOB and stops without it; KESTREL_JOB is checked and
turned into submit_driver.sh options; a queued job whose driver changed after it was submitted stops when it
starts (the hpc/ scripts, run with bash and stand-ins for module and sbatch).
"""
import ast
import hashlib
import os
import shutil
import subprocess
import sys
from pathlib import Path

import pytest

from comstockpostproc import kestrel


@pytest.fixture
def place(monkeypatch):
    def set_place(cluster, host):
        monkeypatch.delenv('NREL_CLUSTER', raising=False)
        monkeypatch.delenv('CSPP_RUN_ON_LOGIN_NODE', raising=False)
        if cluster is None:
            monkeypatch.delenv('NLR_CLUSTER', raising=False)
        else:
            monkeypatch.setenv('NLR_CLUSTER', cluster)
        monkeypatch.setattr(kestrel.socket, 'gethostname', lambda: host)
    return set_place


def _main(calls):
    def main():
        calls.append('main')
        return 'done'
    return main


def _venv(path):
    (path / 'bin').mkdir(parents=True)
    (path / 'bin' / 'activate').write_text('')
    return str(path)


def test_where(place):
    place(None, 'kl1')
    assert kestrel.where() is None
    place('kestrel', 'kl2')
    assert kestrel.where() == 'login'
    place('kestrel', 'kl3.head.cm.kestrel.hpc.nlr.gov')
    assert kestrel.where() == 'login'
    place('kestrel', 'x1003c7s0b0n1')
    assert kestrel.where() == 'compute'
    place('Kestrel', 'kd1')  # a DAV node
    assert kestrel.where() == 'compute'
    place('other', 'kl1')
    assert kestrel.where() is None


def test_job_arguments():
    assert kestrel.job_arguments('eusscom') == (['--account', 'eusscom'], [])
    options, extra = kestrel.job_arguments(dict(account='cscore', qos='high', time='4:00:00', aws=False,
                                                sbatch_args='--constraint=lbw --exclusive'))
    assert options == ['--account', 'cscore', '--time', '4:00:00', '--qos', 'high', '--no-aws']
    assert extra == ['--constraint=lbw', '--exclusive']
    options, _ = kestrel.job_arguments(dict(account='eusscom', partition='shared', mem='32G', cpus=4,
                                            mail='someone@example.org', job_name='dash'))
    assert options == ['--account', 'eusscom', '--partition', 'shared', '--mem', '32G', '--cpus', '4',
                       '--mail', 'someone@example.org', '--job-name', 'dash']


@pytest.mark.parametrize('job, words', [
    (dict(time='1:00:00'), 'needs the account'),
    (dict(account='eusscom', acount='x'), 'acount'),
    (dict(account='eusscom', partition='shared'), 'states its memory'),
    (['eusscom'], 'must be None'),
])
def test_job_arguments_refuses(job, words):
    with pytest.raises(ValueError, match=words):
        kestrel.job_arguments(job)


@pytest.mark.parametrize('cluster, host', [(None, 'laptop'), (None, 'kl1'), ('kestrel', 'x1000c0s0b0n0')])
def test_runs_main_off_login_nodes(place, monkeypatch, cluster, host):
    place(cluster, host)
    monkeypatch.setattr(kestrel.subprocess, 'call', lambda *a, **k: pytest.fail('submitted'))
    calls = []
    assert kestrel.run_or_submit(_main(calls), dict(account='eusscom')) == 'done'
    assert kestrel.run_or_submit(_main(calls), None) == 'done'
    assert calls == ['main', 'main']


def test_login_node_without_job_stops(place, capsys):
    place('kestrel', 'kl1')
    calls = []
    with pytest.raises(SystemExit) as stop:
        kestrel.run_or_submit(_main(calls), None)
    assert stop.value.code == 2 and calls == []
    err = capsys.readouterr().err
    assert 'login node' in err and 'KESTREL_JOB' in err and 'salloc' in err


def test_login_node_runs_main_when_told(place, monkeypatch):
    place('kestrel', 'kl1')
    monkeypatch.setenv('CSPP_RUN_ON_LOGIN_NODE', '1')
    calls = []
    assert kestrel.run_or_submit(_main(calls), None) == 'done'
    assert calls == ['main']


def test_login_node_with_job_submits(place, monkeypatch, tmp_path):
    place('kestrel', 'kl2')
    driver = tmp_path / 'compare_upgrades.py'
    driver.write_text('')
    monkeypatch.setattr(sys.modules['__main__'], '__file__', str(driver), raising=False)
    prefix = _venv(tmp_path / 'env')
    monkeypatch.setattr(kestrel.sys, 'prefix', prefix)
    seen = []
    monkeypatch.setattr(kestrel.subprocess, 'call', lambda command: seen.append(command) or 0)
    calls = []
    assert kestrel.run_or_submit(_main(calls), dict(account='eusscom', sbatch_args=['--exclusive'])) is None
    assert calls == []
    (command,) = seen
    assert command == ['bash', os.path.join(kestrel.HPC_DIR, 'submit_driver.sh'), '--account', 'eusscom',
                       '--env', prefix, str(driver), '--', '--exclusive']


def test_login_node_refuses_what_cannot_be_submitted(place, monkeypatch, tmp_path, capsys):
    place('kestrel', 'kl3')
    driver = tmp_path / 'd.py'
    driver.write_text('')
    monkeypatch.setattr(sys.modules['__main__'], '__file__', str(driver), raising=False)
    # a mistyped KESTREL_JOB
    with pytest.raises(SystemExit) as stop:
        kestrel.run_or_submit(_main([]), dict(acount='eusscom'))
    assert stop.value.code == 2 and 'acount' in capsys.readouterr().err
    # a Python that is not a virtual env: the job could not activate it
    monkeypatch.setattr(kestrel.sys, 'prefix', str(tmp_path / 'not_a_venv'))
    with pytest.raises(SystemExit) as stop:
        kestrel.run_or_submit(_main([]), 'eusscom')
    assert stop.value.code == 2 and 'not a virtual environment' in capsys.readouterr().err
    # submit_driver.sh failed (a check, or sbatch): its exit code
    monkeypatch.setattr(kestrel.sys, 'prefix', _venv(tmp_path / 'venv'))
    monkeypatch.setattr(kestrel.subprocess, 'call', lambda command: 3)
    with pytest.raises(SystemExit) as stop:
        kestrel.run_or_submit(_main([]), 'eusscom')
    assert stop.value.code == 3


TEMPLATE_DIR = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
TEMPLATES = sorted(f for f in os.listdir(TEMPLATE_DIR) if f.endswith('.py.template'))
JOB_TEMPLATES = [f for f in TEMPLATES
                 if 'run_or_submit' in open(os.path.join(TEMPLATE_DIR, f), encoding='utf-8').read()]


@pytest.mark.parametrize('name', TEMPLATES)
def test_every_template_is_valid_python(name):
    with open(os.path.join(TEMPLATE_DIR, name), encoding='utf-8') as f:
        ast.parse(f.read(), filename=name)


def test_the_driver_templates_hand_main_to_run_or_submit():
    assert len(JOB_TEMPLATES) >= 5, JOB_TEMPLATES


@pytest.mark.parametrize('name', JOB_TEMPLATES)
def test_a_driver_template_sets_kestrel_job_to_none(name):
    # A copy of the template must run where it is started until KESTREL_JOB is filled in, and the
    # name must be defined: the settings block ends with it, and the last line passes it on.
    with open(os.path.join(TEMPLATE_DIR, name), encoding='utf-8') as f:
        tree = ast.parse(f.read(), filename=name)
    settings = [n for n in tree.body if isinstance(n, ast.Assign)
                and any(getattr(t, 'id', None) == 'KESTREL_JOB' for t in n.targets)]
    assert len(settings) == 1, f'{name}: KESTREL_JOB is not assigned once at the top level'
    assert isinstance(settings[0].value, ast.Constant) and settings[0].value.value is None
    calls = [n for n in ast.walk(tree) if isinstance(n, ast.Call) and getattr(n.func, 'attr', None) == 'run_or_submit']
    assert [[getattr(a, 'id', None) for a in c.args] for c in calls] == [['main', 'KESTREL_JOB']]


# ---- A queued job and its driver (hpc/submit_driver.sh and hpc/run_driver.sbatch, run with bash) ----------------
def _git_for_windows():
    """The folder of Git for Windows, whose bin/bash.exe runs the hpc/ scripts on Windows (System32's bash.exe
    starts WSL, which sees other paths), or None."""
    candidates = []
    git = shutil.which('git')
    if git:  # git.exe is in <folder>/cmd, <folder>/bin or <folder>/mingw64/bin
        folder = os.path.dirname(git)
        for _ in range(3):
            folder = os.path.dirname(folder)
            candidates.append(folder)
    for variable, below in (('ProgramFiles', ('Git',)), ('LOCALAPPDATA', ('Programs', 'Git'))):
        if os.environ.get(variable):
            candidates.append(os.path.join(os.environ[variable], *below))
    return next((c for c in candidates if os.path.isfile(os.path.join(c, 'bin', 'bash.exe'))), None)


GIT_FOR_WINDOWS = _git_for_windows() if sys.platform == 'win32' else None
if sys.platform == 'win32':
    BASH = os.path.join(GIT_FOR_WINDOWS, 'bin', 'bash.exe') if GIT_FOR_WINDOWS else None
else:
    BASH = shutil.which('bash')


def _tools_path():
    """PATH for the scripts: this Python first and, on Windows, Git for Windows' tools ahead of System32's."""
    path = [os.path.dirname(sys.executable)]
    if GIT_FOR_WINDOWS:
        path.append(os.path.join(GIT_FOR_WINDOWS, 'usr', 'bin'))
    return os.pathsep.join(path + [os.environ.get('PATH', '')])


needs_bash = pytest.mark.skipif(BASH is None or shutil.which('sha256sum', path=_tools_path()) is None,
                                reason='needs bash and sha256sum (on Windows, Git for Windows)')
# Stand-ins for Kestrel's commands, defined in every bash these tests start (BASH_ENV): module loads nothing, and
# sbatch writes down its arguments and gives a job id instead of queuing a job.
STANDINS = r'''module() { :; }
sbatch() { printf '%s\n' "$@" > "$CSPP_TEST_SBATCH_ARGS"; echo 4242; }
'''


def _checkout(tmp_path):
    """A stand-in checkout's postprocessing/ folder (copies of the hpc/ scripts under test, an environment check
    that passes, a constraints.txt that names an env, a setup.py with an exact Python version, an empty
    comstockpostproc package) and an env."""
    pp = tmp_path / 'postprocessing'
    (pp / 'hpc').mkdir(parents=True)
    for name in ('common.sh', 'submit_driver.sh'):
        shutil.copy(os.path.join(kestrel.HPC_DIR, name), pp / 'hpc' / name)
    (pp / 'hpc' / 'check_env.py').write_text('', newline='\n')
    (pp / 'constraints.txt').write_text('# env-name: cspp_test_env\n', newline='\n')
    (pp / 'setup.py').write_text('python_requires="==3.12.12"\n', newline='\n')
    (pp / 'comstockpostproc').mkdir()
    (pp / 'comstockpostproc' / '__init__.py').write_text('', newline='\n')
    env = tmp_path / 'env'
    (env / 'bin').mkdir(parents=True)
    (env / 'bin' / 'activate').write_text('', newline='\n')
    (tmp_path / 'standins.sh').write_text(STANDINS, newline='\n')
    return pp, env


def _bash(tmp_path, script, *args, **variables):
    """Runs a script of hpc/ with bash and the stand-ins, in the stand-in postprocessing/ folder (so a driver is
    given by its name, as it resolves to the same path there in every bash, Git for Windows' included), without the
    CSPP_ and SLURM_ variables of the shell that runs the tests."""
    env = {k: v for k, v in os.environ.items() if not k.startswith(('BASH_FUNC_', 'CSPP_', 'SLURM_'))}
    env.pop('PYTHONPATH', None)
    env.update(PATH=_tools_path(), BASH_ENV=(tmp_path / 'standins.sh').as_posix())
    env.update({k: str(v) for k, v in variables.items()})
    command = [BASH, Path(script).as_posix()] + [a.as_posix() if isinstance(a, Path) else str(a) for a in args]
    return subprocess.run(command, env=env, cwd=tmp_path / 'postprocessing', capture_output=True, text=True,
                          timeout=120)


@needs_bash
def test_a_queued_job_stops_when_its_driver_changed_after_submission(tmp_path):
    pp, env = _checkout(tmp_path)
    driver = pp / 'transfer_model_files_to_s3.py'
    driver.write_text("print('STEP upload')\n", newline='\n')
    sbatch_args = tmp_path / 'sbatch_args.txt'
    submitted = _bash(tmp_path, pp / 'hpc' / 'submit_driver.sh', '--no-aws', '--env', env, '--array', '1-4',
                      driver.name, CSPP_TEST_SBATCH_ARGS=sbatch_args.as_posix())
    assert submitted.returncode == 0, submitted.stdout + submitted.stderr
    assert 'leave transfer_model_files_to_s3.py as it is until every task has started' in submitted.stdout
    export = next(a for a in sbatch_args.read_text().splitlines() if a.startswith('--export='))
    sha256 = dict(v.split('=', 1) for v in export.split(',')[1:])['CSPP_DRIVER_SHA256']
    assert sha256 == hashlib.sha256(driver.read_bytes()).hexdigest()

    job = dict(CSPP_ENV=env.as_posix(), CSPP_NO_AWS=1, CSPP_DRIVER_SHA256=sha256, SLURM_JOB_ID=4244,
               SLURM_JOB_NAME='cspp_test', SLURM_ARRAY_JOB_ID=4242, SLURM_ARRAY_TASK_ID=2)
    run_driver = os.path.join(kestrel.HPC_DIR, 'run_driver.sbatch')
    # a task that starts with the driver as it was submitted runs it
    ran = _bash(tmp_path, run_driver, driver.name, **job)
    assert ran.returncode == 0, ran.stdout + ran.stderr
    assert 'unchanged since it was submitted' in ran.stdout and 'STEP upload' in ran.stdout
    # the driver was edited for the next submission while tasks were still queued: a task that starts now stops
    # before it activates the env or runs anything
    driver.write_text("print('STEP verify')\n", newline='\n')
    stopped = _bash(tmp_path, run_driver, driver.name, **job)
    assert stopped.returncode == 2, stopped.stdout + stopped.stderr
    assert 'changed after this job was submitted' in stopped.stderr
    assert 'STEP verify' not in stopped.stdout and '\nenv ' not in stopped.stdout
    # and so does one whose driver is gone
    driver.unlink()
    gone = _bash(tmp_path, run_driver, driver.name, **job)
    assert gone.returncode == 2 and 'is gone since this job was submitted' in gone.stderr


@needs_bash
def test_a_job_submitted_with_sbatch_directly_is_not_checked(tmp_path):
    pp, env = _checkout(tmp_path)
    driver = pp / 'compare_upgrades.py'
    driver.write_text("print('ran as it is now')\n", newline='\n')
    ran = _bash(tmp_path, os.path.join(kestrel.HPC_DIR, 'run_driver.sbatch'), driver.name, CSPP_ENV=env.as_posix(),
                CSPP_NO_AWS=1, SLURM_JOB_ID=7, SLURM_JOB_NAME='cspp_test')
    assert ran.returncode == 0, ran.stdout + ran.stderr
    assert 'not checked: submitted without submit_driver.sh' in ran.stdout and 'ran as it is now' in ran.stdout
