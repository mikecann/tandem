#!/usr/bin/env bash
# CI's test step: `swift test`, then once more for just the XCTest cases that
# failed. GitHub's Mac runners are slow VMs, and about one run in five failed
# on a different frame-timing or media-writing test each time, with nothing
# wrong on a Mac (Dec 2026). A test that passes on the retry is named in a
# warning on the run; one that fails twice fails the run. A build error, a
# crash, a swift-testing failure or more than a handful of failures is never
# retried.
set -uo pipefail

log=$(mktemp)
swift test 2>&1 | tee "$log"
status=${PIPESTATUS[0]}
[ "$status" -eq 0 ] && exit 0

if ! grep -q "Test Suite 'All tests' failed" "$log"; then
  echo "The tests didn't run to the end (a build error or a crash), so nothing is retried."
  exit "$status"
fi
if grep -q '✘' "$log"; then
  echo "A swift-testing test failed, so nothing is retried."
  exit "$status"
fi

pattern="Test Case '-\[([A-Za-z0-9_]+)\.([A-Za-z0-9_]+) ([A-Za-z0-9_]+)\]' failed"
failed=$(grep -oE "$pattern" "$log" | sed -E "s/$pattern/\1.\2\/\3/" | sort -u)
count=$(grep -c . <<<"$failed")
if [ "$count" -eq 0 ]; then
  echo "swift test failed without naming a failed test, so nothing is retried."
  exit "$status"
fi
if [ "$count" -gt 5 ]; then
  echo "$count tests failed, more than slow runners explain, so nothing is retried."
  exit "$status"
fi

echo "Retrying the $count test(s) that failed:"
echo "$failed"
filter="^($(paste -sd'|' - <<<"$failed" | sed 's/\./\\./g'))\$"
if swift test --filter "$filter"; then
  while read -r test; do
    echo "::warning title=Flaky on CI::$test failed, then passed when run again"
  done <<<"$failed"
  exit 0
fi
exit 1
