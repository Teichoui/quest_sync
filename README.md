# quest_sync

Real-time quest and task objective sync across your boxing crew.

![Quest Sync overlay](https://raw.githubusercontent.com/Teichoui/quest_sync/master/docs/overlay.png)

## Features

- Shows all tasks shared with any other toon on the same server running the script
- Displays each objective's status per toon side-by-side so you can see who is ahead or behind
- Supports both Q-type (Quest) and T-type (Solo Task) task entries
- Toon list footer with stale-data indicators so you know whose data is fresh
- Broadcast, Start Group, and Stop buttons
- Uses MQ Actors for sync (no DanNet observe spam, no polling)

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

To autostart on every login, add the following to your `server_charactername.cfg` file in your EverQuest directory:

```
/lua run quest_sync
```

### Commands

| Command | Description |
|---|---|
| `/qs stop` | Stop the script |
| `/qs ui` | Toggle the ImGui window |
| `/qs broadcast` | Force an immediate re-broadcast of your task list |

### UI Buttons

| Button | Description |
|---|---|
| **Broadcast** | Push your current task list and objective statuses to all toons now |
| **Start Group** | Start quest_sync on all other group members via DanNet (`/dgge`). DanNet is used here because Actors can only message toons already running the script; DanNet can reach group members who haven't started it yet. Requires MQ2DanNet; a warning is printed if it is not loaded. |
| **Stop** | Stop the script |

## How it works

Each toon sends a heartbeat ping every second and broadcasts its task titles and objective statuses via the MQ Actors mailbox `quest_sync`. Actors messages are scoped to the current server, so toons on other servers are never involved. Any toon on the same server running the script will sync, not just group members. The UI shows only tasks that at least two toons share, with one column per toon and one row per objective.

Task data updates in four situations:
- **Immediately** when your task list changes (new task added or completed)
- **Immediately** when any objective updates: EverQuest sends a chat message when a kill count increments, an item is looted, an NPC is hailed, etc., and the script reacts to it in real time
- **On join**: when a new toon is detected, it receives a direct point-to-point reply with your current data rather than a group-wide re-broadcast
- **Every 30 seconds** as a safety net for cases where the EQ task-update message is suppressed

If a toon restarts, the script detects the new session on the very first heartbeat and sends a fresh data reply immediately, even if it restarted within the 15-second stale window.

Toons that stop responding are marked stale (greyed out with `(?)`) after 15 seconds and removed from the list entirely after 60 seconds.

## Multi-PC boxing

No extra setup is needed in most cases. MQ instances on the same home network find each other automatically.

If toons on different PCs are not syncing, you may need to add a `[NetworkPeers]` section to `MacroQuest.ini` on each machine. This tells Actors where to reach the other machines explicitly, and is usually only needed when auto-discovery is blocked (different subnets, VPNs, strict firewalls, etc.):

```ini
[NetworkPeers]
192.168.1.101=7781
192.168.1.102=7781
```

Replace the addresses with the actual LAN IP addresses of your other machines.

MacroQuest.exe (the launcher) must stay running on every machine. It is the Actors router; if it closes, cross-machine sync stops.

## Notes

- The Task Window must be open (even minimized is fine) for T-type solo task objectives to populate
- Objective data for T-type tasks is read from the Task Window UI and cached. It refreshes automatically on task updates and on each manual Broadcast
- T-type task support via the Task Window is a workaround for MQ2 bug [#1058](https://github.com/macroquest/macroquest/issues/1058). A fix has been merged ([PR #1059](https://github.com/macroquest/macroquest/pull/1059)) and will be available after MacroQuest is rebuilt. The script is already written to use the Task TLO natively once the fix is in; the window fallback will be bypassed automatically with no changes needed
