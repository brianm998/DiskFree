# 4522 Invalid values in Preferences.json take their defaults, per key

## Context

`Preferences.init(from:)` tolerated missing keys but not bad values. One unrecognised value — a chart type written by a newer version, a voice stored as something other than a JSON string — made the whole decode throw. `PreferenceManager.loadPreferences` only logs that, so the app started with every setting at its default, and the next save overwrote the user's file with the defaults. One value written by another version therefore cost the owner every setting.

## Decision

Decoding is tolerant per key. A local generic helper in `init(from:)` decodes one key and falls back to the given default when the key is missing, null or holds a value that cannot be decoded; an invalid value is logged through `Log.persistence.error` with the key's name and the error, then the default takes its place. Every property is decoded through the helper. The keyed container itself is still required: a file that is not a JSON object fails the whole decode, as before.

The migration flag `legacyLocalVolumesToShow` is set only when `localVolumesHidden` is absent and `localVolumesToShow` is present and decoded successfully. A malformed old list must not stand in for an empty one, which would hide every volume on the first discovery.

Two things the fix does not do:

- It does not validate values against the machine. A stored voice string is always accepted even when no installed voice matches it; resolution happens when the voice is spoken and an unmatched name falls back to the system default (decision 4517). Decoding must not depend on which voices this Mac has.
- It does not repair the file. The invalid value is replaced by its default in memory and logged; the file is rewritten with the next save, like any other change.

## Consequences

- A preferences file written by a newer version partially survives: the keys the current version understands keep their values, the unrecognised ones take their defaults, and each loss is in the log.
- A save after such a load no longer wipes the whole file, because most of it was still there.
- A genuinely corrupt file (not JSON at all) still fails to load and still starts the app on defaults; that is unchanged.
- Tests cover, for every encoded key, that replacing its value with one of the wrong JSON type keeps all the other keys, plus the two shapes that were reproduced in the field: an unknown chart type and a non-string voice.