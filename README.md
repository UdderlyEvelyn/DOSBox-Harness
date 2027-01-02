# DOSBox-Harness

Parallel-safe DOSBox-X staging and running for test suites, generalized
from the Free9x project (where this machinery was proven across ~64
per-fixture runners and a parallel regression batch).

**One run-id keys everything.** Each run mints a single id
(`<label>-<YYYYMMDD-HHMMSS>-<pid>-<random>`) and derives from it: the
per-run stage clone, the preserved log directory, the emulator
registry triplet (`.run`/`.pid`/`.status`), the wave-capture dir, the
worker's `TMPDIR`, and the DOS 8.3 guest trace/batch names.

## The rules it enforces

1. **One mount, one live session (per stage).** Every launch
   registers itself in `build/dosbox-runs/` with the stage it
   mounts. A new launch refuses to start only while a live session
   owns the *same* stage — staging underneath a live mount corrupts
   the guest's view of its files — so runs on distinct stage clones
   proceed in parallel with no opt-out. Unknown-stage launches and
   legacy registries without a recorded stage stay conservative
   (refuse on any live owner); `DBH_ALLOW_CONCURRENT=1` remains the
   explicit opt-out for genuinely shared mounts.
2. **Prepare once, clone per worker.** Parallel batches build/stage a
   shared template once, then give each worker a reflink clone
   (`cp -a --reflink=always`, plain-copy fallback). Workers never
   build or stage underneath each other.
3. **Logs are preserved; stages are not.** Guest logs are copied out
   of the stage into the run's log dir *before* the (possibly deleted)
   stage goes away, and `run-batch.sh` writes a per-run
   `summary.txt` there (run-id, stage, log, timeout, exit status,
   outcome, timestamps — triage a failure from the log dir alone).
   Parallel batches keep every worker log under
   `build/regression-work/<run-id>/<worker>/` forever; stage clones
   are deleted unless `--keep-work`. Orphan reaping deletes only
   registry/pid/status files — never logs.
4. **Session-scoped cleanup.** Each emulator runs in its own `setsid`
   session; cleanup signals only that session's process groups
   (TERM, grace, KILL), installs EXIT/INT/TERM/HUP traps, and refuses
   to signal its own session. Nothing is ever killed by process name.
   Owners are identified by PID **plus** `/proc` starttime, so a
   recycled PID can't cause a false kill.
5. **Harness provenance (Papers-Please).** Every launch records a
   content fingerprint of the harness's own `lib/`+`tools/` in its
   registry entry and run summary, so logs prove which harness code
   ran a session. Fingerprinting delegates to **Papers-Please**:
   a pinned copy is vendored at `lib/vendor/papers-please.sh`
   (fetch-deps style — `tools/fetch-papers-please.sh` verifies it
   against `deps/papers-please.pin`; bump with `--update-pin`),
   with `$DBH_PAPERS_PLEASE_LIB` / sibling-checkout probes ahead of
   an embedded byte-identical fallback, so the harness works
   standalone. Optionally, `make stamp` +
   `DBH_REQUIRE_HARNESS_STAMP=1` make launches refuse to run when the
   harness sources no longer match the stamp (`warn` = warning only).
6. **Headless by default.** Dummy SDL video *and* audio drivers (no
   display, no audio-device contention between parallel workers), no
   quit-confirmation popup, no unfocused-window throttling. Set
   `DBH_DOSBOX_HEADLESS=0` to watch.

## Quick start

```sh
make test                                   # unit + parallel tests (no emulator needed)
make smoke                                  # real DOSBox-X: single + parallel runs
make demo                                   # two hello workers on cloned stages

# One batch in an already-prepared stage:
tools/run-batch.sh --stage /path/to/stage \
    --command 'MYAPP.EXE > C:\OUT.TXT' \
    --path 'C:\HX\BIN;C:\APP' \
    --stop-marker 'ALL DONE' --timeout 60

# A parallel batch: locked prepare once, clone per worker, cap concurrency.
# (--jobs auto sizes from host CPUs/load/memory -- see dbh_auto_jobs)
tools/run-parallel.sh --jobs 4 \
    --prepare './tools/build.sh && ./tools/stage.sh' \
    --stage-template build/bootroot \
    --worker alpha=tests/run-alpha.sh \
    --worker beta=tests/run-beta.sh
# logs: build/regression-work/<run-id>/{prepare.log,<worker>/{test.log,logs/}}
```

The prepare phase is serialized by default with a harness-specific
lock at `<project>/build/.dbh-prepare.lock` (`DBH_PREPARE_LOCK=0`
disables; another value is a literal lock path). It is deliberately
distinct from consumer build locks such as Free9x's
`build/.build.lock`, so locks taken inside `--prepare` compose
instead of deadlocking. Workers run unlocked on their private clones.

Workers are ordinary scripts. Under `run-parallel.sh` they receive
`DBH_STAGE_ROOT` (their private clone), `DBH_LOG_DIR`, `DBH_WORKER_LABEL`,
`DBH_RUN_ID`, `DBH_ALLOW_CONCURRENT=1`, `DBH_SKIP_PREPARE=1` and a
private `TMPDIR` — see `examples/worker-hello.sh` for the pattern.
Without `--stage-template`, workers manage their own stages and the
runner only schedules/logs them.

## DOSBox-X binary (our fork, fetched by default)

The harness normally runs our DOSBox-X fork —
**<https://github.com/UdderlyEvelyn/dosbox-x>** — pinned via
Dependency-Fetcher (`deps/dosbox-x.pin`), so harness users get the
fork's fixes (e.g. the `sdl3` FluidSynth driver allowlisted for
headless-silent guest MIDI) without tracking a separate checkout:

```sh
tools/fetch-dosbox-x.sh            # fetch pinned source into the shared cache
tools/fetch-dosbox-x.sh --build    # ...and build it there (needs SDL2 +
                                   # FluidSynth dev libs, autotools)
make fetch-dosbox-x                # same fetch (no build)
```

The default fetch dest is the **machine-shared cache**
`${DBH_DOSBOX_X_CACHE:-~/.cache/dosbox-harness/dosbox-x}/dosbox-x` —
one fetched+built tree serves every harness checkout/consumer on the
machine and survives consumer vendor-tree syncs (which replace the
whole vendored harness). Binary probe order in `dbh_launch`:
`DBH_DOSBOX` → explicit `DBH_DOSBOX_TREE_BUILD` → shared cache (only
when its `.pin-commit` marker matches `deps/dosbox-x.pin`) →
per-harness `build/dosbox-x/` → legacy default guess
`~/Projects/dosbox-x/src/dosbox-x` → Flatpak. Env overrides always
win. After `--build`, `check` reports a tree-hash mismatch until
the next fetch restores the pristine source — expected, the probe
only needs the executable and the marker.

**Auto-update at launch** mirrors the harness's own consumer pattern
(Dependency-Fetcher `check-head`): `dbh_launch` first calls
`dbh_ensure_dosbox_x_current`. When the shared cache is stale/missing
relative to the pin, `DBH_HARNESS_ALWAYS_UPDATE=1` (or
`DFETCH_ALWAYS_UPDATE=1` — the same variables that upgrade harness
sync prompts) fetches+builds it automatically and refuses the launch
if that fails (sync-or-refuse); without it, a notice is printed and
the run continues with the fallback binary. Explicit `DBH_DOSBOX` /
`DBH_DOSBOX_TREE_BUILD` overrides skip the check entirely. A
once-per-process notice also fires when the sibling fork checkout's
HEAD has moved past the pin (the maintainer bump signal).

## Layout

| Path | What |
|---|---|
| `lib/dosbox-harness.sh` | Core: run-ids, stage clone/ownership, session registry/guard/reaping, launch with sane `-set` defaults, evidence waits, log preservation. Source it from your own runners (`dbh_*`). |
| `tools/run-batch.sh` | Generated-batch runner (successor to Free9x's `run-dosbox-batch.sh`). |
| `tools/run-parallel.sh` | Prepare-once + clone-per-worker parallel batch (successor to the parallel half of Free9x's `run-regression.sh`). |
| `tools/cleanup-runs.sh` | Reap orphaned sessions (dead owners only; logs preserved). |
| `tools/list-runs.sh` | Show registered runs: alive/dead, sid, stage, log. |
| `tools/stage-clone.sh` | CLI for the reflink-clone primitive. |
| `tools/fetch-dosbox-x.sh` | Fetch (and optionally build) the pinned DOSBox-X fork from `deps/dosbox-x.pin` into `build/dosbox-x/`. |
| `examples/` | Runnable hello demo (template stage + worker + driver). |
| `tests/` | `test-lib.sh` (unit), `test-parallel.sh` (fake workers), `smoke-dosbox.sh` (real DOSBox-X, skips without a binary). |
| `docs/DESIGN.md` | Preserved mechanisms: Free9x → harness mapping, invariants, failure modes. |
| `docs/MIGRATION.md` | Adopting this in Free9x (or other projects): env/function alias bridge, what stays project-specific, phased plan. |
| `docs/UPDATING.md` | How consuming projects update the harness: sibling-checkout pull (default) or pinned fetch, stamp-gate restamp, rollback, release procedure. |
| `docs/HYGIENE.md` | Generalized DOSBox-X hygiene rules distilled from Free9x's. |

## Configuration

All knobs are env vars; `DBH_*` names win and legacy `F9X_*` names are
honoured as fallbacks (so Free9x scripts keep working — see
`docs/MIGRATION.md`). The most used:

| Variable | Default | Meaning |
|---|---|---|
| `DBH_DOSBOX` | tree-build probe if present, else Flatpak | Binary (word-split, so `flatpak run …` works). |
| `DBH_DOSBOX_TREE_BUILD` | `~/Projects/dosbox-x/src/dosbox-x` | Default tree-build probe path (only used when `DBH_DOSBOX` is unset); point it at your own build or set `DBH_DOSBOX` directly. |
| `DBH_DOSBOX_X_CACHE` | `~/.cache/dosbox-harness/dosbox-x` | Machine-shared DOSBox-X fetch cache (see "DOSBox-X binary" above); `tools/fetch-dosbox-x.sh` defaults its dest to `<cache>/dosbox-x`. |
| `DBH_DOSBOX_HEADLESS` | `1` | `0` = real window/audio. |
| `DBH_PROJECT_ROOT` | derived from lib location | Root that owns `build/` (stage/logs/registry bases). Set this when sourcing from another project. |
| `DBH_RUN_DIR` | `<root>/build/dosbox-runs` | Session registry. |
| `DBH_STAGE_BASE` / `DBH_LOG_BASE` / `DBH_CAPTURE_BASE` / `DBH_WORK_BASE` | `<root>/build/{stage,logs,captures,regression-work}` | Per-run-id stores. |
| `DBH_ALLOW_CONCURRENT` | unset | `1` = opt out of the per-stage guard (genuinely shared mounts only; distinct stage clones need no opt-out). |
| `DBH_REQUIRE_HARNESS_STAMP` | unset | `1` = refuse launches when the harness fingerprint differs from `build/.harness-fingerprint` (stamp via `make stamp`); `warn` = warn only. Provenance recording is always on. |
| `DBH_PAPERS_PLEASE_LIB` | sibling probe | Explicit path to Papers-Please's `lib/papers-please.sh`; unset probes `../Papers-Please` beside harness/project, then embedded fallback. |
| `DBH_HARNESS_ALWAYS_UPDATE` | unset | Consumer convention (honoured by the consumer's fetch wrapper, e.g. CFlat's): `1` = per-attempt HEAD check performs a real sync to stable HEAD instead of only prompting; sync failure refuses the run. |
| `DBH_JOBS` | `auto` | Default `--jobs` for `run-parallel.sh` (host-sized via `dbh_auto_jobs`); an integer pins concurrency. |
| `DBH_JOBS_MAX` / `DBH_JOBS_RESERVE_CPUS` / `DBH_JOB_MEM_MB` / `DBH_JOB_MEM_OVERHEAD_MB` | `8` / `1` / unset / `192` | Auto sizing knobs: cap, CPUs kept free for the host, explicit per-instance memory estimate (else guest memsize + overhead). |
| `DBH_KEEP_STAGE` | unset | `1` = never delete an owned stage. |
| `DBH_DOSBOX_CYCLES` / `DBH_DOSBOX_MEMSIZE` / `DBH_DOSBOX_CORE` / `DBH_DOSBOX_CPUTYPE` | `max` / `64` / `auto` / unset | Emulator `-set` defaults. |
| `DBH_DOSBOX_XVFB` | unset | `1` = wrap the launch in a private `xvfb-run` (no dummy-driver injection; never implies `:0`/`:1`). |
| `DBH_CAPTURE_WAVE=1` | unset | Mixer wave capture into a per-run dir; FLAC-compressed on cleanup. |
| `DBH_FLUID_DRIVER` | `sdl3` headless, else `pulseaudio` (when FluidSynth enabled) | FluidSynth audio driver (`-set midi fluid.driver=…`): `sdl3` routes guest MIDI through SDL (silent under the headless dummy drivers); `pulseaudio` is DOSBox-X's direct-PipeWire output (upstream Linux default, also the interactive default here). Bundled-fluidsynth DOSBox-X builds register `sdl2` instead of `sdl3` — override with `DBH_FLUID_DRIVER=sdl2`. |
| `DBH_MCP_PORT` | unset | DOSBox-X MCP/debug server port. |
| `DBH_DOSBOX_EXTRA_SETS` / `DBH_DOSBOX_EXTRA_ARGS` | unset | Newline-separated extra `-set` lines / raw args for `dbh_launch` (recorded as `present=1` in the env manifest). |
| `DBH_ENV_MANIFEST` | on | `0` disables the per-run `env-manifest.txt` in the log dir (resolved harness env + declared guest-env pairs; see `docs/ENV-MANIFEST.md`). Any other value, incl. unset, means on. |
| `DBH_TEST_TIMINGS` | unset | Shared timings file for `dbh_timing_note` (`kind name seconds` per line, millisecond precision); unset = per-log-dir `timings.txt`. `run-parallel.sh` aggregates worker timing notes onto its `perf.txt` slowest-cases section. |
| `DBH_PREPARE_LOCK` | `<project>/build/.dbh-prepare.lock` | `run-parallel.sh` prepare-phase lock path; `0` disables. Deliberately distinct from consumer build locks (e.g. Free9x's `build/.build.lock`) so nested consumer locks compose instead of deadlocking. |

## Maintainer contract

Consuming projects vendor this harness at a pinned commit and
advance the pin by syncing to committed HEAD at gate entry, so:

- **`main` HEAD is always green.** Never commit to `main` with a
  failing `make check` or smoke test. Consumers trust HEAD as
  tested code (their fetch script re-validates with a staged
  `make check` as a backstop, but the contract is the maintainer's).
- **Interfaces are stable:** `lib/`+`tools/` paths, `DBH_*` env
  names (legacy `F9X_*` aliases kept), registry/summary formats
  (additive fields only). Breaking changes need a major version
  bump and a MIGRATION note.
- **Uncommitted work is never consumer-visible by default** —
  sync fetches committed HEAD only (`git archive`), never the
  worktree. Live-sibling sourcing remains an explicit development
  override (`DBH_HARNESS_ROOT`), never the consumer default.
- **Bundled dependencies travel with the pin:** a Papers-Please
  bump is `tools/fetch-papers-please.sh --update-pin` + commit
  (manifest + vendored file together), verified by
  `make fetch-papers-please`.

Full update/rollback procedures: `docs/UPDATING.md`.

## Name

`DOSBox-Harness` (this directory) over the more literal
`DOSBox-X-Harness`: the default `-set` keys and Flatpak id are
DOSBox-X-specific, but the harness takes any binary via `DBH_DOSBOX`
and the shorter name is the stable umbrella for sibling projects.
Renaming now would be cheap if you prefer the literal name.

## Provenance

Generalized from Free9x's `tools/lib/dosbox-x.sh`,
`tools/run-dosbox-batch.sh`, `tools/run-regression.sh`,
`tools/cleanup-dosbox-runs.sh`, `tools/debug-app.sh` /
`tools/run-dosbox-smoke.sh` (wait + preserve patterns) and the
`RUN_KEY` block repeated in its test runners. Free9x remains
recoverable history; nothing here depends on Free9x and Free9x does
not depend on this yet — `docs/MIGRATION.md` describes adopting it.
