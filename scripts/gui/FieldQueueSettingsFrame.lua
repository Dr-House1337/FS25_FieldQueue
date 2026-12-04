-- FieldQueueSettingsFrame.lua
--
-- Settings page: the switches that were previously only reachable as console commands.
--
-- fqVerbose is the clearest example. It is genuinely useful when something misbehaves, and asking
-- a player to open the developer console to reach it is not a reasonable answer. Anything that
-- changes how the mod behaves belongs somewhere visible.
--
-- Values live on the objects that own them (FieldQueue.DEBUG, FieldQueueFields.NEAR_RADIUS) rather
-- than being copied here, so the console commands and this page cannot drift apart.

FieldQueueSettingsFrame = {}
local FieldQueueSettingsFrame_mt = Class(FieldQueueSettingsFrame, TabbedMenuFrameElement)

FieldQueueSettingsFrame.NAME = "FieldQueueSettingsFrame"

-- Offered match radii. 60 m is the default and was measured against a real map: entrances sat
-- 0-54 m from their field, so the useful range is narrow and a free number field would be a worse
-- way to express it than a short list.
FieldQueueSettingsFrame.RADII = { 20, 40, 60, 80, 120 }

local function i18n(key, fallback)
    return (key ~= nil and g_i18n:hasText(key)) and g_i18n:getText(key) or fallback
end

function FieldQueueSettingsFrame.new(target, customMt)
    local self = TabbedMenuFrameElement.new(target, customMt or FieldQueueSettingsFrame_mt)
    self.name = FieldQueueSettingsFrame.NAME
    return self
end

function FieldQueueSettingsFrame.setupGui()
    local frame = FieldQueueSettingsFrame.new()
    g_gui:loadGui(Utils.getFilename("gui/pages/FieldQueueSettingsFrame.xml", FieldQueue.MOD_DIR),
        FieldQueueSettingsFrame.NAME, frame, true)
end

function FieldQueueSettingsFrame:initialize(menu)
    self.fqMenu = menu
    self.btnBack = {
        inputAction = InputAction.MENU_BACK,
        text = i18n("button_back", "Back"),
        callback = function() if self.fqMenu ~= nil then self.fqMenu:exitMenu() end end,
    }
end

function FieldQueueSettingsFrame:getHasCustomMenuButtons()
    return self.btnBack ~= nil
end

function FieldQueueSettingsFrame:getMenuButtonInfo()
    return self.btnBack ~= nil and { self.btnBack } or nil
end

function FieldQueueSettingsFrame:onFrameOpen()
    FieldQueueSettingsFrame:superClass().onFrameOpen(self)

    if self.settingsTitle ~= nil then
        self.settingsTitle:setText(i18n("fq_setTitle", "Settings"))
    end
    if self.lblVerbose ~= nil then
        self.lblVerbose:setText(i18n("fq_setLblVerbose", "Verbose logging"))
    end
    if self.lblRadius ~= nil then
        self.lblRadius:setText(i18n("fq_setLblRadius", "Destination match radius"))
    end
    if self.lblDefaultMode ~= nil then
        self.lblDefaultMode:setText(i18n("fq_setLblDefaultMode", "Default job mode"))
    end

    local onOff = { i18n("fq_setOff", "Off"), i18n("fq_setOn", "On") }
    if self.optVerbose ~= nil then
        self.optVerbose:setTexts(onOff)
        self.optVerbose:setState(FieldQueue.DEBUG and 2 or 1)
    end

    if self.optRadius ~= nil then
        local texts, state = {}, 3
        for i, r in ipairs(FieldQueueSettingsFrame.RADII) do
            table.insert(texts, string.format("%d m", r))
            if r == FieldQueueFields.NEAR_RADIUS then state = i end
        end
        self.optRadius:setTexts(texts)
        self.optRadius:setState(state)
    end

    if self.optDefaultMode ~= nil then
        local texts, state = {}, 1
        for i, m in ipairs(FieldQueueMapFrame.MODES) do
            table.insert(texts, i18n(m.key, m.fallback))
            if m.adMode == FieldQueueSettingsFrame.defaultMode then state = i end
        end
        self.optDefaultMode:setTexts(texts)
        self.optDefaultMode:setState(state)
    end

    self:refreshHints()
end

-- Explain the consequences instead of only naming the switch: the match radius in particular has
-- no meaning to a player unless it says what changing it will do.
function FieldQueueSettingsFrame:refreshHints()
    local fieldCount = 0
    local fields, order = FieldQueueFields:getFields(nil)
    if order ~= nil then fieldCount = #order end

    local matched = 0
    local byField = FieldQueueFields.markersByField
    if byField ~= nil then
        for _, _ in pairs(byField) do matched = matched + 1 end
    end

    if self.setHint1 ~= nil then
        self.setHint1:setText(string.format(
            i18n("fq_setHintFields", "%d fields on this map, %d with a destination found"),
            fieldCount, matched))
    end
    if self.setHint2 ~= nil then
        self.setHint2:setText(i18n("fq_setHintRadius",
            "A larger radius finds destinations for more fields, but is likelier to pick a neighbour's."))
    end
    if self.setHint3 ~= nil then
        self.setHint3:setText(i18n("fq_setHintVerbose",
            "Verbose logging writes queue detail to log.txt. Useful when reporting a problem."))
    end
end

function FieldQueueSettingsFrame:onSettingChanged()
    if self.optVerbose ~= nil then
        local wanted = self.optVerbose:getState() == 2
        if wanted ~= FieldQueue.DEBUG then
            -- On a client the queue logic and its logs live on the server, so the server is asked
            -- to toggle this connection's subscription -- the same thing fqVerbose does. The local
            -- flag flips as well, for the lines produced on this machine.
            if g_currentMission ~= nil and not g_currentMission:getIsServer()
                    and g_client ~= nil and FQVerboseEvent ~= nil then
                g_client:getServerConnection():sendEvent(FQVerboseEvent.new())
            end
            FieldQueue.DEBUG = wanted
        end
    end

    if self.optRadius ~= nil then
        local r = FieldQueueSettingsFrame.RADII[self.optRadius:getState()]
        if r ~= nil and r ~= FieldQueueFields.NEAR_RADIUS then
            FieldQueueFields.NEAR_RADIUS = r
            -- The radius is baked into the resolved matches, so they have to be rebuilt; leaving
            -- the old ones would show a radius that no longer matches what is displayed.
            FieldQueueFields:invalidate()
        end
    end

    if self.optDefaultMode ~= nil then
        local m = FieldQueueMapFrame.MODES[self.optDefaultMode:getState()]
        if m ~= nil then FieldQueueSettingsFrame.defaultMode = m.adMode end
    end

    self:refreshHints()
end
