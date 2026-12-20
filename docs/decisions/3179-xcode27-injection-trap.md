# 3179: Xcode 27 injection run dies with SIGTRAP

## Evidence
- Node marmot, Xcode 27.0 (27A266a), MacOSX27.0.sdk. `scripts/test-unit.sh` builds the tests
  ("TEST BUILD SUCCEEDED"), then the app launched with `DYLD_INSERT_LIBRARIES=libXCTestBundleInject.dylib`
  dies with `Trace/BPT trap: 5`. The suite log (task 3398, run r19085) shows it at line 619.
- Reproduced twice. The injection library exists at the computed path (the script checks it).

## Unknown
- Whether the trap is in the app at startup, in dyld or the injection library, or from a changed
  injection contract in Xcode 27. The log has no app output and no crash report.

## Decision
- Injection variables and library path stay as they are; changing them without a crash report is a guess.
- `scripts/test-unit.sh` now keeps the app's exit status and, on failure, prints the status,
  `xcodebuild -version`, and the newest DiskFree crash report's exception and first frames.

## Next step
- Run the swift suite on marmot and read the printed crash summary; its frames decide the follow-up task.
