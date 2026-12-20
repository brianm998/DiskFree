#!/bin/bash
# Health check for the `swift` suite's environment (decision 1309): has the selected Xcode what
# scripts/test-unit.sh needs? Exits non-zero with one line saying why. Runs no tests.
set -uo pipefail

unhealthy() { echo "xcode-health: $*" >&2; exit 1; }

dev="${DEVELOPER_DIR:-$(/usr/bin/xcode-select -p 2>/dev/null)}"
[ -x "$dev/usr/bin/xcodebuild" ] || unhealthy "no xcodebuild in '$dev'; select a full Xcode with xcode-select -s"
inject="$dev/Platforms/MacOSX.platform/Developer/usr/lib/libXCTestBundleInject.dylib"
[ -f "$inject" ] || unhealthy "missing $inject; select a full Xcode with xcode-select -s"

# Sandbox probe (decision 3180): can this Mac launch an ad-hoc-signed app that carries the test
# host's sandbox entitlements? On macOS 27.0.1 a node that cannot create app-sandbox containers
# traps in _libsecinit_appsandbox before any test runs. Runs on the machine MASON checks.
[ "${XCODE_HEALTH_SKIP_PROBE:-}" = 1 ] && exit 0
ents="$(cd "$(dirname "$0")/.." && pwd)/DiskFree/DiskFree/DiskFree.entitlements"
[ -f "$ents" ] || exit 0
probe_id="com.brianinthethecloud.DiskFree.healthprobe"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp" "$HOME/Library/Containers/$probe_id" 2>/dev/null' EXIT
app="$tmp/Probe.app"
mkdir -p "$app/Contents/MacOS"
printf 'int main(void){return 0;}\n' > "$tmp/stub.c"
cat > "$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>$probe_id</string>
<key>CFBundleExecutable</key><string>Probe</string>
<key>CFBundlePackageType</key><string>APPL</string>
</dict></plist>
PLIST
env -u DEVELOPER_DIR /usr/bin/clang -o "$app/Contents/MacOS/Probe" "$tmp/stub.c" 2>/dev/null \
  || unhealthy "sandboxed probe could not be built (no clang)"
env -u DEVELOPER_DIR /usr/bin/codesign --force -s - --entitlements "$ents" "$app" >/dev/null 2>&1 \
  || unhealthy "sandboxed probe could not be signed"
/usr/bin/perl -e 'alarm 60; exec @ARGV or exit 127' "$app/Contents/MacOS/Probe" >/dev/null 2>&1
status=$?
[ "$status" -eq 0 ] || unhealthy "sandboxed probe did not run (status $status); the node cannot create app-sandbox containers"
exit 0
