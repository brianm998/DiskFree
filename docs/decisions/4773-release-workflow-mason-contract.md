# 4773 The Release workflow serves MASON's release train: draft-only, assets-only

Task #5025 reworked `.github/workflows/release.yml` to the MASON `disk-free`
release contract, fixed by the release-setup session of 2027-01-01: **MASON
creates the tag `release/{version}-{build}` and the draft GitHub release with
its own notes; the workflow builds, signs, notarizes and attaches assets onto
that existing draft, and never creates, publishes or annotates a release.**
The workflow adapts to the contract, not the reverse. The choices below are
ones a later change could easily undo, so they are written down here.

## The build number is the train's integer

`CFBundleVersion` comes from the tag's `-<build>` suffix on a tag push, or the
`build` input on a dispatch. The old `<run_number>.<run_attempt>` scheme is
gone: it could repeat or go backwards relative to MASON's counter, and App
Store Connect rejects a build number that does not rise. A tag without a build
suffix (the old version-only tags, e.g. `release/0.1.1`) fails with a clear
error instead of triggering a build — those tags are history.

## Secrets are checked before build minutes

The `check-secrets` job runs first, on `ubuntu-latest`, and names every
missing secret: the seven Developer ID secrets always, the three `MAS_*`
secrets when `upload_to_app_store` is ticked. **It runs even for `dry_run`** —
a dry run must prove the signing path works. Consequently the build job can no
longer produce an unsigned package: the silent "skipping signing" path is gone
and the cert step fails when the certificate secret is empty.

## The CI gate, and its override

`ci-gate` (job permissions `contents: read`, `actions: read`) fails unless the
newest `ci.yml` run for `github.sha` concluded `success` — the same verdict
`ci.yml` gives MASON landing (`.mason/mason.toml` `[watch.ci]`, decision
4632), applied to the commit being released. The `ignore_ci` input is the
owner's override: it logs `::warning::CI gate overridden by owner` with the
reason and continues. It is an input, not a repository setting, so every use
is visible in the run.

## dry_run semantics

A dispatched `dry_run` builds and produces the `disk-free-macos` artifact but
touches nothing public: the asset-attach job is skipped
(`if: ${{ !inputs.dry_run }}`), and the App Store path is forced to
`--validate-only` — `uploaded=true` is never set, so TestFlight cannot fire.
A dry run must create or modify no release.

## Assets-only upload, nothing public

The attach step is `gh release upload "<tag>" <artifacts> --clobber` with the
workflow token; a missing draft fails with `::error::no draft release for
<tag> — MASON creates it before dispatch`. The softprops/action-gh-release job
is deleted, and no step may create or publish a release, set `make_latest`, or
submit to the App Store for review. `altool --upload-app` stays (a private App
Store Connect upload, not a public act); review submission stays a manual owner
step (`RELEASE.md`).

## Dispatch inputs travel through env, not the shell

`${{ inputs.* }}` is no longer interpolated into any `run:` script; every
value reaches the shell through `env:`. Dispatch inputs are attacker-controllable
strings for anyone who can dispatch, and interpolation is a script-injection
path. This also made the version step's logic extractable: `scripts/exit/s5020.sh`
runs it for real against the three tag/dispatch cases the ticket names.
