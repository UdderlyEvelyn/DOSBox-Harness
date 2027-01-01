# Per-run environment manifest (`env-manifest.txt`)

Status: **implemented** (2027-01-01) in `lib/dosbox-harness.sh`
(`dbh_write_env_manifest`), proposed from the Free9x investigations.
`make check` and `make smoke` green, with tests pinning cases 1–8
below. Free9x-side adoption steps are listed at the end and are *not*
part of this change.

## Problem

Every launch is shaped by environment variables, but nothing in the
preserved run artifacts records what the harness actually resolved.
A saved log directory answers "what did the guest do?" (guest logs,
registry, summary, harness fingerprint) but not "what was this run
*told* to do?" — and the chain from shell to guest has several silent
divergence points, all observed in Free9x debugging (2027-01-01):

1. **Shell intent vs forwarded value.** Free9x's `debug-app.sh`
   forwards trace knobs with `${F9X_X:+SET F9X_X=1}`: any set value —
   including an intended `F9X_X=0` ("explicitly off") — collapses to
   `=1` in the guest DOS environment. The shell's intent is lost
   before the guest ever sees it, and nothing records either form.
2. **Intended but never forwarded.** A knob the operator sets in the
   shell env but that no runner's forward list mentions simply never
   arrives. `F9X_WRAP_TRACE=1` on a Storm run produced no wrap log;
   the trail ended at "the env var was set", with no artifact proving
   whether forwarding, loading, or the gate itself was at fault.
3. **Alias resolution is silent.** `DBH_*` wins over legacy `F9X_*`
   (see `dbh_env`). When both are set — easy in a long-lived shell —
   the losing value vanishes without a trace.
4. **Defaults are invisible.** `cycles=max`, `memsize=64`,
   `headless=1` etc. are applied inside `dbh_launch`; a reader of the
   log dir cannot tell an env override from the built-in default.

The general principle (Free9x learned it in the same investigation,
now its GUIDANCE rule 42 / cross-project INSTR-01): *the output that
ultimately consumes a setting should record what it resolved.* For
guest-side consumers that is the guest program's own startup log
(Free9x's kernel prints its DOS-visible `F9X_*` set; shims log gate
resolution once). For harness-consumed settings, the consumer is
this library — so the harness should write the manifest.

## Consumer classes (why one manifest location is not enough)

| Class | Examples | Recorded by |
|---|---|---|
| Host shell scripts | `DBH_SKIP_PREPARE`, consumer runner knobs (`F9X_SKIP_BUILD`) | runner's own log (consumer-owned) |
| **This harness lib** | `DBH_STAGE_ROOT`, `DBH_DOSBOX_HEADLESS`, `DBH_ALLOW_CONCURRENT`, `DBH_GUEST_ENV`, … | **this proposal** |
| Guest DOS programs | forwarded `SET` lines (`DBH_GUEST_ENV` pairs) | guest program's startup log (consumer-owned) |
| Guest DLLs | `F9X_WRAP_TRACE` read via `GetEnvironmentVariableA` | shim gate-once log (consumer-owned) |

This proposal covers only the harness-lib row, plus recording the
*declared* guest-env pairs verbatim (the harness is the one emitting
those `SET` lines via `dbh_guest_env_lines`, so it can prove what it
declared; whether the guest consumed them is the guest's own log's
job).

## Proposal

### Artifact

One new file per run: `$DBH_LOG_DIR/env-manifest.txt`, written by a
new lib function `dbh_write_env_manifest`. Plain `key=value` lines
under section headers, stable order, LF endings:

```
# dbh env manifest run_id=<run-id> label=<label> harness_fp=<fp>
[run]
DBH_RUN_ID=…
DBH_STAGE_ROOT=…
DBH_STAGE_OWNED=0|1
DBH_LOG_DIR=…
DBH_PROJECT_ROOT=…
DBH_TRACE_NAME=…
DBH_BATCH_NAME=…
[launch]
DBH_DOSBOX=…
DBH_DOSBOX_HEADLESS=1
DBH_DOSBOX_CYCLES=max
DBH_DOSBOX_MEMSIZE=64
DBH_ALLOW_CONCURRENT=…
[guest-env]
KEY=value
…
```

Rules:

- **Resolved-effective values, not raw env presence.** Record what
  the launch actually used (after alias resolution and defaults).
  Unset-with-default records the default (`DBH_DOSBOX_CYCLES=max`);
  a var with no default and no value is omitted entirely — unset
  must stay distinguishable from `KEY=0`, the same distinction
  `DBH_GUEST_ENV` already preserves for guest programs.
- **Guest-env pairs verbatim** from `DBH_GUEST_ENV`, one per line,
  in declaration order. This is the harness-side proof of what the
  RUN.BAT generation was told to emit.
- **Sanitize values:** strip CR/LF from every value (a value must
  never forge extra manifest lines). Values are otherwise literal.
- **Never fail a launch for the manifest** (AGENTS.md: no new
  launch-time failure modes). Write failure → warning on stderr,
  launch continues. Recording is always on unless disabled; there
  is no refusal gate.
- **Opt-out:** `DBH_ENV_MANIFEST=0` disables writing (for consumers
  with their own equivalent). Any other value (incl. unset) = on.
  No path-override knob in v1 — the path is derived from
  `DBH_LOG_DIR` like every other per-run artifact.

### Var list (single source)

The lib gains one enumerated list pairing each manifest var's
`dbh_env` suffixes (canonical + legacy) — e.g. `MEMSIZE DOSBOX_MEMSIZE`.
`dbh_write_env_manifest` resolves each through `dbh_env` so the
manifest can never drift from the resolution logic the launch
actually uses. Keep the README env table in sync with the same list
(add a `test-lib.sh` check that every listed var appears in the
README table, or generate — implementer's choice, but pin it).

Run section vars (resolved in `dbh_run_setup`): the exports it
already makes — `DBH_RUN_ID`, `DBH_RUN_KEY`/`LABEL`, `DBH_STAGE_ROOT`,
`DBH_STAGE_OWNED`, `DBH_LOG_DIR`, `DBH_PROJECT_ROOT`, base dirs,
`DBH_TRACE_NAME`, `DBH_BATCH_NAME`.

Launch section vars (resolved in `dbh_launch` /
`dbh_dosbox_command_init`): `DBH_DOSBOX` (resolved binary/command),
`DBH_DOSBOX_HEADLESS`, `DBH_DOSBOX_CYCLES`, `DBH_DOSBOX_MEMSIZE`,
`DBH_DOSBOX_CORE`, `DBH_DOSBOX_CPUTYPE`, `DBH_ALLOW_CONCURRENT`,
`DBH_REQUIRE_HARNESS_STAMP`, `DBH_CAPTURE_WAVE`, `DBH_MCP_PORT`,
`DBH_DOSBOX_EXTRA_SETS/ARGS` (sanitized; these are multi-line by
design — record with escaped `\n` or omit the raw value and record
`present=1`; implementer's call, pin it in tests).

### Call sites

- End of `dbh_run_setup`: write the `[run]` section (file created
  or truncated fresh for this run-id's log dir).
- `dbh_launch`, after `dbh_dosbox_command_init` and guard/stamp
  checks pass: append the `[launch]` section. If a launch is refused
  before that point, the `[run]` section alone still preserves what
  the run was told — a feature, not a gap.
- `run-parallel.sh` workers already get per-worker log dirs and env;
  each worker's manifest lands in its own log dir with no extra work.
  Verify in tests that the worker env contract (`DBH_STAGE_ROOT` etc.
  injected per worker) is what the manifest records.

### Alternatives considered

- **Fields in `summary.txt`** — rejected: summary is the *outcome*
  record, written at completion by `run-batch.sh`/traps; a run that
  dies before completion (the interesting case) would have no
  manifest. Input provenance belongs at launch time.
- **Append to a `harness.log`** — rejected: that filename is
  consumer-owned in practice (Free9x runners write their own
  `harness.log`); the harness must not hijack a consumer's artifact
  name. A dedicated per-run file cannot collide.
- **Echo to stderr at setup** — rejected: not persisted; AGENTS.md
  requires logs on disk under `build/`, run-id keyed.
- **Registry fields instead** — rejected: the registry format is a
  stable machine interface (`dosbox-<run-id>.run`); the manifest is
  a human/debug artifact and should be free to evolve.

## Tests (`tests/test-lib.sh` additions)

Pin at least:

1. `dbh_run_setup` creates `env-manifest.txt` in the log dir with
   `[run]` and the resolved `DBH_STAGE_ROOT`/`DBH_LOG_DIR`/`DBH_RUN_ID`.
2. Preset stage (`F9X_STAGE_ROOT` only, legacy spelling) resolves into
   the canonical `DBH_STAGE_ROOT=` line and records owned=0.
3. Both `DBH_X` and legacy `F9X_X` set → manifest shows the `DBH_`
   value (alias resolution proof).
4. `DBH_GUEST_ENV="FOO=0 BAR=baz"` → `[guest-env]` records both
   verbatim, `FOO=0` present as `=0` (not collapsed, not omitted);
   a var not declared is absent.
5. A value containing a newline cannot forge a second manifest line.
6. `DBH_ENV_MANIFEST=0` → no file written, setup still succeeds.
7. Launch section: with the fake-binary patterns the suite already
   uses, `dbh_launch` appends `[launch]` with the resolved dosbox
   command/defaults; manifest write failure (unwritable log dir?)
   warns but does not refuse the launch.
8. Parallel: `test-parallel.sh` worker log dirs each carry a
   manifest naming that worker's stage.

## Docs updates in this repo

- `README.md`: env-table row for `DBH_ENV_MANIFEST`.
- `docs/DESIGN.md`: mapping row (Free9x `RUN.BAT` trace-knob
  blindness → harness manifest), following the existing table style.
- `docs/HYGIENE.md`: one bullet under Logs — the manifest is
  launch-*input* provenance beside the fingerprint's launch-*code*
  provenance; preserve-before-delete already covers it (it lives in
  the log dir).

## Consumer adoption (follow-up, not this change)

Free9x (the motivating consumer), after re-pinning:

1. Bump pin (`tools/fetch-dosbox-harness.sh --update-pin`) to the
   manifest commit; run its gates.
2. `tools/debug-app.sh`: build its guest forwards as declared
   `DBH_GUEST_ENV` pairs **verbatim** (value preserved; unset
   omitted) instead of the collapsing `${F9X_X:+SET F9X_X=1}`
   pattern — or, minimally, keep its own RUN.BAT generation but
   also pass the same pairs as `DBH_GUEST_ENV` so the manifest
   records them. The former is preferred (one emission point).
3. Free9x-only remainder stays Free9x-side: kernel startup-env list
   drift check (getenv sites vs the printed list vs debug-app
   forwards) — the manifest does not replace guest-side logging.

## Acceptance / handoff checklist

- [x] `dbh_write_env_manifest` implemented per above; `make check` green.
- [x] `make smoke` green if a DOSBox-X binary is available.
- [x] README/DESIGN/HYGIENE updated; this file's status flipped to
      implemented (or the proposal section removed once landed).
- [x] Committed locally on this repo's main (consumers sync to
      committed HEAD only — see `docs/UPDATING.md`); never push.
- [ ] Notify the Free9x side with the commit id so it can re-pin.

## Open questions for the implementer

- Record defaults as resolved-at-launch (recommended above) — any
  var where raw-presence is more truthful? (`DBH_DOSBOX` word-split
  command with spaces is the awkward one; record verbatim after
  CR/LF sanitization.)
- `DBH_DOSBOX_EXTRA_SETS/ARGS`: verbatim-escaped vs `present=1`.
- Should `[run]` also record `DBH_JOBS*` when set by
  `run-parallel.sh`? (Cheap to include; keep the launch-section
  list above as the minimum.)
