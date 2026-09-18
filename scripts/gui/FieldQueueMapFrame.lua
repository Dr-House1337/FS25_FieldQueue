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
    self.markerRows = {}
    self.courseRows = {}
end

--------------------------------------------------------
-- List data source
--------------------------------------------------------

function FieldQueueMapFrame:getNumberOfItemsInSection(list, section)
    if list == self.markerList then return #self.markerRows end
    if list == self.courseList then return #self.courseRows end
    return 0
end

function FieldQueueMapFrame:populateCellForItemInSection(list, section, index, cell)
    local rows = (list == self.markerList) and self.markerRows or self.courseRows
    local text = rows[index]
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
    if self.markerList ~= nil then self.markerList:setDataSource(self) end
    if self.courseList ~= nil then self.courseList:setDataSource(self) end

    self:setStaticLabels()
    self:refreshPanel()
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
    setText(self.lblMarkers,  "fq_mapLblMarkers",  "AutoDrive destinations")
    setText(self.lblCourses,  "fq_mapLblCourses",  "Stored courses")
    setText(self.lblVehicle,  "fq_mapLblVehicle",  "Working vehicle")
end

--------------------------------------------------------
-- Map interaction
--------------------------------------------------------

function FieldQueueMapFrame:onClickMap(element, worldX, worldZ)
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
    for _, id in ipairs({ "panelTitle", "lblField", "valField", "lblMarkers", "markerList",
                          "lblCourses", "courseList", "lblVehicle", "valVehicle", "hint",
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

    self.markerRows = {}
    self.courseRows = {}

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

        local markers = FieldQueueFields:getMarkersForField(field.key, vehicle)
        if markers ~= nil then
            for _, mk in ipairs(markers) do
                -- Show HOW the marker was matched, not just its name: a "near 40 m" match deserves
                -- a second look, and hiding that is how a wrong destination gets driven unattended.
                local how = TIER_TEXT[mk.tier] or "?"
                if mk.dist ~= nil and mk.dist < math.huge and mk.tier ~= FieldQueueFields.TIER_ON then
                    how = string.format("%s %.0f m", how, mk.dist)
                end
                table.insert(self.markerRows, string.format("%s   [%s]", mk.name, how))
            end
        end
        if #self.markerRows == 0 then
            table.insert(self.markerRows, "none found - pick one manually")
        end

        for _, e in ipairs(FieldQueueCourses:getVariants(field.key)) do
            table.insert(self.courseRows,
                string.format("%.1f m   %d wp   %s", e.workWidth, e.waypoints, e.vehicleName))
        end
        if #self.courseRows == 0 then
            table.insert(self.courseRows, "none stored - will be generated")
        end

        -- Deliberately blank once a field is selected. The anchor coordinates that used to live
        -- here were debug output; fqFields still prints them for when they are actually wanted.
        set(self.hint, "")
    end

    if self.markerList ~= nil then self.markerList:reloadData() end
    if self.courseList ~= nil then self.courseList:reloadData() end
end
