# 4516 One coalesced writer for preferences, and nothing written before the load

## Context

`ViewModel.savePreferences` started a `Task.detached` for every change, and each task made two separate calls to the `PreferenceManager` actor (`set`, then `writePreferences`). Nothing ordered those tasks, so an older snapshot could be written last: two quick edits could leave the first one on disk.

Separately, "Check Every", "Keep ... Minutes of Data", "Say Warnings" and "Say Errors" did not save when they changed. They reached disk only when something else saved, such as closing the Settings sheet, and the `willTerminate` handler wrote the volume records but no preferences. Quitting with Settings open lost those edits, and a save still in flight at quit was lost too.

A second hazard came with saving on every keystroke of a text field: writing the file once per step.

## Decision

One writer, newest wins. `savePreferences` sets a `pendingPreferenceSave` flag and, when no save task is running, starts one actor-isolated task — the shape the volume-record save already uses (`requestRecordSave` / `startSaveTask`). The task waits for `preferencesLoaded`, then loops while the flag is set: clear the flag, read `preferences` *then*, `set` and `writePreferences`. Changes arriving during a write coalesce into the next pass; because there is only ever one writer and it reads the current value at write time, no older snapshot can be written after a newer one.

Nothing is written before the stored preferences have loaded. `preferencesLoadCompleted` is set by a `defer` in the init load task (so a missing file counts as loaded), and both the writer and the termination path check it. An early save or a quit that early must not overwrite the user's file with the defaults, which are what an unloaded `ViewModel` holds.

Quitting writes the latest preferences first. `saveOnTermination` (was `writeRecordsSynchronously`) snapshots the preferences and the two record sets, and one detached task writes preferences, then the local and network records, then signals one semaphore. The wait stays bounded at `ViewModel.terminationSaveTimeout` (5 seconds, as the record write already was); preferences go first so the budget is spent on them.

`isDemo` and `persistsToDisk` still gate every path: demo mode and unit tests never touch the real Documents folder.

## Consequences

- A settings change is saved on its own, with no other action needed; the four controls that used to wait for the sheet to close now save like the rest.
- Rapid edits (typing in a number field) coalesce into at most one write per pass instead of one per step.
- A quit inside the first moments after launch skips the preferences write rather than writing defaults; the edit made since the last save is lost, which is the safe half of the trade.
- Retention still reaches `Manager`: the "Keep ... Minutes of Data" handler keeps `sanitizePreferences()` and `updateManager()` next to the new `update()`. `Manager.dataAgeMinutes` reads the value back for the test.
- Tests point `ViewModel.preferenceManager` at a temporary directory and pass their own loader, because the default loader captures the manager built over Documents at init.
