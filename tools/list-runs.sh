#!/usr/bin/env bash
# List registered DOSBox-X runs (registry dir DBH_RUN_DIR).
# Diagnostic companion to cleanup-runs.sh: a lock/in-use badge on a
# staged directory usually means one of the ALIVE entries below has
# it mounted -- check here before assuming corruption.
set -uo pipefail

HARNESS_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=lib/dosbox-harness.sh
source "$HARNESS_ROOT/lib/dosbox-harness.sh"

if [[ "${1:-}" == "-h" || "${1:-}" == "--help" ]]; then
    echo "Usage: tools/list-runs.sh   (registry: \$DBH_RUN_DIR, default <project>/build/dosbox-runs)"
    exit 0
fi
echo "registry: $DBH_RUN_DIR"
dbh_list_runs
