-- quest_sync/init.lua
-- Real-time quest and task objective sync for MacroQuest boxing crews.
--
-- Shows objectives for quests and solo tasks shared by multiple toons on the
-- same server.  Uses the Task Window UI (TASK_TaskList col 3) to capture T-type
-- solo tasks on MQ builds without PR #1059, where the Task TLO does not return them.
--
-- Install:  extract the zip into MQ/lua/ (creates quest_sync/init.lua)
-- Run on every toon:  /lua run quest_sync
-- Commands:
--   /qs stop      - stop the script
--   /qs ui        - toggle the ImGui window
--   /qs broadcast - force an immediate re-broadcast of your task list
-- UI buttons:
--   Broadcast    - force an immediate re-broadcast of this toon's task list
--   Start Group  - start quest_sync on all other group members via DanNet (/dgge)
--   Stop         - stop the script

local mq     = require('mq')
local actors = require('actors')
require('ImGui')

local STALE_SECS       = 15   -- seconds before a toon's data is shown as stale
local PURGE_SECS       = 60   -- seconds before a silent toon is removed from the list
local TASK_SLOTS       = 31   -- 1 shared + 1 task + 29 quests; older MQ builds can have empty slots between quests
local MAX_OBJECTIVES   = 20   -- matches MAX_TASK_ELEMENTS in eqlib
local function now() return math.floor(mq.gettime() / 1000) end

-- myName can be empty this early; the Main section retries, and updates it when you switch characters.
local myName          = mq.TLO.Me.CleanName() or ''
local myServer        = mq.TLO.EverQuest.Server() or ''  -- filter cross-server actor messages
local mySessionId     = mq.gettime()  -- millisecond precision; survives same-second restart
local openGUI         = true
local running         = true   -- main-loop sentinel; separate from openGUI so hiding the window does not stop broadcasting
local needsTaskBroadcast   = false  -- set by Broadcast button, /qs broadcast, or an update for an unknown task; triggers broadcastTasks() in main loop
local updatedTitles        = {}     -- set of task titles EQ reported as updated; main loop re-reads only these
local needsStartGroup      = false  -- Start Group button; handled in main loop (mq.cmd not safe from render)
local toons           = {}   -- [name] = { titles={str,...}, statuses={{},...}, updated=time, session=id, reported=bool }
local mailbox         = nil
local selectedQuest        = nil  -- currently selected quest title in the combo
local selectedQuestObjectives = {}   -- getMyObjectives result for objectivesCachedFor; populated by main loop, read by render
local objectivesCachedFor     = nil  -- which quest selectedQuestObjectives belongs to; render checks this before displaying
local cachedCommonQuests   = {}   -- getCommonQuests result; populated by main loop, read by render (avoid per-frame TLO reads)
local cachedNow            = 0    -- now() snapshot updated each tick; render reads this instead of calling mq.gettime() per row
local lastKnownTitles      = {}   -- titles sent in the last full broadcast; a difference triggers a new one
local lastFullBroadcast    = 0    -- timestamp of last full broadcast; safety-net periodic refresh
local BROADCAST_INTERVAL_SECS = 30  -- seconds between full broadcasts when titles are stable (fallback for objective completions)

-- ── Task collection ──────────────────────────────────────────────────────────
-- Returns a Task Window child control, or nil when the window is closed.
local function getTaskWndChild(childName)
    local child = mq.TLO.Window('TaskWnd/' .. childName)
    if mq.TLO.Window('TaskWnd').Open() and child.Open() then return child end
    return nil
end

-- Returns a flat array of task title strings (no objectives).
-- Reads from TaskWnd listbox (col 3) to capture T-type tasks that Task TLO misses on older MQ builds.
local function collectMyTitles()
    local titles = {}
    local seen   = {}

    local function addTitle(title)
        if title and title ~= '' and not seen[title] then
            seen[title] = true
            table.insert(titles, title)
        end
    end

    -- Primary: read titles from the Task Window UI (works for Q and T type)
    local taskList = getTaskWndChild('TASK_TaskList')
    if taskList then
        for row = 1, taskList.Items() do
            addTitle(taskList.List(row, 3)())
        end
    end

    -- Fallback: Task TLO (in case window is closed or inaccessible)
    if #titles == 0 then
        for slot = 1, TASK_SLOTS do
            addTitle(mq.TLO.Task(slot).Title())
        end
    end

    return titles
end

-- ── Window-based objective reader (fallback for T-type tasks) ────────────────
local taskWindowCache = {}  -- [title] = { {instruction, status}, ... }

local function getObjectivesFromWindow(title)
    if taskWindowCache[title] then return taskWindowCache[title] end

    local objectives = {}
    local taskList = getTaskWndChild('TASK_TaskList')
    if not taskList then return objectives end

    -- Find the listbox row matching this title
    local targetRow = nil
    for row = 1, taskList.Items() do
        if taskList.List(row, 3)() == title then
            targetRow = row
            break
        end
    end
    if not targetRow then return objectives end

    -- Remember the current selection so we can restore it afterward.
    local previousRow = taskList.SelectedIndex() or 0

    -- Select the row to populate the objective panel
    mq.cmdf('/notify TaskWnd TASK_TaskList listselect %d', targetRow)
    mq.delay(100)  -- wait for EQ's game frame to populate TASK_TaskElementList (doevents() is not enough)

    -- Read objectives from the element list (window may have closed during the delay)
    local objectiveList = getTaskWndChild('TASK_TaskElementList')
    if objectiveList then
        for row = 1, objectiveList.Items() do
            local instruction = objectiveList.List(row, 1)() or ''
            if instruction == '' then break end
            table.insert(objectives, { instruction = instruction, status = objectiveList.List(row, 2)() or '' })
        end
        taskWindowCache[title] = objectives
    end

    -- Restore the user's previous selection
    if previousRow > 0 and getTaskWndChild('TASK_TaskList') then
        mq.cmdf('/notify TaskWnd TASK_TaskList listselect %d', previousRow)
    end

    return objectives
end

-- ── Objective collectors ─────────────────────────────────────────────────────
-- Reads objectives for a specific quest from THIS toon's own task data (not other toons).
local function getMyObjectives(title)
    -- Try Task TLO first (Q-type on every build, T-type on newer ones)
    local objectives = {}
    local task = mq.TLO.Task('=' .. title)
    for objectiveIndex = 1, MAX_OBJECTIVES do
        local objective = task.Objective(objectiveIndex)
        local instruction = objective.Instruction() or ''
        if instruction == '' then break end
        table.insert(objectives, { instruction = instruction, status = objective.Status() or '' })
    end
    if #objectives > 0 then return objectives end

    -- Fallback: window-based for T-type tasks on older builds
    return getObjectivesFromWindow(title)
end

-- Returns one task's objective statuses in order, e.g. { 'Done', '0/1' }.
local function getMyStatuses(title)
    local statuses = {}
    for _, objective in ipairs(getMyObjectives(title)) do
        table.insert(statuses, objective.status)
    end
    return statuses
end

-- Snapshots selectedQuest and refreshes selectedQuestObjectives/objectivesCachedFor.
-- Must only be called from the main loop (getMyObjectives yields via mq.delay).
local function refreshObjectiveCache()
    local quest = selectedQuest  -- snapshot before any yield so a mid-read combo change can't mislabel results
    selectedQuestObjectives = quest and getMyObjectives(quest) or {}
    objectivesCachedFor     = quest
end

-- Returns the index of title in a toon's titles array, or nil if not found.
local function findTitleIndex(titles, title)
    for i, knownTitle in ipairs(titles or {}) do
        if knownTitle == title then return i end
    end
    return nil
end

-- ── Broadcast ────────────────────────────────────────────────────────────────
-- Server-scoped address keeps routing to same-server toons only. The server
-- field is also embedded in every broadcast so onMessage can filter as a
-- second line of defense if routing ever misbehaves.
local function serverAddr() return { server = myServer, mailbox = 'quest_sync' } end

local function broadcastPing()
    if myName == '' then return end
    if mailbox then mailbox:send(serverAddr(), { name = myName, ping = true, session = mySessionId, server = myServer }) end
    -- ensure self appears in the toon list even if titles aren't loaded yet
    if not toons[myName] then
        toons[myName] = { titles = {}, statuses = {}, updated = now() }
    else
        toons[myName].updated = now()
    end
end

local function sendMyTasks(titles, statuses)
    if mailbox then mailbox:send(serverAddr(), { name = myName, titles = titles, statuses = statuses, server = myServer }) end
    toons[myName] = { titles = titles, statuses = statuses, updated = now() }
end

local function broadcastTasks()
    if myName == '' then return end
    taskWindowCache = {}  -- invalidate before re-reading so completed objectives are not served stale
    local titles = collectMyTitles()
    local statuses = {}
    for i, title in ipairs(titles) do statuses[i] = getMyStatuses(title) end
    sendMyTasks(titles, statuses)
end

-- Re-reads and sends only the changed tasks; returns false if one is not in our known task list.
local function broadcastUpdatedTasks(changedTitles)
    local titles, statuses = toons[myName].titles, toons[myName].statuses
    for title in pairs(changedTitles) do
        local titleIndex = findTitleIndex(titles, title)
        if not titleIndex then return false end
        taskWindowCache[title] = nil
        statuses[titleIndex] = getMyStatuses(title)
    end
    sendMyTasks(titles, statuses)
    return true
end

local function onTaskUpdate(_, title)
    updatedTitles[title] = true
end

-- Send our current task list directly back to one toon (point-to-point, no group re-broadcast).
local function replyTasks(message)
    if myName == '' then return end
    local titles   = toons[myName] and toons[myName].titles   or {}
    local statuses = toons[myName] and toons[myName].statuses or {}
    message:send({ name = myName, titles = titles, statuses = statuses })
end

-- ── Actors mailbox ───────────────────────────────────────────────────────────
local function onMessage(message)
    local data = message.content
    if not data then return end
    if data.server and data.server ~= myServer then return end
    -- Ignore messages from ourselves (Actors delivers broadcasts back to the sender
    -- even with a server-scoped address). Use message.sender rather than the payload
    -- name so the check doesn't rely on the sender truthfully embedding their own name.
    if message.sender and message.sender.character == myName then return end
    if data.name and data.ping then
        -- Heartbeat ping sent every main-loop tick (~1 s).
        -- data.session is set to the toon's startup timestamp; it changes on every restart.
        -- Reply (and clear reported) when: toon is brand-new, session changed (restart
        -- detected regardless of timing), or last heartbeat was stale (> STALE_SECS).
        -- Do NOT reply to every steady-state heartbeat; that causes O(N²) traffic.
        local toon           = toons[data.name]
        local isNew          = not toon
        local sessionChanged = not isNew and (toon.session ~= data.session)
        local wasStale       = not isNew and not sessionChanged
                               and (now() - (toon.updated or 0)) > STALE_SECS
        if isNew then
            toons[data.name] = { titles = {}, statuses = {}, updated = now(), session = data.session }
            replyTasks(message)
        elseif sessionChanged or wasStale then
            toon.updated  = now()
            toon.session  = data.session
            toon.reported = false
            replyTasks(message)
        else
            -- Known current toon, same session: just refresh heartbeat timestamp.
            toon.updated = now()
        end
    elseif data.name and data.titles then
        -- Task payload: update the toon's titles and statuses
        -- Use toon.reported (not title count) to decide whether to respond:
        -- two toons with empty task lists must not keep triggering each other.
        local firstReport = not (toons[data.name] and toons[data.name].reported)
        if toons[data.name] then
            toons[data.name].titles   = data.titles
            toons[data.name].statuses = data.statuses or {}
            toons[data.name].updated  = now()
            toons[data.name].reported = true
        else
            toons[data.name] = { titles = data.titles, statuses = data.statuses or {}, updated = now(), reported = true }
        end
        -- Respond directly to this toon only the first time they report
        if firstReport then
            replyTasks(message)
        end
    end
end

-- ── Utilities ────────────────────────────────────────────────────────────────
-- Returns true only if the toon exists and has at least one title entry.
local function hasTasks(toon)
    return toon and toon.titles and #toon.titles > 0
end

-- Returns a sorted list of quest titles shared between the local toon and at least one other toon.
-- Pass myTitles in from the caller to avoid a redundant collectMyTitles() call per tick.
local function getCommonQuests(myTitles)
    if #myTitles == 0 then return {} end

    local mySet = {}
    for _, title in ipairs(myTitles) do mySet[title] = true end

    local onOtherToon = {}
    for name, toon in pairs(toons) do
        if name ~= myName and hasTasks(toon) then
            for _, title in ipairs(toon.titles) do
                if mySet[title] then onOtherToon[title] = true end
            end
        end
    end

    local result = {}
    for _, title in ipairs(myTitles) do
        if onOtherToon[title] then table.insert(result, title) end
    end
    table.sort(result)
    return result
end

-- ── ImGui render ─────────────────────────────────────────────────────────────
local function render()
    if not openGUI then return end

    -- Begin returns (p_open, draw_contents).
    -- windowOpen = false when X is pressed; visible = false when collapsed.
    local windowOpen, visible = ImGui.Begin('Quest Sync', true)
    if not windowOpen then
        openGUI = false   -- X pressed; hide only, broadcasting continues
        ImGui.End()
        return
    end

    if visible then
        -- Top buttons
        if ImGui.Button('Broadcast') then
            needsTaskBroadcast = true
        end
        ImGui.SameLine()
        if ImGui.Button('Start Group') then
            needsStartGroup = true
        end
        ImGui.SameLine()
        if ImGui.Button('Stop') then
            running = false
            openGUI = false
        end
        ImGui.Separator()

        local commonQuests = cachedCommonQuests

        if #commonQuests == 0 then
            ImGui.TextDisabled('No quests in common with any toons yet.')
        else
            -- Validate selectedQuest is still in commonQuests
            if selectedQuest ~= nil then
                local stillValid = false
                for _, quest in ipairs(commonQuests) do
                    if quest == selectedQuest then stillValid = true break end
                end
                if not stillValid then selectedQuest = nil end
            end

            -- Quest picker combo
            local previewLabel = selectedQuest or '(select a quest)'
            if ImGui.BeginCombo('Quest', previewLabel) then
                for _, quest in ipairs(commonQuests) do
                    local isSelected = (selectedQuest == quest)
                    if ImGui.Selectable(quest, isSelected) then
                        selectedQuest = quest
                    end
                end
                ImGui.EndCombo()
            end

            -- Objective comparison table
            if selectedQuest then
                ImGui.Separator()

                -- Use objectives pre-fetched by the main loop (getMyObjectives must not run from render).
                -- Guard against a stale cache from a previous quest selection.
                local myObjectives = (objectivesCachedFor == selectedQuest) and selectedQuestObjectives or {}

                -- Sort toon names: self first, then alphabetical (exclude toons with no titles)
                local toonNames = {}
                for name, toon in pairs(toons) do
                    if hasTasks(toon) then table.insert(toonNames, name) end
                end
                table.sort(toonNames, function(a, b)
                    if a == myName then return true end
                    if b == myName then return false end
                    return a < b
                end)

                -- Columns: Objective | toon1 | toon2 | ...
                local colCount = 1 + #toonNames
                if ImGui.BeginTable('##quest_obj_table', colCount, ImGuiTableFlags.Borders) then
                    ImGui.TableSetupColumn('Objective', ImGuiTableColumnFlags.WidthStretch)
                    for _, name in ipairs(toonNames) do
                        ImGui.TableSetupColumn(name, ImGuiTableColumnFlags.WidthFixed, 90)
                    end
                    ImGui.TableHeadersRow()

                    if #myObjectives == 0 then
                        ImGui.TableNextRow()
                        ImGui.TableNextColumn()
                        ImGui.TextDisabled(objectivesCachedFor == selectedQuest and '(no objectives found)' or 'Loading...')
                    else
                        for objectiveIndex, objective in ipairs(myObjectives) do
                            ImGui.TableNextRow()
                            ImGui.TableNextColumn()
                            ImGui.TextWrapped(objective.instruction)

                            for _, name in ipairs(toonNames) do
                                ImGui.TableNextColumn()
                                local toon  = toons[name]
                                local stale = toon and (cachedNow - (toon.updated or 0)) > STALE_SECS

                                if stale then
                                    ImGui.TextColored(0.5, 0.5, 0.5, 1, '(?)')
                                elseif name == myName then
                                    local displayText = objective.status ~= '' and objective.status or '-'
                                    ImGui.TextColored(1, 0.85, 0.3, 1, displayText)
                                else
                                    local titleIndex = findTitleIndex(toon and toon.titles, selectedQuest)
                                    if titleIndex then
                                        local toonStatus = toon.statuses and toon.statuses[titleIndex] and toon.statuses[titleIndex][objectiveIndex]
                                        local display = (toonStatus and toonStatus ~= '') and toonStatus or '?'
                                        ImGui.Text(display)
                                    else
                                        ImGui.Text('-')
                                    end
                                end
                            end
                        end
                    end

                    ImGui.EndTable()
                end
            end
        end

        ImGui.Separator()

        -- Toon list footer
        ImGui.TextDisabled('Toons:')
        local footerNames = {}
        for name in pairs(toons) do table.insert(footerNames, name) end
        table.sort(footerNames, function(a, b)
            if a == myName then return true end
            if b == myName then return false end
            return a < b
        end)
        for _, name in ipairs(footerNames) do
            local toon  = toons[name]
            local stale = toon and (cachedNow - (toon.updated or 0)) > STALE_SECS
            if name == myName then
                ImGui.TextColored(1, 0.85, 0.3, 1, '  ' .. name)
            elseif stale then
                ImGui.TextColored(0.5, 0.5, 0.5, 1, '  ' .. name .. ' (?)')
            else
                ImGui.Text('  ' .. name)
            end
        end
    end

    ImGui.End()
end

-- ── Commands ─────────────────────────────────────────────────────────────────
mq.bind('/qs', function(arg)
    arg = ((arg or ''):lower():gsub('^%s+', ''):gsub('%s+$', ''))
    if arg == 'stop' then
        running = false
        openGUI = false
    elseif arg == 'ui' then
        openGUI = not openGUI
        printf('\ay[QS]\ax Window %s.', openGUI and 'shown' or 'hidden')
    elseif arg == 'broadcast' then
        broadcastPing()
        needsTaskBroadcast = true
        printf('\ay[QS]\ax Broadcast queued.')
    else
        printf('\ay[QS]\ax Commands: /qs stop | /qs ui | /qs broadcast')
    end
end)

-- ── Main ─────────────────────────────────────────────────────────────────────
mailbox = actors.register('quest_sync', onMessage)
mq.event('taskUpdate', "#*#Your task '#1#' has been updated#*#", onTaskUpdate)
mq.imgui.init('QuestSync', render)

-- Wait for TLOs to be ready, retrying until CleanName is available
local nameWait = 0
while myName == '' and nameWait < 10 do
    mq.delay(1000)
    myName = mq.TLO.Me.CleanName() or ''
    nameWait = nameWait + 1
end
if myName == '' then
    printf('\ar[QS]\ax Could not read character name after 10 seconds. Is a character logged in? Exiting.')
    mq.imgui.destroy('QuestSync')
    mailbox:unregister()
    mq.exit()
end
-- Re-resolve server now that TLOs are ready; the module-level capture may have been empty on fast load
myServer = mq.TLO.EverQuest.Server() or ''

broadcastPing()
mq.delay(500)
broadcastTasks()
lastKnownTitles   = toons[myName] and toons[myName].titles or {}
lastFullBroadcast = now()

local lastCachedQuest = nil

-- Clears everything that belonged to the previous character.
local function switchCharacter(newName)
    myName                  = newName
    myServer                = mq.TLO.EverQuest.Server() or ''
    mySessionId             = mq.gettime()
    toons                   = {}
    selectedQuest           = nil
    selectedQuestObjectives = {}
    objectivesCachedFor     = nil
    lastCachedQuest         = nil
    cachedCommonQuests      = {}
    updatedTitles           = {}
    needsTaskBroadcast      = true
    printf('\ay[QS]\ax Now syncing as %s.', myName)
end

local function syncTasks()
    local didBroadcast = false

    if next(updatedTitles) and not needsTaskBroadcast then
        local changedTitles = updatedTitles
        updatedTitles = {}
        if broadcastUpdatedTasks(changedTitles) then
            refreshObjectiveCache()
            lastCachedQuest = objectivesCachedFor
        else
            needsTaskBroadcast = true
        end
    end

    if needsTaskBroadcast then
        needsTaskBroadcast = false
        updatedTitles = {}
        broadcastTasks()
        lastKnownTitles   = toons[myName] and toons[myName].titles or {}
        lastFullBroadcast = cachedNow
        refreshObjectiveCache()
        lastCachedQuest = objectivesCachedFor
        didBroadcast = true
    end

    if needsStartGroup then
        needsStartGroup = false
        if mq.TLO.Plugin('MQ2DanNet').IsLoaded() then
            mq.cmd('/dgge /lua run quest_sync')
        else
            printf('\ar[QS]\ax Start Group requires MQ2DanNet (not loaded).')
        end
    end

    -- Refresh cached objectives whenever the selected quest changes
    if selectedQuest ~= lastCachedQuest then
        refreshObjectiveCache()
        lastCachedQuest = objectivesCachedFor
    end

    -- Remove toons that have gone completely silent (disconnected/logged out)
    local toRemove = {}
    for name, toon in pairs(toons) do
        if name ~= myName and (now() - (toon.updated or 0)) > PURGE_SECS then
            toRemove[#toRemove + 1] = name
        end
    end
    for _, name in ipairs(toRemove) do toons[name] = nil end

    broadcastPing()

    -- Compute titles once per tick; reuse for change detection and common-quest intersection.
    local newTitles = collectMyTitles()

    -- Refresh common quest list every tick (cheap set intersection, avoids per-frame TLO reads)
    cachedCommonQuests = getCommonQuests(newTitles)

    -- Change detection: read titles cheaply (list read only, no window selection changes).
    -- Only do a full broadcast (which may click through Task Window selections to read objectives)
    -- when the title list actually changed, or as a periodic safety net for objective completions.
    local titlesChanged = (#newTitles ~= #lastKnownTitles)
    if not titlesChanged then
        for i, title in ipairs(newTitles) do
            if title ~= (lastKnownTitles[i] or '') then titlesChanged = true break end
        end
    end
    local intervalElapsed = (cachedNow - lastFullBroadcast) >= BROADCAST_INTERVAL_SECS

    if (titlesChanged or intervalElapsed) and not didBroadcast then
        lastFullBroadcast = cachedNow
        broadcastTasks()
        -- Use the snapshot that was actually transmitted; broadcastTasks() yields via mq.delay
        -- so newTitles (computed before the call) may no longer match what was sent.
        lastKnownTitles   = toons[myName] and toons[myName].titles or {}
        refreshObjectiveCache()
        lastCachedQuest = objectivesCachedFor
    end
end

while running do
    mq.delay(1000)
    mq.doevents()
    cachedNow = now()
    local currentName = mq.TLO.Me.CleanName() or ''
    if mq.TLO.EverQuest.GameState() == 'INGAME' and currentName ~= '' then
        if currentName ~= myName then switchCharacter(currentName) end
        syncTasks()
    end
end

mq.imgui.destroy('QuestSync')
mq.unevent('taskUpdate')
mailbox:unregister()
