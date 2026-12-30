# 4518 Network volumes are reconciled by mount path, keeping the view model

## Context

`Manager` keys network volumes, their size records and the hidden set by `localMount`, the mount path. `ViewModel.networkPollOnce`, however, looked for the view model of a freshly listed share with `volumeView.volume == newVolume`, which compares user, host, remote path, mount and type. A share unmounted and mounted again with another user, host or protocol (a remount, which Finder and a failed reconnect both do) fails that test, so the poll appended a second view model for the same path. Both rows showed the same records, because the records are keyed by mount path, and the duplicate stayed until the app restarted.

## Decision

Reconcile by key, the way the local volumes are reconciled: `reconcileNetworkVolumes(with:records:)`, next to `reconcileLocalVolumes`, matches `networkVolumes.first { $0.volume.key == newVolume.localMount }` and is called from the same place in the poll.

The view model survives the remount. Its `id`, selection, history and alert state are what the legend, the Settings list and the selection are bound to, so a remount updates the existing one instead of making a new one: `existing.volume = .network(newVolume)`, only when the volume really changed (`!(existing.volume == newVolume)`), so an ordinary poll — which reports the same share every few seconds — does not invalidate the views. Sizes are then set as before. Shares never seen before are appended as now, with `isSelected` from `preferences.networkVolumesHidden`.

The volume itself is still replaced wholesale on a change, so the legend and the alerts show the new user, host or protocol rather than the stale one.

## Consequences

- A remount is one row, with the same `id` and the new user, instead of two rows over one set of records.
- A deselected share stays deselected across a remount: the hidden set is consulted when the view model is created, and the created view model is the one that already existed.
- Views are invalidated on a poll only when the share's identity changed, not every few seconds.
- Nothing is removed here: a share that disappears keeps its history and its row until the app restarts, as it did before.