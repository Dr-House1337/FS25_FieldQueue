-- FieldQueueSaved.lua
--
-- Named queues, saved globally.
--
-- GLOBAL, NOT PER VEHICLE, on purpose: the same round of fields gets worked by different machines
-- at different times -- cultivator today, drill next week -- so binding a saved queue to the
-- vehicle that happened to build it would make it useless for exactly the case it is wanted for.
-- A saved queue therefore stores WHAT to do (fields, modes, destinations) and never WHO does it;
-- the vehicle is chosen when it is loaded and started.
--
-- Course width is likewise not saved as a hard requirement. It is remembered only when a specific
-- stored variant was chosen, since that choice is about the course, not the machine.
--
-- Lives in the savegame directory, next to the course library: queues reference field keys and
-- AutoDrive destinations, both of which are map-specific, so they are meaningless anywhere else.

FieldQueueSaved = {}

FieldQueueSaved.FILE     = "FieldQueue_Queues.xml"
FieldQueueSaved.XML_ROOT = "FieldQueueQueues"

FieldQueueSaved.queues = {}   -- name -> array of job tables
FieldQueueSaved.order  = {}   -- name -> position, so the list keeps the player's own order
FieldQueueSaved.crewDump = {} -- name -> where a harvester's unloaders dump on that round

local function getPath()
    if g_currentMission == nil or g_currentMission.missionInfo == nil then return nil end
    local dir = g_currentMission.missionInfo.savegameDirectory
    if dir == nil or dir == "" then return nil end
    return dir .. "/" .. FieldQueueSaved.FILE
end

--------------------------------------------------------
-- Access
--------------------------------------------------------

-- Names in the player's own order. Alphabetical would be tidier and less useful: a saved round is
-- found by where you put it, and the ones used most belong at the top.
function FieldQueueSaved:names()
    local out = {}
    for name, _ in pairs(self.queues) do table.insert(out, name) end
    table.sort(out, function(a, b)
        local oa = self.order[a] or math.huge
        local ob = self.order[b] or math.huge
        if oa ~= ob then return oa < ob end
        return a < b
    end)
    return out
end

-- Move a saved queue up or down the list. Returns its new position.
function FieldQueueSaved:move(name, delta)
    local names = self:names()
    local from
    for i, n in ipairs(names) do if n == name then from = i end end
    if from == nil then return nil end
    local to = from + delta
    if to < 1 or to > #names then return from end
    table.remove(names, from)
    table.insert(names, to, name)
    self.order = {}
    for i, n in ipairs(names) do self.order[n] = i end
    self:changed("move", name, nil, delta)
    return to
end

function FieldQueueSaved:get(name)
    return self.queues[name]
end

-- Store a copy. Holding the caller's table would let the menu keep editing a queue that has
-- supposedly been saved.
function FieldQueueSaved:save(name, jobs, crewDump)
    if name == nil or name == "" or jobs == nil then return false end
    self.crewDump[name] = (crewDump ~= nil and crewDump ~= "") and crewDump or nil
    local copy = {}
    for _, j in ipairs(jobs) do
        table.insert(copy, {
            fieldKey     = j.fieldKey,
            adMode       = j.adMode or 1,
            adTargetName = j.adTargetName,
            adSecondName = j.adSecondName,
            fillTypeName = j.fillTypeName,
            adWaitName   = j.adWaitName,
            adReturnName = j.adReturnName,
            seedFruit    = j.seedFruit,
            missionFull  = j.missionFull == true or nil,
            -- Only a deliberately chosen variant is kept; "generate" is a decision to remake the
            -- course, and re-running it later should generate for whatever vehicle is used then.
            courseWidth  = (type(j.courseWidth) == "number") and j.courseWidth or nil,
            -- One of Courseplay's own courses, by its path ("Feld 045/24m").
            cpCourse     = j.cpCourse,
        })
    end
    if self.order[name] == nil then
        local maxOrder = 0
        for _, o in pairs(self.order) do maxOrder = math.max(maxOrder, o) end
        self.order[name] = maxOrder + 1
    end
    self.queues[name] = copy
    FieldQueue.vlog(string.format("[FieldQueue] Queue '%s' saved (%d job(s))", name, #copy))
    self:changed("set", name, copy, nil, self.crewDump[name])
    return true
end

function FieldQueueSaved:delete(name)
    if self.queues[name] == nil then return false end
    self.queues[name] = nil
    self.order[name] = nil
    self.crewDump[name] = nil
    self:changed("delete", name)
    return true
end

--------------------------------------------------------
-- Multiplayer
--------------------------------------------------------

-- The server owns the list: it is the one copy written to disk, and it sends the whole list to
-- every client after any change (and to a joining client, via FieldQueueSync). A client applies
-- its own change at once, so the page reflects it without a round trip, and forwards it; the
-- server's broadcast then confirms it -- or corrects it, if two players changed the same thing.
function FieldQueueSaved:changed(op, name, jobs, delta, crewDump)
    if g_currentMission == nil then return end
    if g_currentMission:getIsServer() then
        if g_server ~= nil and FQSavedQueuesSyncEvent ~= nil then
            g_server:broadcastEvent(FQSavedQueuesSyncEvent.new())
        end
    elseif g_client ~= nil and FQSavedQueueOpEvent ~= nil then
        g_client:getServerConnection():sendEvent(FQSavedQueueOpEvent.new(op, name, jobs, delta, crewDump))
    end
end

-- The server's list, wholesale. Replaces rather than merges: nothing a client holds that the
-- server does not is worth keeping, since only the server's copy survives the session.
function FieldQueueSaved:applySync(queues, order, crewDump)
    self.queues   = queues or {}
    self.order    = order or {}
    self.crewDump = crewDump or {}
    if g_fieldQueueMenu ~= nil and g_fieldQueueMenu.onSavedQueuesChanged ~= nil then
        g_fieldQueueMenu:onSavedQueuesChanged()
    end
end

--------------------------------------------------------
-- Persistence
--------------------------------------------------------

local xmlSchema = nil
local function getSchema()
    if xmlSchema ~= nil then return xmlSchema end
    local schema = XMLSchema.new("FieldQueueQueues")
    local base = FieldQueueSaved.XML_ROOT .. ".queue(?)"
    schema:register(XMLValueType.STRING, base .. "#name", "Queue name")
    schema:register(XMLValueType.INT, base .. "#order", "Position in the list")
    schema:register(XMLValueType.STRING, base .. "#crewDump", "Where a harvester's unloaders dump")
    local job = base .. ".job(?)"
    schema:register(XMLValueType.STRING, job .. "#fieldKey",     "Field key")
    schema:register(XMLValueType.INT,    job .. "#adMode",       "AutoDrive mode")
    schema:register(XMLValueType.STRING, job .. "#adTargetName", "Field destination")
    schema:register(XMLValueType.STRING, job .. "#adSecondName", "Second destination")
    schema:register(XMLValueType.STRING, job .. "#fillTypeName", "Fill type")
    schema:register(XMLValueType.STRING, job .. "#adWaitName",   "Wait point")
    schema:register(XMLValueType.STRING, job .. "#adReturnName", "Return destination")
    schema:register(XMLValueType.STRING, job .. "#seedFruit",    "Crop for a sowing machine")
    schema:register(XMLValueType.BOOL,   job .. "#missionFull",  "On a contract field: work past 100 %")
    schema:register(XMLValueType.FLOAT,  job .. "#courseWidth",  "Chosen course width")
    schema:register(XMLValueType.STRING, job .. "#cpCourse",     "Chosen Courseplay course (its path)")
    xmlSchema = schema
    return xmlSchema
end

function FieldQueueSaved:store()
    local path = getPath()
    if path == nil then return false end
    local xmlFile = XMLFile.create("fqQueues", path, self.XML_ROOT, getSchema())
    if xmlFile == nil then return false end

    local qi = 0
    for _, name in ipairs(self:names()) do
        local base = string.format("%s.queue(%d)", self.XML_ROOT, qi)
        xmlFile:setValue(base .. "#name", name)
        xmlFile:setValue(base .. "#order", self.order[name] or qi + 1)
        if self.crewDump[name] ~= nil then xmlFile:setValue(base .. "#crewDump", self.crewDump[name]) end
        for ji, j in ipairs(self.queues[name]) do
            local key = string.format("%s.job(%d)", base, ji - 1)
            xmlFile:setValue(key .. "#fieldKey", j.fieldKey or "")
            xmlFile:setValue(key .. "#adMode",   j.adMode or 1)
            if j.adTargetName ~= nil then xmlFile:setValue(key .. "#adTargetName", j.adTargetName) end
            if j.adSecondName ~= nil then xmlFile:setValue(key .. "#adSecondName", j.adSecondName) end
            if j.fillTypeName ~= nil then xmlFile:setValue(key .. "#fillTypeName", j.fillTypeName) end
            if j.adWaitName   ~= nil then xmlFile:setValue(key .. "#adWaitName",   j.adWaitName) end
            if j.adReturnName ~= nil then xmlFile:setValue(key .. "#adReturnName", j.adReturnName) end
            if j.seedFruit    ~= nil then xmlFile:setValue(key .. "#seedFruit",    j.seedFruit) end
            if j.missionFull  then xmlFile:setValue(key .. "#missionFull", true) end
            if j.courseWidth  ~= nil then xmlFile:setValue(key .. "#courseWidth",  j.courseWidth) end
            if j.cpCourse     ~= nil then xmlFile:setValue(key .. "#cpCourse",     j.cpCourse) end
        end
        qi = qi + 1
    end

    xmlFile:save()
    xmlFile:delete()
    FieldQueue.vlog(string.format("[FieldQueue] %d saved queue(s) written to %s", qi, path))
    return true
end

function FieldQueueSaved:load()
    -- Clients get the list from the server. Reading a file here would show whatever this
    -- machine last hosted, which is not this game's list.
    if g_currentMission ~= nil and not g_currentMission:getIsServer() then return false end
    local path = getPath()
    if path == nil or not fileExists(path) then return false end
    local xmlFile = XMLFile.loadIfExists("fqQueues", path, getSchema())
    if xmlFile == nil then
        -- Loud: an unreadable file leaves an empty list that looks exactly like "nothing saved".
        print("[FieldQueue] WARNING: saved queues could not be read from " .. path)
        return false
    end

    self.queues = {}
    self.order = {}
    self.crewDump = {}
    local qi = 0
    while true do
        local base = string.format("%s.queue(%d)", self.XML_ROOT, qi)
        local name = xmlFile:getValue(base .. "#name")
        if name == nil then break end
        local jobs = {}
        local ji = 0
        while true do
            local key = string.format("%s.job(%d)", base, ji)
            local fieldKey = xmlFile:getValue(key .. "#fieldKey")
            if fieldKey == nil then break end
            table.insert(jobs, {
                fieldKey     = fieldKey,
                adMode       = xmlFile:getValue(key .. "#adMode", 1),
                adTargetName = xmlFile:getValue(key .. "#adTargetName"),
                adSecondName = xmlFile:getValue(key .. "#adSecondName"),
                fillTypeName = xmlFile:getValue(key .. "#fillTypeName"),
                adWaitName   = xmlFile:getValue(key .. "#adWaitName"),
                adReturnName = xmlFile:getValue(key .. "#adReturnName"),
                seedFruit    = xmlFile:getValue(key .. "#seedFruit"),
                missionFull  = xmlFile:getValue(key .. "#missionFull") == true or nil,
                courseWidth  = xmlFile:getValue(key .. "#courseWidth"),
                cpCourse     = xmlFile:getValue(key .. "#cpCourse"),
            })
            ji = ji + 1
        end
        self.queues[name] = jobs
        self.order[name] = xmlFile:getValue(base .. "#order", qi + 1)
        self.crewDump[name] = xmlFile:getValue(base .. "#crewDump")
        qi = qi + 1
    end

    xmlFile:delete()
    FieldQueue.vlog(string.format("[FieldQueue] %d saved queue(s) loaded", qi))
    return true
end

--------------------------------------------------------
-- Hooks
--------------------------------------------------------

FieldQueueSavedRegister = {}

function FieldQueueSavedRegister:loadMap()
    FieldQueueSaved.loadPending = true
end

function FieldQueueSavedRegister:update(dt)
    -- Deferred like the course store: the savegame directory is not known at loadMap time.
    if FieldQueueSaved.loadPending and g_currentMission ~= nil
            and g_currentMission.missionInfo ~= nil
            and g_currentMission.missionInfo.savegameDirectory ~= nil then
        FieldQueueSaved.loadPending = false
        FieldQueueSaved:load()
    end
end

addModEventListener(FieldQueueSavedRegister)

local function onSaveMission(missionInfo)
    if missionInfo ~= nil and missionInfo.isValid then
        FieldQueueSaved:store()
    end
end
FSCareerMissionInfo.saveToXMLFile =
    Utils.prependedFunction(FSCareerMissionInfo.saveToXMLFile, onSaveMission)
