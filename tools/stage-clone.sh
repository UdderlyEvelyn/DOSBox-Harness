#!/usr/bin/env bash
# Clone a prepared guest stage (reflink copy with plain-copy fallback).
# This is the per-worker isolation primitive behind run-parallel.sh,
# exposed for scripts that manage their own scheduling.
# Usage: tools/stage-clone.sh SRC DEST
set -uo pipefail

HARNESS_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=lib/dosbox-harness.sh
source "$HARNESS_ROOT/lib/dosbox-harness.sh"

if (( $# != 2 )); then
    echo "usage: $0 SRC DEST" >&2
    exit 2
fi
dbh_stage_clone "$1" "$2" && echo "stage cloned: $1 -> $2"
