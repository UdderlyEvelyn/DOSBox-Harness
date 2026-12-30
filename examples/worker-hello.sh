#!/usr/bin/env bash
# Example parallel worker for tools/run-parallel.sh.
#
# Contract used here (see tools/run-parallel.sh docs): the parallel
# runner cloned --stage-template into $DBH_STAGE_ROOT, gave this
# worker its own $DBH_LOG_DIR/TMPDIR, and set
# DBH_ALLOW_CONCURRENT=1 for the private clone.  The worker runs one
# DOS batch through run-batch.sh, verifies the guest output, and
# preserves it into its log dir BEFORE the runner deletes the clone.
set -uo pipefail

HARNESS_ROOT="${DBH_HARNESS_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"

: "${DBH_STAGE_ROOT:?worker-hello must run under run-parallel.sh (no DBH_STAGE_ROOT)}"
: "${DBH_WORKER_LABEL:?worker-hello must run under run-parallel.sh (no DBH_WORKER_LABEL)}"

"$HARNESS_ROOT/tools/run-batch.sh" \
    --stage "$DBH_STAGE_ROOT" \
    --label "hello-$DBH_WORKER_LABEL" \
    --command 'echo HELLO_FROM_GUEST > C:\RESULT.TXT' \
    --stop-marker BATCH_START \
    --timeout 30 || {
        echo "worker-hello($DBH_WORKER_LABEL): run-batch failed" >&2
        exit 1
    }

grep -q HELLO_FROM_GUEST "$DBH_STAGE_ROOT/RESULT.TXT" || {
    echo "worker-hello($DBH_WORKER_LABEL): guest output missing" >&2
    exit 1
}
mkdir -p "$DBH_LOG_DIR"
cp "$DBH_STAGE_ROOT/RESULT.TXT" "$DBH_LOG_DIR/RESULT.TXT"
echo "worker-hello($DBH_WORKER_LABEL): ok (stage=$DBH_STAGE_ROOT)"
