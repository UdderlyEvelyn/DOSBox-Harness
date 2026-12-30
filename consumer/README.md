# Consumer template: pinned-vendor/fetch integration

For projects that consume DOSBox-Harness as a **pinned vendored
copy** instead of a live sibling checkout (see
`docs/UPDATING.md` Mode 2):

- `fetch-harness.sh` — copy to your project's `tools/` as
  `fetch-dosbox-harness.sh`. Fetch-deps style: acquires the pinned
  commit (sibling git repo via `git archive`, or the published
  archive URL via curl), verifies tree/tarball hashes, installs
  staging-then-swap under a lock. Modes: fetch pin, `--check-only`,
  `--update-pin [COMMIT]`, `--sync-head` (gate trigger: advance to
  stable committed HEAD when descendant, validated by the staged
  tree's own `make check`), `--check-head` (per-attempt read-only
  prompt; `DBH_HARNESS_ALWAYS_UPDATE=1` upgrades it to a sync).
- `dosbox-harness.pin.example` — copy to `deps/dosbox-harness.pin`
  in your repo and run the fetch script with `--update-pin` once
  to fill in the hashes — then commit pin + vendored tree together.

The fetch script maintains your `.gitignore` for you: on every
install it ensures the vendor dest pattern is ignored (the tree
is fetch output; the pin + script are what's committed), so a
fresh consumer gets the exclusion automatically. For first-use
auto-install + the per-attempt HEAD prompt, paste this hook near
the top of your DOSBox runner (after resolving `HARNESS_ROOT`
to the vendored default):

```sh
if [[ ! -f "$HARNESS_ROOT/lib/dosbox-harness.sh" && -z "${DBH_HARNESS_ROOT:-}" ]]; then
    echo "runner: vendored DOSBox-Harness missing; installing pin"
    "$ROOT/tools/fetch-dosbox-harness.sh" || exit 1
fi
# per-attempt: prompt on newer stable HEAD, or sync when opted in
if [[ -z "${DBH_HARNESS_ROOT:-}" ]]; then
    if [[ "${DBH_HARNESS_ALWAYS_UPDATE:-}" == "1" ]]; then
        "$ROOT/tools/fetch-dosbox-harness.sh" --check-head || {
            echo "runner: always-update sync failed; refusing stale pin" >&2; exit 1; }
    else
        "$ROOT/tools/fetch-dosbox-harness.sh" --check-head || true
    fi
fi
```

Worked consumer: CFlat (`tools/fetch-dosbox-harness.sh`,
`deps/dosbox-harness.pin`, `third_party/dosbox-harness/`). The
template here is the canonical, project-neutral form of that
machinery so improvements don't live only in one consumer.
