# 4512 Gap rule for chart segments

## Context

`VolumeViewModel.bucketedChartPoints` splits a chart line wherever two samples are more than 3 poll intervals apart, so time the app wasn't sampling isn't drawn through. The interval was only known per volume kind at creation, and a volume's interval can change ("Check Every") while its history was recorded at the old one. With a plain `spacing > 3 * interval` rule, shortening the interval from 30 s to 4 s made every historical 30 s spacing a gap and the line broke into one-point segments, which draw nothing.

## Decision

Start a new segment only when the spacing between consecutive raw samples exceeds `pollInterval * 3` **and**, when there is a previous spacing, also exceeds 3 times that previous spacing. The first pair of samples has no previous spacing and uses only the interval rule. The previous spacing is the spacing of the immediately preceding pair, whatever its size.

The interval itself is pushed to every volume whenever `preferences` changes (`ViewModel.pushThresholdsToVolumes`), clamped with `ViewModel.effectiveLocalInterval` / `effectiveNetworkInterval`, and set at creation in `VolumeViewModel`'s convenience init for both local and network volumes.

## Consequences

- A cadence change (interval edited, or samples recorded at two different rates in one history) stays in one segment: the new spacing is compared against the old one, not only against the current interval.
- A genuine gap still splits: 3564 s after 4 s samples exceeds both 12 s and 3×4 s.
- A gap shorter than 3× the previous spacing but longer than 3× the current interval no longer splits (e.g. 13 s spacing after 11 s spacing at a 4 s interval). That spacing is within 3× of the cadence the data already showed, so it reads as jitter, not absence.
- The rule lives in one pure static function, so it is testable without a volume or preferences.