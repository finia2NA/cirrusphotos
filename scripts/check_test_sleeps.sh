#!/bin/bash
# Fails when tests gain a fixed sleep. A test that sleeps and then asserts is slow, and flaky
# when the machine is busy; existing sleeps are counted per file in the baseline, which only
# shrinks. `--update` writes the current counts after sleeps were removed.
#
# Instead of a new sleep:
#   - wait for a condition with waitUntil (the test target's *TestSupport.swift);
#   - hold a fake's response until the test releases it with TestReleaseGate.
# A sleep that waits for nothing (a timeout, a fake's simulated latency, a live server settling)
# may be added by raising that file's count in the baseline by hand.
set -euo pipefail
cd "$(dirname "$0")/.."

baseline=scripts/test-sleep-baseline.txt
pattern='Task\.sleep|asyncAfter|Thread\.sleep|usleep\('

# "count path" per test file with at least one sleep. The support files host waitUntil.
current="$(grep -rcE "$pattern" Tests --include='*.swift' |
    grep -v -e '^Tests/TransportTestSupport/' -e 'TestSupport\.swift:' |
    awk -F: '$NF > 0 { print $NF, $1 }' | sort -k2)"

compare() {
    awk -v update="$1" '
        NR == FNR { if (NF) allowed[$2] = $1; next }
        NF { seen[$2] = 1
             if ($1 > (allowed[$2] + 0)) { over++; printf "%s: %d sleeps, baseline allows %d\n", $2, $1, allowed[$2] + 0 }
             else if ($1 < allowed[$2]) stale++
             count[$2] = $1 }
        END {
            for (path in allowed) if (!(path in seen)) stale++
            if (over) {
                print "\nTests gained a fixed sleep. Wait for a condition with waitUntil, or hold a fake with TestReleaseGate (see scripts/check_test_sleeps.sh)."
                exit 1
            }
            if (stale && update != "1") {
                print "Tests have fewer sleeps than scripts/test-sleep-baseline.txt; run scripts/check_test_sleeps.sh --update and commit the baseline."
                exit 1
            }
        }' "$baseline" -
}

if [[ ${1:-} == --update ]]; then
    printf '%s\n' "$current" | compare 1
    printf '%s\n' "$current" > "$baseline"
    echo "Updated $baseline."
elif [[ $# -gt 0 ]]; then
    echo "Usage: $0 [--update]" >&2; exit 2
else
    printf '%s\n' "$current" | compare 0
    echo "Test sleeps: none added."
fi
