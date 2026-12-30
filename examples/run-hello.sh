#!/usr/bin/env bash
# Minimal end-to-end demo: two parallel DOSBox-X workers, each on its
# own reflink clone of examples/stage-template, logs preserved under
# build/regression-work/<run-id>/ even though the clones are deleted.
# Requires a DOSBox-X binary (DBH_DOSBOX, a tree build, or Flatpak).
# Override JOBS=... / DBH_DOSBOX=... as needed.
set -uo pipefail

HARNESS_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export DBH_HARNESS_ROOT="$HARNESS_ROOT"
export DBH_PROJECT_ROOT="${DBH_PROJECT_ROOT:-$HARNESS_ROOT}"

exec "$HARNESS_ROOT/tools/run-parallel.sh" \
    --jobs "${JOBS:-auto}" \
    --stage-template "$HARNESS_ROOT/examples/stage-template" \
    --worker hello-a="$HARNESS_ROOT/examples/worker-hello.sh" \
    --worker hello-b="$HARNESS_ROOT/examples/worker-hello.sh"
