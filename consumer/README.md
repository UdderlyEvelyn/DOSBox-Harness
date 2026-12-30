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

Worked consumer: CFlat (`tools/fetch-dosbox-harness.sh`,
`deps/dosbox-harness.pin`, `third_party/dosbox-harness/`). The
template here is the canonical, project-neutral form of that
machinery so improvements don't live only in one consumer.
