#!/usr/bin/env bash
# Parallel-runner tests with fake workers (no DOSBox-X required):
# prepare-once, per-worker stage clones (isolation + template purity),
# failure reporting, log preservation after stage deletion, duplicate
# label rejection, jobs=1 sequencing, and keep-work semantics.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
export DBH_PROJECT_ROOT="$TMP/proj"
mkdir -p "$TMP/proj" "$TMP/workers" "$TMP/template/sub"

fail=0
note() { echo "ok - $1"; }
bad() { echo "FAIL - $1" >&2; fail=1; }

echo template-data > "$TMP/template/sub/TEMPLATE.TXT"

cat > "$TMP/workers/ok-worker.sh" <<'EOF'
#!/usr/bin/env bash
set -uo pipefail
echo "worker $DBH_WORKER_LABEL stage=$DBH_STAGE_ROOT logdir=$DBH_LOG_DIR"
[[ -f "$DBH_STAGE_ROOT/sub/TEMPLATE.TXT" ]] || { echo "missing template file" >&2; exit 1; }
[[ -n "${DBH_ALLOW_CONCURRENT:-}" ]] || { echo "allow-concurrent not set in worker" >&2; exit 1; }
echo "mutated-by-$DBH_WORKER_LABEL" > "$DBH_STAGE_ROOT/sub/TEMPLATE.TXT"
echo "only-$DBH_WORKER_LABEL" > "$DBH_STAGE_ROOT/LOCAL.TXT"
sleep 1   # overlap window: siblings must be running concurrently
mkdir -p "$DBH_LOG_DIR"
cp "$DBH_STAGE_ROOT/LOCAL.TXT" "$DBH_LOG_DIR/LOCAL.TXT"
echo "ran-$DBH_WORKER_LABEL"
exit 0
EOF
cat > "$TMP/workers/fail-worker.sh" <<'EOF'
#!/usr/bin/env bash
echo "failing on purpose" >&2
exit 3
EOF
cat > "$TMP/workers/prepare.sh" <<'EOF'
#!/usr/bin/env bash
echo "prepare ran"
echo prepared > "$DBH_PROJECT_ROOT/PREPARED.MARKER"
if [[ -e /proc/$$/fd/8 ]]; then echo "prepare-inherited-fd8" >&2; exit 9; fi
EOF
cat > "$TMP/workers/prepare-holder.sh" <<EOF
#!/usr/bin/env bash
set -uo pipefail
: > "$TMP/prepare-holder.ready"
sleep 2
echo prepared > "$DBH_PROJECT_ROOT/PREPARED.MARKER"
EOF
cat > "$TMP/workers/prepare-waiter.sh" <<'EOF'
#!/usr/bin/env bash
echo "prepare ran"
echo prepared > "$DBH_PROJECT_ROOT/PREPARED.MARKER"
EOF
cat > "$TMP/workers/fd8-worker.sh" <<'EOF'
#!/usr/bin/env bash
set -uo pipefail
if [[ -e /proc/$$/fd/8 ]]; then echo "worker-inherited-fd8" >&2; exit 9; fi
echo fd8-clean
EOF
cp "$TMP/workers/ok-worker.sh" "$TMP/workers/ok2-worker.sh"
cat > "$TMP/workers/manifest-worker.sh" <<EOF
#!/usr/bin/env bash
set -uo pipefail
_t0="\$(date +%s%N)"
source "$ROOT/lib/dosbox-harness.sh"
dbh_run_setup "\$DBH_WORKER_LABEL"
[[ -f "\$DBH_LOG_DIR/env-manifest.txt" ]] || { echo "no env manifest in worker log dir" >&2; exit 1; }
grep -qx "DBH_STAGE_ROOT=\$DBH_STAGE_ROOT" "\$DBH_LOG_DIR/env-manifest.txt" || { echo "manifest stage mismatch" >&2; exit 1; }
dbh_timing_note case "slowcase-\$DBH_WORKER_LABEL" "\$_t0"
echo "manifest-ok-\$DBH_WORKER_LABEL"
EOF
chmod +x "$TMP/workers/"*.sh

# --- jobs=2 with one failure -------------------------------------------------
out="$("$ROOT/tools/run-parallel.sh" --jobs 2 --no-dump-logs \
        --work-root "$TMP/work" --stage-template "$TMP/template" \
        --prepare-script "$TMP/workers/prepare.sh" \
        --worker alpha="$TMP/workers/ok-worker.sh" \
        --worker beta="$TMP/workers/ok-worker.sh" \
        --worker boom="$TMP/workers/fail-worker.sh" 2>&1)"
rc=$?
workdir="$(printf '%s\n' "$out" | sed -n 's/.*work=\([^ ]*\).*/\1/p' | head -1)"

[[ "$rc" == 1 ]] && note "overall exit 1 when a worker fails" || bad "overall exit (got $rc)"
case "$out" in *"PASS alpha"*"PASS beta"*"FAIL boom (rc=3"*) note "per-worker PASS/FAIL summary" ;; *) bad "per-worker summary"; printf '%s\n' "$out" >&2 ;; esac
[[ -f "$TMP/proj/PREPARED.MARKER" ]] && note "prepare ran once, in caller project" || bad "prepare marker"
[[ -f "$workdir/prepare.log" ]] && note "prepare.log preserved" || bad "prepare.log missing"
for w in alpha beta boom; do
    [[ -f "$workdir/$w/test.log" ]] && note "worker $w log preserved" || bad "worker $w log missing"
done
grep -q "failing on purpose" "$workdir/boom/test.log" 2>/dev/null \
    && note "failing worker's stderr captured" || bad "boom stderr not in log"
[[ "$(cat "$workdir/alpha/logs/LOCAL.TXT" 2>/dev/null)" == "only-alpha" ]] \
    && note "worker alpha preserved its staged output" || bad "alpha preserved output"
[[ "$(cat "$workdir/beta/logs/LOCAL.TXT" 2>/dev/null)" == "only-beta" ]] \
    && note "worker beta preserved its staged output (clones isolated)" || bad "beta preserved output"
[[ "$(cat "$TMP/template/sub/TEMPLATE.TXT")" == "template-data" ]] \
    && note "template untouched by worker mutation" || bad "template was mutated!"
[[ ! -e "$workdir/alpha/stage" && ! -e "$workdir/beta/stage" ]] \
    && note "stage clones deleted after workers (logs kept)" || bad "clones not cleaned up"
grep -q "ran-alpha" "$workdir/alpha/test.log" 2>/dev/null \
    && note "alpha log content intact after stage deletion" || bad "alpha log damaged"

# --- jobs=2 all pass, --keep-work -------------------------------------------
out="$("$ROOT/tools/run-parallel.sh" --jobs 2 --no-dump-logs --keep-work \
        --work-root "$TMP/work" --stage-template "$TMP/template" \
        "$TMP/workers/ok-worker.sh" "$TMP/workers/ok2-worker.sh" 2>&1)"
rc=$?
workdir2="$(printf '%s\n' "$out" | sed -n 's/.*work=\([^ ]*\).*/\1/p' | head -1)"
[[ "$rc" == 0 ]] && note "all-pass run exits 0 (bare script args)" || bad "all-pass exit (got $rc); $out"
case "$out" in *"PASS ok-worker"*) case "$out" in *"PASS ok2-worker"*) note "labels derived from script basenames" ;; *) bad "derived labels: $out" ;; esac ;; *) bad "derived labels: $out" ;; esac
[[ -d "$workdir2/ok-worker/stage" ]] && note "--keep-work keeps clones" || bad "--keep-work clone missing"

# Duplicate labels (same script twice, labels derived from basename)
# would collide on log/stage dirs, so they are rejected up front:
out="$("$ROOT/tools/run-parallel.sh" --jobs 2 --work-root "$TMP/work" \
        "$TMP/workers/ok-worker.sh" "$TMP/workers/ok-worker.sh" 2>&1)"
rc=$?
if [[ "$rc" == 2 ]] && case "$out" in *"duplicate worker label"*) true ;; *) false ;; esac; then
    note "duplicate derived labels rejected"
else
    bad "duplicate labels not rejected (rc=$rc)"
fi

# --- jobs=1 sequential ---------------------------------------------------------
out="$("$ROOT/tools/run-parallel.sh" --jobs 1 --no-dump-logs \
        --work-root "$TMP/work" --stage-template "$TMP/template" \
        --worker solo="$TMP/workers/ok-worker.sh" 2>&1)"
rc=$?
[[ "$rc" == 0 ]] && note "jobs=1 runs through the same machinery" || bad "jobs=1 exit (got $rc); $out"

# --- --jobs auto -------------------------------------------------------------------
out="$(DBH_JOBS_MAX=2 "$ROOT/tools/run-parallel.sh" --jobs auto --no-dump-logs \
        --work-root "$TMP/work" --stage-template "$TMP/template" \
        --worker solo="$TMP/workers/ok-worker.sh" 2>&1)"
rc=$?
if [[ "$rc" == 0 ]] && case "$out" in *"jobs=auto -> "*"(cpus="*) true ;; *) false ;; esac; then
    note "--jobs auto resolves from host resources (capped by DBH_JOBS_MAX)"
else
    bad "--jobs auto (rc=$rc): $out"
fi

# --- default jobs is auto ---------------------------------------------------------
out="$(env -u DBH_JOBS "$ROOT/tools/run-parallel.sh" --no-dump-logs \
        --work-root "$TMP/work" --stage-template "$TMP/template" \
        --worker solo="$TMP/workers/ok-worker.sh" 2>&1)"
rc=$?
if [[ "$rc" == 0 ]] && case "$out" in *"jobs=auto -> "*) true ;; *) false ;; esac; then
    note "default --jobs is auto (no --jobs/DBH_JOBS given)"
else
    bad "default jobs auto (rc=$rc): $out"
fi

# --- single-CPU floor: auto still runs at least one at a time -------------------
if command -v taskset >/dev/null 2>&1; then
    out="$(taskset -c 0 "$ROOT/tools/run-parallel.sh" --jobs auto --no-dump-logs \
            --work-root "$TMP/work" --stage-template "$TMP/template" \
            --worker solo="$TMP/workers/ok-worker.sh" 2>&1)"
    rc=$?
    if [[ "$rc" == 0 ]] && case "$out" in *"jobs=auto -> 1 "*"PASS solo"*) true ;; *) false ;; esac; then
        note "--jobs auto on a single pinned CPU resolves to 1 and still runs the worker"
    else
        bad "single-CPU auto jobs (rc=$rc): $out"
    fi
else
    echo "ok - taskset absent, single-CPU parallel test skipped"
fi

# --- per-worker env manifests ---------------------------------------------------
out="$("$ROOT/tools/run-parallel.sh" --jobs 2 --no-dump-logs \
        --work-root "$TMP/work-mf" --stage-template "$TMP/template" \
        --worker malpha="$TMP/workers/manifest-worker.sh" \
        --worker mbeta="$TMP/workers/manifest-worker.sh" 2>&1)"
rc=$?
workdir3="$(printf '%s\n' "$out" | sed -n 's/.*work=\([^ ]*\).*/\1/p' | head -1)"
if [[ "$rc" == 0 ]] \
   && [[ -f "$workdir3/malpha/logs/env-manifest.txt" ]] \
   && [[ -f "$workdir3/mbeta/logs/env-manifest.txt" ]] \
   && grep -Fqx "DBH_STAGE_ROOT=$workdir3/malpha/stage" "$workdir3/malpha/logs/env-manifest.txt" \
   && grep -Fqx "DBH_STAGE_ROOT=$workdir3/mbeta/stage" "$workdir3/mbeta/logs/env-manifest.txt"; then
    note "each worker log dir carries an env manifest naming its own stage"
else
    bad "worker env manifests (rc=$rc workdir3=$workdir3): $out"
fi
if [[ -f "$workdir3/perf.txt" ]] \
   && grep -Eq '^batch_wall_seconds=[0-9]+\.[0-9]{3}$' "$workdir3/perf.txt" \
   && grep -qx 'workers=2' "$workdir3/perf.txt" \
   && grep -Eq '^worker\.malpha\.wall_seconds=[0-9]+\.[0-9]{3}$' "$workdir3/perf.txt" \
   && grep -Eq '^slowest_wall_seconds=[0-9]+\.[0-9]{3}$' "$workdir3/perf.txt"; then
    note "suite perf.txt aggregates batch/worker wall times"
else
    bad "suite perf.txt aggregate (workdir3=$workdir3)"
    cat "$workdir3/perf.txt" >&2 2>/dev/null || true
fi
if grep -qx 'slowest_cases_begin' "$workdir3/perf.txt" \
   && grep -Eq '^case slowcase-malpha [0-9]+\.[0-9]{3}$' "$workdir3/perf.txt" \
   && grep -Eq '^case slowcase-mbeta [0-9]+\.[0-9]{3}$' "$workdir3/perf.txt"; then
    note "perf.txt aggregates slowest worker cases from timing notes"
else
    bad "perf.txt slowest-cases aggregation (workdir3=$workdir3)"
    cat "$workdir3/perf.txt" >&2 2>/dev/null || true
fi

# --- prepare lock serialization ---------------------------------------------
if command -v flock >/dev/null 2>&1; then
    rm -f "$TMP/prepare-holder.ready"
    "$ROOT/tools/run-parallel.sh" --jobs 1 --no-dump-logs \
        --work-root "$TMP/work-lock-holder" --prepare-script "$TMP/workers/prepare-holder.sh" \
        --worker lockholder="$TMP/workers/fd8-worker.sh" >"$TMP/lock-holder.out" 2>&1 &
    holder_pid=$!
    for _ in $(seq 1 50); do
        [[ -f "$TMP/prepare-holder.ready" ]] && break
        sleep 0.1
    done
    out="$("$ROOT/tools/run-parallel.sh" --jobs 1 --no-dump-logs \
            --work-root "$TMP/work-lock-waiter" --prepare-script "$TMP/workers/prepare-waiter.sh" \
            --worker lockwaiter="$TMP/workers/fd8-worker.sh" 2>&1)"
    rc=$?
    wait "$holder_pid"; holder_rc=$?
    if [[ "$rc" == 0 && "$holder_rc" == 0 ]] \
       && case "$out" in *"waiting for prepare lock"*) true ;; *) false ;; esac \
       && case "$out" in *"PASS lockwaiter"*) true ;; *) false ;; esac; then
        note "prepare lock serializes a second prepare and prints a waiting notice"
    else
        bad "prepare lock serialization (rc=$rc holder_rc=$holder_rc): $out"
    fi

    out="$("$ROOT/tools/run-parallel.sh" --jobs 1 --no-dump-logs \
            --work-root "$TMP/work-fd8" --prepare-script "$TMP/workers/prepare.sh" \
            --worker fd8="$TMP/workers/fd8-worker.sh" 2>&1)"
    rc=$?
    workdir_fd8="$(printf '%s\n' "$out" | sed -n 's/.*work=\([^ ]*\).*/\1/p' | head -1)"
    if [[ "$rc" == 0 ]] \
       && case "$out" in *"PASS fd8"*) true ;; *) false ;; esac \
       && ! grep -q "prepare-inherited-fd8" "$workdir_fd8/prepare.log" 2>/dev/null \
       && ! grep -q "worker-inherited-fd8" "$workdir_fd8/fd8/test.log" 2>/dev/null; then
        note "prepare and worker processes do not inherit the prepare-lock FD"
    else
        bad "prepare-lock FD non-inheritance (rc=$rc workdir=$workdir_fd8): $out"
    fi
else
    echo "ok - flock absent, prepare-lock parallel tests skipped"
fi

if (( fail )); then
    echo "test-parallel: FAILURES" >&2
    exit 1
fi
echo "test-parallel: all checks passed"
