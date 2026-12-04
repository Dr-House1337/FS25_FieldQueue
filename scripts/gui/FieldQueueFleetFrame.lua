-- FieldQueueFleetFrame.lua
--
-- Fleet page: every vehicle that could run a queue, and what its queue is doing, on one list.
--
-- WHY: the sequential-worker setup this mod is for means three or four machines running queues
-- at once, and until this the only way to check on one was to make it the map page's vehicle and
-- read the footer. This page is the glance; "Show on map" is the hop. It is also where a queue
-- that stopped by itself says why -- the notification went to whoever was connected at the time,
-- which on a server may have been nobody.

FieldQueueFleetFrame = {}
local FieldQueueFleetFrame_mt = Class(FieldQueueFleetFrame, TabbedMenuFrameElement)

FieldQueueFleetFrame.NAME = "FieldQueueFleetFrame"

local function i18n(key, fallback)
    return (key ~= nil and g_i18n:hasText(key)) and g_i18n:getText(key) or fallback
end

-- What needs attention first.
local RANK = { error = 1, running = 2, paused = 3, ready = 4, finished = 5, idle = 6 }
local KIND_KEY = {
    running = "fq_fleetRunning", paused = "fq_fleetPaused", error = "fq_fleetError",
    finished = "fq_fleetFinished", ready = "fq_fleetReady", idle = "fq_fleetIdle",
}

function FieldQueueFleetFrame.new(target, customMt)
    local self = TabbedMenuFrameElement.new(target, customMt or FieldQueueFleetFrame_mt)
    self.name     = FieldQueueFleetFrame.NAME
    self.entries  = {}
    self.rows     = {}
    self.selected = 1
    return self
end

function FieldQueueFleetFrame.setupGui()
    local frame = FieldQueueFleetFrame.new()
    g_gui:loadGui(Utils.getFilename("gui/pages/FieldQueueFleetFrame.xml", FieldQueue.MOD_DIR),
        FieldQueueFleetFrame.NAME, frame, true)
end

function FieldQueueFleetFrame:initialize(menu)
    self.fqMenu = menu
    self.btnBack = {
        inputAction = InputAction.MENU_BACK,
        text = i18n("button_back", "Back"),
        callback = function() if self.fqMenu ~= nil then self.fqMenu:exitMenu() end end,
    }
    self.btnShow = {
        inputAction = InputAction.FQ_MAP_PICK_TARGET,
        text = i18n("fq_fleetBtnShow", "Show on map"),
        callback = function() self:onClickShow() end,
    }
    -- Stop and Continue share a slot: a queue is one or the other.
    self.btnStop = {
        inputAction = InputAction.FQ_MAP_START,
        text = i18n("fq_fleetBtnStop", "Stop queue"),
        callback = function() self:onClickStop() end,
    }
    self.btnContinue = {
        inputAction = InputAction.FQ_MAP_START,
        text = i18n("fq_fleetBtnContinue", "Continue"),
        callback = function() self:onClickContinue() end,
    }
end

function FieldQueueFleetFrame:getHasCustomMenuButtons()
    return self.btnBack ~= nil
end

function FieldQueueFleetFrame:getMenuButtonInfo()
    if self.btnBack == nil then return nil end
    local buttons = { self.btnBack }
    local e = self.entries[self.selected]
    if e ~= nil then
        table.insert(buttons, self.btnShow)
        if e.q ~= nil and e.q.isRunning then
            table.insert(buttons, self.btnStop)
        elseif e.q ~= nil and e.q.resumable and e.q.jobs ~= nil and #e.q.jobs > 0 then
            table.insert(buttons, self.btnContinue)
        end
    end
    return buttons
end

--------------------------------------------------------
-- List
--------------------------------------------------------

function FieldQueueFleetFrame:getNumberOfItemsInSection(list, section)
    return #self.rows
end

function FieldQueueFleetFrame:populateCellForItemInSection(list, section, index, cell)
    local text = self.rows[index]
    if text ~= nil and cell.attributes ~= nil and cell.attributes.listItemText ~= nil then
        cell.attributes.listItemText:setText(text)
    end
end

function FieldQueueFleetFrame:onClickFleetList(list, section, index)
    self.selected = index or 1
    self:refreshDetail()
    if self.fqMenu ~= nil then self.fqMenu:updateButtonsPanel(self) end
end

function FieldQueueFleetFrame:onDoubleClickFleetList(list, section, index)
    self.selected = index or 1
    self:onClickShow()
end

function FieldQueueFleetFrame:onFrameOpen()
    FieldQueueFleetFrame:superClass().onFrameOpen(self)
    if self.fleetList ~= nil then self.fleetList:setDataSource(self) end
    if self.fleetTitle ~= nil then self.fleetTitle:setText(i18n("fq_fleetTitle", "Fleet")) end
    if self.lblFleet ~= nil then self.lblFleet:setText(i18n("fq_fleetLblList", "Vehicles")) end
    if self.lblDetail ~= nil then self.lblDetail:setText(i18n("fq_fleetLblDetail", "Queue")) end
    self:refresh()
end

--------------------------------------------------------
-- Rows
--------------------------------------------------------

-- Every vehicle the map page would offer, plus any that has a queue: a vehicle can hold a queue
-- and still fail the map page's test for a moment (Courseplay not yet initialised on it).
function FieldQueueFleetFrame:vehicles()
    local seen, out = {}, {}
    local mapPage = self.fqMenu ~= nil and self.fqMenu.pageMap or nil
    if mapPage ~= nil and mapPage.selectableVehicles ~= nil then
        for _, v in ipairs(mapPage:selectableVehicles()) do
            if not seen[v] then seen[v] = true; table.insert(out, v) end
        end
    end
    for v, q in pairs(FieldQueue.queues or {}) do
        if not seen[v] and v ~= nil and v.rootNode ~= nil and q ~= nil and q.jobs ~= nil and #q.jobs > 0 then
            seen[v] = true
            table.insert(out, v)
        end
    end
    return out
end

function FieldQueueFleetFrame:refresh()
    -- Keep the selection on the same vehicle across a refresh: the list is re-sorted by state,
    -- and a queue that just stopped moves.
    local keep = self.entries[self.selected] ~= nil and self.entries[self.selected].vehicle or nil

    self.entries = {}
    for _, v in ipairs(self:vehicles()) do
        local q = FieldQueue.queues ~= nil and FieldQueue.queues[v] or nil
        local kind, text = FieldQueue:describeQueue(v, q)
        table.insert(self.entries, { vehicle = v, q = q, kind = kind, text = text,
            name = v.getName ~= nil and v:getName() or "?" })
    end
    table.sort(self.entries, function(a, b)
        local ra, rb = RANK[a.kind] or 9, RANK[b.kind] or 9
        if ra ~= rb then return ra < rb end
        return a.name < b.name
    end)

    self.rows = {}
    self.selected = 1
    for i, e in ipairs(self.entries) do
        if e.vehicle == keep then self.selected = i end
        table.insert(self.rows, string.format("%s   [%s]   %s",
            e.name, i18n(KIND_KEY[e.kind], e.kind), e.kind == "idle" and "" or e.text))
    end
    if #self.rows == 0 then
        table.insert(self.rows, i18n("fq_fleetEmpty", "no Courseplay-capable vehicle found"))
    end

    if self.fleetList ~= nil then
        self.fleetList:reloadData()
        if #self.entries > 0 then self.fleetList:setSelectedIndex(self.selected) end
    end
    self:refreshDetail()
    if self.fqMenu ~= nil then self.fqMenu:updateButtonsPanel(self) end
end

-- The queue itself: its fields in order, the current one marked. Same marking as the map page.
function FieldQueueFleetFrame:refreshDetail()
    local e = self.entries[self.selected]
    if self.valDetail ~= nil then
        if e == nil or e.q == nil or e.q.jobs == nil or #e.q.jobs == 0 then
            self.valDetail:setText("-")
        else
            local parts = {}
            local current = e.q.currentJobIndex or 1
            for i, job in ipairs(e.q.jobs) do
                if i > 8 then
                    table.insert(parts, string.format("... +%d", #e.q.jobs - 8))
                    break
                end
                local key = FieldQueue.jobFieldInfo(job)
                local f = key ~= nil and FieldQueueFields:getField(key, e.vehicle) or nil
                local name = f ~= nil and tostring(f.name) or tostring(job.adTargetName)
                table.insert(parts, (i == current and "> " or "") .. name)
            end
            self.valDetail:setText(table.concat(parts, "  ·  "))
        end
    end
    if self.fleetHint ~= nil then
        self.fleetHint:setText(i18n("fq_fleetHint",
            "Every vehicle that can run a queue. Show on map makes it the map page's vehicle."))
    end
end

--------------------------------------------------------
-- Actions
--------------------------------------------------------

function FieldQueueFleetFrame:onClickShow()
    local e = self.entries[self.selected]
    if e == nil or self.fqMenu == nil then return end
    -- The menu rebinds the map page's queue to it (FieldQueueMenu:setCurrentVehicle).
    self.fqMenu:setCurrentVehicle(e.vehicle)
    if self.fqMenu.goToMapPage ~= nil then self.fqMenu:goToMapPage() end
end

function FieldQueueFleetFrame:onClickStop()
    local e = self.entries[self.selected]
    if e == nil then return end
    FieldQueue:stopQueue(e.vehicle)
    self:refresh()   -- on a client the state arrives with the event; onQueueStateChanged refreshes again
end

function FieldQueueFleetFrame:onClickContinue()
    local e = self.entries[self.selected]
    if e == nil then return end
    FieldQueue:startQueue(e.vehicle)
    self:refresh()
end
