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

FieldQueueMapFrame.MODES = {
    { adMode = 1, key = "fq_modeSimple",    fallback = "Fieldwork" },
    { adMode = 2, key = "fq_modeLadewagen", fallback = "Forage wagon",
      second = { key = "fq_mapRoleUnload", fallback = "Unload at" } },
    { adMode = 4, key = "fq_modeDuengen",   fallback = "Fertilize",
      second = { key = "fq_mapRoleFillup", fallback = "Refill at" }, needsFillType = true },
    { adMode = 5, key = "fq_modeUnloader",  fallback = "Combine unloader",
      second = { key = "fq_mapRoleDump",   fallback = "Dump at" }, needsWait = true },
    { adMode = 3, key = "fq_modeSupplier",  fallback = "Supplier",
      second = { key = "fq_mapRoleSource", fallback = "Load at" } },
}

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

    -- The queue being built here: an ordered list of field KEYS, not names and not jobs. Keys
    -- survive save/load and are resolved to an AutoDrive marker and a course only at start time,
    -- so swapping the vehicle or regenerating a course does not invalidate the plan.
    self.queue      = {}
    self.queueIndex = 1
    self:setupMenuButtons()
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
            if self.fqMenu ~= nil then self.fqMenu:exitMenu() end
        end,
    }
    self.btnAdd = {
        inputAction = InputAction.MENU_EXTRA_1,
        text = txt("fq_mapBtnAdd", "Add field"),
        callback = function() self:onClickAddField() end,
    }
    self.btnRemove = {
        inputAction = InputAction.MENU_EXTRA_2,
        text = txt("fq_mapBtnRemove", "Remove"),
        callback = function() self:onClickRemoveField() end,
    }
    self.btnStart = {
        inputAction = InputAction.MENU_ACCEPT,
        text = txt("fq_mapBtnStart", "Start queue"),
        callback = function() self:onClickStartQueue() end,
    }
    self.btnStop = {
        inputAction = InputAction.MENU_ACCEPT,
        text = txt("fq_mapBtnStop", "Stop queue"),
        callback = function() self:onClickStopQueue() end,
    }
    self.btnPick = {
        inputAction = InputAction.MENU_EXTRA_2,
        text = txt("fq_mapBtnPick", "Pick on map"),
        callback = function() self:onClickPick() end,
    }
    self.btnPickCancel = {
        inputAction = InputAction.MENU_CANCEL,
        text = txt("fq_mapBtnPickCancel", "Cancel picking"),
        callback = function() self:cancelPicking() end,
    }
end

-- Whether the vehicle this page is acting for is currently running a queue. Drives whether the
-- footer offers Start or Stop, so the menu can stop a job it started on a vehicle the player is
-- not sitting in -- which was previously only possible from the console.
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
    -- Only offer what is actually possible right now: a footer full of actions that do nothing is
    -- worse than a short one. While a queue runs, Stop replaces Start rather than sitting beside
    -- it, since starting again is not a thing you can do to a running queue.
    if self:isQueueRunning() then
        table.insert(buttons, self.btnStop)
        return buttons
    end
    -- While picking, the footer shows only the way out of it. Leaving Add and Start sitting there
    -- invites pressing one mid-pick and wondering why the map click did something else.
    if self.picking ~= nil then
        table.insert(buttons, self.btnPickCancel)
        table.insert(buttons, self.btnPick)
        return buttons
    end
    if self.selectedField ~= nil then
        table.insert(buttons, self.btnAdd)
        table.insert(buttons, self.btnPick)
    end
    if #self.queue > 0 then
        table.insert(buttons, self.btnRemove)
        table.insert(buttons, self.btnStart)
    end
    return buttons
end

--------------------------------------------------------
-- List data source
--------------------------------------------------------

function FieldQueueMapFrame:getNumberOfItemsInSection(list, section)
    if list == self.queueList then return #self.queueRows end
    return 0
end

function FieldQueueMapFrame:populateCellForItemInSection(list, section, index, cell)
    local text = self.queueRows[index]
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

    -- Rebuild from live data every time the page opens: AD markers can be created, custom fields
    -- drawn and courses generated while the menu is closed, and a stale catalogue would silently
    -- present yesterday's world.
    FieldQueueFields:invalidate()

    local vehicle = self.fqMenu ~= nil and self.fqMenu:getCurrentVehicle() or nil
    FieldQueueFields:getFields(vehicle)
    FieldQueueFields:resolveMarkers(vehicle)

    -- Bind the lists once the elements exist. reloadData in refreshPanel does the rest.
    if self.queueList ~= nil then self.queueList:setDataSource(self) end

    self:setStaticLabels()
    self:refreshPanel()
end

-- Reordering is on keys rather than footer buttons: the footer is already carrying Back, Add,
-- Remove and Start, and up/down is a per-row nudge you repeat, which suits a key better than a
-- button you have to aim at.
function FieldQueueMapFrame:keyEvent(unicode, sym, modifier, isDown)
    if isDown and #self.queue > 1 then
        if sym == Input.KEY_pageup then
            self:moveQueueEntry(-1)
            return
        elseif sym == Input.KEY_pagedown then
            self:moveQueueEntry(1)
            return
        end
    end
    FieldQueueMapFrame:superClass().keyEvent(self, unicode, sym, modifier, isDown)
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
end

--------------------------------------------------------
-- Map interaction
--------------------------------------------------------

function FieldQueueMapFrame:onClickMap(element, worldX, worldZ)
    -- While a destination row is armed the click means "that one", not "select this field".
    if self:applyPick(worldX, worldZ) then return true end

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
    if hotspot == nil or hotspot.worldX == nil or hotspot.worldZ == nil then return false end
    -- Clicking an icon while picking is the most natural way to choose a destination, so it feeds
    -- the same path as a click on open map.
    if self:applyPick(hotspot.worldX, hotspot.worldZ) then return true end
    local vehicle = self.fqMenu ~= nil and self.fqMenu:getCurrentVehicle() or nil
    local field = FieldQueueFields:getFieldAtWorldPosition(hotspot.worldX, hotspot.worldZ, vehicle)
    FieldQueue.vlog(string.format("[FieldQueue] hotspot click: x=%.1f z=%.1f -> %s",
        hotspot.worldX, hotspot.worldZ, field ~= nil and field.key or "no field (selection kept)"))
    if field == nil then return false end
    self:selectField(field)
    return true
end

function FieldQueueMapFrame:onDrawPostIngameMap(element, ingameMap)
    -- Selection is currently shown in the panel only. Drawing the field outline on the map goes
    -- here once this shell is confirmed working -- deliberately not bundled in, so that a failure
    -- to open the menu cannot be confused with a failure to draw on it.
end

function FieldQueueMapFrame:selectField(field)
    self.selectedField = field
    self:refreshPanel()
    -- The footer offers Add only when something is selected, so it has to be rebuilt here.
    if self.fqMenu ~= nil then self.fqMenu:updateButtonsPanel(self) end
end

function FieldQueueMapFrame:onClickQueueList(list, section, index)
    self.queueIndex = index or 1
end

--------------------------------------------------------
-- Building the queue
--------------------------------------------------------

function FieldQueueMapFrame:onClickAddField()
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
    if mode.second ~= nil and self.chosenSecond == nil then
        self:setStatus(i18n(mode.second.key, mode.second.fallback) .. " is required for this mode")
        return
    end
    if mode.needsFillType and self.chosenFill == nil then
        self:setStatus("Pick a fill type for this mode")
        return
    end

    -- Store the whole job, not just the field: with per-mode markers a queue entry is a decision,
    -- and re-deriving it later from the field alone would lose the choices made here.
    table.insert(self.queue, {
        fieldKey     = field.key,
        adMode       = mode.adMode,
        adTargetName = self.chosenTarget,
        adSecondName = self.chosenSecond,
        fillTypeName = self.chosenFill,
        courseWidth  = self.chosenCourseWidth,
    })
    self.queueIndex = #self.queue
    self:setStatus(string.format("Added %s  (%d in queue)", field.name, #self.queue))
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
    self.queue[from], self.queue[to] = self.queue[to], self.queue[from]
    self.queueIndex = to
    self:refreshPanel()
    if self.queueList ~= nil then self.queueList:setSelectedIndex(to) end
end

function FieldQueueMapFrame:onClickRemoveField()
    if #self.queue == 0 then return end
    local ix = math.min(math.max(self.queueIndex or 1, 1), #self.queue)
    table.remove(self.queue, ix)
    self.queueIndex = math.min(ix, math.max(#self.queue, 1))
    self:setStatus(string.format("%d in queue", #self.queue))
    self:refreshPanel()
    if self.fqMenu ~= nil then self.fqMenu:updateButtonsPanel(self) end
end

function FieldQueueMapFrame:setStatus(text)
    self.status = text
    if self.hint ~= nil then self.hint:setText(text or "") end
end

--------------------------------------------------------
-- Starting: resolve markers, ensure courses, hand to the queue runner
--------------------------------------------------------

-- Courses are generated one field at a time and generation is asynchronous, so starting is a
-- chain rather than a function: walk the queue, generate whatever the library is missing for this
-- vehicle's work width, and only build jobs once every field has a course. Doing it the other way
-- -- starting first and generating on demand -- is what makes a queue fail forty minutes in.
function FieldQueueMapFrame:onClickStartQueue()
    local vehicle = self.fqMenu ~= nil and self.fqMenu:getCurrentVehicle() or nil
    if vehicle == nil then
        self:setStatus("No working vehicle - get in one, or pick one first")
        return
    end
    if #self.queue == 0 then return end

    local width = FieldQueueCourses.getWorkWidth(vehicle)
    if width == nil then
        self:setStatus("This vehicle has no Courseplay work width")
        return
    end

    -- A job may have been queued against a specific stored variant (the swather's wider course for
    -- a pickup header, say), so only fields left on "generate" need generating, and then at the
    -- vehicle's own width.
    local missing = {}
    for _, job in ipairs(self.queue) do
        if job.courseWidth == FieldQueueMapFrame.GENERATE then
            -- Explicitly asked for a fresh course: drop the stored one so generation cannot be
            -- skipped, and so the new course replaces it in the library rather than sitting beside
            -- it as a duplicate key.
            FieldQueueCourses:remove(FieldQueueCourses.libKey(job.fieldKey, width))
            table.insert(missing, job.fieldKey)
        elseif FieldQueueCourses:get(job.fieldKey, job.courseWidth or width) == nil then
            table.insert(missing, job.fieldKey)
        end
    end

    if #missing == 0 then
        self:buildAndStart(vehicle, width)
        return
    end

    self:setStatus(string.format("Generating %d course(s) at %.1f m...", #missing, width))
    local pending = #missing
    local failed = {}
    for _, key in ipairs(missing) do
        FieldQueueCourses:generate(key, vehicle, function(entry, err)
            pending = pending - 1
            if entry == nil then table.insert(failed, key .. ": " .. tostring(err)) end
            self:setStatus(string.format("Generating... %d left", pending))
            if pending == 0 then
                if #failed > 0 then
                    -- Refuse to start a partial queue: a field silently skipped is worse than a
                    -- queue that did not start, because nobody is watching once it is running.
                    self:setStatus("Could not generate: " .. failed[1])
                    FieldQueue.vlog("[FieldQueue] Queue start aborted, failures: "
                        .. table.concat(failed, " | "))
                else
                    self:buildAndStart(vehicle, width)
                end
                self:refreshPanel()
            end
        end)
    end
end

-- Turn field keys into jobs in the shape FieldQueue already runs.
--
-- Deliberately no change to the queue runner or its job format: the state machine and its CP/AD
-- handoffs are the hard-won part of this mod. The generated course is published into
-- FieldQueue.courses under a synthetic name, which loadCpCourseForJob already understands and
-- which reaches the vehicle through setFieldWorkCourse -- the same route that syncs it in
-- multiplayer.
function FieldQueueMapFrame:buildAndStart(vehicle, width)
    local jobs = {}
    for _, job in ipairs(self.queue) do
        local key = job.fieldKey
        local field = FieldQueueFields:getField(key, vehicle)
        -- A job set to regenerate has just been generated at the vehicle's width above.
        local jobWidth = job.courseWidth
        if jobWidth == nil or jobWidth == FieldQueueMapFrame.GENERATE then jobWidth = width end
        local entry = FieldQueueCourses:get(key, jobWidth)

        -- The destination chosen when the job was queued wins. Only fall back to the automatic
        -- match if none was chosen, so a hand-picked marker is never quietly overruled.
        local targetName = job.adTargetName
        if targetName == nil then
            local marker = FieldQueueFields:getBestMarkerForField(key, vehicle)
            targetName = marker ~= nil and marker.name or nil
        end

        if field == nil or entry == nil then
            self:setStatus("Internal error: " .. tostring(key) .. " has no field or course")
            return
        end
        if targetName == nil then
            self:setStatus(string.format("%s has no AutoDrive destination - pick one first",
                field.name))
            return
        end

        local courseName = entry.libKey
        FieldQueue.courses[courseName] = entry.course

        table.insert(jobs, {
            adTargetName = targetName,
            cpCourseName = courseName,
            adMode       = job.adMode or 1,
            adSecondName = job.adSecondName,
            fillTypeName = job.fillTypeName,
            adWaitName   = job.adWaitName,
            fieldKey     = key,        -- kept so a saved queue can be rebuilt from fields later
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
        return FieldQueue:startQueueFromJobs(vehicle, jobs)
    end)
    if not ok then
        print("[FieldQueue] ERROR starting the queue: " .. tostring(err))
        self:setStatus("Could not start: see log")
        return
    end

    if self.fqMenu ~= nil then self.fqMenu:exitMenu() end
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
-- Picking a destination on the map
--------------------------------------------------------

-- Cycling a selector is fine for five modes and hopeless for 250 destinations. The map already
-- shows where every destination is, so the natural way to choose one is to point at it: arm a row,
-- click near the destination, done. The click does not have to be accurate -- the nearest
-- destination within range wins -- because pixel-hunting a small icon is its own annoyance.
function FieldQueueMapFrame:pickTargets()
    local mode = self:currentMode()
    local list = { { row = "target", label = i18n("fq_mapLblTarget", "Field destination") } }
    if mode.second ~= nil then
        table.insert(list, { row = "second", label = i18n(mode.second.key, mode.second.fallback) })
    end
    return list
end

function FieldQueueMapFrame:onClickPick()
    local targets = self:pickTargets()
    if #targets == 0 then return end
    -- Repeated presses walk through the rows that can be picked, so one button serves every mode.
    local ix = (self.pickingIndex or 0) + 1
    if ix > #targets then
        self:cancelPicking()
        return
    end
    self.pickingIndex = ix
    self.picking = targets[ix].row
    self:setStatus(string.format(i18n("fq_mapPickHint", "Click the map near: %s"), targets[ix].label))
    if self.fqMenu ~= nil then self.fqMenu:updateButtonsPanel(self) end
end

function FieldQueueMapFrame:cancelPicking()
    self.picking = nil
    self.pickingIndex = nil
    self:setStatus("")
    if self.fqMenu ~= nil then self.fqMenu:updateButtonsPanel(self) end
end

-- Assign the destination nearest the click to the armed row. Returns true when it consumed the
-- click, so the map handler knows not to treat it as a field selection as well.
function FieldQueueMapFrame:applyPick(worldX, worldZ)
    if self.picking == nil then return false end
    local vehicle = self.fqMenu ~= nil and self.fqMenu:getCurrentVehicle() or nil
    local marker, dist = FieldQueueFields:getNearestMarker(worldX, worldZ, vehicle, 200)
    if marker == nil then
        self:setStatus(i18n("fq_mapPickNone", "No destination near there - try closer to one"))
        return true
    end

    if self.picking == "target" then
        self.chosenTarget = marker.name
    else
        self.chosenSecond = marker.name
    end
    self:setStatus(string.format("%s  (%.0f m)", marker.name, dist))

    -- Move straight on to the next row that needs a destination, so setting up a two-marker mode
    -- is two clicks rather than two clicks and two button presses.
    local targets = self:pickTargets()
    if (self.pickingIndex or 1) < #targets then
        self.pickingIndex = self.pickingIndex + 1
        self.picking = targets[self.pickingIndex].row
        self:setStatus(string.format(i18n("fq_mapPickHint", "Click the map near: %s"),
            targets[self.pickingIndex].label))
    else
        self.picking = nil
        self.pickingIndex = nil
    end

    self:refreshSettings()
    if self.fqMenu ~= nil then self.fqMenu:updateButtonsPanel(self) end
    return true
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
        -- Then every other destination, nearest the field first, so a field whose automatic match
        -- is wrong -- or which has none at all -- can still be given one without cycling far.
        for _, m in ipairs(self:allMarkerNames(vehicle, field.dx, field.dz)) do
            if not seen[m.name] then
                seen[m.name] = true
                table.insert(targetNames, { name = m.name,
                    label = m.dist ~= nil and string.format("%s  (%.0f m)", m.name, m.dist) or m.name })
            end
        end
    end
    self.targetChoices = targetNames
    self:applyChoices(self.targetOption, targetNames, self.chosenTarget)

    -- Second marker: role and visibility follow the mode.
    local needsSecond = mode.second ~= nil
    if self.rowSecond ~= nil then self.rowSecond:setVisible(needsSecond) end
    if needsSecond then
        local all = {}
        local fx = field ~= nil and field.dx or nil
        local fz = field ~= nil and field.dz or nil
        for _, m in ipairs(self:allMarkerNames(vehicle, fx, fz)) do
            table.insert(all, { name = m.name,
                label = m.dist ~= nil and string.format("%s  (%.0f m)", m.name, m.dist) or m.name })
        end
        self.secondChoices = all
        self:applyChoices(self.secondOption, all, self.chosenSecond)
        if self.lblSecond ~= nil then
            self.lblSecond:setText(i18n(mode.second.key, mode.second.fallback))
        end
    end

    local needsFill = mode.needsFillType == true
    if self.rowFill ~= nil then self.rowFill:setVisible(needsFill) end
    if needsFill then
        local types = self:availableFillTypes(vehicle)
        local choices = {}
        for _, t in ipairs(types) do
            table.insert(choices, { name = t.name, label = t.title })
        end
        self.fillChoices = choices
        self:applyChoices(self.fillOption, choices, self.chosenFill)
    end

    -- Course: the stored variants, plus generating a new one at the vehicle's current width. The
    -- variant list is what makes the pickup-header case reachable -- a forage harvester can pick
    -- the swather's wider course instead of one generated for its own narrow pickup.
    local courseChoices = {}
    if field ~= nil then
        for _, e in ipairs(FieldQueueCourses:getVariants(field.key)) do
            table.insert(courseChoices, {
                name = e.workWidth,
                label = string.format("%.1f m  (%s)", e.workWidth, e.vehicleName),
            })
        end
    end
    if field ~= nil then
        -- "Generate" is a distinct choice from any stored variant, including one at this very
        -- width: picking it must produce a FRESH course. Previously it resolved back to whatever
        -- was stored at the vehicle's width, so a field that already had a course could never be
        -- regenerated -- which is exactly what you need after changing headland count, row
        -- direction or work width in Courseplay.
        local width = FieldQueueCourses.getWorkWidth(vehicle)
        local exists = width ~= nil and FieldQueueCourses:get(field.key, width) ~= nil
        table.insert(courseChoices, {
            name = FieldQueueMapFrame.GENERATE,
            label = width ~= nil
                and string.format("%s %.1f m", exists and "regenerate at" or "generate at", width)
                or "generate",
        })
    end
    self.courseChoices = courseChoices
    self:applyChoices(self.courseOption, courseChoices, self.chosenCourseWidth)

    if self.lblMode ~= nil then self.lblMode:setText(i18n("fq_mapLblMode", "Mode")) end
    if self.lblTarget ~= nil then self.lblTarget:setText(i18n("fq_mapLblTarget", "Field destination")) end
    if self.lblFill ~= nil then self.lblFill:setText(i18n("fq_mapLblFill", "Fill type")) end
    if self.lblCourse ~= nil then self.lblCourse:setText(i18n("fq_mapLblCourse", "Course")) end
end

-- Push labels into a selector, keeping the previously chosen value selected if it still exists.
function FieldQueueMapFrame:applyChoices(option, choices, previous)
    if option == nil then return end
    local labels, state = {}, 1
    for i, c in ipairs(choices) do
        table.insert(labels, c.label)
        if previous ~= nil and c.name == previous then state = i end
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
end

function FieldQueueMapFrame:onSettingChanged()
    self:readSettings()
    -- The mode row changes which other rows exist, so a change anywhere rebuilds them all.
    self:refreshSettings()
end

function FieldQueueMapFrame:refreshPanel()
    local vehicle = self.fqMenu ~= nil and self.fqMenu:getCurrentVehicle() or nil
    local field   = self.selectedField

    local function set(el, txt)
        if el ~= nil then el:setText(txt or "") end
    end

    -- Which vehicle this page acts for. Shown always: the menu can be opened on foot, and course
    -- work needs a vehicle for its work width, so an empty value here explains a lot.
    if vehicle ~= nil then
        local width = FieldQueueCourses.getWorkWidth(vehicle)
        set(self.valVehicle, string.format("%s%s", vehicle:getName(),
            width ~= nil and string.format("  (%.1f m)", width) or "  (no work width)"))
    else
        set(self.valVehicle, "-")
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
            tostring(field.name),
            field.areaHa or 0,
            field.isOwned and "" or "   (not owned)"))


        -- Deliberately blank once a field is selected. The anchor coordinates that used to live
        -- here were debug output; fqFields still prints them for when they are actually wanted.
        set(self.hint, "")
    end

    -- The queue is independent of which field happens to be selected, so it is rebuilt every time
    -- rather than only inside the "a field is selected" branch.
    self.queueRows = {}
    for i, job in ipairs(self.queue) do
        local f = FieldQueueFields:getField(job.fieldKey, vehicle)
        local name = f ~= nil and f.name or job.fieldKey
        local area = f ~= nil and string.format("  %.1f ha", f.areaHa or 0) or ""
        -- The mode is shown per row because a queue may legitimately mix them, and "field 15"
        -- twice with different modes is otherwise indistinguishable.
        local modeLabel = ""
        for _, m in ipairs(FieldQueueMapFrame.MODES) do
            if m.adMode == (job.adMode or 1) then
                modeLabel = "  " .. i18n(m.key, m.fallback)
            end
        end
        table.insert(self.queueRows,
            string.format("%d.  %s%s%s", i, tostring(name), area, modeLabel))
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
