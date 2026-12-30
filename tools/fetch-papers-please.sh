#!/usr/bin/env bash
# Fetch the pinned Papers-Please library into lib/vendor/.
# Thin wrapper over Dependency-Fetcher (../Dependency-Fetcher or
# $DFETCH_ROOT); the generic implementation (verify/install/update)
# lives there.  Interface preserved: no args = fetch pin,
# --check-only, --update-pin, --dest PATH.
set -uo pipefail

HARNESS_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DF_ROOT="${DFETCH_ROOT:-$HARNESS_ROOT/../Dependency-Fetcher}"
CLI="$DF_ROOT/tools/fetch-dep.sh"
if [[ ! -x "$CLI" ]]; then
    echo "fetch-papers-please: Dependency-Fetcher not found at $DF_ROOT" >&2
    echo "fetch-papers-please: clone it beside this repo or set DFETCH_ROOT" >&2
    exit 1
fi

cmd="fetch"
dest=""
while (( $# > 0 )); do
    case "$1" in
        --check-only) cmd="check"; shift ;;
        --update-pin) cmd="update-pin"; shift ;;
        --dest) [[ $# -ge 2 ]] || { echo "fetch-papers-please: --dest needs a value" >&2; exit 2; }; dest="$2"; shift 2 ;;
        -h|--help) echo "Usage: tools/fetch-papers-please.sh [--dest PATH] [--check-only|--update-pin]"; exit 0 ;;
        *) echo "fetch-papers-please: unknown argument: $1" >&2; exit 2 ;;
    esac
done

args=(--root "$HARNESS_ROOT" --manifest "$HARNESS_ROOT/deps/papers-please.pin")
[[ -n "$dest" ]] && args+=(--dest "$dest")
exec "$CLI" "${args[@]}" "$cmd"
