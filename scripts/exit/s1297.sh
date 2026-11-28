#!/bin/bash
# s1297: only the new bundle ID is used (decision 1287).
set -euo pipefail
cd "$(dirname "$0")/../.."
if git grep -niE 'com\.diskfree' -- . ':!docs/stages'; then
    echo "s1297: old bundle ID found" >&2; exit 1
fi
grep -q 'PRODUCT_BUNDLE_IDENTIFIER = com\.brianinthethecloud\.DiskFree;' DiskFree/DiskFree.xcodeproj/project.pbxproj || { echo "s1297: app bundle ID missing" >&2; exit 1; }
echo "s1297: ok"
