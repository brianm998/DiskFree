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
within the raw window of the store's present, otherwise it is summarised
into the bucket its age puts it in; raw samples that age out roll into
buckets in batches (the trim slack) — by age at any poll interval, not only
when the tier passes its cap, which at an hourly poll kept 44 days of raw
samples — and buckets that age past their tier roll into the coarser one, the
coarse bucket built from the *whole* aged bucket so its maximum and the time
of its minimum survive. Each bucket is rolled and trimmed at most once, so the
work one poll does does not grow with the history. `workCount` counts bucket
visits as the test seam for that; a test compares identical poll sequences on
a 1-hour and a 30-day store and finds them within a small constant.

Every caller passes the poll interval the loop really runs at, and no default
lets one leave it out (decision 4539).

A clock that moves never corrupts a store, and never freezes it either: a
sample inside an existing bucket updates that bucket by timestamp (min/max/last
stay ordered by timestamp), and a sample older than everything stored is
dropped. A timestamp far ahead of or far behind the present is held until
readings that agree at the new time for at least an hour confirm it, so one
wrong reading — or two readings seconds apart — trims, rolls and removes
nothing; when the clock comes back before the hour is up, the readings taken
with the wrong time are removed and the rest is as if they had not been there.
Readings held ahead of the present are removed only when the clock goes back; a
reading later than the end of the claimed hour is time going forward twice (the
Mac was away), the claim was real, and the last reading taken at the claimed
time is the present the store ages against. A backward confirmation takes the
new time as the present and removes the entries later than it. The reading taken
last always reaches the shown value. Samples inside the raw window are never
rolled, and after a reading that is an ordinary step the raw tier holds no
reading later than the present by more than a forward step. The chart draws
against the time of the last reading, not the store's present. Decision 4539
has the rules.

**Aged without a sample.** Only `appending` aged a store, so a volume that
gives no sample kept everything. `Manager.ageHistories(now:)` ages every
stored history against the present, connected or not, once an hour and at
load, and drops a volume whose history aged out; an unplugged drive keeps its
last 30 days. The present is the Manager's own guarded one, confirmed by
every poll, so the ageing does not depend on the boundary of one poll's step
nor on one wrong time; it starts at the highest `newest` of the stored
histories when they load, so a clock that is wrong at launch is judged like
any other poll, and nothing is aged while a claim is held (decision 4539).

**Gaps.** Time the app was not running shows as a gap, not a line drawn
across it. A sample whose spacing to the previous sample is more than three
poll intervals, and more than three times the spacing before it (decision
4512's rule, measured when the sample is taken), carries a gap flag into the
bucket it is summarised into; the chart also breaks where the span between two
bucket summaries is wider than 1.5 bucket widths — a whole missing bucket.
Between raw samples the chart keeps decision 4512's rule
(`VolumeViewModel.isGap`, the same one the legend's rate uses). Extra points are not added for gaps: the line breaks by changing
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
`{version: 2, records: [key: VolumeHistory]}`, written atomically on the
existing 5-minute and quit cadence. Version 2 reads version 1 with its gap
marks cleared (they were measured against a four-second poll interval whatever
the volume was polled at) and its values kept. Each volume is decoded on its
own and only a volume that cannot be decoded is skipped, and inside one only
the entry that cannot be decoded; a file that could not be read in full, or
one a newer version wrote, is copied aside before it is replaced, and a file
that cannot be read at all is not written over in that run (decision 4539). `LocalVolumeRecordKeeper` and the record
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
- A file that cannot be decoded whole is kept beside the new one rather than
  replaced, so a damaged history can be looked at afterwards.
- `maxDataAgeMinutes` in a stored preferences file is carried through but has
  no effect; a future version may drop the key.
- The chart's right edge lags by at most one display bucket (the still-open
  bucket is not plotted), as before; for the 30-day range that is a few hours.