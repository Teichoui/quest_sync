# quest_sync

Real-time quest and task objective sync across your boxing crew.

![Quest Sync overlay](https://raw.githubusercontent.com/Teichoui/quest_sync/master/docs/overlay.png)

## Features

- Shows quests and tasks your current toon shares with at least one other synced toon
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

The main way to install and update scripts from RedGuides is [redfetch](https://www.redguides.com/community/resources/redfetch.3177/). Click `watch` on the [quest_sync page](https://www.redguides.com/community/resources/quest_sync.3390/), then click `Easy Update` in redfetch.

To install it by hand, extract the zip into your `MQ/lua/` directory. It will create:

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
| **Broadcast** | Share your current task list and objective statuses with connected toons on the same server now |
| **Start Group** | Start quest_sync on all other group members via DanNet (`/dgge`). DanNet is used here because Actors can only message toons already running the script; DanNet can reach group members who haven't started it yet. Requires MQ2DanNet; a warning is printed if it is not loaded. |
| **Stop** | Stop the script |

## How it works

Quest Sync sends a heartbeat every second and exchanges task titles and objective progress through MQ Actors. It syncs with connected toons on the same EverQuest server that are running `quest_sync`, regardless of group membership. The quest picker only shows quests and tasks your current toon shares with at least one of those toons. Select a quest to see one row per objective and one column per toon.

Task data updates in four situations:
- **Immediately** when your task list changes (new task added or completed)
- **Immediately** when any objective updates: EverQuest sends a chat message when a kill count increments, an item is looted, an NPC is hailed, etc., and the script reacts to it in real time
- **On join**: a newly detected toon receives your current task data directly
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

- Quest Sync needs MacroQuest build 3.1.52471.76 or newer, which has the [solo-task fix](https://github.com/macroquest/macroquest/pull/1059). The Task Window does not need to be open.
- Objective data refreshes automatically on task updates and on each manual Broadcast.
