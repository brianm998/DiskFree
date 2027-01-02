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

## App Store

The `app-store` job in `.github/workflows/release.yml` builds a Mac App Store
package (`disk_free_<version>_mas.pkg`, artifact `disk-free-mas`) with
`./release.sh --app-store` and uploads it to App Store Connect with
`xcrun altool`. It does not notarize. Until `MAS_CERTIFICATE_P12_BASE64` exists
the job logs a notice and exits 0, so tag pushes keep working.

On a manual run, the `upload_to_app_store` input (default off) controls whether
the build is uploaded; when off, it is built and validated only. A manual run
with the box ticked fails with an error naming the missing secrets if
`MAS_CERTIFICATE_P12_BASE64` is not set; without the box, or on a tag push, the
missing secret is only a notice.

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

- `test`, `build` and `app-store` run on `macos-26` and select Xcode with the
  workflow-level `XCODE_VERSION` (currently `26.6`); `xcodebuild -version` is
  logged. To bump it, check the macos-26 image list in actions/runner-images and
  edit `XCODE_VERSION` in `release.yml`.
- The build number (`CFBundleVersion`) is `<run_number>.<run_attempt>`, so a
  re-run of a failed job gets a new, unique number.
- The `test` job runs the unit tests (never `DiskFreeUITests`); `build` and
  `app-store` need it.
- A manual run without a `version` input uses the newest `release/*` tag's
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
