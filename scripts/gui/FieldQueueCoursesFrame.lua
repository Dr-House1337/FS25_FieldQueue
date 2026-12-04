-- FieldQueueCoursesFrame.lua
--
-- Courses page: what the course library holds, and the three things worth doing to an entry --
-- delete it, regenerate it for the current vehicle, or replace it with the course the vehicle
-- has loaded right now (a hand-fixed one).
--
-- WHY A PAGE: the library is otherwise invisible. Courses are generated on demand when a queue
-- starts and silently reused from then on, so a bad one (generated while a corner was still
-- fenced, or at a width the machine no longer has) would be reused forever with nothing to say
-- so. This is where such an entry is found and thrown away. See scripts/FieldQueueCourses.lua for
-- what the library is and why it is keyed by field and width.

FieldQueueCoursesFrame = {}
local FieldQueueCoursesFrame_mt = Class(FieldQueueCoursesFrame, TabbedMenuFrameElement)

FieldQueueCoursesFrame.NAME = "FieldQueueCoursesFrame"

local function i18n(key, fallback)
    return (key ~= nil and g_i18n:hasText(key)) and g_i18n:getText(key) or fallback
end

function FieldQueueCoursesFrame.new(target, customMt)
    local self = TabbedMenuFrameElement.new(target, customMt or FieldQueueCoursesFrame_mt)
    self.name     = FieldQueueCoursesFrame.NAME
    self.entries  = {}
    self.rows     = {}
    self.selected = 1
    self.busy     = false
    return self
end

function FieldQueueCoursesFrame.setupGui()
    local frame = FieldQueueCoursesFrame.new()
    g_gui:loadGui(Utils.getFilename("gui/pages/FieldQueueCoursesFrame.xml", FieldQueue.MOD_DIR),
        FieldQueueCoursesFrame.NAME, frame, true)
end

function FieldQueueCoursesFrame:initialize(menu)
    self.fqMenu = menu
    self.btnBack = {
        inputAction = InputAction.MENU_BACK,
        text = i18n("button_back", "Back"),
        callback = function() if self.fqMenu ~= nil then self.fqMenu:exitMenu() end end,
    }
    self.btnDelete = {
        inputAction = InputAction.FQ_MAP_REMOVE,
        text = i18n("fq_coursesBtnDelete", "Delete course"),
        callback = function() self:onClickDelete() end,
    }
    self.btnLoad = {
        inputAction = InputAction.FQ_MAP_PICK_TARGET,
        text = i18n("fq_coursesBtnLoad", "Load into vehicle"),
        callback = function() self:onClickLoad() end,
    }
    self.btnRegen = {
        inputAction = InputAction.FQ_MAP_START,
        text = i18n("fq_coursesBtnRegen", "Regenerate for vehicle"),
        callback = function() self:onClickRegenerate() end,
    }
    self.btnCapture = {
        inputAction = InputAction.FQ_MAP_ADD,
        text = i18n("fq_coursesBtnCapture", "Take course from vehicle"),
        callback = function() self:onClickCapture() end,
    }
end

function FieldQueueCoursesFrame:vehicle()
    return self.fqMenu ~= nil and self.fqMenu:getCurrentVehicle() or nil
end

function FieldQueueCoursesFrame:getHasCustomMenuButtons()
    return self.btnBack ~= nil
end

function FieldQueueCoursesFrame:getMenuButtonInfo()
    if self.btnBack == nil then return nil end
    local buttons = { self.btnBack }
    -- Nothing else while a generation runs: a second press would queue a second run of the same
    -- field, and Delete under a running generation would remove what it is about to replace.
    if self.busy then return buttons end
    if self.entries[self.selected] ~= nil then
        table.insert(buttons, self.btnDelete)
        -- Both need a vehicle: generation for its work width, capture for its loaded course.
        if self:vehicle() ~= nil then
            table.insert(buttons, self.btnLoad)
            table.insert(buttons, self.btnRegen)
            table.insert(buttons, self.btnCapture)
        end
    end
    return buttons
end

--------------------------------------------------------
-- List
--------------------------------------------------------

function FieldQueueCoursesFrame:getNumberOfItemsInSection(list, section)
    return #self.rows
end

function FieldQueueCoursesFrame:populateCellForItemInSection(list, section, index, cell)
    local text = self.rows[index]
    if text ~= nil and cell.attributes ~= nil and cell.attributes.listItemText ~= nil then
        cell.attributes.listItemText:setText(text)
    end
end

function FieldQueueCoursesFrame:onClickCoursesList(list, section, index)
    self.selected = index or 1
    self:refreshDetail()
    if self.fqMenu ~= nil then self.fqMenu:updateButtonsPanel(self) end
end

function FieldQueueCoursesFrame:onFrameOpen()
    FieldQueueCoursesFrame:superClass().onFrameOpen(self)
    if self.coursesList ~= nil then self.coursesList:setDataSource(self) end
    if self.coursesTitle ~= nil then self.coursesTitle:setText(i18n("fq_coursesTitle", "Courses")) end
    if self.lblCourses ~= nil then self.lblCourses:setText(i18n("fq_coursesLblList", "Stored courses")) end
    if self.lblDetail ~= nil then self.lblDetail:setText(i18n("fq_coursesLblDetail", "Details")) end
    -- A status from last time describes an action that is over; the hint is the better default.
    self.status = nil
    self:refresh()
end

--------------------------------------------------------
-- Rows
--------------------------------------------------------

local ORIGIN_KEY = {
    generated = "fq_coursesOriginGenerated",
    captured  = "fq_coursesOriginCaptured",
    synced    = "fq_coursesOriginSynced",
    loaded    = "fq_coursesOriginLoaded",
}

local function originText(entry)
    local origin = entry.origin or "generated"
    return i18n(ORIGIN_KEY[origin], origin)
end

local function fieldLabel(entry)
    local f = FieldQueueFields:getField(entry.fieldKey, nil)
    if f == nil then return tostring(entry.fieldKey) end
    return string.format("%s %s", f.kind == "custom" and "Custom" or "Field", tostring(f.name))
end

-- Field order (numeric where the names are numbers, so 9 comes before 10), then widest first
-- within a field -- the order the map page's course row uses, so "the 9 m one" sits in the same
-- place on both pages.
local function fieldOrder(a, b)
    if a.fieldKey ~= b.fieldKey then
        local fa = FieldQueueFields:getField(a.fieldKey, nil)
        local fb = FieldQueueFields:getField(b.fieldKey, nil)
        local na = tonumber(fa ~= nil and fa.name or nil)
        local nb = tonumber(fb ~= nil and fb.name or nil)
        if na ~= nil and nb ~= nil and na ~= nb then return na < nb end
        if (na ~= nil) ~= (nb ~= nil) then return na ~= nil end
        return tostring(a.fieldKey) < tostring(b.fieldKey)
    end
    return (a.workWidth or 0) > (b.workWidth or 0)
end

function FieldQueueCoursesFrame:refresh()
    self.entries = {}
    for _, entry in pairs(FieldQueueCourses.library) do
        table.insert(self.entries, entry)
    end
    table.sort(self.entries, fieldOrder)

    self.rows = {}
    for _, e in ipairs(self.entries) do
        table.insert(self.rows, string.format("%s   %.1f m   %d wp   %s",
            fieldLabel(e), e.workWidth or 0, e.waypoints or 0, originText(e)))
    end
    if #self.rows == 0 then
        table.insert(self.rows, i18n("fq_coursesEmpty",
            "no courses stored yet - they are generated when a queue starts"))
    end
    self.selected = math.min(math.max(self.selected or 1, 1), math.max(#self.entries, 1))

    if self.coursesList ~= nil then self.coursesList:reloadData() end
    self:refreshDetail()
    if self.fqMenu ~= nil then self.fqMenu:updateButtonsPanel(self) end
end

function FieldQueueCoursesFrame:refreshDetail()
    local e = self.entries[self.selected]
    if self.valDetail ~= nil then
        if e == nil then
            self.valDetail:setText("-")
        else
            self.valDetail:setText(string.format(
                i18n("fq_coursesDetail", "%s  |  %.1f m  |  %d waypoints  |  %s by %s, day %d"),
                fieldLabel(e), e.workWidth or 0, e.waypoints or 0, originText(e),
                tostring(e.vehicleName or "?"), e.savedDay or 0))
        end
    end

    if self.coursesHint ~= nil then
        local text = self.status
        if text == nil then
            if self:vehicle() == nil then
                text = i18n("fq_coursesNoVehicle",
                    "No working vehicle - regenerating and capturing need one (choose it on the map page)")
            elseif g_currentMission ~= nil and not g_currentMission:getIsServer() then
                text = i18n("fq_coursesClientHint",
                    "Multiplayer: this is the server's library. Regenerate and capture send the new course to the server.")
            else
                text = i18n("fq_coursesHint",
                    "Stored per field and work width in the savegame. A queue reuses a matching course; delete one to have it generated afresh.")
            end
        end
        self.coursesHint:setText(text)
    end
end

function FieldQueueCoursesFrame:setStatus(text)
    self.status = text
    if self.coursesHint ~= nil then self.coursesHint:setText(text or "") end
end

--------------------------------------------------------
-- Actions
--------------------------------------------------------

function FieldQueueCoursesFrame:onClickDelete()
    local e = self.entries[self.selected]
    if e == nil or self.busy then return end
    self._pendingDelete = e
    YesNoDialog.show(
        self.onConfirmDelete, self,
        string.format(i18n("fq_coursesDeleteAsk",
            "Delete the %.1f m course for %s? It will be generated again when next needed."),
            e.workWidth or 0, fieldLabel(e))
    )
end

function FieldQueueCoursesFrame:onConfirmDelete(clickOk)
    local e = self._pendingDelete
    self._pendingDelete = nil
    if not clickOk or e == nil then return end
    FieldQueueCourses:remove(e.libKey)
    -- The published copy too, or a queue started now would still drive the deleted course.
    if FieldQueue.courses ~= nil then FieldQueue.courses[e.libKey] = nil end
    self:setStatus(string.format(i18n("fq_coursesDeleted", "Deleted the %.1f m course for %s"),
        e.workWidth or 0, fieldLabel(e)))
    self:refresh()
end

-- Put the selected course on the vehicle: to drive it by hand with Courseplay, to fix it in
-- CP's course editor (then "Take course from vehicle" files the fixed one), or to save it through
-- CP's own menu. Counterpart of capture.
function FieldQueueCoursesFrame:onClickLoad()
    local e = self.entries[self.selected]
    local vehicle = self:vehicle()
    if e == nil or vehicle == nil or self.busy then return end
    local ok, err = FieldQueueCourses:loadIntoVehicle(e.libKey, vehicle)
    if ok then
        self:setStatus(string.format(i18n("fq_coursesLoaded",
            "Loaded the %.1f m course for %s onto %s - drive it with Courseplay or edit it there"),
            e.workWidth or 0, fieldLabel(e), vehicle:getName()))
    else
        self:setStatus(string.format(i18n("fq_coursesLoadFailed", "Could not load the course: %s"),
            tostring(err)))
    end
end

-- Regenerate at the CURRENT vehicle's width. Same width: the new course replaces the entry. A
-- different width: it is stored as a further variant and the old one stays, because the old one
-- may be exactly the course another machine (the swather's, for a pickup header) has to reuse.
function FieldQueueCoursesFrame:onClickRegenerate()
    local e = self.entries[self.selected]
    local vehicle = self:vehicle()
    if e == nil or vehicle == nil or self.busy then return end
    local width = FieldQueueCourses.getWorkWidth(vehicle)
    if width == nil then
        self:setStatus(i18n("fq_coursesNoWidth", "This vehicle has no Courseplay work width"))
        return
    end

    -- Captured now: a same-width generation replaces the entry table `e` refers to.
    local label, oldWidth = fieldLabel(e), e.workWidth or 0
    self.busy = true
    self:setStatus(string.format(i18n("fq_coursesGenerating", "Generating %s at %.1f m..."), label, width))
    if self.fqMenu ~= nil then self.fqMenu:updateButtonsPanel(self) end

    -- The callback fires exactly once, on a later frame or synchronously if the request cannot
    -- be formed; either way busy is cleared there.
    FieldQueueCourses:generate(e.fieldKey, vehicle, function(entry, err)
        self.busy = false
        if entry == nil then
            self:setStatus(string.format(i18n("fq_coursesGenFailed", "Could not generate: %s"),
                tostring(err)))
        else
            -- Replace the published copy as well, or a queue started this session would still
            -- drive the course it published before.
            if FieldQueue.courses ~= nil then FieldQueue.courses[entry.libKey] = entry.course end
            FieldQueueCourses:pushToServer(entry, vehicle)   -- no-op on the server
            if math.abs(oldWidth - entry.workWidth) > 0.05 then
                self:setStatus(string.format(i18n("fq_coursesGenNewWidth",
                    "Generated %s at %.1f m (%d waypoints) - stored beside the %.1f m one, not instead of it"),
                    label, entry.workWidth, entry.waypoints or 0, oldWidth))
            else
                self:setStatus(string.format(i18n("fq_coursesGenerated",
                    "Generated %s at %.1f m (%d waypoints)"),
                    label, entry.workWidth, entry.waypoints or 0))
            end
        end
        self:refresh()
    end)
end

-- File the course the vehicle has loaded under the selected entry's field. This is the way a
-- hand-fixed Courseplay course gets into the library; nothing else reads CP's course files.
function FieldQueueCoursesFrame:onClickCapture()
    local e = self.entries[self.selected]
    local vehicle = self:vehicle()
    if e == nil or vehicle == nil or self.busy then return end
    local entry, err = FieldQueueCourses:captureFromVehicle(e.fieldKey, vehicle)
    if entry == nil then
        self:setStatus(string.format(i18n("fq_coursesCaptureFailed", "Could not take the course: %s"),
            tostring(err)))
    else
        if FieldQueue.courses ~= nil then FieldQueue.courses[entry.libKey] = entry.course end
        FieldQueueCourses:pushToServer(entry, vehicle)   -- no-op on the server
        self:setStatus(string.format(i18n("fq_coursesCaptured",
            "Filed the vehicle's course for %s at %.1f m (%d waypoints)"),
            fieldLabel(entry), entry.workWidth, entry.waypoints or 0))
    end
    self:refresh()
end
