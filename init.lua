-- quest_sync.lua
-- Real-time quest and task objective sync for MacroQuest boxing crews.
--
-- Shows objectives for quests and solo tasks shared by multiple toons on the
-- same server.  Uses the Task Window UI (TASK_TaskList col 3) to capture T-type
-- solo tasks (workaround for MQ2 bug #1058; fix merged in PR #1059).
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

local STALE_SECS       = 15   -- seconds before a peer's data is shown as stale
local PURGE_SECS       = 60   -- seconds before a silent peer is removed from the list
local TASK_SCAN_LIMIT  = 40   -- ceiling above actual client slots (1 task + 29 quests + 1 shared)
local OBJ_SCAN_LIMIT   = 20   -- matches MAX_TASK_ELEMENTS in eqlib
local function now() return math.floor(mq.gettime() / 1000) end

-- myName is resolved lazily after startup delay; captured here as a fallback.
local myName          = mq.TLO.Me.CleanName() or ''
local myServer        = mq.TLO.EverQuest.Server() or ''  -- filter cross-server actor messages
local mySessionId     = mq.gettime()  -- millisecond precision; survives same-second restart
local openGUI         = true
local running         = true   -- main-loop sentinel; separate from openGUI so hiding the window does not stop broadcasting
local needsBroadcastTitles = false  -- set by Broadcast button / /qs broadcast; triggers broadcastTasks() in main loop
local needsStartGroup      = false  -- Start Group button; handled in main loop (mq.cmd not safe from render)
local peers           = {}   -- [name] = { titles={str,...}, statuses={{},...}, updated=time, session=id, reported=bool }
local mailbox         = nil
local selectedQuest        = nil  -- currently selected quest title in the combo
local selectedQuestObjectives = {}   -- getMyObjectives result for objectivesCachedFor; populated by main loop, read by render
local objectivesCachedFor     = nil  -- which quest selectedQuestObjectives belongs to; render checks this before displaying
local cachedCommonQuests   = {}   -- getCommonQuests result; populated by main loop, read by render (avoid per-frame TLO reads)
local cachedNow            = 0    -- now() snapshot updated each tick; render reads this instead of calling mq.gettime() per row
local lastKnownTitles      = {}   -- cheap title snapshot; full broadcast only fires when this changes
local lastFullBroadcast    = 0    -- timestamp of last full broadcast; safety-net periodic refresh
local BROADCAST_INTERVAL_SECS = 30  -- seconds between full broadcasts when titles are stable (fallback for objective completions)

-- ── Task collection ──────────────────────────────────────────────────────────
-- Returns a flat array of task title strings (no objectives).
-- Reads from TaskWnd listbox (col 3) to capture T-type tasks that Task TLO misses.
local function collectMyTitles()
    local titles = {}
    local seen   = {}

    -- Primary: read titles from the Task Window UI (works for Q and T type)
    local ok_wnd, wndOpen = pcall(function() return mq.TLO.Window('TaskWnd').Open() end)
    if not ok_wnd then print(('[quest_sync] TaskWnd.Open error: %s'):format(tostring(wndOpen))) end
    if ok_wnd and wndOpen then
        local ok_list, listOpen = pcall(function() return mq.TLO.Window('TaskWnd').Child('TASK_TaskList').Open() end)
        if not ok_list then print(('[quest_sync] TASK_TaskList.Open error: %s'):format(tostring(listOpen))) end
        if ok_list and listOpen then
            local list = mq.TLO.Window('TaskWnd').Child('TASK_TaskList')
            for i = 1, TASK_SCAN_LIMIT do
                local ok, title = pcall(function() return list.List(i, 3)() end)
                if not ok then print(('[quest_sync] title list read error row %d: %s'):format(i, tostring(title))) break end
                if title and title ~= '' and not seen[title] then
                    seen[title] = true
                    table.insert(titles, title)
                end
            end
        end
    end

    -- Fallback: Task TLO (in case window is closed or inaccessible)
    if #titles == 0 then
        for i = 1, TASK_SCAN_LIMIT do
            local ok, title = pcall(function()
                local task = mq.TLO.Task(i)
                if not task then return nil end
                return task.Title()
            end)
            if ok and title and title ~= '' and not seen[title] then
                seen[title] = true
                table.insert(titles, title)
            end
        end
    end

    return titles
end

-- ── Window-based objective reader (fallback for T-type tasks) ────────────────
local taskWindowCache = {}  -- [title] = { {instruction, status}, ... }

local function getObjectivesFromWindow(title)
    if taskWindowCache[title] ~= nil then return taskWindowCache[title] end

    local objectives = {}

    local ok_wnd, wndOpen = pcall(function() return mq.TLO.Window('TaskWnd').Open() end)
    if not ok_wnd then print(('[quest_sync] TaskWnd.Open error: %s'):format(tostring(wndOpen))) return objectives end
    if not wndOpen then return objectives end

    local ok_list, listOpen = pcall(function() return mq.TLO.Window('TaskWnd').Child('TASK_TaskList').Open() end)
    if not ok_list then print(('[quest_sync] TASK_TaskList.Open error: %s'):format(tostring(listOpen))) return objectives end
    if not listOpen then return objectives end

    local list = mq.TLO.Window('TaskWnd').Child('TASK_TaskList')

    -- Remember the current selection so we can restore it afterward.
    local ok_sel, prevRow = pcall(function() return list.SelectedIndex() end)
    if not ok_sel then print(('[quest_sync] SelectedIndex error: %s'):format(tostring(prevRow))) end
    if type(prevRow) ~= 'number' then prevRow = nil end

    -- Find the listbox row matching this title
    local targetRow = nil
    for i = 1, TASK_SCAN_LIMIT do
        local ok, rowTitle = pcall(function() return list.List(i, 3)() end)
        if not ok then print(('[quest_sync] task list read error row %d: %s'):format(i, tostring(rowTitle))) break end
        if rowTitle == title then targetRow = i break end
    end
    if not targetRow then return objectives end

    -- Select the row to populate the objective panel
    mq.cmdf('/notify TaskWnd TASK_TaskList listselect %d', targetRow)
    mq.delay(100)  -- wait for EQ's game frame to populate TASK_TaskElementList (doevents() is not enough)

    -- Read objectives from the element list (window may have closed during the delay)
    local ok_elem, elemOpen = pcall(function() return mq.TLO.Window('TaskWnd').Child('TASK_TaskElementList').Open() end)
    if not ok_elem then print(('[quest_sync] TASK_TaskElementList.Open error: %s'):format(tostring(elemOpen))) end
    if ok_elem and elemOpen then
        local elemList = mq.TLO.Window('TaskWnd').Child('TASK_TaskElementList')
        for objIdx = 1, OBJ_SCAN_LIMIT do
            local instrOk, instrText   = pcall(function() return elemList.List(objIdx, 1)() end)
            local statusOk, statusText = pcall(function() return elemList.List(objIdx, 2)() end)
            if not instrOk then print(('[quest_sync] objective read error row %d: %s'):format(objIdx, tostring(instrText))) break end
            if not statusOk then print(('[quest_sync] status read error row %d: %s'):format(objIdx, tostring(statusText))) end
            if instrText and instrText ~= '' then
                table.insert(objectives, { instruction = instrText, status = statusText or '' })
            else
                break
            end
        end
        taskWindowCache[title] = objectives
    end

    -- Restore the user's previous selection
    if prevRow and prevRow > 0 then
        local ok_reopen, stillOpen = pcall(function() return mq.TLO.Window('TaskWnd').Open() end)
        if ok_reopen and stillOpen then
            mq.cmdf('/notify TaskWnd TASK_TaskList listselect %d', prevRow)
        end
    end

    return objectives
end

-- ── Objective collectors ─────────────────────────────────────────────────────
-- Returns a parallel array of status arrays matching the titles array.
-- statuses[i] = { 'Done', '0/1', ... } for titles[i].
local function collectMyStatuses(titles)
    local statuses = {}
    for idx, title in ipairs(titles) do
        statuses[idx] = {}

        -- Try Task TLO first (works for Q-type)
        for i = 1, TASK_SCAN_LIMIT do
            local ok, result = pcall(function()
                local task = mq.TLO.Task(i)
                if not task then return nil end
                if task.Title() ~= title then return nil end
                local statusList = {}
                local objIdx = 1
                while objIdx <= OBJ_SCAN_LIMIT do
                    local obj = task.Objective(objIdx)
                    if not obj or not obj.Instruction() or obj.Instruction() == '' then break end
                    table.insert(statusList, obj.Status() or '')
                    objIdx = objIdx + 1
                end
                return statusList
            end)
            if ok and result then
                statuses[idx] = result
                break
            end
        end

        -- Fallback: window-based for T-type tasks
        if #statuses[idx] == 0 then
            local objs = getObjectivesFromWindow(title)
            for _, obj in ipairs(objs) do
                table.insert(statuses[idx], obj.status)
            end
        end
    end
    return statuses
end

-- Reads objectives for a specific quest from THIS toon's own TLOs (not peers).
local function getMyObjectives(title)
    -- Try Task TLO first (works for Q-type)
    for i = 1, TASK_SCAN_LIMIT do
        local ok, result = pcall(function()
            local task = mq.TLO.Task(i)
            if not task then return nil end
            if task.Title() ~= title then return nil end
            local objectives = {}
            local objIdx = 1
            while objIdx <= OBJ_SCAN_LIMIT do
                local obj = task.Objective(objIdx)
                if not obj or not obj.Instruction() or obj.Instruction() == '' then break end
                table.insert(objectives, { instruction = obj.Instruction(), status = obj.Status() or '' })
                objIdx = objIdx + 1
            end
            return objectives
        end)
        if ok and result then return result end
    end

    -- Fallback: window-based for T-type tasks
    return getObjectivesFromWindow(title)
end

-- Snapshots selectedQuest and refreshes selectedQuestObjectives/objectivesCachedFor.
-- Must only be called from the main loop (getMyObjectives yields via mq.delay).
local function refreshObjectiveCache()
    local quest = selectedQuest  -- snapshot before any yield so a mid-read combo change can't mislabel results
    selectedQuestObjectives = quest and getMyObjectives(quest) or {}
    objectivesCachedFor     = quest
end

-- ── Broadcast ────────────────────────────────────────────────────────────────
-- Server-scoped address keeps routing to same-server toons only. The server
-- field is also embedded in every payload so onMessage can filter as a
-- second line of defense if routing ever misbehaves.
local function serverAddr() return { server = myServer, mailbox = 'quest_sync' } end

local function broadcastPing()
    if myName == '' then return end
    if mailbox then mailbox:send(serverAddr(), { name = myName, ping = true, session = mySessionId, server = myServer }) end
    -- ensure self appears in peer list even if titles aren't loaded yet
    if not peers[myName] then
        peers[myName] = { titles = {}, statuses = {}, updated = now() }
    else
        peers[myName].updated = now()
    end
end

local function broadcastTasks()
    if myName == '' then return end
    taskWindowCache = {}  -- invalidate before re-reading so completed objectives are not served stale
    local titles = collectMyTitles()
    local statuses = collectMyStatuses(titles)
    if mailbox then mailbox:send(serverAddr(), { name = myName, titles = titles, statuses = statuses, server = myServer }) end
    peers[myName] = { titles = titles, statuses = statuses, updated = now() }
end

local function onTaskUpdate()
    needsBroadcastTitles = true
end

-- Send our current task list directly back to one peer (point-to-point, no group re-broadcast).
local function replyTasks(message)
    if myName == '' then return end
    local titles   = peers[myName] and peers[myName].titles   or {}
    local statuses = peers[myName] and peers[myName].statuses or {}
    message:send({ name = myName, titles = titles, statuses = statuses })
end

-- ── Actors mailbox ───────────────────────────────────────────────────────────
local function onMessage(message)
    local ok, err = pcall(function()
        local data = message.content
        if not data then return end
        if data.server and data.server ~= myServer then return end
        -- Ignore messages from ourselves (Actors delivers broadcasts back to the sender
        -- even with a server-scoped address). Use message.sender rather than the payload
        -- name so the check doesn't rely on the sender truthfully embedding their own name.
        if message.sender and message.sender.character == myName then return end
        if data.name and data.ping then
            -- Heartbeat ping sent every main-loop tick (~1 s).
            -- data.session is set to the peer's startup timestamp; it changes on every restart.
            -- Reply (and clear reported) when: peer is brand-new, session changed (restart
            -- detected regardless of timing), or last heartbeat was stale (> STALE_SECS).
            -- Do NOT reply to every steady-state heartbeat — that causes O(N²) traffic.
            local p              = peers[data.name]
            local isNew          = not p
            local sessionChanged = not isNew and (p.session ~= data.session)
            local wasStale       = not isNew and not sessionChanged
                                   and (now() - (p.updated or 0)) > STALE_SECS
            if isNew then
                peers[data.name] = { titles = {}, statuses = {}, updated = now(), session = data.session }
                replyTasks(message)
            elseif sessionChanged or wasStale then
                p.updated  = now()
                p.session  = data.session
                p.reported = false
                replyTasks(message)
            else
                -- Known current peer, same session: just refresh heartbeat timestamp.
                p.updated = now()
            end
        elseif data.name and data.titles then
            -- Title-only payload: update the peer's title list
            -- Use peer.reported (not title count) to decide whether to respond:
            -- two peers with empty task lists must not keep triggering each other.
            local firstReport = not (peers[data.name] and peers[data.name].reported)
            if peers[data.name] then
                peers[data.name].titles   = data.titles
                peers[data.name].statuses = data.statuses or {}
                peers[data.name].updated  = now()
                peers[data.name].reported = true
            else
                peers[data.name] = { titles = data.titles, statuses = data.statuses or {}, updated = now(), reported = true }
            end
            -- Respond directly to this peer only the first time they report
            if firstReport then
                replyTasks(message)
            end
        end
    end)
    if not ok then
        print(('[quest_sync] onMessage error: %s'):format(tostring(err)))
    end
end

-- ── Utilities ────────────────────────────────────────────────────────────────
-- Returns the index of quest in a peer's titles array, or nil if not found.
local function findTitleIndex(titles, quest)
    if not titles then return nil end
    for i, title in ipairs(titles) do
        if title == quest then return i end
    end
    return nil
end

-- Returns true only if the peer exists and has at least one title entry.
local function hasTasks(p)
    return p and p.titles and #p.titles > 0
end

-- Returns a sorted list of quest titles shared between the local toon and at least one other peer.
-- Pass myTitles in from the caller to avoid a redundant collectMyTitles() call per tick.
local function getCommonQuests(myTitles)
    if #myTitles == 0 then return {} end

    local mySet = {}
    for _, title in ipairs(myTitles) do mySet[title] = true end

    local inOtherPeer = {}
    for name, p in pairs(peers) do
        if name ~= myName and hasTasks(p) then
            for _, title in ipairs(p.titles) do
                if mySet[title] then inOtherPeer[title] = true end
            end
        end
    end

    local result = {}
    for _, title in ipairs(myTitles) do
        if inOtherPeer[title] then table.insert(result, title) end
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
            needsBroadcastTitles = true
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

                -- Sort toon names: self first, then alphabetical (exclude peers with no titles)
                local names = {}
                for name, p in pairs(peers) do
                    if hasTasks(p) then table.insert(names, name) end
                end
                table.sort(names, function(a, b)
                    if a == myName then return true end
                    if b == myName then return false end
                    return a < b
                end)

                -- Columns: Objective | toon1 | toon2 | ...
                local colCount = 1 + #names
                if ImGui.BeginTable('##quest_obj_table', colCount, ImGuiTableFlags.Borders) then
                    ImGui.TableSetupColumn('Objective', ImGuiTableColumnFlags.WidthStretch)
                    for _, name in ipairs(names) do
                        ImGui.TableSetupColumn(name, ImGuiTableColumnFlags.WidthFixed, 90)
                    end
                    ImGui.TableHeadersRow()

                    if #myObjectives == 0 then
                        ImGui.TableNextRow()
                        ImGui.TableNextColumn()
                        ImGui.TextDisabled('(no objectives found)')
                    else
                        for objIdx, obj in ipairs(myObjectives) do
                            ImGui.TableNextRow()
                            ImGui.TableNextColumn()
                            ImGui.TextWrapped(obj.instruction)

                            for _, name in ipairs(names) do
                                ImGui.TableNextColumn()
                                local p     = peers[name]
                                local stale = p and (cachedNow - (p.updated or 0)) > STALE_SECS

                                if stale then
                                    ImGui.TextColored(0.5, 0.5, 0.5, 1, '(?)')
                                elseif name == myName then
                                    local displayText = obj.status ~= '' and obj.status or '-'
                                    ImGui.TextColored(1, 0.85, 0.3, 1, displayText)
                                else
                                    local qi = findTitleIndex(p and p.titles, selectedQuest)
                                    if qi then
                                        local pstat = p.statuses and p.statuses[qi] and p.statuses[qi][objIdx]
                                        local display = (pstat and pstat ~= '') and pstat or '?'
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

        -- Peer list footer
        ImGui.TextDisabled('Toons:')
        local footerNames = {}
        for name in pairs(peers) do table.insert(footerNames, name) end
        table.sort(footerNames, function(a, b)
            if a == myName then return true end
            if b == myName then return false end
            return a < b
        end)
        for _, name in ipairs(footerNames) do
            local p     = peers[name]
            local stale = p and (cachedNow - (p.updated or 0)) > STALE_SECS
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
        needsBroadcastTitles = true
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
    print('\ar[quest_sync]\ax Could not read character name after 10 seconds. Is a character logged in? Exiting.')
    mq.imgui.destroy('QuestSync')
    mailbox:unregister()
    mq.exit()
end
-- Re-resolve server now that TLOs are ready; the module-level capture may have been empty on fast load
myServer = mq.TLO.EverQuest.Server() or ''

broadcastPing()
mq.delay(500)
broadcastTasks()
lastKnownTitles   = peers[myName] and peers[myName].titles or {}
lastFullBroadcast = now()

local lastCachedQuest = nil
while running do
    mq.delay(1000)
    mq.doevents()
    cachedNow = now()
    local didBroadcast = false

    if needsBroadcastTitles then
        needsBroadcastTitles = false
        broadcastTasks()
        lastKnownTitles   = peers[myName] and peers[myName].titles or {}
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

    -- Remove peers that have gone completely silent (disconnected/logged out)
    -- Collect first, delete after — modifying during pairs() is undefined in Lua 5.1
    local toRemove = {}
    for name, p in pairs(peers) do
        if name ~= myName and (now() - (p.updated or 0)) > PURGE_SECS then
            toRemove[#toRemove + 1] = name
        end
    end
    for _, name in ipairs(toRemove) do peers[name] = nil end

    broadcastPing()

    -- Compute titles once per tick; reuse for change detection and common-quest intersection.
    local newTitles = collectMyTitles()

    -- Refresh common quest list every tick (cheap set intersection, avoids per-frame TLO reads)
    cachedCommonQuests = getCommonQuests(newTitles)

    -- Change detection: read titles cheaply (list read only, no window selection changes).
    -- Only do a full broadcast (which clicks through Task Window selections to read objectives)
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
        lastKnownTitles   = peers[myName] and peers[myName].titles or {}
        refreshObjectiveCache()
        lastCachedQuest = objectivesCachedFor
    end
end

mq.imgui.destroy('QuestSync')
mq.unevent('taskUpdate')
mailbox:unregister()
