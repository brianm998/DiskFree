#!/bin/bash
#
# Stamp MARKETING_VERSION and CURRENT_PROJECT_VERSION into an Xcode
# project file. This is the single checked-in, tested way the version and
# build number get written into the project (release.sh calls it before
# building); the substitutions are the same ones release.sh used to inline.
#
# Usage: bump-version.sh <version> <build> [pbxproj-path]
#
#   <version>      marketing version, three dot-separated integers (e.g. 0.1.3)
#   <build>        build number, a positive integer (e.g. 2)
#   [pbxproj-path] project file to stamp; defaults to this repository's
#                  DiskFree/DiskFree.xcodeproj/project.pbxproj
#
# Every occurrence of each key in the file is stamped. Exit codes:
#   0  success; the stamped values are printed on stdout
#   2  usage error (wrong number of arguments, bad version or build)
#   1  the project file is missing or unwritable, or a key matched zero
#      times — a silently unchanged pbxproj never looks like success

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

usage_error() {
    echo "Error: $1" >&2
    echo "Usage: $0 <version> <build> [pbxproj-path]" >&2
    exit 2
}

[[ $# -ge 2 && $# -le 3 ]] \
    || usage_error "expected <version> <build>, got $# argument(s)"

VERSION="$1"
BUILD="$2"
PBXPROJ="${3:-$SCRIPT_DIR/../DiskFree.xcodeproj/project.pbxproj}"

[[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] \
    || usage_error "version must be three dot-separated integers (e.g. 0.1.3), got '$VERSION'"
[[ "$BUILD" =~ ^[1-9][0-9]*$ ]] \
    || usage_error "build must be a positive integer, got '$BUILD'"

[[ -f "$PBXPROJ" ]] || { echo "Error: no such project file: $PBXPROJ" >&2; exit 1; }
[[ -w "$PBXPROJ" ]] || { echo "Error: project file is not writable: $PBXPROJ" >&2; exit 1; }

# stamp_one <key> <value>
# Counts the key's lines before and after the substitution and fails if the
# pattern matched nothing or the counts disagree, so a half-applied or
# unchanged pbxproj aborts the run.
stamp_one() {
    local key="$1" value="$2" before after
    before=$(grep -c "${key} = " "$PBXPROJ" || true)
    if [[ "$before" -eq 0 ]]; then
        echo "Error: no ${key} pattern matched in $PBXPROJ" >&2
        exit 1
    fi
    perl -pi -e "s/\Q${key}\E = [^;]*/${key} = ${value}/" "$PBXPROJ"
    after=$(grep -cF "${key} = ${value}" "$PBXPROJ" || true)
    if [[ "$after" -ne "$before" ]]; then
        echo "Error: stamped ${before} ${key} line(s) in $PBXPROJ but only ${after} now read '${key} = ${value}'" >&2
        exit 1
    fi
    echo "${key} = ${value} (${after} occurrence(s) stamped)"
}

stamp_one MARKETING_VERSION "$VERSION"
stamp_one CURRENT_PROJECT_VERSION "$BUILD"