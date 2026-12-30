#!/usr/bin/env bash
# CONSUMER TEMPLATE: copy this file to your project's tools/ as
# fetch-dosbox-harness.sh, copy consumer/dosbox-harness.pin.example
# to deps/dosbox-harness.pin, then run it once with --update-pin to
# fill in the pin from your sibling DOSBox-Harness checkout.  It
# assumes: script in <consumer-root>/tools/, manifest in
# <consumer-root>/deps/, vendor dest from the manifest.
#
# Fetch the pinned DOSBox-Harness tree into the vendor dest
# (fetch-deps style, after Free9x's fetch-deps.sh and this repo's
# harness-side tools/fetch-papers-please.sh): acquire the pinned
# commit, verify content hashes, install atomically-ish (staging
# dir + swap).  A failed fetch changes nothing.
#
# Sources, in order:
#   1. the pinned commit in the sibling DOSBox-Harness git repo
#      (DBH_SOURCE_REPO in deps/dosbox-harness.pin, relative to this
#      repo root; override with $DBH_HARNESS_SOURCE_REPO) via
#      `git archive` -- no network;
#   2. DBH_URL (published archive at the pinned commit) via curl.
#
# Verification is by tree hash (lib/+tools/ content hash, the same
# fingerprint the harness records as harness_fp) and, for URL
# fetches with a recorded DBH_TARBALL_SHA256, by tarball hash too.
#
# Usage:
#   fetch-dosbox-harness.sh                fetch pin -> vendor dest
#   fetch-dosbox-harness.sh --check-only   verify vendored tree vs pin
#   fetch-dosbox-harness.sh --update-pin [COMMIT]
#       pin COMMIT (default: sibling HEAD), fetch it, rewrite manifest
#   fetch-dosbox-harness.sh --sync-head    gate trigger: advance the pin
#       to the sibling repo's committed HEAD when it is a descendant
#       of the pin (uncommitted worktree changes are never synced),
#       validating the staged tree with its own `make check` first.
#       A no-op when already at HEAD (or when no sibling repo exists:
#       the pin is kept).  Refuses non-descendant HEADs (rewrites).
#       Mutating modes are serialized with flock.
#   fetch-dosbox-harness.sh --check-head   per-attempt check:
#       exit 0 silent when at HEAD / no sibling repo; exit 3 with a
#       "run --sync-head to update" notice when stable HEAD is newer;
#       exit 4 when HEAD is not a descendant of the pin.  Normally
#       read-only (test-dosbox.sh runs it on every attempt unless
#       DBH_HARNESS_ROOT overrides to a live checkout), BUT with
#       DBH_HARNESS_ALWAYS_UPDATE=1 it upgrades to a real sync
#       (same semantics as --sync-head) so agents running tests
#       automatically track stable HEAD.
#
# Stability contract: harness HEAD is consumable because harness
# main is only ever committed green (`make check` + smoke).  Sync
# still re-validates the staged tree before installing it.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PIN_FILE="$ROOT/deps/dosbox-harness.pin"

CHECK_ONLY=0
CHECK_HEAD=0
UPDATE_PIN=0
SYNC_HEAD=0
UPDATE_COMMIT=""
while (( $# > 0 )); do
    case "$1" in
        --check-only) CHECK_ONLY=1; shift ;;
        --check-head) CHECK_HEAD=1; shift ;;
        --sync-head) SYNC_HEAD=1; shift ;;
        --update-pin)
            UPDATE_PIN=1; shift
            if (( $# > 0 )) && [[ "$1" != -* ]]; then UPDATE_COMMIT="$1"; shift; fi
            ;;
        -h|--help) sed -n '2,25p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) echo "fetch-dosbox-harness: unknown argument: $1" >&2; exit 2 ;;
    esac
done

DBH_COMMIT=""; DBH_TREE_SHA256=""; DBH_TARBALL_SHA256=""
DBH_SOURCE_REPO=""; DBH_URL=""; DBH_DEST="third_party/dosbox-harness"
while IFS='=' read -r key value; do
    case "$key" in
        DBH_COMMIT|DBH_TREE_SHA256|DBH_TARBALL_SHA256|DBH_SOURCE_REPO|DBH_URL|DBH_DEST)
            printf -v "$key" '%s' "$value" ;;
        '#'*) ;;
        "") ;;
        *) echo "fetch-dosbox-harness: ignoring unknown pin key: $key" >&2 ;;
    esac
done < "$PIN_FILE"
[[ -n "$DBH_COMMIT" && -n "$DBH_TREE_SHA256" ]] || {
    echo "fetch-dosbox-harness: incomplete pin manifest: $PIN_FILE" >&2; exit 1; }

DEST="$DBH_DEST"
[[ "$DEST" == /* ]] || DEST="$ROOT/$DEST"
SOURCE_REPO_RAW="$DBH_SOURCE_REPO"
SOURCE_REPO="${DBH_HARNESS_SOURCE_REPO:-$DBH_SOURCE_REPO}"
[[ "$SOURCE_REPO" == /* ]] || SOURCE_REPO="$ROOT/$SOURCE_REPO"

tree_hash() {
    (cd "$1" && find lib tools -type f -print0 | LC_ALL=C sort -z \
        | xargs -0 -r sha256sum | sha256sum | cut -d' ' -f1)
}

# Always-update: a per-attempt check becomes a real sync.
if [[ "$CHECK_HEAD" -eq 1 && "${DBH_HARNESS_ALWAYS_UPDATE:-}" == "1" ]]; then
    echo "fetch-dosbox-harness: DBH_HARNESS_ALWAYS_UPDATE=1: syncing instead of prompting"
    SYNC_HEAD=1
fi

if [[ "$CHECK_HEAD" -eq 1 && "$SYNC_HEAD" -ne 1 ]]; then
    if [[ ! -d "$SOURCE_REPO/.git" ]]; then
        exit 0  # standalone pin: nothing to compare against, no noise
    fi
    HEAD_COMMIT="$(git -C "$SOURCE_REPO" rev-parse HEAD 2>/dev/null || true)"
    [[ -n "$HEAD_COMMIT" ]] || exit 0
    if [[ "$HEAD_COMMIT" == "$DBH_COMMIT" ]]; then
        exit 0  # at HEAD: silent
    fi
    short() { printf '%s' "${1:0:12}"; }
    if git -C "$SOURCE_REPO" merge-base --is-ancestor "$DBH_COMMIT" "$HEAD_COMMIT" 2>/dev/null; then
        dirty=""
        [[ -n "$(git -C "$SOURCE_REPO" status --porcelain 2>/dev/null | head -1)" ]] \
            && dirty=" (sibling worktree has uncommitted changes; sync uses committed HEAD only)"
        echo "fetch-dosbox-harness: notice: dosbox-harness stable HEAD $(short "$HEAD_COMMIT") is newer than vendored pin $(short "$DBH_COMMIT")$dirty" >&2
        echo "fetch-dosbox-harness: run ./tools/fetch-dosbox-harness.sh --sync-head to update (continuing with the pin)" >&2
        exit 3
    fi
    echo "fetch-dosbox-harness: notice: dosbox-harness HEAD $(short "$HEAD_COMMIT") is NOT a descendant of vendored pin $(short "$DBH_COMMIT") (history rewrite?); run ./tools/fetch-dosbox-harness.sh --update-pin deliberately (continuing with the pin)" >&2
    exit 4
fi

# Serialize mutating modes: parallel gate entries must not race
# the vendor swap.
if [[ "$CHECK_ONLY" -ne 1 ]]; then
    mkdir -p "$ROOT/build"
    exec 9>"$ROOT/build/.fetch-dosbox-harness.lock"
    if command -v flock >/dev/null 2>&1; then
        flock 9 || true
    fi
fi

if [[ "$CHECK_ONLY" -eq 1 ]]; then
    [[ -d "$DEST/lib" ]] || {
        echo "fetch-dosbox-harness: no vendored harness at $DEST (run without --check-only)" >&2; exit 1; }
    actual="$(tree_hash "$DEST")"
    marker="$(cat "$DEST/.pin-commit" 2>/dev/null || echo none)"
    if [[ "$actual" == "$DBH_TREE_SHA256" && "$marker" == "$DBH_COMMIT" ]]; then
        echo "vendored dosbox-harness OK: tree=$actual pin=$DBH_COMMIT"
        exit 0
    fi
    echo "fetch-dosbox-harness: vendored harness mismatch:" >&2
    echo "  tree have $actual want $DBH_TREE_SHA256" >&2
    echo "  marker have $marker want $DBH_COMMIT" >&2
    exit 1
fi

if [[ "$SYNC_HEAD" -eq 1 ]]; then
    if [[ ! -d "$SOURCE_REPO/.git" ]]; then
        echo "fetch-dosbox-harness: sync-head: no sibling harness repo at $SOURCE_REPO; keeping pin $DBH_COMMIT"
        exit 0
    fi
    HEAD_COMMIT="$(git -C "$SOURCE_REPO" rev-parse HEAD)" || exit 1
    if [[ "$HEAD_COMMIT" == "$DBH_COMMIT" ]]; then
        if [[ -d "$DEST/lib" ]] \
           && [[ "$(tree_hash "$DEST")" == "$DBH_TREE_SHA256" ]] \
           && [[ "$(cat "$DEST/.pin-commit" 2>/dev/null || echo none)" == "$DBH_COMMIT" ]]; then
            echo "fetch-dosbox-harness: sync-head: already at HEAD $DBH_COMMIT"
            exit 0
        fi
        echo "fetch-dosbox-harness: sync-head: vendored copy behind/corrupt at same HEAD; refetching pin"
    else
        if ! git -C "$SOURCE_REPO" merge-base --is-ancestor "$DBH_COMMIT" "$HEAD_COMMIT" 2>/dev/null; then
            echo "fetch-dosbox-harness: sync-head: refusing non-descendant HEAD $HEAD_COMMIT (pin $DBH_COMMIT not an ancestor; history rewrite?) -- use --update-pin deliberately" >&2
            exit 1
        fi
        if [[ -n "$(git -C "$SOURCE_REPO" status --porcelain 2>/dev/null | head -1)" ]]; then
            echo "fetch-dosbox-harness: sync-head: sibling worktree has uncommitted changes; syncing committed HEAD only (WIP ignored)"
        fi
        echo "fetch-dosbox-harness: sync-head: advancing pin $DBH_COMMIT -> $HEAD_COMMIT"
        UPDATE_PIN=1
        UPDATE_COMMIT="$HEAD_COMMIT"
    fi
fi

COMMIT="$DBH_COMMIT"
if [[ "$UPDATE_PIN" -eq 1 ]]; then
    [[ -d "$SOURCE_REPO/.git" ]] || {
        echo "fetch-dosbox-harness: --update-pin needs the source repo at $SOURCE_REPO" >&2; exit 1; }
    if [[ -n "$UPDATE_COMMIT" ]]; then
        COMMIT="$(git -C "$SOURCE_REPO" rev-parse "$UPDATE_COMMIT^{commit}")" || exit 1
    else
        COMMIT="$(git -C "$SOURCE_REPO" rev-parse HEAD)" || exit 1
    fi
    echo "fetch-dosbox-harness: pinning $COMMIT"
fi

STAGE="$DEST.tmp.$$"
OLD="$DEST.old.$$"
trap 'rm -rf -- "$STAGE" "$OLD"' EXIT
mkdir -p "$STAGE"

fetched=0
if [[ -d "$SOURCE_REPO/.git" ]] && git -C "$SOURCE_REPO" cat-file -e "$COMMIT^{commit}" 2>/dev/null; then
    git -C "$SOURCE_REPO" archive "$COMMIT" | tar -x -C "$STAGE" || {
        echo "fetch-dosbox-harness: git archive failed for $COMMIT" >&2; exit 1; }
    fetched=1
elif [[ -n "$DBH_URL" ]]; then
    url="${DBH_URL//%COMMIT%/$COMMIT}"
    tarball="$STAGE.tar.gz"
    curl -fL --retry 3 --connect-timeout 15 -o "$tarball" "$url" || {
        echo "fetch-dosbox-harness: curl failed: $url" >&2; exit 1; }
    if [[ -n "$DBH_TARBALL_SHA256" && "$UPDATE_PIN" -ne 1 ]]; then
        actual_tar="$(sha256sum "$tarball" | cut -d' ' -f1)"
        [[ "$actual_tar" == "$DBH_TARBALL_SHA256" ]] || {
            echo "fetch-dosbox-harness: tarball sha256 mismatch: have $actual_tar want $DBH_TARBALL_SHA256" >&2; exit 1; }
    fi
    mkdir -p "$STAGE.x"
    tar -xzf "$tarball" -C "$STAGE.x" --strip-components=1 || {
        echo "fetch-dosbox-harness: tarball extract failed" >&2; exit 1; }
    rm -rf -- "$STAGE"; mkdir -p "$STAGE"
    cp -a "$STAGE.x"/. "$STAGE"/
    rm -rf -- "$STAGE.x" "$tarball"
    fetched=1
fi
if [[ "$fetched" -ne 1 ]]; then
    echo "fetch-dosbox-harness: pinned commit $COMMIT not available from $SOURCE_REPO and no usable DBH_URL" >&2
    exit 1
fi

actual="$(tree_hash "$STAGE")"
new_tarball_sha="$DBH_TARBALL_SHA256"
if [[ "$UPDATE_PIN" -eq 1 ]]; then
    DBH_TREE_SHA256="$actual"
    # Record the published tarball hash when the commit is reachable
    # upstream; empty means "verify by tree hash only".
    new_tarball_sha=""
    if [[ -n "$DBH_URL" ]]; then
        turl="${DBH_URL//%COMMIT%/$COMMIT}"
        if curl -fsSL --max-time 20 "$turl" -o "$STAGE.tar.gz" 2>/dev/null; then
            new_tarball_sha="$(sha256sum "$STAGE.tar.gz" | cut -d' ' -f1)"
        fi
        rm -f -- "$STAGE.tar.gz"
    fi
elif [[ "$actual" != "$DBH_TREE_SHA256" ]]; then
    echo "fetch-dosbox-harness: tree hash mismatch, refusing to install:" >&2
    echo "  have $actual" >&2
    echo "  want $DBH_TREE_SHA256 (pin $DBH_COMMIT)" >&2
    exit 1
fi

# Enforce the stable-HEAD contract mechanically: a pin advance
# (manual or sync) is installed only if the staged harness passes
# its own `make check`.  On failure nothing is installed and the
# manifest is untouched; the log is kept in build/ for triage.
if [[ "$UPDATE_PIN" -eq 1 ]]; then
    VALID_LOG="$ROOT/build/fetch-dosbox-harness-check.log"
    echo "fetch-dosbox-harness: validating staged harness (make check)..."
    if ! (cd "$STAGE" && make check) > "$VALID_LOG" 2>&1; then
        echo "fetch-dosbox-harness: staged harness FAILED make check; refusing to install (log: $VALID_LOG)" >&2
        tail -30 "$VALID_LOG" >&2
        exit 1
    fi
    echo "fetch-dosbox-harness: staged harness make check passed"
fi

printf '%s\n' "$COMMIT" > "$STAGE/.pin-commit"
mkdir -p "$(dirname "$DEST")"
if [[ -e "$DEST" ]]; then
    mv -f "$DEST" "$OLD"
fi
mv -f "$STAGE" "$DEST" || {
    [[ -e "$OLD" ]] && mv -f "$OLD" "$DEST"
    echo "fetch-dosbox-harness: install failed, previous vendor restored" >&2; exit 1; }
rm -rf -- "$OLD"
trap - EXIT

# Keep the installed tree out of the consumer's git: the pin
# manifest + this script are the committed record; the tree is
# fetch output.  Idempotent .gitignore maintenance on install.
case "$DEST" in
    "$ROOT"/*)
        gi_pattern="/${DEST#$ROOT/}"
        gi_pattern="${gi_pattern%/}/"
        if ! grep -qxF -- "$gi_pattern" "$ROOT/.gitignore" 2>/dev/null; then
            printf '%s\n' "$gi_pattern" >> "$ROOT/.gitignore"
            echo "fetch-harness: added $gi_pattern to .gitignore (vendored tree is fetch output, not committed)"
        fi
        ;;
esac

if [[ "$UPDATE_PIN" -eq 1 ]]; then
    {
        echo "# Pinned DOSBox-Harness dependency (fetch-deps style; see"
        echo "# tools/fetch-dosbox-harness.sh).  The vendored copy under"
        echo "# third_party/dosbox-harness is installed from this pin and must"
        echo "# match DBH_TREE_SHA256 (content hash of lib/+tools/, the same"
        echo "# fingerprint the harness records as harness_fp in its summaries)."
        echo "# Bump deliberately:"
        echo "#   tools/fetch-dosbox-harness.sh --update-pin [commit]"
        echo "# then run the DOSBox gates and commit pin + vendored tree together."
        echo "# Never point consumers at a live sibling checkout by default --"
        echo "# DBH_HARNESS_ROOT is a development override only."
        echo "DBH_COMMIT=$COMMIT"
        echo "DBH_TREE_SHA256=$DBH_TREE_SHA256"
        echo "DBH_TARBALL_SHA256=$new_tarball_sha"
        echo "DBH_SOURCE_REPO=$SOURCE_REPO_RAW"
        echo "DBH_URL=$DBH_URL"
        echo "DBH_DEST=$DBH_DEST"
    } > "$PIN_FILE.tmp.$$"
    mv -f "$PIN_FILE.tmp.$$" "$PIN_FILE"
    echo "pin updated: commit=$COMMIT tree=$DBH_TREE_SHA256 tarball=${new_tarball_sha:-<none>}"
fi
echo "fetched dosbox-harness: $DEST (pin $COMMIT, tree=$actual)"
