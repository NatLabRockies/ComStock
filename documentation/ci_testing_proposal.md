# Proposed GitHub Actions testing

This proposes GitHub Actions testing for ComStock on the `ci-testing` branch. It
does not yet replace Jenkins or the existing documentation workflow. Two workflows
make up the proposal:

| Workflow | File | Runs on | Purpose |
| --- | --- | --- | --- |
| Unit and Integration Tests | [config.yml](../.github/workflows/config.yml) | Pushes to `ci-testing`; manual runs | RuboCop, measure tests, and BuildStockBatch baseline and upgrade simulations |
| Full Build | [container-build.yml](../.github/workflows/container-build.yml) | Manual runs only | Build the Docker image and the Apptainer SIF, run a one-building SIF simulation, and upload the SIF |

Both use Ubuntu 24.04 and official OpenStudio 3.10.0 (`86d7e215a1`). Neither
needs a custom-compiled OpenStudio.

## Unit and Integration Tests

### `unit-tests` job

1. Install OpenStudio, Ruby 3.2.2, and Python 3.11 with the measures' Python
   dependencies (GHEDesigner, PySAM), then install the
   [Gemfile](../resources/Gemfile) into `.custom_gems`, including the `test` group.
2. Run `rake "rubocop[true]"` and fail if autocorrection changes any tracked file.
3. Run `rake unit_tests:measure_tests`. It runs every file in the three
   [manifests](../test) (reporting, workflow, upgrade) in its own subprocess and
   fails if any file fails, crashes, produces no JUnit report, or reports fewer
   tests than it discovered. All groups run before it reports failure.
4. Run `rake unit_tests:helper_tests`, the test runner's own tests in
   `test/helpers/test_*.rb`.
5. Write pass, fail, and skip counts with per-test detail to the run summary, and
   upload the JUnit reports as the `measure-test-reports` artifact.

Some of these tests run annual EnergyPlus simulations, so the job takes up to
about two hours.

### `integration-samples` job

1. Sample all 8,634 buildings of the current test bucket definition file
   (`sampling/sample_input_20260919-1409_8634.csv`) from the v34 TSVs with
   `tsv_sampling.py` (2018, hardsized HVAC), and join the geospatial columns with
   `join_geospatial.py`, both with a fixed seed so the same inputs give the same
   sample. Sampling every bucket also checks that the TSVs give a valid option for
   every combination the bucket file contains.
2. Check the full sample has one row per bucket.
3. Pick 5 buildings with
   [pick_integration_samples.py](../.github/scripts/pick_integration_samples.py). It
   keeps the committed buildings whose buckets still match, then adds buildings to
   cover as many building types, HVAC system types, heating fuels and ASHRAE climate
   zones as it can, in that priority order.
4. Upload the 5 buildings as the `integration-samples` artifact, and commit them to
   the branch as [integration-samples.csv](../samples/integration-samples.csv) if
   they changed.

If sampling all buckets takes too long, the backup is to pick 5 rows from the bucket
file and sample only those (see the script's docstring).

### `integration-tests` job

1. Check out the branch head, which includes the sample commit, and download the
   `integration-samples` artifact over it, for runs that skip the sample commit step
   (pull requests from forks) even though the sample changed.
2. Install OpenStudio, BuildStockBatch from the `comstock-publication-hook` branch,
   and ComStock postprocessing (Python 3.12).
2. Run the Python postprocessing, plotting, and CSV-sorting tests before any
   simulation, so they fail fast.
3. Run `buildstock_local` on
   [bsb-integration-test-upgrades.yml](../ymls/bsb-integration-test-upgrades.yml):
   the 5 sampled buildings, the baseline, and four upgrades (HP RTU E Backup, Economizer, Electric Kitchen
   Equipment, Wall Insulation), with ComStock's annual publication postprocessing.
4. Check that every building and upgrade has a successful result and that every
   expected results CSV exists.
5. Sort the published `results_up*.csv` files by `bldg_id` and `in.state`, copy
   them to [test/base_results/upgrades](../test/base_results/upgrades), plot a
   branch comparison, and commit the CSVs back to the branch.
6. Upload to S3 only on `main`.

Both jobs commit to the branch on push and manual runs, and on pull request runs
from a branch in this repository, as ResStock's CI does. Before committing they pull
any commit pushed during the run. Pull requests from forks get a read-only token, so
their runs commit nothing and simulate the sample from the artifact. The bot commits
carry `[skip ci]` and, being pushed with the workflow token, start no workflow; if this
workflow becomes a required check, the bot commit at a pull request's head has no
check results, and something like ResStock's `post_run.yml` is needed.

## Full Build

A manual run with a branch selected:

1. Build the image from a CI copy of [build/Dockerfile](../build/Dockerfile).
   The NREL root certificates are downloadable only on the NREL network, so the
   copy skips them, or installs them from the `NREL_ROOT_CERT` and `NREL_XCA1_CERT`
   repository secrets when both are set. `build/Dockerfile` itself is unchanged.
2. Check the OpenStudio version, that `comstock-typical` loads, and that it came
   from the commit pinned in `resources/Gemfile`.
3. Convert the image to a SIF, then repeat the same checks inside the SIF.
4. Run one sample building through the SIF with networking disabled, which shows
   that simulations make no network calls at run time.
5. Upload the SIF as `OpenStudio-<tag>.<commit>-Apptainer.sif`, matching
   [build_apptainer_image.ps1](../build/build_apptainer_image.ps1) and the name
   BuildStockBatch looks for on Kestrel (`os_version: <tag>`, `os_sha: <commit>`).

A passing Full Build shows that the image contents work under Apptainer. It does
not reproduce Kestrel exactly: BuildStockBatch there runs `apptainer exec
--contain -e` with read-only mounts, a different Apptainer version, and Slurm.

## Current status

- **Measure tests:** 503 tests, 430 passing and 73 failing (run on `49f13009`).
  Most failures predate this work. The largest groups:
  - `create_typical_building_from_model` (19): mostly `comstock-typical` has no
    hot-water equipment schedule data for several space types.
  - `upgrade_hvac_rtu_adv` (8), `create_bar_from_building_type_ratios` (7),
    `upgrade_env_new_aedg_windows` (6), `upgrade_env_exterior_wall_insulation` (5),
    `upgrade_hvac_enable_ideal_air_loads` (5).
  - Tests that no longer match their measures: argument counts and names
    (`upgrade_add_pvwatts`, `upgrade_env_window_film`,
    `upgrade_hvac_doas_hp_minisplits`), and a test copied from another measure
    (`upgrade_hvac_replace_boiler_by_heatpump`).
  - `upgrade_env_latest_envelope_code`: its model `env_code_test_model.osm` is not
    in the repository.
- **Integration tests:** passing; recent runs have committed results CSVs.
- **Full Build:** builds the image without the NREL certificates; the SIF steps
  are being validated.

## Before merging to `main`

- Add `pull_request` and/or `main` triggers to `config.yml`. Until then the
  workflow never runs after merge, and the `main`-only S3 upload is untested.
- Pin BuildStockBatch to a commit or a release instead of the
  `comstock-publication-hook` branch.
- Decide how the failing measure tests are handled (see Questions).

## Questions

- **Failing measure tests:** Must all measure tests pass before this CI becomes
  required? If some failures are acceptable for now, how are they tracked and
  given an owner and deadline without hiding new failures?
- **Baseline results:** Should CI keep committing regenerated results CSVs to the
  branch, or should a person review them first?
- **Comparison plots:** They compare against a mocked copy of the new results
  until base-branch results are wired in for pull requests. Is a real comparison
  needed before merge?
- **Weather files:** The integration tests download the full 786 MB
  `https://data.nlr.gov/system/files/156/BuildStock_TMY3_FIPS.zip` on every run.
  It returned HTTP 503 for a while during testing. Is it the supported download
  location, and should CI cache it?
- **Integration sample size:** Is 5 sampled buildings enough? Each added building
  adds a baseline and four upgrade simulations to the integration job.
- **Full Build sample provenance:** How was `samples/bsb-integration-test.csv`
  generated, and should Full Build use the CI sample instead?
- **NREL certificates in the SIF:** If the offline SIF simulation passes, the
  CI-built SIF does not need the NREL certificates at run time. Is that enough, or
  should the CI SIF match a local NREL build exactly?
- **Kestrel fidelity:** Should the SIF test copy Kestrel's isolation
  (`--contain --cleanenv`, read-only mounts), or is a short test run on Kestrel
  the right final check?
- **Credentials:** The integration job uses long-lived AWS keys. Should it move to
  short-lived credentials through OIDC?
- **Existing Jenkins coverage:** What does the Jenkins PR job run through its
  shared library, and how does it overlap with these workflows?

## References

- [ComStock local-run instructions](../comstock_local_run.md)
- [ComStock measure-test instructions](../README.md#measure-tests)
- [ResStock workflow used as an example](https://github.com/NatLabRockies/resstock/blob/develop/.github/workflows/config.yml)
- [BuildStockBatch `comstock-publication-hook` branch](https://github.com/NatLabRockies/buildstockbatch/tree/comstock-publication-hook)
