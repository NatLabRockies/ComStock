#!/usr/bin/env bash
# Runs the OpenStudio CLI inside build/comstock-ci.sif, passing through all arguments.
# Full Build sets OPENSTUDIO_EXE to this script to repeat the image checks inside the SIF and to
# run buildstock_local simulations through it, as BuildStockBatch does with the SIF on Kestrel.
# Apptainer runs inside the apptainer-ci Docker image (it needs --privileged), so the runner needs
# only Docker.
# - Uses the gems bundled in the SIF (/var/oscli), not the runner's, so the SIF is what is tested.
# - Runs as the runner's user (/etc/passwd and /etc/group are mounted so Apptainer can resolve it),
#   with HOME=/tmp, so files it writes in the workspace stay writable.
# - Binds the workspace at the same path and keeps the current directory, so paths in the
#   arguments mean the same inside the SIF as on the runner.
set -euo pipefail

: "${GITHUB_WORKSPACE:?GITHUB_WORKSPACE must point to the checked-out repository}"

# --network none: run OpenStudio offline to prove simulations make no network calls at run time.
# The CI image may be built without the NREL root certificates (see ci_dockerfile.py); if runs
# never use the network, the SIF behaves the same on Kestrel as one built on the NREL network.
# A connection error here means something does reach out, and the image should get the certificates
# (the NREL_ROOT_CERT and NREL_XCA1_CERT secrets in container-build.yml).
exec docker run --rm --privileged \
  --network none \
  --user "$(id -u):$(id -g)" \
  --env HOME=/tmp \
  --volume /etc/passwd:/etc/passwd:ro \
  --volume /etc/group:/etc/group:ro \
  --volume "${GITHUB_WORKSPACE}:${GITHUB_WORKSPACE}" \
  --workdir "$PWD" \
  apptainer-ci apptainer exec \
    --home /tmp \
    --bind "${GITHUB_WORKSPACE}:${GITHUB_WORKSPACE}" \
    "${GITHUB_WORKSPACE}/build/comstock-ci.sif" \
    openstudio \
      --bundle /var/oscli/Gemfile \
      --bundle_path /var/oscli/gems \
      --bundle_without test \
      "$@"
