#!/bin/bash
# s5020-real: task #5025's exit test against the real repository — the
# dispatched dry run of the Release workflow, checked with `gh`. Needs gh
# authenticated against this repo; the pipeline does not run this script.
#
# Usage: s5020-real.sh [run-number]
#   With no argument it inspects the newest "Release" workflow run. Point it
#   at a dispatched dry run (version=<v>, build=<n>, dry_run=true) for the
#   ticket's exit test; a tag-push run is accepted too, with the attach job
#   expected to succeed instead of being skipped.
set -euo pipefail
cd "$(dirname "$0")/../.."
fail() { echo "s5020-real: $*" >&2; exit 1; }

command -v gh >/dev/null 2>&1 || fail "gh not found"
gh auth status >/dev/null 2>&1 || fail "gh is not authenticated; run: gh auth login"

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

repo="$(gh repo view --json nameWithOwner -q .nameWithOwner 2>/dev/null)" \
  || fail "cannot resolve this repository; run from a clone with a GitHub remote"

run="${1:-}"
if [[ -z "$run" ]]; then
  run="$(gh run list -R "$repo" --workflow release.yml --limit 1 --json databaseId -q '.[0].databaseId' 2>/dev/null)" \
    || fail "no Release workflow run found for $repo"
fi
[[ -n "$run" && "$run" != "null" ]] || fail "no run number given and no recent Release run found"

echo "s5020-real: inspecting $repo run $run"
gh run view "$run" -R "$repo" --json name,conclusion \
  -q '"run: " + .name + " (" + (.conclusion // "in progress") + ")"'
gh run view "$run" -R "$repo" --json jobs -q '.jobs' > "$tmp/jobs.json"
gh run view "$run" -R "$repo" --json name,conclusion,jobs \
  -q '.jobs[] | "job: " + .name + " = " + (.conclusion // .status)'

job_state() { # $1 = job name → its conclusion, or status while running, or empty
  python3 -c 'import json,sys
for j in json.load(open(sys.argv[2])):
    if j["name"] == sys.argv[1]:
        print(j.get("conclusion") or j.get("status") or "")
        break' "$1" "$tmp/jobs.json"
}
has_job() {
  python3 -c 'import json,sys
print(any(j["name"] == sys.argv[1] for j in json.load(open(sys.argv[2]))))' "$1" "$tmp/jobs.json"
}

# The gates ran, before the Xcode jobs, and passed.
[[ "$(has_job 'Check signing secrets')" == "True" ]] \
  || fail "the run has no check-secrets job — the workflow on this sha is the old one"
[[ "$(job_state 'Check signing secrets')" == "success" ]] || fail "check-secrets did not pass"
[[ "$(has_job 'CI gate')" == "True" ]] \
  || fail "the run has no ci-gate job — the workflow on this sha is the old one"
[[ "$(job_state 'CI gate')" == "success" ]] || fail "ci-gate did not pass"

# The old draft-creating job is gone from the run.
[[ "$(has_job 'Publish Release')" == "False" ]] \
  || fail "the old release-publish job ran; the workflow on this sha is the old one"

# The asset attach: skipped under dry_run, successful on a real run.
attach="$(job_state 'Attach release assets')"
case "$attach" in
  skipped|success) ;;
  "") echo "s5020-real: the attach job has not reported yet; re-check later" >&2 ;;
  *) fail "the attach job is '$attach'; it must attach onto MASON's draft or be skipped (dry run)" ;;
esac

# The build produced its artifact when it ran.
build_state="$(job_state 'Build macOS App')"
if [[ "$build_state" == "success" ]]; then
  gh run view "$run" -R "$repo" --json jobs \
    -q '.jobs[] | select(.name == "Build macOS App") | .steps[] | select(.name | test("artifact"; "i")) | "artifact step: " + .name + " = " + (.conclusion // .status)' \
    || true
fi

echo "s5020-real: confirm by hand (the ticket's exit test):"
echo "  - the disk-free-macos artifact exists on the run"
echo "  - no GitHub release was created or touched:  gh release list -R $repo"
echo "  - the Mac App Store job did not upload (validate-only under dry_run)"
echo "s5020-real: ok"
