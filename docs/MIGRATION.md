# Migrating a project (Free9x first) onto DOSBox-Harness

Nothing in Free9x depends on this project yet, and this project does
not depend on Free9x. Adoption is incremental because the expensive
parts of Free9x's runners are the *guest* logic (RUN.BAT tangles of
`F9X_*_TRACE` knobs, staging in `make-boot-image.sh`), which stays in
Free9x. What moves is the host machinery, via the alias bridge.

## The bridge

`lib/dosbox-harness.sh` accepts legacy names everywhere:

- **Env**: `DBH_FOO` wins; `F9X_FOO` is the fallback (e.g.
  `DBH_DOSBOX` ← `F9X_DOSBOX`, `DBH_ALLOW_CONCURRENT` ←
  `F9X_DOSBOX_ALLOW_CONCURRENT`, `DBH_KEEP_STAGE` ← `F9X_KEEP_STAGE`,
  `DBH_DOSBOX_*` ← `F9X_DOSBOX_*`, `DBH_MCP_PORT` ← `F9X_MCP_PORT`).
- **Functions**: `f9x_dosbox_launch/cleanup/alive/exit_status/
  install_traps/guard_concurrent/reap_orphans/detect_soundfont/
  is_patched/command_init/...` are aliases of the `dbh_*` functions.
- **Globals**: launch/cleanup keep the `F9X_DOSBOX_PID/PGID/SID/
  PIDFILE/STATUSFILE/REGISTRY/CAPTURE_DIR` mirrors in sync, and
  `dbh_run_setup` exports `F9X_STAGE_ROOT`/`F9X_LOG_DIR` alongside the
  `DBH_*` names. Registry files are format-compatible both ways
  (extra `run_id/label/stage` keys are ignored by old readers).

Two behaviours folded in from CFlat after the bridge was built:
the guard is now **per-stage** (`dbh_guard_concurrent [stage]` —
a live owner of a *different* stage no longer blocks, while
same-stage and unknown/legacy-stage launches still refuse), and
`dbh_write_run_summary TIMEOUT STATUS` writes the per-run
`summary.txt` (run-batch.sh calls it; other runners may adopt it
incrementally). For Free9x's shared-bootroot interactive runs the
recorded stage is `build/bootroot` on both sides, so protection
there is unchanged; per-run clone workers gain parallel launches
even without their existing `F9X_DOSBOX_ALLOW_CONCURRENT=1`
(belt-and-braces, harmless to keep during transition).

So the minimal Free9x adoption is a one-line change in the shim
consumers source — e.g. `tools/lib/dosbox-x.sh` could become:

```sh
# Compatibility shim: implementation lives in DOSBox-Harness.
source /path/to/DOSBox-Harness/lib/dosbox-harness.sh
: "${F9X_DOSBOX_RUN_DIR:=$DBH_RUN_DIR}"   # already mirrored; belt & braces
```

(or a symlink, if hardcoding the absolute path is acceptable — the
harness lib derives roots from `DBH_PROJECT_ROOT`, so set that to the
Free9x root before sourcing).

## Phased plan for Free9x

1. **Library swap (zero behavioural change).** Point
   `tools/lib/dosbox-x.sh` at the shim above; run `make check-dos`
   and a parallel regression batch. Registry behaviour is identical;
   new `.run` files gain the extra keys and the shared run-id suffix.
2. **Collapse the RUN_KEY blocks (mechanical).** In each
   `tools/run-*-test.sh`, replace the hand-copied
   stage/log-dir/ownership block with:

   ```sh
   source "$ROOT/tools/lib/dosbox-x.sh"   # or the harness lib directly
   dbh_run_setup "$(basename "$0" .sh)"
   STAGE="$DBH_STAGE_ROOT"; LOG_DIR="$DBH_LOG_DIR"
   ```
   The blocks' semantics are preserved by `dbh_run_setup` (preset
   `F9X_STAGE_ROOT`/`F9X_LOG_DIR` still honoured and still
   caller-owned). This deletes ~10 lines × ~64 files and makes the
   run-id shape consistent (new ids carry timestamp+random instead
   of bare pid — check no script parses `RUN_KEY` beyond using it as
   a path component; `debug-app.sh` and smoke use it only that way).
3. **Batch runner swap.** `run-dosbox-batch.sh` callers move to
   `tools/run-batch.sh` with `--stage/--path/--cd` replacing the
   hardcoded `C:\HX\BIN;C:\FREE9X` PATH and `\HX\BIN` cd. Free9x
   keeps wrapper scripts if its Makefile ergonomics prefer them.
4. **Parallel regression swap.** Replace the parallel half of
   `run-regression.sh` with `run-parallel.sh`:
   `--prepare-script` wrapping `build-dos.sh + make-boot-image.sh +
   strip-reloc.py`, `--stage-template build/bootroot`, workers =
   existing `run-*-test.sh` scripts. Two behavioural notes:
   `jobs=1` in the harness clones per fixture (Free9x's current
   `jobs=1` shares the bootroot) — keep Free9x's sequential path for
   `jobs=1` during transition, or accept the clone cost for
   consistency; and harness worker env adds `DBH_*` names *besides*
   the `F9X_*` mirrors existing workers already read.
5. **Docs.** Point `Free9x/docs/DOSBOX-HYGIENE.md` at
   `DOSBox-Harness/docs/HYGIENE.md` (or symlink it as the Projects
   root already does), keeping Free9x-only §9 notes (patched fork,
   breakpoint caveat) in Free9x.

`debug-app.sh` and `run-dosbox-smoke.sh` need no move: they keep
their Free9x-specific RUN.BAT generation and assertions, and just
source the harness lib for launch/wait/preserve (phase 1 covers
them). Their hand-rolled poll loops *can* later become
`dbh_wait_for_evidence` calls.

## For other projects

Source the lib, set `DBH_PROJECT_ROOT` to your project, and produce a
template stage however you like (a directory tree is the contract).
Use `tools/run-batch.sh` for one-off fixtures and
`tools/run-parallel.sh` for batches. Your build/stage step stays
yours; the harness only clones, mounts, waits, preserves and cleans
up. See `examples/` for the smallest working shape.
