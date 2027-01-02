# 4774 The build number is an integer counter; stamping fails loudly

Task #5028 added `DiskFree/scripts/bump-version.sh` as the single way the
version and build number are written into `DiskFree.xcodeproj/project.pbxproj`
(before, two unguarded perl one-liners inside `release.sh`). Three rules it
establishes are decisions a later change could easily undo.

## The build number defaults to 1, never to the version string

`release.sh` used to do `BUILD_NUMBER="${BUILD_NUMBER:-$VERSION}"`, which
put a string like `0.1.2` into `CURRENT_PROJECT_VERSION` when `--build-number`
was omitted. The MASON release contract fixes the build number as a
monotonic integer counter that only goes up per train, and App Store
processing rejects a non-integer `CFBundleVersion`. The default is now `1`,
and `bump-version.sh` validates the build against `^[1-9][0-9]*$`: a positive
integer only, so `0`, a negative, a decimal or a version-shaped value is a
usage error, not something stamped into the project.

## A stamp that matches nothing fails; it never passes silently

The old perl substitutions rewrote zero lines without complaint when the
pattern stopped matching (a renamed key, a reformatted pbxproj), and the build
continued with the stale version looking like success. `bump-version.sh`
counts the key's lines before and after the substitution and exits non-zero
with a named error if either key matched zero times or the counts disagree.
`release.sh` runs the script before `xcodebuild` under `set -e`, so a failed
stamp aborts the build.

## Exit codes: 2 for usage, 1 for a failed stamp

Usage errors — wrong argument count, a version that is not
`^[0-9]+\.[0-9]+\.[0-9]+$`, a build that is not a positive integer — exit 2
with a usage line on stderr, matching `release.sh`'s own convention. A missing
or unwritable project file, or a pattern that matched zero times, exits 1.
The script takes an optional third argument giving the pbxproj path (used by
`test_bump_version.py` against a fixture); the default resolves relative to
the script, so callers never depend on their working directory.