#!/bin/bash
# s3427: xcode-health.sh probes that a sandboxed, entitled app can launch (decision 3180).
set -euo pipefail
cd "$(dirname "$0")/../.."
fail() { echo "s3427: $*" >&2; exit 1; }

grep -q 'sandboxed probe did not run' scripts/xcode-health.sh || fail "no probe failure line"
grep -q 'Containers/\$probe_id' scripts/xcode-health.sh || fail "no container cleanup"

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
out="$(DEVELOPER_DIR="$tmp" bash scripts/xcode-health.sh 2>&1)" && fail "passed with no xcodebuild"
[[ "$out" == *"no xcodebuild"* ]] || fail "unexpected reason: $out"

out="$(bash scripts/xcode-health.sh 2>&1)" || fail "real health failed: $out"
[ -z "$out" ] || fail "health printed: $out"
echo "s3427: ok"
