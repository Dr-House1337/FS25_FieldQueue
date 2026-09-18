-- FieldQueuePDAFrame.lua

FieldQueuePDAFrame = {}
local FieldQueuePDAFrame_mt = Class(FieldQueuePDAFrame, TabbedMenuFrameElement)

FieldQueuePDAFrame.PAGE_NAME       = "menuFieldQueue"
FieldQueuePDAFrame.instance        = nil
FieldQueuePDAFrame._deferredNeeded = false
FieldQueuePDAFrame._modDir         = nil

function FieldQueuePDAFrame.new()
    local self = TabbedMenuFrameElement.new(nil, FieldQueuePDAFrame_mt)
    self.name            = "FieldQueuePDAFrame"
    self.className       = "FieldQueuePDAFrame"
    self.adGroups        = {}
    self.adNames         = {}
    self.returnAdNames   = {}
    self.waitAdNames     = {}
    self.unloadAdNames   = {}
    self.ladewagenReturnNames = {}
    self.duengenFillupNames = {}
    self.duengenReturnNames = {}
    self.unloaderDumpNames   = {}
    self.unloaderReturnNames = {}
    self.fillTypeNames   = {}   -- internal fill-type names supported by the entered vehicle
    self.fillTypeTitles  = {}   -- display titles, parallel to fillTypeNames
    self.cpFolders       = {}
    self.courseNames     = {}
    self.jobItems        = {}
    self.savedQueueNames = {}
    self.selectedAdName          = nil
    self.selectedReturnName      = ""
    self.selectedWaitName        = ""
    self.selectedUnloadName      = ""
    self.selectedLadewagenReturnName = ""
    self.selectedDuengenFillupName = ""
    self.selectedDuengenReturnName = ""
    self.selectedUnloaderDumpName   = ""
    self.selectedUnloaderReturnName = ""
    self.selectedSupplierSourceName = ""
    self.selectedSupplierReturnName = ""
    self.selectedFillTypeIdx     = 0   -- index into fillTypeNames, 0 = none
    self.suppressSelectionUpdate = false
    self.activeTab               = "job"
    self.activeMode              = "simple"
    return self
end

function FieldQueuePDAFrame:initialize(menu)
end

function FieldQueuePDAFrame:onGuiSetupFinished()
    FieldQueuePDAFrame:superClass().onGuiSetupFinished(self)
    self.adGroupList.delegate    = self
    self.cpFolderList.delegate   = self
    self.adList.delegate         = self
    self.returnAdList.delegate   = self
    self.waitAdList.delegate     = self
    self.unloadAdList.delegate   = self
    self.ladewagenReturnList.delegate = self
    self.duengenFillupList.delegate = self
    self.duengenReturnList.delegate = self
    self.unloaderDumpList.delegate   = self
    self.unloaderReturnList.delegate = self
    self.supplierSourceList.delegate = self
    self.supplierReturnList.delegate = self

    -- Hide panelQueue HERE (not in XML) so GIANTS computes absPosition for all
    -- children (including the TextInput) before we hide the panel.
    self.panelQueue:setVisible(false)
    self.modePanelLadewagen:setVisible(false)
    self.modePanelDuengen:setVisible(false)
    self.modePanelUnloader:setVisible(false)
    self.modePanelSupplier:setVisible(false)

    self:setupTabVisuals()
    self:setupMenuButtons()
end

--------------------------------------------------------
-- Native menu footer buttons (standard GIANTS bottom bar, with real key glyphs).
-- The page returns getHasCustomMenuButtons()=true + a per-tab getMenuButtonInfo() list, which the
-- in-game menu renders in its footer. The list replaces the whole footer, so we include Back +
-- page prev/next (no callback → the menu fills in its own defaults) before our action buttons.
--------------------------------------------------------

function FieldQueuePDAFrame:setupMenuButtons()
    self.btnBack     = { inputAction = InputAction.MENU_BACK }
    self.btnPagePrev = { inputAction = InputAction.MENU_PAGE_PREV }
    self.btnPageNext = { inputAction = InputAction.MENU_PAGE_NEXT }

    -- Job tab actions
    self.btnStart    = { inputAction = InputAction.MENU_ACCEPT,  text = g_i18n:getText("fq_btnStart"),
                         callback = function() self:onClickStart() end }
    self.btnAddJob   = { inputAction = InputAction.MENU_EXTRA_1, text = g_i18n:getText("fq_btnAddJob"),
                         callback = function() self:onClickAddJob() end }
    self.btnDeleteJob= { inputAction = InputAction.MENU_EXTRA_2, text = g_i18n:getText("fq_btnDeleteJob"),
                         callback = function() self:onClickDeleteJob() end }

    -- Queue tab actions (Start reuses btnStart / MENU_ACCEPT)
    self.btnSave     = { inputAction = InputAction.MENU_EXTRA_1, text = g_i18n:getText("fq_btnSave"),
                         callback = function() self:onClickSaveQueue() end }
    self.btnLoad     = { inputAction = InputAction.MENU_EXTRA_2, text = g_i18n:getText("fq_btnLoadQueue"),
                         callback = function() self:onClickLoadQueue() end }
    -- Job reorder (Up/Down) and Delete-Saved are hidden in-menu hotkeys, not footer buttons.
    -- Stop is intentionally omitted: stopping AutoDrive or Courseplay already aborts the queue.
    -- See FieldQueuePDAFrame:keyEvent.
end

function FieldQueuePDAFrame:getHasCustomMenuButtons()
    return self.btnBack ~= nil
end

function FieldQueuePDAFrame:getMenuButtonInfo()
    if self.btnBack == nil then return nil end
    if self.activeTab == "queue" then
        return { self.btnBack, self.btnPagePrev, self.btnPageNext,
                 self.btnStart, self.btnSave, self.btnLoad }
    end
    return { self.btnBack, self.btnPagePrev, self.btnPageNext,
             self.btnStart, self.btnAddJob, self.btnDeleteJob }
end

--------------------------------------------------------
-- Native sub-category tab strip (Job / Queue) + tab highlight
--------------------------------------------------------

-- Primary tabs cloned into the native strip, in order (l10n keys).
FieldQueuePDAFrame.PRIMARY_TABS = { "fq_tabJob", "fq_tabQueue" }

-- Size a tab's background bitmap to match the button so the highlight fills the whole tab
-- (the base menu does the same for its cloned tabs).
function FieldQueuePDAFrame:fitTabBackground(btn)
    if btn == nil or btn.getDescendantByName == nil then return end
    local bg = btn:getDescendantByName("background")
    if bg ~= nil and bg.setSize ~= nil and btn.size ~= nil then
        bg:setSize(btn.size[1], btn.size[2])
    end
end

-- Build the primary Job/Queue tabs into the native sub-category strip by cloning selectorPrefab,
-- exactly like the base in-game menu. Highlight is the native selected state (:setSelected).
function FieldQueuePDAFrame:buildPrimaryTabs()
    if self.selectorPrefab == nil or self.subCategoryBox == nil or self.subCategoryPaging == nil then
        return
    end
    self.primaryTabs = {}
    self.selectorPrefab:unlinkElement()
    FocusManager:removeElement(self.selectorPrefab)
    for i, l10n in ipairs(FieldQueuePDAFrame.PRIMARY_TABS) do
        self.subCategoryPaging:addText(tostring(i))
        local tab = self.selectorPrefab:clone(self.subCategoryBox)
        FocusManager:loadElementFromCustomValues(tab)
        tab:setText(g_i18n:getText(l10n))
        self:fitTabBackground(tab)
        local index = i
        tab.onClickCallback = function() self:switchPrimaryTab(index) end
        self.primaryTabs[i] = tab
    end
    self.subCategoryBox:invalidateLayout()
    if self.subCategoryBox.maxFlowSize ~= nil then
        self.subCategoryPaging:setSize(self.subCategoryBox.maxFlowSize + 140 * g_pixelSizeScaledX)
    end
end

function FieldQueuePDAFrame:setupTabVisuals()
    self:buildPrimaryTabs()
    for _, id in ipairs({"modeBtnSimple1", "modeBtnLadewagen1", "modeBtnDuengen1", "modeBtnUnloader1"}) do
        self:fitTabBackground(self[id])
    end
    self:updateTabSelection()
    self:updateModeSelection()
end

-- Switch the primary tab from the native strip (mouse click or gamepad/keyboard paging).
function FieldQueuePDAFrame:switchPrimaryTab(index)
    if index == 2 then
        self:onClickTabQueue()
    else
        self:onClickTabJob()
    end
end

-- onClick handler of the MultiTextOption paging control (state is 1-based).
function FieldQueuePDAFrame:onClickPrimaryTab(state)
    self:switchPrimaryTab(state)
end

function FieldQueuePDAFrame:updateTabSelection()
    if self.primaryTabs == nil then return end
    local index = (self.activeTab == "queue") and 2 or 1
    for i, tab in ipairs(self.primaryTabs) do
        tab:setSelected(i == index)
    end
end

function FieldQueuePDAFrame:updateModeSelection()
    if self.modeBtnSimple1    ~= nil then self.modeBtnSimple1:setSelected(self.activeMode == "simple") end
    if self.modeBtnLadewagen1 ~= nil then self.modeBtnLadewagen1:setSelected(self.activeMode == "ladewagen") end
    if self.modeBtnDuengen1   ~= nil then self.modeBtnDuengen1:setSelected(self.activeMode == "duengen") end
    if self.modeBtnUnloader1  ~= nil then self.modeBtnUnloader1:setSelected(self.activeMode == "unloader") end
    if self.modeBtnSupplier1  ~= nil then self.modeBtnSupplier1:setSelected(self.activeMode == "supplier") end
end

function FieldQueuePDAFrame:onFrameOpen()
    FieldQueuePDAFrame:superClass().onFrameOpen(self)
    self._keyHeld = {}   -- reset hotkey debounce state (no keys held when the page opens)
    FieldQueue:loadCpCourseFiles()
    FieldQueue:refreshAdMarkers(FieldQueue:getEnteredVehicle())  -- live AD markers, no reload needed
    if g_currentMission:getIsServer() then
        FieldQueue:loadSavedQueues()
    end
    self:refreshAll()
    self:updateTabSelection()
    self:updateModeSelection()
    -- Combine-unloader is disabled for now (traffic problems): hide its mode button and never leave
    -- the user sitting on it. Re-enable by setting FieldQueue.ENABLE_UNLOADER = true.
    if not FieldQueue.ENABLE_UNLOADER then
        if self.modeBtnUnloader1 ~= nil then self.modeBtnUnloader1:setVisible(false) end
        if self.activeMode == "unloader" then self:onClickModeSimple() end
    end
    self:updateWaitColumnVisibility()   -- hide the unloader wait marker unless we're in a harvester
    self:setMenuButtonInfoDirty()   -- populate the footer action buttons for the active tab
end

function FieldQueuePDAFrame:onFrameClose()
    -- Remember the highlighted job so the FQ_CONTINUE keybind (Alt-C) continues from it instead of
    -- always job 1. Stored per vehicle on the client; read in FieldQueueSpec.onActionContinue.
    local vehicle = FieldQueue:getEnteredVehicle()
    if vehicle ~= nil and self.jobList ~= nil then
        local idx = self.jobList:getSelectedIndexInSection()
        if idx ~= nil and idx >= 1 then
            FieldQueue.menuJobSel = FieldQueue.menuJobSel or {}
            FieldQueue.menuJobSel[vehicle] = idx
        end
    end
    FieldQueuePDAFrame:superClass().onFrameClose(self)
end

-- Hidden in-menu hotkeys (no footer slot, no help-bar text): on the Job tab, Page Up / Page Down
-- reorder the selected job; on the Queue tab, Delete removes the selected saved queue. The click
-- handlers already guard (vehicle entered, item selected, queue not running), so a stray press is
-- a harmless no-op. keyEvent reaches the frame while its menu page is the active GUI; we call the
-- base handler first so list/text-input children keep their normal key behaviour.
function FieldQueuePDAFrame:keyEvent(unicode, sym, modifier, isDown)
    -- Which of our hotkeys is live on the current tab. We must CONSUME these (NOT pass them to the
    -- base handler), otherwise the list also reacts to Page Up/Page Down (jump to first/last) and
    -- Delete and hijacks the selection away from the job we just moved.
    self._keyHeld = self._keyHeld or {}
    local claimed = false
    if self.activeTab == "job" then
        claimed = (sym == Input.KEY_pageup or sym == Input.KEY_pagedown)
    elseif self.activeTab == "queue" then
        claimed = (sym == Input.KEY_delete)
    end
    if not claimed then
        if not isDown then self._keyHeld[sym] = nil end   -- avoid a stuck flag after a tab switch
        FieldQueuePDAFrame:superClass().keyEvent(self, unicode, sym, modifier, isDown)
        return
    end
    -- Our hotkey: handle it, debounced against auto-repeat (one press = one action), and do not
    -- forward it to the base handler / list.
    if not isDown then
        self._keyHeld[sym] = nil   -- released; the next press may act again
        return
    end
    if self._keyHeld[sym] then return end   -- still held: ignore the repeat
    self._keyHeld[sym] = true
    if sym == Input.KEY_delete then
        self:onClickDeleteSavedQueue()
    elseif sym == Input.KEY_pageup then
        self:onClickMoveJobUp()
    elseif sym == Input.KEY_pagedown then
        self:onClickMoveJobDown()
    end
end

--------------------------------------------------------
-- Outer tab switching
--------------------------------------------------------

function FieldQueuePDAFrame:onClickTabJob()
    self.activeTab = "job"
    self.panelJob:setVisible(true)
    self.panelQueue:setVisible(false)
    self:updateTabSelection()
    self:setMenuButtonInfoDirty()   -- swap footer to the Job-tab actions
end

function FieldQueuePDAFrame:onClickTabQueue()
    self.activeTab = "queue"
    self.panelJob:setVisible(false)
    self.panelQueue:setVisible(true)
    if self.panelQueue.updateAbsolutePosition ~= nil then
        self.panelQueue:updateAbsolutePosition()
    end
    self:updateTabSelection()
    self:refreshJobList()
    self:setMenuButtonInfoDirty()   -- swap footer to the Queue-tab actions
end

--------------------------------------------------------
-- Mode switching (within the Job tab)
--------------------------------------------------------

function FieldQueuePDAFrame:onClickModeSimple()
    self.activeMode = "simple"
    self:updateModeSelection()
    self.modePanelSimple:setVisible(true)
    self.modePanelLadewagen:setVisible(false)
    self.modePanelDuengen:setVisible(false)
    self.modePanelUnloader:setVisible(false)
    self.modePanelSupplier:setVisible(false)
    self.panelCpColumn:setVisible(true)
    -- Clear the unload selection so it doesn't leak into simple jobs
    self.selectedUnloadName = ""
    self.selectedUnloadText:setText("-")
    self.unloadAdList:setSelectedIndex(1, 1)
    self:updateWaitColumnVisibility()
end

-- The unloader wait marker only makes sense on a harvester (the vehicle the combine-unloader crew
-- services), so the wait column is shown only when the player sits in / pulls one. Self-propelled
-- combines and forage harvesters carry the Combine spec; pull-type foragers carry it on the implement.
function FieldQueuePDAFrame:isInHarvester()
    local vehicle = FieldQueue:getEnteredVehicle()
    if vehicle == nil then return false end
    if vehicle.spec_combine ~= nil then return true end
    if vehicle.getAttachedImplements ~= nil then
        for _, impl in pairs(vehicle:getAttachedImplements()) do
            if impl.object ~= nil and impl.object.spec_combine ~= nil then return true end
        end
    end
    return false
end

-- Show the wait column only in a harvester; otherwise hide it and drop any selection so a
-- non-harvester fieldwork job never carries an unloader wait marker.
function FieldQueuePDAFrame:updateWaitColumnVisibility()
    if self.fqWaitColumn == nil then return end
    local show = self:isInHarvester()
    self.fqWaitColumn:setVisible(show)
    if not show then
        self.selectedWaitName = ""
        if self.selectedWaitText ~= nil then self.selectedWaitText:setText("-") end
        if self.waitAdList ~= nil then self.waitAdList:setSelectedIndex(1, 1) end
    end
    -- With the wait column hidden, widen the return column to fill the whole panel; restore the single
    -- column width when it's shown. Widths come from existing elements so we don't hardcode normalized
    -- GUI units (the narrow width is captured once, before the first resize).
    if self.fqReturnListBox ~= nil then
        self._returnNarrowW = self._returnNarrowW or self.fqReturnListBox.size[1]
        local wideW = (self.modePanelSimple ~= nil and self.modePanelSimple.size[1]) or self._returnNarrowW
        local w = show and self._returnNarrowW or wideW
        self.fqReturnListBox:setSize(w, self.fqReturnListBox.size[2])
        if self.selectedReturnText ~= nil then
            self.selectedReturnText:setSize(w, self.selectedReturnText.size[2])
        end
    end
end

function FieldQueuePDAFrame:onClickModeLadewagen()
    self.activeMode = "ladewagen"
    self:updateModeSelection()
    self.modePanelSimple:setVisible(false)
    self.modePanelLadewagen:setVisible(true)
    self.modePanelDuengen:setVisible(false)
    self.modePanelUnloader:setVisible(false)
    self.modePanelSupplier:setVisible(false)
    self.panelCpColumn:setVisible(true)
    -- Clear the return selection so it doesn't leak into ladewagen jobs
    self.selectedReturnName = ""
    self.selectedReturnText:setText("-")
    self.returnAdList:setSelectedIndex(1, 1)
    self.selectedWaitName = ""
    self.selectedWaitText:setText("-")
    self.waitAdList:setSelectedIndex(1, 1)
end

function FieldQueuePDAFrame:onClickModeDuengen()
    self.activeMode = "duengen"
    self:updateModeSelection()
    self.modePanelSimple:setVisible(false)
    self.modePanelLadewagen:setVisible(false)
    self.modePanelDuengen:setVisible(true)
    self.modePanelUnloader:setVisible(false)
    self.modePanelSupplier:setVisible(false)
    self.panelCpColumn:setVisible(true)
    -- Clear selections that belong to the other modes
    self.selectedReturnName = ""
    self.selectedReturnText:setText("-")
    self.returnAdList:setSelectedIndex(1, 1)
    self.selectedUnloadName = ""
    self.selectedUnloadText:setText("-")
    self.unloadAdList:setSelectedIndex(1, 1)
    self.selectedWaitName = ""
    self.selectedWaitText:setText("-")
    self.waitAdList:setSelectedIndex(1, 1)
end

function FieldQueuePDAFrame:onClickModeUnloader()
    self.activeMode = "unloader"
    self:updateModeSelection()
    self.modePanelSimple:setVisible(false)
    self.modePanelLadewagen:setVisible(false)
    self.modePanelDuengen:setVisible(false)
    self.modePanelUnloader:setVisible(true)
    self.modePanelSupplier:setVisible(false)
    self.panelCpColumn:setVisible(false)  -- combine unloader runs no CP course
    -- Clear selections that belong to the other modes
    self.selectedReturnName = ""
    self.selectedReturnText:setText("-")
    self.returnAdList:setSelectedIndex(1, 1)
    self.selectedUnloadName = ""
    self.selectedUnloadText:setText("-")
    self.unloadAdList:setSelectedIndex(1, 1)
    self.selectedWaitName = ""
    self.selectedWaitText:setText("-")
    self.waitAdList:setSelectedIndex(1, 1)
end

function FieldQueuePDAFrame:onClickModeSupplier()
    self.activeMode = "supplier"
    self:updateModeSelection()
    self.modePanelSimple:setVisible(false)
    self.modePanelLadewagen:setVisible(false)
    self.modePanelDuengen:setVisible(false)
    self.modePanelUnloader:setVisible(false)
    self.modePanelSupplier:setVisible(true)
    self.panelCpColumn:setVisible(false)  -- supplier runs no CP course (pure AutoDrive shuttle)
    self:updateFillTypeText()             -- reflect the current fill-type selection in the supplier panel
    -- Clear selections that belong to the other modes
    self.selectedReturnName = ""
    self.selectedReturnText:setText("-")
    self.returnAdList:setSelectedIndex(1, 1)
    self.selectedUnloadName = ""
    self.selectedUnloadText:setText("-")
    self.unloadAdList:setSelectedIndex(1, 1)
    self.selectedWaitName = ""
    self.selectedWaitText:setText("-")
    self.waitAdList:setSelectedIndex(1, 1)
end

--------------------------------------------------------
-- List selection
--------------------------------------------------------

function FieldQueuePDAFrame:onListSelectionChanged(list, section, index)
    if self.suppressSelectionUpdate then return end
    if list == self.adGroupList then
        self:applyAdGroupFilter()
    elseif list == self.cpFolderList then
        self:applyCpFolderFilter()
    elseif list == self.adList then
        if index >= 1 and index <= #self.adNames then
            self.selectedAdName = self.adNames[index]
            self.selectedAdText:setText(self.selectedAdName)
        end
    elseif list == self.returnAdList then
        if index <= 1 then
            self.selectedReturnName = ""
            self.selectedReturnText:setText("-")
        elseif index <= #self.returnAdNames then
            self.selectedReturnName = self.returnAdNames[index]
            self.selectedReturnText:setText(self.selectedReturnName)
        end
    elseif list == self.waitAdList then
        if index <= 1 then
            self.selectedWaitName = ""
            self.selectedWaitText:setText("-")
        elseif index <= #self.waitAdNames then
            self.selectedWaitName = self.waitAdNames[index]
            self.selectedWaitText:setText(self.selectedWaitName)
        end
    elseif list == self.unloadAdList then
        if index <= 1 then
            self.selectedUnloadName = ""
            self.selectedUnloadText:setText("-")
        elseif index <= #self.unloadAdNames then
            self.selectedUnloadName = self.unloadAdNames[index]
            self.selectedUnloadText:setText(self.selectedUnloadName)
        end
    elseif list == self.ladewagenReturnList then
        if index <= 1 then
            self.selectedLadewagenReturnName = ""
            self.selectedLadewagenReturnText:setText("-")
        elseif index <= #self.ladewagenReturnNames then
            self.selectedLadewagenReturnName = self.ladewagenReturnNames[index]
            self.selectedLadewagenReturnText:setText(self.selectedLadewagenReturnName)
        end
    elseif list == self.duengenFillupList then
        if index <= 1 then
            self.selectedDuengenFillupName = ""
            self.selectedDuengenFillupText:setText("-")
        elseif index <= #self.duengenFillupNames then
            self.selectedDuengenFillupName = self.duengenFillupNames[index]
            self.selectedDuengenFillupText:setText(self.selectedDuengenFillupName)
        end
    elseif list == self.duengenReturnList then
        if index <= 1 then
            self.selectedDuengenReturnName = ""
            self.selectedDuengenReturnText:setText("-")
        elseif index <= #self.duengenReturnNames then
            self.selectedDuengenReturnName = self.duengenReturnNames[index]
            self.selectedDuengenReturnText:setText(self.selectedDuengenReturnName)
        end
    elseif list == self.unloaderDumpList then
        if index <= 1 then
            self.selectedUnloaderDumpName = ""
            self.selectedUnloaderDumpText:setText("-")
        elseif index <= #self.unloaderDumpNames then
            self.selectedUnloaderDumpName = self.unloaderDumpNames[index]
            self.selectedUnloaderDumpText:setText(self.selectedUnloaderDumpName)
        end
    elseif list == self.unloaderReturnList then
        if index <= 1 then
            self.selectedUnloaderReturnName = ""
            self.selectedUnloaderReturnText:setText("-")
        elseif index <= #self.unloaderReturnNames then
            self.selectedUnloaderReturnName = self.unloaderReturnNames[index]
            self.selectedUnloaderReturnText:setText(self.selectedUnloaderReturnName)
        end
    elseif list == self.supplierSourceList then
        if index <= 1 then
            self.selectedSupplierSourceName = ""
            self.selectedSupplierSourceText:setText("-")
        elseif index <= #self.supplierSourceNames then
            self.selectedSupplierSourceName = self.supplierSourceNames[index]
            self.selectedSupplierSourceText:setText(self.selectedSupplierSourceName)
        end
    elseif list == self.supplierReturnList then
        if index <= 1 then
            self.selectedSupplierReturnName = ""
            self.selectedSupplierReturnText:setText("-")
        elseif index <= #self.supplierReturnNames then
            self.selectedSupplierReturnName = self.supplierReturnNames[index]
            self.selectedSupplierReturnText:setText(self.selectedSupplierReturnName)
        end
    end
end

--------------------------------------------------------
-- AD group filter
--------------------------------------------------------

function FieldQueuePDAFrame:buildAdGroupList()
    local groupSet = {}
    for _, marker in pairs(FieldQueue.adMarkers) do
        if marker.group ~= "" then
            groupSet[marker.group] = true
        end
    end
    local filterAll = g_i18n:getText("fq_filterAll")
    self.adGroups = {filterAll}
    for group, _ in pairs(groupSet) do
        table.insert(self.adGroups, group)
    end
    table.sort(self.adGroups, function(a, b)
        if a == filterAll then return true end
        if b == filterAll then return false end
        return a < b
    end)
    self.adGroupList:setDataSource(self)
    self.adGroupList:reloadData()
end

function FieldQueuePDAFrame:applyAdGroupFilter()
    self.suppressSelectionUpdate = true
    local idx = self.adGroupList:getSelectedIndexInSection()
    self.adNames = {}
    if idx == nil or idx <= 1 then
        for name, _ in pairs(FieldQueue.adMarkers) do
            table.insert(self.adNames, name)
        end
    else
        local sel = self.adGroups[idx]
        for name, marker in pairs(FieldQueue.adMarkers) do
            if marker.group == sel then
                table.insert(self.adNames, name)
            end
        end
    end
    table.sort(self.adNames)
    self.adList:reloadData()
    if self.selectedAdName ~= nil then
        for i, name in ipairs(self.adNames) do
            if name == self.selectedAdName then
                self.adList:setSelectedIndex(i, 1)
                break
            end
        end
    end

    -- All optional-marker lists share the same AD name pool (leading "---" = none)
    self.returnAdNames        = {"---"}
    self.waitAdNames          = {"---"}
    self.unloadAdNames        = {"---"}
    self.ladewagenReturnNames = {"---"}
    self.duengenFillupNames   = {"---"}
    self.duengenReturnNames   = {"---"}
    self.unloaderDumpNames    = {"---"}
    self.unloaderReturnNames  = {"---"}
    self.supplierSourceNames  = {"---"}
    self.supplierReturnNames  = {"---"}
    for _, name in ipairs(self.adNames) do
        table.insert(self.returnAdNames, name)
        table.insert(self.waitAdNames, name)
        table.insert(self.unloadAdNames, name)
        table.insert(self.ladewagenReturnNames, name)
        table.insert(self.duengenFillupNames, name)
        table.insert(self.duengenReturnNames, name)
        table.insert(self.unloaderDumpNames, name)
        table.insert(self.unloaderReturnNames, name)
        table.insert(self.supplierSourceNames, name)
        table.insert(self.supplierReturnNames, name)
    end

    local function reselect(list, names, selectedName)
        list:reloadData()
        if selectedName ~= nil and selectedName ~= "" then
            for i, name in ipairs(names) do
                if name == selectedName then
                    list:setSelectedIndex(i, 1)
                    break
                end
            end
        end
    end
    reselect(self.returnAdList,        self.returnAdNames,        self.selectedReturnName)
    reselect(self.waitAdList,          self.waitAdNames,          self.selectedWaitName)
    reselect(self.unloadAdList,        self.unloadAdNames,        self.selectedUnloadName)
    reselect(self.ladewagenReturnList, self.ladewagenReturnNames, self.selectedLadewagenReturnName)
    reselect(self.duengenFillupList,   self.duengenFillupNames,   self.selectedDuengenFillupName)
    reselect(self.duengenReturnList,   self.duengenReturnNames,   self.selectedDuengenReturnName)
    reselect(self.unloaderDumpList,    self.unloaderDumpNames,    self.selectedUnloaderDumpName)
    reselect(self.unloaderReturnList,  self.unloaderReturnNames,  self.selectedUnloaderReturnName)
    reselect(self.supplierSourceList,  self.supplierSourceNames,  self.selectedSupplierSourceName)
    reselect(self.supplierReturnList,  self.supplierReturnNames,  self.selectedSupplierReturnName)
    self.suppressSelectionUpdate = false
end

--------------------------------------------------------
-- CP folder filter
--------------------------------------------------------

function FieldQueuePDAFrame:buildCpFolderList()
    local folderSet = {}
    for name, _ in pairs(FieldQueue.cpCourseFiles) do
        local folder = name:match("^([^/]+)/")
        if folder then folderSet[folder] = true end
    end
    local filterAll = g_i18n:getText("fq_filterAll")
    self.cpFolders = {filterAll}
    for folder, _ in pairs(folderSet) do
        table.insert(self.cpFolders, folder)
    end
    table.sort(self.cpFolders, function(a, b)
        if a == filterAll then return true end
        if b == filterAll then return false end
        return a < b
    end)
    self.cpFolderList:setDataSource(self)
    self.cpFolderList:reloadData()
end

function FieldQueuePDAFrame:applyCpFolderFilter()
    local idx = self.cpFolderList:getSelectedIndexInSection()
    self.courseNames = {}
    if idx == nil or idx <= 1 then
        for name, _ in pairs(FieldQueue.cpCourseFiles) do
            table.insert(self.courseNames, name)
        end
    else
        local sel = self.cpFolders[idx]
        local prefix = sel .. "/"
        for name, _ in pairs(FieldQueue.cpCourseFiles) do
            if name:sub(1, #prefix) == prefix then
                table.insert(self.courseNames, name)
            end
        end
    end
    table.sort(self.courseNames)
    self.courseList:reloadData()
end

--------------------------------------------------------
-- Fill type selector (Düngen mode)
--------------------------------------------------------

-- Vehicle consumables that show up as fill units but are never applied to a field,
-- so they should not appear in the Düngen fill-type selector.
FieldQueuePDAFrame.EXCLUDED_FILL_TYPES = {
    UNKNOWN = true, DEF = true, AIR = true, DIESEL = true,
    ELECTRICCHARGE = true, METHANE = true,
}

-- Build the list of fill types the entered vehicle (and its implements) can hold,
-- so the Düngen mode only offers fill types the spreader actually supports.
function FieldQueuePDAFrame:buildFillTypeList()
    self.fillTypeNames  = {}
    self.fillTypeTitles = {}
    local seen = {}
    local vehicle = FieldQueue:getEnteredVehicle()

    local function collect(v)
        if v == nil or v.getFillUnits == nil or v.getFillUnitSupportedFillTypes == nil then return end
        for i = 1, #v:getFillUnits() do
            local supported = v:getFillUnitSupportedFillTypes(i)
            if supported ~= nil then
                for fillTypeIndex, isSupported in pairs(supported) do
                    if isSupported and not seen[fillTypeIndex] then
                        local title = g_fillTypeManager:getFillTypeTitleByIndex(fillTypeIndex)
                        local ft    = g_fillTypeManager:getFillTypeByIndex(fillTypeIndex)
                        if ft ~= nil and ft.name ~= nil
                                and not FieldQueuePDAFrame.EXCLUDED_FILL_TYPES[ft.name] then
                            seen[fillTypeIndex] = true
                            table.insert(self.fillTypeNames,  ft.name)
                            table.insert(self.fillTypeTitles, title or ft.name)
                        end
                    end
                end
            end
        end
    end

    collect(vehicle)
    if vehicle ~= nil and vehicle.getAttachedImplements ~= nil then
        for _, impl in ipairs(vehicle:getAttachedImplements()) do
            if impl.object ~= nil then collect(impl.object) end
        end
    end

    if self.selectedFillTypeIdx < 1 or self.selectedFillTypeIdx > #self.fillTypeNames then
        self.selectedFillTypeIdx = (#self.fillTypeNames > 0) and 1 or 0
    end
    self:updateFillTypeText()
end

function FieldQueuePDAFrame:updateFillTypeText()
    local label = "-"
    if self.selectedFillTypeIdx >= 1 and self.selectedFillTypeIdx <= #self.fillTypeTitles then
        label = self.fillTypeTitles[self.selectedFillTypeIdx]
    end
    self.selectedFillTypeText:setText(label)
    -- The Supplier panel shares the same fill-type selection but has its own display element.
    if self.selectedSupplierFillTypeText ~= nil then
        self.selectedSupplierFillTypeText:setText(label)
    end
end

function FieldQueuePDAFrame:onClickFillTypePrev()
    if #self.fillTypeNames == 0 then return end
    self.selectedFillTypeIdx = self.selectedFillTypeIdx - 1
    if self.selectedFillTypeIdx < 1 then self.selectedFillTypeIdx = #self.fillTypeNames end
    self:updateFillTypeText()
end

function FieldQueuePDAFrame:onClickFillTypeNext()
    if #self.fillTypeNames == 0 then return end
    self.selectedFillTypeIdx = self.selectedFillTypeIdx + 1
    if self.selectedFillTypeIdx > #self.fillTypeNames then self.selectedFillTypeIdx = 1 end
    self:updateFillTypeText()
end

--------------------------------------------------------
-- Live queue status (Queue tab)
--------------------------------------------------------

FieldQueuePDAFrame.PHASE_LABELS = {
    IDLE            = "fq_phaseIdle",
    AD_DRIVING      = "fq_phaseDriving",
    CP_WORKING      = "fq_phaseWorking",
    FIELD_CYCLE     = "fq_phaseCycle",
    FERTILIZE_CYCLE = "fq_phaseFertilize",
    UNLOADER_CYCLE  = "fq_phaseUnloader",
    SUPPLY_CYCLE    = "fq_phaseSupply",
    SUPPLY_RETURNING= "fq_phaseReturning",
    AD_RETURNING    = "fq_phaseReturning",
    ERROR           = "fq_phaseError",
    FINISHED        = "fq_phaseFinished",
}

function FieldQueuePDAFrame:refreshStatus()
    if self.statusText == nil then return end
    local vehicle = FieldQueue:getEnteredVehicle()
    local queue   = vehicle ~= nil and FieldQueue.queues[vehicle] or nil
    if queue == nil or #queue.jobs == 0 then
        self.statusText:setText(g_i18n:getText("fq_statusIdle"))
        return
    end
    local phase = g_i18n:getText(FieldQueuePDAFrame.PHASE_LABELS[queue.state] or "fq_phaseIdle")
    if queue.isRunning then
        self.statusText:setText(string.format(g_i18n:getText("fq_statusRunning"),
            queue.currentJobIndex or 1, #queue.jobs, phase))
    elseif queue.resumable and queue.currentJobIndex ~= nil
            and queue.currentJobIndex >= 1 and queue.currentJobIndex <= #queue.jobs then
        -- Restored from a save while it was running → Start will continue from here.
        self.statusText:setText(string.format(g_i18n:getText("fq_statusResumable"),
            queue.currentJobIndex, #queue.jobs))
    elseif queue.state == FieldQueue.STATE.FINISHED then
        self.statusText:setText(g_i18n:getText("fq_phaseFinished"))
    else
        self.statusText:setText(g_i18n:getText("fq_statusIdle"))
    end
end

--------------------------------------------------------
-- Job list
--------------------------------------------------------

function FieldQueuePDAFrame:refreshJobList()
    -- Remember the selection so a reload (e.g. when a reorder syncs back from the server in MP) keeps
    -- the highlighted job instead of snapping to the top.
    local prevSel = self.jobList ~= nil and self.jobList:getSelectedIndexInSection() or nil
    self.jobItems = {}
    local vehicle = FieldQueue:getEnteredVehicle()
    if vehicle ~= nil then
        local queue = FieldQueue.queues[vehicle]
        if queue ~= nil then
            for i, job in ipairs(queue.jobs) do
                local adOk   = FieldQueue.adMarkers[job.adTargetName] ~= nil
                local revTag = job.reverseOnField and " [R]" or ""
                local retTag = (job.adReturnName ~= nil and job.adReturnName ~= "")
                               and ("  =>  " .. job.adReturnName) or ""
                local label
                if (job.adMode or 1) == 5 then
                    -- Combine-unloader: field  =>  dump  (no CP course)
                    local dump = (job.adSecondName ~= nil and job.adSecondName ~= "") and job.adSecondName or "?"
                    label = string.format("[%d] %s  =>  %s%s  [UNLOADER]", i, job.adTargetName, dump, retTag)
                    if not adOk then label = label .. "  [MISSING]" end
                elseif (job.adMode or 1) == 3 then
                    -- Supplier: source  ->  field [fillType]  (no CP course)
                    local src = (job.adSecondName ~= nil and job.adSecondName ~= "") and job.adSecondName or "?"
                    local ftTag = (job.fillTypeName ~= nil and job.fillTypeName ~= "")
                                  and (" [" .. job.fillTypeName .. "]") or ""
                    label = string.format("[%d] %s  ->  %s%s%s  [SUPPLY]", i, src, job.adTargetName, ftTag, retTag)
                    if not adOk then label = label .. "  [MISSING]" end
                else
                    local courseOk  = FieldQueue.cpCourseFiles[job.cpCourseName] ~= nil
                                   or FieldQueue.courses[job.cpCourseName] ~= nil
                    local destLabel = job.adTargetName
                    if (job.adMode or 1) == 2 and job.adSecondName ~= nil and job.adSecondName ~= "" then
                        destLabel = destLabel .. "/" .. job.adSecondName
                    elseif (job.adMode or 1) == 4 then
                        local ftTag     = (job.fillTypeName ~= nil and job.fillTypeName ~= "")
                                          and (" [" .. job.fillTypeName .. "]") or ""
                        local fillupTag = (job.adSecondName ~= nil and job.adSecondName ~= "")
                                          and ("  <=  " .. job.adSecondName) or ""
                        destLabel = destLabel .. fillupTag .. ftTag
                    end
                    label = string.format("[%d] %s  ->  %s%s%s",
                        i, destLabel, job.cpCourseName, revTag, retTag)
                    if not adOk then
                        label = label .. "  [MISSING]"
                    elseif not courseOk then
                        -- CP course files live per-machine, so this check only sees the LOCAL disk. In
                        -- MP another player's perfectly valid course would read as missing here (the
                        -- server loads it via that player's client at start) -> soften to a hint. In SP
                        -- the local disk is authoritative, so keep the hard flag.
                        local isMp = g_currentMission.missionDynamicInfo ~= nil
                                     and g_currentMission.missionDynamicInfo.isMultiplayer
                        label = label .. (isMp and "  [COURSE?]" or "  [MISSING]")
                    end
                end
                table.insert(self.jobItems, label)
            end
        end
    end
    self.jobList:setDataSource(self)
    self.jobList:reloadData()
    if prevSel ~= nil and #self.jobItems > 0 then
        self.jobList:setSelectedIndex(math.min(prevSel, #self.jobItems), 1)
    end
    self:refreshStatus()
end

--------------------------------------------------------
-- Saved queue list
--------------------------------------------------------

function FieldQueuePDAFrame:refreshSavedQueueList()
    self.savedQueueNames = {}
    for name, _ in pairs(FieldQueue.savedQueues) do
        table.insert(self.savedQueueNames, name)
    end
    table.sort(self.savedQueueNames)
    self.savedQueueList:setDataSource(self)
    self.savedQueueList:reloadData()
end

function FieldQueuePDAFrame:refreshAll()
    self.selectedAdName     = nil
    self.selectedReturnName = ""
    self.selectedUnloadName = ""
    self.selectedLadewagenReturnName = ""
    self.selectedDuengenFillupName = ""
    self.selectedDuengenReturnName = ""
    self.selectedUnloaderDumpName   = ""
    self.selectedUnloaderReturnName = ""
    self.selectedSupplierSourceName = ""
    self.selectedSupplierReturnName = ""
    self.selectedAdText:setText("-")
    self.selectedReturnText:setText("-")
    self.selectedUnloadText:setText("-")
    self.selectedLadewagenReturnText:setText("-")
    self.selectedDuengenFillupText:setText("-")
    self.selectedDuengenReturnText:setText("-")
    self.selectedUnloaderDumpText:setText("-")
    self.selectedUnloaderReturnText:setText("-")
    self.selectedSupplierSourceText:setText("-")
    self.selectedSupplierReturnText:setText("-")

    -- Land on the job tab, but KEEP the last-used mode (remembered across menu open/close).
    self.activeTab  = "job"
    self.activeMode = self.activeMode or "simple"
    self.panelJob:setVisible(true)
    self.panelQueue:setVisible(false)
    local m = self.activeMode
    self.modePanelSimple:setVisible(m == "simple")
    self.modePanelLadewagen:setVisible(m == "ladewagen")
    self.modePanelDuengen:setVisible(m == "duengen")
    self.modePanelUnloader:setVisible(m == "unloader")
    self.modePanelSupplier:setVisible(m == "supplier")
    self.panelCpColumn:setVisible(m ~= "unloader" and m ~= "supplier")  -- pure-AD modes hide the CP column

    self.adList:setDataSource(self)
    self.returnAdList:setDataSource(self)
    self.waitAdList:setDataSource(self)
    self.unloadAdList:setDataSource(self)
    self.ladewagenReturnList:setDataSource(self)
    self.duengenFillupList:setDataSource(self)
    self.duengenReturnList:setDataSource(self)
    self.unloaderDumpList:setDataSource(self)
    self.unloaderReturnList:setDataSource(self)
    self.supplierSourceList:setDataSource(self)
    self.supplierReturnList:setDataSource(self)
    self.courseList:setDataSource(self)
    self:buildAdGroupList()
    self:buildCpFolderList()
    self:buildFillTypeList()
    self:applyAdGroupFilter()
    self:applyCpFolderFilter()
    self:refreshJobList()
    self:refreshSavedQueueList()
end

--------------------------------------------------------
-- Data source callbacks
--------------------------------------------------------

function FieldQueuePDAFrame:getNumberOfItemsInSection(list, section)
    if list == self.adGroupList    then return #self.adGroups end
    if list == self.adList         then return #self.adNames end
    if list == self.returnAdList   then return #self.returnAdNames end
    if list == self.waitAdList     then return #self.waitAdNames end
    if list == self.unloadAdList   then return #self.unloadAdNames end
    if list == self.ladewagenReturnList then return #self.ladewagenReturnNames end
    if list == self.duengenFillupList then return #self.duengenFillupNames end
    if list == self.duengenReturnList then return #self.duengenReturnNames end
    if list == self.unloaderDumpList   then return #self.unloaderDumpNames end
    if list == self.unloaderReturnList then return #self.unloaderReturnNames end
    if list == self.supplierSourceList then return #self.supplierSourceNames end
    if list == self.supplierReturnList then return #self.supplierReturnNames end
    if list == self.cpFolderList   then return #self.cpFolders end
    if list == self.courseList     then return #self.courseNames end
    if list == self.jobList        then return #self.jobItems end
    if list == self.savedQueueList then return #self.savedQueueNames end
    return 0
end

function FieldQueuePDAFrame:populateCellForItemInSection(list, section, index, cell)
    if list == self.adGroupList then
        cell.attributes.listItemText:setText(self.adGroups[index])
    elseif list == self.adList then
        cell.attributes.listItemText:setText(self.adNames[index])
    elseif list == self.returnAdList then
        cell.attributes.listItemText:setText(self.returnAdNames[index])
    elseif list == self.waitAdList then
        cell.attributes.listItemText:setText(self.waitAdNames[index])
    elseif list == self.unloadAdList then
        cell.attributes.listItemText:setText(self.unloadAdNames[index])
    elseif list == self.ladewagenReturnList then
        cell.attributes.listItemText:setText(self.ladewagenReturnNames[index])
    elseif list == self.duengenFillupList then
        cell.attributes.listItemText:setText(self.duengenFillupNames[index])
    elseif list == self.duengenReturnList then
        cell.attributes.listItemText:setText(self.duengenReturnNames[index])
    elseif list == self.unloaderDumpList then
        cell.attributes.listItemText:setText(self.unloaderDumpNames[index])
    elseif list == self.unloaderReturnList then
        cell.attributes.listItemText:setText(self.unloaderReturnNames[index])
    elseif list == self.supplierSourceList then
        cell.attributes.listItemText:setText(self.supplierSourceNames[index])
    elseif list == self.supplierReturnList then
        cell.attributes.listItemText:setText(self.supplierReturnNames[index])
    elseif list == self.cpFolderList then
        cell.attributes.listItemText:setText(self.cpFolders[index])
    elseif list == self.courseList then
        cell.attributes.listItemText:setText(self.courseNames[index])
    elseif list == self.jobList then
        cell.attributes.jobItemText:setText(self.jobItems[index])
    elseif list == self.savedQueueList then
        cell.attributes.listItemText:setText(self.savedQueueNames[index])
    end
end

--------------------------------------------------------
-- Button handlers
--------------------------------------------------------

function FieldQueuePDAFrame:onClickAddJob()
    local vehicle = FieldQueue:getEnteredVehicle()
    if vehicle == nil then
        print("[FieldQueue] No vehicle entered!")
        return
    end
    if self.selectedAdName == nil or self.selectedAdName == "" then
        print("[FieldQueue] No AD destination selected!")
        return
    end
    local adName       = self.selectedAdName
    local courseName   = ""
    local adReturnName = ""
    local adSecondName = ""
    local fillTypeName = ""
    local adWaitName   = ""
    local adMode       = 1

    -- The combine-unloader and the supplier are pure AutoDrive (no CP course); every other mode runs one.
    if self.activeMode ~= "unloader" and self.activeMode ~= "supplier" then
        local courseIdx = self.courseList:getSelectedIndexInSection()
        if courseIdx == nil or courseIdx < 1 or courseIdx > #self.courseNames then
            print("[FieldQueue] No CP course selected!")
            return
        end
        courseName = self.courseNames[courseIdx]
    end

    if self.activeMode == "simple" then
        adReturnName = self.selectedReturnName or ""
        adWaitName   = self.selectedWaitName or ""   -- combine-unloader crew wait spot for this field

    elseif self.activeMode == "ladewagen" then
        adSecondName = self.selectedUnloadName or ""
        adReturnName = self.selectedLadewagenReturnName or ""
        adMode       = (adSecondName ~= "") and 2 or 1
    elseif self.activeMode == "unloader" then
        adSecondName = self.selectedUnloaderDumpName or ""
        adReturnName = self.selectedUnloaderReturnName or ""
        -- Combine-unloader needs a dump point (AD second marker)
        if adSecondName == "" then
            print("[FieldQueue] Combine Unloader mode: unload point required!")
            g_currentMission:addIngameNotification(
                FSBaseMission.INGAME_NOTIFICATION_CRITICAL,
                "[FieldQueue] " .. g_i18n:getText("fq_notifUnloaderIncomplete")
            )
            return
        end
        adMode = 5
    elseif self.activeMode == "duengen" then
        adSecondName = self.selectedDuengenFillupName or ""
        adReturnName = self.selectedDuengenReturnName or ""
        if self.selectedFillTypeIdx >= 1 and self.selectedFillTypeIdx <= #self.fillTypeNames then
            fillTypeName = self.fillTypeNames[self.selectedFillTypeIdx]
        end
        -- Fertilize jobs need both a fillup point and a fill type
        if adSecondName == "" or fillTypeName == "" then
            print("[FieldQueue] Fertilize mode: fillup point and fill type required!")
            g_currentMission:addIngameNotification(
                FSBaseMission.INGAME_NOTIFICATION_CRITICAL,
                "[FieldQueue] " .. g_i18n:getText("fq_notifDuengenIncomplete")
            )
            return
        end
        adMode = 4
    elseif self.activeMode == "supplier" then
        -- Supplier: AD destination (column 1) is the delivery field + pairing key; the source is the
        -- AD second marker; the fill type tells AD what to load at the source (mode 2 PickupAndDeliver).
        adSecondName = self.selectedSupplierSourceName or ""
        adReturnName = self.selectedSupplierReturnName or ""
        if self.selectedFillTypeIdx >= 1 and self.selectedFillTypeIdx <= #self.fillTypeNames then
            fillTypeName = self.fillTypeNames[self.selectedFillTypeIdx]
        end
        if adSecondName == "" or fillTypeName == "" then
            print("[FieldQueue] Supplier mode: source point and fill type required!")
            g_currentMission:addIngameNotification(
                FSBaseMission.INGAME_NOTIFICATION_CRITICAL,
                "[FieldQueue] " .. g_i18n:getText("fq_notifSupplyIncomplete")
            )
            return
        end
        adMode = 3
    end

    FieldQueue:addJob(vehicle, adName, courseName, adReturnName, adMode, adSecondName, fillTypeName, adWaitName)
    self:refreshJobList()
    if adMode == 5 then
        -- Combine-unloader is a single-job queue (it serves one harvester) -- make that clear.
        g_currentMission:addIngameNotification(FSBaseMission.INGAME_NOTIFICATION_OK,
            "[FieldQueue] " .. g_i18n:getText("fq_notifUnloaderSingleJob"))
    else
        g_currentMission:addIngameNotification(
            FSBaseMission.INGAME_NOTIFICATION_OK,
            string.format("[FieldQueue] " .. g_i18n:getText("fq_notifJobAdded"), adName, courseName)
        )
    end
end

function FieldQueuePDAFrame:onClickDeleteJob()
    local vehicle = FieldQueue:getEnteredVehicle()
    if vehicle == nil then return end
    local queue = FieldQueue.queues[vehicle]
    if queue == nil or #queue.jobs == 0 or queue.isRunning then return end
    local idx = self.jobList:getSelectedIndexInSection()
    if idx == nil or idx < 1 or idx > #queue.jobs then return end
    FieldQueue:deleteJob(vehicle, idx)
end

function FieldQueuePDAFrame:onClickMoveJobUp()
    self:moveSelectedJob(-1)
end

function FieldQueuePDAFrame:onClickMoveJobDown()
    self:moveSelectedJob(1)
end

function FieldQueuePDAFrame:moveSelectedJob(direction)
    local vehicle = FieldQueue:getEnteredVehicle()
    if vehicle == nil then return end
    local queue = FieldQueue.queues[vehicle]
    if queue == nil or #queue.jobs == 0 or queue.isRunning then return end
    local idx = self.jobList:getSelectedIndexInSection()
    if idx == nil or idx < 1 or idx > #queue.jobs then return end
    local target = idx + direction
    if target < 1 or target > #queue.jobs then return end
    FieldQueue:moveJob(vehicle, idx, direction)
    -- Keep the moved job selected. _reorderSel also rides through the server's confirmation in MP
    -- (applied once in FQQueueUpdateEvent:run) so the selection doesn't snap back to the top when the
    -- synced queue re-renders the list a few frames later.
    self._reorderSel = target
    self:refreshJobList()
    self.jobList:setSelectedIndex(target, 1)
end

function FieldQueuePDAFrame:onClickSaveQueue()
    local vehicle = FieldQueue:getEnteredVehicle()
    if vehicle == nil then
        print("[FieldQueue] No vehicle entered!")
        return
    end
    local queue = FieldQueue.queues[vehicle]
    if queue == nil or #queue.jobs == 0 then
        print("[FieldQueue] Queue is empty!")
        return
    end

    -- Suggest a default name: <firstJobTarget>_<n>Jobs
    local firstName   = queue.jobs[1].adTargetName:gsub("[^%w%-_]", "_")
    local defaultText = string.format("%s_%dJobs", firstName, #queue.jobs)

    -- Use the base-game text-input dialog (same window Courseplay uses to save a
    -- course): a titled popup with a text field plus OK / Cancel buttons.
    TextInputDialog.show(
        self.onSaveQueueNameEntered,            -- callback(target, text, clickOk, args)
        self,                                   -- target
        defaultText,                            -- prefilled text
        g_i18n:getText("fq_dlgSaveTitle"),      -- prompt shown above the field
        g_i18n:getText("fq_labelName"),         -- IME / placeholder hint
        50,                                     -- max characters
        g_i18n:getText("fq_btnSave"),           -- confirm-button caption
        vehicle                                 -- passed back as args
    )
end

function FieldQueuePDAFrame:onSaveQueueNameEntered(text, clickOk, vehicle)
    if not clickOk or vehicle == nil then return end
    if text == nil then return end
    -- Keep the original name (incl. ä/ö/ü) for display; saveQueueToFile sanitizes only the on-disk
    -- file name. (Sanitizing here turned each umlaut byte into "_", e.g. "Gülle" → "G__lle".)
    local name = (text:gsub("^%s*(.-)%s*$", "%1"))   -- trim surrounding whitespace
    if name == "" then return end
    if FieldQueue:saveQueueToFile(vehicle, name) then
        self:refreshSavedQueueList()
        g_currentMission:addIngameNotification(
            FSBaseMission.INGAME_NOTIFICATION_OK,
            string.format("[FieldQueue] " .. g_i18n:getText("fq_notifQueueSaved"), name)
        )
    end
end

function FieldQueuePDAFrame:onClickLoadQueue()
    local vehicle = FieldQueue:getEnteredVehicle()
    if vehicle == nil then
        print("[FieldQueue] No vehicle entered!")
        return
    end
    local idx = self.savedQueueList:getSelectedIndexInSection()
    if idx == nil or idx < 1 or idx > #self.savedQueueNames then
        print("[FieldQueue] No saved queue selected!")
        return
    end
    local queueName = self.savedQueueNames[idx]
    if FieldQueue:loadSavedQueueIntoVehicle(vehicle, queueName) then
        self:refreshJobList()
        g_currentMission:addIngameNotification(
            FSBaseMission.INGAME_NOTIFICATION_OK,
            string.format("[FieldQueue] " .. g_i18n:getText("fq_notifQueueLoaded"), queueName)
        )
    end
end

function FieldQueuePDAFrame:onClickStart()
    local vehicle = FieldQueue:getEnteredVehicle()
    if vehicle == nil then
        print("[FieldQueue] No vehicle entered!")
        return
    end
    FieldQueue:startQueue(vehicle)
    if g_currentMission.onToggleMenu ~= nil then
        g_currentMission:onToggleMenu()
    end
end

-- Adopt a manually-started CP run: the queue continues from the selected job once CP finishes.
function FieldQueuePDAFrame:onClickContinueFromJob()
    local vehicle = FieldQueue:getEnteredVehicle()
    if vehicle == nil then
        print("[FieldQueue] No vehicle entered!")
        return
    end
    local queue = FieldQueue.queues[vehicle]
    if queue == nil or #queue.jobs == 0 then
        print("[FieldQueue] Queue is empty!")
        return
    end
    if queue.isRunning then
        print("[FieldQueue] Queue is already running!")
        return
    end
    local idx = self.jobList:getSelectedIndexInSection()
    if idx == nil or idx < 1 or idx > #queue.jobs then
        print("[FieldQueue] No job selected in the queue!")
        return
    end
    -- Courseplay must already be running on this vehicle (client-side check; server re-checks).
    if vehicle.getIsCpFieldWorkActive == nil or not vehicle:getIsCpFieldWorkActive() then
        g_currentMission:addIngameNotification(FSBaseMission.INGAME_NOTIFICATION_CRITICAL,
            "[FieldQueue] " .. g_i18n:getText("fq_notifContinueNoCp"))
        return
    end
    FieldQueue:continueFromJob(vehicle, idx)
    if g_currentMission.onToggleMenu ~= nil then
        g_currentMission:onToggleMenu()  -- close the menu so you can watch it run
    end
end

function FieldQueuePDAFrame:onClickDeleteSavedQueue()
    local idx = self.savedQueueList:getSelectedIndexInSection()
    if idx == nil or idx < 1 or idx > #self.savedQueueNames then
        print("[FieldQueue] No saved queue selected!")
        return
    end
    -- Confirm first — deleting a saved queue is irreversible.
    self._pendingDeleteName = self.savedQueueNames[idx]
    YesNoDialog.show(
        self.onConfirmDeleteSavedQueue, self,
        string.format(g_i18n:getText("fq_confirmDeleteSaved"), self._pendingDeleteName)
    )
end

function FieldQueuePDAFrame:onConfirmDeleteSavedQueue(clickOk)
    local name = self._pendingDeleteName
    self._pendingDeleteName = nil
    if not clickOk or name == nil then return end
    if FieldQueue:deleteSavedQueue(name) then
        self:refreshSavedQueueList()
        g_currentMission:addIngameNotification(
            FSBaseMission.INGAME_NOTIFICATION_OK,
            string.format("[FieldQueue] " .. g_i18n:getText("fq_notifQueueDeleted"), name)
        )
    end
end

function FieldQueuePDAFrame:onClickStop()
    local vehicle = FieldQueue:getEnteredVehicle()
    if vehicle == nil then return end
    FieldQueue:stopQueue(vehicle)
    self:refreshJobList()
end

--------------------------------------------------------
-- Registration
--------------------------------------------------------

function FieldQueuePDAFrame.register(modDir)
    FieldQueuePDAFrame._modDir = modDir
    if g_inGameMenu == nil or g_inGameMenu.pagingElement == nil then
        FieldQueuePDAFrame._deferredNeeded = true
        return
    end
    FieldQueuePDAFrame._performRegistration(modDir)
end

function FieldQueuePDAFrame._attemptDeferredRegister()
    if not FieldQueuePDAFrame._deferredNeeded then return end
    if g_inGameMenu == nil or g_inGameMenu.pagingElement == nil then return end
    FieldQueuePDAFrame._deferredNeeded = false
    FieldQueuePDAFrame._performRegistration(FieldQueuePDAFrame._modDir)
end

function FieldQueuePDAFrame._performRegistration(modDir)
    if g_inGameMenu ~= nil and g_inGameMenu[FieldQueuePDAFrame.PAGE_NAME] ~= nil then
        FieldQueue.vlog("[FieldQueue] PDA page already registered, skipping")
        return
    end

    local frame = FieldQueuePDAFrame.new()
    local ok, err = pcall(function()
        g_gui:loadGui(
            Utils.getFilename("gui/FieldQueuePDAFrame.xml", modDir),
            FieldQueuePDAFrame.PAGE_NAME,
            frame,
            true
        )
    end)
    if not ok then
        print("[FieldQueue] loadGui failed: " .. tostring(err))
        return
    end

    local inGameMenu = g_gui.screenControllers and g_gui.screenControllers[InGameMenu] or g_inGameMenu
    if inGameMenu == nil or inGameMenu.pagingElement == nil then
        print("[FieldQueue] InGameMenu not available after loadGui, retry queued")
        FieldQueuePDAFrame._deferredNeeded = true
        return
    end

    if inGameMenu.controlIDs ~= nil then
        inGameMenu.controlIDs[FieldQueuePDAFrame.PAGE_NAME] = nil
    end
    inGameMenu[FieldQueuePDAFrame.PAGE_NAME] = frame

    local alreadyAdded = false
    if inGameMenu.pagingElement.elements then
        for _, el in ipairs(inGameMenu.pagingElement.elements) do
            if el == frame then alreadyAdded = true; break end
        end
    end
    if not alreadyAdded then
        inGameMenu.pagingElement:addElement(frame)
    end

    if type(inGameMenu.exposeControlsAsFields) == "function" then
        pcall(inGameMenu.exposeControlsAsFields, inGameMenu, FieldQueuePDAFrame.PAGE_NAME)
    end
    if type(inGameMenu.pagingElement.updateAbsolutePosition) == "function" then
        pcall(inGameMenu.pagingElement.updateAbsolutePosition, inGameMenu.pagingElement)
    end
    if type(inGameMenu.pagingElement.updatePageMapping) == "function" then
        pcall(inGameMenu.pagingElement.updatePageMapping, inGameMenu.pagingElement)
    end

    if type(inGameMenu.registerPage) == "function" then
        local ok2, err2 = pcall(inGameMenu.registerPage, inGameMenu, frame, nil, function() return true end)
        if not ok2 then
            print("[FieldQueue] registerPage failed (retry queued): " .. tostring(err2))
            FieldQueuePDAFrame._deferredNeeded = true
            return
        end
    end
    if type(inGameMenu.addPageTab) == "function" then
        local icon = Utils.getFilename("uiicon.dds", modDir)
        local ok3, err3 = pcall(inGameMenu.addPageTab, inGameMenu, frame, icon, GuiUtils.getUVs({0, 0, 1024, 1024}))
        if not ok3 then
            print("[FieldQueue] addPageTab failed (retry queued): " .. tostring(err3))
            FieldQueuePDAFrame._deferredNeeded = true
            return
        end
    end

    FieldQueuePDAFrame.instance = frame
    FieldQueue.vlog("[FieldQueue] PDA page registered!")
end

function FieldQueuePDAFrame.show()
    local inGameMenu = g_gui.screenControllers and g_gui.screenControllers[InGameMenu] or g_inGameMenu
    if inGameMenu == nil then
        print("[FieldQueue] InGameMenu not available!")
        return
    end
    local page = inGameMenu[FieldQueuePDAFrame.PAGE_NAME] or FieldQueuePDAFrame.instance
    if page == nil then
        print("[FieldQueue] PDA frame not registered!")
        return
    end
    g_gui:showGui("InGameMenu")
    inGameMenu:goToPage(page)
end

--------------------------------------------------------
-- Hooks
--------------------------------------------------------

Mission00.loadMission00Finished = Utils.appendedFunction(
    Mission00.loadMission00Finished,
    function(mission)
        FieldQueuePDAFrame.register(FieldQueue.MOD_DIR)
    end
)

FSBaseMission.update = Utils.appendedFunction(
    FSBaseMission.update,
    function(mission, dt)
        FieldQueuePDAFrame._attemptDeferredRegister()
    end
)
