#!/bin/bash
# Health check for the `swift` suite's environment (decision 1309): has the selected Xcode what
# scripts/test-unit.sh needs? Exits non-zero with one line saying why. Runs no tests.
set -uo pipefail

unhealthy() { echo "xcode-health: $*" >&2; exit 1; }

dev="${DEVELOPER_DIR:-$(/usr/bin/xcode-select -p 2>/dev/null)}"
[ -x "$dev/usr/bin/xcodebuild" ] || unhealthy "no xcodebuild in '$dev'; select a full Xcode with xcode-select -s"
inject="$dev/Platforms/MacOSX.platform/Developer/usr/lib/libXCTestBundleInject.dylib"
[ -f "$inject" ] || unhealthy "missing $inject; select a full Xcode with xcode-select -s"
