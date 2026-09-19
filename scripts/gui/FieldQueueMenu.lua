-- FieldQueueMenu.lua
--
-- The standalone FieldQueue menu: its own screen, opened with a keybind, not a page bolted into
-- the base game's in-game menu.
--
-- WHY STANDALONE:
--   A TabbedMenuFrameElement page hosted by the base game's menu has its lifecycle, input context,
--   footer buttons and page switching owned by that menu. A map page cannot live there
--   comfortably: the in-game menu already owns an InGameMap and the hotspot filter state that goes
--   with it. Owning the screen means owning those decisions. Courseplay reached the same
--   conclusion, and this follows its structure closely on purpose -- it is the working example of
--   a mod doing exactly this in FS25.
--
-- The menu also carries the CURRENT VEHICLE. Opened from the map on foot there is no entered
-- vehicle, but course work needs one for its work width, so the vehicle is an explicit property of
-- the menu rather than an assumption baked into every page.

FieldQueueMenu = {}
local FieldQueueMenu_mt = Class(FieldQueueMenu, TabbedMenu)

FieldQueueMenu.NAME = "FieldQueueMenu"

function FieldQueueMenu.new(target, customMt, messageCenter, l10n, inputManager)
    local self = FieldQueueMenu:superClass().new(target, customMt or FieldQueueMenu_mt,
        messageCenter, l10n, inputManager)

    self.messageCenter = messageCenter
    self.l10n          = l10n
    self.inputManager  = inputManager

    self.defaultMenuButtonInfo = {}
    self.backButtonInfo        = {}
    self.currentVehicle        = nil

    return self
end

function FieldQueueMenu.setupGui()
    FieldQueueMapFrame.setupGui()
    FieldQueueSavedFrame.setupGui()
    FieldQueueSettingsFrame.setupGui()

    g_fieldQueueMenu = FieldQueueMenu.new(nil, nil, g_messageCenter, g_i18n, g_inputBinding)
    g_gui:loadGui(Utils.getFilename("gui/FieldQueueMenu.xml", FieldQueue.MOD_DIR),
        FieldQueueMenu.NAME, g_fieldQueueMenu)
end

--------------------------------------------------------
-- Pages
--------------------------------------------------------

function FieldQueueMenu:initializePages()
    self.clickBackCallback = function()
        self:exitMenu()
    end

    -- Borrow the base game's map rather than building one. g_inGameMenu is created by the base
    -- game before any mod menu is opened, but it is read defensively: without it the page still
    -- loads, it just has no map, which is far better than failing to open at all.
    local baseMap = g_inGameMenu ~= nil and g_inGameMenu.baseIngameMap or nil
    if baseMap == nil then
        print("[FieldQueue] WARNING: the base game's in-game map was not available; " ..
            "the field map will be blank this session.")
    end
    self.pageMap:setInGameMap(baseMap)
    self.pageMap:initialize(self)
    self.pageSaved:initialize(self)
    self.pageSettings:initialize(self)
end

function FieldQueueMenu:setupMenuPages()
    -- Placeholder tab icon. "gui.icon_map" does not exist and logged
    -- "No slice with ID 'icon_map' found in texture config 'gui'" on every open; this slice is one
    -- the base game really has. Replace with our own artwork when the menu grows a second page and
    -- the tab strip starts to matter.
    local pages = {
        { self.pageMap,      function() return true end, "gui.icon_options_help2" },
        { self.pageSaved,    function() return true end, "gui.icon_options_help2" },
        { self.pageSettings, function() return true end, "gui.icon_options_help2" },
    }
    for i, def in ipairs(pages) do
        local page, predicate, sliceId = unpack(def)
        if page ~= nil then
            self:registerPage(page, i, predicate)
            self:addPageTab(page, nil, nil, sliceId)
        end
    end
end

function FieldQueueMenu:onGuiSetupFinished()
    FieldQueueMenu:superClass().onGuiSetupFinished(self)
    self:initializePages()
    self:setupMenuPages()
end

function FieldQueueMenu:setupMenuButtonInfo()
    FieldQueueMenu:superClass().setupMenuButtonInfo(self)

    local onBack = self.clickBackCallback
    local onNext = self:makeSelfCallback(self.onPageNext)
    local onPrev = self:makeSelfCallback(self.onPagePrevious)

    self.defaultMenuButtonInfo = {
        { inputAction = InputAction.MENU_BACK,      text = self.l10n:getText("button_back"), callback = onBack },
        { inputAction = InputAction.MENU_PAGE_NEXT, text = self.l10n:getText("ui_ingameMenuNext"), callback = onNext },
        { inputAction = InputAction.MENU_PAGE_PREV, text = self.l10n:getText("ui_ingameMenuPrev"), callback = onPrev },
    }
    self.defaultMenuButtonInfoByActions[InputAction.MENU_BACK]      = self.defaultMenuButtonInfo[1]
    self.defaultMenuButtonInfoByActions[InputAction.MENU_PAGE_NEXT] = self.defaultMenuButtonInfo[2]
    self.defaultMenuButtonInfoByActions[InputAction.MENU_PAGE_PREV] = self.defaultMenuButtonInfo[3]

    self.backButtonInfo = { inputAction = InputAction.MENU_BACK, text = self.l10n:getText("button_back"), callback = onBack }
end

--------------------------------------------------------
-- Lifecycle
--------------------------------------------------------

function FieldQueueMenu:onOpen()
    FieldQueueMenu:superClass().onOpen(self)
    -- Infer the working vehicle rather than demanding one: the vehicle being driven, else the last
    -- one used here, else the only candidate if there happens to be just one. Planning on foot is
    -- the normal case for a map menu, and it should not open asking a question it can answer.
    -- Whatever it lands on is shown in the panel and can be changed by clicking a vehicle.
    local vehicle = FieldQueue:getEnteredVehicle()
    if vehicle == nil then
        local last = FieldQueueMapFrame.lastVehicle
        -- A remembered vehicle can have been sold since; rootNode going nil is how that shows.
        if last ~= nil and last.rootNode ~= nil then
            vehicle = last
        end
    end
    if vehicle == nil and self.pageMap ~= nil then
        local candidates = self.pageMap:selectableVehicles()
        if #candidates == 1 then vehicle = candidates[1] end
    end
    self:setCurrentVehicle(vehicle)
end

function FieldQueueMenu:onClose(element)
    FieldQueueMenu:superClass().onClose(self)
end

function FieldQueueMenu:onClickMenu()
    self:exitMenu()
    return true
end

--------------------------------------------------------
-- Current vehicle
--------------------------------------------------------

-- Used by the saved-queues page after loading: a loaded queue has no vehicle and still needs
-- fields checked over, so it belongs back on the map page rather than starting from where it was
-- loaded.
function FieldQueueMenu:goToMapPage()
    if self.pageMap == nil or self.pagingElement == nil then return end
    local index = self.pagingElement:getPageMappingIndexByElement(self.pageMap)
    if index ~= nil and self.pageSelector ~= nil then
        self.pageSelector:setState(index, true)
    end
end

function FieldQueueMenu:setCurrentVehicle(vehicle)
    self.currentVehicle = vehicle
end

function FieldQueueMenu:getCurrentVehicle()
    return self.currentVehicle
end

--------------------------------------------------------
-- Opening
--------------------------------------------------------

function FieldQueueMenu.show()
    if g_fieldQueueMenu == nil then
        print("[FieldQueue] The FieldQueue menu is not available (GUI setup did not run).")
        return
    end
    g_gui:showGui(FieldQueueMenu.NAME)
end
