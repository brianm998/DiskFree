# 1287: the bundle ID is com.brianinthethecloud.DiskFree

Task 1324. Owner decision, 2026-11-27.

## Context

A bundle ID cannot change after the first App Store Connect upload. The previous one was generic and might not have been registrable.

## Decision

The app is `com.brianinthethecloud.DiskFree`, matching the owner's other app (`com.brianinthethecloud.star`) on team G3L75S65V9. The test targets add `Tests` and `UITests`. The log subsystem and the Developer ID package identifier use the app's ID.

No migration is written.

## Consequences

- Existing 0.1.x installs start with fresh settings and history, because the new ID gets a new sandbox container. The owner accepted this.
- The App ID and the Mac App Store provisioning profile must be registered for the new ID before the first upload (see `RELEASE.md`).
