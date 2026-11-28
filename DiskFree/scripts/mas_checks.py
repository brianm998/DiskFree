#!/usr/bin/env python3
"""Checks for the Mac App Store upload path (release.sh, release.yml).

Pure functions over captured text / plists so they can be tested without
certificates or network. Each CLI subcommand exits 0 on success, 1 on a
failed check (reasons on stderr), and prints its answer on stdout if any.
"""
import argparse
import plistlib
import re
import sys

PROFILE_ADDED_ENTITLEMENTS = {
    "com.apple.application-identifier",
    "com.apple.developer.team-identifier",
    "beta-reports-active",
}
INSTALLER_PREFERENCE = ("3rd Party Mac Developer Installer", "Mac Installer Distribution")
ERROR_RE = re.compile(r"(^|\W)(\*\*\*\s*Error|ERROR)\b")


def altool_problems(exit_code, output):
    """altool can print errors and still exit 0; treat both as failure."""
    problems = []
    if exit_code != 0:
        problems.append(f"altool exited with status {exit_code}")
    for line in output.splitlines():
        if ERROR_RE.search(line):
            problems.append(f"altool reported: {line.strip()}")
    return problems


def pick_installer(text, team=None):
    """Choose the installer identity from names present in `text`
    (e.g. `security find-certificate -a -c Installer` output). Returns the
    identity prefix, or None when neither is present."""
    for name in INSTALLER_PREFERENCE:
        pat = re.escape(name) + r":" + (r".*" + re.escape(team) if team else "")
        if re.search(pat, text):
            return name
    return None


def profile_problems(profile, team, bundle_id):
    problems = []
    ent = profile.get("Entitlements", {})
    want = f"{team}.{bundle_id}"
    got = ent.get("com.apple.application-identifier")
    if got != want:
        problems.append(f"profile application identifier is {got!r}, expected {want!r}")
    if "ProvisionedDevices" in profile:
        problems.append("profile has ProvisionedDevices (a development profile, not Mac App Store)")
    if profile.get("get-task-allow") or ent.get("get-task-allow"):
        problems.append("profile allows get-task-allow (development profile)")
    return problems


def entitlement_problems(actual, source):
    problems = []
    allowed = set(source) | PROFILE_ADDED_ENTITLEMENTS
    for key in sorted(set(actual) - allowed):
        problems.append(f"unexpected entitlement {key}")
    for key, val in actual.items():
        if val is False:
            problems.append(f"entitlement {key} is false")
    for key in sorted(set(source) - set(actual)):
        problems.append(f"missing entitlement {key}")
    return problems


def info_plist_problems(info, bundle_id, version, build, category):
    problems = []
    expected = {
        "CFBundleIdentifier": bundle_id,
        "CFBundleShortVersionString": version,
        "CFBundleVersion": build,
        "LSApplicationCategoryType": category,
        "ITSAppUsesNonExemptEncryption": False,
    }
    for key, want in expected.items():
        got = info.get(key)
        if got != want or type(got) is not type(want):
            problems.append(f"Info.plist {key} is {got!r}, expected {want!r}")
    return problems


def arch_problems(archs_text):
    have = set(archs_text.split())
    return [f"binary lacks {a} slice (has: {' '.join(sorted(have)) or 'none'})"
            for a in ("arm64", "x86_64") if a not in have]


def load_plist(path):
    with open(path, "rb") as f:
        return plistlib.load(f)


def report(problems):
    for p in problems:
        print(f"error: {p}", file=sys.stderr)
    return 1 if problems else 0


def main(argv=None):
    ap = argparse.ArgumentParser()
    sub = ap.add_subparsers(dest="cmd", required=True)
    s = sub.add_parser("altool"); s.add_argument("--exit-code", type=int, required=True); s.add_argument("output_file")
    s = sub.add_parser("installer"); s.add_argument("--team"); s.add_argument("text_file")
    s = sub.add_parser("profile"); s.add_argument("--team", required=True); s.add_argument("--bundle-id", required=True); s.add_argument("plist")
    s = sub.add_parser("pkg")
    s.add_argument("--entitlements", required=True, help="entitlements plist extracted from the exported app")
    s.add_argument("--source-entitlements", required=True)
    s.add_argument("--info-plist", required=True)
    s.add_argument("--archs", required=True, help="text file with lipo -archs output")
    s.add_argument("--bundle-id", required=True)
    s.add_argument("--version", required=True)
    s.add_argument("--build", required=True)
    s.add_argument("--category", required=True)
    a = ap.parse_args(argv)

    if a.cmd == "altool":
        return report(altool_problems(a.exit_code, open(a.output_file, errors="replace").read()))
    if a.cmd == "installer":
        name = pick_installer(open(a.text_file, errors="replace").read(), a.team)
        if not name:
            return report(["no installer identity (3rd Party Mac Developer Installer or Mac Installer Distribution) found"])
        print(name)
        return 0
    if a.cmd == "profile":
        return report(profile_problems(load_plist(a.plist), a.team, a.bundle_id))
    problems = entitlement_problems(load_plist(a.entitlements), load_plist(a.source_entitlements))
    problems += info_plist_problems(load_plist(a.info_plist), a.bundle_id, a.version, a.build, a.category)
    problems += arch_problems(open(a.archs).read())
    return report(problems)


if __name__ == "__main__":
    sys.exit(main())
