#!/usr/bin/env bash
# Runs once when the devcontainer is created, from the workspace folder. Needs no network, so it
# works disconnected: everything it places comes from the image.
set -euo pipefail

# With Podman on macOS, updateRemoteUserUID does nothing, so the mounted workspace is owned by
# another UID and git refuses it as dubious ownership.
git config --global --add safe.directory "$PWD"
git config core.hooksPath .githooks

# The Red Hat Vale style package, synced into the image. A `vale sync` while connected refreshes it.
if [ ! -d .vale/styles/RedHat ]; then
    mkdir -p .vale/styles
    cp -R /opt/autoshift/vale/.vale/styles/RedHat .vale/styles/
fi
