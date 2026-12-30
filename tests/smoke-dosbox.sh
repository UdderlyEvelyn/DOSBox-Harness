#!/usr/bin/env bash
# Real DOSBox-X smoke test for the harness: build a tiny template
# stage, run tools/run-batch.sh headless against it, and verify the
# guest ran, the trace/log were preserved under the run log dir, and
# the owned stage was cleaned up.  Skips (exit 0, "SKIP") when no
# DOSBox-X binary is available; set DBH_DOSBOX to force a binary
# (e.g. a tree build) or DBH_SMOKE_PARALLEL=1 to also exercise two
# parallel cloned workers through tools/run-parallel.sh.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

# Locate a DOSBox-X binary: explicit DBH_DOSBOX/F9X_DOSBOX, then the
# tree-build probe (DBH_DOSBOX_TREE_BUILD, default
# ~/Projects/dosbox-x/src/dosbox-x), then Flatpak.
BIN="${DBH_DOSBOX:-${F9X_DOSBOX:-}}"
TREE_CAND="${DBH_DOSBOX_TREE_BUILD:-$HOME/Projects/dosbox-x/src/dosbox-x}"
if [[ -z "$BIN" && -x "$TREE_CAND" ]]; then
    BIN="$TREE_CAND"
fi
if [[ -z "$BIN" ]] && command -v flatpak >/dev/null 2>&1 \
   && flatpak list --app --columns=application 2>/dev/null | grep -qx "com.dosbox_x.DOSBox-X"; then
    BIN="flatpak run com.dosbox_x.DOSBox-X"
fi
if [[ -z "$BIN" ]]; then
    echo "SKIP smoke-dosbox: no DOSBox-X binary found (set DBH_DOSBOX)"
    exit 0
fi
echo "smoke-dosbox: using DOSBox-X: $BIN"

mkdir -p "$TMP/template"
printf 'template stage\r\n' > "$TMP/template/TEMPLATE.TXT"

export DBH_PROJECT_ROOT="$TMP/proj"
export DBH_DOSBOX="$BIN"
mkdir -p "$DBH_PROJECT_ROOT"

out="$("$ROOT/tools/run-batch.sh" \
        --stage "$TMP/template" \
        --command 'echo HELLO_FROM_GUEST > C:\RESULT.TXT' \
        --env 'DBH_SMOKE=1' \
        --stop-marker BATCH_START \
        --timeout 30 2>&1)"
rc=$?
printf '%s\n' "$out"
[[ "$rc" == 0 ]] || { echo "smoke-dosbox: FAIL run-batch rc=$rc" >&2; exit 1; }

logdir="$(printf '%s\n' "$out" | sed -n 's/^batch_trace=//p' | head -1 | xargs dirname)"
[[ -n "$logdir" && -f "$logdir/dosbox-x.log" ]] \
    || { echo "smoke-dosbox: FAIL dosbox log not preserved" >&2; exit 1; }
[[ -f "$logdir/summary.txt" ]] \
    || { echo "smoke-dosbox: FAIL summary.txt not written" >&2; exit 1; }
grep -qx "exit_status=0" "$logdir/summary.txt" \
    || { echo "smoke-dosbox: FAIL summary exit_status wrong" >&2; cat "$logdir/summary.txt" >&2; exit 1; }
grep -q "^stage=" "$logdir/summary.txt" \
    || { echo "smoke-dosbox: FAIL summary stage missing" >&2; exit 1; }
grep -q "BATCH_START" "$logdir"/*.TXT "$logdir"/T* 2>/dev/null \
    || grep -rq "BATCH_START" "$logdir" \
    || { echo "smoke-dosbox: FAIL trace not preserved in $logdir" >&2; exit 1; }

# The guest result file lives in the (caller-owned) template stage:
# run-batch must not have deleted a stage it did not create.
grep -q "HELLO_FROM_GUEST" "$TMP/template/RESULT.TXT" 2>/dev/null \
    || { echo "smoke-dosbox: FAIL guest did not write RESULT.TXT" >&2; exit 1; }
echo "smoke-dosbox: single run OK (logs: $logdir)"

if [[ "${DBH_SMOKE_PARALLEL:-0}" == "1" ]]; then
    cat > "$TMP/worker.sh" <<'EOF'
#!/usr/bin/env bash
set -uo pipefail
HARNESS_LIB_DIR="$(dirname "${DBH_WORKER_DIR:-$PWD}")"
"$DBH_HARNESS_ROOT/tools/run-batch.sh" --stage "$DBH_STAGE_ROOT" \
    --command 'echo PARALLEL_OK > C:\RESULT.TXT' \
    --stop-marker BATCH_START --timeout 30 || exit $?
grep -q PARALLEL_OK "$DBH_STAGE_ROOT/RESULT.TXT" || exit 1
cp "$DBH_STAGE_ROOT/RESULT.TXT" "$DBH_LOG_DIR/RESULT.TXT"
echo "parallel worker $DBH_WORKER_LABEL ok"
EOF
    # The worker needs the harness path; pass it through the env the
    # parallel runner inherits.
    export DBH_HARNESS_ROOT="$ROOT"
    chmod +x "$TMP/worker.sh"
    cp "$TMP/worker.sh" "$TMP/worker-b.sh"
    out="$("$ROOT/tools/run-parallel.sh" --jobs 2 --no-dump-logs \
            --stage-template "$TMP/template" --work-root "$TMP/pwork" \
            --worker pa="$TMP/worker.sh" --worker pb="$TMP/worker-b.sh" 2>&1)"
    rc=$?
    printf '%s\n' "$out"
    [[ "$rc" == 0 ]] || { echo "smoke-dosbox: FAIL parallel rc=$rc" >&2; exit 1; }
    workdir="$(printf '%s\n' "$out" | sed -n 's/.*work=\([^ ]*\).*/\1/p' | head -1)"
    for w in pa pb; do
        grep -q PARALLEL_OK "$workdir/$w/logs/RESULT.TXT" 2>/dev/null \
            || { echo "smoke-dosbox: FAIL parallel worker $w result not preserved" >&2; exit 1; }
        [[ ! -e "$workdir/$w/stage" ]] \
            || { echo "smoke-dosbox: FAIL parallel worker $w clone not cleaned" >&2; exit 1; }
    done
    echo "smoke-dosbox: parallel run OK (work: $workdir)"
fi

echo "smoke-dosbox: PASS"
