# 4539 The history's clock, its file and the poll interval

Task #4802 fixed five faults in the tiered history #4792 added. Four of them
are rules a later change could easily undo, so they are written down here;
decision 4528 is updated where a rule it states changed.

## The poll interval is a parameter, not a default

`VolumeHistory.appending(_:pollInterval:)` and `seeded(with:pollInterval:)`
take no default, and neither does anything they call, so no caller can leave
the interval out. `Manager` keeps the interval each loop really runs at
(`setPollIntervals(local:network:)`, pushed by `ViewModel.pushPollIntervals`
before every poll and every load, so a preference change takes effect at once)
and passes it; `HistoryRecordKeeper.migrate` summarises the legacy file at the
interval of its kind.

**The gap flag is decided when the sample is taken.** A sample whose spacing
to the previous sample is more than three poll intervals, and more than three
times the spacing before that (decision 4512's rule, the one the raw samples
and the legend use), carries that answer into whichever bucket it is
summarised into; the bucket does not measure the spacing itself. Two reasons:

- shortening the poll interval must not mark the samples the old, longer
  cadence still describes, and a sample summarised an hour after it was taken
  can only be judged by the cadence it was taken at;
- the answer is the same for a sample that stays raw and one that is
  summarised, so the chart and the buckets agree.

The flag travels with the sample in a parallel array (`rawGaps`), in memory
only: after a relaunch the chart measures the spacing of the raw samples
itself, and a rolled sample simply starts over.

## The clock

The store's present is `newest`. A reading whose timestamp runs more than
`forwardStep` (an hour, never less than ten polls) ahead of it, or more than
`backwardStep` (four hours, never less than ten polls) behind it, is a clock
that jumped: the readings taken with it are kept and shown — a live reading
always reaches the end of the raw tier whatever its timestamp, so the value
shown is the reading taken last and not the one with the highest timestamp —
but the present does not move and nothing is trimmed, rolled or removed.

**For a live reading the step back is the raw window (an hour), not four
hours.** The four hours are for samples read in from an older file (`seeded`,
which passes `live: false`), whose late samples belong in the bucket of their
age. A live reading one to four hours behind the present went into a bucket
the same way and was not shown: after a clock had run three hours ahead for
long enough to be confirmed and was then set right, the free space stood still
for two hours. `live` is true unless a caller says otherwise.

**Confirmation takes an hour of agreement, in either direction.** A claim is
confirmed by a reading at the claimed time at least `confirmWindow` (an hour)
past it and no further than one poll past that: readings that agree at the
new time for at least an hour make the new time the present and the history
ages as it does at any other poll. One wrong reading, or two readings seconds
apart, confirms nothing — two readings confirming a new time emptied every
bucket of a clock ten years ahead for five minutes, and removed the last day
of a clock one day behind. A Mac that was off or asleep for days makes the
same step forward and there the time is real: its history ages an hour after
it wakes, not before. A backward confirmation takes the new time as the
present and removes the entries later than it.

**When the clock comes back before the hour is up, the readings taken with
the wrong time are removed** and the rest of the history is as if they had not
been there. The readings taken with a wrong time are the ones held in the raw
tier while the claim stands, so removing them cannot touch a bucket: a sample
later than the present never enters a bucket, and one that far behind is held
like the rest until the claim resolves.

**Readings held ahead of the present are removed only when the clock goes
back**, that is a reading that arrives before `claim - tolerance`. A reading
later than the end of the claimed hour is not the clock coming back: it is
time going forward twice — the Mac was away for longer than the claimed hour
and came back at a later time — and there the claim was real. The last reading
taken at the claimed time is the present, the store ages against it (so the raw
tier of the session that just ended rolls into buckets instead of growing from
session to session) and the new reading is judged against that present like any
other. Without it, a machine that is awake for half an hour and away for eight
hours deleted every session but the last: 450 of 2,700 readings survived, and
the same rule the Manager's guarded present runs by. Only a reading that agrees
with the claim counts as one taken at the claimed time: the Manager used to
count every poll, so ten right polls after a launch two hours after the last
save and then one ten years ahead made the wrong time the present, and the
stored history was gone. A claim *behind* the
present is resolved as before, and a step back of some seconds (a time sync)
changes nothing.

A step back of some seconds (a time sync) changes nothing.

The saved file may already hold a `newest` in the future. Loading it and
adding present readings recovers: the readings are shown at once, and an hour
of them takes the present down to the real time; the history from before the
file's wrong `newest` is kept.

## What the chart draws

The chart, its `ChartGuard` key and everything else that draws read
`VolumeHistory.lastReadingTime` — the last raw sample's timestamp, or `newest`
when the raw tier is empty — as "now". `newest` is the store's present, a clock
that jumped holds it still for the hour a claim stands, and a chart that read
it stood still for all of it: an hour after a wake or a relaunch its last point
was 121 minutes old, and it jumped to the present when the claim resolved. The
present is for ageing alone. Held readings are drawn like any other.

## The present when the app starts

`Manager.guardedPresent` is nil at launch, so the first poll of a run set it
with no guard and aged every stored history against it: three polls with a
clock ten years ahead emptied the file (2,282 stored entries became 0). The
guarded present now **starts at the highest `newest` of the stored histories**,
local and network alike, when they load, so the first poll is judged like any
other; only with no stored history does the first poll set it. While a claim is
held the Manager ages nothing at all: the present the histories would be aged
against is not known yet.

## The raw tier

Samples inside the raw window are never rolled: only the age puts them out.
The count rule that used to roll the whole tier once it passed its cap rolled
the samples inside the window too — the ones still being shown — and with a
future sample in the tier it rolled nearly all of it at once, the future
sample opening a bucket cell in the future that then dropped every sample
after it. A missing bucket cell between stored ones is opened in order rather
than dropped.

**After a reading that is an ordinary step — no claim held — the raw tier holds
no reading later than `newest + forwardStep`.** A restart during a wrong clock
used to break that: the future readings were in the tier, the roll and the
removal both scanned from its front, and both stopped at the first of them, so
the tier grew without a bound (21,675 samples and counting after one day of
correct polling). The removal filters the whole tier, the roll takes every aged
sample while the tier may hold one out of order (in the same batch, so the work
per poll stays bounded), and a flag set when such a reading is appended, when a
file is decoded or when stores are merged is what makes those scans run — they
do not run on every poll of a healthy store.

## The file

`HistoryRecordKeeper` writes version 2. **Version 1 is read with its gap marks
cleared** and everything else kept: version 1 measured the spacing against a
four-second poll interval whatever the volume was polled at, so every bucket
of a share polled every 30 seconds was marked and its line fell apart into
points. A real gap still shows, because the chart sees the missing bucket.

Each volume is decoded on its own and only a volume that cannot be decoded is
skipped; inside a volume only the entry that cannot be decoded is skipped.
One bad value no longer takes 2,618 stored entries with it.

Before a file that could not be read in full is replaced, a copy of it is kept
beside it (`LocalVolumeHistory.damaged.json`, one copy per kind); a file a
newer version wrote is kept under a name that says so
(`LocalVolumeHistory.from-newer-version.json`). An existing copy is never
replaced: the first one is kept. A file that exists but cannot be read at all
(an I/O or permission error) is not written over in that run — and the run
outlives any one keeper object: the manager's keeper loads the file and the
view model's saves it, so the file is recorded as unreadable for the whole
process and a save through another keeper skips it too. A new launch reads the
file again.

## Aging without a sample

Only `appending` aged a history, so a volume that gives no sample kept
everything. `Manager.ageHistories(now:)` ages every stored history against the
present — connected or not — on a slow schedule (once an hour, and at load),
and removes a volume whose history aged out to nothing. An unplugged drive
keeps its last 30 days.

The present for ageing is the Manager's own, **one for the whole app**, updated
by every poll and guarded the way a sample's is: one wrong poll time neither
moves it nor ages anything until readings agree at the new time for an hour,
and a wrong time that passes is undone, so one wrong time does not empty the
histories of every drive. The ageing runs against that present
(`VolumeHistory.aging(againstGuardedPresent:)`), so it does not depend on the
boundary of one poll's step — with a drifting clock the ageing gaps are never
exactly the hour, and a per-store guard held every ageing back as a claim —
nor on how far each history's own last sample is behind. The ageing schedule
runs on the guarded present too, so a wrong clock ahead neither parks it in
the future nor ages anything.

Raw samples older than the raw window roll into buckets **by age**, at any
poll interval, in batches of `rawCap + rawTrimSlack`; the count rule that used
to be the only trigger kept 44 days of raw samples at an hourly poll.

## The coarse bucket

`rollTier` is one function for both tiers and builds the coarse bucket from
the **whole** aged bucket, so its maximum and the time of its minimum survive
the roll. A bucket whose cell is older than the coarse tier's last cell is
placed in order rather than dropped: a clock that jumped, or samples that aged
straight past the coarser tier, leave buckets the tier has already moved past,
and their data is the history.