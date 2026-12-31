# 4632 The CI workflow is the landing gate, and it does not freeze

Task #4890 added `.github/workflows/ci.yml` and made it the MASON landing gate
(`.mason/mason.toml`, `[watch.ci]`). Two choices in it are decisions a later
change could easily undo, so they are written down here.

## The gate is `ci.yml`, with no freeze

`[watch.ci]` sets `enabled = true`, `gate = "ci.yml"` and
`freeze_on_gate = false`. **The owner chose no freeze: a red gate shows as a
red card but must not block landing.** The workflow runs on pushes to `main`
and on pull requests targeting it, so the gate's verdict is about the code on
`main` and the change under review, not about a machine's state.

## Why the gate runs `scripts/test-unit.sh`

The workflow's "Unit tests" job runs the project's registered test command
(`[suite.swift]` in `.mason/mason.toml`), `bash scripts/test-unit.sh`, not
`xcodebuild test`:

- the script's output is what the xctest parser counts — it rewrites the Swift
  Testing result lines into the form `xcodebuild test` prints
  (`scripts/test-unit.sh`), so the gate and the local suite parse the same way;
- the script skips `DiskFreeUITests` and launches the app with XCTest's
  injection library, off screen, so no UI-test bundle ever runs and nothing
  shows on the Mac's screen (project rule, `AGENTS.md`/`CLAUDE.md`);
- `xcodebuild test` hangs on an expired DTServiceHub certificate (decisions
  1201, 1309) and needs a development certificate the test nodes lack
  (decision 1132); the script signs ad hoc instead.

## The pins it shares with the Release workflow

`XCODE_VERSION: "27.2"` on `runs-on: xcode-27` — the same pin as `release.yml`,
with the same rule for bumping it: when the runner image's list
(actions/runner-images, `xcode-27-arm64-Readme.md`) drops the version, bump
both workflows together.
