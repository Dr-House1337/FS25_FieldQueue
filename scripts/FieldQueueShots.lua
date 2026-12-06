-- FieldQueueShots.lua
--
-- fqShots: photographs FieldQueue's menu in a fixed set of states, so a layout change can be
-- looked at without playing through to each state by hand (2026-12-06).
--
-- For each state it opens the menu, sets the page up, waits a few frames until everything has
-- been drawn, and saves
--   <profile>/FieldQueue_shots/<state>.png   a screenshot (the engine's saveScreenshot -- present in
--                                            the game, though not in the SDK's binding list)
--   <profile>/FieldQueue_shots/<state>.json  every element of the page: its id, profile, class,
--                                            visibility, text and on-screen box in pixels -- the
--                                            game's own layout, should the screenshot fail
-- What a state needs that the savegame may not have (a contract on the field, a sowing machine) is
-- pretended for the moment of the photo and put back afterwards.
--
-- Does nothing until the command is typed. Development only.

FieldQueueShots = {}
FieldQueueShots.WAIT_FRAMES = 20
FieldQueueShots.active = nil

local function folder()
    return getUserProfileAppPath() .. "FieldQueue_shots"
end

local function jsonValue(v, indent)
    local t = type(v)
    if t == "number" then
        if v ~= v or v == math.huge or v == -math.huge then return "null" end
        return string.format("%.4f", v)
    elseif t == "boolean" then
        return tostring(v)
    elseif t == "string" then
        return '"' .. v:gsub('\\', '\\\\'):gsub('"', '\\"'):gsub('\n', '\\n'):gsub('%c', '') .. '"'
    elseif t == "table" then
        local isList = #v > 0 or next(v) == nil
        local parts = {}
        local pad = string.rep("  ", indent + 1)
        if isList then
            for _, item in ipairs(v) do table.insert(parts, pad .. jsonValue(item, indent + 1)) end
            return "[\n" .. table.concat(parts, ",\n") .. "\n" .. string.rep("  ", indent) .. "]"
        end
        local keys = {}
        for k in pairs(v) do table.insert(keys, tostring(k)) end
        table.sort(keys)
        for _, k in ipairs(keys) do
            table.insert(parts, pad .. '"' .. k .. '": ' .. jsonValue(v[k], indent + 1))
        end
        return "{\n" .. table.concat(parts, ",\n") .. "\n" .. string.rep("  ", indent) .. "}"
    end
    return "null"
end

-- Every element under root with what the game computed for it. Boxes in pixels, origin top left.
local function dumpElements(root)
    local sw, sh = g_screenWidth or 1920, g_screenHeight or 1080
    local out = {}
    local function walk(e, depth, path)
        if e == nil then return end
        local okClass, cls = pcall(function() return ClassUtil.getClassNameByObject(e) end)
        local visible = true
        if e.getIsVisible ~= nil then
            local okV, v = pcall(function() return e:getIsVisible() end)
            if okV then visible = v end
        end
        local pos, size = e.absPosition, e.absSize
        local item = {
            depth   = depth,
            path    = path,
            id      = e.id,
            profile = e.profile,
            class   = okClass and cls or nil,
            visible = visible,
            text    = type(e.text) == "string" and e.text or nil,
        }
        if type(pos) == "table" and type(size) == "table" and pos[1] ~= nil and size[1] ~= nil then
            item.x = pos[1] * sw
            item.y = (1 - pos[2] - size[2]) * sh
            item.w = size[1] * sw
            item.h = size[2] * sh
        end
        table.insert(out, item)
        for i, child in ipairs(e.elements or {}) do
            walk(child, depth + 1, path .. "/" .. tostring(child.id or i))
        end
    end
    walk(root, 0, tostring(root.id or root.name or "root"))
    return out
end

-- A plain text file, the way the game writes one (BitmapUtil.writeBitmapToFile).
local function writeText(path, text)
    local okCreate, file = pcall(createFile, path, FileAccess.WRITE)
    if not okCreate or file == nil or file == 0 then return false end
    local okWrite = pcall(fileWrite, file, text)
    delete(file)
    return okWrite
end

-- The states, in order. Each prepares the page; overrides go in s.restore.
local MODE = { fieldwork = 1, forage = 2, fertilize = 4, supplier = 3 }

local function pretend(s, tbl, key, value)
    s.restore = s.restore or {}
    table.insert(s.restore, { tbl = tbl, key = key, value = tbl[key] })
    tbl[key] = value
end

local function fakeContract(fieldKey)
    local id = tonumber(tostring(fieldKey):match("^game:(%d+)$")) or 0
    local m = { farmId = 0, completion = 0.35, fieldPercentageDone = 0.33,
                field = { getId = function() return id end } }
    function m:getIsRunning() return true end
    function m:getIsFinished() return false end
    return m
end

local function fakeSeeds(s)
    pretend(s, FieldQueue, "seedChoices", function()
        return { { name = "WHEAT", title = "Weizen" }, { name = "BARLEY", title = "Gerste" },
                 { name = "CANOLA", title = "Raps" } }
    end)
    pretend(s, FieldQueue, "selectedSeed", function() return "WHEAT" end)
end

local function setMode(page, adMode)
    if page.modeOption == nil then return end
    for i, m in ipairs(FieldQueueMapFrame.MODES) do
        if m.adMode == adMode then page.modeOption:setState(i) end
    end
end

FieldQueueShots.STATES = {
    { name = "map_fieldwork", page = "map", mode = MODE.fieldwork },
    { name = "map_fieldwork_contract_seed", page = "map", mode = MODE.fieldwork, contract = true, seeds = true },
    { name = "map_fertilize_contract_seed", page = "map", mode = MODE.fertilize, contract = true, seeds = true },
    { name = "map_forage_contract", page = "map", mode = MODE.forage, contract = true },
    { name = "map_supplier", page = "map", mode = MODE.supplier },
    { name = "courses", page = "courses" },
}

-- A field to show: the first owned one, else the first.
local function pickField(vehicle)
    local fields, order = FieldQueueFields:getFields(vehicle)
    for _, key in ipairs(order or {}) do
        if fields[key].isOwned and fields[key].kind == "game" then return fields[key] end
    end
    return order ~= nil and order[1] ~= nil and fields[order[1]] or nil
end

local function goToPage(menu, page)
    if menu.pagingElement == nil or menu.pageSelector == nil or page == nil then return end
    local index = menu.pagingElement:getPageMappingIndexByElement(page)
    if index ~= nil then menu.pageSelector:setState(index, true) end
end

local function prepare(s)
    local menu = g_fieldQueueMenu
    if s.page == "courses" then
        goToPage(menu, menu.pageCourses)
        return
    end
    goToPage(menu, menu.pageMap)
    local page = menu.pageMap
    local vehicle = menu:getCurrentVehicle()
    local field = pickField(vehicle)
    if s.seeds then fakeSeeds(s) end
    if s.contract and field ~= nil then
        local contract = fakeContract(field.key)
        pretend(s, FieldQueue, "missionOnField", function(key)
            if key == field.key then return contract end
            return nil
        end)
    end
    if field ~= nil then page:selectField(field) end
    setMode(page, s.mode or 1)
    page:onSettingChanged()
end

local function restore(s)
    for i = #(s.restore or {}), 1, -1 do
        local r = s.restore[i]
        r.tbl[r.key] = r.value
    end
    s.restore = nil
end

local function shoot(s)
    local dir = folder()
    pcall(createFolder, dir)
    local base = dir .. "/" .. s.name
    local okShot, err = pcall(function() saveScreenshot(base .. ".png") end)
    local menu = g_fieldQueueMenu
    local root = s.page == "courses" and menu.pageCourses or menu.pageMap
    local okDump = writeText(base .. ".json", jsonValue({ state = s.name, screen = { g_screenWidth, g_screenHeight },
        elements = dumpElements(root) }, 0))
    print(string.format("[FieldQueue] fqShots: %s - screenshot %s, layout %s", s.name,
        okShot and "saved" or ("failed: " .. tostring(err)), okDump and "saved" or "failed"))
end

function FieldQueueShots:start()
    if self.active ~= nil then
        print("[FieldQueue] fqShots is already running")
        return
    end
    if g_fieldQueueMenu == nil then
        print("[FieldQueue] fqShots: the FieldQueue menu is not available")
        return
    end
    self.active = { index = 0, phase = "next", wait = 0 }
    print(string.format("[FieldQueue] fqShots: %d states into %s", #self.STATES, folder()))
end

function FieldQueueShots:update(dt)
    local a = self.active
    if a == nil then return end
    if a.wait > 0 then
        a.wait = a.wait - 1
        return
    end
    local ok, err = pcall(function()
        if a.phase == "next" then
            if a.current ~= nil then restore(a.current) end
            a.index = a.index + 1
            a.current = self.STATES[a.index]
            if a.current == nil then
                self.active = nil
                g_gui:showGui("")
                print("[FieldQueue] fqShots: done - " .. folder())
                return
            end
            if not g_fieldQueueMenu:isShowing() then FieldQueueMenu.show() end
            a.phase, a.wait = "prepare", 5
        elseif a.phase == "prepare" then
            prepare(a.current)
            a.phase, a.wait = "shoot", self.WAIT_FRAMES
        elseif a.phase == "shoot" then
            shoot(a.current)
            a.phase, a.wait = "next", 5
        end
    end)
    if not ok then
        print("[FieldQueue] fqShots stopped: " .. tostring(err))
        if a.current ~= nil then restore(a.current) end
        self.active = nil
    end
end

function FieldQueueShots:shotsCmd()
    self:start()
end

FieldQueueShotsRegister = {}
function FieldQueueShotsRegister:update(dt)
    FieldQueueShots:update(dt)
end
addModEventListener(FieldQueueShotsRegister)

addConsoleCommand("fqShots", "FieldQueue: photograph the menu in its states (development)", "shotsCmd", FieldQueueShots)
