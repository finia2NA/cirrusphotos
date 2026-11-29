#!/bin/bash
# The check to run before calling a change done (make check): no new fixed sleeps in tests,
# doc budget and sentence-length warnings, the app and every test target built with warnings
# as errors, then every test suite.
# Live NAS tests stay skipped, as in any run without their environment variables.
set -euo pipefail
cd "$(dirname "$0")/.."

scripts/check_test_sleeps.sh
python3 -I scripts/check_docs.py --summary

# Its own build directory, so these flags never force a rebuild of scripts/run.sh's .build.
# Warnings as errors also keep incremental builds honest: a file with a warning never builds,
# so the next run compiles it again instead of hiding the warning.
scratch=.build/check
if [[ ! -d $scratch/checkouts && -d .build/checkouts ]]; then
    mkdir -p "$scratch"
    # Copy-on-write clones of the resolved dependencies, so the first run fetches nothing.
    cp -Rc .build/checkouts .build/repositories "$scratch/"
fi
swift build --scratch-path "$scratch" --build-tests -Xswiftc -warnings-as-errors

log="$scratch/test.log"
status=0
# A hung test would otherwise never return; a normal run takes about a minute.
perl -e 'alarm shift; exec @ARGV' 900 swift test --skip-build --scratch-path "$scratch" >"$log" 2>&1 ||
    status=$?
grep -E 'error: -\[|✘' "$log" || true
# One line per test bundle, then Swift Testing's summary when it ran any tests.
awk '/^Test Suite .*\.xctest. (passed|failed)/ { split($0, name, "\047"); bundle = name[2]; next }
     bundle && /Executed/ { sub(/^[[:space:]]+/, ""); print bundle ": " $0; bundle = "" }' "$log"
grep -E 'Test run with [1-9][0-9]* tests' "$log" | sed 's/^[^T]*//' || true
if [[ $status -eq 142 ]]; then
    echo "Tests timed out after 15 minutes; the full output is in $log." >&2
elif [[ $status -ne 0 ]]; then
    echo "Tests failed; the full output is in $log." >&2
else
    echo "Check passed."
fi
exit "$status"
