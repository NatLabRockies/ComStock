# AGENTS.md

This file provides guidance to AI coding agents working with code in this repository.

ComStock is NREL's model of the U.S. commercial building stock. The repo has two halves in two languages:
OpenStudio measures in Ruby that build and simulate each sampled building, and a Python package
(`postprocessing/comstockpostproc`) that turns run results into national-scale datasets, plots and dashboards.
Runs are orchestrated by [buildstockbatch](https://github.com/NREL/buildstockbatch), which lives outside this repo.

## Commands

### Ruby measures
Setup (once; OpenStudio 3.10 per `test/Dockerfile`, Ruby 3.2.2, bundler 2.4.10). The `bundle` steps in the
README use Windows paths; this form works from the repo root on macOS/Linux:

```bash
mkdir -p .custom_gems && cp resources/Gemfile .custom_gems/Gemfile
export BUNDLE_GEMFILE=$PWD/.custom_gems/Gemfile BUNDLE_PATH=$PWD/.custom_gems BUNDLE_APP_CONFIG=$PWD/.custom_gems/.bundle
bundle _2.4.10_ install        # keep the test group: the Rakefile needs minitest-reporters
```
Keep those three variables set for every command below. The ground-source heat pump upgrade tests
(`upgrade_hvac_*_gshp`) also need `pip install GHEDesigner==1.0`.

```bash
bundle _2.4.10_ exec ruby $PWD/resources/measures/<measure>/tests/<file>_test.rb -n test_name  # one test
bundle _2.4.10_ exec rake unit_tests:workflow_measure_tests  # also upgrade_/reporting_/all_tests
bundle _2.4.10_ exec rubocop path/to/measure.rb              # one file
bundle _2.4.10_ exec rake rubocop                            # all; writes .rubocop/rubocop-results.{xml,html}
```

- Pass the test file as an **absolute** path. Tests that run a simulation `chdir` into their output
  directory, and paths built from a relative `__FILE__` (such as the weather file) then break: the
  simulation helper returns false with no message and the test fails with "Expected false to be truthy".
  The rake tasks load the relative paths listed in the `.txt` files, so they can hit the same problem.
- The rake tasks only run test files listed in `test/{workflow,upgrade,reporting}_measure_tests.txt`.
  A new measure test is not run until its path is added to the right list. The workflow list skips
  paths containing `upgrade`, and the upgrade list requires it.
- Tests with a simulation take about a minute each. Output goes to `*/tests/output` (gitignored).

### Python postprocessing
```bash
cd postprocessing
conda create -y -n comstockpostproc python=3.12.12 pip && conda activate comstockpostproc
pip install -c constraints.txt -e .[dev]        # add ,gap for the gap model
python hpc/check_env.py                          # check an env against constraints.txt
pytest test/test_upgrade_selection.py            # single file
pytest test/test_allocation.py::test_name        # single test
```
- `pytest.ini` `testpaths` (bare `pytest`) points at tests that download real data from S3/Athena and need
  AWS credentials. `test_upgrade_selection.py`, `test_allocation.py` and `test_parallel.py` pass with no
  AWS credentials (48 tests, about 2 minutes); run those by path for quick checks.
- Install with `constraints.txt`; unpinned installs pull untested versions (e.g. pandas 3).

### Sampling scripts
```bash
pytest sampling/tests        # CROP custom sample scripts; needs only pytest (no buildstockbatch, no AWS)
```
`sampling/tsv_sampling.py` itself imports buildstockbatch and has no tests. `sampling/README.md` gives its commands.
`sampling/run_local_models.py` builds and simulates the models of a small sample with the OpenStudio CLI and
the gems of `.custom_gems`, without buildstockbatch (commands in `sampling/README.md`, about 2 minutes per model or more).
`sampling/subset_sample.py` takes a small part of a sample for a test run and checks it as buildstockbatch checks a sample.

### Documentation
`documentation/reference_doc/` is LaTeX (pdflatex + biber via `latexmkrc`). CI (`.github/workflows/reference_doc.yml`)
first runs `python documentation/reference_doc/scripts/check_refs.py` and `check_tables.py`; run those before pushing doc changes.

## Architecture

### Simulation pipeline (Ruby)
1. **Sampling** (`sampling/tsv_sampling.py`) produces `buildstock.csv`: one row per building, one column per
   parameter (building type, vintage, HVAC system, climate…). Samples live in `samples/`.
   A CROP custom sample has one more step: `sampling/draw_range_values.py` replaces the range names in
   `building_area` and `window_wall_ratio` with numbers (`6500`, `0.332`), each with its own lookup row.
2. **`measures/BuildExistingModel`** reads that building's row and, for each `parameter|option`, looks up the
   measure and arguments in **`options_lookup.tsv`**, then calls the measures in `resources/measures/` (plus
   the openstudio-geb gem's measures) through `resources/meta_measure.rb`. `options_lookup.tsv` is the
   central mapping from sampled characteristics to measure arguments.
3. **`measures/ApplyUpgrade`** applies an upgrade: the yml's `upgrades:` list names `parameter|option` pairs
   (e.g. `hvac_add_heat_pump_rtu|electric_backup_base`) that resolve through the same `options_lookup.tsv`
   to an `upgrade_*` measure in `resources/measures/`, gated by apply logic.
4. **Reporting measures** in `measures/` (SimulationOutputReport, comstock_sensitivity_reports, qoi_report,
   emissions_reporting, utility_bills, …) run after simulation and produce the result columns.

Edit `resources/options_lookup.tsv`. buildstockbatch validates the yml against it and mounts `resources/`
as `lib/resources`, where both meta measures read it. `national/housing_characteristics/options_lookup.tsv`
is a stale copy that no run reads; only `buildstock.csv` is read from `lib/housing_characteristics`.

`ymls/` holds buildstockbatch run configs (`national.yml` lists upgrades, reporting measures, OS version);
`national/` is the buildstockbatch project directory (housing characteristics, seed, weather).
`national.yml` has an old format (schema 0.3). `ymls/crop-kestrel-*.yml` have the format in use on Kestrel
(schema 0.5); `sampling/README.md` ("Test runs on Kestrel") gives their commands. On Kestrel the gems come
from the container image, not from `resources/Gemfile`: a yml's `os_sha` is the first 12 characters of the
Gemfile's `comstock-typical` ref (`build/README.md`), and a change of that ref needs a new image.

**Model-building library:** measures `require 'comstock-typical'`, a fork of openstudio-standards pinned by git
SHA in `resources/Gemfile`. It keeps the `OpenstudioStandards` namespace. Do not write a bare
`require 'openstudio-standards'`: openstudio-geb pulls the real openstudio-standards gem in too, and the bare
require can load the wrong one (the Gemfile comments explain this).

Each measure directory has `measure.rb`, `measure.xml`, `tests/` and often `resources/`. Changing a measure's
arguments or files requires updating `measure.xml` (e.g. `openstudio measure -u <dir>`).

### Postprocessing (Python, `postprocessing/comstockpostproc`)
- `ComStock` (`comstock.py`, a large class built from mixins: naming, units, plotting, S3, gas correction, RSE)
  downloads a run's results from S3/Athena, renames columns and converts units, adds geospatial/EJ/segment
  columns, and applies national scaling weights from `CBECS` (`cbecs.py`). Data is held as Polars LazyFrames.
- Comparison classes (`comstock_to_cbecs_comparison.py`, `_to_eia_`, `_to_ami_`, `comstock_measure_comparison.py`)
  take loaded datasets and make plots/exports. `results_dashboard/` builds the results dashboard;
  `allocation.py`, `comstock_apportionment.py`, `gap/` cover allocation and the gap model; `kestrel.py` and
  `hpc/` cover running on Kestrel (Slurm).
- Users run the `*.py.template` drivers in `postprocessing/`: copy to `*.py` (gitignored), edit the settings
  block at the top. Keep the `if __name__ == '__main__':` guard; parallel steps rely on it.
  The templates' settings are documented in `postprocessing/README.md`.
- The Athena workgroup is set in one place: `comstockpostproc/athena_config.py` (`ATHENA_WORKGROUP`).

### CI
- Jenkins (`Jenkinsfile_main_develop`) calls `building_comstock_all` from the shared `cbci_shared_libs`
  library, on PRs only. The library is not in this repo; reportedly it runs only on PRs labelled
  "Pull Request - Ready for CI".
- GitHub Actions only builds the reference documentation.

## Git
- CROP work lives on `crop/main`, which is not planned to merge into `main`. CROP PRs target `crop/main`,
  not the repository's default branch.
