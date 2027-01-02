#!/usr/bin/env bash
# Run DOSBox-X fixtures concurrently, each in its own stage clone.
#
# Generalized successor of the parallel half of Free9x's
# tools/run-regression.sh.  The shape is preserved exactly:
#
#   guard  ->  locked prepare ONCE  ->  clone template per worker  ->  run at
#   most N workers at once  ->  report PASS/FAIL per worker, then dump
#   every worker log.  The prepare lock (.dbh-prepare.lock) serializes
#   harness prepare invocations only; workers run unlocked.
#
# Nothing is built or staged underneath a live mount: workers never
# touch the shared template, and the concurrency opt-out
# (DBH_ALLOW_CONCURRENT=1) is set only inside workers on their private
# clones.  --jobs auto sizes concurrency from host CPUs/load/memory
# (dbh_auto_jobs in the lib; DOSBox-X is CPU-bound at cycles=max).
# With jobs=1 the same machinery runs sequentially (unlike
# Free9x's historical jobs=1 path, which shared one bootroot -- a
# consumer that needs that keeps its own sequential runner).
#
# Layout, all under one run-id (logs are ALWAYS kept; stages are
# deleted per worker unless --keep-work):
#   <work-root>/<run-id>/
#     prepare.log
#     <label>/test.log  clone.log  debug-app.log  tmp/  logs/  stage/
#
# Worker contract (environment provided for every worker):
#   DBH_RUN_ID=<batch run-id>  DBH_WORKER_LABEL=<label>
#   DBH_WORKER_DIR=<worker dir>  DBH_LOG_DIR=<worker>/logs
#   TMPDIR=<worker>/tmp
#   F9X_* mirrors of the DBH_STAGE_ROOT/DBH_LOG_DIR/allow-concurrent/
#   skip-build names, for runners written against Free9x's library.
# With --stage-template also:
#   DBH_STAGE_ROOT=<worker>/stage (a private clone; safe to mutate)
#   DBH_ALLOW_CONCURRENT=1  DBH_SKIP_PREPARE=1 (+ F9X_ mirrors)
set -uo pipefail

HARNESS_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=lib/dosbox-harness.sh
source "$HARNESS_ROOT/lib/dosbox-harness.sh"

usage() {
    cat <<'EOF'
Usage: tools/run-parallel.sh [options] [--] <worker-script>...
       tools/run-parallel.sh [options] --worker LABEL=SCRIPT ...

  --jobs N|auto         max concurrent workers (default: auto,
                        sized from host CPUs/load/memory via
                        dbh_auto_jobs, guest memsize from
                        DBH_DOSBOX_MEMSIZE; DBH_JOBS overrides)
  --prepare CMD         run CMD once (bash -c) before workers, e.g.
                        --prepare './tools/build.sh && ./tools/stage.sh'
  --prepare-script FILE run FILE once instead of --prepare
  --stage-template DIR  clone this prepared stage per worker
  --work-root DIR       parent of the run-id work dir
                        (default: <project>/build/regression-work)
  --run-id ID           preset batch run-id (default: minted)
  --keep-work           keep per-worker stage clones (logs are kept
                        either way)
  --no-dump-logs        do not cat every worker log at the end
  --worker LABEL=SCRIPT add a worker with an explicit label
  -h, --help            show this help
EOF
}

JOBS="${DBH_JOBS:-auto}"
PREPARE_CMD=""
PREPARE_SCRIPT=""
STAGE_TEMPLATE=""
WORK_ROOT_ARG=""
KEEP_WORK=0
DUMP_LOGS=1
WORKER_SPECS=()

while (( $# > 0 )); do
    case "$1" in
        --jobs) [[ $# -ge 2 ]] || { echo "--jobs needs a value" >&2; exit 2; }; JOBS="$2"; shift 2 ;;
        --prepare) [[ $# -ge 2 ]] || { echo "--prepare needs a value" >&2; exit 2; }; PREPARE_CMD="$2"; shift 2 ;;
        --prepare-script) [[ $# -ge 2 ]] || { echo "--prepare-script needs a value" >&2; exit 2; }; PREPARE_SCRIPT="$2"; shift 2 ;;
        --stage-template) [[ $# -ge 2 ]] || { echo "--stage-template needs a value" >&2; exit 2; }; STAGE_TEMPLATE="$2"; shift 2 ;;
        --work-root) [[ $# -ge 2 ]] || { echo "--work-root needs a value" >&2; exit 2; }; WORK_ROOT_ARG="$2"; shift 2 ;;
        --run-id) [[ $# -ge 2 ]] || { echo "--run-id needs a value" >&2; exit 2; }; DBH_RUN_ID="$2"; shift 2 ;;
        --keep-work) KEEP_WORK=1; shift ;;
        --no-dump-logs) DUMP_LOGS=0; shift ;;
        --worker) [[ $# -ge 2 ]] || { echo "--worker needs a value" >&2; exit 2; }; WORKER_SPECS+=("$2"); shift 2 ;;
        -h|--help) usage; exit 0 ;;
        --) shift; while (( $# > 0 )); do WORKER_SPECS+=("$1"); shift; done ;;
        -*) echo "unknown option: $1" >&2; usage >&2; exit 2 ;;
        *) WORKER_SPECS+=("$1"); shift ;;
    esac
done

if [[ "$JOBS" == "auto" ]]; then
    dbh_auto_jobs >/dev/null
    echo "run-parallel: jobs=auto -> $DBH_JOBS_RESOLVED (cpus=$DBH_JOBS_CPUS load=$DBH_JOBS_LOAD avail=${DBH_JOBS_AVAIL_MB}MB per-instance=${DBH_JOBS_PER_INSTANCE_MB}MB cap=${DBH_JOBS_MAX:-8})"
    JOBS="$DBH_JOBS_RESOLVED"
fi
[[ "$JOBS" =~ ^[0-9]+$ ]] && (( JOBS >= 1 )) || { echo "run-parallel: --jobs must be a positive integer or 'auto' (got '$JOBS')" >&2; exit 2; }
(( ${#WORKER_SPECS[@]} > 0 )) || { echo "usage: $0 <worker-script>..." >&2; exit 2; }
if [[ -n "$PREPARE_CMD" && -n "$PREPARE_SCRIPT" ]]; then
    echo "run-parallel: set only one of --prepare / --prepare-script" >&2; exit 2
fi

# Resolve workers to (label, absolute script).  Labels must be unique:
# they key the per-worker log/stage dirs under the run-id.
declare -A worker_script=()
WORKER_LABELS=()
add_worker() {
    local label="$1"
    local script="$2"
    label="$(printf '%s' "$label" | tr -cs 'A-Za-z0-9._-' '-' | sed -e 's/^-*//' -e 's/-*$//' -e 's/--*/-/g')"
    [[ -n "$label" ]] || { echo "run-parallel: empty worker label" >&2; exit 2; }
    if [[ -n "${worker_script[$label]:-}" ]]; then
        echo "run-parallel: duplicate worker label '$label'" >&2; exit 2
    fi
    if [[ ! -f "$script" ]]; then
        echo "run-parallel: worker script not found: $script" >&2; exit 2
    fi
    if [[ ! -x "$script" ]]; then
        echo "run-parallel: worker script not executable: $script" >&2; exit 2
    fi
    worker_script["$label"]="$(cd "$(dirname "$script")" && pwd)/$(basename "$script")"
    WORKER_LABELS+=("$label")
}
for spec in "${WORKER_SPECS[@]}"; do
    if [[ "$spec" == *=* && -f "${spec#*=}" ]]; then
        add_worker "${spec%%=*}" "${spec#*=}"
    elif [[ "$spec" == *=* && "${spec%%=*}" != "."* && ! -f "$spec" ]]; then
        # LABEL=path form where the path check above already failed is
        # reported by add_worker with the full path.
        add_worker "${spec%%=*}" "${spec#*=}"
    else
        add_worker "$(basename "$spec" .sh | sed 's/^run-//; s/-test$//')" "$spec"
    fi
done

# Batch run-id + work root.
[[ -n "${DBH_RUN_ID:-}" ]] || DBH_RUN_ID="$(dbh_new_run_id parallel)"
WORK_BASE="${WORK_ROOT_ARG:-${DBH_WORK_ROOT:-$DBH_WORK_BASE}}"
WORK_ROOT="$WORK_BASE/$DBH_RUN_ID"
mkdir -p "$WORK_ROOT" || exit 1
echo "run-parallel: jobs=$JOBS workers=${#WORKER_LABELS[@]} work=$WORK_ROOT"

# Prepare critical section.  The harness prepare lock serializes this
# batch's prepare against other harness prepare invocations (and any
# consumer script using dbh_with_prepare_lock).  It is intentionally a
# different lock file from consumer build locks (e.g. Free9x's
# build/.build.lock), so consumer locks taken inside --prepare compose
# as nested sections instead of self-deadlocking.  The lock is released
# before workers launch; workers and clones never inherit it.
prepare_guard_and_run() {
    # An unrelated live session on the template stage aborts before the
    # prepare phase: prepare may restage the shared template, which a
    # live mount must never see.  (Sessions on distinct stages are
    # parallel-safe under the per-stage guard; with no template the
    # guard stays conservative.)
    if [[ -n "$PREPARE_CMD" || -n "$PREPARE_SCRIPT" || -n "$STAGE_TEMPLATE" ]]; then
        if ! (exec 8>&-; unset DBH_ALLOW_CONCURRENT DBH_DOSBOX_ALLOW_CONCURRENT F9X_DOSBOX_ALLOW_CONCURRENT
              dbh_guard_concurrent "${STAGE_TEMPLATE:-}"); then
            echo "run-parallel: another DOSBox-X session is active; refusing to prepare a parallel run" >&2
            return 1
        fi
    fi

    # Prepare once.
    if [[ -n "$PREPARE_CMD" || -n "$PREPARE_SCRIPT" ]]; then
        prepare_log="$WORK_ROOT/prepare.log"
        # stderr, not stdout: stdout is the locked-phase result channel
        # (canonical template path, last line) captured by the parent.
        echo "run-parallel: preparing shared stage (log: $prepare_log)" >&2
        prepare_rc=0
        if [[ -n "$PREPARE_SCRIPT" ]]; then
            "$PREPARE_SCRIPT" >"$prepare_log" 2>&1 || prepare_rc=$?
        else
            bash -c "$PREPARE_CMD" >"$prepare_log" 2>&1 || prepare_rc=$?
        fi
        if (( prepare_rc != 0 )); then
            echo "run-parallel: prepare phase failed (rc=$prepare_rc); see $prepare_log" >&2
            tail -30 "$prepare_log" >&2
            return 1
        fi
    fi

    if [[ -n "$STAGE_TEMPLATE" ]]; then
        [[ -d "$STAGE_TEMPLATE" ]] || { echo "run-parallel: stage template not found: $STAGE_TEMPLATE" >&2; return 1; }
        # Final stdout line is the canonical template path; the parent
        # shell captures it because the locked command runs in a
        # no-FD8 subshell (see dbh_with_prepare_lock).
        (cd "$STAGE_TEMPLATE" && pwd)
    fi
    return 0
}

# Canonicalize a pre-existing template before locking (prepare may
# create it, in which case the locked phase returns its canonical path).
if [[ -n "$STAGE_TEMPLATE" && -d "$STAGE_TEMPLATE" ]]; then
    STAGE_TEMPLATE="$(cd "$STAGE_TEMPLATE" && pwd)"
fi
prepare_rc=0
prepared_template="$(dbh_with_prepare_lock prepare_guard_and_run)" || prepare_rc=$?
if (( prepare_rc != 0 )); then
    exit 1
fi
if [[ -n "$prepared_template" ]]; then
    STAGE_TEMPLATE="$prepared_template"
fi

declare -A pids=() statuses=() logs=() stages=() start_times=() start_ns=() durations_ns=()
interrupted=0

cleanup_stage() {
    local label="$1"
    local stage="${stages[$label]:-}"
    if [[ "$KEEP_WORK" -ne 1 && -n "$stage" && -d "$stage" ]]; then
        # Only ever delete clones we made under this batch's work root.
        case "$stage" in
            "$WORK_ROOT"/*) rm -rf -- "$stage" ;;
            *) echo "run-parallel: refusing to delete stage outside work root: $stage" >&2 ;;
        esac
    fi
}

terminate_workers() {
    local label
    for label in "${!pids[@]}"; do
        # Workers own their emulator sessions and clean them up from
        # their own traps; we only TERM the worker scripts we started.
        kill -TERM "${pids[$label]}" 2>/dev/null || true
    done
}
on_signal() {
    interrupted=1
    terminate_workers
}
trap on_signal INT TERM HUP

start_worker() {
    local label="$1"
    local worker="$WORK_ROOT/$label"
    local stage="$worker/stage"
    local tmpdir="$worker/tmp"
    local log="$worker/test.log"
    local clone_log="$worker/clone.log"
    mkdir -p "$worker" "$tmpdir" "$worker/logs"
    logs["$label"]="$log"
    stages["$label"]=""
    start_times["$label"]=$SECONDS
    start_ns["$label"]="$(date +%s%N)"
    (
        worker_env=(
            DBH_RUN_ID="$DBH_RUN_ID"
            DBH_WORKER_LABEL="$label"
            DBH_WORKER_DIR="$worker"
            DBH_LOG_DIR="$worker/logs"
            F9X_LOG_DIR="$worker/logs"
            TMPDIR="$tmpdir"
            DBH_TMPDIR="$tmpdir"
        )
        # A gate-level shared timings file flows to workers as-is;
        # otherwise dbh_timing_note defaults to each worker's
        # logs/timings.txt, aggregated below.
        [[ -n "${DBH_TEST_TIMINGS:-}" ]] && worker_env+=("DBH_TEST_TIMINGS=$DBH_TEST_TIMINGS")
        if [[ -n "$STAGE_TEMPLATE" ]]; then
            if ! dbh_stage_clone "$STAGE_TEMPLATE" "$stage" "$clone_log"; then
                echo "run-parallel: failed to clone stage template for $label" >&2
                cat "$clone_log" >&2 2>/dev/null || true
                exit 1
            fi
            worker_env+=(
                DBH_STAGE_ROOT="$stage"
                F9X_STAGE_ROOT="$stage"
                DBH_ALLOW_CONCURRENT=1
                DBH_DOSBOX_ALLOW_CONCURRENT=1
                F9X_DOSBOX_ALLOW_CONCURRENT=1
                DBH_SKIP_PREPARE=1
                DBH_SKIP_BUILD=1
                F9X_SKIP_BUILD=1
            )
        fi
        exec env -u DBH_MCP_PORT -u F9X_MCP_PORT "${worker_env[@]}" "${worker_script[$label]}"
    ) >"$log" 2>&1 &
    pids["$label"]=$!
    [[ -n "$STAGE_TEMPLATE" ]] && stages["$label"]="$stage"
}

worker_finished() {
    local pid="$1"
    local state
    state="$(ps -o stat= -p "$pid" 2>/dev/null | tr -d ' ')"
    [[ -z "$state" || "$state" == Z* ]]
}

fmt_secs() { # ns -> seconds with millisecond precision
    printf '%d.%03d' $(( $1 / 1000000000 )) $(( ($1 % 1000000000) / 1000000 ))
}

batch_start_ns="$(date +%s%N)"
index=0
while (( index < ${#WORKER_LABELS[@]} || ${#pids[@]} > 0 )); do
    while (( ! interrupted && index < ${#WORKER_LABELS[@]} && ${#pids[@]} < JOBS )); do
        start_worker "${WORKER_LABELS[$index]}"
        index=$((index + 1))
    done
    (( ${#pids[@]} == 0 )) && break
    finished_any=0
    finished_labels=()
    for label in "${!pids[@]}"; do
        if worker_finished "${pids[$label]}"; then
            finished_labels+=("$label")
        fi
    done
    for label in "${finished_labels[@]}"; do
        pid="${pids[$label]}"
        wait "$pid"
        statuses["$label"]=$?
        unset 'pids[$label]'
        cleanup_stage "$label"
        finished_any=1
        now_ns="$(date +%s%N)"
        durations_ns["$label"]=$(( now_ns - ${start_ns[$label]:-now_ns} ))
        duration=$((SECONDS - ${start_times[$label]:-SECONDS}))
        if (( statuses[$label] == 0 )); then
            echo "run-parallel: PASS $label (${duration}s)"
        else
            echo "run-parallel: FAIL $label (rc=${statuses[$label]}, ${duration}s, log=${logs[$label]})"
        fi
    done
    (( finished_any )) || sleep 0.2
done

trap - INT TERM HUP

# Suite-level performance aggregate (machine-readable perf.txt beside
# the per-worker logs; the PASS/FAIL lines above keep integer seconds).
batch_end_ns="$(date +%s%N)"
slowest_label=""
slowest_ns=0
total_ns=0
for label in "${WORKER_LABELS[@]}"; do
    d_ns="${durations_ns[$label]:-0}"
    total_ns=$(( total_ns + d_ns ))
    if (( d_ns > slowest_ns )); then
        slowest_ns=$d_ns
        slowest_label="$label"
    fi
done
avg_ns=0
(( ${#WORKER_LABELS[@]} > 0 )) && avg_ns=$(( total_ns / ${#WORKER_LABELS[@]} ))
{
    printf 'batch_wall_seconds=%s\n' "$(fmt_secs $(( batch_end_ns - batch_start_ns )))"
    printf 'workers=%d\n' "${#WORKER_LABELS[@]}"
    printf 'jobs=%d\n' "$JOBS"
    for label in "${WORKER_LABELS[@]}"; do
        printf 'worker.%s.wall_seconds=%s\n' "$label" "$(fmt_secs "${durations_ns[$label]:-0}")"
        printf 'worker.%s.status=%s\n' "$label" "${statuses[$label]:-1}"
    done
    printf 'slowest_worker=%s\n' "$slowest_label"
    printf 'slowest_wall_seconds=%s\n' "$(fmt_secs "$slowest_ns")"
    printf 'avg_worker_wall_seconds=%s\n' "$(fmt_secs "$avg_ns")"
} > "$WORK_ROOT/perf.txt" 2>/dev/null \
    || echo "run-parallel: warning: could not write $WORK_ROOT/perf.txt" >&2
echo "run-parallel: perf batch_wall=$(fmt_secs $(( batch_end_ns - batch_start_ns )))s slowest=${slowest_label:-none} -> $WORK_ROOT/perf.txt"

# Slowest individual cases from worker timing notes (dbh_timing_note):
# append the top 20 across all worker logs (+ a gate-shared timings
# file when DBH_TEST_TIMINGS points at one) to perf.txt.
timing_files=()
for f in "$WORK_ROOT"/*/logs/timings.txt; do
    [[ -f "$f" ]] && timing_files+=("$f")
done
if [[ -n "${DBH_TEST_TIMINGS:-}" && -f "$DBH_TEST_TIMINGS" ]]; then
    timing_files+=("$DBH_TEST_TIMINGS")
fi
if (( ${#timing_files[@]} > 0 )); then
    {
        echo "slowest_cases_begin"
        sort -k3,3nr "${timing_files[@]}" 2>/dev/null | head -20
        echo "slowest_cases_end"
    } >> "$WORK_ROOT/perf.txt" 2>/dev/null || true
    echo "run-parallel: slowest cases:"
    sort -k3,3nr "${timing_files[@]}" 2>/dev/null | head -5 \
        | while read -r tk tn ts; do echo "  $tk $tn ${ts}s"; done
fi

overall=0
(( interrupted )) && overall=1
for label in "${WORKER_LABELS[@]}"; do
    rc="${statuses[$label]:-1}"
    (( rc == 0 )) || overall=1
    if (( DUMP_LOGS )); then
        echo "===== $label (rc=$rc) ====="
        if [[ -n "${logs[$label]:-}" && -f "${logs[$label]}" ]]; then
            cat "${logs[$label]}"
        else
            echo "(no log captured)"
        fi
    fi
done

if (( overall == 0 )); then
    echo "run-parallel: all ${#WORKER_LABELS[@]} workers passed (jobs=$JOBS, work=$WORK_ROOT)"
else
    echo "run-parallel: FAILURES present (jobs=$JOBS, work=$WORK_ROOT)" >&2
fi
exit "$overall"
