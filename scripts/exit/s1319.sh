#!/bin/bash
# s1319: the swift suite has an Xcode health check (decision 1309).
set -euo pipefail
cd "$(dirname "$0")/../.."
fail() { echo "s1319: $*" >&2; exit 1; }

grep -q '^env = "xcode"$' .mason/mason.toml || fail "the swift suite has no xcode environment"
grep -q '^health = .*bash scripts/xcode-health.sh' .mason/mason.toml || fail "no health check"
grep -q '^command = "bash scripts/test-unit.sh"$' .mason/mason.toml || fail "the suite does not run test-unit.sh"

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
dev="$tmp/Contents/Developer"
lib="$dev/Platforms/MacOSX.platform/Developer/usr/lib"
mkdir -p "$dev/usr/bin" "$lib"

check() { DEVELOPER_DIR="$dev" bash scripts/xcode-health.sh 2>&1; }

out="$(check)" && fail "passed with no xcodebuild"
[[ "$out" == *"no xcodebuild"* && "$out" != *$'\n'* ]] || fail "unexpected reason: $out"

printf '#!/bin/sh\n' > "$dev/usr/bin/xcodebuild"
chmod +x "$dev/usr/bin/xcodebuild"
out="$(check)" && fail "passed with no injection library"
[[ "$out" == *"libXCTestBundleInject"* && "$out" != *$'\n'* ]] || fail "unexpected reason: $out"

touch "$lib/libXCTestBundleInject.dylib"
XCODE_HEALTH_SKIP_PROBE=1 check || fail "rejected an Xcode with both"
echo "s1319: ok"
