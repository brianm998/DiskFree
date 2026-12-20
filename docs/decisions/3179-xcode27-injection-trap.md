# 3179: Xcode 27 injection run dies with SIGTRAP

## Evidence
- Node marmot, Xcode 27.0 (27A266a), MacOSX27.0.sdk. `scripts/test-unit.sh` builds the tests
  ("TEST BUILD SUCCEEDED"), then the app launched with `DYLD_INSERT_LIBRARIES=libXCTestBundleInject.dylib`
  dies with `Trace/BPT trap: 5`. The suite log (task 3398, run r19085) shows it at line 619.
- Reproduced in runs r19125 and r19129 with diagnostics added to the script:
  - no app output and no DiskFree crash report in either DiagnosticReports directory;
  - a rerun with `DYLD_PRINT_LIBRARIES` shows dyld loading every image, including the injection
    library, and finishing ("move loaded to delayed: ..."), then the trap. So the trap is in the
    initializers, before `main`, not in dyld's loading;
  - the ad hoc signature carries `com.apple.security.app-sandbox` (from `DiskFree.entitlements`)
    plus the temporary exceptions Xcode adds for test hosts.
- Sandbox setup runs in libSystem's initializer and traps when it fails. Building the test host
  without the entitlements file (`CODE_SIGN_ENTITLEMENTS=`) made the suite pass on marmot:
  114 tests in 25 suites.

## Unknown
- Which part of sandbox setup refuses this launch under Xcode 27 / the node's macOS (the
  injection variables, the ad hoc signature, or a container for the `masonnode` user). The
  script prints `log show` output for secinit/Sandbox if a trap comes back.

## Decision
- `scripts/test-unit.sh` builds the test host with `CODE_SIGN_ENTITLEMENTS=`, so the test run is
  not sandboxed. The app's code does not depend on the sandbox; release builds keep it.
- The injection variables and library path are unchanged.
- The script keeps the app's exit status and, on failure, prints the status, `xcodebuild -version`,
  the newest DiskFree crash report's exception and first frames, a dyld-traced rerun, sandbox log
  lines and the app's signature.

## Next step
- None needed for the suite. If sandbox-specific behaviour ever needs unit tests, they need a
  launch through testmanagerd (decisions 1201, 1309), not this script.
