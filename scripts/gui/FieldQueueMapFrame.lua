-- FieldQueueMapFrame.lua
--
-- Map page of the standalone FieldQueue menu: pick a field by clicking the map.
--
-- The InGameMap element does the hard part -- it hands us onClickMap(element, worldX, worldZ) with
-- world coordinates already converted, and onClickHotspot(element, hotspot) when the click landed
-- on a map icon. Both feed the same resolver, so a click anywhere inside a field works and so does
-- clicking its hotspot. Nothing is matched by name.
--
-- The map object itself is BORROWED from the base game (see setInGameMap). Creating a second
-- IngameMap would fight the base game's over hotspot filter state; Courseplay borrows it for the
-- same reason.

FieldQueueMapFrame = {}
local FieldQueueMapFrame_mt = Class(FieldQueueMapFrame, TabbedMenuFrameElement)

FieldQueueMapFrame.NAME = "FieldQueueMapFrame"

-- Sentinel for the course row's "generate" entry. A distinct value rather than nil, because nil is
-- indistinguishable from "nothing chosen" and that is what made regeneration impossible: the job
-- fell back to whatever was already stored at the vehicle's width.
FieldQueueMapFrame.GENERATE = "__generate__"
-- Likewise for "the course the vehicle is holding right now". Turned into a real library entry
-- when the field is added (see onClickAddField), so it never reaches a job.
FieldQueueMapFrame.FROM_VEHICLE = "__vehicle__"

-- Two course widths are one course when the library files them under one key (a tenth of a metre).
-- Compared with a tolerance, not ==: a width that crossed the network is a 32-bit float, and
-- 13.699999809 must still find the 13.7 m course.
function FieldQueueMapFrame.sameWidth(a, b)
    return type(a) == "number" and type(b) == "number" and math.abs(a - b) < 0.05
end

-- The queue being BUILT, per vehicle. Sitting in a different tractor shows that tractor's draft
-- (empty if it has none) and switching back shows the first one again, exactly as the running
-- queues are per vehicle. Only SAVED queues are global. Weak keys, so a sold vehicle's draft is
-- collected with it rather than pinned for the session.
FieldQueueMapFrame.draftByVehicle = setmetatable({}, { __mode = "k" })

-- Vehicles whose draft has been filled from their queue once this session (bindDraft). Once only:
-- filled again whenever the draft was empty, a queue the player had just emptied came back the
-- next time the menu opened (2026-12-05, right after a restart, with the restored queue).
FieldQueueMapFrame.draftSeeded = setmetatable({}, { __mode = "k" })
-- Draft for "no vehicle at all", so planning on foot with nothing selectable still has somewhere
-- to put fields.
FieldQueueMapFrame.draftNoVehicle = {}

-- Vehicles whose Start is waiting on course generation. A second Start for the same vehicle in
-- that time would build and start its queue twice.
FieldQueueMapFrame.generatingFor = setmetatable({}, { __mode = "k" })

-- Last destination chosen per job mode, for the session. An unload point is a silo you use every
-- time, so remembering it makes the common case need no choice at all. Held on the class, not the
-- instance, so it survives the frame being rebuilt.
FieldQueueMapFrame.lastSecondByMode = {}

-- The job modes FieldQueue runs, and what each one needs beyond a field and a course.
--
-- adMode is AutoDrive's mode number and is what the queue runner switches on, so these values are
-- not ours to renumber. `second` names the role of the job's second AutoDrive marker, which is why
-- one relabelling row can serve every mode instead of each mode owning a panel: the second marker
-- is a fillup point for fertilising and a dump point for an unloader, but it is the same field on
-- the job either way.
-- Declared here because it is used from the very first methods below; a Lua local is only in scope
-- from its definition onward.
local function i18n(key, fallback)
    return (key ~= nil and g_i18n:hasText(key)) and g_i18n:getText(key) or fallback
end

-- "  [V]": the key bound to an action, for the row titles. Asks the game's input display, which
-- knows a rebound key; the default letter if it cannot say.
local function keyHint(actionName, fallback)
    local key = nil
    if g_inputDisplayManager ~= nil and g_inputDisplayManager.getKeyboardInputActionKey ~= nil then
        local ok, k = pcall(function() return g_inputDisplayManager:getKeyboardInputActionKey(actionName) end)
        if ok and type(k) == "string" and k ~= "" then key = k end
    end
    return string.format("  [%s]", key or fallback)
end

FieldQueueMapFrame.MODES = {
    { adMode = 1, key = "fq_modeSimple",    fallback = "Fieldwork" },
    { adMode = 2, key = "fq_modeLadewagen", fallback = "Forage wagon",
      second = { key = "fq_mapRoleUnload", fallback = "Unload at" } },
    { adMode = 4, key = "fq_modeDuengen",   fallback = "Fertilize",
      second = { key = "fq_mapRoleFillup", fallback = "Refill at" }, needsFillType = true },
    -- The supplier loads at its source what AutoDrive is told to (PickupAndDeliverMode picks the
    -- pickup point by fill type). Optional: the first entry leaves AutoDrive's own setting, which is
    -- what every supplier queue did before the row existed.
    { adMode = 3, key = "fq_modeSupplier",  fallback = "Supplier",
      second = { key = "fq_mapRoleSource", fallback = "Load at" }, noCourse = true,
      needsFillType = true, fillOptional = true },
}

-- The fill type a job takes from the rows: only a mode that shows the fill row has one. The row's
-- last choice outlives a mode change, so without this a supplier set up after a fertilize job
-- silently carried the fertilizer into AutoDrive.
function FieldQueueMapFrame.fillFor(mode, chosenFill)
    if mode == nil or not mode.needsFillType then return nil end
    return chosenFill
end

-- A field as the page names it, with the fields merged with it: "12+13" (FieldQueueCourses,
-- "Merged fields").
function FieldQueueMapFrame.fieldName(key, vehicle)
    local f = key ~= nil and FieldQueueFields:getField(key, vehicle) or nil
    local name = f ~= nil and tostring(f.name) or tostring(key)
    for _, p in ipairs(FieldQueueCourses:partnersOf(key)) do
        local pf = FieldQueueFields:getField(p, vehicle)
        name = name .. "+" .. (pf ~= nil and tostring(pf.name) or tostring(p))
    end
    return name
end

-- Jobs on a field merged with one an earlier job of the same mode works: that job's course works
-- this field too, so it would only do the same ground again. Returns the jobs to keep and the
-- dropped ones as { job = , with = <the earlier job's field key> }.
function FieldQueueMapFrame.dropMergedDuplicates(jobs)
    local kept, dropped = {}, {}
    for _, job in ipairs(jobs or {}) do
        local with = nil
        for _, k in ipairs(kept) do
            if (k.adMode or 1) == (job.adMode or 1) and FieldQueueCourses:sameGroup(k.fieldKey, job.fieldKey) then
                with = k.fieldKey
                break
            end
        end
        if with ~= nil then
            table.insert(dropped, { job = job, with = with })
        else
            table.insert(kept, job)
        end
    end
    return kept, dropped
end

-- Drop them from a start, from the vehicle's draft as well (the copy made at the press names its
-- draft entry in _orig), and say so: in the status line and, because the menu closes on start, as
-- a notification.
function FieldQueueMapFrame:dropMergedJobs(vehicle, jobs)
    local kept, dropped = FieldQueueMapFrame.dropMergedDuplicates(jobs)
    if #dropped == 0 then return kept end
    local draft = vehicle ~= nil and FieldQueueMapFrame.draftByVehicle[vehicle] or nil
    local names = {}
    for _, d in ipairs(dropped) do
        if draft ~= nil and d.job._orig ~= nil then
            for i = #draft, 1, -1 do
                if draft[i] == d.job._orig then table.remove(draft, i) end
            end
        end
        local f = FieldQueueFields:getField(d.job.fieldKey, vehicle)
        local w = FieldQueueFields:getField(d.with, vehicle)
        table.insert(names, string.format(i18n("fq_mapMergedWith", "%s (with %s)"),
            f ~= nil and tostring(f.name) or tostring(d.job.fieldKey), w ~= nil and tostring(w.name) or tostring(d.with)))
    end
    local text = string.format(i18n("fq_mapMergedSkipped", "Skipped, merged with a field already in the queue: %s"),
        table.concat(names, ", "))
    print("[FieldQueue] " .. text)
    self:setStatus(text)
    if g_currentMission ~= nil and g_currentMission.addIngameNotification ~= nil then
        g_currentMission:addIngameNotification(FSBaseMission.INGAME_NOTIFICATION_INFO, "[FieldQueue] " .. text)
    end
    return kept
end

-- Modes no longer offered, kept so a queue that still contains one is labelled rather than blank.
-- Unloaders are set up on their harvester now (its crew); a stand-alone unloader job from an older
-- queue is still labelled here, and still runs.
FieldQueueMapFrame.RETIRED_MODES = {
    { adMode = 5, key = "fq_modeUnloader",  fallback = "Combine unloader",
      second = { key = "fq_mapRoleDump",   fallback = "Dump at" }, noCourse = true },
}

-- A harvester doing fieldwork: its unloader crew is set up on this page.
function FieldQueueMapFrame:showsCrew(vehicle)
    return FieldQueue.CREW_ENABLED and vehicle ~= nil and FieldQueue.isHarvester(vehicle) and (self:currentMode().adMode or 1) == 1
end

-- The harvester's crew as the queue holds it (on a client: as the server last sent it, or as
-- this menu just set it).
function FieldQueueMapFrame.crewOf(harvester)
    local q = (harvester ~= nil and FieldQueue.queues ~= nil) and FieldQueue.queues[harvester] or nil
    local dump = q ~= nil and q.crew ~= nil and q.crew.dumpName or nil
    return FieldQueue:crewVehicles(q), dump
end

-- Who can be an unloader: a drivable vehicle AutoDrive can drive that is not itself a harvester and
-- that the player may use.
function FieldQueueMapFrame.isCrewCandidate(vehicle)
    if vehicle == nil or vehicle.rootNode == nil or vehicle.isDeleted then return false end
    if vehicle.getRootVehicle ~= nil and vehicle:getRootVehicle() ~= vehicle then return false end
    if vehicle.ad == nil or vehicle.ad.stateModule == nil then return false end
    if FieldQueue.isHarvester(vehicle) then return false end
    if g_currentMission.accessHandler ~= nil and not g_currentMission.accessHandler:canPlayerAccess(vehicle) then
        return false
    end
    return true
end

-- The unloader list: the dump first (always shown), then the candidates -- the crew first, then by
-- distance to the harvester. Each named with what it pulls and how far away it is, since several
-- tractors of one model share a name.
function FieldQueueMapFrame:crewRows(harvester)
    local members, dump = FieldQueueMapFrame.crewOf(harvester)
    local rows = { { kind = "dump", always = true,
        name = string.format(i18n("fq_mapCrewDumpRow", "Dump at: %s   (change)"), dump or "-") } }
    local inCrew = {}
    for _, v in ipairs(members) do inCrew[v] = true end
    local hx, hz
    if harvester ~= nil and harvester.rootNode ~= nil then
        local ok, x, _, z = pcall(getWorldTranslation, harvester.rootNode)
        if ok then hx, hz = x, z end
    end
    local cands = {}
    local list = (g_currentMission ~= nil and g_currentMission.vehicleSystem ~= nil
                  and g_currentMission.vehicleSystem.vehicles) or {}
    for _, v in pairs(list) do
        if v ~= harvester and FieldQueueMapFrame.isCrewCandidate(v) then
            local d = nil
            if hx ~= nil then
                local ok, x, _, z = pcall(getWorldTranslation, v.rootNode)
                if ok and x ~= nil then d = math.sqrt((x - hx) ^ 2 + (z - hz) ^ 2) end
            end
            local label = v:getName()
            if v.getAttachedImplements ~= nil then
                for _, impl in ipairs(v:getAttachedImplements()) do
                    if impl.object ~= nil and impl.object.getName ~= nil then
                        label = label .. " + " .. impl.object:getName()
                        break
                    end
                end
            end
            if d ~= nil then
                label = label .. (d >= 1000 and string.format("   %.1f km", d / 1000) or string.format("   %.0f m", d))
            end
            local q = FieldQueue.queues ~= nil and FieldQueue.queues[v] or nil
            if not inCrew[v] and q ~= nil and q.isRunning then
                label = label .. "   (" .. i18n("fq_mapCrewBusy", "busy") .. ")"
            end
            table.insert(cands, { kind = "vehicle", vehicle = v, inCrew = inCrew[v] == true, dist = d or math.huge,
                name = (inCrew[v] and "[x]   " or "[  ]   ") .. label })
        end
    end
    table.sort(cands, function(a, b)
        if a.inCrew ~= b.inCrew then return a.inCrew end
        return a.dist < b.dist
    end)
    for _, c in ipairs(cands) do table.insert(rows, c) end
    return rows
end

function FieldQueueMapFrame:toggleCrewMember(vehicle)
    local harvester = self.fqMenu ~= nil and self.fqMenu:getCurrentVehicle() or nil
    if harvester == nil or vehicle == nil then return end
    local members, dump = FieldQueueMapFrame.crewOf(harvester)
    local list, removed = {}, false
    for _, m in ipairs(members) do
        if m == vehicle then removed = true else table.insert(list, m) end
    end
    if not removed then table.insert(list, vehicle) end
    FieldQueue:setCrew(harvester, dump, list)
    -- Redraw the list in place, keeping the search.
    self.pickerAll = self:crewRows(harvester)
    self:applyPickerFilter(self.pickSearch ~= nil and self.pickSearch:getText() or "")
    self:setStatus(string.format(removed and i18n("fq_mapCrewRemoved", "%s removed")
        or i18n("fq_mapCrewAdded", "%s is now an unloader"), vehicle:getName()))
end

-- `noCourse`: AutoDrive alone drives it (the combine unloader, the supplier), so no Courseplay
-- course is generated or needed, and its vehicle needs no Courseplay work width.
function FieldQueueMapFrame.modeOf(adMode)
    for _, list in ipairs({ FieldQueueMapFrame.MODES, FieldQueueMapFrame.RETIRED_MODES }) do
        for _, m in ipairs(list) do
            if m.adMode == (adMode or 1) then return m end
        end
    end
    return {}
end

function FieldQueueMapFrame.new(target, customMt)
    local self = TabbedMenuFrameElement.new(target, customMt or FieldQueueMapFrame_mt)
    self.name          = FieldQueueMapFrame.NAME
    self.selectedField = nil
    return self
end

function FieldQueueMapFrame.setupGui()
    local frame = FieldQueueMapFrame.new()
    g_gui:loadGui(Utils.getFilename("gui/pages/FieldQueueMapFrame.xml", FieldQueue.MOD_DIR),
        FieldQueueMapFrame.NAME, frame, true)
end

-- Called by the menu once the base game's own in-game map exists. We do not own this object and
-- must not delete or reconfigure it.
function FieldQueueMapFrame:setInGameMap(ingameMap)
    self.ingameMapBase = ingameMap
    if self.ingameMap ~= nil and ingameMap ~= nil then
        self.ingameMap:setIngameMap(ingameMap)
    end
end

function FieldQueueMapFrame:initialize(menu)
    self.fqMenu = menu
    -- Backing arrays for the two SmoothLists. Rows are plain strings; the lists exist so the panel
    -- grows with the data instead of being capped at however many Text elements the XML happens to
    -- declare -- a big field really can have four or five entrances.
    self.queueRows = {}

    -- self.queue is always the CURRENT vehicle's draft (see bindDraft); it starts on the
    -- no-vehicle bucket until a vehicle is known.
    self.queue      = FieldQueueMapFrame.draftNoVehicle
    self.queueIndex = 1
    self:setupMenuButtons()
end

-- Point self.queue at the draft belonging to `vehicle`, creating it if needed. Called whenever the
-- vehicle this page acts for changes, so the panel always shows the queue for the tractor you are
-- actually in.
function FieldQueueMapFrame:bindDraft(vehicle)
    local draft
    if vehicle == nil then
        draft = FieldQueueMapFrame.draftNoVehicle
    else
        draft = FieldQueueMapFrame.draftByVehicle[vehicle]
        if draft == nil then
            draft = {}
            FieldQueueMapFrame.draftByVehicle[vehicle] = draft
        end
        -- A vehicle with a queue but an empty draft got that queue from a savegame (or, on a
        -- client, from the server): show it. Until this the page opened empty beside a
        -- "Continue (2/3)" button, with nothing to say what would be continued. Filled in place so
        -- the table the store holds stays the one the page edits.
        if #draft == 0 and not FieldQueueMapFrame.draftSeeded[vehicle] then
            local q = FieldQueue.queues ~= nil and FieldQueue.queues[vehicle] or nil
            if q ~= nil and q.jobs ~= nil and #q.jobs > 0 then
                for _, j in ipairs(FieldQueue.draftFromJobs(q.jobs)) do
                    table.insert(draft, j)
                end
                FieldQueueMapFrame.draftSeeded[vehicle] = true
            end
        end
    end
    -- Whose queue this is. Start checks it against the vehicle it is about to send out.
    self.draftVehicle = vehicle
    -- The return row shows this queue's. An empty draft keeps the last choice, for the next one.
    if #draft > 0 then self.chosenReturn = FieldQueue.returnOf(draft) end
    if draft ~= self.queue then
        self.queue = draft
        self.queueIndex = math.min(math.max(self.queueIndex or 1, 1), math.max(#draft, 1))
        self.editIndex = nil
    end
end

-- "Return at end" belongs to the whole queue: the vehicle drives there once its last field is
-- done, never in between. Kept on the last entry only, so moving, sorting or removing entries
-- never leaves it on one in the middle. Run before the draft is shown, started or saved.
function FieldQueueMapFrame:applyQueueReturn()
    local n = #self.queue
    for i, job in ipairs(self.queue) do
        job.adReturnName = (i == n) and self.chosenReturn or nil
    end
end

-- Called by FieldQueueMenu:setCurrentVehicle, the only place the vehicle changes.
function FieldQueueMapFrame:onVehicleChanged(vehicle, changed)
    if changed then
        -- Work width comes from the vehicle, so a course variant chosen for the old one is void.
        self.chosenCourseWidth = nil
    end
    self:bindDraft(vehicle)
    -- Redraw only while this page is the one showing; otherwise onFrameOpen does it.
    if self.fqMenu ~= nil and self.fqMenu.isShowing ~= nil and self.fqMenu:isShowing()
            and self.fqMenu.currentPage == self then
        self:refreshPanel()
        self:updateMapHotspots()
        self.fqMenu:updateButtonsPanel(self)
    end
end

-- Replace the current vehicle's draft wholesale (loading a saved queue). Goes through the store so
-- the replacement is what the vehicle shows next time too, not just until the page refreshes.
--
-- A saved queue is shared by every vehicle, and the course widths in it are those of the vehicle it
-- was saved from. Loaded onto a machine of another width they meant its courses, not this one's: a
-- maize chopper loading the swather's round drove the swather's 13.7 m courses (2026-11-01). Such
-- a width is dropped, so the job takes this vehicle's default (FieldQueueCourses:defaultFor). A
-- pickup keeps a WIDER one: following the swather's course is exactly what it is for. Returns how
-- many were dropped, the vehicle's width, and how many chosen Courseplay courses no longer exist
-- here (deleted, or a single-player choice loaded in a multiplayer game before any upload).
function FieldQueueMapFrame:setDraft(jobs)
    local vehicle = self.fqMenu ~= nil and self.fqMenu:getCurrentVehicle() or nil
    local width = FieldQueueCourses.getWorkWidth(vehicle)
    local pickup = FieldQueueCourses.picksUpWindrows(vehicle)
    local reset, missing = 0, 0
    for _, job in ipairs(jobs) do
        if job.cpCourse ~= nil then
            local lib = FieldQueueCourses.library or {}
            local e = FieldQueueCourses.cpKey ~= nil and lib[FieldQueueCourses.cpKey(job.cpCourse)] or nil
            if e == nil then
                job.cpCourse, job.courseWidth = nil, nil
                missing = missing + 1
            elseif width ~= nil and not FieldQueueMapFrame.sameWidth(e.workWidth, width)
                    and not (pickup and e.workWidth > width) then
                job.cpCourse, job.courseWidth = nil, nil
                reset = reset + 1
            else
                job.courseWidth = e.workWidth
            end
        elseif width ~= nil and type(job.courseWidth) == "number"
                and not FieldQueueMapFrame.sameWidth(job.courseWidth, width)
                and not (pickup and job.courseWidth > width) then
            job.courseWidth = nil
            reset = reset + 1
        end
    end
    self.editIndex = nil
    self.draftVehicle = vehicle
    if vehicle == nil then
        FieldQueueMapFrame.draftNoVehicle = jobs
    else
        FieldQueueMapFrame.draftByVehicle[vehicle] = jobs
    end
    self.queue = jobs
    self.queueIndex = 1
    self.chosenReturn = FieldQueue.returnOf(jobs)
    self:applyQueueReturn()
    return reset, width, missing
end

--------------------------------------------------------
-- Footer buttons
--------------------------------------------------------

function FieldQueueMapFrame:setupMenuButtons()
    local function txt(key, fallback)
        return g_i18n:hasText(key) and g_i18n:getText(key) or fallback
    end
    -- The back button MUST carry its own callback here. TabbedMenu:getPageButtonInfo replaces
    -- defaultMenuButtonInfo entirely as soon as a page reports custom buttons, so the default
    -- back handler disappears with it. Inside the base game's in-game menu a page can get away
    -- with a bare { inputAction = MENU_BACK } because that menu re-supplies the handler; a
    -- standalone menu has nobody to do that, and Esc silently stops closing the menu.
    self.btnBack = {
        inputAction = InputAction.MENU_BACK,
        text = txt("button_back", "Back"),
        callback = function()
            -- Back closes the picker first, then the menu: an Esc that skipped straight out of the
            -- menu from inside a search list would lose the job being configured.
            if self.pickerOpen then
                self:setPickerVisible(false)
            elseif self.fqMenu ~= nil then
                self.fqMenu:exitMenu()
            end
        end,
    }
    self.btnAdd = {
        inputAction = InputAction.FQ_MAP_ADD,
        text = txt("fq_mapBtnAdd", "Add field"),
        callback = function() self:onClickAddField() end,
    }
    self.btnRemove = {
        inputAction = InputAction.FQ_MAP_REMOVE,
        text = txt("fq_mapBtnRemove", "Remove"),
        callback = function() self:onClickRemoveField() end,
    }
    -- Text is filled in from runAction each time the footer is rebuilt, since it names the job
    -- the press will act on.
    self.btnRun = {
        inputAction = InputAction.FQ_MAP_START,
        text = txt("fq_mapBtnStart", "Start queue"),
        callback = function() self:onClickRun() end,
    }
    self.btnSave = {
        inputAction = InputAction.FQ_MAP_SAVE,
        text = txt("fq_savedBtnSave", "Save queue"),
        callback = function() self:onClickSaveQueue() end,
    }
    self.btnSort = {
        inputAction = InputAction.FQ_MAP_SORT,
        text = txt("fq_mapBtnSort", "Sort by distance"),
        callback = function() self:onClickSortByDistance() end,
    }
end

--------------------------------------------------------
-- Clickable rows and their keys
--------------------------------------------------------

-- Each chosen thing is a row: a click on its value opens the search for it.
function FieldQueueMapFrame:onClickRowTarget()
    if self.selectedField == nil then
        self:setStatus(i18n("fq_mapHintPick", "Click a field on the map to select it."))
        return
    end
    self:openPicker("target")
end

-- The second row is the mode's second destination -- or, for a harvester, its unloaders.
function FieldQueueMapFrame:onClickRowSecond()
    local mode = self:currentMode()
    if mode.second ~= nil then
        self.pickerLabel = i18n(mode.second.key, mode.second.fallback)
        self:openPicker("second")
    elseif self:showsCrew(self.fqMenu ~= nil and self.fqMenu:getCurrentVehicle() or nil) then
        self:openPicker("crew")
    end
end

function FieldQueueMapFrame:onClickRowReturn()
    self:openPicker("return")
end

function FieldQueueMapFrame:onClickRowVehicle()
    self:openPicker("vehicle")
end

function FieldQueueMapFrame:onKeyCrew()
    if self:showsCrew(self.fqMenu ~= nil and self.fqMenu:getCurrentVehicle() or nil) then
        self:openPicker("crew")
    end
end

-- The rows' keys, registered by this page rather than through the footer: a key there only works
-- while its button has a slot, and the slots ran out. Registered on open, removed on close, so
-- they live exactly as long as the page is showing. While a search box is being typed in, the
-- game switches to the text-input context and these are silent -- typing "v" stays typing.
function FieldQueueMapFrame:registerPickKeys()
    self:removePickKeys()
    if g_inputBinding == nil then return end
    local function reg(action, fn)
        if action == nil then return end
        local ok, eventId = g_inputBinding:registerActionEvent(action, self, fn, false, true, false, true)
        if ok and eventId ~= nil then
            if g_inputBinding.setActionEventTextVisibility ~= nil then
                g_inputBinding:setActionEventTextVisibility(eventId, false)
            end
            table.insert(self.pickKeyEvents, eventId)
        end
    end
    reg(InputAction.FQ_MAP_PICK_TARGET,  self.onClickRowTarget)
    reg(InputAction.FQ_MAP_PICK_SECOND,  self.onClickRowSecond)
    reg(InputAction.FQ_MAP_PICK_RETURN,  self.onClickRowReturn)
    reg(InputAction.FQ_MAP_PICK_CREW,    self.onKeyCrew)
    reg(InputAction.FQ_MAP_PICK_VEHICLE, self.onClickRowVehicle)
end

function FieldQueueMapFrame:removePickKeys()
    if g_inputBinding ~= nil then
        for _, eventId in ipairs(self.pickKeyEvents or {}) do
            g_inputBinding:removeActionEvent(eventId)
        end
    end
    self.pickKeyEvents = {}
end

-- Right-click on a field: select it and add it in one go, with the settings in the panel. The map
-- element only reacts to the left button, so a right click reaches this page unused.
function FieldQueueMapFrame:mouseEvent(posX, posY, isDown, isUp, button, eventUsed)
    eventUsed = FieldQueueMapFrame:superClass().mouseEvent(self, posX, posY, isDown, isUp, button, eventUsed)
    if eventUsed or not isUp or button ~= Input.MOUSE_BUTTON_RIGHT or self.pickerOpen then
        return eventUsed
    end
    local map = self.ingameMap
    if map == nil or map.getLocalPosition == nil or map.localToWorldPos == nil then return eventUsed end
    if map.isInputInDeadzones ~= nil and map:isInputInDeadzones(posX, posY) then return eventUsed end
    if map.absPosition == nil or map.absSize == nil
            or not GuiUtils.checkOverlayOverlap(posX, posY, map.absPosition[1], map.absPosition[2],
                map.absSize[1], map.absSize[2]) then
        return eventUsed
    end
    local lx, ly = map:getLocalPosition(posX, posY)
    local wx, wz = map:localToWorldPos(lx, ly)
    local vehicle = self.fqMenu ~= nil and self.fqMenu:getCurrentVehicle() or nil
    local field = wx ~= nil and FieldQueueFields:getFieldAtWorldPosition(wx, wz, vehicle) or nil
    if field == nil then return eventUsed end
    self:selectField(field)
    if not self:isQueueRunning() then
        self:onClickAddField()
    end
    return true
end

-- The vehicle list: picking on the map stays available as its first row; then every vehicle that
-- can run a queue, named with what it pulls, its queue's state and how far it is from you -- the
-- current one first, then the one you sit in, then the nearest.
function FieldQueueMapFrame:vehicleRows()
    local current = self.fqMenu ~= nil and self.fqMenu:getCurrentVehicle() or nil
    local entered = FieldQueue:getEnteredVehicle()
    local px, pz
    if g_localPlayer ~= nil and g_localPlayer.getPosition ~= nil then
        local ok, x, _, z = pcall(function() return g_localPlayer:getPosition() end)
        if ok and x ~= nil then px, pz = x, z end
    end
    local kindKey = { running = "fq_fleetRunning", paused = "fq_fleetPaused", error = "fq_fleetError",
                      finished = "fq_fleetFinished", ready = "fq_fleetReady" }
    local rows = { { kind = "mappick", always = true,
        name = i18n("fq_mapVehicleOnMap", "Click it on the map instead") } }
    local cands = {}
    for _, v in ipairs(self:selectableVehicles()) do
        local label = v:getName()
        if v.getAttachedImplements ~= nil then
            for _, impl in ipairs(v:getAttachedImplements()) do
                if impl.object ~= nil and impl.object.getName ~= nil then
                    label = label .. " + " .. impl.object:getName()
                    break
                end
            end
        end
        local q = FieldQueue.queues ~= nil and FieldQueue.queues[v] or nil
        local kind = FieldQueue:describeQueue(v, q)
        if kindKey[kind] ~= nil then label = label .. "   (" .. i18n(kindKey[kind], kind) .. ")" end
        local d = nil
        if px ~= nil and v.rootNode ~= nil then
            local ok, x, _, z = pcall(getWorldTranslation, v.rootNode)
            if ok and x ~= nil then d = math.sqrt((x - px) ^ 2 + (z - pz) ^ 2) end
        end
        if d ~= nil then
            label = label .. (d >= 1000 and string.format("   %.1f km", d / 1000) or string.format("   %.0f m", d))
        end
        table.insert(cands, { kind = "vehicle", vehicle = v, dist = d or math.huge,
            rank = (v == current and 0) or (v == entered and 1) or 2,
            name = (v == current and ">  " or "") .. label })
    end
    table.sort(cands, function(a, b)
        if a.rank ~= b.rank then return a.rank < b.rank end
        return a.dist < b.dist
    end)
    for _, c in ipairs(cands) do table.insert(rows, c) end
    return rows
end

--------------------------------------------------------
-- Choosing the working vehicle
--------------------------------------------------------

-- Every vehicle this queue could run on: Courseplay-capable, and belonging to a farm the player
-- may control. A vehicle without CP cannot do fieldwork, so offering it would only fail later.
function FieldQueueMapFrame:selectableVehicles()
    local out = {}
    local list = (g_currentMission ~= nil and g_currentMission.vehicleSystem ~= nil
                  and g_currentMission.vehicleSystem.vehicles) or {}
    for _, v in pairs(list) do
        if v ~= nil and v.cpDetectFieldBoundary ~= nil then
            local ok = true
            if g_currentMission.accessHandler ~= nil then
                ok = g_currentMission.accessHandler:canPlayerAccess(v) == true
            end
            if ok then table.insert(out, v) end
        end
    end
    return out
end

-- Arm vehicle picking. The next map click takes the nearest suitable vehicle, which is how you
-- tell two identically named tractors apart: by where they are, not by reading a list.
function FieldQueueMapFrame:onClickPickVehicle()
    self.pickingVehicle = true
    self:setStatus(i18n("fq_mapPickVehicleHint", "Click the map on the vehicle to use"))
    if self.fqMenu ~= nil then self.fqMenu:updateButtonsPanel(self) end
end

function FieldQueueMapFrame:isSelectableVehicle(vehicle)
    if vehicle == nil then return false end
    for _, v in ipairs(self:selectableVehicles()) do
        if v == vehicle then return true end
    end
    return false
end

function FieldQueueMapFrame:choosePickedVehicle(vehicle, note)
    if self.fqMenu ~= nil then self.fqMenu:setCurrentVehicle(vehicle) end   -- rebinds the queue
    self:setStatus(note ~= nil and string.format("%s  %s", vehicle:getName(), note) or vehicle:getName())
    self:refreshPanel()
    if self.fqMenu ~= nil then self.fqMenu:updateButtonsPanel(self) end
end

-- A click on the map while picking. Takes the vehicle nearest to the cursor -- but that is only
-- the fallback for a click BESIDE an icon: a click ON a vehicle's icon also reaches
-- onClickHotspot, right after this one, and that names the vehicle exactly and overrides this.
-- (Nearest-to-the-cursor alone picked the neighbour whenever tractors stood close together: at
-- normal zoom an icon covers tens of metres of ground.)
function FieldQueueMapFrame:applyVehiclePick(worldX, worldZ)
    if not self.pickingVehicle then return false end
    self.pickingVehicle = false
    self.pickClickTime = g_time   -- lets onClickHotspot recognise the same click

    local best, bestD, secondD = nil, 250, math.huge
    for _, v in ipairs(self:selectableVehicles()) do
        local ok, x, _, z = pcall(function()
            return getWorldTranslation(v.rootNode)
        end)
        if ok and x ~= nil then
            local dx, dz = x - worldX, z - worldZ
            local d = math.sqrt(dx * dx + dz * dz)
            if d < bestD then
                secondD = bestD
                best, bestD = v, d
            elseif d < secondD then
                secondD = d
            end
        end
    end

    if best == nil then
        self:setStatus(i18n("fq_mapPickVehicleNone", "No usable vehicle near there"))
        if self.fqMenu ~= nil then self.fqMenu:updateButtonsPanel(self) end
        return true
    end
    -- Another vehicle about as close: say so, the box on the map shows which one it was.
    local note = string.format("(%.0f m)", bestD)
    if secondD < math.max(bestD * 1.5, bestD + 15) then
        note = note .. "  " .. i18n("fq_mapPickAmbiguous", "- several vehicles there, click the icon itself")
    end
    self:choosePickedVehicle(best, note)
    return true
end

-- Whether the vehicle this page is acting for is currently running a queue. Drives whether the
-- footer offers Start or Stop, so the menu can stop a job it started on a vehicle the player is
-- not sitting in -- which was previously only possible from the console.
--------------------------------------------------------
-- What the run button does right now
--------------------------------------------------------

-- One button, four situations, and the label always says which. Separate Start / Continue / Adopt
-- buttons would mean three controls of which two are wrong at any moment; a single one that reads
-- the state cannot be pressed by mistake, provided it names the job it will act on.
--
--   stop     a queue is running on this vehicle
--   continue it was stopped or the savegame was reloaded partway through
--   adopt    Courseplay is already working, started by hand, and the queue can take it over
--   start    the ordinary case
function FieldQueueMapFrame:runAction()
    local vehicle = self.fqMenu ~= nil and self.fqMenu:getCurrentVehicle() or nil
    if vehicle == nil then return nil end
    local q = FieldQueue.queues ~= nil and FieldQueue.queues[vehicle] or nil

    if q ~= nil and q.isRunning then
        return { kind = "stop", label = i18n("fq_mapBtnStop", "Stop queue") }
    end

    local hasLive = q ~= nil and q.jobs ~= nil and #q.jobs > 0
    -- The highlighted row stands for a job of the live queue only while the draft still IS the
    -- live queue (same length, unchanged). Then the row is a choice of which job to continue from.
    local mirrors = hasLive and #q.jobs == #self.queue and not FieldQueue.draftDiffers(self.queue, q.jobs)
    local row = self.queueIndex or 1
    local rowValid = mirrors and row >= 1 and row <= #q.jobs

    -- Courseplay already working and a queue standing ready to take it over. This is the old
    -- FQ_CONTINUE keybind's job, surfaced where it can be seen.
    if hasLive and vehicle.getIsCpFieldWorkActive ~= nil and vehicle:getIsCpFieldWorkActive() then
        local index = rowValid and row or (q.currentJobIndex or 1)
        return {
            kind = "adopt",
            index = index,
            label = string.format(i18n("fq_mapBtnAdopt", "Adopt current job (%d/%d)"), index, #q.jobs),
        }
    end

    if hasLive and q.resumable then
        local current = q.currentJobIndex or 1
        -- The draft was edited since the queue paused: continue with the new list, keeping the
        -- place if the jobs up to the current one survived the edit (the server decides that too,
        -- with the same rule; this only chooses the label).
        if #self.queue > 0 and FieldQueue.draftDiffers(self.queue, q.jobs) then
            local prefix = FieldQueue.draftUnchangedPrefix(self.queue, q.jobs)
            if current <= prefix then
                return { kind = "continueChanged",
                    label = string.format(i18n("fq_mapBtnContinueChanged", "Continue with changes (%d/%d)"),
                        current, #self.queue) }
            end
            return { kind = "continueChanged",
                label = string.format(i18n("fq_mapBtnRestartChanged", "Restart with changes (%d jobs)"),
                    #self.queue) }
        end
        if rowValid and row ~= current then
            return { kind = "continueFrom", index = row,
                label = string.format(i18n("fq_mapBtnContinueFrom", "Continue from job %d"), row) }
        end
        return {
            kind = "continue",
            label = string.format(i18n("fq_mapBtnContinue", "Continue (%d/%d)"), current, #q.jobs),
        }
    end

    if #self.queue > 0 then
        return { kind = "start", label = i18n("fq_mapBtnStart", "Start queue") }
    end
    return nil
end

function FieldQueueMapFrame:onClickRun()
    local action = self:runAction()
    if action == nil then return end
    local vehicle = self.fqMenu ~= nil and self.fqMenu:getCurrentVehicle() or nil

    if action.kind == "stop" then
        self:onClickStopQueue()
    elseif action.kind == "adopt" then
        FieldQueue:continueFromJob(vehicle, action.index)
        self:setStatus(action.label)
        if self.fqMenu ~= nil then self.fqMenu:exitMenu() end
    elseif action.kind == "continue" or action.kind == "continueFrom" then
        -- startQueue honours `resumable` itself and picks up at currentJobIndex -- or at the
        -- chosen job. Going through startQueueFromJobs instead would replace the job list and
        -- reset that progress, which is exactly what must not happen here.
        FieldQueue:startQueue(vehicle, action.index)
        if self.fqMenu ~= nil then self.fqMenu:exitMenu() end
    elseif action.kind == "continueChanged" then
        self:onClickStartQueue(true)
    else
        self:onClickStartQueue()
    end
end

function FieldQueueMapFrame:isQueueRunning()
    local vehicle = self.fqMenu ~= nil and self.fqMenu:getCurrentVehicle() or nil
    if vehicle == nil then return false end
    local queue = FieldQueue.queues ~= nil and FieldQueue.queues[vehicle] or nil
    return queue ~= nil and queue.isRunning == true
end

function FieldQueueMapFrame:onClickStopQueue()
    local vehicle = self.fqMenu ~= nil and self.fqMenu:getCurrentVehicle() or nil
    if vehicle == nil then return end
    FieldQueue:stopQueue(vehicle)
    self:setStatus("Queue stopped")
    self:refreshPanel()
    if self.fqMenu ~= nil then self.fqMenu:updateButtonsPanel(self) end
end

function FieldQueueMapFrame:getHasCustomMenuButtons()
    return self.btnBack ~= nil
end

function FieldQueueMapFrame:getMenuButtonInfo()
    if self.btnBack == nil then return nil end
    local buttons = { self.btnBack }
    -- Verbs only. Everything that is CHOSEN -- destinations, return, unloaders, the vehicle -- is a
    -- row in the panel: click it, or press its key (registerPickKeys). So this footer never runs
    -- out of its 8 slots, which is what kept dropping buttons before.
    local run = self:runAction()
    if run ~= nil then
        self.btnRun.text = run.label
        if run.kind == "stop" then
            -- Nothing here changes a running queue; another vehicle is a click on its row.
            table.insert(buttons, self.btnRun)
            if #self.queue > 0 then table.insert(buttons, self.btnSave) end
            return buttons
        end
    end
    -- While a search list is open only its own Back applies.
    if self.pickerOpen then
        return { self.btnBack }
    end
    if run ~= nil then table.insert(buttons, self.btnRun) end
    -- Not while a queued entry is open for editing (editQueueEntry): its field is selected only to
    -- show that entry, and Add would queue it a second time.
    if self.selectedField ~= nil and self.editIndex == nil then table.insert(buttons, self.btnAdd) end
    if #self.queue > 0 then
        table.insert(buttons, self.btnSave)
        table.insert(buttons, self.btnRemove)
    end
    if #self.queue >= 3 and self.selectedField == nil then
        table.insert(buttons, self.btnSort)
    end
    return buttons
end

--------------------------------------------------------
-- List data source
--------------------------------------------------------

function FieldQueueMapFrame:getNumberOfItemsInSection(list, section)
    if list == self.queueList then return #self.queueRows end
    if list == self.pickList then return #(self.pickerRows or {}) end
    return 0
end

function FieldQueueMapFrame:populateCellForItemInSection(list, section, index, cell)
    local text = (list == self.pickList) and (self.pickerRows or {})[index]
        or self.queueRows[index]
    if text ~= nil and cell.attributes ~= nil and cell.attributes.listItemText ~= nil then
        cell.attributes.listItemText:setText(text)
    end
end

--------------------------------------------------------
-- Lifecycle
--------------------------------------------------------

function FieldQueueMapFrame:onFrameOpen()
    FieldQueueMapFrame:superClass().onFrameOpen(self)

    -- The map element needs all of this before it will accept a click. Without setTerrainSize it
    -- cannot convert a screen position into world coordinates at all, so onClickMap never fires --
    -- which is exactly how this page first behaved: a map that drew correctly and ignored every
    -- click. setDisabled/registerActionEvents are what actually arm the cursor.
    if self.ingameMap == nil then
        -- Loud, because everything below is guarded and would otherwise skip in silence, leaving a
        -- page that looks fine and cannot be clicked.
        print("[FieldQueue] ERROR: the map element is missing from the page " ..
            "(FieldQueueMapFrame.xml id=\"ingameMap\" did not bind). Field picking is unavailable.")
    end
    if self.ingameMap ~= nil then
        if g_currentMission ~= nil and g_currentMission.terrainSize ~= nil then
            self.ingameMap:setTerrainSize(g_currentMission.terrainSize)
        end
        self.ingameMap:onOpen()
        self.ingameMap:setDisabled(false)
        self.ingameMap:registerActionEvents()

        -- Keep the cursor out from under the info panel, otherwise a click meant for the panel
        -- also lands on whatever field happens to be behind it.
        self.ingameMap:clearCursorDeadzones()
        if self.infoPanel ~= nil then
            self.ingameMap:addCursorDeadzone(
                self.infoPanel.absPosition[1], self.infoPanel.absPosition[2],
                self.infoPanel.absSize[1], self.infoPanel.absSize[2])
        end
    end
    if self.ingameMapBase ~= nil then
        self.ingameMapBase:restoreDefaultFilter()
    end

    -- The vehicle is the menu's (decided on opening, changed only by a pick): this page never
    -- second-guesses it. It used to switch back to the driven tractor every time the page opened,
    -- including on a tab change and after loading a saved queue, so a vehicle picked on the map
    -- was silently swapped for the one being sat in.
    self:bindDraft(self.fqMenu ~= nil and self.fqMenu:getCurrentVehicle() or nil)

    -- Rebuild from live data every time the page opens: AD markers can be created, custom fields
    -- drawn and courses generated while the menu is closed, and a stale catalogue would silently
    -- present yesterday's world.
    FieldQueueFields:invalidate()

    local vehicle = self.fqMenu ~= nil and self.fqMenu:getCurrentVehicle() or nil
    FieldQueueFields:getFields(vehicle)
    FieldQueueFields:resolveMarkers(vehicle)
    -- Single player: courses saved in Courseplay since the last look are offered now, and ours
    -- are in Courseplay's "FieldQueue" folder. After the catalogue, which places them on fields.
    if FieldQueueCpSync ~= nil then FieldQueueCpSync:syncSingleplayer(vehicle) end

    self:registerPickKeys()

    -- Bind the lists once the elements exist. reloadData in refreshPanel does the rest.
    if self.queueList ~= nil then self.queueList:setDataSource(self) end

    self:setStaticLabels()
    self:refreshPanel()
end

-- Reordering is on keys rather than footer buttons: the footer is already carrying Back, Add,
-- Remove and Start, and up/down is a per-row nudge you repeat, which suits a key better than a
-- button you have to aim at.
--
-- The result MUST be passed on and returned. Gui:keyEvent hands a key that no element reports as
-- used to the screen a SECOND time; this override used to drop both, so every key reached the
-- destination search twice and "F-40" was typed as "FF--4400" -- a search that never matched.
function FieldQueueMapFrame:keyEvent(unicode, sym, modifier, isDown, eventUsed)
    if isDown and not eventUsed and not self.pickerOpen and #self.queue > 1 then
        if sym == Input.KEY_pageup then
            self:moveQueueEntry(-1)
            return true
        elseif sym == Input.KEY_pagedown then
            self:moveQueueEntry(1)
            return true
        end
    end
    return FieldQueueMapFrame:superClass().keyEvent(self, unicode, sym, modifier, isDown, eventUsed)
end

function FieldQueueMapFrame:onFrameClose()
    -- Mirror of onFrameOpen. The action events in particular must go: leaving them registered
    -- would keep the map's cursor bindings live outside this menu.
    if self.ingameMap ~= nil then
        self.ingameMap:removeActionEvents()
        self.ingameMap:setDisabled(true)
        self.ingameMap:clearCursorDeadzones()
        self.ingameMap:onClose()
    end
    if self.ingameMapBase ~= nil then
        self.ingameMapBase:restoreDefaultFilter()
    end
    -- Our pins belong to this page; leaving them on the map would show them on every other menu.
    self:clearMapHotspots()
    self:removePickKeys()
    self:setPickerVisible(false)
    FieldQueueMapFrame:superClass().onFrameClose(self)
end

function FieldQueueMapFrame:setStaticLabels()
    local function setText(el, key, fallback)
        if el == nil then return end
        local txt = g_i18n:hasText(key) and g_i18n:getText(key) or fallback
        el:setText(txt)
    end
    setText(self.panelTitle,  "fq_mapTitle",       "Field Queue")
    setText(self.lblField,    "fq_mapLblField",    "Field")
    setText(self.lblQueue,    "fq_mapLblQueue",    "Queue")
    setText(self.lblVehicle,  "fq_mapLblVehicle",  "Working vehicle")
    if self.lblVehicle ~= nil then
        self.lblVehicle:setText(i18n("fq_mapLblVehicle", "Working vehicle") .. keyHint("FQ_MAP_PICK_VEHICLE", "N"))
    end
end

--------------------------------------------------------
-- Map interaction
--------------------------------------------------------

function FieldQueueMapFrame:onClickMap(element, worldX, worldZ)
    -- While arming a vehicle the click means "that one", not "select this field".
    if self:applyVehiclePick(worldX, worldZ) then return true end

    local vehicle = self.fqMenu ~= nil and self.fqMenu:getCurrentVehicle() or nil
    local field = FieldQueueFields:getFieldAtWorldPosition(worldX, worldZ, vehicle)
    FieldQueue.vlog(string.format("[FieldQueue] map click: x=%.1f z=%.1f -> %s",
        worldX or -1, worldZ or -1, field ~= nil and field.key or "no field here"))
    -- A click on bare ground is a deliberate deselect, so this one may pass nil.
    self:selectField(field)
    return true
end

-- A hotspot click gives us the icon rather than the point, so resolve through its world position.
--
-- IMPORTANT: the GUI fires onClickMap AND onClickHotspot for the same click. Whichever runs last
-- wins, and this one does -- so if it selected unconditionally, clicking a field whose icon happens
-- to be a vehicle or a farm marker would resolve to no field and wipe the selection onClickMap had
-- just made correctly. It therefore only ever UPGRADES the selection and never clears it; empty
-- ground is onClickMap's business.
function FieldQueueMapFrame:onClickHotspot(element, hotspot)
    if hotspot == nil then return false end
    -- Picking a vehicle: its icon names it exactly. IngameMapElement raises the map click BEFORE
    -- the hotspot click, so applyVehiclePick has already guessed for this very click (same g_time);
    -- the icon overrides that guess. Either way this click is spent on the pick, not on a field.
    if self.pickingVehicle or self.pickClickTime == g_time then
        local v = hotspot.getVehicle ~= nil and hotspot:getVehicle() or nil
        if v ~= nil and v.getRootVehicle ~= nil then v = v:getRootVehicle() end
        if v ~= nil and self:isSelectableVehicle(v) then
            self.pickingVehicle = false
            self.pickClickTime = g_time
            self:choosePickedVehicle(v, nil)
            return true
        end
        if self.pickClickTime == g_time then return true end
    end
    if hotspot.worldX == nil or hotspot.worldZ == nil then return false end
    if self:applyVehiclePick(hotspot.worldX, hotspot.worldZ) then return true end
    local vehicle = self.fqMenu ~= nil and self.fqMenu:getCurrentVehicle() or nil
    local field = FieldQueueFields:getFieldAtWorldPosition(hotspot.worldX, hotspot.worldZ, vehicle)
    FieldQueue.vlog(string.format("[FieldQueue] hotspot click: x=%.1f z=%.1f -> %s",
        hotspot.worldX, hotspot.worldZ, field ~= nil and field.key or "no field (selection kept)"))
    if field == nil then return false end
    self:selectField(field)
    return true
end

--------------------------------------------------------
-- Drawing on the map
--------------------------------------------------------

-- World position to screen. The map element exposes no helper, so this is the same arithmetic
-- Courseplay uses against the map's own offsets and size.
local function worldToScreen(map, worldX, worldZ)
    if map == nil or map.fullScreenLayout == nil then return nil, nil end
    local objectX = (worldX + map.worldCenterOffsetX) / map.worldSizeX * 0.5 + 0.25
    local objectZ = (worldZ + map.worldCenterOffsetZ) / map.worldSizeZ * 0.5 + 0.25
    return map.fullScreenLayout:getMapObjectPosition(objectX, objectZ, 0, 0, 0, true)
end

-- One rotated single-pixel image per segment. graph_pixel.dds ships with the base game, so this
-- needs no artwork of our own; it is how Courseplay draws courses and field borders.
-- `maxSegments` thins a long line: a course has thousands of waypoints and one overlay per
-- waypoint per frame is more than the map deserves, while every tenth point still shows the rows.
function FieldQueueMapFrame:drawPolyline(map, pts, r, g, b, a, thickness, closed, maxSegments)
    if self.lineOverlay == nil or pts == nil or #pts < 2 then return end
    local n = #pts
    local step = 1
    if maxSegments ~= nil and n > maxSegments then step = math.ceil(n / maxSegments) end
    local mapRot = (map.layout ~= nil and map.layout.getMapRotation ~= nil)
        and map.layout:getMapRotation() or 0
    setOverlayColor(self.lineOverlay, r, g, b, a)

    local function segment(p, q)
        local sx, sy = worldToScreen(map, p.x, p.z)
        local ex, ey = worldToScreen(map, q.x, q.z)
        if sx == nil or ex == nil or sy == nil or ey == nil then return end
        local dx = ex - sx
        local dy = (ey - sy) / g_screenAspectRatio
        local len = math.sqrt(dx * dx + dy * dy)
        if len > 0 then
            local rot = MathUtil.getYRotationFromDirection(q.x - p.x, q.z - p.z) - math.pi * 0.5 + mapRot
            setOverlayRotation(self.lineOverlay, rot, 0, thickness * 0.5)
            renderOverlay(self.lineOverlay, sx, sy, len, thickness)
        end
    end

    local prev = pts[1]
    local i = 1 + step
    while i <= n do
        segment(prev, pts[i])
        prev = pts[i]
        i = i + step
    end
    if prev ~= pts[n] then segment(prev, pts[n]) end
    if closed then segment(pts[n], pts[1]) end
    setOverlayRotation(self.lineOverlay, 0, 0, 0)
end

-- A hollow square of fixed screen size centred on (cx, cy), screen coordinates.
function FieldQueueMapFrame:drawScreenBox(cx, cy, sizePx, thickPx, r, g, b, a)
    if self.lineOverlay == nil then return end
    local w, h = sizePx / g_screenWidth, sizePx / g_screenHeight
    local tw, th = thickPx / g_screenWidth, thickPx / g_screenHeight
    local x0, y0 = cx - w * 0.5, cy - h * 0.5
    setOverlayRotation(self.lineOverlay, 0, 0, 0)
    setOverlayColor(self.lineOverlay, r, g, b, a)
    renderOverlay(self.lineOverlay, x0, y0, w, th)
    renderOverlay(self.lineOverlay, x0, y0 + h - th, w, th)
    renderOverlay(self.lineOverlay, x0, y0, tw, h)
    renderOverlay(self.lineOverlay, x0 + w - tw, y0, tw, h)
end

function FieldQueueMapFrame:drawPolygon(map, poly, r, g, b, a, thickness)
    self:drawPolyline(map, poly, r, g, b, a, thickness, true)
end

-- The outlines to draw for a field. On its own: its map outline. Merged with others: one outline
-- round the whole merged area, as Courseplay found it on the ground when it made the course
-- (FieldQueueCourses:mergedBoundary); a merged field whose course has none (captured, Courseplay's
-- own, made before 2026-12-06) gets the map outline of every field in its group instead, so the
-- partner is not left bare (2026-12-06). groups: FieldQueueCourses:mergeGroups(), once per frame.
function FieldQueueMapFrame.outlinesFor(field, vehicle, groups)
    if field == nil then return {} end
    local group = groups ~= nil and groups[field.key] or nil
    if group == nil then return { field.polygon } end
    local boundary = FieldQueueCourses:mergedBoundary(field.key)
    if boundary ~= nil then return { boundary } end
    local out = {}
    for _, key in ipairs(group) do
        local f = key == field.key and field or FieldQueueFields:getField(key, vehicle)
        if f ~= nil and f.polygon ~= nil then table.insert(out, f.polygon) end
    end
    return out
end

-- The course the selected field would be driven with, as currently chosen in the course row:
-- a stored variant, the vehicle's loaded course, or (for "generate") nothing yet. On a client the
-- waypoints are fetched from the server the first time a course is looked at and drawn once they
-- arrive, a frame or two later.
function FieldQueueMapFrame:previewCourse(field, vehicle)
    if field == nil then return nil end
    local choice = self.chosenCourseWidth
    -- Nothing picked in the row yet: its first entry, the default, is what would be driven.
    if choice == nil and self.courseChoices ~= nil and self.courseChoices[1] ~= nil then
        choice = self.courseChoices[1].name
    end
    if choice == FieldQueueMapFrame.GENERATE then return nil end
    if choice == FieldQueueMapFrame.FROM_VEHICLE then
        return FieldQueueCourses.vehicleLoadedCourse(vehicle)
    end
    if FieldQueueCourses.isCpKey(choice) then
        return FieldQueueCourses:ensureBody(choice, vehicle)
    end
    local width = choice
    if type(width) ~= "number" then width = FieldQueueCourses.getWorkWidth(vehicle) end
    if width == nil then return nil end
    local entry = FieldQueueCourses:get(field.key, width)
    if entry == nil then return nil end
    return entry.course or FieldQueueCourses:ensureBody(entry.libKey, vehicle)
end

function FieldQueueMapFrame:onDrawPostIngameMap(element, ingameMap)
    if self.lineOverlay == nil then
        local ok, id = pcall(function()
            return createImageOverlay("dataS/menu/base/graph_pixel.dds")
        end)
        self.lineOverlay = ok and id or nil
        if self.lineOverlay == nil then return end
    end

    local vehicle = self.fqMenu ~= nil and self.fqMenu:getCurrentVehicle() or nil
    local thin  = 2 / g_screenHeight
    local thick = 4 / g_screenHeight

    -- Queued fields first and thinner, so the selected outline reads on top when a field is both.
    -- A merged field is outlined as a whole (outlinesFor).
    local groups = FieldQueueCourses:mergeGroups()
    for _, job in ipairs(self.queue or {}) do
        local f = FieldQueueFields:getField(job.fieldKey, vehicle)
        for _, poly in ipairs(FieldQueueMapFrame.outlinesFor(f, vehicle, groups)) do
            self:drawPolygon(ingameMap, poly, 0.15, 0.68, 0.84, 0.85, thin)
        end
    end
    if self.selectedField ~= nil then
        for _, poly in ipairs(FieldQueueMapFrame.outlinesFor(self.selectedField, vehicle, groups)) do
            self:drawPolygon(ingameMap, poly, 0.45, 0.85, 0.20, 1.0, thick)
        end
        -- The course on top of the outline: headland count and row direction are visible before
        -- the field is added, which is when a bad generation is cheapest to notice.
        local course = self:previewCourse(self.selectedField, vehicle)
        if course ~= nil and course.waypoints ~= nil and #course.waypoints > 1 then
            self:drawPolyline(ingameMap, course.waypoints, 1.0, 0.72, 0.15, 0.9, thin, false, 900)
        end
    end

    -- The vehicle this page acts for, boxed. Tractors of one model share a name, so the panel
    -- cannot tell them apart; the box can. Drawn before the hotspots, so it frames the icon.
    if vehicle ~= nil and vehicle.rootNode ~= nil then
        local ok, x, _, z = pcall(getWorldTranslation, vehicle.rootNode)
        if ok and x ~= nil then
            local sx, sy = worldToScreen(ingameMap, x, z)
            if sx ~= nil and sy ~= nil then
                self:drawScreenBox(sx, sy, 34, 3, 1.0, 1.0, 1.0, 0.95)
            end
        end
    end
end

-- Pins for the destinations currently chosen, so a pick can be confirmed by looking at the map
-- rather than by trusting a name. AITargetHotspot is the base game's own "this is the target"
-- marker, used the same way Courseplay uses it.
function FieldQueueMapFrame:updateMapHotspots()
    self:clearMapHotspots()
    if g_currentMission == nil or g_currentMission.addMapHotspot == nil then return end
    local vehicle = self.fqMenu ~= nil and self.fqMenu:getCurrentVehicle() or nil
    local positions = FieldQueueFields:getMarkerPositions(vehicle)
    self.mapHotspots = {}

    local function pin(name)
        if name == nil then return end
        for _, m in ipairs(positions) do
            if m.name == name then
                -- Reported rather than swallowed: a pin that silently fails to appear is
                -- indistinguishable from one drawn off screen, and the first attempt at this did
                -- exactly that.
                local ok, err = pcall(function()
                    local hs = AITargetHotspot.new()
                    hs:setWorldPosition(m.x, m.z)
                    g_currentMission:addMapHotspot(hs)
                    table.insert(self.mapHotspots, hs)
                end)
                if not ok and not FieldQueueMapFrame.warnedHotspot then
                    FieldQueueMapFrame.warnedHotspot = true
                    print("[FieldQueue] WARNING: could not place a destination pin on the map (" ..
                        tostring(err) .. "). Destinations will not be marked.")
                end
                return
            end
        end
    end

    -- Pin the EFFECTIVE destinations, not just explicitly chosen ones. The field destination is
    -- usually the resolver's own answer with nothing picked by hand, and that is precisely the one
    -- worth confirming on the map.
    pin(self:effectiveTarget())
    pin(self.chosenSecond)
end

function FieldQueueMapFrame:clearMapHotspots()
    if self.mapHotspots == nil then return end
    for _, hs in ipairs(self.mapHotspots) do
        pcall(function() g_currentMission:removeMapHotspot(hs) end)
    end
    self.mapHotspots = nil
end

function FieldQueueMapFrame:selectField(field)
    -- Selecting a DIFFERENT field drops the field-specific choices. Without this, chosenTarget
    -- survived from the previous field and, because the row also lists every other destination,
    -- it stayed selected: picking field 15 showed "F-156 (1750 m)". The course choice goes for the
    -- same reason -- a variant of the old field means nothing for the new one.
    --
    -- chosenSecond deliberately does NOT reset: an unload or refill point is infrastructure reused
    -- across fields, which is the whole point of remembering it.
    self.editIndex = nil   -- a field picked on the map is one to add (editQueueEntry sets it again)
    local newKey = field ~= nil and field.key or nil
    if newKey ~= self.selectedFieldKey then
        self.selectedFieldKey = newKey
        self.chosenTarget = nil
        self.chosenCourseWidth = nil
        self.chosenMission = nil   -- a new field: back to the default, stop at 100 %
    end
    self.selectedField = field
    self:refreshPanel()
    self:updateMapHotspots()
    -- A field picked for a vehicle that is busy: say why there is no Add and no destination
    -- search, and how to get to a vehicle that can take it.
    if field ~= nil and self:isQueueRunning() then
        local vehicle = self.fqMenu ~= nil and self.fqMenu:getCurrentVehicle() or nil
        self:setStatus(string.format(i18n("fq_mapRunningHint",
            "%s is working its queue - use \"%s\" to plan another vehicle"),
            vehicle ~= nil and vehicle:getName() or "?",
            i18n("fq_mapLblVehicle", "Working vehicle")))
    end
    -- The footer offers Add only when something is selected, so it has to be rebuilt here.
    if self.fqMenu ~= nil then self.fqMenu:updateButtonsPanel(self) end
end

function FieldQueueMapFrame:onClickQueueList(list, section, index)
    self.queueIndex = index or 1
    self:editQueueEntry(self.queueIndex)
end

-- Clicking a queued entry opens it: its field is selected, the rows show ITS settings, and every
-- change made in them is written back to it (applyEdit). Before, the rows only ever described the
-- next field to add, so choosing "regenerate" with a queued field highlighted changed nothing at
-- all (2026-11-01). Clicking a field on the map goes back to adding.
function FieldQueueMapFrame:editQueueEntry(index)
    local job = self.queue[index]
    if job == nil or self:isQueueRunning() then return end
    local vehicle = self.fqMenu ~= nil and self.fqMenu:getCurrentVehicle() or nil
    local field = FieldQueueFields:getField(job.fieldKey, vehicle)
    if field == nil then return end
    self:selectField(field)
    self.editIndex         = index
    self.chosenTarget      = job.adTargetName
    self.chosenSecond      = job.adSecondName
    self.chosenFill        = job.fillTypeName
    self.chosenWait        = job.adWaitName
    self.chosenSeed        = job.seedFruit
    self.chosenMission     = job.missionFull and "full" or nil
    -- nil: this vehicle's default, the row's first entry. A Courseplay course by its key.
    self.chosenCourseWidth = job.cpCourse ~= nil and FieldQueueCourses.cpKey(job.cpCourse) or job.courseWidth
    -- The mode row. A mode no longer offered (the old stand-alone unloader) cannot be shown there,
    -- so such an entry keeps its mode whatever the row says.
    self.editModeFixed = true
    for i, m in ipairs(FieldQueueMapFrame.MODES) do
        if m.adMode == (job.adMode or 1) then
            if self.modeOption ~= nil then self.modeOption:setState(i) end
            self.editModeFixed = false
        end
    end
    self:refreshPanel()
    self:updateMapHotspots()
    self:setStatus(string.format(i18n("fq_mapEditing",
        "Editing %d. %s - changes apply to this entry. Click a field on the map to add new ones."),
        index, tostring(field.name)))
    if self.fqMenu ~= nil then self.fqMenu:updateButtonsPanel(self) end
end

-- What the course row's choice means for a job on this field: the width it drives at and, for one
-- of Courseplay's own courses, its path. "Vehicle's loaded course" is filed into the library NOW --
-- by start time the vehicle could be holding something else. Returns nil, nil, error on failure.
function FieldQueueMapFrame:resolveCourseChoice(fieldKey, mode)
    local choice = self.chosenCourseWidth
    if mode.noCourse then return nil, nil end
    if FieldQueueCourses.isCpKey(choice) then
        local e = FieldQueueCourses.library[choice]
        if e == nil then
            return nil, nil, i18n("fq_mapCpGone", "That Courseplay course is gone - pick another")
        end
        return e.workWidth, e.path
    end
    if choice == FieldQueueMapFrame.FROM_VEHICLE then
        local vehicle = self.fqMenu ~= nil and self.fqMenu:getCurrentVehicle() or nil
        local entry, err = FieldQueueCourses:captureFromVehicle(fieldKey, vehicle)
        if entry == nil then
            return nil, nil, string.format(i18n("fq_mapCaptureFailed",
                "Could not take the vehicle's course: %s"), tostring(err))
        end
        FieldQueueCourses:pushToServer(entry, vehicle)   -- no-op on the server
        self.chosenCourseWidth = entry.workWidth
        return entry.workWidth, nil
    end
    return choice, nil
end

-- Write the rows into the entry open for editing. The same fields, and the same course handling,
-- as onClickAddField: an edited entry must be exactly what adding it with these rows would give.
function FieldQueueMapFrame:applyEdit()
    if self.editIndex == nil then return end
    local job = self.queue[self.editIndex]
    if job == nil or self.selectedField == nil or self.selectedField.key ~= job.fieldKey then
        self.editIndex = nil
        return
    end
    local mode = self.editModeFixed and FieldQueueMapFrame.modeOf(job.adMode) or self:currentMode()
    local courseWidth, cpCourse, err = self:resolveCourseChoice(job.fieldKey, mode)
    if err ~= nil then
        self:setStatus(err)
        return
    end
    if not self.editModeFixed then job.adMode = mode.adMode end
    job.adTargetName = self:effectiveTarget()
    job.adSecondName = mode.second ~= nil and self.chosenSecond or nil
    job.fillTypeName = FieldQueueMapFrame.fillFor(mode, self.chosenFill)
    job.adWaitName   = self.chosenWait
    job.seedFruit    = self:effectiveSeed()
    job.courseWidth  = courseWidth
    job.cpCourse     = cpCourse
    if self.missionRowShown then job.missionFull = self.chosenMission == "full" or nil end
    self:setStatus(string.format(i18n("fq_mapEdited", "%d. %s updated"),
        self.editIndex, tostring(self.selectedField.name)))
end

--------------------------------------------------------
-- Building the queue
--------------------------------------------------------

function FieldQueueMapFrame:onClickAddField()
    self.editIndex = nil
    local field = self.selectedField
    if field == nil then return end
    self:readSettings()
    local mode = self:currentMode()

    -- A field twice in a row would drive out and back for nothing. Further apart it is legitimate
    -- (cultivate, then sow later in the same queue), so only the immediate repeat is refused.
    local last = self.queue[#self.queue]
    if last ~= nil and last.fieldKey == field.key and last.adMode == mode.adMode then
        self:setStatus(string.format("%s is already the last entry", field.name))
        return
    end
    -- A field merged with one already queued in this mode: that one's course works it too.
    for _, j in ipairs(self.queue) do
        if (j.adMode or 1) == mode.adMode and FieldQueueCourses:sameGroup(j.fieldKey, field.key) then
            local other = FieldQueueFields:getField(j.fieldKey, nil)
            self:setStatus(string.format(i18n("fq_mapMergedInQueue",
                "Field %s is merged with field %s, which is already in the queue"),
                tostring(field.name), other ~= nil and tostring(other.name) or tostring(j.fieldKey)))
            return
        end
    end
    if mode.second ~= nil and self.chosenSecond == nil then
        self:setStatus(i18n(mode.second.key, mode.second.fallback) .. " is required for this mode")
        return
    end
    if mode.needsFillType and not mode.fillOptional and self.chosenFill == nil then
        self:setStatus("Pick a fill type for this mode")
        return
    end

    local courseWidth, cpCourse, err = self:resolveCourseChoice(field.key, mode)
    if err ~= nil then
        self:setStatus(err)
        return
    end

    -- Store the whole job, not just the field: with per-mode markers a queue entry is a decision,
    -- and re-deriving it later from the field alone would lose the choices made here.
    table.insert(self.queue, {
        fieldKey     = field.key,
        adMode       = mode.adMode,
        adTargetName = self:effectiveTarget(),
        adSecondName = mode.second ~= nil and self.chosenSecond or nil,
        fillTypeName = FieldQueueMapFrame.fillFor(mode, self.chosenFill),
        adWaitName   = self.chosenWait,
        seedFruit    = self:effectiveSeed(),
        courseWidth  = courseWidth,
        cpCourse     = cpCourse,
        missionFull  = (self.missionRowShown and self.chosenMission == "full") or nil,
    })
    self.queueIndex = #self.queue
    self:setStatus(string.format("Added %s  (%d in queue)", field.name, #self.queue))
    self:refreshPanel()
    if self.fqMenu ~= nil then self.fqMenu:updateButtonsPanel(self) end
end

-- Nearest-next from where the vehicle stands, by field anchor. Straight-line distance, not road
-- distance, so it is a starting order rather than the optimum -- but a ten-field round is
-- otherwise in the order the fields were clicked, which is no order at all.
function FieldQueueMapFrame:onClickSortByDistance()
    local n = #self.queue
    if n < 2 then return end
    self.editIndex = nil
    local vehicle = self.fqMenu ~= nil and self.fqMenu:getCurrentVehicle() or nil

    local function anchor(job)
        local f = FieldQueueFields:getField(job.fieldKey, vehicle)
        if f == nil then return nil end
        return f.dx or f.cx, f.dz or f.cz
    end

    local cx, cz
    if vehicle ~= nil and vehicle.rootNode ~= nil then
        local ok, x, _, z = pcall(getWorldTranslation, vehicle.rootNode)
        if ok then cx, cz = x, z end
    end
    if cx == nil then cx, cz = anchor(self.queue[1]) end
    if cx == nil then return end

    local remaining, ordered = {}, {}
    for _, job in ipairs(self.queue) do table.insert(remaining, job) end
    while #remaining > 0 do
        local bestI, bestD = 1, math.huge
        for i, job in ipairs(remaining) do
            local x, z = anchor(job)
            local d = x ~= nil and ((x - cx) ^ 2 + (z - cz) ^ 2) or math.huge
            if d < bestD then bestI, bestD = i, d end
        end
        local job = table.remove(remaining, bestI)
        table.insert(ordered, job)
        local x, z = anchor(job)
        if x ~= nil then cx, cz = x, z end
    end
    -- In place: the draft store holds this very table.
    for i = n, 1, -1 do table.remove(self.queue, i) end
    for _, job in ipairs(ordered) do table.insert(self.queue, job) end
    self.queueIndex = 1
    self:setStatus(string.format(i18n("fq_mapSorted", "Sorted %d fields by distance"), n))
    self:refreshPanel()
    if self.fqMenu ~= nil then self.fqMenu:updateButtonsPanel(self) end
end

-- Move the highlighted entry. Order is the whole point of a queue, and rebuilding it by deleting
-- and re-adding loses every per-job setting.
function FieldQueueMapFrame:moveQueueEntry(delta)
    local n = #self.queue
    if n < 2 then return end
    local from = math.min(math.max(self.queueIndex or 1, 1), n)
    local to = from + delta
    if to < 1 or to > n then return end
    if self.editIndex == from then self.editIndex = to elseif self.editIndex == to then self.editIndex = from end
    self.queue[from], self.queue[to] = self.queue[to], self.queue[from]
    self.queueIndex = to
    self:refreshPanel()
    if self.queueList ~= nil then self.queueList:setSelectedIndex(to) end
end

function FieldQueueMapFrame:onClickRemoveField()
    if #self.queue == 0 then return end
    self.editIndex = nil
    local ix = math.min(math.max(self.queueIndex or 1, 1), #self.queue)
    table.remove(self.queue, ix)
    self.queueIndex = math.min(ix, math.max(#self.queue, 1))
    -- The last entry gone: the vehicle's stopped queue goes too. Otherwise it stood there behind an
    -- empty list -- "Continue" still offered -- and came back as the draft after a restart.
    if #self.queue == 0 then
        local vehicle = self.fqMenu ~= nil and self.fqMenu:getCurrentVehicle() or nil
        if vehicle ~= nil and FieldQueueMapFrame.draftByVehicle[vehicle] == self.queue then
            FieldQueue:clearJobs(vehicle)
        end
    end
    self:setStatus(string.format("%d in queue", #self.queue))
    self:refreshPanel()
    if self.fqMenu ~= nil then self.fqMenu:updateButtonsPanel(self) end
end

function FieldQueueMapFrame:setStatus(text)
    self.status = text
    if self.hint ~= nil then self.hint:setText(text or "") end
end

-- Save the queue under a name. Implemented on this page rather than the saved-queues page because
-- this is where a queue is built, and having to change page to keep your work is a poor trade.
-- The saved page calls the same method.
function FieldQueueMapFrame:onClickSaveQueue()
    if #self.queue == 0 then return end
    -- TextInputDialog.show, NOT g_gui:showTextInputDialog -- the latter does not exist and threw
    -- "attempt to call missing method".
    TextInputDialog.show(
        self.onSaveNameEntered,                        -- callback(text, clickOk, args)
        self,                                          -- target
        "",                                            -- always empty: a stale name is a trap
        i18n("fq_savedPrompt", "Name for this queue"),  -- prompt
        i18n("fq_savedPrompt", "Name for this queue"),  -- IME hint
        40,                                            -- max characters
        i18n("fq_savedBtnSave", "Save queue")           -- confirm caption
    )
end

function FieldQueueMapFrame:onSaveNameEntered(text, clickOk)
    if not clickOk or text == nil then return end
    local name = (text:gsub("^%s*(.-)%s*$", "%1"))
    if name == "" then return end

    -- Replacing a queue silently is how someone loses one they meant to keep.
    for _, n in ipairs(FieldQueueSaved:names()) do
        if n == name then
            self._pendingSaveName = name
            YesNoDialog.show(
                self.onConfirmOverwrite, self,
                string.format(i18n("fq_savedOverwriteAsk",
                    "A queue named '%s' already exists. Replace it?"), name)
            )
            return
        end
    end
    self:doSave(name)
end

function FieldQueueMapFrame:onConfirmOverwrite(clickOk)
    local name = self._pendingSaveName
    self._pendingSaveName = nil
    if clickOk and name ~= nil then self:doSave(name) end
end

function FieldQueueMapFrame:doSave(name)
    -- A harvester's round keeps where its unloaders dump (not who they are: saved queues belong to
    -- no vehicle).
    local vehicle = self.fqMenu ~= nil and self.fqMenu:getCurrentVehicle() or nil
    local crewDump = nil
    if FieldQueue.CREW_ENABLED and vehicle ~= nil and FieldQueue.isHarvester(vehicle) then
        local _, dump = FieldQueueMapFrame.crewOf(vehicle)
        crewDump = dump
    end
    self:applyQueueReturn()
    FieldQueueSaved:save(name, self.queue, crewDump)
    self.lastSaveName = name
    self:setStatus(string.format(i18n("fq_savedStored", "Saved as '%s'"), name))
end

--------------------------------------------------------
-- Starting: resolve markers, ensure courses, hand to the queue runner
--------------------------------------------------------

-- Courses are generated one field at a time and generation is asynchronous, so starting is a
-- chain rather than a function: walk the queue, generate whatever the library is missing for this
-- vehicle's work width, and only build jobs once every field has a course. Doing it the other way
-- -- starting first and generating on demand -- is what makes a queue fail forty minutes in.
function FieldQueueMapFrame:onClickStartQueue(keepProgress)
    local vehicle = self.fqMenu ~= nil and self.fqMenu:getCurrentVehicle() or nil
    if vehicle == nil then
        self:setStatus("No working vehicle - get in one, or pick one first")
        return
    end
    if #self.queue == 0 then return end
    self:applyQueueReturn()
    -- The queue on screen must be this vehicle's. The menu now rebinds on every vehicle change, so
    -- this should never trip; if it does, refuse -- sending one tractor another's fields is the
    -- exact failure this guards -- and show the right queue instead.
    if self.draftVehicle ~= vehicle then
        print(string.format("[FieldQueue] WARNING: the queue shown was not %s's; start refused",
            vehicle:getName()))
        self:bindDraft(vehicle)
        self:refreshPanel()
        self:setStatus("This was not the vehicle's queue - check it and press Start again")
        return
    end
    if FieldQueue.CREW_ENABLED and FieldQueue.isHarvester(vehicle) then
        local members, dump = FieldQueueMapFrame.crewOf(vehicle)
        if #members > 0 and dump == nil then
            self:setStatus(i18n("fq_mapCrewNoDump", "The unloaders need a dump - set it in the unloader list"))
            return
        end
    end
    if FieldQueueMapFrame.generatingFor[vehicle] then
        self:setStatus(string.format("%s: still generating its courses", vehicle:getName()))
        return
    end
    -- Fixed at the press. Course generation finishes later, by which time the page may show
    -- another vehicle's queue -- reading self.queue then sent THAT queue out on THIS vehicle.
    local jobsAtPress = {}
    for _, job in ipairs(self.queue) do
        local copy = {}
        for k, v in pairs(job) do copy[k] = v end
        copy._orig = job   -- the draft entry, so a merged duplicate can leave the draft too
        -- Left on the default: fix what that is now -- a Courseplay course of the vehicle's width,
        -- for a pickup the swather's course, else the vehicle's own width (stored, or generated
        -- below).
        if copy.courseWidth == nil and copy.cpCourse == nil
                and not FieldQueueMapFrame.modeOf(copy.adMode).noCourse then
            local w, e = FieldQueueCourses:defaultFor(copy.fieldKey, vehicle)
            if e ~= nil and e.origin == "courseplay" then
                copy.cpCourse, copy.courseWidth = e.path, e.workWidth
            else
                copy.courseWidth = w
            end
        end
        table.insert(jobsAtPress, copy)
    end

    -- Fields merged with one queued earlier in the same mode: known merges are dropped now, before
    -- anything is generated; merges found by the generation below are dropped in buildAndStart.
    jobsAtPress = self:dropMergedJobs(vehicle, jobsAtPress)

    -- A chosen Courseplay course must still be there: refuse rather than drive something else.
    for _, job in ipairs(jobsAtPress) do
        if job.cpCourse ~= nil and FieldQueueCourses.library[FieldQueueCourses.cpKey(job.cpCourse)] == nil then
            self:setStatus(string.format(i18n("fq_mapCpMissing",
                "Courseplay course '%s' not found - choose another for that field"), job.cpCourse))
            return
        end
    end

    -- Only jobs that drive a course made here need a work width -- an unloader's tractor has
    -- none, and a Courseplay course brings its own.
    local needsCourse = false
    for _, job in ipairs(jobsAtPress) do
        if not FieldQueueMapFrame.modeOf(job.adMode).noCourse and job.cpCourse == nil then needsCourse = true end
    end
    local width = FieldQueueCourses.getWorkWidth(vehicle)
    if needsCourse and width == nil then
        self:setStatus("This vehicle has no Courseplay work width")
        return
    end

    -- A job may have been queued against a specific stored variant (the swather's wider course for
    -- a pickup header, say), so only fields left on "generate" need generating, and then at the
    -- vehicle's own width.
    local missing = {}
    -- The destination each field is approached through, so its course can start there. A field
    -- queued twice uses its first job's: the library holds one course per field and width.
    local targetByKey = {}
    for _, job in ipairs(jobsAtPress) do
        if targetByKey[job.fieldKey] == nil then
            local target = job.adTargetName
            if target == nil then
                local best = FieldQueueFields:getBestMarkerForField(job.fieldKey, vehicle)
                target = best ~= nil and best.name or nil
            end
            targetByKey[job.fieldKey] = target
        end
        if FieldQueueMapFrame.modeOf(job.adMode).noCourse or job.cpCourse ~= nil then
            -- nothing to generate
        elseif job.courseWidth == FieldQueueMapFrame.GENERATE then
            -- Explicitly asked for a fresh course: drop the stored one so generation cannot be
            -- skipped, and so the new course replaces it in the library rather than sitting beside
            -- it as a duplicate key.
            FieldQueueCourses:remove(FieldQueueCourses.libKey(job.fieldKey, width))
            table.insert(missing, { key = job.fieldKey, regen = true })
        elseif FieldQueueCourses:get(job.fieldKey, job.courseWidth or width) == nil then
            table.insert(missing, { key = job.fieldKey })
        end
    end

    if #missing == 0 then
        self:buildAndStart(vehicle, width, keepProgress, jobsAtPress)
        return
    end

    -- Named: by the time these lines show, the page may be showing another vehicle.
    local name = vehicle:getName()
    FieldQueueMapFrame.generatingFor[vehicle] = true
    self:setStatus(string.format("%s: generating %d course(s) at %.1f m...", name, #missing, width))
    local pending = #missing
    local failed = {}
    for _, m in ipairs(missing) do
        local key = m.key
        FieldQueueCourses:generate(key, vehicle, function(entry, err)
            pending = pending - 1
            if entry == nil then table.insert(failed, key .. ": " .. tostring(err)) end
            self:setStatus(string.format("%s: generating... %d left", name, pending))
            if pending == 0 then
                FieldQueueMapFrame.generatingFor[vehicle] = nil
                if #failed > 0 then
                    -- Refuse to start a partial queue: a field silently skipped is worse than a
                    -- queue that did not start, because nobody is watching once it is running.
                    self:setStatus(string.format("%s: could not generate: %s", name, failed[1]))
                    FieldQueue.vlog("[FieldQueue] Queue start aborted, failures: "
                        .. table.concat(failed, " | "))
                else
                    self:buildAndStart(vehicle, width, keepProgress, jobsAtPress)
                end
                self:refreshPanel()
            end
        end, FieldQueueCourses.startHintForMarker(targetByKey[key], vehicle),
            -- A field merged with one generated just before reuses that course: same ground.
            { reuseMerged = not m.regen })
    end
end

-- Turn field keys into jobs in the shape FieldQueue already runs.
--
-- Deliberately no change to the queue runner or its job format: the state machine and its CP/AD
-- handoffs are the hard-won part of this mod. The generated course is published into
-- FieldQueue.courses under a synthetic name, which loadCpCourseForJob already understands and
-- which reaches the vehicle through setFieldWorkCourse -- the same route that syncs it in
-- multiplayer.
-- `source`: the queue as it was when Start was pressed (see onClickStartQueue).
function FieldQueueMapFrame:buildAndStart(vehicle, width, keepProgress, source)
    -- Merges the generation just found (FieldQueueCourses: a course records the fields it works).
    source = self:dropMergedJobs(vehicle, source or self.queue)
    local jobs = {}
    for _, job in ipairs(source) do
        local key = job.fieldKey
        local field = FieldQueueFields:getField(key, vehicle)
        local noCourse = FieldQueueMapFrame.modeOf(job.adMode).noCourse == true
        -- A job set to regenerate has just been generated at the vehicle's width above.
        local jobWidth, entry = nil, nil
        if not noCourse and job.cpCourse ~= nil then
            entry = FieldQueueCourses.library[FieldQueueCourses.cpKey(job.cpCourse)]
            jobWidth = entry ~= nil and entry.workWidth or job.courseWidth
        elseif not noCourse then
            jobWidth = job.courseWidth
            if jobWidth == nil or jobWidth == FieldQueueMapFrame.GENERATE then jobWidth = width end
            entry = FieldQueueCourses:get(key, jobWidth)
        end

        -- The destination chosen when the job was queued wins. Only fall back to the automatic
        -- match if none was chosen, so a hand-picked marker is never quietly overruled.
        local targetName = job.adTargetName
        if targetName == nil then
            local marker = FieldQueueFields:getBestMarkerForField(key, vehicle)
            targetName = marker ~= nil and marker.name or nil
        end


        if field == nil or (entry == nil and not noCourse) then
            self:setStatus("Internal error: " .. tostring(key) .. " has no field or course")
            return
        end
        if targetName == nil then
            self:setStatus(string.format("%s has no AutoDrive destination - pick one first",
                field.name))
            return
        end

        local courseName = ""
        if entry ~= nil then
            courseName = entry.libKey
            -- A Courseplay course is read from its file now (server, single player); a client
            -- has only the catalogue, and the server reads it there.
            local body = entry.course
            if body == nil and g_currentMission:getIsServer() then
                body = FieldQueueCourses:bodyOf(entry.libKey, vehicle)
                if body == nil then
                    self:setStatus(string.format(i18n("fq_mapCpUnreadable",
                        "Courseplay course '%s' could not be read"), tostring(entry.path or entry.libKey)))
                    return
                end
            end
            FieldQueue.courses[courseName] = body
        end

        table.insert(jobs, {
            adTargetName = targetName,
            cpCourseName = courseName,
            adMode       = job.adMode or 1,
            adSecondName = job.adSecondName,
            fillTypeName = job.fillTypeName,
            adReturnName = job.adReturnName,
            adWaitName   = job.adWaitName,
            seedFruit    = job.seedFruit,
            missionFull  = job.missionFull == true,
            fieldKey     = key,        -- kept so a saved queue can be rebuilt from fields later
            -- The width the course actually exists at. Carried so a client can ship the right
            -- course to a server and the server can file it under the same library key; without
            -- it the server stored a 0-width entry that matched nothing.
            courseWidth  = jobWidth,
        })
    end

    -- Printed unconditionally, not through vlog: this is the hand-off from the menu to the queue
    -- runner, and when it goes wrong the only visible symptom is a menu that does not close.
    print(string.format("[FieldQueue] Map queue: starting %d job(s) on %s",
        #jobs, vehicle:getName()))
    for i, j in ipairs(jobs) do
        print(string.format("[FieldQueue]   %d. field %s -> marker '%s', course '%s'",
            i, tostring(j.fieldKey), tostring(j.adTargetName), tostring(j.cpCourseName)))
    end
    self:setStatus(string.format("Starting %d job(s)...", #jobs))

    -- pcall because a GUI callback that raises is swallowed by the menu system: the handler simply
    -- stops, the menu stays open, and nothing anywhere says why. That is exactly what happened on
    -- the first run of this path.
    local ok, err = pcall(function()
        return FieldQueue:startQueueFromJobs(vehicle, jobs, keepProgress)
    end)
    if not ok then
        print("[FieldQueue] ERROR starting the queue: " .. tostring(err))
        self:setStatus("Could not start: see log")
        return
    end

    -- Close the menu only if it is still open on this vehicle. After a course generation the
    -- player may have moved on to plan the next one -- or closed the menu, and closing a screen
    -- that is not open would close whatever is.
    if self.fqMenu ~= nil and self.fqMenu.isShowing ~= nil and self.fqMenu:isShowing() then
        if self.fqMenu:getCurrentVehicle() == vehicle then
            self.fqMenu:exitMenu()
        else
            self:setStatus(string.format("%s: started %d job(s)", vehicle:getName(), #jobs))
        end
    end
end

--------------------------------------------------------
-- Panel
--------------------------------------------------------

-- fqMapDiag -- report the live state of the map page.
--
-- Written because a map that renders and ignores clicks gives nothing to go on: every guard in
-- onFrameOpen is a silent "if not nil", so a missing element reference skips the whole arming
-- sequence without a single line in the log. This prints what is actually there.
function FieldQueueMapFrame.diagCmd()
    local menu = g_fieldQueueMenu
    print("[FieldQueue] --- map page diagnostics ---")
    print("  menu object            : " .. tostring(menu ~= nil))
    if menu == nil then return end
    local page = menu.pageMap
    print("  pageMap                : " .. tostring(page ~= nil))
    if page == nil then return end
    print("  page.ingameMap element : " .. tostring(page.ingameMap ~= nil))
    print("  page.ingameMapBase     : " .. tostring(page.ingameMapBase ~= nil))
    print("  page.infoPanel         : " .. tostring(page.infoPanel ~= nil))
    print("  page.fqMenu wired      : " .. tostring(page.fqMenu ~= nil))
    print("  g_inGameMenu           : " .. tostring(g_inGameMenu ~= nil))
    if g_inGameMenu ~= nil then
        print("  baseIngameMap          : " .. tostring(g_inGameMenu.baseIngameMap ~= nil))
    end
    if page.ingameMap ~= nil then
        local m = page.ingameMap
        print("  map disabled           : " .. tostring(m.disabled))
        print("  map visible            : " .. tostring(m.visible))
        print("  map absSize            : " .. tostring(m.absSize ~= nil and
            string.format("%.3f x %.3f", m.absSize[1], m.absSize[2]) or "nil"))
        print("  map has setTerrainSize : " .. tostring(m.setTerrainSize ~= nil))
        print("  map has localToWorldPos: " .. tostring(m.localToWorldPos ~= nil))
        print("  map.ingameMap (inner)  : " .. tostring(m.ingameMap ~= nil))
    end
    print("  selected field         : " .. tostring(page.selectedField ~= nil
        and page.selectedField.key or "none"))

    -- The panel writes through a guarded setter, so an id that failed to bind swallows its text
    -- silently and the page just looks like it ignored the click. Name any that are missing.
    local missing = {}
    for _, id in ipairs({ "panelTitle", "lblField", "valField", "lblMode", "modeOption",
                          "targetOption", "courseOption", "lblVehicle", "valVehicle", "hint",
                          "infoPanel" }) do
        if page[id] == nil then table.insert(missing, id) end
    end
    if #missing > 0 then
        print("  UNBOUND panel elements : " .. table.concat(missing, ", "))
    else
        print("  panel elements         : all bound")
        print("  valField text          : '" .. tostring(page.valField.text) .. "'")
        -- Positions are normalized 0..1 with the origin bottom-left, so anything at or below 0,
        -- or at/above 1, is off screen. That is the check that was missing when the panel was
        -- populated correctly and still invisible.
        local function box(el)
            if el == nil or el.absPosition == nil then return "nil" end
            return string.format("%.3f,%.3f  %.3f x %.3f",
                el.absPosition[1], el.absPosition[2],
                el.absSize ~= nil and el.absSize[1] or -1,
                el.absSize ~= nil and el.absSize[2] or -1)
        end
        print("  panel  absPos/absSize  : " .. box(page.infoPanel))
        print("  title  absPos/absSize  : " .. box(page.panelTitle))
        print("  valField absPos/absSize: " .. box(page.valField))
        print("  (on screen means x and y both within 0..1)")
    end
end

addConsoleCommand("fqMapDiag", "FieldQueue: report map page state", "diagCmd", FieldQueueMapFrame)

local TIER_TEXT = { [1] = "by name", [2] = "near", [3] = "on field" }

--------------------------------------------------------
-- Job settings rows
--------------------------------------------------------

-- The destination this job will actually use: the hand-picked one if there is one, otherwise the
-- resolver's best match. Single source of truth for the panel, the map pin and the job builder --
-- they disagreed before, which is why pins never appeared for an auto-resolved field.
function FieldQueueMapFrame:effectiveTarget()
    if self.chosenTarget ~= nil then return self.chosenTarget end
    if self.selectedField == nil then return nil end
    local vehicle = self.fqMenu ~= nil and self.fqMenu:getCurrentVehicle() or nil
    local marker = FieldQueueFields:getBestMarkerForField(self.selectedField.key, vehicle)
    return marker ~= nil and marker.name or nil
end

function FieldQueueMapFrame:currentMode()
    local ix = self.modeOption ~= nil and self.modeOption:getState() or 1
    return FieldQueueMapFrame.MODES[ix] or FieldQueueMapFrame.MODES[1]
end

-- Every AutoDrive destination, NEAREST FIRST relative to the selected field.
--
-- Alphabetical order is useless here: this map has around 250 destinations, and the one you want
-- for a dump or a refill is almost always among the closest few to the field being worked. Sorting
-- by distance turns "cycle through 250" into "it is usually the first or second".
function FieldQueueMapFrame:allMarkerNames(vehicle, nearX, nearZ)
    local positions = FieldQueueFields:getMarkerPositions(vehicle)
    local out = {}
    for _, m in ipairs(positions) do
        local d = nil
        if nearX ~= nil then
            local dx, dz = m.x - nearX, m.z - nearZ
            d = math.sqrt(dx * dx + dz * dz)
        end
        table.insert(out, { name = m.name, dist = d })
    end
    if #out == 0 then
        -- No live AutoDrive graph: fall back to the cached name list so the row is not empty.
        for name, _ in pairs(FieldQueue.adMarkers or {}) do
            table.insert(out, { name = name })
        end
    end
    table.sort(out, function(a, b)
        if a.dist ~= nil and b.dist ~= nil and a.dist ~= b.dist then return a.dist < b.dist end
        if (a.dist == nil) ~= (b.dist == nil) then return a.dist ~= nil end
        return a.name < b.name
    end)
    return out
end

--------------------------------------------------------
-- Destination picker (searchable list)
--------------------------------------------------------

-- Opened from a destination row. Shows EVERY destination with a live search box.
--
-- The two roles want opposite orderings, and cycling serves neither: a field destination is local
-- to the field, while an unload or refill point is deliberately far from it -- a silo or a yard.
-- Sorting by distance was right for the first and actively wrong for the second. Offering
-- everything and letting typing narrow it avoids having to guess which rule applies.
function FieldQueueMapFrame:openPicker(role)
    local vehicle = self.fqMenu ~= nil and self.fqMenu:getCurrentVehicle() or nil
    self.pickerRole = role
    if role == "crew" then
        self.pickerAll = self:crewRows(vehicle)
    elseif role == "vehicle" then
        self.pickerAll = self:vehicleRows()
    else
        self.pickerAll = {}
        for _, m in ipairs(FieldQueueFields:getMarkerPositions(vehicle)) do
            table.insert(self.pickerAll, { name = m.name, group = m.group })
        end
        if #self.pickerAll == 0 then
            -- No live AutoDrive graph: fall back to the cached names so the picker is never empty.
            for name, data in pairs(FieldQueue.adMarkers or {}) do
                table.insert(self.pickerAll, { name = name, group = data ~= nil and data.group or nil })
            end
        end
        table.sort(self.pickerAll, function(a, b) return a.name < b.name end)
        if role == "return" then
            -- Going back is optional: the way to clear it sits on top, whatever is searched.
            table.insert(self.pickerAll, 1, { kind = "none", always = true,
                name = i18n("fq_mapReturnNone", "-   no return") })
        end
    end

    local label
    if role == "crew" then
        label = string.format(i18n("fq_mapCrewTitle", "Unloaders - %s"),
            vehicle ~= nil and vehicle:getName() or "?")
    elseif role == "dump" then
        label = i18n("fq_mapRoleDump", "Dump at")
    elseif role == "return" then
        label = i18n("fq_mapLblReturn", "Return at the end")
    elseif role == "vehicle" then
        label = i18n("fq_mapLblVehicle", "Working vehicle")
    else
        label = (role == "target") and i18n("fq_mapLblTarget", "Field destination")
            or (self.pickerLabel or i18n("fq_mapLblTarget", "Destination"))
    end
    if self.pickerTitle ~= nil then self.pickerTitle:setText(label) end
    if role == "crew" then
        -- Experimental, and said so where the crew is chosen (2026-12-06, released with it).
        self:setStatus(i18n("fq_mapCrewExperimental",
            "Experimental: unloaders can get stuck or block a field entrance - keep an eye on them."))
    end
    if self.pickSearch ~= nil then self.pickSearch:setText("") end
    if self.pickList ~= nil then self.pickList:setDataSource(self) end

    self:applyPickerFilter("")
    self:setPickerVisible(true)

    -- Typing must work the instant the picker appears -- that is the entire point of it. A
    -- TextInput takes keys only while "pressed" (capturing input); a click on it does that, and
    -- setForcePressed is the same thing from code. Focus alone shows a cursor and takes nothing.
    -- (The doubled keystrokes once blamed on activating the box came from keyEvent above dropping
    -- its result, not from this.)
    if self.pickSearch ~= nil and FocusManager ~= nil then
        FocusManager:setFocus(self.pickSearch)
        if not self.pickSearch.forcePressed then
            self.pickSearch:setForcePressed(true)
        end
    end
    FieldQueue.vlog(string.format("[FieldQueue] destination search opened: %d destinations",
        #self.pickerAll))
end

-- Esc while typing: close the search, back to the job editor, in one press.
function FieldQueueMapFrame:onPickSearchEsc()
    self:setPickerVisible(false)
end

function FieldQueueMapFrame:setPickerVisible(visible)
    -- Stop typing first: while the box captures input the game's input context is the text
    -- input's, and the menu's own keys (Add, Start, ...) stay dead until it is released.
    if not visible and self.pickSearch ~= nil and self.pickSearch.forcePressed then
        self.pickSearch:setForcePressed(false)
    end
    -- Leaving the unloader list: the crew row shows what was set there.
    if not visible and (self.pickerRole == "crew" or self.pickerRole == "dump") then
        self.pickerOpen = false
        self:refreshSettings()
    end
    if self.editorBox ~= nil then self.editorBox:setVisible(not visible) end
    if self.pickerBox ~= nil then self.pickerBox:setVisible(visible) end
    self.pickerOpen = visible
    if not visible then self.pickerRole = nil end
    if self.fqMenu ~= nil then self.fqMenu:updateButtonsPanel(self) end
end

function FieldQueueMapFrame:applyPickerFilter(query)
    query = tostring(query or ""):lower()
    self.pickerRows, self.pickerMatches = {}, {}
    for _, m in ipairs(self.pickerAll or {}) do
        -- Search the group as well as the name: destinations are usually grouped by purpose, so
        -- typing "hof" or "silo" should find them even when the name alone does not say so.
        local hay = (m.name .. " " .. tostring(m.group or "")):lower()
        if m.always or query == "" or hay:find(query, 1, true) ~= nil then
            table.insert(self.pickerMatches, m)
            table.insert(self.pickerRows,
                (m.group ~= nil and m.group ~= "All")
                    and string.format("%s   [%s]", m.name, m.group) or m.name)
        end
    end
    if self.pickCount ~= nil then
        self.pickCount:setText(string.format(i18n("fq_mapPickCount", "%d of %d destinations"),
            #self.pickerMatches, #(self.pickerAll or {})))
    end
    if self.pickList ~= nil then self.pickList:reloadData() end
end

function FieldQueueMapFrame:onPickSearchChanged(element, text)
    self:applyPickerFilter(text)
end

-- Enter takes the first match, so a search that narrows to one entry needs no further click.
function FieldQueueMapFrame:onPickSearchEnter()
    -- Enter takes the first real match, not a fixed row above the list (the unloaders' dump,
    -- "no return"). A search that matched nothing chooses nothing.
    local matches = self.pickerMatches or {}
    if matches[1] ~= nil and matches[1].always then
        if matches[2] ~= nil then
            self:choosePicked(2)
        elseif self.pickSearch == nil or self.pickSearch:getText() == "" then
            self:choosePicked(1)
        end
        return
    end
    self:choosePicked(1)
end

function FieldQueueMapFrame:onClickPickList(list, section, index)
    self:choosePicked(index)
end

function FieldQueueMapFrame:onDoubleClickPickList(list, section, index)
    self:choosePicked(index)
end

function FieldQueueMapFrame:choosePicked(index)
    local m = (self.pickerMatches or {})[index]
    if m == nil then return end
    if self.pickerRole == "crew" then
        if m.kind == "dump" then
            self:openPicker("dump")
        elseif m.vehicle ~= nil then
            self:toggleCrewMember(m.vehicle)
        end
        return
    end
    if self.pickerRole == "dump" then
        local harvester = self.fqMenu ~= nil and self.fqMenu:getCurrentVehicle() or nil
        local members = FieldQueueMapFrame.crewOf(harvester)
        FieldQueue:setCrew(harvester, m.name, members)
        self:openPicker("crew")
        self:setStatus(string.format(i18n("fq_mapCrewDumpSet", "Unloaders dump at %s"), m.name))
        return
    end
    if self.pickerRole == "vehicle" then
        self:setPickerVisible(false)
        if m.kind == "mappick" then
            self:onClickPickVehicle()   -- arms the next map click
        elseif m.vehicle ~= nil then
            self:choosePickedVehicle(m.vehicle, nil)
        end
        return
    end
    if self.pickerRole == "return" then
        self.chosenReturn = m.kind ~= "none" and m.name or nil
        self:setPickerVisible(false)
        self:applyQueueReturn()
        self:applyEdit()
        self:refreshSettings()
        self:setStatus(self.chosenReturn or i18n("fq_mapReturnNone", "-   no return"))
        return
    end
    if self.pickerRole == "target" then
        self.chosenTarget = m.name
    else
        self.chosenSecond = m.name
        FieldQueueMapFrame.lastSecondByMode[self:currentMode().adMode] = m.name
    end
    self:setPickerVisible(false)
    self:applyEdit()
    self:refreshSettings()
    self:updateMapHotspots()
    self:setStatus(m.name)
end

-- Fill types this vehicle can actually carry. Offering the full game list would mostly offer
-- things the spreader cannot hold.
function FieldQueueMapFrame:availableFillTypes(vehicle)
    local out, seen = {}, {}
    if vehicle == nil or vehicle.getFillUnits == nil then return out end
    local function scan(v)
        if v == nil or v.getFillUnits == nil then return end
        local okUnits, units = pcall(function() return v:getFillUnits() end)
        if not okUnits or units == nil then return end
        for i = 1, #units do
            local okTypes, types = pcall(function() return v:getFillUnitSupportedFillTypes(i) end)
            if okTypes and types ~= nil then
                for idx, supported in pairs(types) do
                    if supported and not seen[idx] then
                        local ft = g_fillTypeManager:getFillTypeByIndex(idx)
                        if ft ~= nil and ft.name ~= nil then
                            seen[idx] = true
                            table.insert(out, { name = ft.name,
                                title = g_fillTypeManager:getFillTypeTitleByIndex(idx) or ft.name })
                        end
                    end
                end
            end
        end
        if v.getAttachedImplements ~= nil then
            for _, impl in ipairs(v:getAttachedImplements()) do
                if impl.object ~= nil then scan(impl.object) end
            end
        end
    end
    scan(vehicle)
    table.sort(out, function(a, b) return a.title < b.title end)
    return out
end

-- Rebuild every selector for the currently selected field. Selections are preserved by VALUE
-- where possible, so cycling the mode does not silently reset the markers already chosen.
function FieldQueueMapFrame:refreshSettings()
    local vehicle = self.fqMenu ~= nil and self.fqMenu:getCurrentVehicle() or nil
    local field = self.selectedField

    if self.modeOption ~= nil and self.modeTexts == nil then
        self.modeTexts = {}
        for _, m in ipairs(FieldQueueMapFrame.MODES) do
            table.insert(self.modeTexts, i18n(m.key, m.fallback))
        end
        self.modeOption:setTexts(self.modeTexts)
        self.modeOption:setState(1)
    end
    local mode = self:currentMode()

    -- Field destination: the resolved candidates first, then every other marker, so a field whose
    -- automatic match is wrong -- or which has none at all -- can still be given one by hand.
    -- With no field selected these rows have nothing to describe. Listing every marker on the map
    -- would show an arbitrary one as if it had been chosen; a single entry also makes the widget
    -- disable itself, which is the right look for a row that is not ready yet.
    local targetNames, seen = {}, {}
    if field ~= nil then
        local markers = FieldQueueFields:getMarkersForField(field.key, vehicle)
        if markers ~= nil then
            for _, mk in ipairs(markers) do
                if not seen[mk.name] then
                    seen[mk.name] = true
                    local how = TIER_TEXT[mk.tier] or "?"
                    if mk.dist ~= nil and mk.dist < math.huge and mk.tier ~= FieldQueueFields.TIER_ON then
                        how = string.format("%s %.0fm", how, mk.dist)
                    end
                    table.insert(targetNames, { name = mk.name,
                        label = string.format("%s  [%s]", mk.name, how) })
                end
            end
        end
        -- Then everything else, ranked: destinations whose NAME carries this field's number first
        -- (that is the map's own convention and beats any distance), then by distance to the field
        -- BOUNDARY rather than its centre -- on a large field the centre can be hundreds of metres
        -- from an entrance sitting right on the edge.
        local rest = {}
        for _, m in ipairs(FieldQueueFields:getMarkerPositions(vehicle)) do
            if not seen[m.name] then
                seen[m.name] = true
                local d = FieldQueueFields:distanceToField(field.key, m.x, m.z, vehicle)
                local named = false
                local n = tonumber(field.name)
                if n ~= nil then
                    for token in tostring(m.name):gmatch("%d+") do
                        if tonumber(token) == n then named = true break end
                    end
                end
                table.insert(rest, { name = m.name, dist = d, named = named })
            end
        end
        table.sort(rest, function(a, b)
            if a.named ~= b.named then return a.named end
            local da, db = a.dist or math.huge, b.dist or math.huge
            if da ~= db then return da < db end
            return a.name < b.name
        end)
        for _, m in ipairs(rest) do
            table.insert(targetNames, { name = m.name,
                label = m.dist ~= nil and string.format("%s  (%.0f m)", m.name, m.dist) or m.name })
        end
    end
    self.targetChoices = targetNames
    self:applyChoices(self.targetOption, targetNames, self.chosenTarget)

    -- Second marker: role and visibility follow the mode.
    local needsSecond = mode.second ~= nil
    local showCrew = not needsSecond and self:showsCrew(vehicle)
    if self.rowSecond ~= nil then self.rowSecond:setVisible(needsSecond or showCrew) end
    if showCrew then
        -- A harvester's crew, in the second row's place (fieldwork has no second destination).
        -- Shown only; "Unloaders" opens the list where it is changed.
        local members, dump = FieldQueueMapFrame.crewOf(vehicle)
        local text = #members == 0 and i18n("fq_mapCrewNone", "none")
            or string.format(i18n("fq_mapCrewSummary", "%d  ->  %s"), #members, dump or "?")
        self.secondChoices = { { name = nil, label = text } }
        self:applyChoices(self.secondOption, self.secondChoices, nil)
        if self.lblSecond ~= nil then
            self.lblSecond:setText(i18n("fq_mapLblCrew", "Unloaders") .. keyHint("FQ_MAP_PICK_CREW", "U"))
        end
    end
    if needsSecond then
        local all = {}
        local fx = field ~= nil and field.dx or nil
        local fz = field ~= nil and field.dz or nil
        for _, m in ipairs(self:allMarkerNames(vehicle, fx, fz)) do
            table.insert(all, { name = m.name,
                label = m.dist ~= nil and string.format("%s  (%.0f m)", m.name, m.dist) or m.name })
        end
        if self.chosenSecond == nil then
            self.chosenSecond = FieldQueueMapFrame.lastSecondByMode[mode.adMode]
        end
        self.secondChoices = all
        self:applyChoices(self.secondOption, all, self.chosenSecond)
        if self.lblSecond ~= nil then
            self.lblSecond:setText(i18n(mode.second.key, mode.second.fallback) .. keyHint("FQ_MAP_PICK_SECOND", "B"))
        end
    end

    -- Return destination, offered for every mode: "-" first, because going home afterwards is
    -- optional and the old menu treated it that way too.
    local returnChoices = { { name = nil, label = "-" } }
    do
        local fx = field ~= nil and field.dx or nil
        local fz = field ~= nil and field.dz or nil
        for _, m in ipairs(self:allMarkerNames(vehicle, fx, fz)) do
            table.insert(returnChoices, { name = m.name, label = m.name })
        end
    end
    self.returnChoices = returnChoices
    self:applyChoices(self.returnOption, returnChoices, self.chosenReturn)

    -- Wait point: where a combine unloader stages until the harvester is actually cutting. Shares
    -- its slot with the fill type, which no mode needs at the same time.
    local needsWait = mode.needsWait == true
    if self.rowWait ~= nil then self.rowWait:setVisible(needsWait) end
    if needsWait then
        local waitChoices = { { name = nil, label = "-" } }
        for _, m in ipairs(self:allMarkerNames(vehicle, nil, nil)) do
            table.insert(waitChoices, { name = m.name, label = m.name })
        end
        self.waitChoices = waitChoices
        self:applyChoices(self.waitOption, waitChoices, self.chosenWait)
        if self.lblWait ~= nil then
            self.lblWait:setText(i18n("fq_mapLblWait", "Wait point"))
        end
    end

    local needsFill = mode.needsFillType == true
    if self.rowFill ~= nil then self.rowFill:setVisible(needsFill) end
    if needsFill then
        local types = self:availableFillTypes(vehicle)
        local choices = {}
        if mode.fillOptional then
            table.insert(choices, { name = nil,
                label = i18n("fq_mapFillKeep", "as set in AutoDrive") })
        end
        for _, t in ipairs(types) do
            table.insert(choices, { name = t.name, label = t.title })
        end
        self.fillChoices = choices
        self:applyChoices(self.fillOption, choices, self.chosenFill)
    end

    -- Crop: only with a sowing machine attached. The first entry leaves the machine as it is set
    -- (and names that crop); the rest are the crops it can sow. Moved up below the last visible
    -- optional row, so plain fieldwork shows it straight under "Return to" instead of after a gap.
    local seeds = FieldQueue.seedChoices(vehicle)
    self.seedRowShown = #seeds > 0
    -- The three slots it can take, top down: rowSecond's, rowFill's and its own, read from the
    -- elements as the XML placed them (normalized units, which setPosition takes). Read before the
    -- row is ever moved, so its own slot is the XML's.
    if (self.seedSlots == nil or #self.seedSlots < 3) and self.rowSecond ~= nil and self.rowFill ~= nil
            and self.rowSeed ~= nil and self.rowSeed.position ~= nil then
        self.seedSlots = { self.rowSecond.position[2], self.rowFill.position[2], self.rowSeed.position[2] }
    end
    if self.rowSeed ~= nil then
        self.rowSeed:setVisible(self.seedRowShown)
        if self.seedRowShown and self.seedSlots ~= nil and #self.seedSlots == 3 then
            local slot = 1
            if needsFill or needsWait then
                slot = 3
            elseif needsSecond or showCrew then
                slot = 2
            end
            local y = self.seedSlots[slot]
            if self.rowSeed.position ~= nil and self.rowSeed.position[2] ~= y then
                self.rowSeed:setPosition(nil, y)
            end
        end
    end
    if self.seedRowShown then
        local current = FieldQueue.selectedSeed(FieldQueue.sowingMachines(vehicle)[1])
        local currentTitle = current or "-"
        for _, c in ipairs(seeds) do
            if c.name == current then currentTitle = c.title end
        end
        local choices = { { name = nil,
            label = string.format(i18n("fq_mapSeedKeep", "as set (%s)"), currentTitle) } }
        for _, c in ipairs(seeds) do
            table.insert(choices, { name = c.name, label = c.title })
        end
        self.seedChoices = choices
        self:applyChoices(self.seedOption, choices, self.chosenSeed)
        if self.lblSeed ~= nil then self.lblSeed:setText(i18n("fq_mapLblSeed", "Crop")) end
    else
        self.seedChoices = nil
    end

    -- Contract: only on a field with a contract of this farm, in a mode Courseplay works. By
    -- default a job ends there at 100 % (FieldQueue:missionUpdate); the row offers the whole field.
    local farm = (vehicle ~= nil and vehicle.getOwnerFarmId ~= nil) and vehicle:getOwnerFarmId()
        or (g_currentMission ~= nil and g_currentMission.getFarmId ~= nil and g_currentMission:getFarmId()) or nil
    local contract = (field ~= nil and not mode.noCourse) and FieldQueue.missionOnField(field.key, farm) or nil
    self.missionRowShown = contract ~= nil
    if self.missionSlotY == nil and self.rowMission ~= nil and self.rowMission.position ~= nil then
        self.missionSlotY = self.rowMission.position[2]
    end
    if self.rowMission ~= nil then
        self.rowMission:setVisible(self.missionRowShown)
        if self.missionRowShown and self.seedSlots ~= nil and #self.seedSlots == 3 and self.missionSlotY ~= nil then
            local firstFree = (needsFill or needsWait) and 3 or ((needsSecond or showCrew) and 2 or 1)
            local slot = self.seedRowShown and firstFree + 1 or firstFree
            local y = ({ self.seedSlots[1], self.seedSlots[2], self.seedSlots[3], self.missionSlotY })[slot]
            if y ~= nil and self.rowMission.position ~= nil and self.rowMission.position[2] ~= y then
                self.rowMission:setPosition(nil, y)
            end
        end
    end
    if self.missionRowShown then
        self.missionChoices = {
            { name = nil,    label = i18n("fq_mapMissionStop", "stop at 100 %") },
            { name = "full", label = i18n("fq_mapMissionFull", "work the whole field") },
        }
        self:applyChoices(self.missionOption, self.missionChoices, self.chosenMission)
        if self.lblMission ~= nil then
            local finished = contract.getIsFinished ~= nil and contract:getIsFinished()
            self.lblMission:setText(finished and i18n("fq_mapLblMissionDone", "Contract (done)")
                or string.format(i18n("fq_mapLblMission", "Contract (%d %%)"),
                    math.floor((tonumber(contract.completion) or 0) * 100 + 0.5)))
        end
    else
        self.missionChoices = nil
    end

    -- Course: what this vehicle drives here by default first (FieldQueueCourses:defaultFor) -- its
    -- own width, or for a pickup the swather's course -- so a field is never queued with another
    -- machine's course by accident. It used to preselect the first stored variant, the widest: a
    -- maize chopper got the swather's 13.7 m courses (2026-11-01). Every other stored width stays on
    -- offer, marked, because the choice can be deliberate.
    --
    -- "Generate" is a distinct choice from any stored variant, including one at this very width:
    -- picking it must produce a FRESH course (what you need after changing headland count, row
    -- direction or work width in Courseplay), so it is never resolved back to the stored one.
    local courseChoices = {}
    if field ~= nil then
        local width = FieldQueueCourses.getWorkWidth(vehicle)
        local _, default = FieldQueueCourses:defaultFor(field.key, vehicle)
        local own = width ~= nil and FieldQueueCourses:get(field.key, width) or nil
        local function label(e)
            local key, fallback = "fq_mapCourseOther", "%.1f m  (%s) - other width"
            if e.origin == "courseplay" then
                -- One of the player's own Courseplay courses, by its folder and name.
                if width == nil or FieldQueueMapFrame.sameWidth(e.workWidth, width) then
                    return string.format(i18n("fq_mapCourseCp", "CP: %s  (%.1f m)"), tostring(e.path), e.workWidth)
                end
                return string.format(i18n("fq_mapCourseCpOther", "CP: %s  (%.1f m) - other width"),
                    tostring(e.path), e.workWidth)
            elseif e.windrower then
                key, fallback = "fq_mapCourseSwather", "%.1f m  (%s) - swather"
            elseif e == own or width == nil then
                return string.format("%.1f m  (%s)", e.workWidth, tostring(e.vehicleName))
            end
            return string.format(i18n(key, fallback), e.workWidth, tostring(e.vehicleName))
        end
        -- A stored variant is chosen by its width, a Courseplay course by its key ("cp:<path>").
        local function choiceName(e)
            return e.origin == "courseplay" and e.libKey or e.workWidth
        end
        if default ~= nil then
            table.insert(courseChoices, { name = choiceName(default), label = label(default) })
        elseif width ~= nil then
            table.insert(courseChoices, { name = FieldQueueMapFrame.GENERATE,
                label = string.format(i18n("fq_mapCourseGenerate", "generate at %.1f m"), width) })
        end
        for _, e in ipairs(FieldQueueCourses:getVariants(field.key)) do
            if e ~= default then
                table.insert(courseChoices, { name = choiceName(e), label = label(e) })
            end
        end
        -- The course the vehicle is holding, if any: a course fixed by hand in Courseplay's
        -- editor gets into the library this way, from the page where the field is chosen. Filed
        -- when Add is pressed, not now -- Add is the commit point.
        local held = FieldQueueCourses.vehicleLoadedCourse(vehicle)
        if held ~= nil then
            local heldWidth = held.workWidth
            if heldWidth == nil or heldWidth <= 0 then heldWidth = width end
            table.insert(courseChoices, {
                name = FieldQueueMapFrame.FROM_VEHICLE,
                label = string.format(i18n("fq_mapCourseFromVehicle", "vehicle's loaded course (%.1f m)"),
                    heldWidth or 0),
            })
        end
        if own ~= nil then
            table.insert(courseChoices, { name = FieldQueueMapFrame.GENERATE,
                label = string.format(i18n("fq_mapCourseRegenerate", "regenerate at %.1f m"), width) })
        elseif default ~= nil and width ~= nil then
            -- A pickup defaulting to the swather's course can still have one of its own made.
            table.insert(courseChoices, { name = FieldQueueMapFrame.GENERATE,
                label = string.format(i18n("fq_mapCourseGenerate", "generate at %.1f m"), width) })
        elseif width == nil then
            table.insert(courseChoices, { name = FieldQueueMapFrame.GENERATE,
                label = i18n("fq_mapCourseGenerateNoWidth", "generate") })
        end
    end
    if mode.noCourse then
        -- One entry, which also greys the row out: nothing to choose for this mode.
        courseChoices = { { name = nil, label = i18n("fq_mapCourseNotNeeded", "not needed") } }
    end
    self.courseChoices = courseChoices
    self:applyChoices(self.courseOption, courseChoices, self.chosenCourseWidth)

    if self.lblMode ~= nil then self.lblMode:setText(i18n("fq_mapLblMode", "Mode")) end
    if self.lblTarget ~= nil then
        self.lblTarget:setText(i18n("fq_mapLblTarget", "Field destination") .. keyHint("FQ_MAP_PICK_TARGET", "V"))
    end
    if self.lblFill ~= nil then self.lblFill:setText(i18n("fq_mapLblFill", "Fill type")) end
    if self.lblCourse ~= nil then self.lblCourse:setText(i18n("fq_mapLblCourse", "Course")) end
    if self.lblReturn ~= nil then
        self.lblReturn:setText(i18n("fq_mapLblReturn", "Return at the end") .. keyHint("FQ_MAP_PICK_RETURN", "R"))
    end
end

-- Push labels into a selector, keeping the previously chosen value selected if it still exists.
function FieldQueueMapFrame:applyChoices(option, choices, previous)
    if option == nil then return end
    local labels, state = {}, 1
    for i, c in ipairs(choices) do
        table.insert(labels, c.label)
        if previous ~= nil and (c.name == previous or FieldQueueMapFrame.sameWidth(c.name, previous)) then
            state = i
        end
    end
    if #labels == 0 then labels = { "-" } end
    option:setTexts(labels)
    option:setState(math.min(state, #labels))
end

function FieldQueueMapFrame:readSettings()
    local function pick(option, choices)
        if option == nil or choices == nil or #choices == 0 then return nil end
        local c = choices[option:getState()]
        return c ~= nil and c.name or nil
    end
    self.chosenTarget      = pick(self.targetOption, self.targetChoices)
    self.chosenSecond      = pick(self.secondOption, self.secondChoices)
    self.chosenFill        = pick(self.fillOption,   self.fillChoices)
    self.chosenCourseWidth = pick(self.courseOption, self.courseChoices)
    self.chosenReturn      = pick(self.returnOption, self.returnChoices)
    self.chosenWait        = pick(self.waitOption,   self.waitChoices)

    local previousSeed = self.chosenSeed
    if self.seedRowShown then
        self.chosenSeed = pick(self.seedOption, self.seedChoices)
    end
    if self.missionRowShown then
        self.chosenMission = pick(self.missionOption, self.missionChoices)
    end
    -- Realistic Seeder sells seed per crop ("SEEDS_WHEAT") and locks the seeder to whatever crop is
    -- in the hopper, so a refill must load the crop's own seed. A newly picked crop brings its seed
    -- along in the fill type row, when that row offers it -- one choice instead of two that can
    -- contradict each other. Without Realistic Seeder there is no such fill type and nothing moves.
    if self.chosenSeed ~= nil and self.chosenSeed ~= previousSeed and self.fillChoices ~= nil then
        local seedFill = "SEEDS_" .. self.chosenSeed
        for _, c in ipairs(self.fillChoices) do
            if c.name == seedFill then
                self.chosenFill = seedFill
                break
            end
        end
    end
end

-- The crop to store on a job: only when the vehicle has a sowing machine to apply it to. A crop
-- chosen for another vehicle's seeder must not travel into the queue of one without a seeder.
function FieldQueueMapFrame:effectiveSeed()
    if not self.seedRowShown then return nil end
    return self.chosenSeed
end

-- A crop's display name ("Wheat"), from the fruit type name the job stores ("WHEAT").
function FieldQueueMapFrame.seedTitle(name)
    if name == nil or name == "" or g_fruitTypeManager == nil then return nil end
    local fruit = g_fruitTypeManager:getFruitTypeByName(name)
    if fruit == nil then return name end
    local fillType = g_fruitTypeManager:getFillTypeByFruitTypeIndex(fruit.index)
    return (fillType ~= nil and fillType.title) or name
end

function FieldQueueMapFrame:onSettingChanged()
    self:readSettings()
    self:applyQueueReturn()
    self:applyEdit()
    -- The mode row changes which other rows exist, so a change anywhere rebuilds them all. An
    -- edited entry also changes its line in the list, so then the whole panel.
    if self.editIndex ~= nil then
        self:refreshPanel()
        if self.queueList ~= nil then self.queueList:setSelectedIndex(self.editIndex) end
    else
        self:refreshSettings()
    end
    -- ...and the map pins follow the selectors. Without this they only moved when a field was
    -- clicked again, so cycling the destination left the pin sitting on the previous one.
    self:updateMapHotspots()
    if self.fqMenu ~= nil then self.fqMenu:updateButtonsPanel(self) end
end

function FieldQueueMapFrame:refreshPanel()
    local vehicle = self.fqMenu ~= nil and self.fqMenu:getCurrentVehicle() or nil
    local field   = self.selectedField
    self:applyQueueReturn()   -- entries added, moved or removed: the return stays on the last

    local function set(el, txt)
        if el ~= nil then el:setText(txt or "") end
    end

    -- Which vehicle this page acts for. Shown always: the menu can be opened on foot, and course
    -- work needs a vehicle for its work width, so an empty value here explains a lot.
    if vehicle ~= nil then
        local width = FieldQueueCourses.getWorkWidth(vehicle)
        set(self.valVehicle, string.format("%s%s", vehicle:getName(),
            width ~= nil and string.format("  (%.1f m)", width) or "  (no work width)"))
        -- What its queue is doing, in words. The footer's label names a number; this names the
        -- field, the phase and -- when it stopped by itself -- why.
        local liveQ = FieldQueue.queues ~= nil and FieldQueue.queues[vehicle] or nil
        local kind, text = FieldQueue:describeQueue(vehicle, liveQ)
        set(self.valStatus, kind == "idle" and "" or text)
    else
        set(self.valVehicle, "-")
        set(self.valStatus, "")
    end

    if field == nil then
        set(self.valField, "-")
        set(self.hint, g_i18n:hasText("fq_mapHintPick") and g_i18n:getText("fq_mapHintPick")
            or "Click a field on the map to select it.")
    else
        -- Size matters more than any of the debug numbers that used to sit at the bottom of this
        -- panel: it is what tells you whether queueing this field costs five minutes or an hour.
        set(self.valField, string.format("%s %s   %.1f ha%s",
            field.kind == "custom" and "Custom" or "Field",
            FieldQueueMapFrame.fieldName(field.key, nil),
            field.areaHa or 0,
            field.isOwned and "" or "   (not owned)"))


        -- Deliberately blank once a field is selected. The anchor coordinates that used to live
        -- here were debug output; fqFields still prints them for when they are actually wanted.
        set(self.hint, "")
    end

    -- The queue is independent of which field happens to be selected, so it is rebuilt every time
    -- rather than only inside the "a field is selected" branch.
    -- When the draft mirrors the vehicle's live queue, mark the job it is at: "Continue (2/3)" in
    -- the footer names a number, this names the field.
    local live = (vehicle ~= nil and FieldQueue.queues ~= nil) and FieldQueue.queues[vehicle] or nil
    local mirrors = live ~= nil and live.jobs ~= nil and (live.isRunning or live.resumable)
        and #live.jobs == #self.queue
    self.queueRows = {}
    for i, job in ipairs(self.queue) do
        local mark = (mirrors and i == (live.currentJobIndex or 1)) and "> " or ""
        local f = FieldQueueFields:getField(job.fieldKey, vehicle)
        local name = f ~= nil and FieldQueueMapFrame.fieldName(job.fieldKey, vehicle) or job.fieldKey
        local area = f ~= nil and string.format("  %.1f ha", f.areaHa or 0) or ""
        -- The mode is shown per row because a queue may legitimately mix them, and "field 15"
        -- twice with different modes is otherwise indistinguishable.
        local modeLabel = ""
        for _, list in ipairs({ FieldQueueMapFrame.MODES, FieldQueueMapFrame.RETIRED_MODES }) do
            for _, m in ipairs(list) do
                if m.adMode == (job.adMode or 1) then
                    modeLabel = "  " .. i18n(m.key, m.fallback)
                end
            end
        end
        -- The course width it will drive: a queue loaded from another machine showed nothing of the
        -- kind, so a chopper set out on the swather's courses without a hint (2026-11-01).
        local widthLabel = ""
        if not FieldQueueMapFrame.modeOf(job.adMode).noCourse then
            local cpRow = i18n("fq_mapRowCp", "%.1f m CP")
            if job.cpCourse ~= nil then
                widthLabel = "  " .. string.format(cpRow, job.courseWidth or 0)
            elseif job.courseWidth == FieldQueueMapFrame.GENERATE then
                widthLabel = "  " .. i18n("fq_mapRowNewCourse", "new course")
            elseif type(job.courseWidth) == "number" then
                widthLabel = string.format("  %.1f m", job.courseWidth)
            else
                local w, e = FieldQueueCourses:defaultFor(job.fieldKey, vehicle)
                if e ~= nil and e.origin == "courseplay" then
                    widthLabel = "  " .. string.format(cpRow, w)
                elseif w ~= nil then
                    widthLabel = string.format("  %.1f m", w)
                end
            end
        end
        -- The crop, when one is set: a sowing round mixes crops, and the list is where you check it.
        local seed = FieldQueueMapFrame.seedTitle(job.seedFruit)
        local seedLabel = seed ~= nil and ("  " .. seed) or ""
        -- Only the exception is named: on a contract field the default is to stop at 100 %.
        if job.missionFull then seedLabel = seedLabel .. "  " .. i18n("fq_mapRowMissionFull", "whole field") end
        table.insert(self.queueRows,
            string.format("%s%d.  %s%s%s%s%s", mark, i, tostring(name), area, modeLabel, widthLabel, seedLabel))
    end
    if #self.queueRows == 0 then
        table.insert(self.queueRows, "empty - select a field and press Add")
    end

    if self.queueList ~= nil then self.queueList:reloadData() end

    -- The selectors are per-field, so they rebuild with the panel.
    self:refreshSettings()

    -- setStatus writes the hint directly, so restore it after a refresh clears it.
    if self.status ~= nil and self.status ~= "" and self.hint ~= nil then
        self.hint:setText(self.status)
    end
end
