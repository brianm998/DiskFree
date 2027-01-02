#!/bin/bash

set -e

# Build and notarize the DiskFree app for Developer ID distribution.
#
# Local usage (uses keychain profile "diskfree"):
#   ./release.sh --version 0.8.1 --notarize
#
# App Store uploads need a build number that rises on every upload of the same
# version; pass --build-number N (a positive integer; defaults to 1).
#
# CI usage (uses App Store Connect API key from env vars):
#   ./release.sh --version 0.8.1 --sign "Developer ID Application: ..." --notarize
#
# Required env vars in CI (when --notarize is passed with --sign):
#   APPLE_TEAM_ID, APPLE_API_KEY_PATH, APPLE_API_KEY_ID, APPLE_API_ISSUER_ID
#
# Mac App Store build (mutually exclusive with --notarize and --sign):
#   ./release.sh --version 0.8.1 --build-number 42 --app-store [--upload]
# Archives with the Apple Distribution identity and the Mac App Store
# provisioning profile, exports an app-store-connect .pkg signed with the
# Mac Installer Distribution identity, and writes
# ${out}/disk_free_<version>_mas.pkg. No notarization is involved.
# --validate-only validates only (dry run); --upload validates and then uploads that pkg with `xcrun altool`
# (--validate-app / --upload-app -t macos --apiKey/--apiIssuer). altool was
# chosen over `xcodebuild -exportArchive destination=upload` because it
# validates separately and works with an explicit key file; it finds the key
# via API_PRIVATE_KEYS_DIR, set here to the directory of APPLE_API_KEY_PATH
# (file must be named AuthKey_<id>.p8).
# Required env vars for --app-store: APPLE_TEAM_ID, MAS_PROFILE_UUID
# (UUID or name of the profile for com.brianinthethecloud.DiskFree). For --upload additionally:
# APPLE_API_KEY_PATH, APPLE_API_KEY_ID, APPLE_API_ISSUER_ID.

BUILD_DIR=.build
APP_NAME=DiskFree
VERSION="0.1.2"
BUILD_NUMBER=""
SIGN_IDENTITY=""
NOTARIZE=false
APP_STORE=false
UPLOAD=false
VALIDATE=false

while [[ $# -gt 0 ]]; do
    case $1 in
        --version)  VERSION="$2";       shift 2 ;;
        --build-number) BUILD_NUMBER="$2"; shift 2 ;;
        --sign)     SIGN_IDENTITY="$2"; shift 2 ;;
        --notarize) NOTARIZE=true;      shift ;;
        --app-store) APP_STORE=true;    shift ;;
        --upload)   UPLOAD=true;        shift ;;
        --validate-only) VALIDATE=true; shift ;;
        --out)      BUILD_DIR="$2";     shift 2 ;;
        *) echo "Unknown option: $1"; exit 1 ;;
    esac
done

usage_error() {
    echo "Error: $1" >&2
    echo "Usage: $0 --version V [--build-number N] [--sign ID] [--notarize | --app-store [--upload]] [--out DIR]" >&2
    exit 2
}

if $APP_STORE && $NOTARIZE; then
    usage_error "--app-store and --notarize are mutually exclusive"
fi
if ($UPLOAD || $VALIDATE) && ! $APP_STORE; then
    usage_error "--upload and --validate-only require --app-store"
fi
if $APP_STORE; then
    [[ -n "$MAS_PROFILE_UUID" ]] || usage_error "--app-store requires env MAS_PROFILE_UUID"
    [[ -n "$APPLE_TEAM_ID" ]]    || usage_error "--app-store requires env APPLE_TEAM_ID"
fi
if $UPLOAD || $VALIDATE; then
    [[ -n "$APPLE_API_KEY_PATH" && -n "$APPLE_API_KEY_ID" && -n "$APPLE_API_ISSUER_ID" ]] \
        || usage_error "--upload requires APPLE_API_KEY_PATH, APPLE_API_KEY_ID and APPLE_API_ISSUER_ID"
fi

BUILD_NUMBER="${BUILD_NUMBER:-1}"

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MAS_BUNDLE_ID=com.brianinthethecloud.DiskFree
MAS_CATEGORY=public.app-category.utilities

# altool can print errors and still exit 0 (App Store Connect 500s), so fail
# on a non-zero exit OR any ERROR / *** Error line in its output.
run_altool() {
    local mode="$1" log status
    log="$(mktemp)"
    set +e
    xcrun altool "$mode" -f "$MAS_PKG" -t macos \
        --apiKey "$APPLE_API_KEY_ID" --apiIssuer "$APPLE_API_ISSUER_ID" 2>&1 | tee "$log"
    status=${PIPESTATUS[0]}
    set -e
    python3 "$HERE/scripts/mas_checks.py" altool --exit-code "$status" "$log" \
        || { rm -f "$log"; echo "altool $mode failed" >&2; exit 1; }
    rm -f "$log"
}

# Expand the exported pkg and check entitlements, Info.plist and slices.
verify_mas_pkg() {
    local dir app
    dir="$(mktemp -d)"
    rm -rf "$dir"   # pkgutil --expand-full wants a path that does not exist
    pkgutil --expand-full "$MAS_PKG" "$dir"
    app="$(find "$dir" -maxdepth 4 -name "${APP_NAME}.app" -type d | head -1)"
    [[ -n "$app" ]] || { echo "Error: no ${APP_NAME}.app inside ${MAS_PKG}" >&2; exit 1; }
    codesign -d --entitlements - --xml "$app" > "$dir.ent.plist" 2>/dev/null \
        || codesign -d --entitlements :- "$app" > "$dir.ent.plist"
    lipo -archs "$app/Contents/MacOS/${APP_NAME}" > "$dir.archs"
    python3 "$HERE/scripts/mas_checks.py" pkg \
        --entitlements "$dir.ent.plist" \
        --source-entitlements "$HERE/DiskFree/DiskFree.entitlements" \
        --info-plist "$app/Contents/Info.plist" \
        --archs "$dir.archs" \
        --bundle-id "$MAS_BUNDLE_ID" --version "$VERSION" --build "$BUILD_NUMBER" \
        --category "$MAS_CATEGORY" \
        || { rm -rf "$dir" "$dir.ent.plist" "$dir.archs"; echo "Error: exported pkg failed verification" >&2; exit 1; }
    rm -rf "$dir" "$dir.ent.plist" "$dir.archs"
}


PKG_NAME="${BUILD_DIR}/disk_free_${VERSION}.pkg"

rm -rf "${BUILD_DIR}"
mkdir -p "${BUILD_DIR}"

# Stamp version and build number into the project. The script validates both
# values and fails (set -e aborts the build) if either pattern matched zero
# times, so a silently unchanged pbxproj can never reach xcodebuild.
"$HERE/scripts/bump-version.sh" "$VERSION" "$BUILD_NUMBER" \
    "$HERE/DiskFree.xcodeproj/project.pbxproj"

# CI passes --sign to use manual signing with the imported cert; local builds
# use the project's automatic signing with the developer's own keychain.
CODE_SIGN_FLAGS=()
if [[ -n "$SIGN_IDENTITY" ]]; then
    CODE_SIGN_FLAGS+=(
        "CODE_SIGN_STYLE=Manual"
        "CODE_SIGN_IDENTITY=${SIGN_IDENTITY}"
        "DEVELOPMENT_TEAM=${APPLE_TEAM_ID}"
        "OTHER_CODE_SIGN_FLAGS=--timestamp --options=runtime"
    )
fi

if $APP_STORE; then
    CODE_SIGN_FLAGS=(
        "CODE_SIGN_STYLE=Manual"
        "CODE_SIGN_IDENTITY=Apple Distribution"
        "DEVELOPMENT_TEAM=${APPLE_TEAM_ID}"
        "PROVISIONING_PROFILE_SPECIFIER=${MAS_PROFILE_UUID}"
    )
fi

xcodebuild \
    -project "DiskFree.xcodeproj" \
    -scheme "DiskFree" \
    -configuration "Release" \
    -destination "generic/platform=macOS" \
    -archivePath "${BUILD_DIR}/DiskFree.xcarchive" \
    ONLY_ACTIVE_ARCH=NO \
    "ARCHS=arm64 x86_64" \
    "${CODE_SIGN_FLAGS[@]}" \
    archive

if $APP_STORE; then
    MAS_PKG="${BUILD_DIR}/disk_free_${VERSION}_mas.pkg"
    cat > "${BUILD_DIR}/ExportOptions.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>destination</key>
    <string>export</string>
    <key>method</key>
    <string>app-store-connect</string>
    <key>signingStyle</key>
    <string>manual</string>
    <key>signingCertificate</key>
    <string>Apple Distribution</string>
    <key>installerSigningCertificate</key>
    <string>${MAS_INSTALLER_CERT:-3rd Party Mac Developer Installer}</string>
    <key>teamID</key>
    <string>${APPLE_TEAM_ID}</string>
    <key>provisioningProfiles</key>
    <dict>
        <key>com.brianinthethecloud.DiskFree</key>
        <string>${MAS_PROFILE_UUID}</string>
    </dict>
</dict>
</plist>
PLIST

    echo "exporting archive for the Mac App Store"
    xcodebuild \
        -exportArchive \
        -archivePath "${BUILD_DIR}/DiskFree.xcarchive" \
        -exportOptionsPlist "${BUILD_DIR}/ExportOptions.plist" \
        -exportPath "${BUILD_DIR}/AppStore"

    EXPORTED_PKG=$(ls "${BUILD_DIR}"/AppStore/*.pkg | head -1)
    mv "$EXPORTED_PKG" "$MAS_PKG"

    verify_mas_pkg

    if $UPLOAD || $VALIDATE; then
        export API_PRIVATE_KEYS_DIR="$(cd "$(dirname "$APPLE_API_KEY_PATH")" && pwd)"
        run_altool --validate-app
        if $UPLOAD; then
            run_altool --upload-app
            echo "uploaded ${MAS_PKG} to App Store Connect"
        fi
    fi
    echo "Mac App Store package in ${MAS_PKG}"
    exit 0
fi

if [[ -n "$SIGN_IDENTITY" ]]; then
    cat > "${BUILD_DIR}/ExportOptions.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>destination</key>
    <string>export</string>
    <key>method</key>
    <string>developer-id</string>
    <key>signingStyle</key>
    <string>manual</string>
    <key>signingCertificate</key>
    <string>Developer ID Application</string>
    <key>teamID</key>
    <string>${APPLE_TEAM_ID}</string>
</dict>
</plist>
PLIST
else
    cat > "${BUILD_DIR}/ExportOptions.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>destination</key>
    <string>export</string>
    <key>method</key>
    <string>developer-id</string>
    <key>signingStyle</key>
    <string>automatic</string>
</dict>
</plist>
PLIST
fi

echo "exporting archive"

xcodebuild \
    -exportArchive \
    -archivePath "${BUILD_DIR}/DiskFree.xcarchive" \
    -exportOptionsPlist "${BUILD_DIR}/ExportOptions.plist" \
    -exportPath "${BUILD_DIR}/AdHoc"

ditto \
    -c -k --sequesterRsrc --keepParent \
    "${BUILD_DIR}/AdHoc/${APP_NAME}.app" \
    "${BUILD_DIR}/${APP_NAME}-for-notarization.zip"

notarize_submit() {
    local target="$1"
    if [[ -n "$APPLE_API_KEY_PATH" && -n "$APPLE_API_KEY_ID" && -n "$APPLE_API_ISSUER_ID" ]]; then
        xcrun notarytool submit "$target" \
              --key "$APPLE_API_KEY_PATH" \
              --key-id "$APPLE_API_KEY_ID" \
              --issuer "$APPLE_API_ISSUER_ID" \
              --wait
    else
        xcrun notarytool submit "$target" \
              --keychain-profile "diskfree" \
              --wait
    fi
}

if $NOTARIZE; then
    notarize_submit "${BUILD_DIR}/${APP_NAME}-for-notarization.zip"
    xcrun stapler staple "${BUILD_DIR}/AdHoc/${APP_NAME}.app"
fi

# Derive pkg signing identity from app signing identity when available
if [[ -n "$SIGN_IDENTITY" ]]; then
    PKG_SIGN_IDENTITY="${SIGN_IDENTITY/Developer ID Application/Developer ID Installer}"
    PKG_SIGN_ARG=(--sign "$PKG_SIGN_IDENTITY")
else
    PKG_SIGN_ARG=(--sign "Developer ID Installer: Brian Martin (G3L75S65V9)")
fi

pkgbuild \
    --root "${BUILD_DIR}/AdHoc/${APP_NAME}.app" \
    --identifier com.brianinthethecloud.DiskFree \
    --version "${VERSION}" \
    --install-location "/Applications/${APP_NAME}.app" \
    "${PKG_SIGN_ARG[@]}" \
    "$PKG_NAME"

if $NOTARIZE; then
    notarize_submit "$PKG_NAME"
    xcrun stapler staple "$PKG_NAME"
fi

echo "signed, notarized and stapled results packaged up in ${PKG_NAME}"
