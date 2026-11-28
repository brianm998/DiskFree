# 1309 A broken Xcode is an environment failure

## Context

With Xcode 26.1.1's DTServiceHub certificate expired (decision 1201), every task hung for 30 minutes per round in `xcodebuild test` and was failed as if its code were at fault.

## Decision

The `swift` suite uses `[environment.xcode]`, whose health check is `scripts/xcode-health.sh`. It runs `codesign --verify --check-expiration` on the DTServiceHub of the Xcode that `xcode-select -p` names, and fails if that file is missing or rejected. While it fails, MASON waits and retries and charges no task.

`--check-expiration` is required: plain `codesign --verify` accepts the expired DTServiceHub.

The command in `.mason/mason.toml` passes when the script is absent, so a branch cut before the script existed is tested as before instead of waiting for ever.

## Consequences

- MASON runs health checks on the coordinator, so a broken Xcode there holds the `swift` suite even if a node that would run it has a working one.
- The check covers this failure only. A future Xcode that moves DTServiceHub fails the check with a line saying so, and the path in the script then needs updating.
