# Vendored: papers-please.sh

`papers-please.sh` in this directory is a **pinned, fetched copy**
of Papers-Please's library — do not edit it here.

- Pin (commit + SHA-256): `../../deps/papers-please.pin`
- Fetch / verify / bump:
  `./tools/fetch-papers-please.sh [--check-only|--update-pin]`
- The harness loads this copy by default (after an explicit
  `$DBH_PAPERS_PLEASE_LIB` override), falling back to a sibling
  Papers-Please checkout, then to its embedded fingerprint
  implementation, if this file is absent.

To update: run `--update-pin` (pins the sibling repo's HEAD,
fetches that commit, rewrites the manifest), verify
`make check`, and commit the manifest + this file together.
