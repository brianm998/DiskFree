# 4520 Network share disconnect rule

## Context

A network share that has stopped answering (server down, cable pulled, share
removed) still looked live: the legend kept showing its last free space at full
strength until its samples aged out. `VolumeViewModel.isMounted` drives the
dimmed "not connected" look, but only `reconcileLocalVolumes` ever changed it,
and it is about presence in the local mount listing. `Manager` knows which
network probes failed, but only logged them.

Absence from the network mount listing is not evidence of a disconnect: an idle
automounted share vanishes from `mount` and still works (remounting on access),
which is why known shares are probed even when unlisted.

## Decision

A share is shown as not connected when its **probe evidence** says so, and only
then:

- `Manager` keeps, per mount, the number of **consecutive polls without a
  sample** (`networkMisses`). A poll produces no sample when statfs answered
  nothing, the mount did not match, the probe timed out, or a probe for that
  mount is still in flight (the one-probe-per-mount rule of decision 0139
  refuses a second one, and that refusal counts as another poll without a
  sample). A good sample clears the count.
- The count is **not persisted**: `NetworkVolumesKnown.json` keeps its format
  and a relaunch starts at zero, so the app never shows a share as disconnected
  just because it started.
- The limit is `ViewModel.networkShareMissLimit = 3`, counting **polls, not
  time**: the network poll runs every `preferences.networkPollIntervalSeconds`
  (30 s by default, 5 s at the shortest), so three misses are about 90 s of
  silence at the default interval. One would dim the legend for a single slow
  probe (already bounded by `Manager.dfTimeoutSeconds`, 10 s); three keeps a
  share that comes back from reading as broken for minutes.
- The first good sample puts the share back at once, with its history and its
  selected state; nothing is re-created in between.
- When the manager forgets a share (`knownShareExpiry`, 24 h without a
  sample) its miss count goes with it and the share leaves the view model's
  list. If it returns later it gets a fresh view model, selected from
  `preferences.networkVolumesHidden`, so the stored hidden/shown choice still
  applies.
- No alert is spoken for a disconnected share, and reconnecting does not repeat
  one: `networkPollOnce` reconciles before `networkRecordViewUpdate`, whose
  `checkSpaceAlerts` returns early on `!isMounted`, and the low-space sets keep
  the share's entry while it is stale.

## Consequences

- A hung server dims the legend and drops out of the chart within about 90 s at
  the default poll interval, without any user action.
- A share missing from the mount listing but still answering is unaffected; the
  existing "known shares are probed even when unlisted" behaviour covers it.
- A slow single probe never flickers the presentation; a probe that straddles
  polls cannot be started twice, so one hung mount costs one blocked thread and
  one miss per poll, nothing more.
- The rule is testable through the existing `setOverrides` / `setProbeOverride`
  seams: `NetworkShareStalenessTests` covers the limit, the reconnect, the
  unlisted-but-answering share, the expiry and the returning share's selection.