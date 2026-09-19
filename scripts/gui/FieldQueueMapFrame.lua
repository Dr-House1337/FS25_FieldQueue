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

-- The queue being BUILT, per vehicle. Sitting in a different tractor shows that tractor's draft
-- (empty if it has none) and switching back shows the first one again, exactly as the running
-- queues are per vehicle. Only SAVED queues are global. Weak keys, so a sold vehicle's draft is
-- collected with it rather than pinned for the session.
FieldQueueMapFrame.draftByVehicle = setmetatable({}, { __mode = "k" })
-- Draft for "no vehicle at all", so planning on foot with nothing selectable still has somewhere
-- to put fields.
FieldQueueMapFrame.draftNoVehicle = {}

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
    end
    if draft ~= self.queue then
        self.queue = draft
        self.queueIndex = math.min(math.max(self.queueIndex or 1, 1), math.max(#draft, 1))
    end
end

-- Replace the current vehicle's draft wholesale (loading a saved queue). Goes through the store so
-- the replacement is what the vehicle shows next time too, not just until the page refreshes.
function FieldQueueMapFrame:setDraft(jobs)
    local vehicle = self.fqMenu ~= nil and self.fqMenu:getCurrentVehicle() or nil
    if vehicle == nil then
        FieldQueueMapFrame.draftNoVehicle = jobs
    else
        FieldQueueMapFrame.draftByVehicle[vehicle] = jobs
    end
    self.queue = jobs
    self.queueIndex = 1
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
    self.btnPickTarget = {
        inputAction = InputAction.FQ_MAP_PICK_TARGET,
        text = txt("fq_mapBtnPickTarget", "Choose destination"),
        callback = function() self:openPicker("target") end,
    }
    self.btnSave = {
        inputAction = InputAction.FQ_MAP_SAVE,
        text = txt("fq_savedBtnSave", "Save queue"),
        callback = function() self:onClickSaveQueue() end,
    }
    self.btnPickVehicle = {
        inputAction = InputAction.FQ_MAP_PICK_VEHICLE,
        text = txt("fq_mapBtnPickVehicle", "Choose vehicle"),
        callback = function() self:onClickPickVehicle() end,
    }
    self.btnPickSecond = {
        inputAction = InputAction.FQ_MAP_PICK_SECOND,
        text = txt("fq_mapBtnPickSecond", "2nd destination"),
        callback = function()
            local mode = self:currentMode()
            if mode.second == nil then return end
            self.pickerLabel = i18n(mode.second.key, mode.second.fallback)
            self:openPicker("second")
        end,
    }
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

function FieldQueueMapFrame:applyVehiclePick(worldX, worldZ)
    if not self.pickingVehicle then return false end
    local best, bestD = nil, 250
    for _, v in ipairs(self:selectableVehicles()) do
        local ok, x, _, z = pcall(function()
            return getWorldTranslation(v.rootNode)
        end)
        if ok and x ~= nil then
            local dx, dz = x - worldX, z - worldZ
            local d = math.sqrt(dx * dx + dz * dz)
            if d < bestD then best, bestD = v, d end
        end
    end

    self.pickingVehicle = false
    if best == nil then
        self:setStatus(i18n("fq_mapPickVehicleNone", "No usable vehicle near there"))
    else
        if self.fqMenu ~= nil then self.fqMenu:setCurrentVehicle(best) end
        -- Remembered so the menu opens on this vehicle next time it is opened on foot.
        FieldQueueMapFrame.lastVehicle = best
        self:setStatus(string.format("%s  (%.0f m)", best:getName(), bestD))
        -- Work width comes from the vehicle, so every course choice has to be reconsidered.
        self.chosenCourseWidth = nil
        self:bindDraft(best)
        self:refreshPanel()
    end
    if self.fqMenu ~= nil then self.fqMenu:updateButtonsPanel(self) end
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

    -- Courseplay already working and a queue standing ready to take it over. This is the old
    -- FQ_CONTINUE keybind's job, surfaced where it can be seen.
    if q ~= nil and #q.jobs > 0 and vehicle.getIsCpFieldWorkActive ~= nil
            and vehicle:getIsCpFieldWorkActive() then
        return {
            kind = "adopt",
            index = q.currentJobIndex or 1,
            label = string.format(i18n("fq_mapBtnAdopt", "Adopt current job (%d/%d)"),
                q.currentJobIndex or 1, #q.jobs),
        }
    end

    if q ~= nil and q.resumable and #q.jobs > 0 then
        return {
            kind = "continue",
            label = string.format(i18n("fq_mapBtnContinue", "Continue (%d/%d)"),
                q.currentJobIndex or 1, #q.jobs),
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
    elseif action.kind == "continue" then
        -- startQueue honours `resumable` itself and picks up at currentJobIndex. Going through
        -- startQueueFromJobs instead would replace the job list and reset that progress, which is
        -- exactly what must not happen here.
        FieldQueue:startQueue(vehicle)
        if self.fqMenu ~= nil then self.fqMenu:exitMenu() end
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
    -- Only offer what is actually possible right now: a footer full of actions that do nothing is
    -- worse than a short one. While a queue runs, Stop replaces Start rather than sitting beside
    -- it, since starting again is not a thing you can do to a running queue.
    -- The run action is offered whenever it has something to do, including on a queue restored
    -- from a savegame that this page never built.
    local run = self:runAction()
    if run ~= nil then
        self.btnRun.text = run.label
        if run.kind == "stop" then
            table.insert(buttons, self.btnRun)
            return buttons
        end
    end
    -- While the picker is open only its own Back applies: Add or Start pressed over a search list
    -- would act on the editor hidden behind it.
    if self.pickerOpen then
        return { self.btnBack }
    end
    -- ORDER IS PRIORITY. assignMenuButtonInfo fills only as many slots as the menu XML declares
    -- and silently drops the rest, which is how Save and Start vanished while five pickers
    -- remained. Most important first; the page still declares enough slots for all of them.
    if run ~= nil then table.insert(buttons, self.btnRun) end
    if self.selectedField ~= nil then table.insert(buttons, self.btnAdd) end
    if #self.queue > 0 then
        table.insert(buttons, self.btnSave)
        table.insert(buttons, self.btnRemove)
    end
    if self.selectedField ~= nil then
        table.insert(buttons, self.btnPickTarget)
        if self:currentMode().second ~= nil then
            table.insert(buttons, self.btnPickSecond)
        end
    end
    table.insert(buttons, self.btnPickVehicle)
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

    -- Re-assert the vehicle being driven every time the page opens. The menu decides this in
    -- onOpen, but a remembered pick was still winning in practice; whatever the cause in the
    -- lifecycle, sitting in a tractor is an unambiguous statement of which vehicle is meant and it
    -- should beat anything remembered. Checked here because this page is what displays and uses it.
    local entered = FieldQueue:getEnteredVehicle()
    if entered ~= nil and self.fqMenu ~= nil and self.fqMenu:getCurrentVehicle() ~= entered then
        self.fqMenu:setCurrentVehicle(entered)
        FieldQueueMapFrame.lastVehicle = entered
        -- Work width comes from the vehicle, so a course variant chosen for the old one is void.
        self.chosenCourseWidth = nil
    end
    self:bindDraft(self.fqMenu ~= nil and self.fqMenu:getCurrentVehicle() or nil)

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
    -- Our pins belong to this page; leaving them on the map would show them on every other menu.
    self:clearMapHotspots()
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
    if hotspot == nil or hotspot.worldX == nil or hotspot.worldZ == nil then return false end
    -- A vehicle on the map IS a hotspot, so clicking its icon is the natural way to choose it.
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

-- One rotated single-pixel image per edge. graph_pixel.dds ships with the base game, so this needs
-- no artwork of our own; it is how Courseplay draws courses and field borders.
function FieldQueueMapFrame:drawPolygon(map, poly, r, g, b, a, thickness)
    if self.lineOverlay == nil or poly == nil or #poly < 2 then return end
    local mapRot = (map.layout ~= nil and map.layout.getMapRotation ~= nil)
        and map.layout:getMapRotation() or 0
    setOverlayColor(self.lineOverlay, r, g, b, a)
    local n = #poly
    local j = n
    for i = 1, n do
        local sx, sy = worldToScreen(map, poly[j].x, poly[j].z)
        local ex, ey = worldToScreen(map, poly[i].x, poly[i].z)
        if sx ~= nil and ex ~= nil and sy ~= nil and ey ~= nil then
            local dx = ex - sx
            local dy = (ey - sy) / g_screenAspectRatio
            local len = math.sqrt(dx * dx + dy * dy)
            if len > 0 then
                local rot = MathUtil.getYRotationFromDirection(poly[i].x - poly[j].x,
                    poly[i].z - poly[j].z) - math.pi * 0.5 + mapRot
                setOverlayRotation(self.lineOverlay, rot, 0, thickness * 0.5)
                renderOverlay(self.lineOverlay, sx, sy, len, thickness)
            end
        end
        j = i
    end
    setOverlayRotation(self.lineOverlay, 0, 0, 0)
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
    for _, job in ipairs(self.queue or {}) do
        local f = FieldQueueFields:getField(job.fieldKey, vehicle)
        if f ~= nil then
            self:drawPolygon(ingameMap, f.polygon, 0.15, 0.68, 0.84, 0.85, thin)
        end
    end
    if self.selectedField ~= nil then
        self:drawPolygon(ingameMap, self.selectedField.polygon, 0.45, 0.85, 0.20, 1.0, thick)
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
    local newKey = field ~= nil and field.key or nil
    if newKey ~= self.selectedFieldKey then
        self.selectedFieldKey = newKey
        self.chosenTarget = nil
        self.chosenCourseWidth = nil
    end
    self.selectedField = field
    self:refreshPanel()
    self:updateMapHotspots()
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
        adTargetName = self:effectiveTarget(),
        adSecondName = self.chosenSecond,
        fillTypeName = self.chosenFill,
        adReturnName = self.chosenReturn,
        adWaitName   = self.chosenWait,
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

-- Save the queue under a name. Implemented on this page rather than the saved-queues page because
-- this is where a queue is built, and having to change page to keep your work is a poor trade.
-- The saved page calls the same method.
function FieldQueueMapFrame:onClickSaveQueue()
    if #self.queue == 0 then return end
    -- TextInputDialog.show, NOT g_gui:showTextInputDialog -- the latter does not exist and threw
    -- "attempt to call missing method". This is the call FieldQueuePDAFrame already uses.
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
    FieldQueueSaved:save(name, self.queue)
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
            adReturnName = job.adReturnName,
            adWaitName   = job.adWaitName,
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

    local label = (role == "target") and i18n("fq_mapLblTarget", "Field destination")
        or (self.pickerLabel or i18n("fq_mapLblTarget", "Destination"))
    if self.pickerTitle ~= nil then self.pickerTitle:setText(label) end
    if self.pickSearch ~= nil then self.pickSearch:setText("") end
    if self.pickList ~= nil then self.pickList:setDataSource(self) end

    self:applyPickerFilter("")
    self:setPickerVisible(true)

    -- Without this the box is visible but dead: a TextInput only receives keystrokes while it
    -- holds focus, and nothing grants that when a panel is swapped in rather than opened as a
    -- dialog (a dialog gets it from focusInit). Typing must work the instant the picker appears --
    -- that is the entire point of it.
    if self.pickSearch ~= nil and FocusManager ~= nil then
        -- setFocus ALONE. Calling onFocusActivate as well starts a second input capture on the
        -- same element, and every keystroke then arrived twice.
        FocusManager:setFocus(self.pickSearch)
    end
end

function FieldQueueMapFrame:setPickerVisible(visible)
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
        if query == "" or hay:find(query, 1, true) ~= nil then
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
    if self.pickerRole == "target" then
        self.chosenTarget = m.name
    else
        self.chosenSecond = m.name
        FieldQueueMapFrame.lastSecondByMode[self:currentMode().adMode] = m.name
    end
    self:setPickerVisible(false)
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
    if self.rowSecond ~= nil then self.rowSecond:setVisible(needsSecond) end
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
            self.lblSecond:setText(i18n(mode.second.key, mode.second.fallback))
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
    if self.lblReturn ~= nil then self.lblReturn:setText(i18n("fq_mapLblReturn", "Return to")) end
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
    self.chosenReturn      = pick(self.returnOption, self.returnChoices)
    self.chosenWait        = pick(self.waitOption,   self.waitChoices)
end

function FieldQueueMapFrame:onSettingChanged()
    self:readSettings()
    -- The mode row changes which other rows exist, so a change anywhere rebuilds them all.
    self:refreshSettings()
    -- ...and the map pins follow the selectors. Without this they only moved when a field was
    -- clicked again, so cycling the destination left the pin sitting on the previous one.
    self:updateMapHotspots()
    if self.fqMenu ~= nil then self.fqMenu:updateButtonsPanel(self) end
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
