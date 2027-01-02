# Disk Free — Release Notes

## 1.0.0 — Mac App Store release (prepared, never released)

The 1.0.0 Mac App Store work was prepared but never released: DiskFree has never
shipped through App Store Connect. The first build MASON ships of the `disk-free`
train is **0.1.2**, with the build-number counter starting at **1**. The list below
is the pending 1.0.0 content — what the prepared Mac App Store release would ship
when that release happens.

**Volumes**
- Finds NFS and WebDAV shares as well as SMB and AFP, remembers shares across relaunches, and rejects samples taken from the wrong mount
- Local volumes are identified by UUID rather than name, so renames no longer split a volume's history
- Mounts, unmounts and renames are picked up immediately; unplugged volumes show as not connected
- Read-only local volumes are listed and marked read-only (disk images are excluded)
- New volumes are shown by default, and volumes you hide stay hidden across launches
- Network volumes now get low-space alerts too, with hysteresis so they do not repeat

**Charts and display**
- Cheaper chart updates, with gaps shown where no data was collected
- Sizes are shown like Finder (decimal units)
- The low-space indicator pulses briefly instead of blinking forever, and respects Reduce Motion; colours adapt to Dark Mode

**Reliability**
- Volume checks run off the main thread with timeouts, so one slow or hung volume no longer stalls the others
- History is saved every 5 minutes, atomically; settings are decoded tolerantly and polling settings are clamped to sane ranges
- Changing the alert thresholds applies to volumes already shown
- One main window with a single app-level model, and a real About panel

**App Store**
- Sandboxed, with no file-access entitlement beyond the sandbox itself
- New app icon, privacy manifest and privacy policy; no data is collected

**Storage**
- History and settings are JSON files in the app's sandbox container (`~/Library/Containers/com.brianinthethecloud.DiskFree/Data/Documents`), not your own Documents folder. Files from earlier, unsandboxed versions are not migrated.

## 0.1.0 — Initial Release

First public release of Disk Free, a free and open-source macOS app for monitoring
free space across local and network volumes in real time.

### Features

**Volume monitoring**
- Tracks free and used space on all mounted local volumes (internal, external, ejectable)
- Supports network volumes over SMB and AFP, queried in parallel with a timeout to avoid hangs
- Configurable polling intervals — local volumes default to every 4 seconds, network volumes every 30 seconds
- Historical data retained for a configurable window (default: 60 minutes) and reloaded on next launch

**Charts**
- Line charts showing free/used space trends over time
- Two layouts: *Combined* (all volumes in one chart) or *Separate* (one chart per volume)
- Toggle free-space and used-space traces independently
- Volumes are colour-coded by fullness — blue when empty, shifting to red as they fill up
- Adjustable legend font size

**Audio alerts**
- Spoken warnings when free space on any volume drops below a configurable threshold (default: 100 GB)
- Spoken errors at a second, lower threshold (default: 20 GB)
- Independent voice selection for warnings and errors
- Alerts fire only on threshold crossings, not continuously

**Settings**
- Per-volume opt-in/opt-out for both local and network volumes
- Select All / Clear All shortcuts for local volume list
- All settings and historical records persist to the Documents folder as JSON

### Requirements

- macOS 15.0 or later

## MASON release train

Releases are driven by MASON, not by hand: MASON creates the tag
`release/{version}-{build}` and the **draft** GitHub release with its own
notes, and the tag push triggers `.github/workflows/release.yml`. The workflow
builds, signs, notarizes and **attaches the built packages to that existing
draft** (`gh release upload … --clobber`); it never creates, publishes or
annotates a release, and nothing is submitted to the App Store for review (that
stays a manual owner step, below). If no release exists for the tag, the attach
job fails with `no draft release for <tag> — MASON creates it before dispatch`.

Two gates run on `ubuntu-latest`, before any Xcode job and before any build
minute is spent:

- **check-secrets** names every missing signing secret and fails. The Developer
  ID set (`APPLE_CERTIFICATE_P12_BASE64`, `APPLE_CERTIFICATE_PASSWORD`,
  `KEYCHAIN_PASSWORD`, `APPLE_TEAM_ID`, `APPLE_API_KEY_P8_BASE64`,
  `APPLE_API_KEY_ID`, `APPLE_API_ISSUER_ID`) is always required; the Mac App
  Store set (`MAS_CERTIFICATE_P12_BASE64`, `MAS_CERTIFICATE_PASSWORD`,
  `MAS_PROVISIONING_PROFILE_BASE64`) is required when `upload_to_app_store` is
  ticked. It runs even for `dry_run`, so a dry run proves the signing path, and
  the build job can no longer produce an unsigned package.
- **ci-gate** fails unless the newest `ci.yml` run for the commit being built
  concluded `success` (the same verdict `ci.yml` gives MASON landing); the
  `ignore_ci` input overrides it with a `::warning::CI gate overridden by owner`
  log line.

Dispatch inputs: `version`, `build` (the train's integer build number —
required for a dispatched build, and the `CFBundleVersion` used), `dry_run`
(build and produce the `disk-free-macos` artifact but skip the asset attach and
force App Store validate-only), `ignore_ci` and `upload_to_app_store`. A tag
push resolves the version and build from the tag itself; a tag without a
`-<build>` suffix fails with an error saying MASON tags releases as
`release/{version}-{build}`.

## App Store

The `app-store` job in `.github/workflows/release.yml` builds a Mac App Store
package (`disk_free_<version>_mas.pkg`, artifact `disk-free-mas`) with
`./release.sh --app-store` and uploads it to App Store Connect with
`xcrun altool`. It does not notarize. Until `MAS_CERTIFICATE_P12_BASE64` exists
the job logs a notice and exits 0, so tag pushes keep working.

On a dispatched run, the `upload_to_app_store` input (default off) controls
whether the build is uploaded; when off, it is built and validated only. A
dispatched run with the box ticked fails in `check-secrets` — before any build
minute is spent — naming the missing `MAS_*` secrets; without the box, or on a
tag push, the missing secret is only a notice. With `dry_run` true the job is
forced to `--validate-only` and never uploads.

### Upload safeguards

The checks live in `DiskFree/scripts/mas_checks.py` (unit-tested by
`python3 -m unittest discover DiskFree/scripts`, which the `test` job also runs):

- When `MAS_CERTIFICATE_P12_BASE64` is set, the job first names every other
  missing secret (`MAS_CERTIFICATE_PASSWORD`, `MAS_PROVISIONING_PROFILE_BASE64`,
  `KEYCHAIN_PASSWORD`, `APPLE_TEAM_ID`, `APPLE_API_*`) and fails. It also checks,
  before archiving, that the profile's application identifier is
  `<team>.com.brianinthethecloud.DiskFree` and that it is not a development
  profile (no `ProvisionedDevices`).
- The installer identity (`3rd Party Mac Developer Installer` or
  `Mac Installer Distribution`) is chosen from the names actually in the
  keychain; the job fails if neither is present for the team.
- After export, `release.sh` expands the pkg and fails unless the app's
  entitlements are those in `DiskFree.entitlements` plus only the
  profile-added keys, none false; the Info.plist has the expected bundle ID,
  version, build number, category and `ITSAppUsesNonExemptEncryption` = false;
  and the binary has arm64 and x86_64 slices.
- `altool` can print errors and exit 0, so `--validate-app` and `--upload-app`
  fail on a non-zero exit or any `ERROR` / `*** Error` line.
- The TestFlight step re-fetches the release tag first, because checkout can
  turn an annotated tag into a lightweight one that has lost its message.

### Toolchain, build number and tests

- `test`, `build` and `app-store` run on the `xcode-27` runner image and select
  Xcode with the workflow-level `XCODE_VERSION` (currently `27.2`);
  `xcodebuild -version` is logged. To bump it, check the xcode-27 image list in
  actions/runner-images and edit `XCODE_VERSION` in `release.yml`.
- The build number (`CFBundleVersion`) is the release train's integer: on a tag
  push, the `-<build>` suffix of `release/{version}-{build}`; on a dispatched
  run, the `build` input. A dispatched run without an integer `build` input
  fails in the version job, and a pushed tag without a build suffix fails with
  the documented error.
- The `test` job runs the unit tests (never `DiskFreeUITests`); `build` and
  `app-store` need it, and `test` additionally needs `check-secrets` and
  `ci-gate`, so no Xcode job starts before both gates pass.
- A dispatched run without a `version` input uses the newest `release/*` tag's
  version, falling back to `release.sh` only when there is no tag.

### GitHub secrets (added by hand)

- `MAS_CERTIFICATE_P12_BASE64` — one .p12 containing both the Apple Distribution
  and the Mac Installer Distribution (3rd Party Mac Developer Installer) identities
- `MAS_CERTIFICATE_PASSWORD` — password of that .p12
- `MAS_PROVISIONING_PROFILE_BASE64` — the Mac App Store provisioning profile for `com.brianinthethecloud.DiskFree`
- Reused from the Developer ID path: `APPLE_TEAM_ID`, `KEYCHAIN_PASSWORD`,
  `APPLE_API_KEY_P8_BASE64`, `APPLE_API_KEY_ID`, `APPLE_API_ISSUER_ID`
  (the API key needs the App Manager or Admin role)

### Manual App Store Connect steps

1. Register the App ID `com.brianinthethecloud.DiskFree` (Certificates, Identifiers & Profiles).
2. Create the app record in App Store Connect (name, bundle ID, SKU, category, privacy details, screenshots).
3. Run the release workflow so the build uploads. With `TESTFLIGHT_GROUPS` set (see below) it also waits for processing and hands the build to TestFlight.
4. In App Store Connect, select the uploaded build on the version page and submit it for review.

### TestFlight

After a real upload (not validate-only), the `app-store` job runs
`DiskFree/scripts/testflight.py` when the repository **variable**
`TESTFLIGHT_GROUPS` is set: a comma-separated list of TestFlight group names
(e.g. `Internal,Beta Testers`). With it unset the step is skipped. The script
waits up to 30 minutes for processing, sets "What to Test" (en-US) from the tag
message or the commit subjects since the previous `release/*` tag, adds the
build to each group and, if any group is external, submits the build for Beta
App Review (skipped if a submission already exists). A group name that does not
exist fails the step.

The API key (`APPLE_API_KEY_ID`) needs the **App Manager** role (or Admin).

One-time manual setup in App Store Connect:

1. Create the TestFlight groups named in `TESTFLIGHT_GROUPS` (internal and/or external).
2. For external testing, fill in TestFlight Test Information: beta app
   description, feedback email, and the beta app review contact.

Run the script's tests with `python3 -m unittest discover DiskFree/scripts`.
