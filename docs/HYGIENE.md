# DOSBox-X hygiene (generalized)

Distilled from Free9x's `docs/DOSBOX-HYGIENE.md`, which remains the
canonical copy until Free9x adopts DOSBox-Harness (see
`MIGRATION.md`). Project-local details belong in the consuming
project; this file covers cross-project host behaviour. The harness
*enforces* most of this mechanically — the rules are kept here
because enforcement has edges (displays, human-driven sessions).

## Display policy, in order

1. **No display** — dummy SDL video driver (the harness default),
   headless tools. Covers nearly every diagnostic run.
2. **Private Xvfb `:2`** — GUI-only tooling that genuinely needs a
   display.
3. **Ask the user before touching `:0`/`:1`** — on this laptop both
   are the user's real displays. If a run needs them to click, say so
   and wait for a yes.

## One mount, one live session

A staged directory must be mounted by at most one live DOSBox-X at a
time; building/staging under a live mount corrupts the guest's view.
The harness registry (`build/dosbox-runs/*.run`) enforces this without
a lockfile. Check `tools/list-runs.sh` when a directory looks locked
before assuming corruption; an editor holding a cwd on a *deleted*
stage inode is a common harmless cause.

Parallel batches prepare the shared template **once**, verify no
unrelated session is live, then clone per worker and set the
concurrency opt-out only inside those isolated workers.

## Cleanup

Session-scoped only (see `DESIGN.md` invariant 4). Never
`pkill dosbox`. Reap orphans only on PID **and** starttime mismatch.

## Logs

`/tmp` is tmpfs: it dies on reboot and fills RAM. Preserved logs go
to the project tree (`build/logs/<run-id>/`, regression work under
`build/regression-work/<run-id>/`) or `/var/tmp/<task>/`; verbose
emulator logs compress with `zstd` (a single DOSBox-X log has reached
8 GiB). Guest files must be copied out of a stage *before* that stage
is deleted — the harness's preserved-log step exists for this.

## Configuration gotchas

- `-noconfig -noautoexec` for deterministic runs.
- `cycles=max` by default; finite cycles distort emulated time
  (BIOS ticks/TSC race wall time) and should be a deliberate quantum.
- Background throttle off, quit-warning off (both harness defaults) —
  otherwise unfocused windows crawl and teardown blocks on a popup.
- SB16 (`sblaster sbtype=sb16`) is needed by guests that probe for a
  sound card; harness default, opt out with `DBH_DOSBOX_NOSOUND`.
- LFN is off in `-noconfig` runs; legacy INT 21h mkdir creates only
  the 8.3 alias while long-name reads may still resolve — expect
  asymmetric "path not found" vs "no more files" behaviour.
- Prefer a current binary over an old Flatpak tag (paging fixes);
  some guests additionally need patched-binary fixes — probe with
  `dbh_dosbox_is_patched_for_nested_exec` rather than assuming.

## Checklist before launching

- [ ] No registered session owns this stage (`list-runs.sh`).
- [ ] Source changes were fully re-staged into the template before
      cloning (partial refreshes cause irreproducible results).
- [ ] Display choice is headless or private `:2`.
- [ ] Logs/artifacts target the project tree or `/var/tmp`, not `/tmp`.
- [ ] The run is keyed by a run-id and its logs will survive stage
      cleanup.
