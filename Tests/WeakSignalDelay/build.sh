#!/bin/bash
set -euo pipefail

project_dir="$(cd "$(dirname "$0")/../.." && pwd)"
test_dir="$(mktemp -d /tmp/bleunlock-weak-signal-test.XXXXXX)"
trap 'rm -rf "$test_dir"' EXIT
xcrun swiftc -swift-version 5 \
    "$project_dir/BLEUnlock/BLE.swift" \
    "$project_dir/BLEUnlock/LEDeviceInfo.swift" \
    "$project_dir/BLEUnlock/appleDeviceNames.swift" \
    "$project_dir/Tests/WeakSignalDelay/main.swift" \
    -o "$test_dir/weak-signal-tests"
"$test_dir/weak-signal-tests"
