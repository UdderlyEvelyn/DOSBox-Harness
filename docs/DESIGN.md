# Design: what was preserved from Free9x, and why

This project is a generalization, not a rewrite. Every mechanism below
was load-bearing in Free9x (several failures were incidents — see
`Free9x/docs/DOSBOX-HYGIENE.md`); each is preserved with its rationale
and given a project-neutral form. Project-specific guest logic
(Free9x's `RUN.BAT` trace knobs, HDPMI/HX staging in
`make-boot-image.sh`, the patched-fork requirement) deliberately did
**not** move — the harness owns host-side process/filesystem
mechanics, consumers own their guest trees.

## Free9x → DOSBox-Harness mapping

| Free9x mechanism | Harness form |
|---|---|
| `tools/lib/dosbox-x.sh`: `f9x_dosbox_launch/cleanup/install_traps/alive/exit_status`, stat-field/session-pgid helpers, `kill_session` | `lib/dosbox-harness.sh`: `dbh_launch/cleanup/install_traps/alive/exit_status`, `dbh_stat_field/session_pgids/kill_session` (+ `f9x_*` aliases) |
| Registry `build/dosbox-runs/dosbox-<pid>-<rand>.{run,pid,status}` with `owner_pid/owner_start/pid/pgid/sid/pidfile/statusfile/log` | Same dir/format, one run-id suffix for the triplet (`dosbox-<run-id>.{run,pid,status}`), plus `run_id/label/stage` fields. Legacy readers ignore unknown keys; legacy files parse unchanged. Registry written via temp+rename so concurrent readers never see a partial file. |
| `f9x_dosbox_guard_concurrent` + `F9X_DOSBOX_ALLOW_CONCURRENT` | `dbh_guard_concurrent [stage]` + `DBH_ALLOW_CONCURRENT` (both legacy names honoured), **per-stage** semantics folded in from CFlat's `test-dosbox.sh`: refuse only a live owner of the same stage; distinct clones run parallel without opt-out; unknown/legacy stages stay conservative. |
| CFlat `test-dosbox.sh` per-run `summary.txt` (name/stage/memsize/timeout/exit_status/finished, written in its cleanup trap) | `dbh_write_run_summary TIMEOUT STATUS [k=v...]` → `<log-dir>/summary.txt` (registry-style fields plus outcome), written by `run-batch.sh` on completion and from its signal trap; atomic temp+rename like the registry. Additive `wall_seconds` field (launch stamp to first observed finish) — wall time only by decision: DOSBox-X exposes no host CPU/memory accounting, and its internal counters measure emulated time, which `cycles=max` decouples from wall time. `run-parallel.sh` aggregates suite wall times into `<work>/perf.txt`. |
| Papers-Please build-staleness guard (stamp-on-success / check-at-gate, sibling project) | Harness self-fingerprinting: `dbh_harness_fingerprint` over `dir:lib dir:tools` recorded as `harness_fp` (+ `papers_please=loaded:…\|embedded-fallback`) in registry and summary; `dbh_stamp_harness`/`dbh_check_harness_stamp` + `tools/stamp-harness.sh`; `DBH_REQUIRE_HARNESS_STAMP=1\|warn` gates launches. See "Dependency shape" below. |
| CFlat gate timing instrumentation (`timed_note` copied in test.sh + test-common.sh: kind/name/seconds to `timings.txt`, slowest-20 + gate wall printed at end) | `dbh_timing_note` lib helper (millisecond precision, whitespace-sanitized names, `DBH_TEST_TIMINGS` shared-file override else per-log-dir `timings.txt`) + `run-parallel.sh` slowest-cases aggregation into `perf.txt` (top 20 across worker logs, top 5 on console). CFlat's Watcom `-od` smoke knob stays consumer-side (guest toolchain); its measure-first/build-vs-run-dominated lesson is in `HYGIENE.md`. |
| CFlat `test-dosbox.sh` per-variable `-c "set CFLAT_*=…"` launch lines (one pre-batch command slot each; DOSBox-X dies before RUN.BAT at ~13) | `DBH_GUEST_ENV` + `dbh_guest_env_lines`: whitespace-separated `KEY=VALUE` pairs emitted as RUN.BAT `SET` lines. Only declared pairs are emitted — unset means the guest program's own default/auto, which programs that distinguish unset from `KEY=0` require. |
| Free9x `debug-app.sh` RUN.BAT trace-knob blindness: shell intent (`F9X_X=0`) collapses to `SET F9X_X=1`, unforwarded knobs leave no trail, alias losers and defaults vanish (GUIDANCE rule 42: the consuming output records what it resolved) | Per-run `env-manifest.txt` (`dbh_write_env_manifest`): resolved-effective harness env in `[run]`/`[launch]` sections (via `dbh_env`, so the manifest cannot drift from launch resolution) plus declared guest-env pairs verbatim — launch-*input* provenance beside the fingerprint's launch-*code* provenance. Guest-side consumption stays in the guest program's own startup log. See `docs/ENV-MANIFEST.md`. |
| CFlat wrapper staging `build/hx/<name>.EXE` unverified (stale or wrong-flavor binaries silently staged; PP recorded-items stamps added upstream in Papers-Please for this) | `dbh_stage_exe LABEL SRC DEST STAMP INPUTS ROOT HINT`: recomputes the recorded fingerprint (`pp_require_recorded`), refuses stale artifacts (`PP_ALLOW_STALE=1` downgrades), then copies. Degrades to a warned plain copy when PP is not loaded. Input declaration stays consumer-owned (the builder's sidecar). |
| `f9x_dosbox_reap_orphans` / `tools/cleanup-dosbox-runs.sh` | `dbh_reap_orphans` / `tools/cleanup-runs.sh` (+ `list-runs.sh`). |
| `RUN_KEY="$(basename "$0" .sh)-$$"` block copied into ~64 runners: `build/stage/$RUN_KEY` (owned, deleted unless `F9X_KEEP_STAGE`), `build/logs/$RUN_KEY` (kept) | `dbh_run_setup <label>`: mints one run-id, derives stage/log dirs and exports both `DBH_*` and `F9X_*` mirrors. Ownership rule preserved (preset stage outside the stage base is caller-owned, never deleted) and hardened (cleanup refuses paths outside harness bases). |
| Guest `T<$$>` trace / `B<$$.BAT>` names in smoke/batch runners | Minted by `dbh_run_setup` (`DBH_TRACE_NAME`/`DBH_BATCH_NAME`), always 8.3. Uniqueness is *within the mounted stage*, which the guard guarantees has one live session. |
| `run-regression.sh` parallel half: guard → prepare once → reflink-clone bootroot per fixture → bounded concurrency → per-fixture `test.log` under `build/regression-work/<date>-<pid>/`, stage deleted, logs kept | `tools/run-parallel.sh`: same shape, generalized inputs (`--prepare`/`--prepare-script`, `--stage-template`, `--worker LABEL=SCRIPT`), run-id work root, worker env contract. `jobs=1` uses the same clone machinery sequentially (Free9x keeps its shared-bootroot sequential path until migrated). `--jobs auto` (new) sizes concurrency from host resources via `dbh_auto_jobs`: usable CPUs (reserve + load-adjusted) × memory cap (`MemAvailable` ÷ guest-memsize-plus-overhead, measured ~176 MiB RSS at the 64 MiB default), clamped to `DBH_JOBS_MAX` (8). The shared prepare phase is serialized by `dbh_with_prepare_lock` on `$DBH_PROJECT_ROOT/build/.dbh-prepare.lock` (generalized from the Free9x #407 incident; distinct from consumer build locks such as Free9x's `build/.build.lock`, so consumer locks inside `--prepare` compose instead of self-deadlocking). Workers run unlocked on private clones. |
| `run-dosbox-batch.sh`: generated batch, `--env/--stop-marker/--timeout`, status mapping (evidence=0, timeout=124, else recorded status) | `tools/run-batch.sh`: same CLI/semantics plus `--stage/--label/--mount/--path/--cd/--set/--keep-stage`. Stage *production* is the caller's job; the harness never invokes a project build. |
| Hand-rolled poll loops in batch/smoke/debug-app (wait for alive, markers, or deadline; evidence-complete early stop) | `dbh_wait_for_evidence` (rc 0 markers / 1 timeout / 2 ended) and `dbh_wait_timeout`. Callers keep their own status policy (debug-app's "evidence still exits 124" is a consumer choice). |
| `debug-app.sh` copying `FREE9X.LOG`/`F9XOUT.TXT`/`F9XCRT.LOG` to the log dir before stage cleanup | `dbh_preserve_logs` (same defaults + trace), called before cleanup in `run-batch.sh`'s composed trap. Rule: **preserve first, delete after**. |
| Wave capture in `build/captures/<pid>-<rand>`, FLAC after emulator death | Per-run-id capture dir (`build/captures/<run-id>`), same post-mortem FLAC step in `dbh_cleanup`. |
| Soundfont detection for FluidSynth MIDI | `dbh_detect_soundfont` (same candidate list; `DBH_SOUNDFONT`/`F9X_SOUNDFONT`). |
| Headless dummy SDL video (+audio) injection, Flatpak `--env` placement | `dbh_dosbox_command_init`, unchanged logic. |
| `-set` defaults: memsize/cycles/core, quit-warning off, throttle off, sb16, MCP, cputype, MCB repair, kb integration | `dbh_launch`, same defaults, same env overrides (+ legacy names), plus `DBH_DOSBOX_EXTRA_SETS/ARGS`. FluidSynth (when a soundfont is enabled) defaults to `fluid.driver=sdl3` when headless (`pulseaudio` interactive, `DBH_FLUID_DRIVER` overrides): upstream's handler otherwise creates its own PulseAudio driver bypassing the headless dummy SDL driver, making guest MIDI audible in automated runs. (`sdl3` needs DOSBox-X's fluid-driver allowlist to include it — our fork does; bundled-fluidsynth builds register `sdl2` instead.) |
| `f9x_dosbox_is_patched` (nested-EXEC capability gate for Free9x's ADR 0014) | `dbh_dosbox_is_patched_for_nested_exec`: a generic capability probe; consumers decide what it gates. |
| `docs/DOSBOX-HYGIENE.md` (cross-project rules) | `docs/HYGIENE.md`, distilled. Free9x's file stays canonical until Free9x adopts this project. |

## Dependency shape: Papers-Please as library

Options considered for letting the harness leverage Papers-Please:

| Option | Shape | Verdict |
|---|---|---|
| A. Sibling source (chosen) | Source `../Papers-Please/lib/papers-please.sh` when present (`$DBH_PAPERS_PLEASE_LIB` override, then harness-sibling, then project-sibling probes) | Single source of truth, zero install, matches this workspace's sibling-checkout layout (cf. CFlat → DOSBox-Harness). Bash libraries are sourced, not linked — no retooling needed. |
| B. Vendor a pinned copy (fetch-deps style) | Commit `papers-please.sh` into `lib/vendor/`, acquired by `tools/fetch-papers-please.sh` from the pinned commit (sibling git repo via `git show`, or the published `PP_URL` via curl) with SHA-256 verification against `deps/papers-please.pin`; bump deliberately with `--update-pin` | **Implemented as the in-repo default** (load order: `$DBH_PAPERS_PLEASE_LIB` → vendored pin → sibling probes → embedded fallback). Drift is controlled by the pin: the vendored file's hash must match the manifest (tested), so it cannot silently diverge from the pinned upstream commit. |
| C. Installable tool | Retool Papers-Please as an installed binary/package the harness shells out to | Clean versioning, but real retooling + a distribution story for a shell library; disproportionate while consumers are sibling checkouts. Revisit if the harness ever ships standalone. |
| D. Embed minimal subset | Duplicate just the fingerprint core (~40 lines) in `dbh` | Zero coupling, but duplicate algorithm to keep in sync. |

**Implemented: B' (fetch-deps vendored pin) + A probes + D-lite
fallback.** The vendored pinned copy is the default load path;
sibling probes remain for development against an unpublished
Papers-Please HEAD; D is a fallback only —
if no Papers-Please library is found, an embedded implementation of
the identical `dir:`/`file:`/`glob:` spec and hashing produces
identical fingerprints (pinned by a loaded-vs-fallback equivalence
test on a simulated harness tree), so provenance recording and the
stamp gate work in a standalone clone either way, and `papers_please=`
in registry/summary says which path ran. The fallback is deliberately
private (`_dbh_fallback_fingerprint`); the public mechanism remains
Papers-Please's.

## DOSBox-X binary: our fork as a pinned fetch

The emulator binary itself is a dependency like Papers-Please: our
fork, <https://github.com/UdderlyEvelyn/dosbox-x>, is pinned in
`deps/dosbox-x.pin` (Dependency-Fetcher tree mode) and fetched/built
with `tools/fetch-dosbox-x.sh [--build]`. The wrapper's default dest
is a **machine-shared cache**
(`${DBH_DOSBOX_X_CACHE:-~/.cache/dosbox-harness/dosbox-x}/dosbox-x`),
not the manifest's per-harness `build/dosbox-x/`: one fetched+built
tree serves every harness checkout/consumer on the machine, is built
once per pin commit, and survives consumer vendor-tree syncs (which
replace the whole vendored harness and would wipe a per-project
fetched build). `dbh_probe_tree_binary` prefers an explicit
`DBH_DOSBOX_TREE_BUILD`, then the shared cache (only when its
`.pin-commit` marker matches the pin — a stale cache from another
commit is skipped, never silently used), then a per-harness fetched
build, then the historical sibling-tree guess; `DBH_DOSBOX` outranks
all of these, so consumers always keep an override path (e.g.
Flatpak or a distro build) when they don't want the fork.
Fetching/building is explicit maintainer work — never a launch-time
side effect (no new launch failure modes). The fork pin exists so
harness users automatically get fixes that belong in the emulator
(currently: `fluid.driver` accepts `sdl2`/`sdl3`, enabling the
headless-silent SDL-routed FluidSynth described above). Bump the pin
deliberately: commit the fork fix, re-pin, green gates, commit
harness HEAD.

**Auto-update mirrors the consumer harness pattern.**
`dbh_ensure_dosbox_x_current` runs at the top of `dbh_launch` (and
may be called explicitly at consumer gate entries): fast-path when
the shared-cache marker matches the pin; otherwise, under
`DBH_HARNESS_ALWAYS_UPDATE=1`/`DFETCH_ALWAYS_UPDATE=1` (the same
variables that upgrade Dependency-Fetcher `check-head` prompts to
syncs), it fetches+builds the pinned fork into the shared cache
under an flock (parallel workers re-check inside the lock and find
it current) and refuses the launch if the update fails —
sync-or-refuse, exactly like consumer harness updates. Without the
variable it prints a notice and continues with the fallback binary.
Explicit `DBH_DOSBOX`/`DBH_DOSBOX_TREE_BUILD` overrides skip the
check entirely: a user's chosen binary source is never second-guessed.
A fork HEAD ahead of the pin produces a once-per-process notice
(maintainer bump signal); launches never rewrite the pin.

## Run-id scheme

```
<label>-<YYYYMMDD-HHMMSS>-<pid>-<random>
run-batch-20261229-202656-98339-5085
parallel-20261229-202701-102649-23874        (a parallel batch)
hello-a/<that batch>/…                       (per-worker dirs under it)
```

- The date+pid prefix is Free9x's regression `run_id` form: sortable,
  unique among live processes. The label says who minted it; the
  random suffix covers PID reuse within the same second.
- **Everything** a run creates is named by it: stage clone
  (`stage/<run-id>`), logs (`logs/<run-id>/`), registry triplet
  (`dosbox-runs/dosbox-<run-id>.{run,pid,status}`), captures
  (`captures/<run-id>`), parallel work root
  (`regression-work/<run-id>/<worker>/…`). Debugging a failure starts
  from the run-id printed by every tool (`run_id=…` line) and finds
  all of its artifacts by glob — no tribal path knowledge.
- Guest-visible names are the one exception to embedding the run-id:
  DOS 8.3 allows 8 chars, so trace/batch names use pid+random tokens
  unique within the cloned stage.

## Invariants (the load-bearing ones)

1. **One mount, one live session (per stage).** The registry is
   the lock — no lockfile. `dbh_launch` reaps orphans, then guards
   the requested stage (same-stage live owner refuses; distinct
   stages proceed; unknown/legacy stages refuse conservatively),
   then launches. It also records the harness fingerprint
   (`harness_fp`, via Papers-Please or the embedded fallback) in
   the registry/summary, and optionally refuses when
   `DBH_REQUIRE_HARNESS_STAMP=1` and the stamp is missing/stale.
2. **Never stage under a live mount.** Prepare happens once, before
   workers launch, after a cross-project guard check; workers only
   ever touch their own clones.
3. **Preserve before delete.** Stage deletion (owned-stage cleanup,
   per-worker clone cleanup) happens only after guest logs have been
   copied to the run's log dir. Reaping never touches logs.
4. **Session-scoped signals only.** `setsid` per launch; cleanup
   enumerates the session's process groups from `/proc` and signals
   only those, refusing its own session. No `pkill` by name, ever.
5. **Owner identity = PID + starttime.** `/proc/<pid>/stat` field 20.
   A recycled PID reads as dead, so neither the guard nor the reaper
   can be fooled into blocking on — or killing — an unrelated process.
6. **Headless unless asked.** Dummy video/audio, quit-warning off,
   throttle off. Display policy for humans is in `HYGIENE.md`.
7. **Logs on disk, keyed by run-id.** Default bases live in the
   project `build/` tree (not tmpfs `/tmp`, which dies on reboot and
   would RAM-fill with multi-GB emulator logs).

## Failure modes worth knowing

- **Killed harness script (SIGKILL)**: traps can't run; the session
  and registry remain. Next launch reaps it (dead owner) and the
  guard clears. `tools/cleanup-runs.sh` does this on demand.
- **Killed harness script's PID recycled**: starttime mismatch reads
  as dead owner → reaped normally. Safe direction.
- **Guest hangs**: timeout path returns 124, cleanup kills only that
  session; trace/log are already preserved. Evidence-complete stop
  (`--stop-marker`) ends hung-but-done hosts early without burning
  the full timeout.
- **Two projects sharing a `DBH_PROJECT_ROOT`** share one registry —
  that's intended (the guard is then cross-project). Point
  `DBH_PROJECT_ROOT`/`DBH_RUN_DIR` per project to isolate.
- **Reflink unsupported**: clone falls back to `cp -a`; slower, same
  semantics.
- **Flatpak vs tree binary**: the command builder handles both;
  `DBH_DOSBOX` word-splitting means paths with spaces need a wrapper
  script (same limitation as Free9x).
