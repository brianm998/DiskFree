# 4517 Voices are offered as installed, and stored names are resolved, not enumerated

## Context

Settings offered a fixed list of 73 voice names (`VoiceActor.Voice`), and `Speaker`
looked each one up by exact name among the installed voices. On a current macOS
install 12 of them match nothing — the system names them differently ("Bad News",
"Good News", "Eddy (English (US))", "Ellen (Dutch (Belgium))") — and those picks
silently spoke with the system default voice. `Ellen` was also the default for both
warnings and errors, so out of the box the picker showed a voice the user did not
hear. Which voices are installed varies per Mac, and an installed list can contain
the same name twice (once per language).

## Decision

The picker offers the voices **installed on this Mac**, plus one explicitly labelled
entry, "System Default". A stored voice is a voice id, or "" for the system default;
the default is a voice that exists on every Mac, so the picker never shows a voice
the user does not hear.

Identification lives in two pure types in `VoiceCatalog.swift`, over an injected
list of `InstalledVoice {id, name}` — no Foundation voice lookup, so the tests never
depend on the machine's voices and never speak:

- `VoiceResolver.resolve(stored:installed:preferredLanguages:) -> String?` (nil =
  the system default) matches in tiers, first tier with a candidate wins: exact id;
  exact display name; base name after stripping the trailing " (…) " locale suffix
  ("Eddy" matches "Eddy (English (US))"); word-prefix alias at a word boundary
  ("Bad" matches "Bad News"). All comparisons are case-insensitive. Among several
  candidates the one whose locale suffix matches a preferred language wins (an
  earlier preferred language wins), then English, then the first in list order —
  deterministic, so duplicates resolve the same way every time.
- `VoiceCatalog.pickerEntries(installed:)` returns ("System Default", "") first,
  then the installed voices sorted by name, deduplicated by id.

Migration is resolution at speak time, not a file rewrite. Preferences stored the
old voice names as plain JSON strings, so `warningVoice`/`errorVoice` becoming
`String` keeps every old file decoding with all other settings intact; "Bad" and
"Eddy" resolve to the matching installed voice (preferred language, then English)
the first time they are spoken, and a name that matches nothing speaks the default.
A saved voice that is later uninstalled falls back the same way: `Speaker` resolves
the stored value on every speak and caches synthesizers per *resolved* id, with no
other setting touched.

Enumeration keeps task 377's shape: `Speaker.installedVoices` is a lazy static
built once per process off the main thread (`warmVoiceCache()` at launch, deduped
by id); `VoiceChooserView` reads that cache and never calls `availableVoices`
itself.

`NSSpeechSynthesizer` stays (decision 0139): the novelty voices it exposes are what
macOS users pick, and AVSpeechSynthesizer does not offer them.

## Consequences

- The voice chosen is the voice heard, on every Mac and for every installed
  language; the 12 dead names now resolve to real voices.
- The picker's list is the machine's own, so it changes between Macs and after a
  voice is installed or removed — which is the point.
- Preferences files stay machine-independent (Codable over `String`); no migration
  pass writes to a user's file, and an old file re-saved keeps its other settings.
- The resolver is a pure function, so its rules (tiers, language preference,
  duplicate order) are covered by `VoiceResolverTests` with injected lists.