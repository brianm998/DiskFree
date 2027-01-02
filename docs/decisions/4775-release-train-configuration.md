# 4775 The release train's build number is an allocated input; the scope is explicit

Task #5029 adds `.mason/release.toml`, the single `disk-free` train, from the
owner's release-setup session of 2027-01-01. Three settings the ticket's
wording left open are resolved here, because a later change could easily
undo them.

## The build number is `[train.build].input`, not a `files` rule

The ticket says the build number is "an integer counter, first build 1; never
reset when the version changes". The schema expresses that two ways: a `files`
rule reads the counter out of a project file, and `input` says MASON allocates
the counter itself and hands it to the workflow as a dispatch input. This train
uses `input = "build"`:

- MASON owns the counter. `history.rs plan` derives the next build from the
  train's release history: no build files, no tags with a build suffix, no
  records and no floor, so the first build it allocates is **1** — exactly the
  ticket's starting state and the `release/0.1.2-1` tag s5020's example shows.
- A `files` rule on `CURRENT_PROJECT_VERSION` would read the checked-in `1`
  back and start the *next* build at 2, or worse, never advance when the file
  is not stamped.
- The number still lands where the build compares it: the workflow passes it
  as its `build` input and `release.sh` stamps `CURRENT_PROJECT_VERSION` with
  it through `bump-version.sh` (decisions 4773 and 4774). `[train.build].input`
  must equal `[train.github].build` (`config.rs validate`), both `"build"`.

The schema has no key naming an external writer script, so the ticket's "the
bump is written by `DiskFree/scripts/bump-version.sh <version> <build>`" is
recorded in the file's comment and in `[train.version].files`: the rule names
the same `MARKETING_VERSION` lines `bump-version.sh` stamps, so MASON reads the
version from where the writer writes it.

## The change scope is written out, not defaulted

"Change scope: the default — everything except `.mason/`, docs and tests" is
encoded explicitly as `paths = ["**"]` with `exclude = [".mason", "docs",
"DiskFree/DiskFreeTests", "DiskFree/DiskFreeUITests", "DiskFree/scripts/test_*.py"]`.
The code's scope-less default owns **every** path (`accounting.rs in_scope`):
a train with no scope would count changes to `.mason/` itself and to the docs
as release-relevant, which is not the owner's set. A pattern owns its
directory, so excluding `DiskFree/scripts/test_*.py` names only the script
tests, not the rest of `DiskFree/scripts/`.

## No secrets list yet

`[train.github]` carries no `secrets` keys: the workflow's `check-secrets` job
already fails before any build minute when a Developer ID secret is missing
(decision 4773), and listing them here would duplicate that check with a second
place to get it wrong. The MAS secrets stay out too — the App Store path is a
later, owner-driven step (`upload_to_app_store`, `RELEASE.md`), and TestFlight
joins the destinations only when the follow-up task after #5027 lands.