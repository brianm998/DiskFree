# 3180 Probe app-sandbox launch in the health check

## Context

Node marmot (macOS 27.0.1) cannot create app-sandbox containers in its suite session, so the sandboxed test host traps in `_libsecinit_appsandbox` (SIGTRAP, 133) and the `swift` suite is red for any change. Decision 1132 keeps the test host sandboxed.

## Decision

`scripts/xcode-health.sh` (decision 1309) launches a sandboxed stub signed with the app's entitlements and reports an unhealthy environment if it fails.

## Consequences

- MASON runs health checks on the coordinator (decision 1309), so this does not mark marmot unhealthy. The fix for marmot stays node-side (run the node agent in a GUI session for its user, or keep the `swift` suite off it), which is the owner's.
- `XCODE_HEALTH_SKIP_PROBE=1` skips the probe (used by s1319 with a fake Xcode).
- macOS may refuse to delete the probe container (Operation not permitted); it is one small directory, reused by every run.
