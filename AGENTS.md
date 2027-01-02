# AGENTS.md — DOSBox-Harness

Generalized from Free9x's parallel DOSBox-X staging/running machinery.
Read `README.md` (rules + quick start) and `docs/DESIGN.md`
(preserved-mechanism mapping and invariants) before changing the lib.

## Standing rules

- **One mount, one live session (per stage).** Never build or stage
  under a live mount; the registry guard (`dbh_guard_concurrent`)
  refuses a same-stage live owner because doing so corrupted guest
  views in Free9x. Parallel work = prepare once, clone per worker;
  distinct stages run concurrently, unknown/legacy stages refuse
  conservatively, and `DBH_ALLOW_CONCURRENT=1` stays the explicit
  opt-out for genuinely shared mounts.
- **Keep the prepare lock distinct from consumer build locks.** The
  harness prepare lock is `build/.dbh-prepare.lock`; never reuse a
  consumer lock filename (e.g. Free9x's `build/.build.lock`) — shared
  names self-deadlock when consumer scripts lock inside `--prepare`.
  The harness lock serializes harness prepare invocations only and
  does not replace consumer-side build locks.
- **Preserve before delete.** Copy guest logs out of a stage into the
  run-id log dir before deleting the stage. Reaping removes
  registry/pid/status only — never logs.
- **HEAD is always green.** Consumers pinned-vendor this repo and
  auto-sync to committed HEAD at gate entry (see
  `docs/UPDATING.md`); never commit to main with failing
  `make check`/smoke, and never rely on consumers having your
  uncommitted worktree — sync fetches committed HEAD only, by design.
- **Record harness provenance.** Every launch fingerprints the
  harness's own `lib/`+`tools/` (Papers-Please when available,
  embedded identical fallback otherwise) into the registry and
  summary. Don't add launch-time failure modes beyond the optional
  `DBH_REQUIRE_HARNESS_STAMP` gate, and keep loaded-vs-fallback
  hashes equivalent (test-pinned).
- **Session-scoped cleanup only.** Signal process groups inside the
  run's own `setsid` session; never kill by process name. Owner
  identity is PID + `/proc` starttime.
- **Everything keyed by run-id.** New per-run artifacts (stage, logs,
  registry, captures, tmpdir) must derive from the run-id, not invent
  parallel naming schemes.
- **Headless by default.** Dummy SDL video/audio; never launch agent
  GUI sessions on the user's displays (`:0`/`:1`) without asking.
- **Logs on disk.** Preserved output lives under `build/` (run-id
  keyed), never `/tmp`.

## Verify

```sh
make check   # bash -n + unit tests + fake-worker parallel tests
make smoke   # real DOSBox-X single + parallel (skips without a binary)
make demo    # two parallel hello workers; clones deleted, logs kept
```

Shell only (bash). Keep `DBH_*` canonical and `F9X_*` as working
fallbacks/aliases — Free9x adoption depends on the bridge in
`docs/MIGRATION.md`. Commit locally only; `build/` is gitignored run
output and must never be committed.
