# 4514 A chart with nothing to plot gets 0...100

## Context

`ViewModel.chartRange` picked the Y axis from the selected volumes. With none of them plot-able it used sentinels: before the first discovery every volume list was empty and the range was `0...UInt.max<<8`, and when the volumes existed but none was selected the min and max both collapsed to 0, a zero-height axis. A selected volume with no samples yet also dragged the minimum to 0.

## Decision

`ViewModel.chartRange` returns `ViewModel.emptyChartRange` (`0...100`) when no volume will be plotted — none selected, none mounted, none with a chart point, or both curves switched off. It only considers volumes with at least one chart point, so a volume that has not been sampled yet neither widens nor flattens the axis. When the plotted minimum is not below the maximum (a flat line, e.g. 0 GB free) the range is `0...max(max, 1)`, never zero-height.

## Consequences

- The one-eighth buffer on each side is unchanged, so a chart with ordinary data shows exactly what it showed before.
- `VolumeViewModel.minGigs`/`maxGigs` keep their meaning; only the `ViewModel`-level helpers and their sentinels went away.
- 100 GB is an arbitrary but visible height: enough to draw an axis with labels, small enough not to look like real data.