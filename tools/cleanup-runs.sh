#!/usr/bin/env bash
# Reap orphaned DOSBox-X sessions registered in the run registry.
# Only runs whose launching script is dead (owner PID *and* /proc
# starttime no longer match) are signalled -- and only sessions they
# own.  Live runs from other scripts are left untouched, and logs are
# never deleted (only .run/.pid/.status registry files).
set -uo pipefail

HARNESS_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=lib/dosbox-harness.sh
source "$HARNESS_ROOT/lib/dosbox-harness.sh"

shopt -s nullglob
before=("$DBH_RUN_DIR"/*.run)
shopt -u nullglob

dbh_reap_orphans

shopt -s nullglob
after=("$DBH_RUN_DIR"/*.run)
shopt -u nullglob

echo "orphaned DOSBox-X runs reaped (${#before[@]} registered before, ${#after[@]} remaining; logs preserved)"
