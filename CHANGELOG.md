# Changelog

## [1.0.10] - 2026-12-24

### Changed

- Quest Sync now reads quests and solo tasks only from the Task TLO. MacroQuest build 3.1.52471.76 includes the solo-task fix (PR 1059), so the Task Window workaround is removed and the Task Window no longer needs to be open.
- Older MacroQuest builds are no longer supported. Update MacroQuest before updating Quest Sync.

## [1.0.9] - 2026-12-16

### Fixed

- Switching characters without restarting the script now syncs under the new character's name. Syncing pauses at character select.
- The objective table shows `Loading...` until a newly picked quest has been read, instead of `(no objectives found)`.

### Changed

- Removed the pcall around the message handler. MacroQuest already catches and prints errors there.
- README no longer says the Task Window can be minimized, because that has not been confirmed.

## [1.0.8] - 2026-12-15

### Fixed

- Objective updates now re-read only the task EverQuest reported as updated, instead of every task.
- A failed status read can no longer put Lua error text in the objective table.

### Changed

- Removed the pcalls around TLO reads. MacroQuest returns nil for a missing value, so they guarded nothing.
- Task Window lists are read to their actual row count, and tasks are looked up by exact title instead of by scanning every slot.
- Internal names now say toons instead of peers, matching the window, and console messages all use the `[QS]` prefix.
- Reduced the size of the README screenshot.

## [1.0.7] - 2026-12-12

### Changed

- Replaced magic numbers `40` and `20` with named constants `TASK_SCAN_LIMIT` and `OBJ_SCAN_LIMIT` for clarity.
- Renamed `objCache` to `taskWindowCache` and `cachedObjectives` to `selectedQuestObjectives` to distinguish the persistent window-read cache from the per-frame render snapshot.
- Renamed `ok1`/`ok2` to `instrOk`/`statusOk` and loop variable `t` to `task` or `title` depending on context.
- Renamed `on_message` to `onMessage` for camelCase consistency.
- Renamed `BROADCAST_INTERVAL` to `BROADCAST_INTERVAL_SECS` for suffix consistency.

## [1.0.6] - 2026-12-11

### Fixed

- Updated the overlay footer to `Toons:` and the empty quest picker to `No quests in common with any toons yet.` Updated the README screenshot to match the current labels and buttons.
- Clarified that the quest picker only shows quests and tasks your current toon shares with at least one other synced toon.
- Rewrote Multi-PC boxing section: most users need no extra configuration; MQ auto-discovers instances on the same network. NetworkPeers entries are only needed when auto-discovery is blocked.
- Removed em dashes from README.

## [1.0.5] - 2026-12-09

### Fixed

- Fixed publish workflow domain URL pointing at `main` instead of `master`.
- Corrected README: broadcast frequency now reflects real-time event detection with 30-second fallback, and sync scope clarified as any toon on the same server (not group members only).

## [1.0.4] - 2026-12-09

### Added

- Objective status changes now sync immediately via `mq.event()` on EverQuest's task-update chat message (`"Your task '...' has been updated"`). Previously objective progress (kill counts, loot, hails) only synced every 60 seconds. The 30-second interval broadcast is kept as a fallback for cases where the message fires as a screen overlay instead of chat.

### Changed

- Reduced `BROADCAST_INTERVAL` from 60 to 30 seconds (fallback only; real-time event detection handles most updates now).

## [1.0.3] - 2026-12-09

### Fixed

- Fixed cross-server message leakage: added `server` field to all broadcast payloads and a matching guard in the message handler as a second line of defense if Actors routing misbehaves.
- Fixed same-second restart detection: session ID now uses `mq.gettime()` (milliseconds) instead of `now()` (whole seconds), so restarting within the same second correctly triggers peers to re-send their task lists.
- Fixed change-detection drift: `lastKnownTitles` now records the exact title snapshot that was transmitted by `broadcastTasks()` at all three broadcast sites (startup, forced, periodic). Previously it captured titles after the function returned, which could differ if a task changed during the `mq.delay` yield inside objective collection.
- Fixed forced-broadcast (`/qs broadcast` or Broadcast button) not resetting the 60-second interval timer, which could trigger a second redundant broadcast on the following tick.

## [1.0.2] - 2026-12-08

### Fixed

- Replaced `os.time()` with `mq.gettime()` throughout; MQ scripts must not use `os.time()`.
- Fixed truthy-string bug: `wnd()` / `list()` / `elemList()` return the string `"FALSE"` which is truthy in Lua. All window existence checks now use `.Open()`.
- Removed unused `DONE_MARK` constant.
- Fixed stale peer accumulation: peers that stop responding are now purged after 60 seconds using a safe collect-then-delete pattern to avoid table mutation during iteration.
- Fixed blind Task Window polling: the script previously clicked through Task Window selections every 10 seconds unconditionally. Now broadcasts only when the task title list actually changes, with a 60-second safety-net interval.
- Fixed Actors usage: sends are now server-scoped so cross-server toons are never involved. New and restarted peers receive a direct point-to-point reply instead of a group-wide re-broadcast.
- Fixed quick-restart detection: added a session ID to each heartbeat ping. If a peer restarts (even within the 15-second stale window), the changed session triggers an immediate data reply.
- Fixed `mq.imgui.destroy` not being called on the early-exit path.
- Fixed selection restore in `getObjectivesFromWindow` not guarding against the Task Window closing during the delay.
- Fixed `collectMyTitles()` being called twice per tick; now computed once and reused for both change detection and the common-quest intersection.
- Updated README to reflect current behaviour, timing, and T-type task status.

## [1.0.0] - 2026-12-08

### Added

- Initial release: real-time quest and task objective sync across all boxed toons via MQ2 Actors.
- Reads task titles from the Task Window UI (TASK_TaskList col 3) so that T-type solo tasks (invisible to the Task TLO until MQ2 bug #1058 is fixed) are included.
- Window-based objective fallback: selects the task row in TaskWnd and reads TASK_TaskElementList so T-type objectives appear in the comparison table.
- ImGui overlay: shared-quest picker, per-toon objective status table, stale-peer indicator, group member footer.
- Broadcast and Reload buttons; auto-broadcast on new peer join and on a 10-second heartbeat.
