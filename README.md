# quest_sync

Real-time quest and task objective sync across your boxing crew.

![Quest Sync overlay](https://raw.githubusercontent.com/Teichoui/quest_sync/master/docs/overlay.png)

## Features

- Shows all tasks your group has in common in a single ImGui window
- Displays each objective's status per toon side-by-side so you can see who is ahead or behind
- Supports both Q-type (Quest) and T-type (Solo Task) task entries
- Peer list footer with stale-data indicators so you know whose data is fresh
- Broadcast, Start Group, and Stop buttons
- Uses MQ Actors for sync — no DanNet observe spam, no polling

## Requirements

- MacroQuest with Lua support
- MQ2 Actors (bundled with MacroQuest; required for multi-toon sync)
- MQ2DanNet (optional; required only for the **Start Group** button)

## Install

Extract the zip into your `MQ/lua/` directory. It will create:

```
MQ/lua/quest_sync/init.lua
```

## Usage

Run on every toon you want to track:

```
/lua run quest_sync
```

The UI window opens automatically.

### Commands

| Command | Description |
|---|---|
| `/qs stop` | Stop the script |
| `/qs ui` | Toggle the ImGui window |
| `/qs broadcast` | Force an immediate re-broadcast of your task list |

### UI Buttons

| Button | Description |
|---|---|
| **Broadcast** | Push your current task list and objective statuses to peers now |
| **Start Group** | Start quest_sync on all other group members via DanNet (`/dgge`). DanNet is used here because Actors can only message toons already running the script — DanNet can reach group members who haven't started it yet. |
| **Stop** | Stop the script |

## How it works

Each toon broadcasts its task titles and objective statuses via the MQ Actors mailbox `quest_sync`. The UI shows only tasks that at least two toons share, with one column per toon and one row per objective. Statuses update automatically every 10 seconds and immediately when a peer first joins.

## Notes

- The Task Window must be open (even minimized is fine) for T-type solo task objectives to populate
- Objective data for T-type tasks is read from the Task Window UI and cached — it updates on each Broadcast
- T-type task support via the Task Window is a workaround for MQ2 bug [#1058](https://github.com/macroquest/macroquest/issues/1058). A fix has been merged ([PR #1059](https://github.com/macroquest/macroquest/pull/1059)) and will be available after MacroQuest is rebuilt — the window fallback will be removed in a future release once the fix is widely shipped
