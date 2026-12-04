-- FieldQueueSavedFrame.lua
--
-- Saved queues page: save what is on the map page under a name, load it back, delete it.
--
-- Loading puts the queue back on the MAP page rather than starting it, because a saved queue
-- carries no vehicle (see FieldQueueSaved) and a vehicle has to be chosen before anything can run.
-- That also leaves the loaded queue editable, which is usually what you want when reusing last
-- season's round with one field swapped.

FieldQueueSavedFrame = {}
local FieldQueueSavedFrame_mt = Class(FieldQueueSavedFrame, TabbedMenuFrameElement)

FieldQueueSavedFrame.NAME = "FieldQueueSavedFrame"

local function i18n(key, fallback)
    return (key ~= nil and g_i18n:hasText(key)) and g_i18n:getText(key) or fallback
end

function FieldQueueSavedFrame.new(target, customMt)
    local self = TabbedMenuFrameElement.new(target, customMt or FieldQueueSavedFrame_mt)
    self.name = FieldQueueSavedFrame.NAME
    self.rows = {}
    self.names = {}
    self.selected = 1
    return self
end

function FieldQueueSavedFrame.setupGui()
    local frame = FieldQueueSavedFrame.new()
    g_gui:loadGui(Utils.getFilename("gui/pages/FieldQueueSavedFrame.xml", FieldQueue.MOD_DIR),
        FieldQueueSavedFrame.NAME, frame, true)
end

function FieldQueueSavedFrame:initialize(menu)
    self.fqMenu = menu
    local function txt(key, fallback)
        return g_i18n:hasText(key) and g_i18n:getText(key) or fallback
    end
    self.btnBack = {
        inputAction = InputAction.MENU_BACK,
        text = txt("button_back", "Back"),
        callback = function() if self.fqMenu ~= nil then self.fqMenu:exitMenu() end end,
    }
    self.btnSave = {
        inputAction = InputAction.FQ_MAP_ADD,
        text = txt("fq_savedBtnSave", "Save current queue"),
        callback = function() self:onClickSave() end,
    }
    self.btnLoad = {
        inputAction = InputAction.FQ_MAP_START,
        text = txt("fq_savedBtnLoad", "Load"),
        callback = function() self:onClickLoad() end,
    }
    self.btnDelete = {
        inputAction = InputAction.FQ_MAP_REMOVE,
        text = txt("fq_savedBtnDelete", "Delete"),
        callback = function() self:onClickDelete() end,
    }
    -- Start straight from here: picking last season's round and running it is the whole point of
    -- saving one, and routing that through the map page first would add a step for nothing.
    self.btnStart = {
        inputAction = InputAction.FQ_MAP_START,
        text = txt("fq_savedBtnStart", "Load and start"),
        callback = function() self:onClickStart() end,
    }
    self.btnStop = {
        inputAction = InputAction.FQ_MAP_START,
        text = txt("fq_mapBtnStop", "Stop queue"),
        callback = function() self:onClickStop() end,
    }
    self.btnUp = {
        inputAction = InputAction.FQ_MAP_PICK_TARGET,
        text = txt("fq_savedBtnUp", "Move up"),
        callback = function() self:moveSelected(-1) end,
    }
    self.btnDown = {
        inputAction = InputAction.FQ_MAP_PICK_SECOND,
        text = txt("fq_savedBtnDown", "Move down"),
        callback = function() self:moveSelected(1) end,
    }
end

function FieldQueueSavedFrame:isQueueRunning()
    local vehicle = self.fqMenu ~= nil and self.fqMenu:getCurrentVehicle() or nil
    if vehicle == nil then return false end
    local q = FieldQueue.queues ~= nil and FieldQueue.queues[vehicle] or nil
    return q ~= nil and q.isRunning == true
end

function FieldQueueSavedFrame:moveSelected(delta)
    local name = self.names[self.selected]
    if name == nil then return end
    local to = FieldQueueSaved:move(name, delta)
    if to ~= nil then
        self.selected = to
        self:refresh()
        if self.savedList ~= nil then self.savedList:setSelectedIndex(to) end
    end
end

function FieldQueueSavedFrame:onClickStop()
    local vehicle = self.fqMenu ~= nil and self.fqMenu:getCurrentVehicle() or nil
    if vehicle == nil then return end
    FieldQueue:stopQueue(vehicle)
    self:refresh()
end

-- Load AND start. Loading alone still puts it on the map page for editing; this is the shortcut
-- for the case where the saved round is already right.
function FieldQueueSavedFrame:onClickStart()
    local mapPage = self.fqMenu ~= nil and self.fqMenu.pageMap or nil
    if mapPage == nil then return end
    if self.fqMenu:getCurrentVehicle() == nil then
        if self.savedHint ~= nil then
            self.savedHint:setText(i18n("fq_savedNoVehicle",
                "No working vehicle - choose one on the map page first"))
        end
        return
    end
    self:onClickLoad()
    mapPage:onClickStartQueue()
end

function FieldQueueSavedFrame:getHasCustomMenuButtons()
    return self.btnBack ~= nil
end

function FieldQueueSavedFrame:getMenuButtonInfo()
    if self.btnBack == nil then return nil end
    local buttons = { self.btnBack }
    local mapPage = self.fqMenu ~= nil and self.fqMenu.pageMap or nil
    -- Saving is only meaningful with something to save.
    if mapPage ~= nil and #(mapPage.queue or {}) > 0 then
        table.insert(buttons, self.btnSave)
    end
    if self:isQueueRunning() then
        table.insert(buttons, self.btnStop)
    end
    if #self.names > 0 then
        table.insert(buttons, self.btnLoad)
        table.insert(buttons, self.btnDelete)
        table.insert(buttons, self.btnUp)
        table.insert(buttons, self.btnDown)
        if not self:isQueueRunning() then
            table.insert(buttons, self.btnStart)
        end
    end
    return buttons
end

--------------------------------------------------------
-- List
--------------------------------------------------------

function FieldQueueSavedFrame:getNumberOfItemsInSection(list, section)
    return #self.rows
end

function FieldQueueSavedFrame:populateCellForItemInSection(list, section, index, cell)
    local text = self.rows[index]
    if text ~= nil and cell.attributes ~= nil and cell.attributes.listItemText ~= nil then
        cell.attributes.listItemText:setText(text)
    end
end

function FieldQueueSavedFrame:onClickSavedList(list, section, index)
    self.selected = index or 1
    self:refreshDetail()
end

function FieldQueueSavedFrame:onDoubleClickSavedList(list, section, index)
    self.selected = index or 1
    self:onClickLoad()
end

function FieldQueueSavedFrame:onFrameOpen()
    FieldQueueSavedFrame:superClass().onFrameOpen(self)
    if self.savedList ~= nil then self.savedList:setDataSource(self) end
    if self.savedTitle ~= nil then self.savedTitle:setText(i18n("fq_savedTitle", "Saved queues")) end
    if self.lblSaved ~= nil then self.lblSaved:setText(i18n("fq_savedLblList", "Saved queues")) end
    if self.lblDetail ~= nil then self.lblDetail:setText(i18n("fq_savedLblDetail", "Contents")) end
    self:refresh()
end

function FieldQueueSavedFrame:refresh()
    self.names = FieldQueueSaved:names()
    self.rows = {}
    for _, name in ipairs(self.names) do
        local jobs = FieldQueueSaved:get(name) or {}
        table.insert(self.rows, string.format("%s   (%d)", name, #jobs))
    end
    if #self.rows == 0 then
        table.insert(self.rows, i18n("fq_savedEmpty", "nothing saved yet"))
    end
    if self.savedList ~= nil then self.savedList:reloadData() end
    self:refreshDetail()
    if self.fqMenu ~= nil then self.fqMenu:updateButtonsPanel(self) end
end

-- Spell out what a saved queue contains. A name alone ("Harvest") says nothing about whether it
-- is the round you meant, and loading the wrong one silently is worse than an extra line of text.
function FieldQueueSavedFrame:refreshDetail()
    local name = self.names[self.selected]
    local jobs = name ~= nil and FieldQueueSaved:get(name) or nil
    if jobs == nil then
        if self.valDetail ~= nil then self.valDetail:setText("-") end
        if self.savedHint ~= nil then
            self.savedHint:setText(i18n("fq_savedHint",
                "Queues are saved without a vehicle, so any machine can run them."))
        end
        return
    end

    local parts = {}
    for i, j in ipairs(jobs) do
        if i > 8 then
            table.insert(parts, string.format("... +%d", #jobs - 8))
            break
        end
        local f = FieldQueueFields:getField(j.fieldKey, nil)
        table.insert(parts, f ~= nil and tostring(f.name) or tostring(j.fieldKey))
    end
    if self.valDetail ~= nil then
        self.valDetail:setText(table.concat(parts, ", "))
    end
    if self.savedHint ~= nil then
        self.savedHint:setText(i18n("fq_savedHint",
            "Queues are saved without a vehicle, so any machine can run them."))
    end
end

--------------------------------------------------------
-- Actions
--------------------------------------------------------

function FieldQueueSavedFrame:onClickSave()
    local mapPage = self.fqMenu ~= nil and self.fqMenu.pageMap or nil
    if mapPage == nil or #(mapPage.queue or {}) == 0 then return end
    -- Delegated to the map page so there is one save path, not two that can drift.
    mapPage:onClickSaveQueue()
end

function FieldQueueSavedFrame:onClickLoad()
    local name = self.names[self.selected]
    if name == nil then return end
    local jobs = FieldQueueSaved:get(name)
    if jobs == nil then return end
    local mapPage = self.fqMenu ~= nil and self.fqMenu.pageMap or nil
    if mapPage == nil then return end

    -- Copy, so editing the loaded queue on the map page does not quietly rewrite what is saved.
    local copy = {}
    for _, j in ipairs(jobs) do
        local c = {}
        for k, v in pairs(j) do c[k] = v end
        table.insert(copy, c)
    end
    local reset, width, missing = mapPage:setDraft(copy)
    local status = string.format(i18n("fq_savedLoaded", "Loaded '%s' (%d jobs)"), name, #copy)
    if reset ~= nil and reset > 0 and width ~= nil then
        status = status .. " - " .. string.format(i18n("fq_savedWidthReset",
            "%d course width(s) of another vehicle replaced by this vehicle's %.1f m"), reset, width)
    end
    if missing ~= nil and missing > 0 then
        status = status .. " - " .. string.format(i18n("fq_savedCpMissing",
            "%d Courseplay course(s) not found, the default is used"), missing)
    end
    mapPage:setStatus(status)

    -- The round's unloader dump, for a harvester; who its unloaders are stays as it is.
    local vehicle = self.fqMenu ~= nil and self.fqMenu:getCurrentVehicle() or nil
    local dump = FieldQueueSaved.crewDump ~= nil and FieldQueueSaved.crewDump[name] or nil
    if FieldQueue.CREW_ENABLED and dump ~= nil and vehicle ~= nil and FieldQueue.isHarvester(vehicle) then
        local members = FieldQueueMapFrame.crewOf(vehicle)
        FieldQueue:setCrew(vehicle, dump, members)
    end

    -- Straight to the map page: a loaded queue still needs a vehicle, and that is chosen there.
    if self.fqMenu ~= nil and self.fqMenu.goToMapPage ~= nil then
        self.fqMenu:goToMapPage()
    end
end

function FieldQueueSavedFrame:onClickDelete()
    local name = self.names[self.selected]
    if name == nil then return end
    self._pendingDelete = name
    YesNoDialog.show(
        self.onConfirmDelete, self,
        string.format(i18n("fq_savedDeleteAsk", "Delete the saved queue '%s'?"), name)
    )
end

function FieldQueueSavedFrame:onConfirmDelete(clickOk)
    local name = self._pendingDelete
    self._pendingDelete = nil
    if not clickOk or name == nil then return end
    FieldQueueSaved:delete(name)
    self.selected = 1
    self:refresh()
end
