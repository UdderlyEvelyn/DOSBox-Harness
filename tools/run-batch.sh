#!/usr/bin/env bash
# Run generated DOS batch lines under DOSBox-X, headless by default.
#
# Generalized successor of Free9x's tools/run-dosbox-batch.sh.  The
# harness owns process-session cleanup, run-id keying, the timeout /
# stop-marker wait and log preservation; the CALLER owns staging (the
# harness never builds a guest tree -- point --stage, or preset
# DBH_STAGE_ROOT/F9X_STAGE_ROOT, at a prepared stage, or at a per-worker
# clone made by tools/run-parallel.sh).
#
# Exit status: the emulator's recorded status, 0 on an evidence-complete
# stop (all --stop-markers seen), 124 on timeout.  2 on usage errors.
# Preserved on disk regardless of outcome, under the run's log dir:
# dosbox-x.log, the guest trace file, and (via dbh_preserve_logs
# defaults) well-known guest logs copied out of the stage.
set -uo pipefail

HARNESS_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=lib/dosbox-harness.sh
source "$HARNESS_ROOT/lib/dosbox-harness.sh"

LABEL="run-batch"
STAGE_ARG=""
TIMEOUT=20
COMMANDS=()
SETTINGS=()
STOP_MARKERS=()
MOUNTS=()
EXTRA_SETS=()

usage() {
    cat <<'EOF'
Usage: tools/run-batch.sh [options]

  --stage DIR          staged guest root to mount as drive C (or preset
                       DBH_STAGE_ROOT / F9X_STAGE_ROOT)
  --label NAME         run-id label (default: run-batch)
  --command LINE       DOS batch line to run (repeatable)
  --env SETTING        guest 'set SETTING' (repeatable, name=value...)
  --mount L=DIR        extra mount, e.g. --mount D=/path/to/disk
  --path DOSPATH       DOS PATH for the launched batch (e.g. C:\HX\BIN)
  --cd DOSDIR          DOS working directory before the batch
  --set SETTING        extra DOSBox-X '-set SETTING' (repeatable)
  --trace NAME         trace filename under C:\ (default: minted 8.3)
  --batch NAME         batch filename in the stage (default: minted 8.3)
  --log PATH           DOSBox-X log path (default: <log-dir>/dosbox-x.log)
  --run-id ID          preset run-id (default: minted)
  --timeout SECONDS    hard timeout (default 20)
  --stop-marker TEXT   stop once the trace contains TEXT (repeatable,
                       every marker must appear)
  --keep-stage         never delete the stage (even if harness-owned)
  -h, --help           show this help

Environment: DBH_PROJECT_ROOT, DBH_LOG_DIR/F9X_LOG_DIR,
DBH_STAGE_ROOT/F9X_STAGE_ROOT, DBH_KEEP_STAGE/F9X_KEEP_STAGE, plus all
launcher knobs documented in lib/dosbox-harness.sh (DBH_DOSBOX, ...).
EOF
}

PATH_ARG=""
CD_ARG=""
LOG_ARG=""
KEEP_STAGE_ARG=0

while (( $# > 0 )); do
    case "$1" in
        --stage) [[ $# -ge 2 ]] || { echo "--stage needs a value" >&2; exit 2; }; STAGE_ARG="$2"; shift 2 ;;
        --label) [[ $# -ge 2 ]] || { echo "--label needs a value" >&2; exit 2; }; LABEL="$2"; shift 2 ;;
        --command) [[ $# -ge 2 ]] || { echo "--command needs a value" >&2; exit 2; }; COMMANDS+=("$2"); shift 2 ;;
        --env) [[ $# -ge 2 ]] || { echo "--env needs a value" >&2; exit 2; }; SETTINGS+=("$2"); shift 2 ;;
        --mount) [[ $# -ge 2 ]] || { echo "--mount needs a value" >&2; exit 2; }; MOUNTS+=("$2"); shift 2 ;;
        --path) [[ $# -ge 2 ]] || { echo "--path needs a value" >&2; exit 2; }; PATH_ARG="$2"; shift 2 ;;
        --cd) [[ $# -ge 2 ]] || { echo "--cd needs a value" >&2; exit 2; }; CD_ARG="$2"; shift 2 ;;
        --set) [[ $# -ge 2 ]] || { echo "--set needs a value" >&2; exit 2; }; EXTRA_SETS+=("$2"); shift 2 ;;
        --trace) [[ $# -ge 2 ]] || { echo "--trace needs a value" >&2; exit 2; }; DBH_TRACE_NAME="$2"; shift 2 ;;
        --batch) [[ $# -ge 2 ]] || { echo "--batch needs a value" >&2; exit 2; }; DBH_BATCH_NAME="$2"; shift 2 ;;
        --log) [[ $# -ge 2 ]] || { echo "--log needs a value" >&2; exit 2; }; LOG_ARG="$2"; shift 2 ;;
        --run-id) [[ $# -ge 2 ]] || { echo "--run-id needs a value" >&2; exit 2; }; DBH_RUN_ID="$2"; shift 2 ;;
        --timeout) [[ $# -ge 2 ]] || { echo "--timeout needs a value" >&2; exit 2; }; TIMEOUT="$2"; shift 2 ;;
        --stop-marker) [[ $# -ge 2 ]] || { echo "--stop-marker needs a value" >&2; exit 2; }; STOP_MARKERS+=("$2"); shift 2 ;;
        --keep-stage) KEEP_STAGE_ARG=1; shift ;;
        -h|--help) usage; exit 0 ;;
        *) echo "unknown option: $1" >&2; usage >&2; exit 2 ;;
    esac
done

[[ -n "$STAGE_ARG" ]] && DBH_STAGE_ROOT="$STAGE_ARG"
[[ -n "${DBH_RUN_ID:-}" ]] || DBH_RUN_ID="$(dbh_new_run_id "$LABEL")"
export DBH_RUN_ID
(( KEEP_STAGE_ARG )) && export DBH_KEEP_STAGE=1

case "${DBH_TRACE_NAME:-}" in
    */*|*\\*) echo "--trace must be a plain filename" >&2; exit 2 ;;
esac
case "${DBH_BATCH_NAME:-}" in
    */*|*\\*) echo "--batch must be a plain filename" >&2; exit 2 ;;
esac
for m in "${MOUNTS[@]}"; do
    case "$m" in
        *=*) ;;
        *) echo "--mount must be LETTER=DIR (got '$m')" >&2; exit 2 ;;
    esac
done
[[ "$TIMEOUT" =~ ^[0-9]+$ ]] || { echo "--timeout must be a non-negative integer" >&2; exit 2; }

# One composed trap: preserve guest logs out of the stage FIRST (the
# stage may be deleted by cleanup), write the per-run summary while
# the launch globals are still set, then kill only this session.
cleanup_all() {
    dbh_preserve_logs
    if [[ -n "${DBH_DOSBOX_REGISTRY:-}" ]]; then
        dbh_write_run_summary "$TIMEOUT" "${DBH_RUN_STATUS:-interrupted}" || true
    fi
    dbh_cleanup
    dbh_stage_cleanup
}
trap cleanup_all EXIT
trap 'cleanup_all; exit 130' INT
trap 'cleanup_all; exit 143' TERM
trap 'cleanup_all; exit 129' HUP

dbh_run_setup "$LABEL"
STAGE="$DBH_STAGE_ROOT"
if [[ ! -d "$STAGE" ]]; then
    echo "run-batch: stage not found: $STAGE" >&2
    echo "run-batch: prepare a stage first (your project's staging step)," >&2
    echo "run-batch: or run under run-parallel.sh which clones a template." >&2
    exit 1
fi

TRACE="$STAGE/$DBH_TRACE_NAME"
BATCH="$STAGE/$DBH_BATCH_NAME"
LOG="${LOG_ARG:-$DBH_LOG_DIR/dosbox-x.log}"
mkdir -p "$(dirname "$LOG")"

rm -f -- "$TRACE" "$BATCH"
{
    echo '@echo off'
    for setting in "${SETTINGS[@]}"; do
        echo "SET $setting"
    done
    echo "echo BATCH_START > C:\\$DBH_TRACE_NAME"
    for command in "${COMMANDS[@]}"; do
        echo "$command"
    done
    echo "echo DONE >> C:\\$DBH_TRACE_NAME"
} > "$BATCH"

dosbox_args=(-silent -noconfig -noautoexec -exit -nomenu -fastlaunch)
if (( ${#MOUNTS[@]} == 0 )); then
    dosbox_args+=(-c "mount c $STAGE")
    first_drive="c"
else
    first_drive=""
    for m in "${MOUNTS[@]}"; do
        letter="${m%%=*}"
        hostdir="${m#*=}"
        [[ -d "$hostdir" ]] || { echo "run-batch: mount source not found: $hostdir" >&2; exit 1; }
        dosbox_args+=(-c "mount $letter $hostdir")
        [[ -z "$first_drive" ]] && first_drive="$(printf '%s' "$letter" | tr 'A-Z' 'a-z')"
    done
    # The batch file lives in the stage; mount it too if C is not among
    # the caller's mounts.
    has_c=0
    for m in "${MOUNTS[@]}"; do
        case "${m%%=*}" in c|C) has_c=1 ;; esac
    done
    if (( ! has_c )); then
        dosbox_args=("${dosbox_args[@]}" -c "mount c $STAGE")
    fi
fi
dosbox_args+=(-c "$first_drive:")
[[ -n "$PATH_ARG" ]] && dosbox_args+=(-c "set PATH=$PATH_ARG")
[[ -n "$CD_ARG" ]] && dosbox_args+=(-c "cd $CD_ARG")
dosbox_args+=(-c "C:\\$DBH_BATCH_NAME")

if (( ${#EXTRA_SETS[@]} > 0 )); then
    DBH_DOSBOX_EXTRA_SETS="$(printf '%s\n' "${EXTRA_SETS[@]}")${DBH_DOSBOX_EXTRA_SETS:+$'\n'$DBH_DOSBOX_EXTRA_SETS}"
    export DBH_DOSBOX_EXTRA_SETS
fi
if ! dbh_launch "$LOG" "${dosbox_args[@]}"; then
    exit 1
fi

status=0
if (( ${#STOP_MARKERS[@]} > 0 )); then
    if dbh_wait_for_evidence "$TRACE" "$TIMEOUT" "${STOP_MARKERS[@]}"; then
        # Evidence complete: success even if the host session is still
        # up (a hung-but-done shell must not burn the timeout).
        if dbh_alive; then
            status=0
        else
            status="$(dbh_exit_status)"
        fi
    else
        rc=$?
        if (( rc == 2 )); then
            status="$(dbh_exit_status)"
        else
            status=124
        fi
    fi
else
    if dbh_wait_timeout "$TIMEOUT"; then
        status="$(dbh_exit_status)"
    else
        status=124
    fi
fi

# Preserve + summarize BEFORE cleanup deletes an owned stage.
DBH_RUN_STATUS="$status"
cleanup_all
trap - EXIT INT TERM HUP

echo "run_id=$DBH_RUN_ID"
echo "batch_status=$status"
echo "batch_log=$LOG"
echo "batch_trace=$DBH_LOG_DIR/$DBH_TRACE_NAME"
echo "batch_summary=$DBH_LOG_DIR/summary.txt"
echo "outcome: $(dbh_outcome_label "$status")"
echo "--- trace ---"
cat "$DBH_LOG_DIR/$DBH_TRACE_NAME" 2>/dev/null || cat "$TRACE" 2>/dev/null || echo NO_TRACE
echo "--- dosbox errors ---"
grep -E 'ERROR|MOUSE' "$LOG" 2>/dev/null | tail -40 || true
exit "$status"
