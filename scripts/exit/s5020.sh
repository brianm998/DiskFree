#!/bin/bash
# s5020: the Release workflow serves MASON's disk-free release train (task #5025):
# build/dry_run/ignore_ci inputs, the train's integer build number, a secrets
# check and a CI gate before any build minute, and an assets-only upload onto
# the draft MASON created. See docs/decisions/4773-release-workflow-mason-contract.md.
set -euo pipefail
cd "$(dirname "$0")/../.."
wf=.github/workflows/release.yml
fail() { echo "s5020: $*" >&2; exit 1; }

[[ -f "$wf" ]] || fail "$wf not found"

# Job blocks: the lines between a 2-space-indented job key and the next one.
job_block() {
  awk -v job="  $1:" '
    $0 == job {f=1; next}
    f && /^  [^ ]/ {exit}
    f {print}
  ' "$wf"
}
# Dispatch-input blocks: the lines between a 6-space-indented input key and
# the next key at that level (or any shallower one).
input_block() {
  awk -v name="      $1:" '
    $0 == name {f=1; next}
    f && (/^      [^ ]/ || /^  [^ ]/ || /^[^ ]/) {exit}
    f {print}
  ' "$wf"
}

# ── Triggers and inputs ────────────────────────────────────────────────────────
grep -q "tags: \['release/\*'\]" "$wf" || fail "the release/* tag trigger is gone"
for inp in version build dry_run ignore_ci upload_to_app_store; do
  grep -q "^      $inp:" "$wf" || fail "dispatch input $inp is missing"
done
for inp in dry_run ignore_ci upload_to_app_store; do
  b="$(input_block "$inp")"
  [[ "$b" == *"type: boolean"* ]] || fail "input $inp is not a boolean"
  [[ "$b" == *"default: false"* ]] || fail "input $inp does not default to false"
done
b="$(input_block build)"
[[ "$b" == *"required: false"* ]] || fail "the build input should be required: false"

# ── The build number is the train's integer, never a run counter ──────────────
! grep -q 'run_number' "$wf"  || fail "github.run_number is still used"
! grep -q 'run_attempt' "$wf" || fail "github.run_attempt is still used"

# ── Job structure and the Xcode pin ────────────────────────────────────────────
grep -q 'XCODE_VERSION: "27.2"' "$wf" || fail "the XCODE_VERSION pin changed"
for j in version check-secrets ci-gate test build app-store upload-assets; do
  grep -q "^  $j:" "$wf" || fail "job $j is missing"
done
! grep -q '^  release-publish:' "$wf" || fail "the release-publish job is back"

# ── check-secrets: before any Xcode job, names every missing secret ───────────
cs="$(job_block check-secrets)"
[[ "$cs" == *"runs-on: ubuntu-latest"* ]] || fail "check-secrets does not run on ubuntu-latest"
[[ "$cs" != *"xcode"* ]] || fail "check-secrets must not run on an Xcode runner"
for s in APPLE_CERTIFICATE_P12_BASE64 APPLE_CERTIFICATE_PASSWORD KEYCHAIN_PASSWORD \
         APPLE_TEAM_ID APPLE_API_KEY_P8_BASE64 APPLE_API_KEY_ID APPLE_API_ISSUER_ID; do
  [[ "$cs" == *"$s"* ]] || fail "check-secrets does not check $s"
done
for s in MAS_CERTIFICATE_P12_BASE64 MAS_CERTIFICATE_PASSWORD MAS_PROVISIONING_PROFILE_BASE64; do
  [[ "$cs" == *"$s"* ]] || fail "check-secrets does not check $s (required when upload_to_app_store is ticked)"
done
[[ "$cs" != *"dry_run"* ]] || fail "check-secrets must run even for dry_run"
grep -q 'needs: \[version, check-secrets, ci-gate\]' "$wf" \
  || fail "the test job does not need check-secrets and ci-gate"

# ── ci-gate: green ci.yml on the commit, overridable by the owner ─────────────
cg="$(job_block ci-gate)"
[[ "$cg" == *"needs: [check-secrets]"* ]] || fail "ci-gate does not need check-secrets"
[[ "$cg" == *"actions: read"* ]] || fail "ci-gate lacks actions: read"
[[ "$cg" == *"gh run list"* ]] || fail "ci-gate does not look ci.yml runs up"
[[ "$cg" == *"--workflow ci.yml"* ]] || fail "ci-gate does not filter on ci.yml"
[[ "$cg" == *"--commit"* ]] || fail "ci-gate does not filter on the commit"
[[ "$cg" == *'== "success"'* ]] || fail "ci-gate does not check for a success conclusion"
[[ "$cg" == *"::warning::CI gate overridden by owner"* ]] || fail "ci-gate has no override warning"
[[ "$cg" == *"IGNORE_CI"* ]] || fail "ci-gate does not read the ignore_ci input"

# ── build: never an unsigned package ───────────────────────────────────────────
! grep -q 'skipping signing' "$wf" || fail "the silent skip-signing path is back"
bd="$(job_block build)"
[[ "$bd" != *"has_cert"* ]] || fail "the build job still branches on has_cert"
[[ "$bd" == *"refusing to build an unsigned package"* ]] \
  || fail "the cert step does not fail on a missing APPLE_CERTIFICATE_P12_BASE64"
[[ "$bd" == *"find-identity"* ]] || fail "the Developer ID identity-presence checks are gone"
[[ "$bd" == *'--sign "$SIGN_IDENTITY" --notarize'* ]] \
  || fail "the build step does not always sign and notarize"

# ── app-store: dry_run forces validate-only ───────────────────────────────────
asb="$(job_block app-store)"
[[ "$asb" == *"DRY:"* && "$asb" == *"inputs.dry_run"* ]] || fail "the app-store job does not read dry_run"
[[ "$asb" == *'"$DO_UPLOAD" == "true" && "$DRY" != "true"'* ]] \
  || fail "the App Store upload does not honour dry_run"

# ── upload-assets: attach onto the MASON draft, nothing public ────────────────
for bad in 'release-publish' 'action-gh-release' 'generate_release_notes' 'make_latest' '--draft'; do
  ! grep -q -- "$bad" "$wf" || fail "$bad is still in the workflow"
done
grep -q 'if: ${{ !inputs.dry_run }}' "$wf" || fail "upload-assets is not skipped for dry_run"
ua="$(job_block upload-assets)"
[[ "$ua" == *"gh release view"* ]] || fail "upload-assets does not check for the draft release"
[[ "$ua" == *"gh release upload"* ]] || fail "upload-assets does not upload assets"
[[ "$ua" == *"--clobber"* ]] || fail "the upload is not --clobber"
[[ "$ua" == *"::error::no draft release for"* && "$ua" == *"MASON creates it before dispatch"* ]] \
  || fail "no 'no draft release for <tag> — MASON creates it before dispatch' error"

# ── Release-trace markers for humans ───────────────────────────────────────────
for n in check-secrets ci-gate test build upload; do
  for w in start done fail; do
    grep -q "::release-step $n $w" "$wf" || fail "no ::release-step $n $w marker"
  done
done

# ── Docs ──────────────────────────────────────────────────────────────────────
! grep -q 'run_number' RELEASE.md || fail "RELEASE.md still describes run-number build numbers"
! grep -q 'generate_release_notes' RELEASE.md || fail "RELEASE.md still describes generated release notes"
grep -q 'MASON release train' RELEASE.md || fail "RELEASE.md does not describe the MASON release train"
[[ -f docs/stages/s5020.md ]] || fail "no stage note docs/stages/s5020.md"
ls docs/decisions/4773-*.md >/dev/null 2>&1 || fail "no decision record docs/decisions/4773-*.md"

# ── Structural YAML check when PyYAML is importable ───────────────────────────
if python3 -c 'import yaml' 2>/dev/null; then
  python3 - "$wf" <<'PY' || fail "the workflow YAML does not match the contract"
import sys, yaml
d = yaml.safe_load(open(sys.argv[1]))
assert list(d["jobs"]) == ["version", "check-secrets", "ci-gate", "test",
                           "build", "app-store", "upload-assets"], list(d["jobs"])
inp = d[True]["workflow_dispatch"]["inputs"]
assert set(inp) == {"version", "build", "dry_run", "ignore_ci",
                    "upload_to_app_store"}, set(inp)
for name in ("dry_run", "ignore_ci", "upload_to_app_store"):
    assert inp[name]["type"] == "boolean" and inp[name]["default"] is False, name
assert d["env"]["XCODE_VERSION"] == "27.2"
print("s5020: yaml ok")
PY
fi

# ── The version step, run for real: tag pushes and dispatches ─────────────────
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
python3 - "$wf" "$tmp/ver-step.sh" <<'PY' || fail "could not extract the version step"
import sys
path, out = sys.argv[1], sys.argv[2]
lines = open(path).read().split("\n")
start = next((i for i, l in enumerate(lines) if l.strip() == "- id: ver"), None)
if start is None:
    sys.exit("no '- id: ver' step")
run_i = None
for i in range(start + 1, len(lines)):
    s = lines[i].strip()
    if s.startswith("run: |"):
        run_i = i
        break
    if s.startswith("- ") and (len(lines[i]) - len(lines[i].lstrip())) <= 6:
        break  # the next step at the same level; no run block here
if run_i is None:
    sys.exit("no run block in the version step")
run_indent = len(lines[run_i]) - len(lines[run_i].lstrip())
body = []
for i in range(run_i + 1, len(lines)):
    l = lines[i]
    if not l.strip():
        body.append("")
        continue
    if len(l) - len(l.lstrip()) <= run_indent:
        break
    body.append(l)
indents = [len(l) - len(l.lstrip()) for l in body if l.strip()]
base = min(indents) if indents else run_indent + 2
with open(out, "w") as f:
    f.write("\n".join(l[base:] if l.strip() else "" for l in body) + "\n")
PY
[[ -s "$tmp/ver-step.sh" ]] || fail "the extracted version step is empty"

run_ver() { # $1=event $2=ref $3=ref_name $4=in_version $5=in_build
  : > "$tmp/out"
  env EVENT_NAME="$1" REF="$2" REF_NAME="$3" IN_VERSION="$4" IN_BUILD="$5" \
      GITHUB_OUTPUT="$tmp/out" bash "$tmp/ver-step.sh"
}

# A tag push of release/0.1.2-1 resolves to version 0.1.2 and build 1.
run_ver push refs/tags/release/0.1.2-1 release/0.1.2-1 "" "" \
  || fail "tag release/0.1.2-1 was rejected: $(cat "$tmp/out")"
grep -q '^version=0\.1\.2$'        "$tmp/out" || fail "version wrong: $(cat "$tmp/out")"
grep -q '^build_number=1$'         "$tmp/out" || fail "build number wrong: $(cat "$tmp/out")"
grep -q '^tag=release/0\.1\.2-1$'  "$tmp/out" || fail "tag wrong: $(cat "$tmp/out")"

# A tag push of release/9.9.9 (no build suffix) fails with the documented message.
out="$(run_ver push refs/tags/release/9.9.9 release/9.9.9 "" "" 2>&1)" \
  && fail "tag release/9.9.9 (no build suffix) was accepted"
[[ "$out" == *"has no build suffix"* ]] || fail "no documented error for a version-only tag: $out"
[[ "$out" == *"release/{version}-{build}"* ]] || fail "the error does not name the tag format: $out"

# A dispatch takes version and build from the inputs.
run_ver workflow_dispatch refs/heads/main main 0.1.2 3 \
  || fail "dispatch with version and build was rejected: $(cat "$tmp/out")"
grep -q '^version=0\.1\.2$'        "$tmp/out" || fail "version wrong: $(cat "$tmp/out")"
grep -q '^build_number=3$'         "$tmp/out" || fail "build number wrong: $(cat "$tmp/out")"
grep -q '^tag=release/0\.1\.2-3$'  "$tmp/out" || fail "tag wrong: $(cat "$tmp/out")"

# A dispatch without an integer build input fails.
out="$(run_ver workflow_dispatch refs/heads/main main 0.1.2 "" 2>&1)" \
  && fail "a dispatch without a build input was accepted"
[[ "$out" == *"::error::"* && "$out" == *"build"* ]] || fail "no clear error for a missing build input: $out"

echo "s5020: ok"
