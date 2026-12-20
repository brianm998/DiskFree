#!/bin/bash
# Runs DiskFreeTests without `xcodebuild test`, which hangs when DTServiceHub's signing
# certificate has expired (decisions 1201, 1309). Builds the tests, then launches the app
# with XCTest's injection library; the app sees XCTestBundlePath and stays off screen.
# DiskFreeUITests is never loaded.
set -euo pipefail
cd "$(dirname "$0")/../DiskFree"

# Ad hoc signing, and no hardened runtime so the injection library can load. Test builds only.
# No entitlements file either: an ad hoc signed, sandboxed app launched from a shell with the
# injection variables dies in sandbox setup with SIGTRAP before main (decision 3179).
args=(-project DiskFree.xcodeproj -scheme DiskFree -destination 'platform=macOS'
    -skip-testing:DiskFreeUITests CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY=- DEVELOPMENT_TEAM=
    ENABLE_HARDENED_RUNTIME=NO CODE_SIGN_ENTITLEMENTS=)

xcodebuild build-for-testing "${args[@]}" 2>&1

products="$(xcodebuild -showBuildSettings -project DiskFree.xcodeproj -scheme DiskFree \
    -destination 'platform=macOS' 2>/dev/null |
    awk -F' = ' '/^ *BUILT_PRODUCTS_DIR =/ {print $2; exit}')"
app="$products/DiskFree.app/Contents/MacOS/DiskFree"
bundle="$products/DiskFree.app/Contents/PlugIns/DiskFreeTests.xctest"
dev="${DEVELOPER_DIR:-$(/usr/bin/xcode-select -p)}/Platforms/MacOSX.platform/Developer"
inject="$dev/usr/lib/libXCTestBundleInject.dylib"
for f in "$app" "$bundle" "$inject"; do
    [ -e "$f" ] || { echo "test-unit: missing $f" >&2; exit 1; }
done
libs="$dev/Library/Frameworks:$dev/Library/PrivateFrameworks:$dev/usr/lib:$products"

# Swift Testing's result lines are rewritten into the form `xcodebuild test` prints, so one
# parser counts them together with XCTest's. pipefail keeps the app's exit status.
# The app's output goes to a file first, so its exit status survives and a crash can be reported.
out="$(mktemp)"; marker="$(mktemp)"
trap 'rm -f "$out" "$marker"' EXIT
status=0
DYLD_INSERT_LIBRARIES="$inject" DYLD_FRAMEWORK_PATH="$libs" DYLD_LIBRARY_PATH="$libs" \
    XCInjectBundleInto="$app" XCTestBundlePath="$bundle" "$app" >"$out" 2>&1 || status=$?
LC_ALL=C sed -E "/ Test run /!s/^[^ A-Za-z]+ +Test (.+) (passed|failed) after .*/Test case '\1' \2/" "$out"

if [ "$status" -ne 0 ]; then
    echo "test-unit: the app exited with status $status (signal $((status > 128 ? status - 128 : 0)))" >&2
    xcodebuild -version >&2 || true
    sleep 5 # the crash report is written after the process dies
    ips="$(find "$HOME/Library/Logs/DiagnosticReports" /Library/Logs/DiagnosticReports -name 'DiskFree*.ips' -newer "$marker" \
        -exec ls -t {} + 2>/dev/null | head -1 || true)"
    echo "test-unit: user $(id -un), HOME=$HOME" >&2
    if [ -n "$ips" ]; then
        echo "test-unit: crash report $ips" >&2
        grep -o '"exception" *: *{[^}]*}' "$ips" | head -1 >&2 || true
        echo "test-unit: first 15 frames in the report:" >&2
        grep -o '"symbol" *: *"[^"]*"' "$ips" | head -15 >&2 || true
    else
        echo "test-unit: no new DiskFree crash report found" >&2
        # Rerun with dyld tracing: the last lines before the trap show what was loading.
        echo "test-unit: rerunning with DYLD_PRINT_LIBRARIES (last 40 lines):" >&2
        DYLD_PRINT_LIBRARIES=1 DYLD_PRINT_TO_STDERR=1 DYLD_INSERT_LIBRARIES="$inject" \
            DYLD_FRAMEWORK_PATH="$libs" DYLD_LIBRARY_PATH="$libs" XCInjectBundleInto="$app" \
            XCTestBundlePath="$bundle" "$app" 2>&1 | tail -40 >&2 || true
        echo "test-unit: sandbox and secinit messages of the last 2 minutes:" >&2
        /usr/bin/log show --last 2m --style compact \
            --predicate 'process == "DiskFree" OR sender == "libsystem_secinit.dylib" OR sender == "Sandbox"' \
            2>&1 | tail -30 >&2 || true
        echo "test-unit: signature of the app:" >&2
        codesign -dvv --entitlements - "$app" 2>&1 | head -30 >&2 || true
    fi
fi
exit "$status"
