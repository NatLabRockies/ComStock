#!/usr/bin/env bash
# Runs the OpenStudio CLI inside the comstock-ci Docker image, passing through all arguments.
# Full Build sets OPENSTUDIO_EXE to this script to check the image (OpenStudio version, that
# comstock-typical loads, and its commit) before converting it to a SIF.
# - Uses the gems bundled in the image (/var/oscli), not the runner's, so the image is what is tested.
# - Runs as the runner's user, with HOME=/tmp, so files it writes in the workspace stay writable.
# - Mounts the workspace at the same path and keeps the current directory, so paths in the
#   arguments mean the same inside the container as on the runner.
set -euo pipefail

: "${GITHUB_WORKSPACE:?GITHUB_WORKSPACE must point to the checked-out repository}"

exec docker run --rm \
  --user "$(id -u):$(id -g)" \
  --env HOME=/tmp \
  --volume "${GITHUB_WORKSPACE}:${GITHUB_WORKSPACE}" \
  --workdir "$PWD" \
  comstock-ci \
  openstudio \
    --bundle /var/oscli/Gemfile \
    --bundle_path /var/oscli/gems \
    --bundle_without test \
    "$@"
