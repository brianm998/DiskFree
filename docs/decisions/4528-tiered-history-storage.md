# 4528 Tiered history storage: 30 days in a fixed bound

## Context

`Preferences.maxDataAgeMinutes` (default 60, capped at 1440) kept every raw
sample for up to 24 hours: about 21,600 samples per volume at the default 4 s
interval. `Manager` trimmed and returned all of them on each poll,
`VolumeViewModel` recomputed the chart points from all of them on the main
actor, and each record keeper rewrote its whole JSON file at every save. The
chart could not show a day, a week or a month without making all of that grow
with the length of the history.

## Decision

**Storage — `Model/VolumeHistory.swift`, one implementation for both volume
kinds.** A store per volume key (local by UUID per decision 0840, network by
mount path) holds four tiers with a fixed upper bound, whatever the history
grows to:

| tier | content | age range | bound |
|---|---|---|---|
| raw | full-resolution samples | last 1 hour | 900 + 225 trim slack (1,125) |
| 1-minute buckets | summaries | 1 hour .. 24 hours | 1,381 |
| 10-minute buckets | summaries | 24 hours .. 7 days | 865 |
| 1-hour buckets | summaries | 7 days .. 30 days | 553 |

Under 4,000 stored entries per volume; the test simulates 30 days of 4 s
samples through the clock seam and holds it there.

A bucket keeps the **minimum, maximum and last free value with their
timestamps**, the total capacity, the sample count and a gap flag, so a brief
dip survives summarising: the chart plots a bucket's *minimum* (at the bucket's
start, so bucket points land on the grid), which is what keeps a dip 20 days
old visible in the 30-day range.

`appending` is O(1) per sample: a sample goes to the raw tier when it is
within the raw window of the newest timestamp, otherwise it is summarised
into the bucket its age puts it in; raw samples that age out roll into
buckets in batches (the trim slack), and buckets that age past their tier roll
into the coarser one — each bucket is rolled and trimmed at most once, so the
work one poll does does not grow with the history. `workCount` counts bucket
visits as the test seam for that; a test compares identical poll sequences on
a 1-hour and a 30-day store and finds them within a small constant.

A clock that moves backwards never corrupts a store: a sample inside an
existing bucket updates that bucket by timestamp (min/max/last stay ordered
by timestamp), and a sample older than everything stored is dropped.

**Gaps.** Time the app was not running shows as a gap, not a line drawn
across it. A bucket whose samples are more than three poll intervals apart
(decision 4512's rule, inside the bucket) carries a gap flag; the chart also
breaks where the span between two bucket summaries is wider than 1.5 bucket
widths — a whole missing bucket. Between raw samples the chart keeps
decision 4512's rule (`VolumeViewModel.isGap`, the same one the legend's rate
uses). Extra points are not added for gaps: the line breaks by changing
segment, and every range still gives at most `chartPointCap` (150) points per
line. The chart redraws only when a bucket completes or a display-bucket
boundary is crossed (`ChartGuard`), task 856.

**Picker and labels.** `Preferences.historyRange` (`1h` / `24h` / `7d` /
`30d`, default `1h`, tolerant decoding like `chartType`) is chosen by a
segmented picker beside the chart (`ChartViews`), drives both the combined
and the separate layout, and is saved in preferences through the existing
`update()` path. The toolbar text comes from the range in sensible units
("The last hour / 24 hours / 7 days / 30 days of free space").

**"Keep N Minutes of Data" is replaced, not redefined.** The field is removed
from Settings; the chart range picker replaces it. The stored
`maxDataAgeMinutes` stays decodable so current preference files load (it is
still encoded, unchanged), but `sanitized()` ignores it and nothing reads it:
retention is fixed by the tiers above.

**File format and migration — `Model/HistoryRecordKeeper.swift`, one
implementation for both kinds.** The new file (`LocalVolumeHistory.json` /
`NetworkVolumeHistory.json`) holds a versioned envelope
`{version: 1, records: [key: VolumeHistory]}`, written atomically on the
existing 5-minute and quit cadence. `LocalVolumeRecordKeeper` and the record
half of `NetworkVolumeRecordKeeper` are gone; the known-shares file is
unchanged. On load: the new file when it parses; otherwise the legacy
`LocalVolumeRecords.json` / `NetworkVolumeRecords.json` (a dictionary of raw
samples) is **migrated in memory** through the same summarising code,
including the keys of volumes that are not connected; otherwise empty. A
corrupt new file falls back to the legacy file when one is present (tolerant
decoding, decision 4522). The legacy file is never deleted or rewritten, and
the migration writes nothing at load: a failed or interrupted migration
destroys nothing and the next launch migrates again; the migrated stores reach
disk with the next regular save.

## Consequences

- The stored size per volume is bounded (under 4,000 entries) for any history
  length; the per-poll work does not grow with it.
- A coarse range shows bucket minima, so a stable line may sit slightly below
  the true free space between dips; that is the trade that keeps a short dip
  visible.
- Legacy files stay on disk after migration (harmless, and the fallback for a
  corrupt new file); they are ignored once the new file parses.
- `maxDataAgeMinutes` in a stored preferences file is carried through but has
  no effect; a future version may drop the key.
- The chart's right edge lags by at most one display bucket (the still-open
  bucket is not plotted), as before; for the 30-day range that is a few hours.