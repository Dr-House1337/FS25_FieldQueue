-- FieldQueueCourses.lua
--
-- The course library and the course generator front end.
--
-- WHY WE DO NOT USE COURSEPLAY'S COURSE LIBRARY:
--   CP's course storage lives under getUserProfileAppPath() .. "modSettings/FS25_Courseplay/
--   Courses" -- it is per-machine. On a dedicated server the server has its own empty copy, which
--   is why loading a queue's courses has always needed a client to do it first. CP's FileSystem is
--   a local-disk browser with no network layer, so moving that directory server-side would mean
--   writing file synchronisation into CP and carrying it through every CP update.
--
--   So this is a separate store with a different shape: not a browsable folder of hand-named
--   files, but a cache keyed by field, written into the SAVEGAME directory -- which is
--   server-side by definition and already replicated the way every other savegame file is.
--
-- KEYED BY FIELD *AND* WORK WIDTH:
--   A generated course is only valid for the work width it was generated with, so the key is
--   (field, width). That makes sequential reuse automatic -- a second vehicle with the same width
--   working the same field gets the identical course, no regeneration -- while a different width
--   correctly generates its own variant.
--
--   It also covers the silage case without any special handling: a forage harvester on a pickup
--   header must drive the SWATHER's course, not a course generated for its own ~3 m pickup. The
--   generator reads CP's work width SETTING (not a measured implement width), so a harvester set
--   to the mower's width lands on the mower's key and reuses its course. When the setting is left
--   auto-measured it lands on its own key instead, which is why every variant is listed in the UI
--   with the vehicle that made it -- picking "the 9 m one" has to stay possible.

FieldQueueCourses = {}

FieldQueueCourses.STORE_FILE = "FieldQueue_Courses.xml"
FieldQueueCourses.XML_ROOT   = "FieldQueueCourses"

-- Field boundary detection is frame-spread and can take a while on a large field. This only has to
-- be long enough that a legitimate detection is never cut off; it exists to stop a request waiting
-- forever when a callback never arrives at all (see the no-op hazard in startNext).
FieldQueueCourses.GENERATE_TIMEOUT_MS = 60000

FieldQueueCourses.library = {}     -- libKey -> entry
FieldQueueCourses.pending = {}     -- FIFO of queued generation requests
FieldQueueCourses.active  = nil    -- the one request currently running, or nil

--------------------------------------------------------
-- Keys
--------------------------------------------------------

-- Width is rounded to 0.1 m -- the same granularity as CP's own work width setting, so two
-- vehicles the player considers identical cannot land on different keys through float noise.
function FieldQueueCourses.libKey(fieldKey, workWidth)
    return string.format("%s@%.1f", tostring(fieldKey), tonumber(workWidth) or 0)
end

-- Accept "12", "game:12" or "custom:Nordfeld" so console use stays short. Returns nil when the
-- field does not exist, rather than inventing a key nothing can resolve later.
function FieldQueueCourses.resolveFieldKey(input, vehicle)
    if input == nil or input == "" then return nil end
    input = tostring(input)
    local fields = FieldQueueFields:getFields(vehicle)
    if fields[input] ~= nil then return input end
    local asGame = "game:" .. input
    if fields[asGame] ~= nil then return asGame end
    local asCustom = "custom:" .. input
    if fields[asCustom] ~= nil then return asCustom end
    return nil
end

-- The work width the generator will actually use. Deliberately CP's SETTING rather than a measured
-- implement width: the setting is what CourseGeneratorInterface reads, and it is what the player
-- overrides for a pickup header.
function FieldQueueCourses.getWorkWidth(vehicle)
    if vehicle == nil or vehicle.getCourseGeneratorSettings == nil then return nil end
    local ok, settings = pcall(function() return vehicle:getCourseGeneratorSettings() end)
    if not ok or settings == nil or settings.workWidth == nil then return nil end
    local okW, w = pcall(function() return settings.workWidth:getValue() end)
    if not okW or type(w) ~= "number" or w <= 0 then return nil end
    return w
end

--------------------------------------------------------
-- Library access
--------------------------------------------------------

function FieldQueueCourses:get(fieldKey, workWidth)
    return self.library[self.libKey(fieldKey, workWidth)]
end

-- Every stored course for a field, widest first. The UI lists these so the player can pick a
-- variant explicitly -- which is the whole answer to the pickup-header case.
function FieldQueueCourses:getVariants(fieldKey)
    local out = {}
    for _, entry in pairs(self.library) do
        if entry.fieldKey == fieldKey then table.insert(out, entry) end
    end
    table.sort(out, function(a, b)
        if a.workWidth ~= b.workWidth then return a.workWidth > b.workWidth end
        return (a.name or "") < (b.name or "")
    end)
    return out
end

-- Provenance is stored, not just the numbers: a bare list of widths gives the player no way to
-- tell which entry is the mower's course, which is exactly the choice they have to make.
function FieldQueueCourses:store(fieldKey, course, workWidth, vehicle, origin)
    if fieldKey == nil or course == nil or workWidth == nil then return nil end
    local key = self.libKey(fieldKey, workWidth)
    local entry = {
        libKey      = key,
        fieldKey    = fieldKey,
        workWidth   = workWidth,
        course      = course,
        vehicleName = vehicle ~= nil and vehicle:getName() or "?",
        origin      = origin or "generated",   -- "generated" | "captured" | "loaded"
        savedDay    = g_currentMission ~= nil and g_currentMission.environment ~= nil
                      and g_currentMission.environment.currentDay or 0,
        waypoints   = course.waypoints ~= nil and #course.waypoints or 0,
    }
    self.library[key] = entry
    FieldQueue.vlog(string.format("[FieldQueue] Course stored: %s (%d wp, %s, %s)",
        key, entry.waypoints, entry.vehicleName, entry.origin))
    return entry
end

function FieldQueueCourses:remove(libKey)
    if self.library[libKey] == nil then return false end
    self.library[libKey] = nil
    return true
end

-- The escape hatch for a hand-tuned course. We never read CP's course files, so without this a
-- field with an awkward shape that someone fixed by hand would be regenerated wrong forever. The
-- course is already on the vehicle and already server-side, so this is a pure capture -- no CP
-- file system involved.
function FieldQueueCourses:captureFromVehicle(fieldKey, vehicle)
    if vehicle == nil or vehicle.getCpCourses == nil then return nil, "vehicle has no CP courses" end
    local ok, courses = pcall(function() return vehicle:getCpCourses() end)
    if not ok or courses == nil or courses[1] == nil then return nil, "no course loaded in the vehicle" end
    local course = courses[1]
    if course.waypoints == nil or #course.waypoints == 0 then return nil, "loaded course has no waypoints" end
    -- Prefer the course's OWN work width over the vehicle's current setting: the course is the
    -- artefact being filed, and its width is what makes it reusable or not.
    local width = course.workWidth
    if width == nil or width <= 0 then width = self.getWorkWidth(vehicle) end
    if width == nil then return nil, "could not determine a work width" end
    return self:store(fieldKey, course, width, vehicle, "captured")
end

--------------------------------------------------------
-- Generation
--------------------------------------------------------

-- Queue a course generation. Returns false only when the request cannot be formed at all; an
-- accepted request reports its outcome through the callback, which always fires exactly once.
---@param callback function|nil callback(entry, err) -- entry is nil on failure
function FieldQueueCourses:generate(fieldKey, vehicle, callback)
    local field = FieldQueueFields:getField(fieldKey, vehicle)
    if field == nil then
        if callback then callback(nil, "unknown field: " .. tostring(fieldKey)) end
        return false
    end
    if vehicle == nil or vehicle.cpDetectFieldBoundary == nil then
        if callback then callback(nil, "no Courseplay-capable vehicle") end
        return false
    end
    local width = self.getWorkWidth(vehicle)
    if width == nil then
        if callback then callback(nil, "vehicle has no usable CP work width") end
        return false
    end

    table.insert(self.pending, {
        fieldKey  = fieldKey,
        field     = field,
        vehicle   = vehicle,
        workWidth = width,
        callback  = callback,
        elapsed   = 0,
    })
    FieldQueue.vlog(string.format("[FieldQueue] Course generation queued: %s @ %.1fm (%d in queue)",
        fieldKey, width, #self.pending))
    return true
end

local function finish(req, entry, err)
    if req.done then return end   -- the timeout and the callback can both reach us
    req.done = true
    if err ~= nil then
        FieldQueue.vlog(string.format("[FieldQueue] Course generation FAILED for %s: %s",
            tostring(req.fieldKey), tostring(err)))
    end
    if req.callback then req.callback(entry, err) end
end

-- Start the next queued request, if nothing is running and CP is free.
--
-- THE HAZARD THIS GUARDS: CpCourseGenerator:cpDetectFieldBoundary silently RETURNS when a
-- detection is already in progress on that vehicle -- it logs a warning and never calls the
-- callback. So a naive loop over ten fields starts one and leaves nine waiting on a callback that
-- will never arrive. Requests are therefore strictly serialized, and we refuse to start while the
-- vehicle reports a detection running (which may be Courseplay's own, not ours).
function FieldQueueCourses:startNext()
    if self.active ~= nil or #self.pending == 0 then return end

    local req = self.pending[1]
    local vehicle = req.vehicle
    if vehicle == nil or vehicle.cpIsFieldBoundaryDetectionRunning == nil then
        table.remove(self.pending, 1)
        finish(req, nil, "vehicle went away")
        return
    end
    local okRunning, running = pcall(function() return vehicle:cpIsFieldBoundaryDetectionRunning() end)
    if okRunning and running then
        return   -- CP is busy; try again next tick rather than being silently dropped
    end

    local env = FieldQueueFields.getCpEnv(vehicle)
    if env == nil or env.CourseGeneratorInterface == nil then
        table.remove(self.pending, 1)
        finish(req, nil, "Courseplay bridge unavailable")
        return
    end

    table.remove(self.pending, 1)
    req.elapsed = 0   -- the wait for CP to free up is timed separately from the run itself
    self.active = req

    local okSettings, settings = pcall(function() return vehicle:getCourseGeneratorSettings() end)
    if not okSettings or settings == nil then
        self.active = nil
        finish(req, nil, "no course generator settings")
        return
    end

    -- A fresh interface per request: it keeps per-run state (start position, callback, the
    -- generated course), so sharing one instance across queued requests would let a slow run
    -- overwrite the next one's context.
    local okNew, cgi = pcall(function() return env.CourseGeneratorInterface() end)
    if not okNew or cgi == nil then
        self.active = nil
        finish(req, nil, "could not create CourseGeneratorInterface")
        return
    end

    -- Start from the field's verified interior anchor, not the vehicle: the vehicle is usually
    -- nowhere near the field when a queue is being planned. It must be dx/dz rather than the
    -- centroid cx/cz -- the centroid of a concave field can sit outside it, and field boundary
    -- detection started off the field returns no polygon at all, which reads as "generator
    -- returned no course" with nothing to say why.
    local startPos = { x = req.field.dx, z = req.field.dz }

    FieldQueue.vlog(string.format("[FieldQueue] Generating course: %s @ %.1fm from x=%.0f z=%.0f",
        req.fieldKey, req.workWidth, startPos.x, startPos.z))

    local ok = pcall(function()
        cgi:startGenerationWithDetection(startPos, vehicle, settings, self, function(_, course)
            -- May fire on a later frame, or synchronously if CP fails fast; either is fine.
            if FieldQueueCourses.active ~= req then return end
            FieldQueueCourses.active = nil
            if course == nil then
                finish(req, nil, "generator returned no course (field too small or unreachable?)")
            else
                local entry = FieldQueueCourses:store(req.fieldKey, course, req.workWidth,
                    vehicle, "generated")
                finish(req, entry, nil)
            end
        end)
    end)
    if not ok then
        self.active = nil
        finish(req, nil, "startGenerationWithDetection raised an error")
    end
end

function FieldQueueCourses:updateGeneration(dt)
    if self.active ~= nil then
        self.active.elapsed = self.active.elapsed + dt
        if self.active.elapsed > self.GENERATE_TIMEOUT_MS then
            local req = self.active
            self.active = nil
            finish(req, nil, string.format("timed out after %.0fs", self.GENERATE_TIMEOUT_MS / 1000))
        end
        return
    end

    -- Age the head of the queue as well. startNext refuses to start while Courseplay reports a
    -- detection running, so without this a CP detection that never completes would park the whole
    -- queue indefinitely with nothing logged and no callback ever fired.
    if #self.pending > 0 then
        local head = self.pending[1]
        head.elapsed = head.elapsed + dt
        if head.elapsed > self.GENERATE_TIMEOUT_MS then
            table.remove(self.pending, 1)
            finish(head, nil, "timed out waiting for Courseplay to become free")
            return
        end
    end

    self:startNext()
end

--------------------------------------------------------
-- Persistence (savegame directory -- server side by definition)
--------------------------------------------------------

-- CP's Course writes a set of keys we do not want to track by hand; CpCourseManager exposes the
-- registration for exactly those, so the schema stays correct if CP adds a field to a course.
local xmlSchema = nil
local function getSchema(vehicle)
    if xmlSchema ~= nil then return xmlSchema end
    local env = FieldQueueFields.getCpEnv(vehicle)
    if env == nil or env.CpCourseManager == nil
            or env.CpCourseManager.registerXmlSchemaValues == nil then
        return nil
    end
    local schema = XMLSchema.new("FieldQueueCourses")
    local base = FieldQueueCourses.XML_ROOT .. ".course(?)"
    schema:register(XMLValueType.STRING, base .. "#fieldKey",    "Field key")
    schema:register(XMLValueType.FLOAT,  base .. "#workWidth",   "Work width the course was made for")
    schema:register(XMLValueType.STRING, base .. "#vehicleName", "Vehicle that produced it")
    schema:register(XMLValueType.STRING, base .. "#origin",      "generated or captured")
    schema:register(XMLValueType.INT,    base .. "#savedDay",    "In-game day it was stored")
    local ok = pcall(function()
        env.CpCourseManager.registerXmlSchemaValues(schema, base .. ".Course")
    end)
    if not ok then return nil end
    xmlSchema = schema
    return xmlSchema
end

local function getStorePath()
    if g_currentMission == nil or g_currentMission.missionInfo == nil then return nil end
    local dir = g_currentMission.missionInfo.savegameDirectory
    if dir == nil or dir == "" then return nil end   -- never-saved game: nothing to write into yet
    return dir .. "/" .. FieldQueueCourses.STORE_FILE
end

function FieldQueueCourses:save(vehicle)
    local path = getStorePath()
    if path == nil then return false end
    local schema = getSchema(vehicle)
    if schema == nil then
        FieldQueue.vlog("[FieldQueue] Course store NOT saved: Courseplay bridge unavailable")
        return false
    end

    local xmlFile = XMLFile.create("fqCourses", path, self.XML_ROOT, schema)
    if xmlFile == nil then return false end

    local i, saved = 0, 0
    for _, entry in pairs(self.library) do
        if entry.course ~= nil and entry.course.saveToXml ~= nil then
            local base = string.format("%s.course(%d)", self.XML_ROOT, i)
            xmlFile:setValue(base .. "#fieldKey",    entry.fieldKey)
            xmlFile:setValue(base .. "#workWidth",   entry.workWidth)
            xmlFile:setValue(base .. "#vehicleName", entry.vehicleName or "?")
            xmlFile:setValue(base .. "#origin",      entry.origin or "generated")
            xmlFile:setValue(base .. "#savedDay",    entry.savedDay or 0)
            local ok = pcall(function() entry.course:saveToXml(xmlFile, base .. ".Course") end)
            if ok then
                saved = saved + 1
                i = i + 1
            end
        end
    end

    xmlFile:save()
    xmlFile:delete()
    FieldQueue.vlog(string.format("[FieldQueue] Course store saved: %d courses -> %s", saved, path))
    return true
end

-- Failures here are reported with a plain print, NOT vlog. A store that exists on disk but does not
-- come back leaves an empty library that looks exactly like "nothing was ever generated", and the
-- player would silently regenerate everything. Same reasoning as the AutoDrive bridge warning.
local function warnLoadFailed(reason)
    print("[FieldQueue] WARNING: the course library could not be read (" .. reason .. "). " ..
        "Stored courses are unavailable this session; the file itself has not been touched.")
end

function FieldQueueCourses:load(vehicle)
    local path = getStorePath()
    -- No store yet is the normal state for a new savegame, so it stays quiet.
    if path == nil or not fileExists(path) then return false end
    local schema = getSchema(vehicle)
    if schema == nil then
        warnLoadFailed("Courseplay bridge unavailable")
        return false
    end
    local env = FieldQueueFields.getCpEnv(vehicle)
    if env == nil or env.Course == nil or env.Course.createFromXml == nil then
        warnLoadFailed("Courseplay Course class not reachable")
        return false
    end

    local xmlFile = XMLFile.loadIfExists("fqCourses", path, schema)
    if xmlFile == nil then
        warnLoadFailed("XML could not be opened -- " .. path)
        return false
    end

    local loaded = 0
    local i = 0
    while true do
        local base = string.format("%s.course(%d)", self.XML_ROOT, i)
        local fieldKey = xmlFile:getValue(base .. "#fieldKey")
        if fieldKey == nil then break end
        local width = xmlFile:getValue(base .. "#workWidth")
        -- nil vehicle: these courses belong to the library, not to whatever vehicle happened to
        -- trigger the load, and createFromXml only uses it for multi-vehicle lane offsets.
        local ok, course = pcall(function()
            return env.Course.createFromXml(nil, xmlFile, base .. ".Course")
        end)
        if ok and course ~= nil and width ~= nil then
            local key = self.libKey(fieldKey, width)
            self.library[key] = {
                libKey      = key,
                fieldKey    = fieldKey,
                workWidth   = width,
                course      = course,
                vehicleName = xmlFile:getValue(base .. "#vehicleName") or "?",
                origin      = xmlFile:getValue(base .. "#origin") or "generated",
                savedDay    = xmlFile:getValue(base .. "#savedDay") or 0,
                waypoints   = course.waypoints ~= nil and #course.waypoints or 0,
            }
            loaded = loaded + 1
        end
        i = i + 1
    end

    xmlFile:delete()
    FieldQueue.vlog(string.format("[FieldQueue] Course store loaded: %d courses from %s", loaded, path))
    return true
end

--------------------------------------------------------
-- Mod hooks
--------------------------------------------------------

FieldQueueCoursesRegister = {}

function FieldQueueCoursesRegister:loadMap()
    -- Deferred: at loadMap time no vehicle exists yet, so the CP bridge cannot be opened and the
    -- schema cannot be built. The first update tick with a vehicle present does the load instead.
    FieldQueueCourses.loadPending = true
end

function FieldQueueCoursesRegister:update(dt)
    -- Retry until Courseplay is reachable: reading the store needs Course.createFromXml, so the
    -- load has to wait for a CP-capable vehicle to exist, which it does not at loadMap time.
    if FieldQueueCourses.loadPending and FieldQueueFields.getCpEnv(nil) ~= nil then
        FieldQueueCourses.loadPending = false
        FieldQueueCourses:load(nil)
    end
    FieldQueueCourses:updateGeneration(dt)
end

addModEventListener(FieldQueueCoursesRegister)

-- Saving rides on the career save, the same hook Courseplay uses, so the store is written whenever
-- the savegame is -- and into that savegame's own directory.
local function onSaveMission(missionInfo)
    if missionInfo ~= nil and missionInfo.isValid then
        FieldQueueCourses:save(nil)
    end
end
FSCareerMissionInfo.saveToXMLFile =
    Utils.prependedFunction(FSCareerMissionInfo.saveToXMLFile, onSaveMission)

--------------------------------------------------------
-- Console commands
--------------------------------------------------------

function FieldQueueCourses:generateCmd(fieldArg)
    local vehicle = FieldQueue:getEnteredVehicle()
    if vehicle == nil or vehicle.cpDetectFieldBoundary == nil then
        print("[FieldQueue] Sit in a Courseplay-capable vehicle first (its work width is used).")
        return
    end
    local fieldKey = self.resolveFieldKey(fieldArg, vehicle)
    if fieldKey == nil then
        print(string.format("[FieldQueue] Unknown field '%s'. Try fqFields.", tostring(fieldArg)))
        return
    end
    local width = self.getWorkWidth(vehicle)
    print(string.format("[FieldQueue] Generating %s at %.1fm (%s)...",
        fieldKey, width or 0, vehicle:getName()))
    self:generate(fieldKey, vehicle, function(entry, err)
        if entry ~= nil then
            print(string.format("[FieldQueue] OK: %s -- %d waypoints", entry.libKey, entry.waypoints))
        else
            print(string.format("[FieldQueue] FAILED: %s", tostring(err)))
        end
    end)
end

function FieldQueueCourses:captureCmd(fieldArg)
    local vehicle = FieldQueue:getEnteredVehicle()
    local fieldKey = self.resolveFieldKey(fieldArg, vehicle)
    if fieldKey == nil then
        print(string.format("[FieldQueue] Unknown field '%s'. Try fqFields.", tostring(fieldArg)))
        return
    end
    local entry, err = self:captureFromVehicle(fieldKey, vehicle)
    if entry ~= nil then
        print(string.format("[FieldQueue] Captured: %s -- %d waypoints", entry.libKey, entry.waypoints))
    else
        print(string.format("[FieldQueue] Capture failed: %s", tostring(err)))
    end
end

function FieldQueueCourses:listCmd(filter)
    local n = 0
    local keys = {}
    for key, _ in pairs(self.library) do table.insert(keys, key) end
    table.sort(keys)
    print(string.format("[FieldQueue] Course library (%d entries, store: %s)",
        #keys, getStorePath() or "no savegame yet"))
    for _, key in ipairs(keys) do
        local e = self.library[key]
        if filter == nil or key:find(tostring(filter), 1, true) ~= nil then
            n = n + 1
            print(string.format("  %-22s %6.1fm  %5d wp  %-10s %s (day %d)",
                e.fieldKey, e.workWidth, e.waypoints, e.origin, e.vehicleName, e.savedDay))
        end
    end
    if n == 0 then print("  (nothing stored)") end
    if self.active ~= nil or #self.pending > 0 then
        print(string.format("  generating: %s, %d queued",
            self.active ~= nil and self.active.fieldKey or "-", #self.pending))
    end
end

function FieldQueueCourses:dropCmd(libKey)
    if libKey == nil then
        print("[FieldQueue] Usage: fqDropCourse <fieldKey@width>  (see fqCourses)")
        return
    end
    if self:remove(libKey) then
        print("[FieldQueue] Removed " .. libKey)
    else
        print("[FieldQueue] Not found: " .. libKey)
    end
end

addConsoleCommand("fqGenerate",   "FieldQueue: generate a course for a field <field>",  "generateCmd", FieldQueueCourses)
addConsoleCommand("fqCapture",    "FieldQueue: file the vehicle's CP course for <field>", "captureCmd", FieldQueueCourses)
addConsoleCommand("fqCourses",    "FieldQueue: list the course library [filter]",       "listCmd",     FieldQueueCourses)
addConsoleCommand("fqDropCourse", "FieldQueue: remove a stored course <fieldKey@width>", "dropCmd",    FieldQueueCourses)
