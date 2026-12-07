#!/bin/bash
# Boots the iPad simulator, clears a leftover test host, runs a clean test, logs to .claude/last-test.log.
# Usage: run-tests.sh [-only-testing:LineworkTests/SomeTests]   (the target has a lowercase n; the folder is LineworkTests/)
UDID=8A0B708E-26EC-4845-9C01-EF44F50283F1
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
LOG="$ROOT/.claude/last-test.log"
xcrun simctl boot $UDID 2>/dev/null; xcrun simctl bootstatus $UDID -b >/dev/null
xcrun simctl terminate $UDID com.mozynas.Mystnotes 2>/dev/null
echo "ARGS: $*" > "$LOG"
cd "$ROOT" && xcodebuild clean test -scheme Linework -destination "id=$UDID" "$@" >> "$LOG" 2>&1
grep -E "error:|failed \(|TEST SUCCEEDED|TEST FAILED|Executed [0-9]+ tests" "$LOG" | tail -30
