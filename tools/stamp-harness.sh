#!/usr/bin/env bash
# Stamp the harness's own fingerprint (Papers-Please protocol):
# after this, DBH_REQUIRE_HARNESS_STAMP=1 launches refuse to run
# until the harness sources change again.  Stamp location:
# $DBH_HARNESS_STAMP or <harness-root>/build/.harness-fingerprint
# (machine-local, gitignored -- never commit it).
set -uo pipefail

HARNESS_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=lib/dosbox-harness.sh
source "$HARNESS_ROOT/lib/dosbox-harness.sh"

stamp="${1:-$(dbh_harness_stamp_path)}"
if ! fp="$(dbh_stamp_harness "$stamp")"; then
    echo "stamp-harness: failed to fingerprint harness at $HARNESS_ROOT" >&2
    exit 1
fi
echo "harness stamped: fp=$fp"
echo "stamp: $stamp"
if [[ "$DBH_PP_LOADED" -eq 1 ]]; then
    echo "papers_please: loaded ($DBH_PP_SOURCE)"
else
    echo "papers_please: embedded-fallback (no Papers-Please library found)"
fi
