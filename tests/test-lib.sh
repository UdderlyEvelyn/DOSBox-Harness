#!/usr/bin/env bash
# Unit tests for lib/dosbox-harness.sh -- no DOSBox-X required.
# Covers run-id minting/uniqueness, 8.3 guest names, /proc owner
# identity (recycled-PID safety), the concurrency guard, orphan
# reaping (registry goes, logs stay), stage clone isolation, stage
# ownership/cleanup safety, log preservation, and command building.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
export DBH_PROJECT_ROOT="$TMP/proj"
mkdir -p "$TMP/proj"
# shellcheck source=lib/dosbox-harness.sh
source "$ROOT/lib/dosbox-harness.sh"

fail=0
check() { # check DESCRIPTION COMMAND...
    local desc="$1"; shift
    if "$@" >/dev/null 2>&1; then
        echo "ok - $desc"
    else
        echo "FAIL - $desc" >&2
        fail=1
    fi
}
check_not() {
    local desc="$1"; shift
    if "$@" >/dev/null 2>&1; then
        echo "FAIL (unexpected pass) - $desc" >&2
        fail=1
    else
        echo "ok - $desc"
    fi
}

# --- run-id minting -------------------------------------------------------
id1="$(dbh_new_run_id run-batch.sh)"
check "run-id format label-date-pid-rand" \
    bash -c '[[ "$1" =~ ^run-batch-[0-9]{8}-[0-9]{6}-[0-9]+-[0-9]+$ ]]' _ "$id1"
id2="$(dbh_new_run_id 'weird label x')"
check "run-id label sanitized" \
    bash -c '[[ "$1" =~ ^weird-label-x-[0-9]{8}- ]]' _ "$id2"
seen=""
dup=0
for _ in $(seq 1 50); do
    i="$(dbh_new_run_id u)"
    case " $seen " in *" $i "*) dup=1 ;; esac
    seen="$seen $i"
done
check "run-ids unique over 50 mints" test "$dup" = 0

# --- run setup: derived paths + 8.3 guest names ---------------------------
unset DBH_STAGE_ROOT F9X_STAGE_ROOT DBH_LOG_DIR F9X_LOG_DIR DBH_TRACE_NAME DBH_BATCH_NAME DBH_RUN_ID
dbh_run_setup test-one
check "stage dir keyed by run-id" \
    bash -c '[[ "$1" == */build/stage/*test-one* ]]' _ "$DBH_STAGE_ROOT"
check "owned stage flagged owned" test "$DBH_STAGE_OWNED" = 1
check "log dir keyed by run-id and exists" test -d "$DBH_LOG_DIR"
check "trace name is 8.3" \
    bash -c '[[ "$1" =~ ^[A-Z0-9]{1,8}$ ]]' _ "$DBH_TRACE_NAME"
check "batch name is 8.3" \
    bash -c '[[ "$1" =~ ^[A-Z0-9]{1,8}\.BAT$ ]]' _ "$DBH_BATCH_NAME"
check "F9X mirrors exported" \
    bash -c '[[ "$F9X_STAGE_ROOT" == "$1" && "$F9X_LOG_DIR" == "$2" ]]' _ "$DBH_STAGE_ROOT" "$DBH_LOG_DIR"

# Preset (caller) stage is never owned/deleted.
mkdir -p "$TMP/shared-stage"
DBH_STAGE_ROOT="$TMP/shared-stage" F9X_STAGE_ROOT="$TMP/shared-stage" \
    bash -c "source '$ROOT/lib/dosbox-harness.sh'; dbh_run_setup preset; [[ \$DBH_STAGE_OWNED == 0 ]] && dbh_stage_cleanup; [[ -d '$TMP/shared-stage' ]]" \
    && echo "ok - caller stage not owned, survives cleanup" \
    || { echo "FAIL - caller stage ownership" >&2; fail=1; }

# Owned stage deletion respects KEEP_STAGE.
mkdir -p "$DBH_STAGE_ROOT"
DBH_KEEP_STAGE=1 dbh_stage_cleanup
check "KEEP_STAGE preserves owned stage" test -d "$DBH_STAGE_ROOT"
unset DBH_KEEP_STAGE
dbh_stage_cleanup
check "owned stage deleted on cleanup" test ! -e "$DBH_STAGE_ROOT"

# --- /proc stat field + owner identity ------------------------------------
sst="$(dbh_stat_field $$ 4)"
check "stat field 4 (session) numeric" test -n "$sst"
start="$(dbh_stat_field $$ 20)"
check "owner alive: self with real starttime" dbh_owner_alive "$$" "$start"
check_not "owner dead: self with bogus starttime (recycled PID)" \
    dbh_owner_alive "$$" "999999999999"
check_not "owner dead: nonexistent pid" dbh_owner_alive "999999999" "12345"
check_not "owner dead: empty pid" dbh_owner_alive "" ""

# --- guard + reap against fake registries ---------------------------------
mkdir -p "$DBH_RUN_DIR"
reg="$DBH_RUN_DIR/dosbox-fake-123.run"
{
    echo "run_id=fake-123"
    echo "stage=$TMP/proj/build/bootroot"
    echo "owner_pid=$$"
    echo "owner_start=$start"
    echo "pid=424242"
    echo "sid=424242"
    echo "pidfile=$DBH_RUN_DIR/dosbox-fake-123.pid"
    echo "statusfile=$DBH_RUN_DIR/dosbox-fake-123.status"
    echo "log=$TMP/proj/build/logs/fake-123/dosbox-x.log"
} > "$reg"
echo x > "$DBH_RUN_DIR/dosbox-fake-123.pid"
echo x > "$DBH_RUN_DIR/dosbox-fake-123.status"
mkdir -p "$TMP/proj/build/logs/fake-123"
echo "precious log" > "$TMP/proj/build/logs/fake-123/dosbox-x.log"

check_not "guard refuses any live owner when stage unknown (conservative)" \
    env -u DBH_STAGE_ROOT bash -c "source '$ROOT/lib/dosbox-harness.sh'; dbh_guard_concurrent"
check "guard opt-out allows concurrent" \
    env -u DBH_STAGE_ROOT DBH_ALLOW_CONCURRENT=1 bash -c "source '$ROOT/lib/dosbox-harness.sh'; dbh_guard_concurrent"
check "legacy F9X opt-out allows concurrent" \
    env -u DBH_STAGE_ROOT F9X_DOSBOX_ALLOW_CONCURRENT=1 bash -c "source '$ROOT/lib/dosbox-harness.sh'; dbh_guard_concurrent"
# Per-stage guard (from CFlat): same stage refuses, distinct stage allows.
check_not "guard refuses live owner of the SAME stage" \
    dbh_guard_concurrent "$TMP/proj/build/bootroot"
check "guard allows live owner of a DISTINCT stage" \
    dbh_guard_concurrent "$TMP/proj/build/other-stage"
check "guard allows distinct stage with trailing slash" \
    dbh_guard_concurrent "$TMP/proj/build/other-stage/"
# Legacy registry without a stage field cannot prove distinctness: refuse.
legacy_reg="$DBH_RUN_DIR/dosbox-legacy-9.run"
{ echo "owner_pid=$$"; echo "owner_start=$start"; echo "sid=999"; } > "$legacy_reg"
check_not "guard refuses unknown-stage legacy registry for any stage" \
    dbh_guard_concurrent "$TMP/proj/build/other-stage"
rm -f "$legacy_reg"
check "guard allows distinct stage again after legacy registry removed" \
    dbh_guard_concurrent "$TMP/proj/build/other-stage"
# Dead owner: guard passes, reap removes registry/pid/status, keeps log.
sed -i 's/^owner_start=.*/owner_start=bogus/' "$reg"
check "guard passes with dead owner" dbh_guard_concurrent
dbh_reap_orphans
check "reap removed registry" test ! -e "$reg"
check "reap removed pidfile" test ! -e "$DBH_RUN_DIR/dosbox-fake-123.pid"
check "reap preserved the log" \
    bash -c '[[ "$(cat "$1")" == "precious log" ]]' _ "$TMP/proj/build/logs/fake-123/dosbox-x.log"

# --- stage clone isolation --------------------------------------------------
mkdir -p "$TMP/template/sub"
echo template > "$TMP/template/sub/FILE.TXT"
check "stage clone succeeds" dbh_stage_clone "$TMP/template" "$TMP/clone1"
echo mutated > "$TMP/clone1/sub/FILE.TXT"
echo extra > "$TMP/clone1/NEW.TXT"
check "clone mutation does not touch template" \
    bash -c '[[ "$(cat "$1/sub/FILE.TXT")" == template && ! -e "$1/NEW.TXT" ]]' _ "$TMP/template"
check_not "clone of missing template fails" dbh_stage_clone "$TMP/nope" "$TMP/clone2"

# --- log preservation out of a stage ---------------------------------------
mkdir -p "$DBH_STAGE_ROOT"
echo guest-log > "$DBH_STAGE_ROOT/FREE9X.LOG"
echo trace-data > "$DBH_STAGE_ROOT/$DBH_TRACE_NAME"
dbh_preserve_logs
check "guest log preserved into log dir" \
    bash -c '[[ "$(cat "$1/FREE9X.LOG")" == guest-log ]]' _ "$DBH_LOG_DIR"
check "trace preserved into log dir" test -f "$DBH_LOG_DIR/$DBH_TRACE_NAME"
dbh_preserve_logs "$DBH_STAGE_ROOT/MISSING.TXT"
check "preserving a missing file is non-fatal" test -f "$DBH_LOG_DIR/FREE9X.LOG"

# --- per-run summary (from CFlat) ---------------------------------------------
DBH_DOSBOX_LOG="$DBH_LOG_DIR/dosbox-x.log"
DBH_DOSBOX_SID="424242"
check "summary writes" dbh_write_run_summary 30 124
check "summary has run_id/stage/status/outcome" \
    bash -c 'grep -qx "run_id=$1" "$2/summary.txt" && grep -qx "stage=$3" "$2/summary.txt" && grep -qx "exit_status=124" "$2/summary.txt" && grep -q "outcome=hung" "$2/summary.txt" && grep -qx "timeout=30" "$2/summary.txt" && grep -q "^finished=" "$2/summary.txt" && grep -qx "sid=424242" "$2/summary.txt"' \
    _ "$DBH_RUN_ID" "$DBH_LOG_DIR" "$DBH_STAGE_ROOT"
( dbh_write_run_summary 30 0 name=demo args="--fast" memsize=64 )
check "summary carries caller extra fields" \
    bash -c 'grep -qx "name=demo" "$1/summary.txt" && grep -qx "memsize=64" "$1/summary.txt" && grep -qx "exit_status=0" "$1/summary.txt"' _ "$DBH_LOG_DIR"
check "summary status updated to clean exit" \
    grep -qx "exit_status=0" "$DBH_LOG_DIR/summary.txt"
check "no summary temp files left behind" \
    bash -c 'shopt -s nullglob; f=("$1"/summary.txt.tmp.*); ((${#f[@]}==0))' _ "$DBH_LOG_DIR"

# --- harness fingerprinting via Papers-Please -----------------------------------
check "harness fingerprint computes and is deterministic" \
    bash -c 'source "$1/lib/dosbox-harness.sh"; a="$(dbh_harness_fingerprint)"; DBH_HARNESS_FP=""; b="$(dbh_harness_fingerprint)"; [[ -n "$a" && "$a" == "$b" ]]' _ "$ROOT"
# Simulated harness tree (lib/+tools/ copies): embedded fallback and
# Papers-Please-loaded paths must agree hash-for-hash.
SIM="$TMP/harness-sim"
mkdir -p "$SIM/lib" "$SIM/tools"
cp "$ROOT/lib/dosbox-harness.sh" "$SIM/lib/"
cp "$ROOT"/tools/*.sh "$SIM/tools/"
fp_embedded="$(DBH_PROJECT_ROOT="$TMP/proj" bash -c 'source "$1/lib/dosbox-harness.sh"; [[ "$DBH_PP_LOADED" -eq 0 ]] && dbh_harness_fingerprint' _ "$SIM")"
check "simulated harness uses embedded fallback (no sibling PP)" test -n "$fp_embedded"
PP_LIB="$ROOT/../Papers-Please/lib/papers-please.sh"
if [[ -f "$PP_LIB" ]]; then
    fp_loaded="$(DBH_PROJECT_ROOT="$TMP/proj" DBH_PAPERS_PLEASE_LIB="$PP_LIB" bash -c 'source "$1/lib/dosbox-harness.sh"; [[ "$DBH_PP_LOADED" -eq 1 ]] && dbh_harness_fingerprint' _ "$SIM")"
    check "Papers-Please-loaded fingerprint equals embedded fallback" \
        test "$fp_loaded" = "$fp_embedded"
else
    echo "ok - sibling Papers-Please absent, loaded-equivalence skipped"
fi
echo "# touched" >> "$SIM/lib/dosbox-harness.sh"
fp_after="$(DBH_PROJECT_ROOT="$TMP/proj" bash -c 'source "$1/lib/dosbox-harness.sh"; dbh_harness_fingerprint' _ "$SIM")"
check "harness fingerprint changes when harness source changes" \
    test "$fp_after" != "$fp_embedded"

HSTAMP="$TMP/harness-stamp"
check "stamp-harness writes stamp" \
    bash -c 'source "$1/lib/dosbox-harness.sh"; dbh_stamp_harness "$2" >/dev/null' _ "$ROOT" "$HSTAMP"
check "check-harness-stamp passes fresh" dbh_check_harness_stamp "$HSTAMP"
echo "bogus" > "$HSTAMP"
check_not "check-harness-stamp fails on mismatch" dbh_check_harness_stamp "$HSTAMP"
rm -f "$HSTAMP"
check_not "check-harness-stamp fails when stamp missing" dbh_check_harness_stamp "$HSTAMP"
check_not "launch refused when DBH_REQUIRE_HARNESS_STAMP=1 and stamp stale" \
    env DBH_REQUIRE_HARNESS_STAMP=1 DBH_HARNESS_STAMP="$HSTAMP" DBH_DOSBOX=/bin/true \
    bash -c "source '$ROOT/lib/dosbox-harness.sh'; dbh_launch '$TMP/warn.log' -noconfig"
check "DBH_REQUIRE_HARNESS_STAMP=warn launches anyway" \
    env DBH_REQUIRE_HARNESS_STAMP=warn DBH_HARNESS_STAMP="$HSTAMP" DBH_DOSBOX=/bin/true \
    bash -c "source '$ROOT/lib/dosbox-harness.sh'; dbh_launch '$TMP/warn.log' -noconfig && dbh_cleanup"

printf 'harness_fp=abc123\npapers_please=loaded:/x/papers-please.sh\n' > "$TMP/regfp.run"
_dbh_read_registry "$TMP/regfp.run"
check "registry parser reads harness_fp/papers_please" \
    bash -c '[[ "$1" == abc123 && "$2" == loaded:/x/papers-please.sh ]]' _ "$_reg_harness_fp" "$_reg_papers_please"
check "summary records harness_fp + papers_please" \
    bash -c 'grep -q "^harness_fp=" "$1/summary.txt" && grep -q "^papers_please=" "$1/summary.txt"' _ "$DBH_LOG_DIR"

# --- fetch-deps vendor pin -------------------------------------------------------
PIN_SHA="$(sed -n -e 's/^DEP_FILE_SHA256=//p' -e 's/^PP_SHA256=//p' "$ROOT/deps/papers-please.pin")"
check "vendored papers-please matches pin sha256" \
    bash -c '[[ "$(sha256sum "$1" | cut -d" " -f1)" == "$2" ]]' _ "$ROOT/lib/vendor/papers-please.sh" "$PIN_SHA"
check "fetch-papers-please --check-only passes" \
    "$ROOT/tools/fetch-papers-please.sh" --check-only
check "fetch-papers-please --dest roundtrip verifies" \
    bash -c '"$1" --dest "$2" >/dev/null && [[ "$(sha256sum "$2" | cut -d" " -f1)" == "$3" ]]' \
    _ "$ROOT/tools/fetch-papers-please.sh" "$TMP/fetched-pp.sh" "$PIN_SHA"
PP_URL_VAL="$(sed -n -e 's/^DEP_URL=//p' -e 's/^PP_URL=//p' "$ROOT/deps/papers-please.pin")"
PP_COMMIT_VAL="$(sed -n -e 's/^DEP_COMMIT=//p' -e 's/^PP_COMMIT=//p' "$ROOT/deps/papers-please.pin")"
if [[ -n "$PP_URL_VAL" ]] && curl -fsSL --max-time 20 "${PP_URL_VAL//%COMMIT%/$PP_COMMIT_VAL}" -o "$TMP/pp-url.sh" 2>/dev/null; then
    check "published PP_URL serves the pinned commit (hash matches)" \
        bash -c '[[ "$(sha256sum "$1" | cut -d" " -f1)" == "$2" ]]' _ "$TMP/pp-url.sh" "$PIN_SHA"
else
    echo "ok - published PP_URL fetch skipped (unreachable in this environment)"
fi
check "harness loads the vendored Papers-Please by default" \
    bash -c 'source "$1/lib/dosbox-harness.sh"; [[ "$DBH_PP_LOADED" -eq 1 && "$DBH_PP_SOURCE" == */lib/vendor/papers-please.sh ]]' _ "$ROOT"

# --- xvfb mode (folded in from CFlat) -------------------------------------------
if command -v xvfb-run >/dev/null 2>&1; then
    check "DBH_DOSBOX_XVFB=1 wraps command in xvfb-run without dummy drivers" \
        env -u DBH_DOSBOX -u F9X_DOSBOX DBH_DOSBOX=/bin/true DBH_DOSBOX_XVFB=1 \
        bash -c "source '$ROOT/lib/dosbox-harness.sh'; dbh_dosbox_command_init; [[ \${DBH_DOSBOX_COMMAND[0]} == xvfb-run && \${DBH_DOSBOX_COMMAND[1]} == -a && \${DBH_DOSBOX_COMMAND[2]} == /bin/true ]]"
else
    echo "ok - xvfb-run absent, xvfb mode test skipped"
fi

# --- consumer template (pinned-vendor fetch machinery) ---------------------------
if [[ -d "$ROOT/.git" ]] && command -v git >/dev/null 2>&1; then
    SIMC="$TMP/consumer-sim"
    mkdir -p "$SIMC/tools" "$SIMC/deps"
    cp "$ROOT/consumer/fetch-harness.sh" "$SIMC/tools/fetch-dosbox-harness.sh"
    chmod +x "$SIMC/tools/fetch-dosbox-harness.sh"
    sim_commit="$(git -C "$ROOT" rev-parse HEAD)"
    # Tree hash of the COMMITTED tree (git archive), not the worktree:
    # the fetch installs committed content by construction.
    mkdir -p "$TMP/simsrc"
    git -C "$ROOT" archive "$sim_commit" | tar -x -C "$TMP/simsrc"
    sim_tree="$(cd "$TMP/simsrc" && find lib tools -type f -print0 | LC_ALL=C sort -z | xargs -0 -r sha256sum | sha256sum | cut -d' ' -f1)"
    cat > "$SIMC/deps/dosbox-harness.pin" <<EOF
DBH_COMMIT=$sim_commit
DBH_TREE_SHA256=$sim_tree
DBH_TARBALL_SHA256=
DBH_SOURCE_REPO=$ROOT
DBH_URL=
DBH_DEST=third_party/dosbox-harness
EOF
    check "consumer template fetches pinned harness into vendor dest" \
        bash -c '"$1" >/dev/null 2>&1 && [[ -f "$2/third_party/dosbox-harness/lib/dosbox-harness.sh" ]] && [[ "$(cat "$2/third_party/dosbox-harness/.pin-commit")" == "$3" ]]' \
        _ "$SIMC/tools/fetch-dosbox-harness.sh" "$SIMC" "$sim_commit"
    check "consumer template --check-only passes" "$SIMC/tools/fetch-dosbox-harness.sh" --check-only
    check "consumer template fetch gitignores the vendor tree (once)" \
        bash -c 'grep -qxF "/third_party/dosbox-harness/" "$1/.gitignore" && [[ "$(grep -cxF "/third_party/dosbox-harness/" "$1/.gitignore")" == 1 ]]' _ "$SIMC"
    "$SIMC/tools/fetch-dosbox-harness.sh" >/dev/null 2>&1
    check "consumer template gitignore entry stays single after refetch" \
        bash -c '[[ "$(grep -cxF "/third_party/dosbox-harness/" "$1/.gitignore")" == 1 ]]' _ "$SIMC"
    check "consumer template --check-head silent at HEAD" \
        bash -c '"$1" --check-head >/dev/null 2>&1' _ "$SIMC/tools/fetch-dosbox-harness.sh"
else
    echo "ok - consumer template sim skipped (no .git in this checkout)"
fi

# --- automatic jobs sizing -------------------------------------------------------
check "jobs_for: cap binds (16c, plenty mem)" \
    test "$(dbh_jobs_for_resources 16 32768 256 0 8 1)" = 8
check "jobs_for: CPU binds below cap" \
    test "$(dbh_jobs_for_resources 16 32768 256 0 99 1)" = 15
check "jobs_for: reserve leaves 1 on a 2-core host" \
    test "$(dbh_jobs_for_resources 2 1024 256 0 8 1)" = 1
check "jobs_for: memory binds" \
    test "$(dbh_jobs_for_resources 8 512 256 0 8 1)" = 2
check "jobs_for: single core still gets 1" \
    test "$(dbh_jobs_for_resources 1 99999 256 0 8 1)" = 1
check "jobs_for: high load reduces CPU headroom" \
    test "$(dbh_jobs_for_resources 16 32768 256 14.5 99 1)" = 1
check "jobs_for: moderate load (2.93 on 16c) -> 13" \
    test "$(dbh_jobs_for_resources 16 55296 256 2.93 99 1)" = 13
check "auto_jobs computes a sane number on this host" \
    bash -c 'source "$1/lib/dosbox-harness.sh"; dbh_auto_jobs >/dev/null; n="$DBH_JOBS_RESOLVED"; [[ "$n" =~ ^[0-9]+$ && "$n" -ge 1 && "$n" -le "${DBH_JOBS_MAX:-8}" && -n "$DBH_JOBS_CPUS" && -n "$DBH_JOBS_AVAIL_MB" ]]' _ "$ROOT"
check "auto_jobs honours DBH_JOBS_MAX cap" \
    bash -c 'source "$1/lib/dosbox-harness.sh"; [[ "$(DBH_JOBS_MAX=2 dbh_auto_jobs)" -le 2 ]]' _ "$ROOT"
check "auto_jobs honours explicit per-instance estimate" \
    bash -c 'source "$1/lib/dosbox-harness.sh"; DBH_JOB_MEM_MB=999999 dbh_auto_jobs >/dev/null; [[ "$DBH_JOBS_PER_INSTANCE_MB" == 999999 && "$DBH_JOBS_RESOLVED" == 1 ]]' _ "$ROOT"
# Single-CPU / degenerate-host floor: always at least one worker.
check "jobs_for: 1 CPU under heavy load still 1" \
    test "$(dbh_jobs_for_resources 1 99999 256 9.9 8 1)" = 1
check "jobs_for: reserve > cpus still 1" \
    test "$(dbh_jobs_for_resources 4 99999 256 0 8 99)" = 1
check "jobs_for: tiny memory still 1 (oversubscribe, never 0)" \
    test "$(dbh_jobs_for_resources 8 1 256 0 8 1)" = 1
check "jobs_for: max_jobs=0 clamped to 1" \
    test "$(dbh_jobs_for_resources 8 99999 256 0 0 1)" = 1
check "auto_jobs: DBH_JOBS_MAX=0 still resolves 1" \
    bash -c 'source "$1/lib/dosbox-harness.sh"; [[ "$(DBH_JOBS_MAX=0 dbh_auto_jobs)" == 1 ]]' _ "$ROOT"
if command -v taskset >/dev/null 2>&1; then
    check "auto_jobs on a single pinned CPU (taskset) is 1" \
        bash -c 'source "$1/lib/dosbox-harness.sh"; [[ "$(taskset -c 0 bash -c "source \"$1/lib/dosbox-harness.sh\"; dbh_auto_jobs" _ "$1")" == 1 ]]' _ "$ROOT"
else
    echo "ok - taskset absent, single-CPU taskset test skipped"
fi

# --- command building --------------------------------------------------------
DBH_DOSBOX="flatpak run com.dosbox_x.DOSBox-X" DBH_DOSBOX_HEADLESS=1 \
    bash -c "source '$ROOT/lib/dosbox-harness.sh'; dbh_dosbox_command_init; printf '%s\n' \"\${DBH_DOSBOX_COMMAND[@]}\"" \
    > "$TMP/cmd-flatpak.txt"
check "flatpak headless env injected after app id" \
    bash -c 'grep -qx -- "--env=SDL_VIDEODRIVER=dummy" "$1" && grep -qx -- "--env=SDL_AUDIODRIVER=dummy" "$1" && grep -qx -- "--env=SDL_AUDIO_DRIVER=dummy" "$1"' _ "$TMP/cmd-flatpak.txt"
DBH_DOSBOX="/bin/true" DBH_DOSBOX_HEADLESS=0 \
    bash -c "source '$ROOT/lib/dosbox-harness.sh'; dbh_dosbox_command_init; [[ \${DBH_DOSBOX_COMMAND[0]} == /bin/true ]]" \
    && echo "ok - headless=0 leaves command bare" \
    || { echo "FAIL - headless=0" >&2; fail=1; }
DBH_DOSBOX="/bin/true" DBH_DOSBOX_HEADLESS=1 \
    bash -c "source '$ROOT/lib/dosbox-harness.sh'; dbh_dosbox_command_init; [[ \${DBH_DOSBOX_COMMAND[0]} == env && \${DBH_DOSBOX_COMMAND[1]} == SDL_VIDEODRIVER=dummy && \${DBH_DOSBOX_COMMAND[2]} == SDL_AUDIODRIVER=dummy && \${DBH_DOSBOX_COMMAND[3]} == SDL_AUDIO_DRIVER=dummy && \${DBH_DOSBOX_COMMAND[4]} == /bin/true ]]" \
    && echo "ok - direct binary gets env prefix" \
    || { echo "FAIL - direct binary env prefix" >&2; fail=1; }

check "tree-build probe honours DBH_DOSBOX_TREE_BUILD override" \
    env -u DBH_DOSBOX -u F9X_DOSBOX DBH_DOSBOX_TREE_BUILD=/bin/true \
    bash -c "source '$ROOT/lib/dosbox-harness.sh'; dbh_dosbox_command_init; [[ \${DBH_DOSBOX_COMMAND[4]} == /bin/true ]]"
check "missing tree-build probe falls back to Flatpak" \
    env -u DBH_DOSBOX -u F9X_DOSBOX DBH_DOSBOX_TREE_BUILD=/nonexistent/dosbox-x \
    bash -c "source '$ROOT/lib/dosbox-harness.sh'; dbh_dosbox_command_init; [[ \${DBH_DOSBOX_COMMAND[0]} == flatpak && \${DBH_DOSBOX_COMMAND[5]} == com.dosbox_x.DOSBox-X ]]"
# Fetched pinned-fork build (build/dosbox-x/src/dosbox-x) is preferred
# over the historical default guess; explicit override beats both.
# Save/restore any real fetched tree at that path: the fake fixture
# must not destroy a maintainer's fetched DOSBox-X.
_fetched_backup=""
if [[ -e "$ROOT/build/dosbox-x" ]]; then
    _fetched_backup="$TMP/dosbox-x-real-backup"
    mv "$ROOT/build/dosbox-x" "$_fetched_backup"
fi
mkdir -p "$ROOT/build/dosbox-x/src"
printf '#!/bin/sh\nexit 0\n' > "$ROOT/build/dosbox-x/src/dosbox-x"
chmod +x "$ROOT/build/dosbox-x/src/dosbox-x"
check "fetched fork build preferred over default tree guess" \
    bash -c 'source "$1/lib/dosbox-harness.sh"; export DBH_PROJECT_ROOT="$1" DBH_DOSBOX_X_CACHE="$1/build/.test-no-cache"; unset DBH_DOSBOX F9X_DOSBOX DBH_DOSBOX_TREE_BUILD F9X_DOSBOX_TREE_BUILD; DBH_DOSBOX_HEADLESS=0 dbh_dosbox_command_init; [[ "${DBH_DOSBOX_COMMAND[0]}" == "$1/build/dosbox-x/src/dosbox-x" ]]' \
    _ "$ROOT"
check "explicit DBH_DOSBOX_TREE_BUILD wins over fetched build" \
    env -u DBH_DOSBOX -u F9X_DOSBOX DBH_DOSBOX_TREE_BUILD=/bin/true DBH_DOSBOX_HEADLESS=0 \
    bash -c "source '$ROOT/lib/dosbox-harness.sh'; dbh_dosbox_command_init; [[ \${DBH_DOSBOX_COMMAND[0]} == /bin/true ]]"
# Machine-shared cache (DBH_DOSBOX_X_CACHE): marker-matched cache wins
# over the per-project fetched build; a stale marker falls through.
mkdir -p "$TMP/dbx-cache/dosbox-x/src"
printf '#!/bin/sh\nexit 0\n' > "$TMP/dbx-cache/dosbox-x/src/dosbox-x"
chmod +x "$TMP/dbx-cache/dosbox-x/src/dosbox-x"
printf '%s\n' "$(sed -n 's/^DEP_COMMIT=//p' "$ROOT/deps/dosbox-x.pin" | head -n 1)" \
    > "$TMP/dbx-cache/dosbox-x/.pin-commit"
check "shared cache: marker-matched cache preferred over per-project build" \
    bash -c 'source "$1/lib/dosbox-harness.sh"; export DBH_PROJECT_ROOT="$1" DBH_DOSBOX_X_CACHE="$2"; unset DBH_DOSBOX F9X_DOSBOX DBH_DOSBOX_TREE_BUILD F9X_DOSBOX_TREE_BUILD; DBH_DOSBOX_HEADLESS=0 dbh_dosbox_command_init; [[ "${DBH_DOSBOX_COMMAND[0]}" == "$2/dosbox-x/src/dosbox-x" ]]' \
    _ "$ROOT" "$TMP/dbx-cache"
printf 'deadbeefdeadbeefdeadbeefdeadbeefdeadbeef\n' > "$TMP/dbx-cache/dosbox-x/.pin-commit"
check "shared cache: stale marker falls through to per-project build" \
    bash -c 'source "$1/lib/dosbox-harness.sh"; export DBH_PROJECT_ROOT="$1" DBH_DOSBOX_X_CACHE="$2"; unset DBH_DOSBOX F9X_DOSBOX DBH_DOSBOX_TREE_BUILD F9X_DOSBOX_TREE_BUILD; DBH_DOSBOX_HEADLESS=0 dbh_dosbox_command_init; [[ "${DBH_DOSBOX_COMMAND[0]}" == "$1/build/dosbox-x/src/dosbox-x" ]]' \
    _ "$ROOT" "$TMP/dbx-cache"
if [[ -x "$ROOT/../Dependency-Fetcher/tools/fetch-dep.sh" ]]; then
    check "fetch wrapper: default dest is the shared cache" \
        env DBH_DOSBOX_X_CACHE="$TMP/dbx-cache-empty" \
        bash -c '"$1/tools/fetch-dosbox-x.sh" --check-only 2>&1 | grep -Fq "$2/dosbox-x"' \
        _ "$ROOT" "$TMP/dbx-cache-empty"
else
    echo "ok - Dependency-Fetcher sibling absent, wrapper dest test skipped"
fi
rm -rf "$ROOT/build/dosbox-x"
if [[ -n "$_fetched_backup" ]]; then
    mv "$_fetched_backup" "$ROOT/build/dosbox-x"
fi

# Legacy names still work through the aliases.
check "f9x alias: is_patched honours F9X_EXCLUSIVE_OK=1" \
    bash -c "source '$ROOT/lib/dosbox-harness.sh'; F9X_EXCLUSIVE_OK=1 f9x_dosbox_is_patched"
check "outcome labels" \
    bash -c "source '$ROOT/lib/dosbox-harness.sh'; [[ \"\$(dbh_outcome_label 124)\" == *timeout* && \"\$(dbh_outcome_label 0)\" == 'clean exit' ]]"
check "exit status defaults to 0 with no statusfile" \
    bash -c "source '$ROOT/lib/dosbox-harness.sh'; [[ \"\$(dbh_exit_status)\" == 0 ]]"

# kill_session refuses our own session.
check_not "kill_session refuses own session" dbh_kill_session "$(dbh_stat_field $$ 4)"

# --- guest env lines + stamped staging -------------------------------------
check "guest env lines emit declared pairs only" \
    bash -c "source '$ROOT/lib/dosbox-harness.sh'; out=\"\$(DBH_GUEST_ENV='A=1 B= C=xyz' dbh_guest_env_lines)\"; [[ \"\$out\" == *'set A=1'* && \"\$out\" == *'set B='* && \"\$out\" == *'set C=xyz'* ]]"
check "guest env lines empty when unset" \
    bash -c "source '$ROOT/lib/dosbox-harness.sh'; [[ -z \"\$(dbh_guest_env_lines)\" ]]"
PP_PROJ="$TMP/pp-proj"
mkdir -p "$PP_PROJ/src" "$PP_PROJ/build"
printf 'src-v1\n' > "$PP_PROJ/src/main.txt"
printf 'exe-bytes\n' > "$PP_PROJ/build/app.EXE"
check "stage_exe stamps and stages fresh artifact" \
    bash -c "source '$ROOT/lib/dosbox-harness.sh'; pp_stamp_write_recorded '$PP_PROJ/build/app.EXE.stamp' '$PP_PROJ/build/app.EXE.inputs' '$PP_PROJ' file:src/main.txt >/dev/null && dbh_stage_exe app '$PP_PROJ/build/app.EXE' '$PP_PROJ/stage/APP.EXE' '$PP_PROJ/build/app.EXE.stamp' '$PP_PROJ/build/app.EXE.inputs' '$PP_PROJ' './build.sh' && cmp '$PP_PROJ/build/app.EXE' '$PP_PROJ/stage/APP.EXE'"
printf 'src-v2\n' > "$PP_PROJ/src/main.txt"
check_not "stage_exe refuses edited-since-build artifact" \
    bash -c "source '$ROOT/lib/dosbox-harness.sh'; dbh_stage_exe app '$PP_PROJ/build/app.EXE' '$PP_PROJ/stage2/APP.EXE' '$PP_PROJ/build/app.EXE.stamp' '$PP_PROJ/build/app.EXE.inputs' '$PP_PROJ' './build.sh'"
check "stage_exe allow-stale stages anyway" \
    bash -c "source '$ROOT/lib/dosbox-harness.sh'; PP_ALLOW_STALE=1 dbh_stage_exe app '$PP_PROJ/build/app.EXE' '$PP_PROJ/stage2/APP.EXE' '$PP_PROJ/build/app.EXE.stamp' '$PP_PROJ/build/app.EXE.inputs' '$PP_PROJ' './build.sh'"

# --- per-run environment manifest (docs/ENV-MANIFEST.md) ---------------------
MF_LIB="$ROOT/lib/dosbox-harness.sh"
MF_UNSETS='unset DBH_STAGE_ROOT F9X_STAGE_ROOT DBH_LOG_DIR F9X_LOG_DIR DBH_RUN_ID DBH_TRACE_NAME DBH_BATCH_NAME'
check "env manifest: run_setup writes [run] with resolved paths + header" \
    bash -c "source \"\$1\"; export DBH_PROJECT_ROOT=\"\$2\"; $MF_UNSETS; dbh_run_setup mf1; m=\"\$DBH_LOG_DIR/env-manifest.txt\"; [[ -f \"\$m\" ]] && grep -qx '\[run\]' \"\$m\" && grep -qx \"DBH_RUN_ID=\$DBH_RUN_ID\" \"\$m\" && grep -qx \"DBH_STAGE_ROOT=\$DBH_STAGE_ROOT\" \"\$m\" && grep -qx \"DBH_LOG_DIR=\$DBH_LOG_DIR\" \"\$m\" && grep -q \"^# dbh env manifest run_id=\$DBH_RUN_ID label=mf1 harness_fp=\" \"\$m\"" \
    _ "$MF_LIB" "$TMP/proj"
mkdir -p "$TMP/mf-stage"
check "env manifest: legacy F9X_STAGE_ROOT resolves canonical, owned=0" \
    bash -c "source \"\$1\"; export DBH_PROJECT_ROOT=\"\$2\"; unset DBH_STAGE_ROOT DBH_LOG_DIR F9X_LOG_DIR DBH_RUN_ID; export F9X_STAGE_ROOT=\"\$3\"; dbh_run_setup mf2; m=\"\$DBH_LOG_DIR/env-manifest.txt\"; grep -qx \"DBH_STAGE_ROOT=\$3\" \"\$m\" && grep -qx 'DBH_STAGE_OWNED=0' \"\$m\"" \
    _ "$MF_LIB" "$TMP/proj" "$TMP/mf-stage"
check "env manifest: DBH_ wins over legacy; launch defaults recorded" \
    bash -c "source \"\$1\"; export DBH_PROJECT_ROOT=\"\$2\"; $MF_UNSETS; export DBH_DOSBOX_CPUTYPE=386 F9X_DOSBOX_CPUTYPE=286 DBH_DOSBOX=/bin/true; dbh_run_setup mf3; dbh_dosbox_command_init; dbh_write_env_manifest launch; m=\"\$DBH_LOG_DIR/env-manifest.txt\"; grep -qx 'DBH_DOSBOX_CPUTYPE=386' \"\$m\" && grep -qx 'DBH_DOSBOX_CYCLES=max' \"\$m\" && grep -qx 'DBH_DOSBOX_MEMSIZE=64' \"\$m\" && grep -qx 'DBH_DOSBOX_CORE=auto' \"\$m\" && grep -qx 'DBH_DOSBOX_HEADLESS=1' \"\$m\" && grep -q 'DBH_DOSBOX=.*/bin/true' \"\$m\"" \
    _ "$MF_LIB" "$TMP/proj"
check "env manifest: unset no-default var is omitted, not '0'" \
    bash -c "source \"\$1\"; export DBH_PROJECT_ROOT=\"\$2\"; $MF_UNSETS; export DBH_DOSBOX=/bin/true; dbh_run_setup mf3b; dbh_dosbox_command_init; dbh_write_env_manifest launch; m=\"\$DBH_LOG_DIR/env-manifest.txt\"; grep -qx '\[launch\]' \"\$m\" && ! grep -q '^DBH_DOSBOX_CPUTYPE=' \"\$m\"" \
    _ "$MF_LIB" "$TMP/proj"
check "env manifest: guest-env pairs verbatim, FOO=0 preserved, undeclared absent" \
    bash -c "source \"\$1\"; export DBH_PROJECT_ROOT=\"\$2\"; $MF_UNSETS; export DBH_DOSBOX=/bin/true DBH_GUEST_ENV='FOO=0 BAR=baz'; dbh_run_setup mf4; dbh_dosbox_command_init; dbh_write_env_manifest launch; m=\"\$DBH_LOG_DIR/env-manifest.txt\"; grep -qx '\[guest-env\]' \"\$m\" && grep -qx 'FOO=0' \"\$m\" && grep -qx 'BAR=baz' \"\$m\" && ! grep -q '^UNDECLARED=' \"\$m\"" \
    _ "$MF_LIB" "$TMP/proj"
check "env manifest: newline in a value cannot forge a manifest line" \
    bash -c "source \"\$1\"; export DBH_PROJECT_ROOT=\"\$2\"; $MF_UNSETS; export DBH_DOSBOX=/bin/true; export DBH_DOSBOX_CPUTYPE=\$'evil\\nFORGED=1'; dbh_run_setup mf5; m=\"\$DBH_LOG_DIR/env-manifest.txt\"; dbh_dosbox_command_init; dbh_write_env_manifest launch; grep -qx 'DBH_DOSBOX_CPUTYPE=evilFORGED=1' \"\$m\" && ! grep -qx 'FORGED=1' \"\$m\"" \
    _ "$MF_LIB" "$TMP/proj"
check "env manifest: DBH_ENV_MANIFEST=0 writes nothing, setup still succeeds" \
    bash -c "source \"\$1\"; export DBH_PROJECT_ROOT=\"\$2\"; $MF_UNSETS; export DBH_ENV_MANIFEST=0; dbh_run_setup mf6; [[ ! -e \"\$DBH_LOG_DIR/env-manifest.txt\" ]]" \
    _ "$MF_LIB" "$TMP/proj"
check "env manifest: dbh_launch appends [launch] with resolved defaults" \
    bash -c "source \"\$1\"; export DBH_PROJECT_ROOT=\"\$2\"; $MF_UNSETS; export DBH_DOSBOX=/bin/true; dbh_run_setup mf7; dbh_launch \"\$DBH_LOG_DIR/dosbox-x.log\" -noconfig >/dev/null 2>&1; rc=\$?; dbh_cleanup; m=\"\$DBH_LOG_DIR/env-manifest.txt\"; [[ \$rc == 0 ]] && grep -qx '\[launch\]' \"\$m\" && grep -qx 'DBH_DOSBOX_CYCLES=max' \"\$m\" && grep -q 'DBH_DOSBOX=.*/bin/true' \"\$m\"" \
    _ "$MF_LIB" "$TMP/proj"
mkdir -p "$TMP/mf-rodir"
check "env manifest: unwritable log dir warns but setup+launch still succeed" \
    bash -c "source \"\$1\"; export DBH_PROJECT_ROOT=\"\$2\"; unset DBH_STAGE_ROOT F9X_STAGE_ROOT F9X_LOG_DIR DBH_RUN_ID; chmod 0555 \"\$3\"; export DBH_LOG_DIR=\"\$3\" DBH_DOSBOX=/bin/true; dbh_run_setup mf7w 2>\"\$2/mf7w.err\"; setup_rc=\$?; dbh_launch \"\$2/mf7w-dosbox.log\" -noconfig >>\"\$2/mf7w.err\" 2>&1; launch_rc=\$?; dbh_cleanup; chmod 0755 \"\$3\"; [[ \$setup_rc == 0 && \$launch_rc == 0 ]] && grep -q 'could not write env manifest' \"\$2/mf7w.err\"" \
    _ "$MF_LIB" "$TMP/proj" "$TMP/mf-rodir"
check "env manifest: launch var list in sync with README env table" \
    bash -c 'source "$1"; for spec in "${DBH_MANIFEST_LAUNCH_VAR_SPECS[@]}"; do suffix="${spec%%:*}"; grep -Fq "DBH_${suffix}" "$2/README.md" || { echo "missing DBH_${suffix} in README" >&2; exit 1; }; done' \
    _ "$MF_LIB" "$ROOT"

# --- DOSBox-X fork shared-cache auto-update ------------------------------------
ENS_PIN="$(sed -n 's/^DEP_COMMIT=//p' "$ROOT/deps/dosbox-x.pin" | head -n 1)"
cat > "$TMP/fake-fetcher.sh" <<EOF
#!/usr/bin/env bash
echo "fetched" >> "\$FAKE_FETCH_LOG"
[[ "\${FAKE_FETCH_FAIL:-0}" == 1 ]] && exit 1
dest=""
while (( \$# )); do
    case "\$1" in
        --dest) dest="\$2"; shift 2 ;;
        *) shift ;;
    esac
done
mkdir -p "\$dest/src"
printf '#!/bin/sh\\nexit 0\\n' > "\$dest/src/dosbox-x"
chmod +x "\$dest/src/dosbox-x"
printf '%s\\n' "$ENS_PIN" > "\$dest/.pin-commit"
EOF
chmod +x "$TMP/fake-fetcher.sh"
ENS_COMMON='source "$1"; export DBH_PROJECT_ROOT="$2" DBH_DOSBOX_X_CACHE="$3" DBH_DOSBOX_X_FETCHER="$4" FAKE_FETCH_LOG="$5"; unset DBH_DOSBOX F9X_DOSBOX DBH_DOSBOX_TREE_BUILD F9X_DOSBOX_TREE_BUILD DBH_HARNESS_ALWAYS_UPDATE DFETCH_ALWAYS_UPDATE'
check "fork ensure: always-update fetches+builds stale cache" \
    bash -c "$ENS_COMMON; export DBH_HARNESS_ALWAYS_UPDATE=1; dbh_ensure_dosbox_x_current; rc=\$?; [[ \$rc == 0 && -x \"\$3/dosbox-x/src/dosbox-x\" && -f \"\$5\" ]]" \
    _ "$MF_LIB" "$TMP/proj" "$TMP/ens1" "$TMP/fake-fetcher.sh" "$TMP/ens1.log"
check "fork ensure: always-update refuses when fetch/build fails" \
    env FAKE_FETCH_FAIL=1 \
    bash -c "$ENS_COMMON; export DBH_HARNESS_ALWAYS_UPDATE=1; dbh_ensure_dosbox_x_current; [[ \$? == 1 ]]" \
    _ "$MF_LIB" "$TMP/proj" "$TMP/ens2" "$TMP/fake-fetcher.sh" "$TMP/ens2.log"
check "fork ensure: stale cache without always-update notices and continues" \
    bash -c "$ENS_COMMON; dbh_ensure_dosbox_x_current; rc=\$?; [[ \$rc == 0 && ! -e \"\$5\" && ! -e \"\$3/dosbox-x/src/dosbox-x\" ]]" \
    _ "$MF_LIB" "$TMP/proj" "$TMP/ens3" "$TMP/fake-fetcher.sh" "$TMP/ens3.log"
check "fork ensure: explicit DBH_DOSBOX override skips update entirely" \
    bash -c "$ENS_COMMON; export DBH_DOSBOX=/bin/true DBH_HARNESS_ALWAYS_UPDATE=1; dbh_ensure_dosbox_x_current; rc=\$?; [[ \$rc == 0 && ! -e \"\$5\" ]]" \
    _ "$MF_LIB" "$TMP/proj" "$TMP/ens4" "$TMP/fake-fetcher.sh" "$TMP/ens4.log"
mkdir -p "$TMP/ens5/dosbox-x/src"
printf '#!/bin/sh\nexit 0\n' > "$TMP/ens5/dosbox-x/src/dosbox-x"
chmod +x "$TMP/ens5/dosbox-x/src/dosbox-x"
printf '%s\n' "$ENS_PIN" > "$TMP/ens5/dosbox-x/.pin-commit"
check "fork ensure: current cache is a no-op even with always-update" \
    bash -c "$ENS_COMMON; export DBH_HARNESS_ALWAYS_UPDATE=1; dbh_ensure_dosbox_x_current; rc=\$?; [[ \$rc == 0 && ! -e \"\$5\" ]]" \
    _ "$MF_LIB" "$TMP/proj" "$TMP/ens5" "$TMP/fake-fetcher.sh" "$TMP/ens5.log"

# --- timing notes (generalized gate instrumentation) ---------------------------
check "timing_note: appends kind/name/seconds.ms under DBH_LOG_DIR by default" \
    bash -c "source \"\$1\"; export DBH_PROJECT_ROOT=\"\$2\" DBH_LOG_DIR=\"\$3\"; unset DBH_TEST_TIMINGS; mkdir -p \"\$3\"; _t0=\$(date +%s%N); sleep 0.05; dbh_timing_note case 'my case' \"\$_t0\"; grep -Eq '^case my_case [0-9]+\\.[0-9]{3}\$' \"\$3/timings.txt\"" \
    _ "$MF_LIB" "$TMP/proj" "$TMP/tn1"
check "timing_note: DBH_TEST_TIMINGS overrides the default file" \
    bash -c "source \"\$1\"; export DBH_PROJECT_ROOT=\"\$2\" DBH_LOG_DIR=\"\$3\" DBH_TEST_TIMINGS=\"\$4\"; mkdir -p \"\$3\"; dbh_timing_note suite s1 \"\$(date +%s%N)\"; grep -Eq '^suite s1 [0-9]+\\.[0-9]{3}\$' \"\$4\" && [[ ! -e \"\$3/timings.txt\" ]]" \
    _ "$MF_LIB" "$TMP/proj" "$TMP/tn2" "$TMP/tn2-shared.txt"
check "timing_note: no log dir and no env is a silent no-op" \
    bash -c "source \"\$1\"; export DBH_PROJECT_ROOT=\"\$2\"; unset DBH_LOG_DIR DBH_TEST_TIMINGS; dbh_timing_note case x \"\$(date +%s%N)\"; [[ \$? == 0 ]]" \
    _ "$MF_LIB" "$TMP/proj"

# --- prepare lock (distinct from consumer build locks) ------------------------
PREP_LOCK_COMMON='source "$1"; export DBH_PROJECT_ROOT="$2"; unset DBH_PREPARE_LOCK F9X_PREPARE_LOCK _DBH_PREPARE_LOCK_FD8_HELD _DBH_PREPARE_LOCK_OWNER; _DBH_PREPARE_LOCK_HELD=0; _DBH_PREPARE_LOCK_DEPTH=0'
check "prepare lock: nested acquire/release is depth-tracked" \
    bash -c "$PREP_LOCK_COMMON; mkdir -p \"\$2\"; dbh_prepare_lock_acquire; dbh_prepare_lock_acquire; [[ \"\$_DBH_PREPARE_LOCK_DEPTH\" == 2 ]]; dbh_prepare_lock_release; [[ \"\$_DBH_PREPARE_LOCK_HELD\" == 1 ]]; dbh_prepare_lock_release; [[ \"\$_DBH_PREPARE_LOCK_HELD\" == 0 ]]" \
    _ "$MF_LIB" "$TMP/prep-lock-nested"
check "prepare lock: DBH_PREPARE_LOCK=0 disables acquisition" \
    bash -c "$PREP_LOCK_COMMON; export DBH_PREPARE_LOCK=0; mkdir -p \"\$2\"; dbh_prepare_lock_acquire; rc1=\$_DBH_PREPARE_LOCK_HELD; dbh_with_prepare_lock true; rc2=\$?; [[ \"\$rc1\" == 0 && \"\$rc2\" == 0 && ! -e \"\$2/build/.dbh-prepare.lock\" ]]" \
    _ "$MF_LIB" "$TMP/prep-lock-disabled"
check "prepare lock: consumer FD9 lock composes inside harness lock" \
    bash -c "$PREP_LOCK_COMMON; mkdir -p \"\$2\"; dbh_with_prepare_lock bash -c 'exec 9>\"\$1/build/.consumer-test.lock\"; flock -n 9 || exit 3; printf ok > \"\$1/consumer-lock.ok\"' _ \"\$2\"; rc=\$?; [[ \"\$rc\" == 0 && -f \"\$2/consumer-lock.ok\" && -f \"\$2/build/.dbh-prepare.lock\" ]]" \
    _ "$MF_LIB" "$TMP/prep-lock-consumer"

# --- run wall time -------------------------------------------------------------
if command -v python3 >/dev/null 2>&1; then
    cat > "$TMP/fake-dosbox-sleep" <<'EOF'
#!/usr/bin/env python3
import time
time.sleep(1)
EOF
    chmod +x "$TMP/fake-dosbox-sleep"
    check "perf: clean-exit summary records wall_seconds only" \
        bash -c "source \"\$1\"; export DBH_PROJECT_ROOT=\"\$2\"; $MF_UNSETS; export DBH_DOSBOX=\"\$3\"; dbh_run_setup perf1; dbh_launch \"\$DBH_LOG_DIR/dosbox-x.log\" -noconfig >/dev/null 2>&1; rc=\$?; dbh_wait_timeout 20; wrc=\$?; dbh_write_run_summary 20 0; dbh_cleanup; s=\"\$DBH_LOG_DIR/summary.txt\"; [[ \$rc == 0 && \$wrc == 0 ]] && awk -F= '/^wall_seconds=/{w=\$2} /^cpu_seconds=/{bad=1} /^peak_rss_kb=/{bad=1} END{exit !(w>=0.9 && w<15 && !bad)}' \"\$s\"" \
        _ "$MF_LIB" "$TMP/proj" "$TMP/fake-dosbox-sleep"
else
    echo "ok - python3 absent, perf sleep-fake test skipped"
fi
# --- FluidSynth routed through SDL by default ----------------------------------
cat > "$TMP/fake-dosbox-args" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$@" > "$FAKE_ARGS_OUT"
EOF
chmod +x "$TMP/fake-dosbox-args"
check "fluid: soundfont launch sets fluid.driver=sdl3 headless (SDL-routed)" \
    bash -c "source \"\$1\"; export DBH_PROJECT_ROOT=\"\$2\" FAKE_ARGS_OUT=\"\$4\"; $MF_UNSETS; unset DBH_FLUID_DRIVER F9X_FLUID_DRIVER; export DBH_DOSBOX=\"\$3\" DBH_DOSBOX_SF2=\"\$5\"; dbh_run_setup fl1; dbh_launch \"\$DBH_LOG_DIR/dosbox-x.log\" -noconfig >/dev/null 2>&1; rc=\$?; dbh_wait_timeout 10; dbh_cleanup; [[ \$rc == 0 ]] && grep -qx 'midi mididevice=fluidsynth' \"\$4\" && grep -qx 'midi fluid.driver=sdl3' \"\$4\"" \
    _ "$MF_LIB" "$TMP/proj" "$TMP/fake-dosbox-args" "$TMP/fl1.args" "$TMP/test.sf2"
check "fluid: interactive (headless=0) defaults to pulseaudio" \
    bash -c "source \"\$1\"; export DBH_PROJECT_ROOT=\"\$2\" FAKE_ARGS_OUT=\"\$4\"; $MF_UNSETS; unset DBH_FLUID_DRIVER F9X_FLUID_DRIVER; export DBH_DOSBOX=\"\$3\" DBH_DOSBOX_SF2=\"\$5\" DBH_DOSBOX_HEADLESS=0; dbh_run_setup fl2b; dbh_launch \"\$DBH_LOG_DIR/dosbox-x.log\" -noconfig >/dev/null 2>&1; rc=\$?; dbh_wait_timeout 10; dbh_cleanup; [[ \$rc == 0 ]] && grep -qx 'midi fluid.driver=pulseaudio' \"\$4\"" \
    _ "$MF_LIB" "$TMP/proj" "$TMP/fake-dosbox-args" "$TMP/fl2b.args" "$TMP/test.sf2"
check "fluid: DBH_FLUID_DRIVER=pulseaudio restores direct output" \
    bash -c "source \"\$1\"; export DBH_PROJECT_ROOT=\"\$2\" FAKE_ARGS_OUT=\"\$4\"; $MF_UNSETS; export DBH_DOSBOX=\"\$3\" DBH_DOSBOX_SF2=\"\$5\" DBH_FLUID_DRIVER=pulseaudio; dbh_run_setup fl2; dbh_launch \"\$DBH_LOG_DIR/dosbox-x.log\" -noconfig >/dev/null 2>&1; rc=\$?; dbh_wait_timeout 10; dbh_cleanup; [[ \$rc == 0 ]] && grep -qx 'midi fluid.driver=pulseaudio' \"\$4\"" \
    _ "$MF_LIB" "$TMP/proj" "$TMP/fake-dosbox-args" "$TMP/fl2.args" "$TMP/test.sf2"
check "fluid: no soundfont -> no fluid.driver set" \
    bash -c "source \"\$1\"; export DBH_PROJECT_ROOT=\"\$2\" FAKE_ARGS_OUT=\"\$4\"; $MF_UNSETS; unset DBH_DOSBOX_SF2; export DBH_DOSBOX=\"\$3\"; dbh_run_setup fl3; dbh_launch \"\$DBH_LOG_DIR/dosbox-x.log\" -noconfig >/dev/null 2>&1; rc=\$?; dbh_wait_timeout 10; dbh_cleanup; [[ \$rc == 0 ]] && ! grep -q 'fluid.driver' \"\$4\"" \
    _ "$MF_LIB" "$TMP/proj" "$TMP/fake-dosbox-args" "$TMP/fl3.args"

check "perf: summary without a launch omits perf fields" \
    bash -c "source \"\$1\"; export DBH_PROJECT_ROOT=\"\$2\" DBH_LOG_DIR=\"\$3\"; unset DBH_LAUNCH_START_NS; mkdir -p \"\$3\"; dbh_write_run_summary 1 0; ! grep -q '^wall_seconds=' \"\$3/summary.txt\"" \
    _ "$MF_LIB" "$TMP/proj" "$TMP/perf-nolaunch"

if (( fail )); then
    echo "test-lib: FAILURES" >&2
    exit 1
fi
echo "test-lib: all checks passed"
