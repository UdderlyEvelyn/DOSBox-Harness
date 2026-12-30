#!/usr/bin/env bash
# Fetch the pinned Papers-Please library into lib/vendor/, in the
# style of Free9x's tools/fetch-deps.sh: content is acquired from
# the pinned source, SHA-256 verified against deps/papers-please.pin,
# and only then moved into place (temp + rename).  A corrupted or
# mismatched fetch changes nothing.
#
# Source, in order:
#   1. the pinned commit in the sibling Papers-Please git repo
#      (PP_SOURCE_REPO in the pin manifest, relative to this repo)
#      extracted with `git show <commit>:<file>` -- no network;
#   2. PP_URL from the pin manifest (published raw-file URL
#      template, %COMMIT% substituted), via curl.
#
# Usage:
#   fetch-papers-please.sh [--dest PATH]     fetch + verify + install
#   fetch-papers-please.sh --check-only      verify vendored copy vs pin
#   fetch-papers-please.sh --update-pin      pin sibling HEAD, fetch it,
#                                            rewrite the manifest
set -uo pipefail

HARNESS_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PIN_FILE="$HARNESS_ROOT/deps/papers-please.pin"
DEST_DEFAULT="$HARNESS_ROOT/lib/vendor/papers-please.sh"

DEST="$DEST_DEFAULT"
CHECK_ONLY=0
UPDATE_PIN=0
while (( $# > 0 )); do
    case "$1" in
        --dest) [[ $# -ge 2 ]] || { echo "fetch-papers-please: --dest needs a value" >&2; exit 2; }; DEST="$2"; shift 2 ;;
        --check-only) CHECK_ONLY=1; shift ;;
        --update-pin) UPDATE_PIN=1; shift ;;
        -h|--help) sed -n '2,21p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) echo "fetch-papers-please: unknown argument: $1" >&2; exit 2 ;;
    esac
done

# Parse the pin manifest without executing it (plain KEY=VALUE).
PP_COMMIT=""; PP_SHA256=""; PP_SOURCE_REPO=""; PP_FILE="lib/papers-please.sh"; PP_URL=""
while IFS='=' read -r key value; do
    case "$key" in
        PP_COMMIT|PP_SHA256|PP_SOURCE_REPO|PP_FILE|PP_URL)
            printf -v "$key" '%s' "$value" ;;
        '#'*) ;;
        "") ;;
        *) echo "fetch-papers-please: ignoring unknown pin key: $key" >&2 ;;
    esac
done < "$PIN_FILE"
[[ -n "$PP_COMMIT" && -n "$PP_SHA256" ]] || {
    echo "fetch-papers-please: incomplete pin manifest: $PIN_FILE" >&2; exit 1; }

PP_SOURCE_REPO_RAW="$PP_SOURCE_REPO"
SOURCE_REPO="$PP_SOURCE_REPO"
[[ "$SOURCE_REPO" == /* ]] || SOURCE_REPO="$HARNESS_ROOT/$SOURCE_REPO"

sha256_of() { sha256sum "$1" | cut -d' ' -f1; }

if [[ "$CHECK_ONLY" -eq 1 ]]; then
    if [[ ! -f "$DEST" ]]; then
        echo "fetch-papers-please: no vendored copy at $DEST (run without --check-only)" >&2
        exit 1
    fi
    actual="$(sha256_of "$DEST")"
    if [[ "$actual" == "$PP_SHA256" ]]; then
        echo "vendored papers-please OK: sha256=$actual (pin $PP_COMMIT)"
        exit 0
    fi
    echo "fetch-papers-please: vendored copy hash mismatch:" >&2
    echo "  have $actual" >&2
    echo "  want $PP_SHA256 (pin $PP_COMMIT)" >&2
    exit 1
fi

if [[ "$UPDATE_PIN" -eq 1 ]]; then
    [[ -d "$SOURCE_REPO/.git" ]] || {
        echo "fetch-papers-please: --update-pin needs the sibling repo at $SOURCE_REPO" >&2; exit 1; }
    PP_COMMIT="$(git -C "$SOURCE_REPO" rev-parse HEAD)" || exit 1
    echo "fetch-papers-please: pinning sibling HEAD $PP_COMMIT"
fi

mkdir -p "$(dirname "$DEST")"
TMP="$DEST.tmp.$$"
trap 'rm -f -- "$TMP"' EXIT

fetched=0
if [[ -d "$SOURCE_REPO/.git" ]] && git -C "$SOURCE_REPO" cat-file -e "$PP_COMMIT:$PP_FILE" 2>/dev/null; then
    git -C "$SOURCE_REPO" show "$PP_COMMIT:$PP_FILE" > "$TMP" || {
        echo "fetch-papers-please: git show failed for $PP_COMMIT:$PP_FILE" >&2; exit 1; }
    fetched=1
elif [[ -n "$PP_URL" ]]; then
    url="${PP_URL//%COMMIT%/$PP_COMMIT}"
    curl -fL --retry 3 --connect-timeout 15 -o "$TMP" "$url" || {
        echo "fetch-papers-please: curl failed: $url" >&2; exit 1; }
    fetched=1
fi
if [[ "$fetched" -ne 1 ]]; then
    echo "fetch-papers-please: pinned commit $PP_COMMIT not available from $SOURCE_REPO and no PP_URL set" >&2
    echo "fetch-papers-please: clone Papers-Please beside this repo, or set PP_URL in $PIN_FILE" >&2
    exit 1
fi

actual="$(sha256_of "$TMP")"
if [[ "$actual" != "$PP_SHA256" && "$UPDATE_PIN" -ne 1 ]]; then
    echo "fetch-papers-please: sha256 mismatch, refusing to install:" >&2
    echo "  have $actual" >&2
    echo "  want $PP_SHA256 (pin $PP_COMMIT)" >&2
    rm -f -- "$TMP"
    exit 1
fi
mv -f "$TMP" "$DEST"
trap - EXIT
chmod +x "$DEST" 2>/dev/null || true

if [[ "$UPDATE_PIN" -eq 1 ]]; then
    PP_SHA256="$actual"
    {
        echo "# Pinned Papers-Please dependency (fetch-deps style; see"
        echo "# tools/fetch-papers-please.sh).  Bump deliberately:"
        echo "#   tools/fetch-papers-please.sh --update-pin"
        echo "# then commit the manifest + lib/vendor/papers-please.sh together."
        echo "PP_COMMIT=$PP_COMMIT"
        echo "PP_SHA256=$PP_SHA256"
        echo "PP_SOURCE_REPO=$PP_SOURCE_REPO_RAW"
        echo "PP_FILE=$PP_FILE"
        echo "# Published at github.com/UdderlyEvelyn/Papers-Please.  PP_URL is"
        echo "# a raw-file URL template containing %COMMIT%; the fetch falls"
        echo "# back to curl when the sibling repo is absent."
        echo "PP_URL=$PP_URL"
    } > "$PIN_FILE.tmp.$$"
    mv -f "$PIN_FILE.tmp.$$" "$PIN_FILE"
    echo "pin updated: commit=$PP_COMMIT sha256=$PP_SHA256"
fi
echo "fetched papers-please: $DEST (pin $PP_COMMIT, sha256=$actual)"
