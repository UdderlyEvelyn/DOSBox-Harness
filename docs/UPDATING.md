# Updating DOSBox-Harness in a consuming project

Consumers reach the harness in one of two ways. The update
procedure differs only in where the code sits; the harness's own
interfaces (lib/tools paths, `DBH_*` env names, legacy `F9X_*`
aliases, registry format) are stable across updates — registry
changes are additive (new keys are ignored by older readers).

## Mode 1: sibling checkout (default in this workspace)

The consumer (e.g. CFlat's `tools/test-dosbox.sh`) sources the
harness from a sibling checkout:

```sh
HARNESS_ROOT="${DBH_HARNESS_ROOT:-$ROOT/../DOSBox-Harness}"
source "$HARNESS_ROOT/lib/dosbox-harness.sh"
```

**To update:** pull in the harness checkout —
`git -C ../DOSBox-Harness pull` (or checkout a release tag/commit
to pin). No consumer-side change is needed or performed: there is
no vendored copy to refresh.

Consequences to know:

- **Uncommitted harness WIP is live immediately** in every sibling
  consumer. That's convenient in one workspace and surprising in
  another: what changed is visible after the fact via `harness_fp`
  in every registry entry and run summary, but nothing stops a
  half-finished harness edit from affecting a consumer run. Pin by
  checking out a tag/commit in the sibling repo when a consumer
  needs reproducibility (e.g. CI).
- **Papers-Please comes along automatically.** The vendored pin
  (`lib/vendor/papers-please.sh` +
  `deps/papers-please.pin`) updates when the harness repo updates
  it; consumers never fetch Papers-Please themselves. A consumer
  that wants a different Papers-Please than the harness pin sets
  `DBH_PAPERS_PLEASE_LIB` (or its harness checkout is simply at a
  commit pinning the desired version).
- **Stamp gate:** consumers running with
  `DBH_REQUIRE_HARNESS_STAMP=1` will refuse launches after pulling
  harness changes until the stamp is refreshed in the harness
  checkout (`make stamp` — the stamp is machine-local build state,
  not committed). `warn` mode just warns. Default
  provenance-only consumers just record the new fingerprint.
- **Rollback:** check out the previous harness commit/tag.
  Consumer code is untouched either way.

## Mode 2: pinned fetch (recommended for consumers)

A consumer vendors the harness at a **pinned commit**, fetch-deps
style (the same pattern as `deps/papers-please.pin`): a manifest in
the consumer repo records the harness commit + tree hash, a fetch
script installs that exact tree into e.g.
`third_party/dosbox-harness/`, and the consumer defaults
`DBH_HARNESS_ROOT` there. Updating = bump the pin, re-fetch, run
the consumer's tests. **Gitignore the installed tree in the
consumer repo** (`/third_party/dosbox-harness/`): the committed
pin manifest + fetch script are the record; the tree itself is
fetch output (like a deps cache), so pin bumps stay one-line
diffs and nobody hand-edits or reviews vendored code in the
consumer. Fresh clones install it on first use (consumers should
auto-fetch when the vendor dest is missing, as CFlat's
`test-dosbox.sh` does). Exception: the harness's *own* vendored
Papers-Please is a single committed file
(`lib/vendor/papers-please.sh`) so a harness clone works offline
with the loaded library rather than only the embedded fallback. A canonical consumer template ships in
`consumer/` (`fetch-harness.sh` + `dosbox-harness.pin.example` —
copy into your `tools/` + `deps/`, run `--update-pin` once); CFlat
is the worked example (`deps/dosbox-harness.pin` +
`tools/fetch-dosbox-harness.sh`: sources by `git archive` from the
sibling repo, falling back to the published archive URL; verified
by tree hash and tarball hash; `--update-pin [commit]` defaults to
HEAD at bump time).

Why a pin rather than tracking HEAD: HEAD is a moving target — a
consumer's test results would change when the harness moves, with
nothing in the consumer repo recording which version was actually
validated (this bit exactly once already: the per-stage guard was
folded back from CFlat into the harness mid-flight, changing
CFlat's runner underneath it via the sibling checkout). The pin
makes the consumer's own history the record of truth;
`DBH_HARNESS_ROOT` pointing at a live sibling remains available as
an explicit development override, never the default.

**Trigger to update:** consumers sync at gate entry, not by hand.
CFlat's `tools/fetch-dosbox-harness.sh --sync-head` (invoked once
per gate run from `tools/test.sh` and `tools/test-guest.sh`)
advances the pin to the sibling repo's **committed HEAD** when it
is a descendant of the pin — never the worktree, so uncommitted
harness WIP cannot leak in — after validating the staged tree with
its own `make check`, under a flock. Already-at-HEAD and
no-sibling-repo are no-ops (the pin stands); a non-descendant HEAD
(history rewrite) refuses and needs a deliberate `--update-pin`.
This is safe only under the maintainer contract below: harness
HEAD is always green. Between gate-entry syncs, a consumer's
per-attempt check (`fetch-dosbox-harness.sh --check-head`, run by
CFlat's `tools/test-dosbox.sh` on every invocation unless
`DBH_HARNESS_ROOT` overrides to a live checkout) compares the pin
against the sibling repo's committed HEAD and, when HEAD is newer,
prints a notice prompting the sync command while continuing with
the pin — mutating the vendor tree mid-suite is never a per-case
side effect. Projects that want agents' test runs to track stable
HEAD automatically set **`DBH_HARNESS_ALWAYS_UPDATE=1`** in the
environment: their per-attempt check then upgrades from prompt to
a real sync (flock-serialized; a sync failure refuses the run
rather than silently using the stale pin). The switch lives in
the *consumer's* fetch wrapper (CFlat: `tools/fetch-dosbox-harness.sh
--check-head` + `tools/test-dosbox.sh`) — the harness itself never
mutates its own checkout at launch time.

## Maintainer release procedure (harness repo)

**Stable-HEAD contract:** `main` must always be green — never commit
to main with a failing `make check` or smoke. Consumers auto-sync
to committed HEAD at gate entry; a red HEAD would be pulled into
their vendored trees (the staged `make check` in their fetch script
is the mechanical backstop, but do not rely on it).

1. If Papers-Please changed: `./tools/fetch-papers-please.sh
   --update-pin`, verify `make fetch-papers-please`.
2. `make check` and `make smoke` — both green *before* committing.
3. `make stamp` (local gate state; not committed).
4. Commit (pin manifest + vendored file travel together), tag
   the release (e.g. `v0.2.0`), push.
5. Consumers update per Mode 1 (pull or checkout the tag), Mode 2
   manual bump, or automatically via their `--sync-head` trigger
   at the next gate run.
