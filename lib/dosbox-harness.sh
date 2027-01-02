#!/usr/bin/env bash
# DOSBox-Harness core library: parallel-safe DOSBox-X staging and running.
#
# Generalized from Free9x's tools/lib/dosbox-x.sh + the RUN_KEY blocks that
# were repeated in its ~64 test runners.  The mechanisms (not the project):
#
#   * Every run is keyed by ONE run-id.  The per-run stage clone, log dir,
#     registry triplet (.run/.pid/.status), capture dir, TMPDIR and the
#     guest-visible trace/batch names are all derived from it.
#   * Every emulator lives in its own session (setsid).  Cleanup signals
#     only the process groups inside that session -- never by name.
#   * A registry file per launch records owner_pid + owner_start (the
#     /proc starttime, so a recycled PID cannot cause a false kill),
#     sid, pidfile, statusfile, log, stage and run_id.  It powers the
#     one-mount/one-live-session guard and orphan reaping.
#   * Logs are preserved on disk (project build/ tree by default, never
#     the tmpfs /tmp) and copied OUT of the stage before the stage is
#     deleted.  Reaping removes registry/pid/status only -- never logs.
#   * Every run writes env-manifest.txt into its log dir: the resolved-
#     effective harness env ([run]/[launch]) plus declared guest-env
#     pairs, so a log dir proves what the run was told to do, beside
#     the fingerprint's proof of which code ran it (docs/ENV-MANIFEST.md).
#
# Consumers either source this file directly (dbh_* names) or keep using
# the legacy F9X_* names: DBH_* variables win, F9X_* are honoured as
# fallbacks, and f9x_dosbox_* function/variable aliases are provided so
# scripts written against Free9x's library keep working unchanged.
# See docs/MIGRATION.md.
#
# This file only defines functions/variables; sourcing it starts nothing.

# --------------------------------------------------------------------------
# Locations / roots
# --------------------------------------------------------------------------

_dbh_lib_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
_dbh_lib_parent="$(dirname "$_dbh_lib_dir")"

# Project root that owns build/ (stage clones, logs, registry).  Derivation:
#   <root>/tools/lib/*.sh  -> root is two levels up (Free9x layout)
#   <root>/lib/*.sh        -> root is one level up (this harness itself)
# Consumers staging for their own project should set DBH_PROJECT_ROOT
# (or call dbh_init <root>) before launching.
if [[ -z "${DBH_PROJECT_ROOT:-}" && -z "${F9X_DOSBOX_ROOT:-}" ]]; then
    if [[ "$(basename "$_dbh_lib_parent")" == "tools" ]]; then
        DBH_PROJECT_ROOT="$(cd "$_dbh_lib_dir/../.." && pwd)"
    else
        DBH_PROJECT_ROOT="$(cd "$_dbh_lib_dir/.." && pwd)"
    fi
else
    DBH_PROJECT_ROOT="${DBH_PROJECT_ROOT:-${F9X_DOSBOX_ROOT:-}}"
fi
export DBH_PROJECT_ROOT
F9X_DOSBOX_ROOT="$DBH_PROJECT_ROOT"

# This harness's own root (where lib/ + tools/ live), independent of
# the consumer project root above.  Used for harness fingerprinting
# (see dbh_harness_fingerprint): provenance for which harness code
# ran a session, via Papers-Please when available.
if [[ "$(basename "$_dbh_lib_parent")" == "tools" ]]; then
    DBH_HARNESS_ROOT="$(cd "$_dbh_lib_dir/../.." && pwd)"
else
    DBH_HARNESS_ROOT="$(cd "$_dbh_lib_dir/.." && pwd)"
fi
DBH_HARNESS_FP=""
DBH_PP_LOADED=0
DBH_PP_SOURCE=""

# Base directories (all overridable).  The run registry and the legacy
# build/{stage,logs,captures,regression-work} layout are preserved so
# existing tooling that globs them keeps working.
DBH_RUN_DIR="${DBH_RUN_DIR:-${DBH_RUNS_DIR:-${F9X_DOSBOX_RUN_DIR:-$DBH_PROJECT_ROOT/build/dosbox-runs}}}"
DBH_STAGE_BASE="${DBH_STAGE_BASE:-${DBH_STAGE_ROOT_BASE:-$DBH_PROJECT_ROOT/build/stage}}"
DBH_LOG_BASE="${DBH_LOG_BASE:-$DBH_PROJECT_ROOT/build/logs}"
DBH_CAPTURE_BASE="${DBH_CAPTURE_BASE:-$DBH_PROJECT_ROOT/build/captures}"
DBH_WORK_BASE="${DBH_WORK_BASE:-${DBH_REGRESSION_WORK_ROOT:-${F9X_REGRESSION_WORK_ROOT:-$DBH_PROJECT_ROOT/build/regression-work}}}"
F9X_DOSBOX_RUN_DIR="$DBH_RUN_DIR"

# Per-launch globals (cleared by dbh_cleanup).  Caller presets from
# the environment (DBH_RUN_ID, DBH_STAGE_ROOT, DBH_LOG_DIR,
# DBH_TRACE_NAME, DBH_BATCH_NAME) survive sourcing.
DBH_RUN_ID="${DBH_RUN_ID:-}"
DBH_RUN_KEY=""
DBH_STAGE_ROOT="${DBH_STAGE_ROOT:-}"
DBH_STAGE_OWNED=0
DBH_LOG_DIR="${DBH_LOG_DIR:-}"
DBH_DOSBOX_PID=""
DBH_DOSBOX_PGID=""
DBH_DOSBOX_SID=""
DBH_DOSBOX_PIDFILE=""
DBH_DOSBOX_STATUSFILE=""
DBH_DOSBOX_REGISTRY=""
DBH_DOSBOX_CAPTURE_DIR=""
DBH_DOSBOX_LOG=""
DBH_RUN_LABEL="${DBH_RUN_LABEL:-}"
DBH_RUN_STATUS=""
DBH_DOSBOX_SF2="${DBH_DOSBOX_SF2:-}"
DBH_TRACE_NAME="${DBH_TRACE_NAME:-}"
DBH_BATCH_NAME="${DBH_BATCH_NAME:-}"
# Run wall-time stamps (see dbh_write_run_summary).
DBH_LAUNCH_START_NS=""
DBH_LAUNCH_END_NS=0
declare -a DBH_DOSBOX_COMMAND=()
# Legacy mirrors, kept in sync by launch/cleanup for old scripts.
F9X_DOSBOX_PID=""
F9X_DOSBOX_PGID=""
F9X_DOSBOX_SID=""
F9X_DOSBOX_PIDFILE=""
F9X_DOSBOX_STATUSFILE=""
F9X_DOSBOX_REGISTRY=""
F9X_DOSBOX_CAPTURE_DIR=""
declare -a F9X_DOSBOX_COMMAND=()
# Prepare-lock state (see dbh_prepare_lock_acquire/release).
_DBH_PREPARE_LOCK_HELD=0
_DBH_PREPARE_LOCK_DEPTH=0

# Print DBH_<name> if set/non-empty, else legacy F9X_<name>, else $3.
# Usage: dbh_env MEMSIZE DOSBOX_MEMSIZE 64   (suffixes, not full names)
dbh_env() {
    local dbh_var="DBH_$1"
    local f9x_var="F9X_$2"
    local value="${!dbh_var:-}"
    if [[ -z "$value" ]]; then
        value="${!f9x_var:-}"
    fi
    if [[ -z "$value" ]]; then
        value="${3:-}"
    fi
    printf '%s\n' "$value"
}

# dbh_init [project-root] -- re-root all base dirs under a new root.
dbh_init() {
    local root="${1:-$DBH_PROJECT_ROOT}"
    DBH_PROJECT_ROOT="$(cd "$root" 2>/dev/null && pwd || printf '%s' "$root")"
    export DBH_PROJECT_ROOT
    F9X_DOSBOX_ROOT="$DBH_PROJECT_ROOT"
    DBH_RUN_DIR="${DBH_RUN_DIR:-$DBH_PROJECT_ROOT/build/dosbox-runs}"
    DBH_STAGE_BASE="${DBH_STAGE_BASE:-$DBH_PROJECT_ROOT/build/stage}"
    DBH_LOG_BASE="${DBH_LOG_BASE:-$DBH_PROJECT_ROOT/build/logs}"
    DBH_CAPTURE_BASE="${DBH_CAPTURE_BASE:-$DBH_PROJECT_ROOT/build/captures}"
    DBH_WORK_BASE="${DBH_WORK_BASE:-$DBH_PROJECT_ROOT/build/regression-work}"
    F9X_DOSBOX_RUN_DIR="$DBH_RUN_DIR"
}

# --------------------------------------------------------------------------
# Harness fingerprinting via Papers-Please (optional sibling dependency)
# --------------------------------------------------------------------------
# The harness records a content fingerprint of its own lib/+tools/
# in every launch registry and run summary, so logs prove which
# harness code ran a session.  Fingerprinting itself is delegated
# to Papers-Please when its library can be found (in order):
#   $DBH_PAPERS_PLEASE_LIB
#   <harness-root>/lib/vendor/papers-please.sh  (pinned, fetched by
#     tools/fetch-papers-please.sh; see deps/papers-please.pin)
#   <harness-root>/../Papers-Please/lib/papers-please.sh
#   <project-root>/../Papers-Please/lib/papers-please.sh
# If none exists, a minimal embedded fallback implements the same
# dir:/file:/glob: spec and the identical hashing algorithm, so
# the harness stays standalone and hashes agree either way (the
# test suite pins loaded-vs-fallback equivalence).  No installable
# retooling of Papers-Please is required: bash libraries are
# sourced, not linked, in this workspace.

_dbh_try_load_papers_please() {
    local candidates=()
    [[ -n "${DBH_PAPERS_PLEASE_LIB:-}" ]] && candidates+=("$DBH_PAPERS_PLEASE_LIB")
    candidates+=(
        "$DBH_HARNESS_ROOT/lib/vendor/papers-please.sh"
        "$DBH_HARNESS_ROOT/../Papers-Please/lib/papers-please.sh"
        "$DBH_PROJECT_ROOT/../Papers-Please/lib/papers-please.sh"
    )
    local cand
    for cand in "${candidates[@]}"; do
        if [[ -f "$cand" ]]; then
            cand="$(cd "$(dirname "$cand")" && pwd)/$(basename "$cand")"
            # shellcheck source=/dev/null
            source "$cand" || continue
            DBH_PP_LOADED=1
            DBH_PP_SOURCE="$cand"
            return 0
        fi
    done
    if [[ -n "${DBH_PAPERS_PLEASE_LIB:-}" ]]; then
        echo "dbh: DBH_PAPERS_PLEASE_LIB not found: $DBH_PAPERS_PLEASE_LIB (using embedded fingerprint fallback)" >&2
    fi
    return 1
}
_dbh_try_load_papers_please || true

_dbh_hash_file_list() {
    LC_ALL=C sort -z | xargs -0 -r sha256sum | sha256sum | cut -d' ' -f1
}

# Embedded fallback with the same spec/semantics as
# pp_fingerprint (Papers-Please): dir:/file:/glob: items, missing
# declared inputs are errors.
_dbh_fallback_fingerprint() {
    local root="$1"
    shift
    local item kind path p
    for item in "$@"; do
        kind="${item%%:*}"; path="${item#*:}"
        case "$kind" in
            dir)  p="$path"; [[ "$p" == /* ]] || p="$root/$p"
                  [[ -d "$p" ]] || { echo "dbh: missing fingerprint input directory: $path" >&2; return 1; } ;;
            file) p="$path"; [[ "$p" == /* ]] || p="$root/$p"
                  [[ -f "$p" ]] || { echo "dbh: missing fingerprint input file: $path" >&2; return 1; } ;;
            glob) (cd "$root" 2>/dev/null && compgen -G "$path" >/dev/null) \
                      || { echo "dbh: fingerprint glob matched nothing: $path" >&2; return 1; } ;;
            *) echo "dbh: unknown fingerprint item: $item" >&2; return 1 ;;
        esac
    done
    (
        set -o pipefail
        cd "$root" || exit 1
        {
            for item in "$@"; do
                kind="${item%%:*}"; path="${item#*:}"
                case "$kind" in
                    dir) find "$path" -type f -print0 ;;
                    file) printf '%s\0' "$path" ;;
                    glob) compgen -G "$path" | tr '\n' '\0' ;;
                esac
            done
        } | _dbh_hash_file_list
    )
}

# Fingerprint of this harness's own executable sources
# (lib/ + tools/), cached per process in DBH_HARNESS_FP and
# printed.  Returns 1 (no hash) when the expected layout is not
# present (e.g. a lone vendored lib file): callers degrade to
# recording an empty provenance field rather than failing a launch.
dbh_harness_fingerprint() {
    [[ -n "${DBH_HARNESS_FP:-}" ]] && { printf '%s\n' "$DBH_HARNESS_FP"; return 0; }
    local fp=""
    if [[ "$DBH_PP_LOADED" -eq 1 ]]; then
        fp="$(pp_fingerprint "$DBH_HARNESS_ROOT" dir:lib dir:tools 2>/dev/null || true)"
    else
        fp="$(_dbh_fallback_fingerprint "$DBH_HARNESS_ROOT" dir:lib dir:tools 2>/dev/null || true)"
    fi
    [[ -n "$fp" ]] || return 1
    DBH_HARNESS_FP="$fp"
    printf '%s\n' "$fp"
}

# Stamp file for the harness gate (machine-local, gitignored).
dbh_harness_stamp_path() {
    printf '%s\n' "${DBH_HARNESS_STAMP:-$DBH_HARNESS_ROOT/build/.harness-fingerprint}"
}

# Record the current harness fingerprint as the stamp (atomic).
# Delegates to Papers-Please pp_stamp_write when loaded.
dbh_stamp_harness() {
    local stamp="${1:-$(dbh_harness_stamp_path)}"
    DBH_HARNESS_FP=""
    local fp=""
    fp="$(dbh_harness_fingerprint)" || return 1
    if [[ "$DBH_PP_LOADED" -eq 1 ]]; then
        pp_stamp_write "$stamp" "$DBH_HARNESS_ROOT" dir:lib dir:tools >/dev/null || return 1
    else
        mkdir -p "$(dirname "$stamp")"
        printf '%s\n' "$fp" > "$stamp.tmp.$$" || return 1
        mv -f "$stamp.tmp.$$" "$stamp"
    fi
    printf '%s\n' "$fp"
}

# True when the recorded stamp matches the current harness sources
# (missing stamp or mismatch = false).
dbh_check_harness_stamp() {
    local stamp="${1:-$(dbh_harness_stamp_path)}"
    local fp=""
    fp="$(dbh_harness_fingerprint)" || return 1
    [[ -f "$stamp" ]] || return 1
    [[ "$(cat "$stamp" 2>/dev/null || true)" == "$fp" ]]
}

# --------------------------------------------------------------------------
# Run-id keying everything
# --------------------------------------------------------------------------

# Mint a run-id: <label>-<YYYYMMDD-HHMMSS>-<pid>-<random>.
# The timestamp+pid prefix is the sort-friendly form Free9x's parallel
# regression runner used; the label says which runner minted it and the
# random suffix keeps ids unique across PID reuse in the same second.
dbh_new_run_id() {
    local label="${1:-run}"
    label="$(basename "$label" .sh)"
    label="$(printf '%s' "$label" | tr -cs 'A-Za-z0-9._-' '-' | sed -e 's/^-*//' -e 's/-*$//' -e 's/--*/-/g')"
    [[ -n "$label" ]] || label="run"
    printf '%s-%s-%s-%s%s\n' "$label" "$(date +%Y%m%d-%H%M%S)" "$$" "$RANDOM" "$RANDOM"
}

# Set up (or reuse) the run-id and every path derived from it.
# Respects caller presets: DBH_RUN_ID, DBH_STAGE_ROOT/F9X_STAGE_ROOT,
# DBH_LOG_DIR/F9X_LOG_DIR.  Exports DBH_* and the F9X_* mirrors.
# A preset stage is caller-owned (never deleted by us) unless it lives
# under DBH_STAGE_BASE -- exactly Free9x's ownership rule.
dbh_run_setup() {
    local label="${1:-run}"
    DBH_RUN_LABEL="${DBH_RUN_LABEL:-$label}"
    if [[ -z "${DBH_RUN_ID:-}" ]]; then
        DBH_RUN_ID="$(dbh_new_run_id "$label")"
    fi
    DBH_RUN_KEY="$DBH_RUN_ID"

    if [[ -n "${DBH_STAGE_ROOT:-}" || -n "${F9X_STAGE_ROOT:-}" ]]; then
        DBH_STAGE_ROOT="${DBH_STAGE_ROOT:-$F9X_STAGE_ROOT}"
        case "$DBH_STAGE_ROOT" in
            /*) ;;
            *) DBH_STAGE_ROOT="$DBH_PROJECT_ROOT/$DBH_STAGE_ROOT" ;;
        esac
        case "$DBH_STAGE_ROOT" in
            "$DBH_STAGE_BASE"/*) DBH_STAGE_OWNED=1 ;;
            *) DBH_STAGE_OWNED=0 ;;
        esac
    else
        DBH_STAGE_OWNED=1
        DBH_STAGE_ROOT="$DBH_STAGE_BASE/$DBH_RUN_ID"
    fi
    export DBH_STAGE_ROOT
    F9X_STAGE_ROOT="$DBH_STAGE_ROOT"
    export F9X_STAGE_ROOT

    if [[ -n "${DBH_LOG_DIR:-}" || -n "${F9X_LOG_DIR:-}" ]]; then
        DBH_LOG_DIR="${DBH_LOG_DIR:-$F9X_LOG_DIR}"
    else
        DBH_LOG_DIR="$DBH_LOG_BASE/$DBH_RUN_ID"
    fi
    export DBH_LOG_DIR
    F9X_LOG_DIR="$DBH_LOG_DIR"
    export F9X_LOG_DIR
    mkdir -p "$DBH_LOG_DIR"

    # Guest-visible names must fit DOS 8.3.  They only need to be unique
    # within the mounted stage (one live session per stage, see the
    # guard), so pid+random tokens -- Free9x's proven T<pid>/B<pid>.BAT
    # scheme -- are sufficient and keep names short.
    if [[ -z "${DBH_TRACE_NAME:-}" ]]; then
        DBH_TRACE_NAME="$(printf 'T%s%s' "$$" "$RANDOM" | cut -c1-8)"
    fi
    if [[ -z "${DBH_BATCH_NAME:-}" ]]; then
        DBH_BATCH_NAME="$(printf 'B%s' "$$$RANDOM" | tr -dc 'A-Z0-9' | cut -c1-8).BAT"
        [[ -n "$DBH_BATCH_NAME" ]] || DBH_BATCH_NAME="B$$.BAT"
    fi
    export DBH_TRACE_NAME DBH_BATCH_NAME
    dbh_write_env_manifest run
    return 0
}

# Delete the stage iff this run created/owns it and the caller did not
# ask to keep it (DBH_KEEP_STAGE / F9X_KEEP_STAGE).  Refuses anything
# that is not under a harness base dir, so a bogus preset can never
# turn into an accidental rm -rf of a shared tree.
dbh_stage_cleanup() {
    local keep=""
    keep="$(dbh_env KEEP_STAGE KEEP_STAGE "")"
    if [[ "$DBH_STAGE_OWNED" -ne 1 || -n "$keep" ]]; then
        return 0
    fi
    [[ -n "$DBH_STAGE_ROOT" && "$DBH_STAGE_ROOT" != "/" ]] || return 0
    case "$DBH_STAGE_ROOT" in
        "$DBH_STAGE_BASE"/*|"$DBH_WORK_BASE"/*) ;;
        *) return 0 ;;
    esac
    rm -rf -- "$DBH_STAGE_ROOT"
}

# --------------------------------------------------------------------------
# Prepare-phase serialization
# --------------------------------------------------------------------------
# run-parallel's prepare command (and any final validation of the
# shared template it produced) is a single-writer critical section:
# two prepare invocations racing the same consumer build/staging tree
# corrupt each other even when neither has a DOSBox session mounted
# (Free9x incident 2027-01-02, memory #407; generalized here).
#
# The harness lock is deliberately DISTINCT from consumer build locks
# (e.g. Free9x's build/.build.lock): consumers may take their own
# locks inside the prepare command, including nested same-file locks
# in their own scripts.  A shared filename would self-deadlock there;
# separate files compose as nested critical sections.
#
# Lock file (default): $DBH_PROJECT_ROOT/build/.dbh-prepare.lock
# Overrides: DBH_PREPARE_LOCK=0 disables; another value is a literal
# lock path.  Missing flock or an unwritable lock path fails open
# (with a warning) rather than failing the run.  Workers never inherit
# the lock: run-parallel releases it before launching workers, and
# this helper closes FD 8 in subshells it spawns for the command.
#
# Re-entry: depth-tracked in this process, and inherited-FD aware via
# _DBH_PREPARE_LOCK_FD8_HELD.  A nested call that inherits FD 8 does
# not reopen the file (separate opens would self-deadlock).

_dbh_prepare_lock_path() {
    local setting=""
    setting="$(dbh_env PREPARE_LOCK PREPARE_LOCK "")"
    if [[ "$setting" == "0" ]]; then
        return 1
    fi
    if [[ -n "$setting" ]]; then
        printf '%s\n' "$setting"
    else
        printf '%s\n' "$DBH_PROJECT_ROOT/build/.dbh-prepare.lock"
    fi
}

dbh_prepare_lock_acquire() {
    local lock_path=""
    lock_path="$(_dbh_prepare_lock_path)" || return 0
    if [[ "${_DBH_PREPARE_LOCK_HELD:-0}" == "1" ]]; then
        _DBH_PREPARE_LOCK_DEPTH=$(( ${_DBH_PREPARE_LOCK_DEPTH:-0} + 1 ))
        return 0
    fi
    if [[ "${_DBH_PREPARE_LOCK_FD8_HELD:-0}" == "1" ]]; then
        # Inherited FD 8 (same open description): never reopen, and
        # never claim ownership -- only the opener closes it.
        _DBH_PREPARE_LOCK_HELD=1
        _DBH_PREPARE_LOCK_DEPTH=1
        return 0
    fi
    if ! command -v flock >/dev/null 2>&1; then
        echo "dbh: warning: flock not found; continuing without prepare lock" >&2
        return 0
    fi
    local lock_dir=""
    lock_dir="$(dirname "$lock_path")"
    if ! mkdir -p "$lock_dir" 2>/dev/null; then
        echo "dbh: warning: cannot create prepare-lock directory $lock_dir; continuing without prepare lock" >&2
        return 0
    fi
    if ! { exec 8>"$lock_path"; } 2>/dev/null; then
        echo "dbh: warning: cannot open prepare lock $lock_path; continuing without prepare lock" >&2
        return 0
    fi
    if ! flock -n 8; then
        echo "dbh: waiting for prepare lock ($lock_path)..." >&2
        if ! flock 8; then
            echo "dbh: warning: could not acquire prepare lock; continuing without it" >&2
            exec 8>&-
            return 0
        fi
    fi
    _DBH_PREPARE_LOCK_HELD=1
    _DBH_PREPARE_LOCK_DEPTH=1
    _DBH_PREPARE_LOCK_OWNER="$$"
    export _DBH_PREPARE_LOCK_FD8_HELD=1
    return 0
}

dbh_prepare_lock_release() {
    if [[ "${_DBH_PREPARE_LOCK_HELD:-0}" != "1" ]]; then
        return 0
    fi
    if (( ${_DBH_PREPARE_LOCK_DEPTH:-0} > 1 )); then
        _DBH_PREPARE_LOCK_DEPTH=$(( _DBH_PREPARE_LOCK_DEPTH - 1 ))
        return 0
    fi
    _DBH_PREPARE_LOCK_HELD=0
    _DBH_PREPARE_LOCK_DEPTH=0
    if [[ "${_DBH_PREPARE_LOCK_FD8_HELD:-0}" == "1" && "${_DBH_PREPARE_LOCK_OWNER:-}" == "$$" ]]; then
        unset _DBH_PREPARE_LOCK_FD8_HELD
        exec 8>&- 2>/dev/null || true
    fi
    return 0
}

# Run "$@" with the prepare lock held on FD 8.  The command runs in a
# subshell started with FD 8 closed, so neither the command nor its
# children can inherit (and accidentally extend) the critical section.
# A subshell cannot persist assignments, so callers that need a value
# back (run-parallel's canonicalized template path) should have the
# command print exactly that value as its final stdout line; see
# prepare_guard_and_run there.  Exit status is the command's status.
# With locking disabled/unavailable this is a transparent pass-through.
dbh_with_prepare_lock() {
    dbh_prepare_lock_acquire
    local rc=0
    if [[ "${_DBH_PREPARE_LOCK_HELD:-0}" == "1" && "${_DBH_PREPARE_LOCK_FD8_HELD:-0}" == "1" ]]; then
        ( exec 8>&-; "$@" ) || rc=$?
    else
        "$@" || rc=$?
    fi
    dbh_prepare_lock_release
    return "$rc"
}

# Clone a prepared template stage for one worker/run.  Tries a reflink
# copy first (near-free on btrfs/xfs, which is what makes per-fixture
# clones cheap) and falls back to a plain copy.  Usage:
#   dbh_stage_clone SRC DEST [clone-log]
dbh_stage_clone() {
    local src="$1"
    local dest="$2"
    local clone_log="${3:-}"
    if [[ ! -d "$src" ]]; then
        echo "dbh: stage template not found: $src" >&2
        return 1
    fi
    mkdir -p "$(dirname "$dest")"
    rm -rf -- "$dest"
    if [[ -n "$clone_log" ]]; then
        mkdir -p "$(dirname "$clone_log")"
        if ! cp -a --reflink=always "$src" "$dest" 2>"$clone_log"; then
            rm -rf -- "$dest"
            cp -a "$src" "$dest" >>"$clone_log" 2>&1 || return 1
        fi
    elif ! cp -a --reflink=always "$src" "$dest" 2>/dev/null; then
        rm -rf -- "$dest"
        cp -a "$src" "$dest" || return 1
    fi
    [[ -d "$dest" ]]
}

# Guest environment lines for inclusion at the top of a consumer
# RUN.BAT. DBH_GUEST_ENV is a whitespace-separated KEY=VALUE list
# (values must not contain spaces -- a DOS SET limitation). Only
# declared pairs are emitted: leaving a variable unset is how a
# consumer asks the guest program for its own default/auto behavior,
# whereas an explicit KEY=0 forces legacy/off semantics in programs
# that distinguish unset from "0". Batch SET lines also avoid
# spending DOSBox-X's pre-batch -c command slots (~13 observed
# fatal). Usage when generating RUN.BAT:
#   { printf '@echo off\r\n'; dbh_guest_env_lines; ...; }
dbh_guest_env_lines() {
    local kv
    for kv in ${DBH_GUEST_ENV:-}; do
        [[ "$kv" == *=* ]] || continue
        printf 'set %s\r\n' "$kv"
    done
}

# --------------------------------------------------------------------------
# Per-run environment manifest (docs/ENV-MANIFEST.md)
# --------------------------------------------------------------------------
# Every run records what it was TOLD to do (resolved-effective harness
# env, after alias resolution and defaults) beside what the code was
# (harness fingerprint), in $DBH_LOG_DIR/env-manifest.txt:
# [run] at dbh_run_setup, [launch] + [guest-env] at dbh_launch. Guest
# pairs are recorded verbatim (declaration order) as proof of what the
# RUN.BAT generation was told to emit; whether the guest consumed them
# remains the guest program's own startup log's job. Recording never
# fails a launch: write failure warns on stderr and continues. Opt out
# with DBH_ENV_MANIFEST=0 (any other value, incl. unset, means on).

# Single source of truth for the [launch] vars recorded, and for the
# README-sync test. Each entry: CANON_SUFFIX:LEGACY_SUFFIX:DEFAULT,
# where DEFAULT is "." (omit when unset), "present" (record
# present=1 when set), or a literal default applied through dbh_env.
# DOSBOX (resolved command) and DOSBOX_HEADLESS (xvfb-adjusted) are
# special-cased in _dbh_manifest_write_launch.
declare -a DBH_MANIFEST_LAUNCH_VAR_SPECS=(
    "DOSBOX:DOSBOX:."
    "DOSBOX_HEADLESS:DOSBOX_HEADLESS:1"
    "DOSBOX_XVFB:DOSBOX_XVFB:."
    "DOSBOX_CYCLES:DOSBOX_CYCLES:max"
    "DOSBOX_MEMSIZE:DOSBOX_MEMSIZE:64"
    "DOSBOX_CORE:DOSBOX_CORE:auto"
    "DOSBOX_CPUTYPE:DOSBOX_CPUTYPE:."
    "ALLOW_CONCURRENT:DOSBOX_ALLOW_CONCURRENT:."
    "REQUIRE_HARNESS_STAMP:-:."
    "CAPTURE_WAVE:CAPTURE_WAVE:."
    "FLUID_DRIVER:FLUID_DRIVER:."
    "MCP_PORT:MCP_PORT:."
    "DOSBOX_EXTRA_SETS:DOSBOX_EXTRA_SETS:present"
    "DOSBOX_EXTRA_ARGS:DOSBOX_EXTRA_ARGS:present"
)

_dbh_manifest_enabled() {
    [[ "$(dbh_env ENV_MANIFEST ENV_MANIFEST "")" != "0" ]]
}

# A value must never forge extra manifest lines.
_dbh_manifest_sanitize() {
    local value="$1"
    value="${value//$'\r'/}"
    value="${value//$'\n'/}"
    printf '%s' "$value"
}

_dbh_manifest_kv() { # KEY VALUE -- print sanitized KEY=value iff VALUE nonempty
    [[ -n "$2" ]] || return 0
    printf '%s=%s\n' "$1" "$(_dbh_manifest_sanitize "$2")"
}

_dbh_manifest_warn() {
    echo "dbh: warning: could not write env manifest: $1" >&2
}

_dbh_manifest_header() {
    local fp="${DBH_HARNESS_FP:-}"
    if [[ -z "$fp" ]]; then
        fp="$(dbh_harness_fingerprint 2>/dev/null || true)"
        DBH_HARNESS_FP="$fp"
    fi
    local label="${DBH_RUN_LABEL:-$(dbh_env RUN_LABEL DOSBOX_LABEL "")}"
    printf '# dbh env manifest run_id=%s label=%s harness_fp=%s\n' \
        "$(_dbh_manifest_sanitize "${DBH_RUN_ID:-}")" \
        "$(_dbh_manifest_sanitize "$label")" \
        "$(_dbh_manifest_sanitize "$fp")"
}

_dbh_manifest_write_run() { # FILE -- truncate + [run] section
    local file="$1"
    mkdir -p "$DBH_LOG_DIR" 2>/dev/null || return 1
    {
        _dbh_manifest_header
        echo "[run]"
        _dbh_manifest_kv DBH_RUN_ID "${DBH_RUN_ID:-}"
        _dbh_manifest_kv DBH_RUN_KEY "${DBH_RUN_KEY:-}"
        _dbh_manifest_kv DBH_RUN_LABEL "${DBH_RUN_LABEL:-}"
        _dbh_manifest_kv DBH_STAGE_ROOT "${DBH_STAGE_ROOT:-}"
        _dbh_manifest_kv DBH_STAGE_OWNED "${DBH_STAGE_OWNED:-}"
        _dbh_manifest_kv DBH_LOG_DIR "${DBH_LOG_DIR:-}"
        _dbh_manifest_kv DBH_PROJECT_ROOT "${DBH_PROJECT_ROOT:-}"
        _dbh_manifest_kv DBH_TRACE_NAME "${DBH_TRACE_NAME:-}"
        _dbh_manifest_kv DBH_BATCH_NAME "${DBH_BATCH_NAME:-}"
        _dbh_manifest_kv DBH_RUN_DIR "${DBH_RUN_DIR:-}"
        _dbh_manifest_kv DBH_STAGE_BASE "${DBH_STAGE_BASE:-}"
        _dbh_manifest_kv DBH_LOG_BASE "${DBH_LOG_BASE:-}"
        _dbh_manifest_kv DBH_CAPTURE_BASE "${DBH_CAPTURE_BASE:-}"
        _dbh_manifest_kv DBH_WORK_BASE "${DBH_WORK_BASE:-}"
        _dbh_manifest_kv DBH_JOBS "${DBH_JOBS:-}"
        _dbh_manifest_kv DBH_JOBS_RESOLVED "${DBH_JOBS_RESOLVED:-}"
        _dbh_manifest_kv DBH_JOBS_MAX "${DBH_JOBS_MAX:-}"
    } > "$file" 2>/dev/null
}

_dbh_manifest_write_launch() { # FILE -- append [launch] + [guest-env]
    local file="$1"
    {
        echo "[launch]"
        local spec suffix legacy def value key
        for spec in "${DBH_MANIFEST_LAUNCH_VAR_SPECS[@]}"; do
            suffix="${spec%%:*}"
            legacy="${spec#*:}"
            legacy="${legacy%%:*}"
            def="${spec##*:}"
            key="DBH_${suffix}"
            case "$suffix" in
                DOSBOX)
                    if (( ${#DBH_DOSBOX_COMMAND[@]} > 0 )); then
                        value="${DBH_DOSBOX_COMMAND[*]}"
                    elif [[ "$legacy" == "-" ]]; then
                        value="${!key:-}"
                    else
                        value="$(dbh_env "$suffix" "$legacy" "")"
                    fi
                    ;;
                DOSBOX_HEADLESS)
                    value="$(dbh_env "$suffix" "$legacy" "$def")"
                    if [[ "$(dbh_env DOSBOX_XVFB DOSBOX_XVFB "")" == "1" ]] &&
                       command -v xvfb-run >/dev/null 2>&1; then
                        value=0
                    fi
                    ;;
                REQUIRE_HARNESS_STAMP)
                    value="${DBH_REQUIRE_HARNESS_STAMP:-}"
                    ;;
                *)
                    if [[ "$def" == "present" ]]; then
                        if [[ -n "$(dbh_env "$suffix" "$legacy" "")" ]]; then
                            value="present=1"
                        else
                            value=""
                        fi
                    elif [[ "$def" == "." ]]; then
                        if [[ "$legacy" == "-" ]]; then
                            value="${!key:-}"
                        else
                            value="$(dbh_env "$suffix" "$legacy" "")"
                        fi
                    else
                        value="$(dbh_env "$suffix" "$legacy" "$def")"
                    fi
                    ;;
            esac
            _dbh_manifest_kv "$key" "$value"
        done
        local kv any=0
        for kv in ${DBH_GUEST_ENV:-}; do
            [[ "$kv" == *=* ]] || continue
            any=1
            break
        done
        if [[ "$any" == 1 ]]; then
            echo "[guest-env]"
            for kv in ${DBH_GUEST_ENV:-}; do
                [[ "$kv" == *=* ]] || continue
                _dbh_manifest_sanitize "$kv"
                echo
            done
        fi
    } >> "$file" 2>/dev/null
}

# dbh_write_env_manifest [run|launch] -- always returns 0; recording
# must never fail a setup or a launch (warns on stderr instead).
dbh_write_env_manifest() {
    _dbh_manifest_enabled || return 0
    [[ -n "${DBH_LOG_DIR:-}" ]] || return 0
    local file="$DBH_LOG_DIR/env-manifest.txt"
    if [[ "${1:-run}" == "launch" ]]; then
        if [[ ! -f "$file" ]]; then
            _dbh_manifest_write_run "$file" || _dbh_manifest_warn "$file"
        fi
        grep -qx '\[launch\]' "$file" 2>/dev/null && return 0
        _dbh_manifest_write_launch "$file" || _dbh_manifest_warn "$file"
    else
        _dbh_manifest_write_run "$file" || _dbh_manifest_warn "$file"
    fi
    return 0
}

# Verify a consumer executable against its Papers-Please recorded
# stamp, then stage it. The builder records stamp + item list with
# pp_stamp_write_recorded (lib/vendor/papers-please.sh); this helper
# recomputes over the recorded items and refuses stale artifacts
# (PP_ALLOW_STALE=1 downgrades to a warning, matching PP). Without
# PP loaded it degrades to a plain copy with a warning. The SRC
# existence check is part of the PP verdict.
# Usage: dbh_stage_exe LABEL SRC DEST STAMP INPUTS ROOT HINT
dbh_stage_exe() {
    local label="$1" src="$2" dest="$3" stamp="$4" inputs="$5" root="$6" hint="$7"
    if [[ "${DBH_PP_LOADED:-0}" -eq 1 ]] && declare -F pp_require_recorded >/dev/null 2>&1; then
        pp_require_recorded "$label" "$stamp" "$inputs" "$root" "$hint" "$src" || return 1
    else
        echo "dbh: warning: Papers-Please not loaded; staging $src unverified" >&2
        [[ -f "$src" ]] || return 1
    fi
    mkdir -p "$(dirname "$dest")"
    cp -f -- "$src" "$dest"
}

# Copy guest-produced files out of the stage into the preserved log
# dir.  Call BEFORE dbh_stage_cleanup / stage deletion.  Missing files
# are not fatal (a crashed guest may produce none of them).
# Usage: dbh_preserve_logs [host-file ...]   (defaults: stage files)
dbh_preserve_logs() {
    mkdir -p "$DBH_LOG_DIR"
    if (( $# == 0 )); then
        set -- "$DBH_STAGE_ROOT/FREE9X.LOG" "$DBH_STAGE_ROOT/F9XOUT.TXT" \
               "$DBH_STAGE_ROOT/F9XCRT.LOG" "$DBH_STAGE_ROOT/$DBH_TRACE_NAME"
    fi
    local f
    for f in "$@"; do
        if [[ -f "$f" ]]; then
            cp -f "$f" "$DBH_LOG_DIR/$(basename "$f")" 2>/dev/null || true
        fi
    done
    return 0
}

# --------------------------------------------------------------------------
# /proc helpers (Linux).  Fields after comm: 1 state, 2 ppid, 3 pgrp,
# 4 session, ... 20 starttime (jiffies since boot -- the PID-reuse guard).
# --------------------------------------------------------------------------

dbh_stat_field() {
    local pid="$1"
    local field="$2"
    local stat rest
    [[ -r "/proc/$pid/stat" ]] || return 1
    stat="$(< "/proc/$pid/stat")" || return 1
    rest="${stat#*) }"
    # shellcheck disable=SC2086
    set -- $rest
    (( field >= 1 && field <= $# )) || return 1
    printf '%s\n' "${!field}"
}

dbh_session_pgids() {
    local sid="$1"
    local stat pid session pgid
    local -A groups=()
    [[ -n "$sid" ]] || return 1
    for stat in /proc/[0-9]*/stat; do
        [[ -r "$stat" ]] || continue
        pid="${stat#/proc/}"
        pid="${pid%/stat}"
        session="$(dbh_stat_field "$pid" 4 2>/dev/null || true)"
        [[ "$session" == "$sid" ]] || continue
        pgid="$(dbh_stat_field "$pid" 3 2>/dev/null || true)"
        [[ -n "$pgid" ]] && groups["$pgid"]=1
    done
    if (( ${#groups[@]} == 0 )); then
        return 1
    fi
    printf '%s\n' "${!groups[@]}"
}

dbh_session_alive() {
    local sid="$1"
    local pgids
    [[ -n "$sid" ]] || return 1
    pgids="$(dbh_session_pgids "$sid")" || return 1
    [[ -n "$pgids" ]]
}

# Signal ONLY the process groups inside session $1 (TERM, grace, KILL).
# Refuses to signal our own session.  Never signals by process name.
dbh_kill_session() {
    local sid="$1"
    local self_sid pgids pgid attempt
    [[ -n "$sid" ]] || return 0
    self_sid="$(dbh_stat_field $$ 4 2>/dev/null || true)"
    if [[ "$sid" == "$self_sid" || "$sid" == "$$" ]]; then
        echo "dbh: refusing to signal own session $sid" >&2
        return 1
    fi
    pgids="$(dbh_session_pgids "$sid")" || return 0
    [[ -n "$pgids" ]] || return 0
    for pgid in $pgids; do
        kill -TERM -- "-$pgid" 2>/dev/null || true
    done
    for ((attempt = 0; attempt < 30; ++attempt)); do
        dbh_session_alive "$sid" || return 0
        sleep 0.1
    done
    for pgid in $pgids; do
        kill -KILL -- "-$pgid" 2>/dev/null || true
    done
    return 0
}

# Owner liveness: PID *and* /proc starttime must still match, so a
# recycled PID is never mistaken for the (dead) launching script.
dbh_owner_alive() {
    local pid="$1"
    local start="$2"
    local current
    [[ -n "$pid" ]] || return 1
    if [[ -n "$start" && "$start" != "0" ]]; then
        current="$(dbh_stat_field "$pid" 20 2>/dev/null || true)"
        [[ "$current" == "$start" ]] || return 1
        return 0
    fi
    kill -0 "$pid" 2>/dev/null
}

# --------------------------------------------------------------------------
# Registry (.run files): one per launch, all keyed by run-id.
# Format (key=value lines; legacy fields first for old readers):
#   run_id, label, stage, owner_pid, owner_start, pid, pgid, sid,
#   pidfile, statusfile, log
# --------------------------------------------------------------------------

# Parse a registry file into the _reg_* globals (no subshell).
_dbh_read_registry() {
    local registry="$1"
    _reg_run_id=""; _reg_label=""; _reg_stage=""
    _reg_harness_fp=""; _reg_papers_please=""
    _reg_owner_pid=""; _reg_owner_start=""; _reg_pid=""
    _reg_pgid=""; _reg_sid=""; _reg_pidfile=""
    _reg_statusfile=""; _reg_log=""
    local key value
    [[ -r "$registry" ]] || return 1
    while IFS='=' read -r key value; do
        case "$key" in
            run_id) _reg_run_id="$value" ;;
            label) _reg_label="$value" ;;
            stage) _reg_stage="$value" ;;
            harness_fp) _reg_harness_fp="$value" ;;
            papers_please) _reg_papers_please="$value" ;;
            owner_pid) _reg_owner_pid="$value" ;;
            owner_start) _reg_owner_start="$value" ;;
            pid) _reg_pid="$value" ;;
            pgid) _reg_pgid="$value" ;;
            sid) _reg_sid="$value" ;;
            pidfile) _reg_pidfile="$value" ;;
            statusfile) _reg_statusfile="$value" ;;
            log) _reg_log="$value" ;;
        esac
    done < "$registry"
    # Legacy registries recorded pgid instead of sid.
    [[ -n "$_reg_sid" ]] || _reg_sid="$_reg_pgid"
    return 0
}

# Remove emulator sessions whose launching script is dead (PID+start
# mismatch).  Deletes registry/pid/status files only -- the recorded
# log and everything in the log dir are preserved.
dbh_reap_orphans() {
    local registry
    shopt -s nullglob
    for registry in "$DBH_RUN_DIR"/*.run; do
        _dbh_read_registry "$registry" || continue
        if dbh_owner_alive "$_reg_owner_pid" "$_reg_owner_start"; then
            continue
        fi
        if [[ -n "$_reg_sid" ]]; then
            dbh_kill_session "$_reg_sid" || true
        fi
        rm -f -- "$registry"
        [[ -n "$_reg_pidfile" ]] && rm -f -- "$_reg_pidfile"
        [[ -n "$_reg_statusfile" ]] && rm -f -- "$_reg_statusfile"
    done
    shopt -u nullglob
}

# Lexically normalise a path for stage comparison: absolutize,
# strip trailing slashes, resolve symlinks when the directory exists.
_dbh_norm_path() {
    local p="$1"
    [[ -n "$p" ]] || return 1
    case "$p" in
        /*) ;;
        *) p="$PWD/$p" ;;
    esac
    while [[ "$p" != "/" && "$p" == */ ]]; do
        p="${p%/}"
    done
    if [[ -d "$p" ]]; then
        (cd "$p" && pwd)
    else
        printf '%s\n' "$p"
    fi
}

# One-mount/one-live-session guard, scoped per stage (folded in
# from CFlat's test-dosbox.sh): refuse a launch only when a live
# registered session owns the SAME stage being requested, so
# parallel runs on distinct stage clones proceed without any
# opt-out.  Conservative cases still refuse: no stage known for
# this launch, or a legacy registry with no recorded stage (its
# mount cannot be proven distinct).  DBH_ALLOW_CONCURRENT=1
# (legacy F9X_DOSBOX_ALLOW_CONCURRENT=1) remains the explicit
# opt-out for genuinely shared mounts.
# Usage: dbh_guard_concurrent [stage-dir]
dbh_guard_concurrent() {
    local allow=""
    allow="$(dbh_env ALLOW_CONCURRENT DOSBOX_ALLOW_CONCURRENT "")"
    # The full legacy name does not fit the DBH_/F9X_ suffix scheme:
    [[ -n "${DBH_DOSBOX_ALLOW_CONCURRENT:-}" ]] && allow="$DBH_DOSBOX_ALLOW_CONCURRENT"
    [[ -z "$allow" && -n "${F9X_DOSBOX_ALLOW_CONCURRENT:-}" ]] && allow="$F9X_DOSBOX_ALLOW_CONCURRENT"
    [[ -n "$allow" ]] && return 0
    local requested="${1:-${DBH_STAGE_ROOT:-}}"
    local requested_norm=""
    if [[ -n "$requested" ]]; then
        requested_norm="$(_dbh_norm_path "$requested" || true)"
    fi
    local registry reg_norm
    shopt -s nullglob
    for registry in "$DBH_RUN_DIR"/*.run; do
        _dbh_read_registry "$registry" || continue
        if dbh_owner_alive "$_reg_owner_pid" "$_reg_owner_start"; then
            reg_norm=""
            [[ -n "$_reg_stage" ]] && reg_norm="$(_dbh_norm_path "$_reg_stage" || true)"
            if [[ -n "$requested_norm" && -n "$reg_norm" && "$reg_norm" != "$requested_norm" ]]; then
                continue  # live session on a distinct stage: parallel-safe
            fi
            echo "dbh: active session ${_reg_sid:-?} owns a staged mount${_reg_stage:+ stage=$_reg_stage}; refusing concurrent mount (see $registry). Set DBH_ALLOW_CONCURRENT=1 only for genuinely shared mounts." >&2
            return 1
        fi
    done
    shopt -u nullglob
    return 0
}

# Human-readable registry listing (used by tools/list-runs.sh).
dbh_list_runs() {
    local registry state
    mkdir -p "$DBH_RUN_DIR"
    shopt -s nullglob
    local -a files=("$DBH_RUN_DIR"/*.run)
    shopt -u nullglob
    if (( ${#files[@]} == 0 )); then
        echo "no registered DOSBox runs in $DBH_RUN_DIR"
        return 0
    fi
    for registry in "${files[@]}"; do
        _dbh_read_registry "$registry" || continue
        if dbh_owner_alive "$_reg_owner_pid" "$_reg_owner_start"; then
            state="ALIVE"
        else
            state="dead (orphan; run cleanup-runs)"
        fi
        printf '%s owner=%s sid=%s run_id=%s\n  stage=%s\n  log=%s\n  harness_fp=%s papers_please=%s\n' \
            "$state" "${_reg_owner_pid:-?}" "${_reg_sid:-?}" \
            "${_reg_run_id:-$(basename "$registry" .run)}" \
            "${_reg_stage:-(unknown)}" "${_reg_log:-(unknown)}" \
            "${_reg_harness_fp:-(none)}" "${_reg_papers_please:-(unknown)}"
    done
}

# --------------------------------------------------------------------------
# DOSBox-X command construction
# --------------------------------------------------------------------------

# Find a General MIDI soundfont for DOSBox-X FluidSynth MPU output.
# Sets DBH_DOSBOX_SF2 + DBH_MIDI_SYNTH when found.  Call before writing
# a guest batch file so the guest flag can be baked in.
dbh_detect_soundfont() {
    local candidate
    local sf
    sf="$(dbh_env SOUNDFONT SOUNDFONT "")"
    if [[ -n "$sf" && -f "$sf" ]]; then
        DBH_DOSBOX_SF2="$sf"
        export DBH_MIDI_SYNTH=1
        F9X_MIDI_SYNTH=1
        export F9X_MIDI_SYNTH
        return 0
    fi
    for candidate in \
        /usr/share/sounds/sf2/FluidR3_GM.sf2 \
        /usr/share/sounds/sf2/GeneralUser-GS.sf2 \
        /usr/share/sounds/sf2/GeneralUser_GS.sf2 \
        /usr/share/sounds/sf2/default.sf2 \
        "$HOME/.local/share/flatpak/app/com.dosbox_x.DOSBox-X/current/active/files/share/dosbox-x/"*.sf2 \
        "$HOME/.config/dosbox-x/"*.sf2; do
        if [[ -f "$candidate" ]]; then
            DBH_DOSBOX_SF2="$candidate"
            export DBH_MIDI_SYNTH=1
            F9X_MIDI_SYNTH=1
            export F9X_MIDI_SYNTH
            return 0
        fi
    done
    DBH_DOSBOX_SF2=""
    return 1
}

# --- DOSBox-X fork shared-cache auto-update ----------------------------------
# Mirrors the harness's own consumer pattern (Dependency-Fetcher
# check-head): DBH_HARNESS_ALWAYS_UPDATE=1 (or DFETCH_ALWAYS_UPDATE=1)
# upgrades a stale-cache notice to fetch+build-or-refuse.  Called from
# dbh_launch; consumers may also call dbh_ensure_dosbox_x_current at
# gate entry.  Explicit binary overrides (DBH_DOSBOX /
# DBH_DOSBOX_TREE_BUILD) always skip it -- the user's chosen binary is
# never second-guessed.  The fast path (cache marker == pin, binary
# executable) is two file reads.

_dbh_dosbox_x_cache_root() {
    local root=""
    root="$(dbh_env DOSBOX_X_CACHE DOSBOX_X_CACHE "")"
    if [[ -z "$root" && -n "${HOME:-}" ]]; then
        root="$HOME/.cache/dosbox-harness/dosbox-x"
    fi
    printf '%s' "$root"
}

_dbh_dosbox_x_pin_commit() {
    sed -n 's/^DEP_COMMIT=//p' "$DBH_HARNESS_ROOT/deps/dosbox-x.pin" 2>/dev/null | head -n 1
}

# Print the shared-cache binary path iff it is executable AND its
# .pin-commit marker matches the pin; otherwise print nothing, rc 1.
_dbh_dosbox_x_current_binary() {
    local root="" pin="" cached=""
    root="$(_dbh_dosbox_x_cache_root)"
    [[ -n "$root" && -x "$root/dosbox-x/src/dosbox-x" ]] || return 1
    pin="$(_dbh_dosbox_x_pin_commit)"
    [[ -n "$pin" ]] || return 1
    cached="$(cat "$root/dosbox-x/.pin-commit" 2>/dev/null || true)"
    [[ "$cached" == "$pin" ]] || return 1
    printf '%s\n' "$root/dosbox-x/src/dosbox-x"
}

# Once-per-process notice when the sibling fork checkout's HEAD has
# moved past the pin (maintainer bump signal, Dependency-Fetcher
# check-head style).  Never mutates the pin from a launch.
_dbh_dosbox_x_head_notice() {
    [[ -z "${_DBH_FORK_HEAD_NOTICED:-}" ]] || return 0
    _DBH_FORK_HEAD_NOTICED=1
    command -v git >/dev/null 2>&1 || return 0
    local src="$DBH_HARNESS_ROOT/../dosbox-x"
    [[ -d "$src/.git" ]] || return 0
    local pin="" head=""
    pin="$(_dbh_dosbox_x_pin_commit)"
    [[ -n "$pin" ]] || return 0
    head="$(git -C "$src" rev-parse HEAD 2>/dev/null || true)"
    [[ -n "$head" && "$head" != "$pin" ]] || return 0
    if git -C "$src" merge-base --is-ancestor "$pin" "$head" 2>/dev/null; then
        echo "dbh: notice: DOSBox-X fork HEAD ${head:0:12} is newer than pinned ${pin:0:12}; continuing with the pin (maintainers: tools/fetch-dosbox-x.sh --sync-head --build to bump)" >&2
    else
        echo "dbh: notice: DOSBox-X fork HEAD ${head:0:12} is NOT a descendant of pinned ${pin:0:12} (history rewrite?); continuing with the pin" >&2
    fi
    return 0
}

_dbh_dosbox_x_update_locked() {
    local pin="$1" root="$2"
    _dbh_dosbox_x_current_binary >/dev/null && return 0
    local fetcher="${DBH_DOSBOX_X_FETCHER:-$DBH_HARNESS_ROOT/tools/fetch-dosbox-x.sh}"
    if [[ "${DBH_HARNESS_ALWAYS_UPDATE:-}" == "1" || "${DFETCH_ALWAYS_UPDATE:-}" == "1" ]]; then
        echo "dbh: always-update set: fetching+building DOSBox-X fork ${pin:0:12} into shared cache $root/dosbox-x ..." >&2
        if [[ -x "$fetcher" ]] && "$fetcher" --dest "$root/dosbox-x" --build && _dbh_dosbox_x_current_binary >/dev/null; then
            return 0
        fi
        echo "dbh: DOSBox-X fork update failed; refusing launch (DBH_HARNESS_ALWAYS_UPDATE=1; unset it or set DBH_DOSBOX to a specific binary)" >&2
        return 1
    fi
    echo "dbh: notice: shared-cache DOSBox-X is stale/missing (pin ${pin:0:12}); continuing with fallback binary. Run tools/fetch-dosbox-x.sh --build or set DBH_HARNESS_ALWAYS_UPDATE=1 to update automatically." >&2
    return 0
}

# Ensure the shared-cache DOSBox-X fork build matches deps/dosbox-x.pin.
# rc 1 only in always-update mode when the update fails (sync-or-refuse,
# mirroring the consumer harness-update convention); otherwise a notice
# and rc 0 with fallback binaries still available to the probe.
dbh_ensure_dosbox_x_current() {
    [[ -n "$(dbh_env DOSBOX DOSBOX "")" ]] && return 0
    [[ -n "$(dbh_env DOSBOX_TREE_BUILD DOSBOX_TREE_BUILD "")" ]] && return 0
    local pin=""
    pin="$(_dbh_dosbox_x_pin_commit)"
    [[ -n "$pin" ]] || return 0
    _dbh_dosbox_x_head_notice
    _dbh_dosbox_x_current_binary >/dev/null && return 0
    local root=""
    root="$(_dbh_dosbox_x_cache_root)"
    [[ -n "$root" ]] || return 0
    mkdir -p "$root" 2>/dev/null || true
    if command -v flock >/dev/null 2>&1 && ( : >>"$root/.update.lock" ) 2>/dev/null; then
        ( flock -x 9; _dbh_dosbox_x_update_locked "$pin" "$root" ) 9>"$root/.update.lock"
    else
        _dbh_dosbox_x_update_locked "$pin" "$root"
    fi
}

# Default binary probe, in order:
#   1. $DBH_DOSBOX_TREE_BUILD (legacy F9X_DOSBOX_TREE_BUILD) if set --
#      an explicit override always wins (and a set-but-missing path
#      probes nothing, exactly as before).
#   2. The machine-shared fetched fork build:
#      ${DBH_DOSBOX_X_CACHE:-~/.cache/dosbox-harness/dosbox-x}/dosbox-x
#      (tools/fetch-dosbox-x.sh default dest), used only when its
#      .pin-commit marker matches deps/dosbox-x.pin's DEP_COMMIT.
#      Shared across harness checkouts/consumers on this machine and
#      immune to consumer vendor-tree syncs; built once per commit.
#   3. A per-harness fetched build at
#      $DBH_HARNESS_ROOT/build/dosbox-x/src/dosbox-x (manifest-default
#      dest; supported for explicit --dest fetches).
#   4. The historical default guess ~/Projects/dosbox-x/src/dosbox-x.
# Prints the path only if executable.  DBH_DOSBOX itself (handled by
# the caller) outranks all of these.
dbh_probe_tree_binary() {
    local cand=""
    cand="$(dbh_env DOSBOX_TREE_BUILD DOSBOX_TREE_BUILD "")"
    if [[ -n "$cand" ]]; then
        [[ -x "$cand" ]] && printf '%s\n' "$cand"
        return 0
    fi
    local shared=""
    shared="$(_dbh_dosbox_x_current_binary)" && {
        printf '%s\n' "$shared"
        return 0
    }
    cand="$DBH_HARNESS_ROOT/build/dosbox-x/src/dosbox-x"
    if [[ -x "$cand" ]]; then
        printf '%s\n' "$cand"
        return 0
    fi
    cand="$HOME/Projects/dosbox-x/src/dosbox-x"
    [[ -x "$cand" ]] && printf '%s\n' "$cand"
}

# Capability probe (consumer decides what it gates): true when the
# selected DOSBox-X binary predates/contains the nested protected-mode
# EXEC fixes, detected by tree-build path.  Explicit override:
# DBH_NESTED_EXEC_OK=1|0 (legacy F9X_EXCLUSIVE_OK).
dbh_dosbox_is_patched_for_nested_exec() {
    local gate=""
    gate="$(dbh_env NESTED_EXEC_OK EXCLUSIVE_OK "")"
    [[ -n "${DBH_NESTED_EXEC_OK:-}" ]] && gate="$DBH_NESTED_EXEC_OK"
    [[ -z "$gate" && -n "${F9X_EXCLUSIVE_OK:-}" ]] && gate="$F9X_EXCLUSIVE_OK"
    if [[ "$gate" == "1" ]]; then
        return 0
    fi
    if [[ -n "$gate" ]]; then
        return 1
    fi
    local raw=""
    raw="$(dbh_env DOSBOX DOSBOX "")"
    if [[ -z "$raw" ]]; then
        raw="$(dbh_probe_tree_binary || true)"
    fi
    case "$raw" in
        *dosbox-x/src/dosbox-x*|*/dosbox-x/dosbox-x)
            return 0
            ;;
    esac
    return 1
}

# Build DBH_DOSBOX_COMMAND from DBH_DOSBOX/F9X_DOSBOX.
# Default binary: $DBH_DOSBOX, else the fetched pinned fork build
# (build/dosbox-x, tools/fetch-dosbox-x.sh), else the tree-build probe
# (DBH_DOSBOX_TREE_BUILD, default ~/Projects/dosbox-x/src/dosbox-x),
# else the Flatpak.
# Headless by default (DBH_DOSBOX_HEADLESS=0 to watch): dummy SDL video
# AND audio drivers -- no display, no host audio-device contention
# across parallel workers.  For Flatpak the --env flags are inserted
# right after `flatpak run <app-id>`; otherwise an `env` prefix is used.
dbh_dosbox_command_init() {
    local raw=""
    raw="$(dbh_env DOSBOX DOSBOX "")"
    if [[ -z "$raw" ]]; then
        raw="$(dbh_probe_tree_binary || true)"
    fi
    raw="${raw:-flatpak run com.dosbox_x.DOSBox-X}"
    # shellcheck disable=SC2206
    DBH_DOSBOX_COMMAND=($raw)
    if (( ${#DBH_DOSBOX_COMMAND[@]} == 0 )); then
        echo "dbh: empty DOSBox command" >&2
        return 1
    fi
    local headless=""
    headless="$(dbh_env DOSBOX_HEADLESS DOSBOX_HEADLESS 1)"
    # Private Xvfb mode (folded in from CFlat's test-dosbox.sh): wrap
    # the command in `xvfb-run -a` and skip dummy-driver injection
    # (the virtual display is the point).  Never implies :0/:1.
    local xvfb=""
    xvfb="$(dbh_env DOSBOX_XVFB DOSBOX_XVFB "")"
    if [[ "$xvfb" == "1" ]]; then
        if command -v xvfb-run >/dev/null 2>&1; then
            DBH_DOSBOX_COMMAND=(xvfb-run -a "${DBH_DOSBOX_COMMAND[@]}")
            headless=0
        else
            echo "dbh: DBH_DOSBOX_XVFB=1 but xvfb-run not found; falling back to dummy video" >&2
        fi
    fi
    if [[ "$headless" != "0" ]]; then
        if [[ "${DBH_DOSBOX_COMMAND[0]}" == "flatpak" ]]; then
            DBH_DOSBOX_COMMAND=(
                "${DBH_DOSBOX_COMMAND[@]:0:2}"
                "--env=SDL_VIDEODRIVER=dummy"
                "--env=SDL_AUDIODRIVER=dummy"
                "--env=SDL_AUDIO_DRIVER=dummy"
                "${DBH_DOSBOX_COMMAND[@]:2}"
            )
        else
            # SDL_AUDIO_DRIVER is the SDL3 spelling (SDL2 uses
            # SDL_AUDIODRIVER); set both so SDL3-based audio paths
            # (e.g. libfluidsynth's sdl3 driver) are dummy-silenced too.
            DBH_DOSBOX_COMMAND=(
                env SDL_VIDEODRIVER=dummy SDL_AUDIODRIVER=dummy SDL_AUDIO_DRIVER=dummy "${DBH_DOSBOX_COMMAND[@]}"
            )
        fi
    fi
    F9X_DOSBOX_COMMAND=("${DBH_DOSBOX_COMMAND[@]}")
    return 0
}

# --------------------------------------------------------------------------
# Launch / cleanup / waiting
# --------------------------------------------------------------------------

# Tear down THIS run's session only: signal its session's groups,
# remove registry/pid/status, losslessly compress wave captures
# (emulator is dead by then, files are stable).  Logs are untouched.
dbh_cleanup() {
    if [[ -n "$DBH_DOSBOX_SID" ]]; then
        dbh_kill_session "$DBH_DOSBOX_SID" || true
    elif [[ -n "$DBH_DOSBOX_PGID" ]]; then
        # Legacy registrations only recorded a process group.
        local pgid="$DBH_DOSBOX_PGID"
        local self_pgid
        self_pgid="$(dbh_stat_field $$ 3 2>/dev/null || true)"
        if [[ "$pgid" != "$self_pgid" && "$pgid" != "$$" ]]; then
            kill -TERM -- "-$pgid" 2>/dev/null || true
        fi
    fi
    [[ -n "$DBH_DOSBOX_REGISTRY" ]] && rm -f -- "$DBH_DOSBOX_REGISTRY" 2>/dev/null || true
    [[ -n "$DBH_DOSBOX_PIDFILE" ]] && rm -f -- "$DBH_DOSBOX_PIDFILE" 2>/dev/null || true
    [[ -n "$DBH_DOSBOX_STATUSFILE" ]] && rm -f -- "$DBH_DOSBOX_STATUSFILE" 2>/dev/null || true
    if [[ -n "${DBH_DOSBOX_CAPTURE_DIR:-}" && -d "$DBH_DOSBOX_CAPTURE_DIR" ]] &&
       command -v ffmpeg >/dev/null 2>&1; then
        local wav
        for wav in "$DBH_DOSBOX_CAPTURE_DIR"/*.wav; do
            [[ -f "$wav" ]] || continue
            if ffmpeg -v error -y -i "$wav" -c:a flac "${wav%.wav}.flac" 2>/dev/null; then
                rm -f -- "$wav"
            else
                echo "dbh: flac compression failed for $wav (kept WAV)" >&2
            fi
        done
    fi
    DBH_DOSBOX_CAPTURE_DIR=""; F9X_DOSBOX_CAPTURE_DIR=""
    DBH_DOSBOX_LOG=""
    DBH_DOSBOX_PID=""; DBH_DOSBOX_PGID=""; DBH_DOSBOX_SID=""
    DBH_DOSBOX_PIDFILE=""; DBH_DOSBOX_STATUSFILE=""; DBH_DOSBOX_REGISTRY=""
    DBH_LAUNCH_START_NS=""; DBH_LAUNCH_END_NS=0
    F9X_DOSBOX_PID=""; F9X_DOSBOX_PGID=""; F9X_DOSBOX_SID=""
    F9X_DOSBOX_PIDFILE=""; F9X_DOSBOX_STATUSFILE=""; F9X_DOSBOX_REGISTRY=""
}

# Install EXIT/INT/TERM/HUP traps that run dbh_cleanup.  Tools that
# also own a stage should install ONE composed trap instead (see
# tools/run-batch.sh) so preservation happens before stage deletion.
dbh_install_traps() {
    trap dbh_cleanup EXIT
    trap 'dbh_cleanup; exit 130' INT
    trap 'dbh_cleanup; exit 143' TERM
    trap 'dbh_cleanup; exit 129' HUP
}

# Start DOSBox-X in a private session writing stdout/stderr to $1.
# Remaining args are appended after the harness -set defaults, e.g.
#   dbh_launch "$LOG" -noconfig -noautoexec -c "mount c $STAGE" -c "C:\\RUN.BAT"
# Defaults (all overridable, DBH_ wins over legacy F9X_):
#   memsize=64 cycles=max core=auto, quit warning off (no zenity popup
#   orphaning teardown), background throttle off, SB16 on unless
#   DBH_DOSBOX_NOSOUND, FluidSynth MIDI when a soundfont was detected,
#   MCP server when DBH_MCP_PORT set, wave capture into a per-run dir
#   when DBH_CAPTURE_WAVE set, integration device when DBH_KB_HOOK /
#   DBH_KB_HX set, cputype/mcb-repair when requested.  Extra -set lines
#   (one per line) via DBH_DOSBOX_EXTRA_SETS; extra raw args (one per
#   line) via DBH_DOSBOX_EXTRA_ARGS.
dbh_launch() {
    local log="$1"
    shift
    local owner_start pidfile statusfile registry setsid_cmd launcher_pid attempt

    dbh_ensure_dosbox_x_current || return 1
    dbh_dosbox_command_init || return 1
    mkdir -p "$(dirname "$log")" "$DBH_RUN_DIR"
    DBH_DOSBOX_LOG="$log"
    dbh_reap_orphans
    dbh_guard_concurrent "${DBH_STAGE_ROOT:-}" || return 1
    # Harness provenance + optional Papers-Please stamp gate.
    # Recording is always on (registry + summary); refusal only
    # when DBH_REQUIRE_HARNESS_STAMP=1 (warn = warning only).
    local require_stamp="${DBH_REQUIRE_HARNESS_STAMP:-}"
    if [[ -n "$require_stamp" && "$require_stamp" != "0" ]]; then
        if ! dbh_check_harness_stamp; then
            if [[ "$require_stamp" == "warn" ]]; then
                echo "dbh: warning: harness fingerprint stamp missing/stale ($(dbh_harness_stamp_path)); continuing (DBH_REQUIRE_HARNESS_STAMP=warn)" >&2
            else
                echo "dbh: refusing launch: harness fingerprint stamp missing/stale ($(dbh_harness_stamp_path)); stamp it with: $DBH_HARNESS_ROOT/tools/stamp-harness.sh" >&2
                return 1
            fi
        fi
    fi
    dbh_harness_fingerprint >/dev/null || DBH_HARNESS_FP=""

    [[ -n "${DBH_RUN_ID:-}" ]] || DBH_RUN_ID="$(dbh_new_run_id dosbox)"
    DBH_RUN_KEY="$DBH_RUN_ID"
    dbh_write_env_manifest launch
    owner_start="$(dbh_stat_field $$ 20 2>/dev/null || echo 0)"
    # One suffix for the whole triplet: pid/status/registry for a run
    # are visibly a set (Free9x minted three independent $RANDOMs).
    pidfile="$DBH_RUN_DIR/dosbox-$DBH_RUN_ID.pid"
    statusfile="$DBH_RUN_DIR/dosbox-$DBH_RUN_ID.status"
    registry="$DBH_RUN_DIR/dosbox-$DBH_RUN_ID.run"
    rm -f -- "$pidfile" "$statusfile" "$registry"

    if setsid --fork true >/dev/null 2>&1; then
        setsid_cmd=(setsid --fork)
    else
        setsid_cmd=(setsid)
    fi

    local memsize cycles core
    memsize="$(dbh_env DOSBOX_MEMSIZE DOSBOX_MEMSIZE 64)"
    cycles="$(dbh_env DOSBOX_CYCLES DOSBOX_CYCLES max)"
    core="$(dbh_env DOSBOX_CORE DOSBOX_CORE auto)"

    local -a sets=(
        -set "dosbox memsize=$memsize"
        -set "cpu cycles=$cycles"
        -set "cpu core=$core"
    )
    local v
    v="$(dbh_env DOSBOX_CPUTYPE DOSBOX_CPUTYPE "")"
    [[ -n "$v" ]] && sets+=(-set "cpu cputype=$v")
    v="$(dbh_env DOSBOX_MCB_REPAIR DOSBOX_MCB_REPAIR "")"
    [[ -n "$v" ]] && sets+=(-set "dos mcb corruption becomes application free memory=true")
    v="$(dbh_env DOSBOX_QUIT_PROMPT DOSBOX_QUIT_PROMPT "")"
    [[ -z "$v" ]] && sets+=(-set "dosbox quit warning=false")
    v="$(dbh_env MCP_PORT MCP_PORT "")"
    [[ -n "$v" ]] && sets+=(-set "dosbox mcp_server=$v")

    DBH_DOSBOX_CAPTURE_DIR=""
    v="$(dbh_env CAPTURE_WAVE CAPTURE_WAVE "")"
    if [[ -n "$v" ]]; then
        # On disk under the project (never tmpfs): WAVs are large, and
        # the per-run subdir keeps parallel workers collision-free.
        local capture_dir="$DBH_CAPTURE_BASE/$DBH_RUN_ID"
        mkdir -p "$capture_dir"
        DBH_DOSBOX_CAPTURE_DIR="$capture_dir"
        sets+=(-set "dosbox captures=$capture_dir")
    fi
    v="$(dbh_env DOSBOX_BACKGROUND_THROTTLE DOSBOX_BACKGROUND_THROTTLE "")"
    [[ -z "$v" ]] && sets+=(-set "cpu background throttle=false")
    if [[ -n "$(dbh_env KB_HOOK KB_HOOK "")" || -n "$(dbh_env KB_HX KB_HX "")" ]]; then
        sets+=(-set "cpu integration device=true")
    fi
    if [[ -n "${DBH_DOSBOX_SF2:-}" ]]; then
        # Route FluidSynth through SDL when headless: DOSBox-X's
        # MidiHandler_fluidsynth otherwise creates its own PulseAudio
        # audio driver (upstream midi_synth.h defaults Linux to
        # pulseaudio), bypassing the headless dummy SDL driver and
        # making guest MIDI audible in automated runs. Via SDL the
        # dummy silences it headless. Interactive runs keep the
        # upstream pulseaudio default; DBH_FLUID_DRIVER always wins.
        local fluid_driver=""
        fluid_driver="$(dbh_env FLUID_DRIVER FLUID_DRIVER "")"
        if [[ -z "$fluid_driver" ]]; then
            if [[ "$(dbh_env DOSBOX_HEADLESS DOSBOX_HEADLESS 1)" != "0" ]]; then
                # sdl3: system libfluidsynth (>=2.6) registers "sdl3";
                # bundled-source builds register "sdl2" instead --
                # override with DBH_FLUID_DRIVER=sdl2 there.
                fluid_driver="sdl3"
            else
                fluid_driver="pulseaudio"
            fi
        fi
        sets+=(-set "midi mididevice=fluidsynth" -set "midi fluid.soundfont=$DBH_DOSBOX_SF2" -set "midi fluid.driver=$fluid_driver")
        export DBH_MIDI_SYNTH=1
    fi
    v="$(dbh_env DOSBOX_NOSOUND DOSBOX_NOSOUND "")"
    [[ -z "$v" ]] && sets+=(-set "sblaster sbtype=sb16")

    # Caller-supplied extra -set lines / raw args (newline separated).
    local extra_sets="" extra_args=""
    extra_sets="$(dbh_env DOSBOX_EXTRA_SETS DOSBOX_EXTRA_SETS "")"
    if [[ -n "$extra_sets" ]]; then
        local line
        while IFS= read -r line; do
            [[ -n "$line" ]] && sets+=(-set "$line")
        done <<< "$extra_sets"
    fi
    extra_args="$(dbh_env DOSBOX_EXTRA_ARGS DOSBOX_EXTRA_ARGS "")"

    local -a extra_argv=()
    if [[ -n "$extra_args" ]]; then
        local arg_line
        while IFS= read -r arg_line; do
            [[ -n "$arg_line" ]] && extra_argv+=("$arg_line")
        done <<< "$extra_args"
    fi

    DBH_LAUNCH_START_NS="$(_dbh_perf_now_ns)"
    DBH_LAUNCH_END_NS=0
    "${setsid_cmd[@]}" bash -c '
        echo $$ > "$1"
        status_file="$2"
        shift 2
        "$@"
        status=$?
        printf "%s\n" "$status" > "$status_file"
        exit "$status"
    ' dbh-dosbox-wrapper "$pidfile" "$statusfile" \
        "${DBH_DOSBOX_COMMAND[@]}" \
        "${sets[@]}" \
        "${extra_argv[@]}" "$@" > "$log" 2>&1 &
    launcher_pid=$!

    for ((attempt = 0; attempt < 100; ++attempt)); do
        [[ -s "$pidfile" ]] && break
        kill -0 "$launcher_pid" 2>/dev/null || break
        sleep 0.05
    done
    if [[ ! -s "$pidfile" ]]; then
        wait "$launcher_pid" 2>/dev/null || true
        echo "dbh: DOSBox-X wrapper did not start (see $log)" >&2
        return 1
    fi
    read -r DBH_DOSBOX_PID < "$pidfile"
    DBH_DOSBOX_PGID="$DBH_DOSBOX_PID"
    DBH_DOSBOX_SID="$(dbh_stat_field "$DBH_DOSBOX_PID" 4 2>/dev/null \
                      || echo "$DBH_DOSBOX_PID")"
    DBH_DOSBOX_PIDFILE="$pidfile"
    DBH_DOSBOX_STATUSFILE="$statusfile"
    DBH_DOSBOX_REGISTRY="$registry"
    F9X_DOSBOX_PID="$DBH_DOSBOX_PID"
    F9X_DOSBOX_PGID="$DBH_DOSBOX_PGID"
    F9X_DOSBOX_SID="$DBH_DOSBOX_SID"
    F9X_DOSBOX_PIDFILE="$pidfile"
    F9X_DOSBOX_STATUSFILE="$statusfile"
    F9X_DOSBOX_REGISTRY="$registry"
    F9X_DOSBOX_CAPTURE_DIR="$DBH_DOSBOX_CAPTURE_DIR"

    # Write-then-rename so a concurrent guard/reap never sees a
    # half-written registry.
    {
        echo "run_id=$DBH_RUN_ID"
        echo "label=${DBH_RUN_LABEL:-$(dbh_env RUN_LABEL DOSBOX_LABEL "")}"
        echo "stage=${DBH_STAGE_ROOT:-}"
        echo "harness_fp=${DBH_HARNESS_FP:-}"
        if [[ "$DBH_PP_LOADED" -eq 1 ]]; then
            echo "papers_please=loaded:$DBH_PP_SOURCE"
        else
            echo "papers_please=embedded-fallback"
        fi
        echo "owner_pid=$$"
        echo "owner_start=$owner_start"
        echo "pid=$DBH_DOSBOX_PID"
        echo "pgid=$DBH_DOSBOX_PGID"
        echo "sid=$DBH_DOSBOX_SID"
        echo "pidfile=$pidfile"
        echo "statusfile=$statusfile"
        echo "log=$log"
    } > "$registry.tmp.$$"
    mv -f "$registry.tmp.$$" "$registry"

    # Reap the short-lived setsid parent without disturbing the session leader.
    wait "$launcher_pid" 2>/dev/null || true
    return 0
}

dbh_alive() {
    dbh_session_alive "$DBH_DOSBOX_SID"
}

# Exit status recorded by the wrapper; 0 when nothing was recorded
# (e.g. the session was killed by cleanup before writing it).
dbh_exit_status() {
    local status=""
    if [[ -n "$DBH_DOSBOX_STATUSFILE" && -s "$DBH_DOSBOX_STATUSFILE" ]]; then
        read -r status < "$DBH_DOSBOX_STATUSFILE" || true
    fi
    if [[ "$status" =~ ^[0-9]+$ ]]; then
        printf '%s\n' "$status"
    else
        printf '0\n'
    fi
}

# --------------------------------------------------------------------------
# Run wall time
# --------------------------------------------------------------------------
# Wall time only, by decision (2027-01-01): DOSBox-X exposes no host
# CPU/memory accounting, and its internal counters measure emulated
# time/title-bar FPS — neither is a batch-usable run-cost metric.
# The number suite optimization needs is host wall time, stamped at
# launch and at first observed finish (exit / evidence / timeout),
# recorded additively in summary.txt as wall_seconds.

_dbh_perf_now_ns() {
    date +%s%N
}

# Stamp the run end once (first observed exit / evidence / timeout).
_dbh_perf_finish() {
    if [[ -z "${DBH_LAUNCH_END_NS:-0}" || "${DBH_LAUNCH_END_NS:-0}" == "0" ]]; then
        DBH_LAUNCH_END_NS="$(_dbh_perf_now_ns)"
    fi
}

# Append one timing record ("kind name seconds") for suite/case/phase
# wall-time work (generalized from CFlat's gate instrumentation).
# START_NS is a `date +%s%N` stamp taken before the work; duration is
# written with millisecond precision.  Names/kinds have whitespace
# collapsed to '_' so the file stays three-field parseable
# (sort -k3,3nr).  Default file: $DBH_TEST_TIMINGS when set (a gate
# may point every suite/worker at one shared timings file), else
# $DBH_LOG_DIR/timings.txt in the current run/worker log dir; with
# neither available this is a no-op.  Never fails the caller.
# Usage:
#   _t0=$(date +%s%N); ...work...; dbh_timing_note suite my-suite "$_t0"
dbh_timing_note() {
    local kind="${1:-}" name="${2:-}" start="${3:-}" file="${4:-}"
    [[ -n "$kind" && -n "$name" && "$start" =~ ^[0-9]+$ ]] || return 0
    if [[ -z "$file" ]]; then
        file="${DBH_TEST_TIMINGS:-}"
        if [[ -z "$file" && -n "${DBH_LOG_DIR:-}" ]]; then
            file="$DBH_LOG_DIR/timings.txt"
        fi
    fi
    [[ -n "$file" ]] || return 0
    local clean_kind="" clean_name="" now="" diff=0
    clean_kind="$(printf '%s' "$kind" | tr -s ' \t' '_')"
    clean_name="$(printf '%s' "$name" | tr -s ' \t' '_')"
    now="$(_dbh_perf_now_ns)"
    diff=$(( now - start ))
    (( diff < 0 )) && diff=0
    mkdir -p "$(dirname "$file")" 2>/dev/null || true
    printf '%s %s %d.%03d\n' "$clean_kind" "$clean_name" \
        $(( diff / 1000000000 )) $(( (diff % 1000000000) / 1000000 )) \
        >> "$file" 2>/dev/null || true
    return 0
}

# Poll until every marker appears in $1 (the guest trace/log file),
# the session dies, or the timeout passes.  This is the loop Free9x's
# batch/smoke/debug runners each hand-rolled (evidence-complete early
# stop: a guest that finished but left a hung-but-done host session
# should not burn the caller's whole timeout).
#   rc 0: all markers present     rc 1: timeout     rc 2: session ended
# Usage: dbh_wait_for_evidence TRACEFILE TIMEOUT_SECS MARKER...
dbh_wait_for_evidence() {
    local trace="$1"
    local timeout="$2"
    shift 2
    # timeout=0 means no deadline (may wait until the session ends).
    local deadline=0
    (( timeout > 0 )) && deadline=$((SECONDS + timeout))
    local marker all_ready
    while dbh_alive; do
        all_ready=1
        for marker in "$@"; do
            if ! grep -aqF -- "$marker" "$trace" 2>/dev/null; then
                all_ready=0
                break
            fi
        done
        if (( all_ready )); then
            _dbh_perf_finish
            return 0
        fi
        if (( deadline > 0 && SECONDS >= deadline )); then
            _dbh_perf_finish
            return 1
        fi
        sleep 0.25
    done
    _dbh_perf_finish
    # Session ended on its own: still honour evidence already written.
    for marker in "$@"; do
        grep -aqF -- "$marker" "$trace" 2>/dev/null || return 2
    done
    return 0
}

# Plain wait with timeout (no evidence): rc 0 = session ended,
# rc 1 = still alive at the deadline.
dbh_wait_timeout() {
    local timeout="$1"
    # timeout=0 means no deadline: wait until the session ends
    # (matches GNU timeout(1) convention; CFlat's profiler uses it).
    local deadline=0
    (( timeout > 0 )) && deadline=$((SECONDS + timeout))
    while dbh_alive; do
        if (( deadline > 0 && SECONDS >= deadline )); then
            _dbh_perf_finish
            return 1
        fi
        sleep 0.25
    done
    _dbh_perf_finish
    return 0
}

# Status -> words, for runner summaries (Free9x debug-app's mapping).
dbh_outcome_label() {
    case "$1" in
        0) printf 'clean exit\n' ;;
        124) printf 'hung/stalled (harness timeout)\n' ;;
        134) printf 'crash (SIGABRT / DOSBox triple fault)\n' ;;
        *) printf 'abnormal exit\n' ;;
    esac
}

# --- automatic concurrency sizing --------------------------------------------
# DOSBox-X at cycles=max is CPU-bound (one busy core per instance), so
# jobs are sized by usable CPUs -- adjusted for current load -- and
# capped by memory: MemAvailable / per-instance cost (guest memsize
# plus emulator overhead; measured ~176 MiB RSS at the 64 MiB default,
# so 192 MiB of headroom is a deliberately conservative allowance).
# Pure arithmetic core (testable): args are
#   CPUS AVAIL_MB PER_INSTANCE_MB LOAD MAX_JOBS RESERVE_CPUS
dbh_jobs_for_resources() {
    local cpus="$1" avail_mb="$2" per_mb="$3" load="$4" max_jobs="$5" reserve="$6"
    (( per_mb >= 1 )) || per_mb=1
    (( max_jobs >= 1 )) || max_jobs=1
    local load_centi=0 load_int load_frac
    load_int="${load%%.*}"
    if [[ "$load" == *.* ]]; then
        load_frac="${load#*.}"
    else
        load_frac="0"
    fi
    load_frac="${load_frac}00"
    load_centi=$(( ${load_int:-0} * 100 + ${load_frac:0:2} ))
    local cpu_usable=$(( cpus - reserve ))
    (( cpu_usable < 1 )) && cpu_usable=1
    local load_usable=$(( (cpus * 100 - load_centi) / 100 ))
    (( load_usable < 1 )) && load_usable=1
    (( cpu_usable > load_usable )) && cpu_usable="$load_usable"
    local mem_jobs=$(( avail_mb / per_mb ))
    (( mem_jobs < 1 )) && mem_jobs=1
    local jobs="$cpu_usable"
    (( jobs > mem_jobs )) && jobs="$mem_jobs"
    (( jobs > max_jobs )) && jobs="$max_jobs"
    (( jobs < 1 )) && jobs=1
    printf '%s\n' "$jobs"
}

# Recommended --jobs for this host.  Prints the number and sets
# DBH_JOBS_RESOLVED / DBH_JOBS_CPUS / DBH_JOBS_LOAD /
# DBH_JOBS_AVAIL_MB / DBH_JOBS_PER_INSTANCE_MB for callers that
# want to log the reasoning.  Optional arg: guest memsize MiB
# (default $DBH_DOSBOX_MEMSIZE, itself defaulting to 64).
# Overrides: DBH_JOBS_MAX (8), DBH_JOBS_RESERVE_CPUS (1),
# DBH_JOB_MEM_MB (explicit per-instance estimate),
# DBH_JOB_MEM_OVERHEAD_MB (192).
dbh_auto_jobs() {
    local guest_mb="${1:-$(dbh_env DOSBOX_MEMSIZE DOSBOX_MEMSIZE 64)}"
    [[ "$guest_mb" =~ ^[0-9]+$ ]] || guest_mb=64
    local cpus=""
    cpus="$(nproc 2>/dev/null || getconf _NPROCESSORS_ONLN 2>/dev/null || echo 2)"
    [[ "$cpus" =~ ^[0-9]+$ ]] || cpus=2
    local avail_mb=4096
    if [[ -r /proc/meminfo ]]; then
        avail_mb="$(awk '/^MemAvailable:/ {print int($2/1024)}' /proc/meminfo)"
        [[ "$avail_mb" =~ ^[0-9]+$ ]] || avail_mb=4096
    fi
    local load="0"
    [[ -r /proc/loadavg ]] && load="$(awk '{print $1}' /proc/loadavg)"
    local per_mb="${DBH_JOB_MEM_MB:-}"
    if [[ -z "$per_mb" ]]; then
        local overhead="${DBH_JOB_MEM_OVERHEAD_MB:-192}"
        [[ "$overhead" =~ ^[0-9]+$ ]] || overhead=192
        per_mb=$(( guest_mb + overhead ))
    fi
    DBH_JOBS_CPUS="$cpus"
    DBH_JOBS_LOAD="$load"
    DBH_JOBS_AVAIL_MB="$avail_mb"
    DBH_JOBS_PER_INSTANCE_MB="$per_mb"
    DBH_JOBS_RESOLVED="$(dbh_jobs_for_resources "$cpus" "$avail_mb" "$per_mb" \
        "$load" "${DBH_JOBS_MAX:-8}" "${DBH_JOBS_RESERVE_CPUS:-1}")"
    printf '%s\n' "$DBH_JOBS_RESOLVED"
}

# Write <log-dir>/summary.txt for this run (folded in from CFlat's
# test-dosbox.sh per-run summary): a small key=value record kept
# with the preserved logs after the stage is gone, so a failure can
# be triaged from the log dir alone.  Fields mirror the registry
# plus the outcome.  Written atomically (temp + rename); call
# BEFORE dbh_cleanup clears the launch globals.  A non-numeric
# status (e.g. "interrupted" from a signal trap) is recorded with
# outcome=interrupted.
# Usage: dbh_write_run_summary TIMEOUT_SECS STATUS [key=value...]
# Extra key=value arguments are appended verbatim (e.g. caller-
# specific name=/args=/memsize= fields, as in CFlat's summary).
dbh_write_run_summary() {
    local timeout="${1:-}"
    local status="${2:-}"
    shift 2 2>/dev/null || true
    [[ -n "${DBH_LOG_DIR:-}" ]] || return 1
    mkdir -p "$DBH_LOG_DIR"
    local outcome="interrupted"
    case "$status" in
        0|124|134) outcome="$(dbh_outcome_label "$status")" ;;
        ''|*[!0-9]*) outcome="interrupted" ;;
        *) outcome="$(dbh_outcome_label "$status")" ;;
    esac
    local owner_start=""
    owner_start="$(dbh_stat_field $$ 20 2>/dev/null || echo 0)"
    local finished=""
    finished="$(date '+%Y-%m-%dT%H:%M:%S%z' 2>/dev/null || echo unknown)"
    # Wall time (only when dbh_launch stamped this shell): launch
    # stamp to first observed finish, else to summary-write time.
    local wall_ns=0
    if [[ -n "${DBH_LAUNCH_START_NS:-}" ]]; then
        local end_ns="${DBH_LAUNCH_END_NS:-0}"
        [[ "$end_ns" =~ ^[0-9]+$ && "$end_ns" != "0" ]] || end_ns="$(_dbh_perf_now_ns)"
        wall_ns=$(( end_ns - DBH_LAUNCH_START_NS ))
        (( wall_ns < 0 )) && wall_ns=0
    fi
    {
        echo "run_id=${DBH_RUN_ID:-}"
        echo "label=${DBH_RUN_LABEL:-}"
        echo "harness_fp=${DBH_HARNESS_FP:-$(dbh_harness_fingerprint 2>/dev/null || true)}"
        if [[ "$DBH_PP_LOADED" -eq 1 ]]; then
            echo "papers_please=loaded:$DBH_PP_SOURCE"
        else
            echo "papers_please=embedded-fallback"
        fi
        echo "stage=${DBH_STAGE_ROOT:-}"
        echo "log=${DBH_DOSBOX_LOG:-}"
        echo "log_dir=$DBH_LOG_DIR"
        echo "trace=${DBH_TRACE_NAME:-}"
        echo "batch=${DBH_BATCH_NAME:-}"
        echo "timeout=$timeout"
        echo "exit_status=$status"
        echo "outcome=$outcome"
        echo "finished=$finished"
        echo "sid=${DBH_DOSBOX_SID:-}"
        echo "pid=${DBH_DOSBOX_PID:-}"
        if [[ -n "${DBH_LAUNCH_START_NS:-}" ]]; then
            printf 'wall_seconds=%d.%03d\n' $(( wall_ns / 1000000000 )) $(( (wall_ns % 1000000000) / 1000000 ))
        fi
        echo "owner_pid=$$"
        echo "owner_start=$owner_start"
        local extra
        for extra in "$@"; do
            echo "$extra"
        done
    } > "$DBH_LOG_DIR/summary.txt.tmp.$$" || return 1
    mv -f "$DBH_LOG_DIR/summary.txt.tmp.$$" "$DBH_LOG_DIR/summary.txt"
}

# --------------------------------------------------------------------------
# Legacy F9X_* aliases (migration bridge; see docs/MIGRATION.md).
# Old scripts sourcing this library keep working unchanged.
# --------------------------------------------------------------------------

f9x_dosbox_stat_field() { dbh_stat_field "$@"; }
f9x_dosbox_detect_soundfont() { dbh_detect_soundfont "$@"; }
f9x_dosbox_session_pgids() { dbh_session_pgids "$@"; }
f9x_dosbox_session_alive() { dbh_session_alive "$@"; }
f9x_dosbox_kill_session() { dbh_kill_session "$@"; }
f9x_dosbox_cleanup() { dbh_cleanup "$@"; }
f9x_dosbox_install_traps() { dbh_install_traps "$@"; }
f9x_dosbox_owner_alive() { dbh_owner_alive "$@"; }
f9x_dosbox_reap_orphans() { dbh_reap_orphans "$@"; }
f9x_dosbox_guard_concurrent() { dbh_guard_concurrent "$@"; }
f9x_dosbox_is_patched() { dbh_dosbox_is_patched_for_nested_exec "$@"; }
f9x_dosbox_command_init() { dbh_dosbox_command_init "$@"; }
f9x_dosbox_launch() { dbh_launch "$@"; }
f9x_dosbox_alive() { dbh_alive "$@"; }
f9x_dosbox_exit_status() { dbh_exit_status "$@"; }
