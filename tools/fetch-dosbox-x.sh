#!/usr/bin/env bash
# Fetch the pinned DOSBox-X fork (deps/dosbox-x.pin) into the shared
# cache and optionally build it there.  Thin wrapper over
# Dependency-Fetcher (../Dependency-Fetcher or $DFETCH_ROOT); the
# generic verify/install/update machinery lives there.
#
#   tools/fetch-dosbox-x.sh [--build] [--dest PATH]
#                           [--check-only|--update-pin [COMMIT]|--sync-head|--check-head]
#
# Default dest is the machine-shared cache
#   ${DBH_DOSBOX_X_CACHE:-~/.cache/dosbox-harness/dosbox-x}/dosbox-x
# (not the manifest's build/dosbox-x): one fetched+built tree serves
# every harness checkout/consumer on this machine, survives consumer
# vendor-tree syncs, and is rebuilt only when the pin moves.  The
# harness probe verifies the cache tree's .pin-commit marker against
# the pin before using it.  --dest overrides the shared default.
#
# Plain fetch installs the pinned *source* tree (verified).  --build
# then builds it in place (autogen + configure --enable-sdl2 + make;
# needs the usual DOSBox-X build deps: SDL2, FluidSynth dev libraries,
# autoconf/automake/libtool).  NOTE: after --build the installed tree
# contains build artifacts, so `check` will report a tree-hash
# mismatch until the next fetch restores the pristine source — that
# is expected; the probe only needs the executable + marker.
set -uo pipefail

HARNESS_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DF_ROOT="${DFETCH_ROOT:-$HARNESS_ROOT/../Dependency-Fetcher}"
CLI="$DF_ROOT/tools/fetch-dep.sh"
if [[ ! -x "$CLI" ]]; then
    echo "fetch-dosbox-x: Dependency-Fetcher not found at $DF_ROOT" >&2
    echo "fetch-dosbox-x: clone it beside this repo or set DFETCH_ROOT" >&2
    exit 1
fi

cache_root="${DBH_DOSBOX_X_CACHE:-${HOME:-}/.cache/dosbox-harness/dosbox-x}"
cmd="fetch"
want_build=0
dest=""
extra=()
while (( $# > 0 )); do
    case "$1" in
        --build) want_build=1; shift ;;
        --dest) [[ $# -ge 2 ]] || { echo "fetch-dosbox-x: --dest needs a value" >&2; exit 2; }; dest="$2"; shift 2 ;;
        --check-only) cmd="check"; shift ;;
        --update-pin) cmd="update-pin"; shift ;;
        --sync-head) cmd="sync-head"; shift ;;
        --check-head) cmd="check-head"; shift ;;
        --*) echo "fetch-dosbox-x: unknown argument: $1" >&2; exit 2 ;;
        *) extra+=("$1"); shift ;;
    esac
done

[[ -n "$dest" ]] || dest="$cache_root/dosbox-x"
args=(--root "$HARNESS_ROOT" --manifest "$HARNESS_ROOT/deps/dosbox-x.pin" --dest "$dest")
"$CLI" "${args[@]}" "$cmd" "${extra[@]}" || exit $?

if [[ "$want_build" == 1 ]]; then
    [[ -x "$dest/src/dosbox-x" ]] && {
        echo "fetch-dosbox-x: $dest/src/dosbox-x already built; skipping build"
        exit 0
    }
    echo "fetch-dosbox-x: building DOSBox-X in $dest (autogen + configure + make)..."
    (
        set -e
        cd "$dest"
        [[ -x ./autogen.sh ]] && ./autogen.sh > build-autogen.log 2>&1
        # Always (re)configure with SDL2: a bare ./configure may pick
        # SDL 1.x when both are installed, which no longer compiles.
        ./configure --enable-sdl2 > build-configure.log 2>&1
        make -j"$(nproc 2>/dev/null || echo 2)"
    ) || {
        echo "fetch-dosbox-x: build failed (see $dest/build-*.log)" >&2
        exit 1
    }
    [[ -x "$dest/src/dosbox-x" ]] || {
        echo "fetch-dosbox-x: build finished but $dest/src/dosbox-x is not executable" >&2
        exit 1
    }
    echo "fetch-dosbox-x: built $dest/src/dosbox-x (now the harness default binary probe)"
fi
