# DOSBox-Harness -- parallel DOSBox-X staging/running, run-id keyed logs.
#
#   make test    unit + fake-worker parallel tests (no DOSBox-X needed)
#   make smoke   real DOSBox-X runs (single + parallel; needs a binary)
#   make demo    two parallel hello workers on cloned stages
#   make check   syntax-check every shell file, then make test

SHELL := /bin/bash
SCRIPTS := lib/dosbox-harness.sh tools/run-batch.sh tools/run-parallel.sh \
           tools/cleanup-runs.sh tools/list-runs.sh tools/stage-clone.sh \
           tools/stamp-harness.sh tools/fetch-papers-please.sh tools/fetch-dosbox-x.sh \
           consumer/fetch-harness.sh \
           lib/vendor/papers-please.sh \
           tests/test-lib.sh tests/test-parallel.sh tests/smoke-dosbox.sh \
           examples/worker-hello.sh examples/run-hello.sh

.PHONY: test smoke demo check syntax clean-runs stamp fetch-papers-please fetch-dosbox-x

test:
	./tests/test-lib.sh
	./tests/test-parallel.sh

smoke:
	DBH_SMOKE_PARALLEL=1 ./tests/smoke-dosbox.sh

demo:
	./examples/run-hello.sh

syntax:
	@for f in $(SCRIPTS); do bash -n "$$f" || exit 1; done
	@echo "syntax ok"

check: syntax test

clean-runs:
	./tools/cleanup-runs.sh

# Record the harness fingerprint stamp (enables
# DBH_REQUIRE_HARNESS_STAMP=1 launches to verify harness sources).
stamp:
	./tools/stamp-harness.sh

# Fetch/verify the pinned Papers-Please library into lib/vendor/
# (fetch-deps style; pin in deps/papers-please.pin).
fetch-papers-please:
	./tools/fetch-papers-please.sh --check-only

# Fetch the pinned DOSBox-X fork source into build/dosbox-x/ (no build;
# use tools/fetch-dosbox-x.sh --build to compile it there).
fetch-dosbox-x:
	./tools/fetch-dosbox-x.sh
