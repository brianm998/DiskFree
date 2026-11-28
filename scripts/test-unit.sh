#!/bin/bash
# Runs DiskFreeTests without `xcodebuild test`, which hangs when DTServiceHub's signing
# certificate has expired (decisions 1201, 1309). Builds the tests, then launches the app
# with XCTest's injection library; the app sees XCTestBundlePath and stays off screen.
# DiskFreeUITests is never loaded.
set -euo pipefail
cd "$(dirname "$0")/../DiskFree"

# Ad hoc signing, and no hardened runtime so the injection library can load. Test builds only.
args=(-project DiskFree.xcodeproj -scheme DiskFree -destination 'platform=macOS'
    -skip-testing:DiskFreeUITests CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY=- DEVELOPMENT_TEAM=
    ENABLE_HARDENED_RUNTIME=NO)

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
DYLD_INSERT_LIBRARIES="$inject" DYLD_FRAMEWORK_PATH="$libs" DYLD_LIBRARY_PATH="$libs" \
    XCInjectBundleInto="$app" XCTestBundlePath="$bundle" "$app" 2>&1 |
    LC_ALL=C sed -E "/ Test run /!s/^[^ A-Za-z]+ +Test (.+) (passed|failed) after .*/Test case '\1' \2/"
