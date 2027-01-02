#!/bin/bash
# s5022: .mason/release.toml declares MASON's single disk-free release train
# (task #5029): the tag contract, the version and build sources, the change
# scope, the provider workflow and its dispatch inputs, the expected asset and
# the private destination. See docs/decisions/4775-release-train-configuration.md.
set -euo pipefail
cd "$(dirname "$0")/../.."
rt=.mason/release.toml
pbx=DiskFree/DiskFree.xcodeproj/project.pbxproj
wf=.github/workflows/release.yml
fail() { echo "s5022: $*" >&2; exit 1; }

[[ -f "$rt" ]]  || fail "$rt not found"
[[ -f "$pbx" ]] || fail "$pbx not found"
[[ -f "$wf" ]]  || fail "$wf not found"
[[ -f DiskFree/scripts/bump-version.sh ]] || fail "DiskFree/scripts/bump-version.sh not found"

# ── Structural parse when tomllib is importable ───────────────────────────────
if python3 -c 'import tomllib' 2>/dev/null; then
  python3 - "$rt" "$pbx" <<'PY' || fail "the TOML does not match the release contract"
import re, sys, tomllib

d = tomllib.load(open(sys.argv[1], "rb"))
assert d.get("schema") == 1, f"schema is {d.get('schema')!r}, want 1"

trains = d.get("train")
assert isinstance(trains, list) and len(trains) == 1, "want exactly one [[train]]"
t = trains[0]

# Identity and tag contract.
assert t["name"] == "disk-free", t["name"]
assert t["tag"] == "release/{version}-{build}", t["tag"]
assert t["legacy_tags"] == ["release/{version}"], t["legacy_tags"]
assert t["branch_model"] == "bump-commit", t["branch_model"]
assert t["provider"] == "github-actions", t["provider"]

# Manual trigger only, MASON's default LLM-draft notes.
assert "schedule" not in t, "no [train.schedule]: the trigger is manual only"
assert "notes" not in t, "no [train.notes]: MASON's default LLM draft"

# Private destinations only: the MASON-created draft, TestFlight later.
assert t["destinations"] == [{"kind": "github-draft"}], t["destinations"]

# Version source: one file rule on the pbxproj, one capture group, every
# MARKETING_VERSION line matches, first capture reads 0.1.2.
v = t["version"]
assert v["scheme"] == "semver", v["scheme"]
assert len(v["files"]) == 1, v["files"]
f = v["files"][0]
assert f["path"] == "DiskFree/DiskFree.xcodeproj/project.pbxproj", f["path"]
pat = re.compile(f["pattern"])
assert pat.groups == 1, "the version pattern needs exactly one capture group"
mv = [l for l in open(f["path"]).read().split("\n") if "MARKETING_VERSION = " in l]
assert mv, "no MARKETING_VERSION line in the project file"
for l in mv:
    m = pat.search(l)
    assert m, f"the pattern does not match: {l.strip()!r}"
assert pat.search(mv[0]).group(1) == "0.1.2", "the version does not read 0.1.2"

# Build number: an allocated input, equal to the workflow's build input, and
# no files rule (a rule would read the checked-in 1 back and start at 2).
b = t["build"]
assert b.get("input") == "build", b
assert "files" not in b, "the build is an allocated input, not a file rule"

# Provider: the Release workflow, named and required, with the three inputs.
g = t["github"]
assert g["build"] == b["input"], "github.build must equal build.input"
assert g["workflows"] == [
    {"file": ".github/workflows/release.yml", "required": True}], g["workflows"]
for k in ("version", "build", "dry_run"):
    assert g[k] == k, f"github.{k} is {g[k]!r}, want {k!r}"

# Expected asset: the Developer ID .pkg release.sh names disk_free_<version>.pkg.
a = t["assets"]
assert a["patterns"] == ["disk_free_{version}.pkg"], a["patterns"]

# Scope: everything except the pipeline's files, the docs and the tests.
sc = t["scope"]
assert sc["paths"] == ["**"], sc["paths"]
for e in (".mason", "docs", "DiskFree/DiskFreeTests",
          "DiskFree/DiskFreeUITests", "DiskFree/scripts/test_*.py"):
    assert e in sc["exclude"], f"scope does not exclude {e}"

# No secrets keys: the workflow's check-secrets job is the check (4773).
assert "secrets" not in g, "no secrets listed here"

print("s5022: toml ok")
PY
else
  # ── grep fallback where tomllib is unavailable ──────────────────────────────
  [[ "$(grep -c '^\[\[train\]\]' "$rt")" == 1 ]] || fail "want exactly one [[train]]"
  grep -q '^schema = 1$' "$rt" || fail "schema = 1 is missing"
  grep -q '^name = "disk-free"$' "$rt" || fail "the train is not named disk-free"
  grep -q '^tag = "release/{version}-{build}"$' "$rt" || fail "the tag pattern is wrong"
  grep -q '^legacy_tags = \["release/{version}"\]$' "$rt" || fail "legacy_tags are wrong"
  grep -q '^branch_model = "bump-commit"$' "$rt" || fail "branch_model is wrong"
  grep -q '^provider = "github-actions"$' "$rt" || fail "the provider is not github-actions"
  grep -q '^destinations = \[{ kind = "github-draft" }\]$' "$rt" || fail "destinations are wrong"
  grep -q '^scheme = "semver"$' "$rt" || fail "the version scheme is not semver"
  grep -q "^files = \[{ path = \"$pbx\"" "$rt" \
    || fail "the version file rule does not name the pbxproj"
  grep -q "^input = \"build\"$" "$rt" || fail "build.input is not \"build\""
  grep -q '^version = "version"$' "$rt" || fail "github.version is missing"
  grep -q '^build = "build"$' "$rt" || fail "github.build is not \"build\""
  grep -q '^dry_run = "dry_run"$' "$rt" || fail "github.dry_run is missing"
  grep -q '^workflows = \[{ file = ".github/workflows/release.yml", required = true }\]$' "$rt" \
    || fail "the workflow entry is wrong"
  grep -q '^patterns = \["disk_free_{version}.pkg"\]$' "$rt" || fail "the asset pattern is wrong"
  grep -q '^scope = { paths = \["\*\*"\]' "$rt" || fail "the scope does not start from ** "
  for e in '"\.mason"' '"docs"' '"DiskFree/DiskFreeTests"' '"DiskFree/DiskFreeUITests"' \
           '"DiskFree/scripts/test_\*\.py"'; do
    grep -q "exclude = .*($e)" "$rt" || grep -q "$e" "$rt" || fail "the scope does not exclude $e"
  done
  ! grep -q '^\[train\.schedule\]' "$rt" || fail "manual trigger only: no [train.schedule]"
  ! grep -q '^\[train\.notes\]' "$rt" || fail "no [train.notes]: MASON's default LLM draft"
fi

# ── Cross-checks against the workflow and the project ─────────────────────────
for inp in version build dry_run; do
  grep -q "^      $inp:" "$wf" || fail "the workflow does not declare the $inp dispatch input"
done

# The version pattern matches every MARKETING_VERSION line; first capture 0.1.2.
mv_count="$(grep -c 'MARKETING_VERSION = ' "$pbx")"
[[ "$mv_count" -ge 1 ]] || fail "no MARKETING_VERSION line in $pbx"
first="$(grep 'MARKETING_VERSION = ' "$pbx" | head -1 | sed 's/.*MARKETING_VERSION = \([0-9.]*\);.*/\1/')"
[[ "$first" == 0.1.2 ]] || fail "the pbxproj version is $first, want 0.1.2"

# ── Nothing public on a non-comment line ───────────────────────────────────────
if grep -v '^[[:space:]]*#' "$rt" | grep -qiE 'testflight|firebase|play'; then
  fail "a public destination word is on a non-comment line"
fi

# ── Docs ───────────────────────────────────────────────────────────────────────
[[ -f docs/stages/s5022.md ]] || fail "no stage note docs/stages/s5022.md"
ls docs/decisions/4775-*.md >/dev/null 2>&1 || fail "no decision record docs/decisions/4775-*.md"

echo "s5022: ok"