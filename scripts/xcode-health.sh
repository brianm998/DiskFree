#!/bin/bash
# Health check for the `swift` suite's environment (decision 1309): can the selected Xcode run
# tests? Exits non-zero with one line saying why. Takes well under a second and runs no tests.
set -uo pipefail

unhealthy() { echo "xcode-health: $*" >&2; exit 1; }

dev="$(/usr/bin/xcode-select -p 2>/dev/null)" || unhealthy "xcode-select -p names no developer directory"
hub="$dev/../SharedFrameworks/DVTInstrumentsFoundation.framework/Versions/A/Resources/DTServiceHub"
[ -f "$hub" ] || unhealthy "no DTServiceHub for $dev; select a full Xcode with xcode-select -s"

# Plain `codesign --verify` accepts an expired certificate; testmanagerd's side does not (decision 1201).
out="$(/usr/bin/codesign --verify --check-expiration "$hub" 2>&1)" ||
    unhealthy "DTServiceHub signature rejected in $dev (${out%%$'\n'*}); install a current Xcode and xcode-select -s it"
