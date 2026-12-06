FieldQueue = {}
FieldQueue.MOD_NAME = g_currentModName
FieldQueue.MOD_DIR = g_currentModDirectory
FieldQueue.adMarkers = {}
FieldQueue.courses = {}       -- manual course cache populated via fqAddCourse console command
FieldQueue.cpCourseFiles = {} -- name → full file path, scanned from disk at map load
FieldQueue.savedQueues = {}   -- name → full file path, scanned from savegame/FieldQueue/
FieldQueue.queues = {}

FieldQueue.STATE = {
    IDLE            = "IDLE",
    AD_DRIVING      = "AD_DRIVING",
    CP_WORKING      = "CP_WORKING",
    FIELD_CYCLE     = "FIELD_CYCLE",
    FERTILIZE_CYCLE = "FERTILIZE_CYCLE",
    UNLOADER_CYCLE  = "UNLOADER_CYCLE",   -- combine-unloader actively serving (AD MODE_UNLOAD)
    UNLOADER_WAIT   = "UNLOADER_WAIT",     -- combine-unloader pre-staged at its wait point (MODE_DRIVETO)
    SUPPLY_CYCLE    = "SUPPLY_CYCLE",       -- manual supplier shuttling a field (AD MODE_PICKUPANDDELIVER)
    SUPPLY_RETURNING= "SUPPLY_RETURNING",   -- supplier sent home via the END hotkey -> drive to return, then stop
    AD_RETURNING    = "AD_RETURNING",
    ERROR           = "ERROR",
    FINISHED        = "FINISHED"
}

-- Forage-wagon: on the last job, force a final unload if the wagon still holds at
-- least this fill ratio after CP finishes the field ("any crop left").
FieldQueue.FINAL_UNLOAD_MIN_FILL = 0.05

-- Combine-unloader mode (adMode 5). An unloader goes to the harvester's field only once it cannot
-- get there first, then AD MODE_UNLOAD serves, dumps and rotates the unloaders. See the
-- combine-unloader block (FieldQueue:ulStart / :ulUpdate / :ulOnHarvesterFieldDone).
--
-- Offered again since the AutoDrive in use parks waiting unloaders at the field edge; FieldQueue
-- now only makes sure they reach a field after the harvester (see the combine-unloader block).
-- false skips mode-5 jobs with a log line and runs the rest of the queue.
--
-- CREW_ENABLED switches the unloader crew. It works best with the user's patched AutoDrive (waiting
-- unloaders parked at the field edge); with a standard one AutoDrive's own field behaviour applies.
-- Since 2026-12-06 the public release carries it, marked experimental in the game and the
-- description. build-zip.ps1 -NoCrew rewrites the line below to false. Off, the map page shows no
-- crew row, key or list, a crew kept in a savegame is never sent out, and stand-alone mode-5 jobs
-- are skipped.
FieldQueue.CREW_ENABLED = true
FieldQueue.ENABLE_UNLOADER = FieldQueue.CREW_ENABLED

-- Field exit follows AutoDrive's own per-vehicle "Exit field" (exitField) setting -- there is no
-- separate FieldQueue toggle. See startExitAndDriveLeg.

-- Logging is gated so the default log stays quiet -- on a dedicated server the server log isn't
-- readable by players anyway, so routine chatter there is useless. Toggle with the `fqVerbose`
-- console command. Only genuine errors and direct console-command output use plain print(); all
-- routine/operational logging goes through the gated helpers below:
--   dbg(fmt, ...)        -- format-style, auto-prefixes "[FieldQueue] " (in-file diagnostics)
--   FieldQueue.vlog(...) -- print-style, callable from every file       (gated routine logging)
-- DEBUG gates this machine's OWN log (SP / listen host / a dedicated-server operator's console).
-- In MP, individual clients opt in with `fqVerbose`; the server forwards each line only to those
-- subscribed connections (debugSubs), so one player's debugging never spams the others.
FieldQueue.DEBUG = false
FieldQueue.debugSubs = {}   -- server-side set of client connections that asked for forwarded logs
local function dbg(fmt, ...)
    if FieldQueue.DEBUG then
        print("[FieldQueue] " .. string.format(fmt, ...))
    end
end
-- Public so the spec / GUI / network files can route their routine logging through it too.
function FieldQueue.vlog(...)
    local hasSubs = next(FieldQueue.debugSubs) ~= nil
    if not FieldQueue.DEBUG and not hasSubs then return end
    if FieldQueue.DEBUG then print(...) end
    if g_server ~= nil and hasSubs and FQDebugLogEvent ~= nil then
        local n = select("#", ...)
        local msg
        if n <= 1 then
            msg = tostring(...)
        else
            local parts = {}
            for i = 1, n do parts[i] = tostring((select(i, ...))) end
            msg = table.concat(parts, " ")
        end
        -- Forward only to opted-in clients. pcall-guard each send so a subscriber that dropped
        -- without us noticing can never error the logger -- prune it from the set if the send fails.
        for conn in pairs(FieldQueue.debugSubs) do
            if not pcall(conn.sendEvent, conn, FQDebugLogEvent.new(msg)) then
                FieldQueue.debugSubs[conn] = nil
            end
        end
    end
end

local function setReverseDriving(vehicle, state)
    if vehicle.spec_reverseDriving == nil then return end
    if vehicle.setIsReverseDriving ~= nil then
        vehicle:setIsReverseDriving(state)
    else
        vehicle.spec_reverseDriving.isReverseDriving = state
    end
end

-- Consumable tanks (fuel/DEF/air/battery/gas) must not count toward the cargo fill ratio: a full
-- diesel tank on an otherwise-empty rig would nudge the ratio past FINAL_UNLOAD_MIN_FILL and
-- trigger a pointless dump run. Resolved lazily so a missing fill type on exotic maps is harmless.
local excludedFillTypes = nil
local function isCargoFillUnit(unit)
    if excludedFillTypes == nil then
        excludedFillTypes = {}
        for _, name in ipairs({ "DIESEL", "DEF", "AIR", "ELECTRICCHARGE", "METHANE" }) do
            local idx = g_fillTypeManager:getFillTypeIndexByName(name)
            if idx ~= nil then excludedFillTypes[idx] = true end
        end
    end
    return unit.fillType == nil or not excludedFillTypes[unit.fillType]
end

-- Cargo fill ratio over the WHOLE rig: recurses through attachments-of-attachments (tractor ->
-- dolly -> trailer is the standard forage/unloader setup; one-level scanning read such a trailer
-- as 0 and skipped the final dump).
local function getVehicleFillRatio(vehicle)
    local totalCap, totalFill = 0, 0
    local visited = {}
    local function scan(v)
        if v == nil or visited[v] then return end
        visited[v] = true
        if v.getFillUnits ~= nil then
            for _, unit in ipairs(v:getFillUnits()) do
                if isCargoFillUnit(unit) then
                    totalCap  = totalCap  + (unit.capacity  or 0)
                    totalFill = totalFill + (unit.fillLevel or 0)
                end
            end
        end
        if v.getAttachedImplements ~= nil then
            for _, impl in ipairs(v:getAttachedImplements()) do
                if impl.object ~= nil then scan(impl.object) end
            end
        end
    end
    scan(vehicle)
    if totalCap == 0 then return 0 end
    return totalFill / totalCap
end

-- Fake File object passed to vehicle:appendLoadedCpCourse().
-- CP calls file:load(schema, key, lambda, vehicle, ...) on it.
-- We just forward the call using XMLFile.load() with the schema CP provides,
-- then invoke CP's lambda — which runs in CP's environment and creates real Course objects.
local function makeFakeFile(fullPath, fileName)
    return {
        fullPath = fullPath,
        name = fileName,
        load = function(self, xmlSchema, xmlBaseKey, lambda, class, ...)
            local xmlFile = XMLFile.load("FQ_TempCourse", self.fullPath, xmlSchema)
            if xmlFile == nil then
                print("[FieldQueue] Could not load course XML: " .. self.fullPath)
                return false
            end
            local retValue
            if class then
                retValue = lambda(class, xmlFile, xmlBaseKey, ..., self.name)
            else
                retValue = lambda(xmlFile, xmlBaseKey, ..., self.name)
            end
            xmlFile:delete()
            return retValue
        end
    }
end

local function loadCpCourseForJob(vehicle, cpCourseName)
    local path = FieldQueue.cpCourseFiles[cpCourseName]
    if path == nil then
        local mapId  = g_currentMission.missionInfo.mapId
        local cpBase = getUserProfileAppPath() .. "modSettings/FS25_Courseplay/Courses/" .. mapId
        for _, subDir in ipairs({"Multiplayer", "Singleplayer"}) do
            local candidate = cpBase .. "/" .. subDir .. "/" .. cpCourseName .. ".xml"
            if fileExists(candidate) then
                path = candidate
                FieldQueue.cpCourseFiles[cpCourseName] = candidate
                break
            end
        end
    end
    if path ~= nil then
        local fileName = path:match("([^/]+)$")
        vehicle:appendLoadedCpCourse(makeFakeFile(path, fileName))
        return true
    elseif FieldQueue.courses[cpCourseName] ~= nil then
        vehicle:setFieldWorkCourse(FieldQueue.courses[cpCourseName])
        return true
    elseif FieldQueueCourses ~= nil and FieldQueueCourses.library[cpCourseName] ~= nil
            and FieldQueueCourses:bodyOf(cpCourseName, vehicle) ~= nil then
        -- A library course named by its key, after a reload: the store was read back from the
        -- savegame, but only the map page's start path publishes into FieldQueue.courses, so a
        -- restored queue's resume would otherwise find nothing and wait for a client that never
        -- comes. A Courseplay course ("cp:...") is read from its file here on first use.
        vehicle:setFieldWorkCourse(FieldQueueCourses:bodyOf(cpCourseName, vehicle))
        return true
    end
    -- Expected (not an error) on a dedicated server: the course files live on the clients, so the
    -- server's disk read misses and a client loads/syncs the course instead. Keep it as debug-only.
    dbg("loadCpCourseForJob: Kurs '%s' nicht gefunden (Server-Disk) — Client lädt ihn", cpCourseName)
    return false
end

-- Load a CP course for an AD-driven cycle mode (forage FIELD_CYCLE / fertilize FERTILIZE_CYCLE),
-- where AutoDrive — not FieldQueue — starts CP on field arrival via its native handoff.
-- On SP / a listen server the server has the course files, so the local load puts the course on
-- the vehicle directly. On a dedicated server the files only exist on the clients, so the local
-- load fails; we additionally tell clients to load it (FQLoadCourseEvent) and their
-- appendLoadedCpCourse syncs the course back to the server (Courseplay CoursesEvent). Either way
-- the server ends up with the course on the vehicle before AD hands off.
local function loadCpCourseForCycleMode(vehicle, cpCourseName)
    loadCpCourseForJob(vehicle, cpCourseName)  -- succeeds on SP/listen server; harmless miss on dedicated
    if g_server ~= nil and FQLoadCourseEvent ~= nil then
        g_server:broadcastEvent(FQLoadCourseEvent.new(vehicle, cpCourseName))
    end
end

-- Combine-unloader (adMode 5): put the vehicle into AD MODE_UNLOAD to autonomously
-- service the harvester (first marker = field staging, second marker = dump). Runs no
-- CP course; FieldQueue just waits for the harvester's finish signal. Shared by the
-- initial start (processNextJob) and the follow-to-next-field retarget.
-- Combine-unloader start lives in FieldQueue:ulStart (the combine-unloader block, defined below the
-- AD-leg helpers it uses).

-- Our mod runs in its own Lua environment, so AutoDrive's globals (the task classes,
-- ADGraphManager, the AutoDrive table) are invisible here. Any AD-defined function still
-- carries AD's environment, so getfenv on one hands us AD's globals. Cached after the first
-- successful lookup. Returns nil if anything's missing (caller then falls back).
local adEnvCache = nil
-- One-shot warning (plain print, NOT verbose-gated): if this bridge dies -- GIANTS nils getfenv in a
-- patch, or an AD update renames a task class -- everything degrades silently (stale marker lists on
-- dedicated servers, wait points not resolving, plain exit legs). A single log line names the cause
-- so a user's log is diagnosable instead of just "unloaders behave oddly".
local warnedAdEnvBroken = false
local function warnAdEnvBroken(reason)
    if warnedAdEnvBroken then return end
    warnedAdEnvBroken = true
    print("[FieldQueue] WARNING: live AutoDrive bridge unavailable (" .. reason .. "). " ..
        "Falling back to AutoDrive's config file: markers created this session may not resolve " ..
        "on a dedicated server, and field-exit legs use plain routing.")
end
local function getAdEnv(vehicle)
    if adEnvCache ~= nil then return adEnvCache end
    if vehicle == nil or vehicle.ad == nil or vehicle.ad.taskModule == nil then
        return nil   -- normal transient state (no vehicle yet); not a bridge failure
    end
    if getfenv == nil then
        warnAdEnvBroken("getfenv removed by the engine")
        return nil
    end
    local fn = vehicle.ad.taskModule.addTask
    if type(fn) ~= "function" then return nil end
    local ok, env = pcall(getfenv, fn)
    if ok and type(env) == "table"
            and env.ExitFieldTask ~= nil and env.DriveToDestinationTask ~= nil
            and env.StopAndDisableADTask ~= nil and env.ADGraphManager ~= nil
            and env.AutoDrive ~= nil then
        adEnvCache = env
    else
        warnAdEnvBroken("AutoDrive environment validation failed -- AD update renamed internals?")
        dbg("getAdEnv fehlgeschlagen: getfenv ok=%s, env=%s, ExitFieldTask=%s, DriveToDestinationTask=%s, StopAndDisableADTask=%s, ADGraphManager=%s, AutoDrive=%s",
            tostring(ok), type(env),
            tostring(type(env) == "table" and env.ExitFieldTask ~= nil),
            tostring(type(env) == "table" and env.DriveToDestinationTask ~= nil),
            tostring(type(env) == "table" and env.StopAndDisableADTask ~= nil),
            tostring(type(env) == "table" and env.ADGraphManager ~= nil),
            tostring(type(env) == "table" and env.AutoDrive ~= nil))
    end
    return adEnvCache
end

-- Public accessor for FieldQueueFields (AutoDrive marker resolution). Deliberately shares this
-- one cached bridge and its one-shot warning instead of opening a second one: two bridges would
-- mean two independent validations and two warnings for a single underlying failure.
function FieldQueue.getAdEnvForFields(vehicle)
    return getAdEnv(vehicle)
end

-- Put a vehicle into the game's update loop after AutoDrive was started on it. One nobody sits in
-- is not updated (Vehicle.isActive stays false, although getIsActive() says true), so AutoDrive's
-- onUpdate never runs: the leg reports active, the motor never starts and the tractor stands where
-- it is. AutoDrive raises it itself only once its implements are folded -- which needs that very
-- update. Found on a dedicated server with nobody connected (2026-12-04); it hits any
-- start of a vehicle nobody is in: one picked on the map, or Continue after a server restart. Once
-- it drives, AutoDrive being active keeps it in the loop.
function FieldQueue.wakeVehicle(vehicle)
    if vehicle ~= nil and vehicle.raiseActive ~= nil then vehicle:raiseActive() end
end

-- Drive to a destination marker, leaving the current field via AutoDrive's ExitFieldTask so the
-- vehicle uses the field's designated exit (honoring the player's AD "exitField" setting:
-- start / behind-start / closest) instead of cutting to the geometrically nearest waypoint.
-- This mirrors what AD modes 2/4/5 do. We hand-build the task queue (ExitField → DriveTo →
-- Stop) under MODE_DRIVETO, keeping the mode's own task slot empty so its handleFinishedTask
-- stays a no-op and the terminal StopAndDisableADTask is what stops AD (→ our arrival poll).
-- newState is the queue state to enter (AD_DRIVING for field-to-field, AD_RETURNING for a return
-- leg) so onAdFinished routes correctly on arrival. exitOnly=true drives only off the field (no
-- drive-to-destination task) — used to field-exit before a mode-3 dump. Returns true if the exit
-- leg was started, false if it doesn't fit (AD internals unavailable, not on a field, markers
-- missing/unconnected) so the caller can fall back to a plain leg.
local function startExitAndDriveLeg(vehicle, prevFieldName, destMarkerName, newState, queue, exitOnly)
    if prevFieldName == nil or prevFieldName == "" or destMarkerName == nil or destMarkerName == "" then
        dbg("Field exit: no previous field -- plain leg")
        return false
    end
    local env = getAdEnv(vehicle)
    if env == nil then
        dbg("Field exit: AutoDrive env not reachable (getfenv) -- plain leg")
        return false
    end
    -- Follow AutoDrive's own per-vehicle "Exit field" setting (exitField): 0 = default, 1 = after
    -- start (both leave via the designated field exit), 2 = closest (nearest network point, like a
    -- plain leg). Run our designated-exit leg only for 0/1; on "closest" fall back to a plain drive
    -- leg. ExitFieldTask honors the exact strategy internally once engaged.
    if env.AutoDrive ~= nil and env.AutoDrive.getSetting ~= nil
            and env.AutoDrive.getSetting("exitField", vehicle) == 2 then
        dbg("Field exit: AutoDrive exitField=closest -- plain leg")
        return false
    end

    -- Only worthwhile when actually sitting on a field. AD's own modes gate this at 30 m from
    -- the network (close → just drive straight on), but that straight join is exactly what we
    -- want to avoid on sparse/fenced fields, so we lower the floor to the vehicle's driver
    -- radius: if it's within ~its own length of the network it's effectively already on it,
    -- otherwise we use the field's designated exit even when fairly close.
    local x, y, z = getWorldTranslation(vehicle.components[1].node)
    local onField = env.AutoDrive.checkIsOnField ~= nil and env.AutoDrive.checkIsOnField(x, y, z)
    local dist = env.ADGraphManager:getDistanceFromNetwork(vehicle)
    local floor = (env.AutoDrive.getDriverRadius ~= nil and env.AutoDrive.getDriverRadius(vehicle)) or 5
    dbg("Feldausfahrt-Check: onField=%s, Abstand zum Netz=%.1f m, Schwelle=%.1f m",
        tostring(onField), dist or -1, floor)
    if not onField then return false end
    if dist <= floor then return false end

    local sm = vehicle.ad.stateModule
    sm:setMode(1)
    sm:setFirstMarkerByName(prevFieldName)    -- field we're leaving (exit anchor)
    sm:setSecondMarkerByName(destMarkerName)  -- destination (orients the exit + drive target)
    local firstWp  = sm:getFirstWayPoint()
    local secondWp = sm:getSecondWayPoint()
    if firstWp == nil or firstWp < 0 or secondWp == nil or secondWp < 0 then
        dbg("Feldausfahrt: Marker-Waypoints ungültig (first=%s, second=%s) — normaler Leg",
            tostring(firstWp), tostring(secondWp))
        return false
    end
    -- ExitFieldTask aborts the whole run (stranding the vehicle on the field) if the two
    -- markers aren't connected on the network, so validate the route exists first.
    local route = env.ADGraphManager:pathFromTo(firstWp, secondWp)
    if route == nil or #route < 2 then
        dbg("Feldausfahrt: keine Netz-Verbindung zwischen den Feldern — normaler Leg")
        return false
    end

    queue.state               = newState
    queue.adWasActive         = false
    queue.adWaitTime          = 0
    queue.adFinishedNaturally = false
    setReverseDriving(vehicle, false)
    if sm.setStartHelper ~= nil then sm:setStartHelper(false) end

    if not sm:isActive() then vehicle:startAutoDrive() end
    -- Clear MODE_DRIVETO's own task slot so its handleFinishedTask is a no-op for our tasks.
    if vehicle.ad.modes[1] ~= nil and vehicle.ad.modes[1].reset ~= nil then
        vehicle.ad.modes[1]:reset()
    end
    vehicle.ad.taskModule:abortAllTasks()
    vehicle.ad.taskModule:addTask(env.ExitFieldTask:new(vehicle))
    if not exitOnly then
        vehicle.ad.taskModule:addTask(env.DriveToDestinationTask:new(vehicle, secondWp))
    end
    vehicle.ad.taskModule:addTask(env.StopAndDisableADTask:new(vehicle))
    FieldQueue.wakeVehicle(vehicle)

    dbg("%s verlässt Feld '%s' via AD-Feldausfahrt → '%s'%s",
        vehicle:getFullName() or "vehicle", prevFieldName, destMarkerName,
        exitOnly and " (nur Ausfahrt)" or "")
    FieldQueue:broadcastQueueState(vehicle)
    return true
end

--------------------------------------------------------
-- AD Marker Verwaltung (via XML)
--------------------------------------------------------

function FieldQueue:loadAdMarkers()
    self.adMarkers = {}

    local path
    if g_currentMission.missionInfo.savegameDirectory ~= nil then
        path = g_currentMission.missionInfo.savegameDirectory .. "/AutoDrive_config.xml"
    else
        path = getUserProfileAppPath() .. "savegame" .. tostring(g_currentMission.missionInfo.savegameIndex) .. "/AutoDrive_config.xml"
    end

    if not fileExists(path) then
        FieldQueue.vlog("[FieldQueue] AutoDrive XML not found: " .. tostring(path))
        return
    end

    local xmlFile = loadXMLFile("FQ_AutoDrive_XML", path)
    if xmlFile == nil or xmlFile == 0 then
        FieldQueue.vlog("[FieldQueue] AutoDrive XML could not be loaded")
        return
    end

    -- AutoDrive writes markers as child elements, not XML attributes.
    -- Correct path: "AutoDrive.mapmarker.mm1.name"  (child element)
    -- Wrong path:   "AutoDrive.mapmarker.mm1#name"  (attribute — we were using this before)
    local counter = 1
    while true do
        local base  = "AutoDrive.mapmarker.mm" .. counter
        local name  = getXMLString(xmlFile, base .. ".name")
        if name == nil then break end
        local group = getXMLString(xmlFile, base .. ".group") or "All"
        self.adMarkers[name] = { group = group }
        counter = counter + 1
    end

    delete(xmlFile)
    local count = counter - 1
    if count > 0 then
        FieldQueue.vlog(string.format("[FieldQueue] Loaded %d AD markers from XML", count))
    else
        FieldQueue.vlog("[FieldQueue] WARNING: XML found but 0 markers - unknown format")
    end
end

-- Read AutoDrive's LIVE in-memory markers (ADGraphManager.mapMarkers) instead of the on-disk
-- AutoDrive_config.xml, which AD only rewrites on save. This is what lets newly created markers show
-- up without reloading the game -- and it's also more correct in multiplayer, where the client reads
-- its own synced graph rather than the server's config file. Needs an AD-equipped vehicle to bridge
-- into AD's Lua env (getAdEnv). Returns true on success so the caller can fall back to the file reader.
function FieldQueue:loadAdMarkersLive(vehicle)
    local env = getAdEnv(vehicle)
    if env == nil or env.ADGraphManager == nil or env.ADGraphManager.getMapMarkers == nil then
        return false
    end
    local ok, markers = pcall(function() return env.ADGraphManager:getMapMarkers() end)
    if not ok or type(markers) ~= "table" then return false end
    local fresh, count = {}, 0
    for _, m in pairs(markers) do
        if type(m) == "table" and m.name ~= nil then
            fresh[m.name] = { group = m.group or "All" }
            count = count + 1
        end
    end
    if count == 0 then return false end
    self.adMarkers = fresh
    return true
end

-- Refresh the cached AD markers: live data first (no reload needed), config XML as fallback.
function FieldQueue:refreshAdMarkers(vehicle)
    if self:loadAdMarkersLive(vehicle) then return end
    self:loadAdMarkers()
end

--------------------------------------------------------
-- CP Kurs-Dateien einlesen
--------------------------------------------------------

function FieldQueue:loadCpCourseFiles()
    self.cpCourseFiles = {}

    local mapId  = g_currentMission.missionInfo.mapId
    local cpBase = getUserProfileAppPath() .. "modSettings/FS25_Courseplay/Courses/" .. mapId

    local function scanDir(dir, prefix)
        local scanner = { dir = dir, subdirs = {} }
        function scanner:fileCallback(name, isDirectory)
            if isDirectory then
                table.insert(self.subdirs, { dir = self.dir .. "/" .. name, name = name })
            else
                local baseName = (name:sub(-4):lower() == ".xml") and name:sub(1, -5) or name
                local displayName = (prefix ~= "") and (prefix .. "/" .. baseName) or baseName
                FieldQueue.cpCourseFiles[displayName] = self.dir .. "/" .. name
            end
        end
        getFiles(dir, 'fileCallback', scanner)
        for _, sub in ipairs(scanner.subdirs) do
            local subPrefix = (prefix ~= "") and (prefix .. "/" .. sub.name) or sub.name
            scanDir(sub.dir, subPrefix)
        end
    end

    -- Scan both SP and MP subdirectories; MP wins on name collision
    for _, subDir in ipairs({"Singleplayer", "Multiplayer"}) do
        pcall(scanDir, cpBase .. "/" .. subDir, "")
    end

    local count = 0
    for _ in pairs(FieldQueue.cpCourseFiles) do count = count + 1 end
    FieldQueue.vlog(string.format("[FieldQueue] Found %d CP courses in: %s", count, cpBase))
end

--------------------------------------------------------
-- Gespeicherte Queues (Speichern / Laden)
--------------------------------------------------------

function FieldQueue:getSavedQueueDir()
    local mapId  = g_currentMission.missionInfo.mapId
    local saveId
    if g_currentMission.missionInfo.savegameDirectory ~= nil then
        saveId = g_currentMission.missionInfo.savegameDirectory:match("([^/\\]+)$") or "default"
    else
        saveId = "savegame" .. tostring(g_currentMission.missionInfo.savegameIndex or 0)
    end
    return getUserProfileAppPath() .. "modSettings/FS25_FieldQueue/" .. mapId .. "/" .. saveId
end

function FieldQueue:ensureSavedQueueDir()
    local base   = getUserProfileAppPath() .. "modSettings/FS25_FieldQueue"
    local mapId  = g_currentMission.missionInfo.mapId
    local dir    = self:getSavedQueueDir()
    createFolder(base)
    createFolder(base .. "/" .. mapId)
    createFolder(dir)
    return dir
end

function FieldQueue:loadSavedQueues()
    self.savedQueues = {}
    local baseDir = self:getSavedQueueDir()

    local function scanDir(dir, prefix)
        local scanner = { dir = dir, subdirs = {} }
        function scanner:fileCallback(name, isDirectory)
            if isDirectory then
                table.insert(self.subdirs, { dir = self.dir .. "/" .. name, name = name })
            elseif name:sub(-4) == ".xml" then
                local filePath = self.dir .. "/" .. name
                if name == "config.xml" then return end  -- ignore any leftover config from older versions
                local check = loadXMLFile("FQ_Check", filePath)
                local isDeleted, storedName = false, nil
                if check ~= nil and check ~= 0 then
                    isDeleted  = getXMLBool(check, "FieldQueue#deleted") == true
                    storedName = getXMLString(check, "FieldQueue#name")
                    delete(check)
                end
                if not isDeleted then
                    -- Prefer the name stored inside the file (keeps ä/ö/ü); the filename mangles
                    -- non-ASCII to underscores. Older files without a stored name fall back to it.
                    local displayName = storedName
                    if displayName == nil or displayName == "" then
                        displayName = (prefix ~= "") and (prefix .. "/" .. name:sub(1, -5)) or name:sub(1, -5)
                    end
                    FieldQueue.savedQueues[displayName] = filePath
                end
            end
        end
        getFiles(dir, 'fileCallback', scanner)
        for _, sub in ipairs(scanner.subdirs) do
            local subPrefix = (prefix ~= "") and (prefix .. "/" .. sub.name) or sub.name
            scanDir(sub.dir, subPrefix)
        end
    end

    scanDir(baseDir, "")
    local count = 0
    for _ in pairs(self.savedQueues) do count = count + 1 end
    FieldQueue.vlog(string.format("[FieldQueue] Found %d saved queue(s)", count))
end

-- Object-API job serialization (XMLFile object with :setValue/:getValue), used by the
-- per-vehicle savegame persistence in FieldQueueSpec. (The named save/load to user files
-- below uses the legacy handle-based XML API and keeps its own inline serialization.)
function FieldQueue.writeJobToXml(xmlFile, key, job)
    xmlFile:setValue(key .. "#adTargetName",   job.adTargetName or "")
    xmlFile:setValue(key .. "#cpCourseName",   job.cpCourseName or "")
    xmlFile:setValue(key .. "#reverseOnField", job.reverseOnField == true)
    xmlFile:setValue(key .. "#adReturnName",   job.adReturnName or "")
    xmlFile:setValue(key .. "#adMode",         job.adMode or 1)
    xmlFile:setValue(key .. "#adSecondName",   job.adSecondName or "")
    xmlFile:setValue(key .. "#fillTypeName",   job.fillTypeName or "")
    xmlFile:setValue(key .. "#adWaitName",     job.adWaitName or "")
    xmlFile:setValue(key .. "#seedFruit",      job.seedFruit or "")
    xmlFile:setValue(key .. "#missionFull",    job.missionFull == true)
    -- Field and width are what the map page needs to show the job back after a reload.
    xmlFile:setValue(key .. "#fieldKey",       job.fieldKey or "")
    xmlFile:setValue(key .. "#courseWidth",    type(job.courseWidth) == "number" and job.courseWidth or 0)
end

function FieldQueue.readJobFromXml(xmlFile, key)
    local adTargetName = xmlFile:getValue(key .. "#adTargetName")
    if adTargetName == nil or adTargetName == "" then return nil end
    -- Both absent from saves written before the map page existed; buildJob tolerates nil.
    local fieldKey = xmlFile:getValue(key .. "#fieldKey", "")
    if fieldKey == "" then fieldKey = nil end
    local courseWidth = xmlFile:getValue(key .. "#courseWidth", 0)
    if courseWidth == 0 then courseWidth = nil end
    if fieldKey == nil then
        -- A save from before the field was persisted: recover it from a library course name, so
        -- the next save carries it.
        fieldKey, courseWidth = FieldQueue.jobFieldInfo({
            cpCourseName = xmlFile:getValue(key .. "#cpCourseName", ""), courseWidth = courseWidth })
    end
    -- nil vehicle: a restored job keeps its stored reverseOnField rather than re-reading whatever
    -- the tractor is doing now.
    return FieldQueue:buildJob(nil, {
        fieldKey       = fieldKey,
        courseWidth    = courseWidth,
        adTargetName   = adTargetName,
        cpCourseName   = xmlFile:getValue(key .. "#cpCourseName", ""),
        reverseOnField = xmlFile:getValue(key .. "#reverseOnField", false),
        adReturnName   = xmlFile:getValue(key .. "#adReturnName", ""),
        adMode         = xmlFile:getValue(key .. "#adMode", 1),
        adSecondName   = xmlFile:getValue(key .. "#adSecondName", ""),
        fillTypeName   = xmlFile:getValue(key .. "#fillTypeName", ""),
        adWaitName     = xmlFile:getValue(key .. "#adWaitName", ""),
        seedFruit      = xmlFile:getValue(key .. "#seedFruit", ""),
        missionFull    = xmlFile:getValue(key .. "#missionFull", false),
    })
end

function FieldQueue:saveQueueToFile(vehicle, queueName)
    if not g_currentMission:getIsServer() then
        g_client:getServerConnection():sendEvent(FQSaveQueueEvent.new(vehicle, queueName))
        return true
    end
    if queueName == nil or queueName == "" then
        print("[FieldQueue] No name given!")
        return false
    end
    local queue = self.queues[vehicle]
    if queue == nil or #queue.jobs == 0 then
        print("[FieldQueue] Queue is empty!")
        return false
    end

    local baseDir = self:ensureSavedQueueDir()

    -- "Ernte/Route1" → create subfolder "Ernte", file "Route1.xml". Sanitize each path part for the
    -- file system (non-ASCII like ä/ö/ü and odd chars → "_"); the original name (with umlauts) is
    -- preserved in the #name attribute below for display.
    local parts = {}
    for part in queueName:gmatch("[^/\\]+") do
        table.insert(parts, (part:gsub("[^%w%-_]", "_")))
    end
    if #parts == 0 then
        print("[FieldQueue] Invalid queue name!")
        return false
    end
    local dir = baseDir
    for i = 1, #parts - 1 do
        dir = dir .. "/" .. parts[i]
        createFolder(dir)
    end

    -- The sanitization above is lossy ("Mähen" and "Möhen" both become "M__hen"), so different queue
    -- names can map to the same file -- overwriting would silently destroy the other queue. Slot
    -- selection, in order of preference:
    --   1. the slot that ALREADY stores this name (exact #name match, or a legacy no-#name file
    --      whose filename-derived display name -- how loadSavedQueues lists it -- equals it). A
    --      re-save must update in place; taking a merely-free slot instead would leave two live
    --      files holding the same name, and load/delete would then hit whichever one scans last.
    --   2. otherwise the first FREE slot: nonexistent, tombstoned (deleteSavedQueue leaves deleted
    --      markers -- no file-delete API), or unreadable.
    -- The scan stops at the first nonexistent file: slots are allocated sequentially and tombstones
    -- remain as files, so nothing can exist past that point.
    local fileBaseName = parts[#parts]
    local legacyPrefix = table.concat(parts, "/", 1, #parts - 1)
    local function inspectSlot(path, fileBase)
        if not fileExists(path) then return "missing" end
        local check = loadXMLFile("FQ_CheckQueue", path)
        if check == nil or check == 0 then return "free" end   -- unreadable -> reusable
        local storedName = getXMLString(check, "FieldQueue#name")
        local deleted    = getXMLBool(check, "FieldQueue#deleted")
        delete(check)
        if deleted == true then return "free" end
        if storedName == nil or storedName == "" then
            -- Legacy file without #name: loadSavedQueues lists it under its filename-derived name,
            -- so it is a live queue -- only OUR slot when that derived name is what's being saved.
            storedName = (legacyPrefix ~= "") and (legacyPrefix .. "/" .. fileBase) or fileBase
        end
        return (storedName == queueName) and "ours" or "taken"
    end
    local fullPath, firstFree = nil, nil
    for s = 1, 99 do
        local fileBase  = (s == 1) and fileBaseName or (fileBaseName .. "_" .. s)
        local candidate = dir .. "/" .. fileBase .. ".xml"
        local state = inspectSlot(candidate, fileBase)
        if state == "ours" then
            fullPath = candidate   -- in-place update of this queue's existing slot
            break
        end
        if state ~= "taken" and firstFree == nil then firstFree = candidate end
        if state == "missing" then break end   -- nothing can exist past the first gap
    end
    -- All 99 taken by other names: give up disambiguating and overwrite the base slot (was the
    -- pre-guard behavior; practically unreachable).
    fullPath = fullPath or firstFree or (dir .. "/" .. fileBaseName .. ".xml")

    local xmlFile = createXMLFile("FQ_SaveQueue", fullPath, "FieldQueue")
    if xmlFile == nil or xmlFile == 0 then
        print("[FieldQueue] Could not create file: " .. fullPath)
        return false
    end
    -- Store the original name (with umlauts) inside the file. The on-disk file name is sanitized to
    -- ASCII above, but this XML value keeps the UTF-8 intact; loadSavedQueues reads it back so the
    -- saved-queue list shows the real name.
    setXMLString(xmlFile, "FieldQueue#name", queueName)
    -- Keep this field list in sync with FieldQueue.writeJobToXml (the savegame serializer) -- it is
    -- the canonical set. This named-recipe path uses the legacy handle XML API, hence the duplication.
    for i, job in ipairs(queue.jobs) do
        local key = string.format("FieldQueue.job(%d)", i - 1)
        setXMLString(xmlFile, key .. "#adTargetName",   job.adTargetName)
        setXMLString(xmlFile, key .. "#cpCourseName",   job.cpCourseName)
        setXMLBool(xmlFile,   key .. "#reverseOnField", job.reverseOnField == true)
        setXMLString(xmlFile, key .. "#adReturnName",   job.adReturnName or "")
        setXMLInt(xmlFile,    key .. "#adMode",         job.adMode or 1)
        setXMLString(xmlFile, key .. "#adSecondName",   job.adSecondName or "")
        setXMLString(xmlFile, key .. "#fillTypeName",   job.fillTypeName or "")
        setXMLString(xmlFile, key .. "#adWaitName",     job.adWaitName or "")
        setXMLString(xmlFile, key .. "#seedFruit",      job.seedFruit or "")
        setXMLBool(xmlFile,   key .. "#missionFull",    job.missionFull == true)
    end
    saveXMLFile(xmlFile)
    delete(xmlFile)

    self:loadSavedQueues()
    self:broadcastSavedQueues()
    FieldQueue.vlog(string.format("[FieldQueue] Queue '%s' saved (%d jobs)", queueName, #queue.jobs))
    return true
end

function FieldQueue:deleteSavedQueue(name)
    if not g_currentMission:getIsServer() then
        g_client:getServerConnection():sendEvent(FQDeleteSavedQueueEvent.new(name))
        return true
    end
    local path = self.savedQueues[name]
    if path == nil then
        print(string.format("[FieldQueue] Queue '%s' not found!", name))
        return false
    end
    -- FS25 Lua has no file-delete API; overwrite with a deleted marker
    local xmlFile = createXMLFile("FQ_Del", path, "FieldQueue")
    if xmlFile == nil or xmlFile == 0 then
        print("[FieldQueue] Could not delete queue: " .. path)
        return false
    end
    setXMLBool(xmlFile, "FieldQueue#deleted", true)
    saveXMLFile(xmlFile)
    delete(xmlFile)
    self:loadSavedQueues()
    self:broadcastSavedQueues()
    FieldQueue.vlog(string.format("[FieldQueue] Queue '%s' deleted", name))
    return true
end

function FieldQueue:loadSavedQueueIntoVehicle(vehicle, queueName)
    if not g_currentMission:getIsServer() then
        g_client:getServerConnection():sendEvent(FQLoadQueueEvent.new(vehicle, queueName))
        return true
    end
    local path = self.savedQueues[queueName]
    if path == nil then
        print(string.format("[FieldQueue] Queue '%s' not found!", queueName))
        return false
    end
    local queue = self:getOrCreateQueue(vehicle)
    if queue.isRunning then
        print("[FieldQueue] Queue is still running! Stop it first.")
        return false
    end

    local xmlFile = loadXMLFile("FQ_LoadQueue", path)
    if xmlFile == nil or xmlFile == 0 then
        print("[FieldQueue] Could not load queue: " .. path)
        return false
    end

    queue.jobs = {}
    queue.currentJobIndex = 1
    queue.state = FieldQueue.STATE.IDLE
    queue.resumable = false   -- loading a fresh recipe replaces any restored progress

    local i = 0
    while true do
        local baseKey = string.format("FieldQueue.job(%d)", i)
        local adName  = getXMLString(xmlFile, baseKey .. "#adTargetName")
        if adName == nil then break end
        local cpName     = getXMLString(xmlFile, baseKey .. "#cpCourseName") or ""
        local reverse    = getXMLBool(xmlFile,   baseKey .. "#reverseOnField") == true
        local adReturn   = getXMLString(xmlFile, baseKey .. "#adReturnName") or ""
        local adMode     = getXMLInt(xmlFile,    baseKey .. "#adMode") or 1
        local adSecond   = getXMLString(xmlFile, baseKey .. "#adSecondName") or ""
        local fillType   = getXMLString(xmlFile, baseKey .. "#fillTypeName") or ""
        local adWait     = getXMLString(xmlFile, baseKey .. "#adWaitName") or ""  -- "" for pre-update recipes
        local seedFruit  = getXMLString(xmlFile, baseKey .. "#seedFruit") or ""
        local missionFull = getXMLBool(xmlFile,  baseKey .. "#missionFull") == true
        table.insert(queue.jobs, self:buildJob(nil, {
            adTargetName   = adName,
            cpCourseName   = cpName,
            reverseOnField = reverse,
            adReturnName   = adReturn,
            adMode         = adMode,
            adSecondName   = adSecond,
            fillTypeName   = fillType,
            adWaitName     = adWait,
            seedFruit      = seedFruit,
            missionFull    = missionFull,
        }))
        i = i + 1
    end
    delete(xmlFile)

    self:broadcastQueueState(vehicle)
    FieldQueue.vlog(string.format("[FieldQueue] Queue '%s' loaded (%d jobs)", queueName, #queue.jobs))
    return true
end

--------------------------------------------------------
-- Queue Verwaltung
--------------------------------------------------------

function FieldQueue:getEnteredVehicle()
    if g_localPlayer == nil then return nil end
    return g_localPlayer:getCurrentVehicle()
end

function FieldQueue:getOrCreateQueue(vehicle)
    if not self.queues[vehicle] then
        self.queues[vehicle] = {
            jobs = {},
            currentJobIndex = 1,
            isRunning = false,
            state = FieldQueue.STATE.IDLE
        }
    end
    return self.queues[vehicle]
end

-- The waypoint Courseplay would continue the field at if it stopped now -- its own answer
-- (AIDriveStrategyFieldWorkCourse:getBestWaypointToContinueFieldWork: a few metres before where it
-- is), or nil when it is not working a field course (driving to the start, or not running).
function FieldQueue.cpContinueWaypoint(vehicle)
    if vehicle == nil or vehicle.getCpDriveStrategy == nil then return nil end
    local okS, strategy = pcall(function() return vehicle:getCpDriveStrategy() end)
    if not okS or strategy == nil or strategy.getBestWaypointToContinueFieldWork == nil then return nil end
    local okIx, ix = pcall(function() return strategy:getBestWaypointToContinueFieldWork() end)
    if okIx and type(ix) == "number" then return ix end
    return nil
end

-- Continue Courseplay where it stopped, after AutoDrive took the vehicle away and brought it back:
-- fetching lime or fertiliser, refuelling, a repair. Server only.
--
-- "Continue" is Courseplay's start-at-the-last-waypoint job. It starts at the waypoint Courseplay
-- remembered when it stopped; with nothing remembered it silently starts at the FIRST waypoint,
-- the whole field again. That memory is Courseplay's and is trusted, not overridden: on a
-- dedicated server it held across every lime trip (log of 2026-11-23, five of five -- each time Courseplay's
-- remaining time was shorter after the trip than before). A suspected "starts from the beginning
-- after fetching lime" turned out to be the empty server running at 5 loops per second (see
-- installServerRateGuard). The line printed here says where it will start, so a log shows at once
-- if the memory ever does get lost.
function FieldQueue:resumeCpAfterTrip(vehicle, queue)
    local at = nil
    if vehicle.getCpLastRememberedWaypointIx ~= nil then
        local ok, ix = pcall(function() return vehicle:getCpLastRememberedWaypointIx() end)
        if ok and type(ix) == "number" then at = ix end
    end
    print(string.format("[FieldQueue] %s: Courseplay %s (job %d/%d)", vehicle:getFullName() or "vehicle",
        at ~= nil and string.format("continues the field at waypoint %d", at) or "starts the field at its first waypoint",
        queue.currentJobIndex or 0, #queue.jobs))
    return self:startCpOnServer(vehicle, true)
end

-- Every AI job stop on the server, whoever asked for it: prepended to AISystem.stopJob.
--
-- WHY there and not on the vehicle: a player on a CLIENT who stops Courseplay calls
-- stopCurrentAIJob on the client, which sends AIJobStopEvent, and the server runs
-- aiSystem:stopJob(job, message) straight from the event -- the server-side vehicle's
-- stopCurrentAIJob is never called. Hooked there (as it was), such a stop went unnoticed, CP was
-- simply gone, and the queue reported "Courseplay stopped - queue aborted" and could not be
-- continued. Seen on a dedicated server 2026-10-25: three stops by hand, three "errors".
--
-- Logs why the job ended (the game only shows it as a notification to whoever is connected), and
-- treats a stop by a player as a stop of the queue: before the job ends, so CP's onCpFinished
-- finds the queue stopped instead of advancing it to the next field.
function FieldQueue.onAiJobStop(aiSystem, job, aiMessage)
    if job == nil or g_currentMission == nil or not g_currentMission:getIsServer() then return end
    for vehicle, queue in pairs(FieldQueue.queues) do
        if queue ~= nil and queue.isRunning and vehicle.getJob ~= nil and vehicle:getJob() == job then
            local ok, cls = pcall(function() return ClassUtil.getClassNameByObject(aiMessage) end)
            if not ok or cls == nil then cls = aiMessage ~= nil and tostring(aiMessage.name) or "no message" end
            local okText, text = pcall(function() return aiMessage:getMessage(job) end)
            -- Where the work stood, for the log only. Asked of the live strategy now: this runs
            -- before the job is torn down.
            local leftAt = FieldQueue.cpContinueWaypoint(vehicle)
            print(string.format("[FieldQueue] %s: AI job ends (%s%s), queue state %s, job %d/%d%s",
                vehicle:getFullName() or "vehicle", tostring(cls),
                (okText and text ~= nil and text ~= "") and (": " .. text) or "",
                tostring(queue.state), queue.currentJobIndex or 0, #queue.jobs,
                leftAt ~= nil and string.format(", at waypoint %d", leftAt) or ""))
            if aiMessage ~= nil and aiMessage.isa ~= nil and AIMessageSuccessStoppedByUser ~= nil
                    and aiMessage:isa(AIMessageSuccessStoppedByUser) then
                FieldQueue:stopQueue(vehicle, true)
            end
            return
        end
    end
end

function FieldQueue:handleError(vehicle, message)
    local queue = self:getOrCreateQueue(vehicle)
    queue.isRunning = false
    queue.state = FieldQueue.STATE.ERROR
    queue.lastError = message   -- shown on the map page and the fleet page; nobody may have been there to see the notification
    local vehicleName = vehicle:getFullName() or "vehicle"
    g_currentMission:addIngameNotification(
        FSBaseMission.INGAME_NOTIFICATION_CRITICAL,
        string.format("[FieldQueue] %s: %s", vehicleName, message)
    )
    print(string.format("[FieldQueue] ERROR - %s: %s", vehicleName, message))
    if FieldQueue.isHarvester(vehicle) and g_currentMission:getIsServer() then self:ulPauseCrew(vehicle) end
    self:broadcastQueueState(vehicle)
end

-- THE one place a job table is built. Both the old menu (addJob, one job at a time) and the map
-- menu (startQueueFromJobs, a whole queue at once) go through here.
--
-- They used to build the table separately, and the copy in startQueueFromJobs quietly omitted
-- reverseOnField -- so every queue built on the map page ran as though the tractor faced forwards,
-- with nothing to show for it. Two constructions of the same thing is how that happens, so there
-- is now one.
--
-- Two jobs of it:
--   * READ what the vehicle can tell us. Reverse driving is a property of the tractor right now,
--     not a choice to be passed in, so it cannot be passed in wrongly.
--   * NORMALIZE. A nil name reaching FQQueueUpdateEvent aborts streamWriteString mid-serialization
--     in multiplayer, so every string field leaves here as a string.
function FieldQueue:buildJob(vehicle, spec)
    spec = spec or {}

    -- Read from the vehicle when building a NEW job, so it cannot be passed in wrongly. An
    -- explicit value wins, which is what restoring a saved job needs: it keeps the value it was
    -- saved with rather than whatever the tractor happens to be doing now. Written out rather
    -- than folded into the table, because an and/or chain doing this was unreadable and this is
    -- the field whose omission caused the regression in the first place.
    local reverseOnField
    if spec.reverseOnField ~= nil then
        reverseOnField = spec.reverseOnField == true
    else
        reverseOnField = vehicle ~= nil
            and vehicle.spec_reverseDriving ~= nil
            and vehicle.spec_reverseDriving.isReverseDriving == true
    end

    return {
        adTargetName   = spec.adTargetName or "",
        cpCourseName   = spec.cpCourseName or "",
        adReturnName   = spec.adReturnName or "",
        adMode         = spec.adMode or 1,
        adSecondName   = spec.adSecondName or "",
        fillTypeName   = spec.fillTypeName or "",
        adWaitName     = spec.adWaitName or "",   -- combine-unloader: crew wait spot (optional)
        -- The crop a sowing machine is set to before this field ("" = leave it as it is). A fruit
        -- type NAME, not an index: indices differ between maps and mod sets, names do not.
        seedFruit      = spec.seedFruit or "",
        -- On a field with a contract: work on past 100 % to the end of the field (see "Contracts").
        missionFull    = spec.missionFull == true,
        reverseOnField = reverseOnField,
        -- Which field this came from, when it was built from the map. Nothing in the runner reads
        -- it; it is here so a queue can later be re-resolved from fields rather than marker names.
        fieldKey       = spec.fieldKey,
        -- Likewise the width the course exists at; nil when the job was not built from the map.
        courseWidth    = (type(spec.courseWidth) == "number" and spec.courseWidth > 0)
                         and spec.courseWidth or nil,
    }
end

--------------------------------------------------------
-- Crop per field (sowing machines)
--------------------------------------------------------
-- A queue sows several fields; each may need another crop. The crop is a property of the sowing
-- machine (SowingMachine: spec.seeds, the crops it can sow; spec.currentSeed, the selected one),
-- so a job carries the crop it wants and the runner selects it when the job is dispatched.

-- Every sowing machine in the vehicle's combination (the tractor itself for a self-propelled one).
function FieldQueue.sowingMachines(vehicle)
    local out = {}
    if vehicle == nil then return out end
    local list = { vehicle }
    if vehicle.getChildVehicles ~= nil then
        local ok, children = pcall(function() return vehicle:getChildVehicles() end)
        if ok and type(children) == "table" then list = children end
    end
    for _, v in ipairs(list) do
        if v ~= nil and v.spec_sowingMachine ~= nil and type(v.spec_sowingMachine.seeds) == "table" then
            table.insert(out, v)
        end
    end
    return out
end

-- The crops the vehicle's sowing machines can sow: { name = "WHEAT", title = "Wheat" }, sorted by
-- title. Empty without a sowing machine -- which is what hides the crop row on the map page.
function FieldQueue.seedChoices(vehicle)
    local out, seen = {}, {}
    if g_fruitTypeManager == nil then return out end
    for _, machine in ipairs(FieldQueue.sowingMachines(vehicle)) do
        for _, fruitIndex in ipairs(machine.spec_sowingMachine.seeds) do
            local fruit = g_fruitTypeManager:getFruitTypeByIndex(fruitIndex)
            if fruit ~= nil and fruit.name ~= nil and not seen[fruit.name] then
                seen[fruit.name] = true
                local title = fruit.name
                local fillType = g_fruitTypeManager:getFillTypeByFruitTypeIndex(fruitIndex)
                if fillType ~= nil and fillType.title ~= nil then title = fillType.title end
                table.insert(out, { name = fruit.name, title = title })
            end
        end
    end
    table.sort(out, function(a, b) return a.title < b.title end)
    return out
end

-- The crop a machine has selected, as a fruit type name, or nil.
function FieldQueue.selectedSeed(machine)
    local spec = machine ~= nil and machine.spec_sowingMachine or nil
    if spec == nil or g_fruitTypeManager == nil then return nil end
    local fruit = g_fruitTypeManager:getFruitTypeByIndex(spec.seeds[spec.currentSeed or 1])
    return fruit ~= nil and fruit.name or nil
end

-- Server side, when a job is dispatched. setSeedFruitType without noEventSend broadcasts the change
-- (SetSeedIndexEvent), so every client shows it too.
--
-- The machine may refuse: getIsSeedChangeAllowed is false during some missions, and Realistic
-- Seeder locks the crop to the seed in the hopper as long as it holds crop-specific seed
-- ("SEEDS_WHEAT" sows wheat, whatever is selected). Then the field is sown with what is loaded;
-- the queue goes on, and the log and a notification say so.
function FieldQueue:applySeedForJob(vehicle, job)
    if job == nil or job.seedFruit == nil or job.seedFruit == "" then return end
    local machines = FieldQueue.sowingMachines(vehicle)
    if #machines == 0 then return end
    local fruit = g_fruitTypeManager ~= nil and g_fruitTypeManager:getFruitTypeByName(job.seedFruit) or nil
    local name = vehicle.getFullName ~= nil and vehicle:getFullName() or "vehicle"
    if fruit == nil then
        print(string.format("[FieldQueue] %s: crop '%s' does not exist on this map - the sowing machine keeps its crop",
            name, tostring(job.seedFruit)))
        return
    end
    for _, machine in ipairs(machines) do
        local spec = machine.spec_sowingMachine
        local offers = false
        for _, idx in ipairs(spec.seeds) do
            if idx == fruit.index then offers = true break end
        end
        local current = FieldQueue.selectedSeed(machine)
        local machineName = machine.getName ~= nil and machine:getName() or "sowing machine"
        if current == fruit.name then
            print(string.format("[FieldQueue] %s: %s already sows %s", name, machineName, fruit.name))
        elseif not offers then
            print(string.format("[FieldQueue] %s: %s cannot sow %s - it keeps %s", name, machineName,
                fruit.name, tostring(current)))
        else
            local allowed = true
            if machine.getIsSeedChangeAllowed ~= nil then
                local ok, a = pcall(function() return machine:getIsSeedChangeAllowed() end)
                allowed = not ok or a ~= false
            end
            if allowed then
                machine:setSeedFruitType(fruit.index)
                print(string.format("[FieldQueue] %s: %s set to %s (was %s)", name, machineName,
                    fruit.name, tostring(current)))
            else
                local msg = string.format(g_i18n:getText("fq_notifSeedLocked"), machineName,
                    tostring(current), fruit.name)
                print(string.format("[FieldQueue] %s: %s", name, msg))
                -- Shown here (single player, listen host) and sent to every client: on a
                -- dedicated server a notification raised here would reach nobody.
                if g_currentMission ~= nil and g_currentMission.addIngameNotification ~= nil then
                    g_currentMission:addIngameNotification(FSBaseMission.INGAME_NOTIFICATION_INFO,
                        string.format("[FieldQueue] %s: %s", name, msg))
                end
                if g_server ~= nil and FQNotifyEvent ~= nil then
                    g_server:broadcastEvent(FQNotifyEvent.new(string.format("%s: %s", name, msg)))
                end
            end
        end
    end
end

--------------------------------------------------------
-- Contracts (FS25 field missions)
--------------------------------------------------------
-- A player asked (2026-12-06) that a queue stop working a contract field once the contract is at
-- 100 %, instead of Courseplay doing the rest of the field for nothing.
--
-- How the game does it (dataS/scripts/missions, the SDK's gameSource.zip): the server works the
-- completion out every 2.5 s (AbstractMission:updateTick) and keeps it in mission.completion; at
-- 0.995 -- "displayed as 100 %" -- it finishes the mission itself (status FINISHED). A field
-- mission's completion is fieldPercentageDone / AbstractMission.SUCCESS_FACTOR (0.95): 95 % of the
-- field is 100 % of the contract. A harvest contract also counts what was delivered, so its overall
-- completion cannot reach 100 % on the field: there the field part is what counts.
--
-- Only the values the game keeps are read. getCompletion()/getFieldCompletion() are never called:
-- each call advances the game's partition-by-partition count. BetterContracts replaces
-- getCompletion with its own factor; a contract it finishes earlier shows up as FINISHED, so the
-- rule below works with and without it.
--
-- Stopping is Courseplay's own "work finished" (AIMessageSuccessFinishedJob -> onCpFinished), so
-- everything after it runs as after a field Courseplay finished itself: the forage wagon's last
-- unload, AutoDrive's hand-back, the next field.
--
-- Only a contract that reaches 100 % WHILE the job works the field stops it. One that was done
-- when the job began is somebody else's work -- the contract was for cultivating, the job sows --
-- and is left alone. A job set to "whole field" (job.missionFull) never stops.
FieldQueue.MISSION_CHECK_MS = 2500
FieldQueue.MISSION_DONE     = 0.995

-- The contract of a farm on a map field, running or just finished, or nil.
function FieldQueue.missionOnField(fieldKey, farmId)
    if g_missionManager == nil or fieldKey == nil or farmId == nil then return nil end
    local id = tonumber(tostring(fieldKey):match("^game:(%d+)$"))
    if id == nil then return nil end
    local ok, list = pcall(function() return g_missionManager:getMissionsByFarmId(farmId) end)
    if not ok or type(list) ~= "table" then return nil end
    for _, m in ipairs(list) do
        if m ~= nil and m.farmId == farmId then
            local active = (m.getIsRunning ~= nil and m:getIsRunning())
                or (m.getIsFinished ~= nil and m:getIsFinished())
            local okId, fid = pcall(function()
                local f = m.field
                if f == nil and m.getField ~= nil then f = m:getField() end
                return f ~= nil and f:getId() or nil
            end)
            if active and okId and fid == id then return m end
        end
    end
    return nil
end

-- Pure: is the contract's field work at 100 % as the game counts it?
function FieldQueue.missionFieldDone(m, successFactor)
    if m == nil then return false end
    if m.getIsFinished ~= nil and m:getIsFinished() then return true end
    local factor = tonumber(successFactor) or 0.95
    local done = tonumber(m.fieldPercentageDone)
    if done ~= nil and factor > 0 and done / factor >= FieldQueue.MISSION_DONE then return true end
    local c = tonumber(m.completion)
    return c ~= nil and c >= FieldQueue.MISSION_DONE
end

-- Server, every frame of a running queue (FieldQueueSpec:onUpdate): while Courseplay works a
-- contract field, end the job once the contract reaches 100 %.
function FieldQueue:missionUpdate(vehicle, queue, dt)
    if queue == nil or not queue.isRunning then return end
    local S = FieldQueue.STATE
    if queue.state ~= S.CP_WORKING and queue.state ~= S.FIELD_CYCLE and queue.state ~= S.FERTILIZE_CYCLE then
        return
    end
    queue.missionCheckMs = (queue.missionCheckMs or 0) + dt
    if queue.missionCheckMs < FieldQueue.MISSION_CHECK_MS then return end
    queue.missionCheckMs = 0

    local ix = queue.currentJobIndex or 1
    local job = queue.jobs ~= nil and queue.jobs[ix] or nil
    if job == nil or job.missionFull == true then return end
    local fieldKey = job.fieldKey or FieldQueue.jobFieldInfo(job)
    local farm = vehicle.getOwnerFarmId ~= nil and vehicle:getOwnerFarmId() or nil
    local m = FieldQueue.missionOnField(fieldKey, farm)
    if m == nil then return end
    local factor = (AbstractMission ~= nil and tonumber(AbstractMission.SUCCESS_FACTOR)) or 0.95
    local done = FieldQueue.missionFieldDone(m, factor)

    -- What this job found when it first looked: a contract done before it began is not its work.
    local w = queue.missionWatch
    if w == nil or w.jobIndex ~= ix or w.mission ~= m then
        w = { jobIndex = ix, mission = m, doneAtStart = done }
        queue.missionWatch = w
        FieldQueue.vlog(string.format("[FieldQueue] %s: contract on %s, %s", vehicle:getFullName() or "vehicle",
            tostring(fieldKey), done and "already done - left alone" or "stops at 100 %"))
    end
    if w.doneAtStart or w.stopped or not done then return end
    if vehicle.getIsCpActive == nil or not vehicle:getIsCpActive() then return end   -- AutoDrive's turn

    w.stopped = true
    local f = FieldQueueFields ~= nil and FieldQueueFields:getField(fieldKey, vehicle) or nil
    local text = string.format(
        (g_i18n ~= nil and g_i18n:hasText("fq_notifMissionDone")) and g_i18n:getText("fq_notifMissionDone")
            or "contract on field %s done - on to the next one",
        f ~= nil and tostring(f.name) or tostring(fieldKey))
    local name = vehicle:getFullName() or "vehicle"
    print(string.format("[FieldQueue] %s: %s", name, text))
    if g_currentMission ~= nil and g_currentMission.addIngameNotification ~= nil then
        g_currentMission:addIngameNotification(FSBaseMission.INGAME_NOTIFICATION_INFO,
            string.format("[FieldQueue] %s: %s", name, text))
    end
    if g_server ~= nil and FQNotifyEvent ~= nil then
        g_server:broadcastEvent(FQNotifyEvent.new(string.format("%s: %s", name, text)))
    end
    pcall(function() vehicle:stopCurrentAIJob(AIMessageSuccessFinishedJob.new()) end)
end

-- Which field a job belongs to, and at what course width.
--
-- Jobs built on the map page carry both. Jobs restored from a savegame written before those were
-- persisted carry only the course name -- and a library course name IS the field key and the
-- width ("game:123@5.0"), so it is recovered from there. A hand-named Courseplay course ("Feld 12
-- Grubber") yields nothing, which is right: the map page cannot show a field it cannot identify.
function FieldQueue.jobFieldInfo(job)
    if job == nil then return nil, nil end
    local width = job.courseWidth
    if type(width) ~= "number" or width <= 0 then width = nil end
    local name = tostring(job.cpCourseName or "")
    if job.fieldKey ~= nil and job.fieldKey ~= "" then
        if width == nil then width = tonumber(name:match("@([%d%.]+)$")) end
        return job.fieldKey, width
    end
    local key, w = name:match("^(.+)@([%d%.]+)$")
    if key == nil then return nil, width end
    return key, width or tonumber(w)
end

-- The map page's draft form of a running or restored queue, so the page shows the queue the
-- vehicle actually has instead of an empty list beside a "Continue (2/3)" button.
--
-- The runner stores unset names as "" (MP serialisation cannot carry nil) while the page treats
-- nil as unset, so they are translated back. Jobs whose field cannot be identified are dropped:
-- nothing on the map page could act on them.
function FieldQueue.draftFromJobs(jobs)
    local out = {}
    local function opt(s)
        if s == nil or s == "" then return nil end
        return s
    end
    for _, job in ipairs(jobs or {}) do
        local key, width = FieldQueue.jobFieldInfo(job)
        -- A job driving one of Courseplay's own courses names it "cp:<path>"
        -- (FieldQueueCourses.CP_PREFIX); the page keeps the path.
        local name = job.cpCourseName
        local cpCourse = (type(name) == "string" and name:sub(1, 3) == "cp:" and #name > 3)
            and name:sub(4) or nil
        if key ~= nil then
            table.insert(out, {
                cpCourse     = cpCourse,
                fieldKey     = key,
                adMode       = job.adMode or 1,
                adTargetName = opt(job.adTargetName),
                adSecondName = opt(job.adSecondName),
                fillTypeName = opt(job.fillTypeName),
                adReturnName = opt(job.adReturnName),
                adWaitName   = opt(job.adWaitName),
                seedFruit    = opt(job.seedFruit),
                missionFull  = job.missionFull == true or nil,
                courseWidth  = width,
            })
        end
    end
    return out
end

function FieldQueue:addJob(vehicle, adTargetName, cpCourseName, adReturnName, adMode, adSecondName, fillTypeName, adWaitName)
    if not g_currentMission:getIsServer() then
        g_client:getServerConnection():sendEvent(FQAddJobEvent.new(vehicle, adTargetName, cpCourseName, adReturnName, adMode, adSecondName, fillTypeName, adWaitName))
        return
    end
    local queue = self:getOrCreateQueue(vehicle)
    -- A combine-unloader serves ONE harvester across all its fields, so its queue is a single job.
    -- Adding an unloader job replaces whatever was there, keeping the queue to exactly one entry.
    if (adMode or 1) == 5 then
        queue.jobs = {}
    end
    local job = self:buildJob(vehicle, {
        adTargetName = adTargetName,
        cpCourseName = cpCourseName,
        adReturnName = adReturnName,
        adMode       = adMode,
        adSecondName = adSecondName,
        fillTypeName = fillTypeName,
        adWaitName   = adWaitName,
    })
    table.insert(queue.jobs, job)
    local reverseOnField = job.reverseOnField
    -- Editing the recipe invalidates any restored progress -> next Start runs fresh, not a resume.
    queue.resumable = false
    FieldQueue.vlog(string.format("[FieldQueue] Job added: AD=%s, mode=%d, CP=%s, return=%s, fillType=%s, reverse=%s",
        adTargetName or "-", adMode or 1, cpCourseName or "-", adReturnName or "-", (fillTypeName ~= nil and fillTypeName ~= "") and fillTypeName or "-", tostring(reverseOnField)))
    self:broadcastQueueState(vehicle)
end

function FieldQueue:deleteJob(vehicle, index)
    if not g_currentMission:getIsServer() then
        g_client:getServerConnection():sendEvent(FQDeleteJobEvent.new(vehicle, index))
        return
    end
    local queue = self.queues[vehicle]
    if queue == nil or index < 1 or index > #queue.jobs or queue.isRunning then return end
    local job = table.remove(queue.jobs, index)
    if queue.currentJobIndex > #queue.jobs then
        queue.currentJobIndex = math.max(1, #queue.jobs)
    end
    -- Deleting shifts indices, so saved progress no longer lines up → next Start runs fresh.
    queue.resumable = false
    FieldQueue.vlog(string.format("[FieldQueue] Job %d deleted: %s -> %s", index, job.adTargetName, job.cpCourseName))
    self:broadcastQueueState(vehicle)
end

-- Swap the job at `index` with its neighbour. direction = -1 (up) or +1 (down).
function FieldQueue:moveJob(vehicle, index, direction)
    local queue = self.queues[vehicle]
    if queue == nil or queue.isRunning then return end
    local target = index + direction
    if index < 1 or index > #queue.jobs or target < 1 or target > #queue.jobs then return end
    -- Swap locally first so the menu reflects the move immediately. On a client the server's broadcast
    -- then confirms the same order; without this local swap the client showed the old order until the
    -- round-trip, which is what made the selection appear to jump to the top/bottom in MP.
    queue.jobs[index], queue.jobs[target] = queue.jobs[target], queue.jobs[index]
    -- Reordering breaks the saved progress alignment → next Start runs fresh.
    queue.resumable = false
    if not g_currentMission:getIsServer() then
        g_client:getServerConnection():sendEvent(FQMoveJobEvent.new(vehicle, index, direction))
        return
    end
    FieldQueue.vlog(string.format("[FieldQueue] Job %d <-> %d swapped", index, target))
    self:broadcastQueueState(vehicle)
end

-- Replace a vehicle's queue with a ready-made job list and start it. Used by the map menu, which
-- builds its jobs in one go from selected fields rather than one addJob call at a time.
--
-- Server-side only by design: it is called after course generation, and the generated courses are
-- already on the vehicle via setFieldWorkCourse (which syncs itself). A client reaching this would
-- have to ship whole courses through an event, so it asks the server to run the existing per-job
-- path instead.
function FieldQueue:startQueueFromJobs(vehicle, jobs, keepProgress)
    if vehicle == nil or jobs == nil or #jobs == 0 then return false end

    -- On a client the courses exist only HERE: Courseplay's generator ran on this machine, so the
    -- server would look each one up by name, miss, and drive the field with no course. Ship them
    -- first, then ask the server to build the queue. Events are ordered per connection, so every
    -- course has arrived before the start request is handled.
    if not g_currentMission:getIsServer() then
        local conn = g_client:getServerConnection()
        local sent = 0
        for _, j in ipairs(jobs) do
            local course = j.cpCourseName ~= nil and self.courses[j.cpCourseName] or nil
            -- A body fetched from the server to look at is the server's already.
            local entry = j.cpCourseName ~= nil and FieldQueueCourses.library[j.cpCourseName] or nil
            if course ~= nil and j.fieldKey ~= nil and not (entry ~= nil and entry.fromServer) then
                conn:sendEvent(FQCourseSyncEvent.new(vehicle, j.fieldKey, j.courseWidth or 0,
                    course, vehicle.getName ~= nil and vehicle:getName() or "?", nil,
                    entry ~= nil and entry.boundary or nil))
                sent = sent + 1
            end
        end
        FieldQueue.vlog(string.format("[FieldQueue] Sent %d course(s) to the server, requesting start",
            sent))
        conn:sendEvent(FQStartFromJobsEvent.new(vehicle, jobs, keepProgress))
        return true
    end

    -- The courses a rake drives are where the swaths lie: mark them, so a pickup (chopper, forage
    -- wagon, baler) is given them by default (FieldQueueCourses:defaultFor). Marked here as well
    -- as when a course is made, so courses filed before the mark existed learn it the first time
    -- the swather works them.
    if FieldQueueCourses ~= nil and FieldQueueCourses.hasWindrower(vehicle) then
        local marked = false
        for _, j in ipairs(jobs) do
            local e = j.cpCourseName ~= nil and FieldQueueCourses.library[j.cpCourseName] or nil
            if e ~= nil and not e.windrower then
                e.windrower = true
                marked = true
            end
        end
        if marked then FieldQueueCourses:changed(nil) end
    end

    local queue = self:getOrCreateQueue(vehicle)
    if queue.isRunning then
        self:handleError(vehicle, g_i18n:getText("fq_errAlreadyRunning"))
        return false
    end

    local newJobs = {}
    for _, j in ipairs(jobs) do
        table.insert(newJobs, self:buildJob(vehicle, j))
    end

    -- "Continue with changes": a paused queue whose list was edited in the menu keeps its place
    -- when every job up to and including the current one is unchanged -- adding a field at the
    -- end, or reordering the ones still to come, must not send the tractor back to job 1. Any
    -- change at or before the current job means the place no longer exists, so it starts over.
    local kept = false
    if keepProgress and queue.resumable and #queue.jobs > 0 then
        local same = FieldQueue.unchangedPrefix(queue.jobs, newJobs)
        kept = (queue.currentJobIndex or 1) <= same
    end
    queue.jobs = newJobs
    queue.lastError = nil
    if kept then
        print(string.format("[FieldQueue] Queue changed for %s, continuing at job %d/%d",
            vehicle:getFullName() or "vehicle", queue.currentJobIndex, #queue.jobs))
    else
        queue.currentJobIndex = 1
        queue.resumable = false
        queue.state = FieldQueue.STATE.IDLE
    end

    self:broadcastQueueState(vehicle)
    self:startQueue(vehicle)

    -- Printed unconditionally. Everything startQueue does after its guards is verbose-gated, so a
    -- queue that quietly fails to start looks identical to one that started fine. These three
    -- values say which it was without needing fqVerbose on beforehand -- and the failure only
    -- shows up once, when someone presses Start.
    print(string.format("[FieldQueue] After start: running=%s state=%s job=%d/%d",
        tostring(queue.isRunning), tostring(queue.state),
        queue.currentJobIndex or 0, #queue.jobs))
    return true
end

function FieldQueue:startQueue(vehicle, fromJob)
    if not g_currentMission:getIsServer() then
        g_client:getServerConnection():sendEvent(FQStartQueueEvent.new(vehicle, fromJob))
        return
    end
    -- Refresh AD markers from AutoDrive's live graph first. On a dedicated server our cache is otherwise
    -- the (possibly stale) config file -- no menu runs there to refresh it -- so a marker created
    -- in-session (e.g. an unloader wait spot) is missing, which would break combine-unloader pre-staging
    -- (the wait point wouldn't resolve). getAdEnv works server-side.
    self:refreshAdMarkers(vehicle)
    local queue = self:getOrCreateQueue(vehicle)
    if #queue.jobs == 0 then
        self:handleError(vehicle, g_i18n:getText("fq_errNoJobs"))
        return
    end
    if queue.isRunning then
        self:handleError(vehicle, g_i18n:getText("fq_errAlreadyRunning"))
        return
    end
    -- The whole queue relies on AutoDrive for the driving legs; without it (AD not installed, or this
    -- vehicle has no AD spec) processNextJob would nil-deref vehicle.ad. Fail cleanly instead.
    if vehicle.ad == nil or vehicle.ad.stateModule == nil then
        self:handleError(vehicle, g_i18n:getText("fq_errNoAutoDrive"))
        return
    end
    queue.lastError = nil
    -- Continue from a CHOSEN job -- the row highlighted in the menu -- rather than the one the
    -- queue stopped at. That job is dispatched from its start, so finished work is never redone,
    -- and a job can be skipped on purpose.
    if fromJob ~= nil and fromJob >= 1 and fromJob <= #queue.jobs then
        queue.currentJobIndex = fromJob
        queue.state = FieldQueue.STATE.IDLE
        queue.resumable = true
    end
    -- Smart Start: if a saved/restored queue was running (resumable), continue from where
    -- it left off; otherwise start fresh from the first job.
    if queue.resumable and queue.currentJobIndex >= 1 and queue.currentJobIndex <= #queue.jobs then
        queue.resumable = false
        queue.isRunning = true
        print(string.format("[FieldQueue] Queue resumed for %s at job %d/%d (%s)",
            vehicle:getFullName() or "vehicle", queue.currentJobIndex, #queue.jobs, tostring(queue.state)))
        self:resumeJob(vehicle)
    else
        queue.resumable = false
        queue.currentJobIndex = 1
        queue.isRunning = true
        queue.state = FieldQueue.STATE.IDLE
        FieldQueue.vlog(string.format("[FieldQueue] Queue started for %s with %d jobs", vehicle:getFullName() or "vehicle", #queue.jobs))
        self:processNextJob(vehicle)
    end
    -- A harvester takes its crew along.
    if queue.isRunning and FieldQueue.isHarvester(vehicle) then self:crewStart(vehicle) end
end

-- aiStopping: the AI job is being stopped already (FieldQueue.onAiJobStop), so do not stop it again.
function FieldQueue:stopQueue(vehicle, aiStopping)
    if not g_currentMission:getIsServer() then
        g_client:getServerConnection():sendEvent(FQStopQueueEvent.new(vehicle))
        return
    end
    local queue = self:getOrCreateQueue(vehicle)
    -- Clear our own flags FIRST. Every listener in FieldQueueSpec bails on `not queue.isRunning`,
    -- so stopping AutoDrive and Courseplay below cannot bounce back in as a spurious error or as
    -- an advance to the next job.
    -- A deliberate stop leaves the queue RESUMABLE at the job it reached, so the next Start
    -- continues rather than beginning again. This is the same flag a savegame reload sets, so it
    -- goes through the existing resume path with nothing new to go wrong. Only a queue that was
    -- actually running is worth resuming; an idle one has nowhere to continue from.
    if queue.isRunning and #queue.jobs > 0 then
        queue.resumable = true
    end
    queue.isRunning = false
    queue.state = FieldQueue.STATE.IDLE

    -- ...then actually stop the vehicle. Previously this function only cleared the bookkeeping and
    -- left AD and CP running, on the assumption that the player would stop them by hand and the
    -- queue would notice. That is the wrong way round now the map menu can start a queue on a
    -- vehicle nobody is sitting in: fqStop appeared to do nothing while the tractor drove on.
    if vehicle.ad ~= nil and vehicle.ad.stateModule ~= nil
            and vehicle.stopAutoDrive ~= nil and vehicle.ad.stateModule:isActive() then
        local ok, err = pcall(function() vehicle:stopAutoDrive() end)
        if not ok then
            FieldQueue.vlog("[FieldQueue] stopAutoDrive failed: " .. tostring(err))
        end
    end

    -- Courseplay runs as a base-game AI job, so it stops the same way CP's own hud button stops it.
    if not aiStopping and vehicle.getIsAIActive ~= nil and vehicle:getIsAIActive() then
        local ok, err = pcall(function()
            vehicle:stopCurrentAIJob(AIMessageSuccessStoppedByUser.new())
        end)
        if not ok then
            FieldQueue.vlog("[FieldQueue] stopCurrentAIJob failed: " .. tostring(err))
        end
    end

    print(string.format("[FieldQueue] Queue stopped for %s (AutoDrive and Courseplay stopped too)",
        vehicle:getFullName() or "vehicle"))
    if FieldQueue.isHarvester(vehicle) then self:ulPauseCrew(vehicle) end
    self:broadcastQueueState(vehicle)
end

-- Adopt a CP fieldwork session the player started manually: mark the queue running at the
-- chosen job in CP_WORKING, so when CP finishes the queue continues (return leg + next jobs).
-- Requires CP to already be active on the vehicle, otherwise we'd hang waiting for it.
function FieldQueue:continueFromJob(vehicle, jobIndex)
    if not g_currentMission:getIsServer() then
        g_client:getServerConnection():sendEvent(FQContinueQueueEvent.new(vehicle, jobIndex))
        return
    end
    local queue = self:getOrCreateQueue(vehicle)
    if #queue.jobs == 0 then self:handleError(vehicle, g_i18n:getText("fq_errNoJobs")); return end
    if queue.isRunning then self:handleError(vehicle, g_i18n:getText("fq_errAlreadyRunning")); return end
    if vehicle.ad == nil or vehicle.ad.stateModule == nil then
        self:handleError(vehicle, g_i18n:getText("fq_errNoAutoDrive")); return
    end
    if jobIndex == nil or jobIndex < 1 or jobIndex > #queue.jobs then
        self:handleError(vehicle, g_i18n:getText("fq_errInvalidResume"))
        return
    end
    if vehicle.getIsCpFieldWorkActive == nil or not vehicle:getIsCpFieldWorkActive() then
        g_currentMission:addIngameNotification(FSBaseMission.INGAME_NOTIFICATION_CRITICAL,
            "[FieldQueue] " .. g_i18n:getText("fq_notifContinueNoCp"))
        print("[FieldQueue] Continue aborted: Courseplay is not running")
        return
    end
    queue.currentJobIndex     = jobIndex
    queue.isRunning           = true
    queue.resumable           = false
    queue.state               = FieldQueue.STATE.CP_WORKING
    queue.cpWasActive         = true   -- CP is already running, no need to wait for it
    queue.cpStopTimer         = 0
    queue.cpFinishedNaturally = false
    queue.cpRestartPending    = false
    FieldQueue.vlog(string.format("[FieldQueue] Queue taking over running CP for %s from job %d/%d",
        vehicle:getFullName() or "vehicle", jobIndex, #queue.jobs))
    self:broadcastQueueState(vehicle)
    if FieldQueue.isHarvester(vehicle) then self:crewStart(vehicle) end
end

function FieldQueue:processNextJob(vehicle)
    local queue = self:getOrCreateQueue(vehicle)
    queue.cpResumePending = false   -- a fresh dispatch is never a server-restart CP resume
    if queue.currentJobIndex > #queue.jobs then
        queue.isRunning = false
        queue.state = FieldQueue.STATE.FINISHED
        g_currentMission:addIngameNotification(
            FSBaseMission.INGAME_NOTIFICATION_OK,
            string.format("[FieldQueue] %s: %s", vehicle:getFullName() or "vehicle", g_i18n:getText("fq_notifAllJobsDone"))
        )
        self:broadcastQueueState(vehicle)
        return
    end

    local job = queue.jobs[queue.currentJobIndex]
    -- Combine-unloader disabled: skip any mode-5 jobs left in a saved queue instead of running the
    -- (traffic-causing) hold behaviour, so the rest of the queue still runs.
    if (job.adMode or 1) == 5 and not FieldQueue.ENABLE_UNLOADER then
        FieldQueue.vlog(string.format("[FieldQueue] Combine Unloader disabled -- skipping job %d/%d (%s)",
            queue.currentJobIndex, #queue.jobs, job.adTargetName))
        queue.currentJobIndex = queue.currentJobIndex + 1
        self:processNextJob(vehicle)
        return
    end
    -- Printed, not vlogged, like the two "CP done" lines below: on a dedicated server the log is all
    -- there is, and which field a vehicle was sent to, and when, is the first thing asked of it.
    print(string.format("[FieldQueue] %s: job %d/%d - to '%s', course '%s'", vehicle:getFullName() or "vehicle",
        queue.currentJobIndex, #queue.jobs, tostring(job.adTargetName), tostring(job.cpCourseName)))

    if self.adMarkers[job.adTargetName] == nil then
        self:handleError(vehicle, string.format(g_i18n:getText("fq_errAdDestNotFound"), job.adTargetName))
        return
    end

    setReverseDriving(vehicle, false)
    -- The crop for this field, set now so the seeder is right before it leaves and before any
    -- refill: Realistic Seeder decides which seed to accept by the crop selected.
    self:applySeedForJob(vehicle, job)

    local hasSecondMarker = job.adSecondName ~= nil and job.adSecondName ~= ""
                            and self.adMarkers[job.adSecondName] ~= nil

    -- Fertilize jobs (adMode 4) need a resolvable fill type; if it can't be resolved
    -- we fall through to a plain drive-to so a misconfigured job can't dead-end.
    local fillTypeIndex = nil
    if (job.adMode or 1) == 4 and hasSecondMarker
            and job.fillTypeName ~= nil and job.fillTypeName ~= "" then
        fillTypeIndex = g_fillTypeManager:getFillTypeIndexByName(job.fillTypeName)
        if fillTypeIndex == nil then
            FieldQueue.vlog(string.format("[FieldQueue] Fill type '%s' unknown - driving to field only (mode 1)",
                tostring(job.fillTypeName)))
        end
    end

    if (job.adMode or 1) == 2 and hasSecondMarker then
        -- FIELD_CYCLE: AD handles fill/unload/resume loop via MODE_PICKUPANDDELIVER
        queue.state                = FieldQueue.STATE.FIELD_CYCLE
        queue.adWasActive          = false
        queue.adWaitTime           = 0
        queue.adFinishedNaturally  = false
        queue.finalUnloadTriggered = false

        if vehicle.ad.stateModule.setStartHelper ~= nil then
            vehicle.ad.stateModule:setStartHelper(true)
        end
        loadCpCourseForCycleMode(vehicle, job.cpCourseName)
        vehicle.ad.stateModule:setMode(2)  -- MODE_PICKUPANDDELIVER
        vehicle.ad.stateModule:setFirstMarkerByName(job.adTargetName)
        if vehicle.ad.stateModule.setSecondMarkerByName ~= nil then
            vehicle.ad.stateModule:setSecondMarkerByName(job.adSecondName)
        end
        vehicle.ad.stateModule:getCurrentMode():start()
        FieldQueue.wakeVehicle(vehicle)
    elseif (job.adMode or 1) == 5 and hasSecondMarker then
        -- Combine unloader: find its harvester and go once it may (see the combine-unloader block).
        self:ulStart(vehicle, queue, job)
    elseif (job.adMode or 1) == 3 and hasSecondMarker then
        -- Manual supplier: AD MODE_PICKUPANDDELIVER shuttles source<->field. The player advances it to
        -- the next field / ends it from the worker via a hotkey (see startSupplier / the SUPPLY events).
        self:startSupplier(vehicle, queue, job)
    elseif (job.adMode or 1) == 4 and fillTypeIndex ~= nil then
        -- FERTILIZE_CYCLE: AD MODE_LOAD loads the fill type at the fillup marker, drives
        -- to the field, then hands off to Courseplay (startHelper + HELPER_CP). When the
        -- spreader runs empty, CP hands back to AD for a refill round-trip and AD restarts
        -- CP — all native CP↔AD. FieldQueue only waits for onCpFinished, then advances.
        queue.state               = FieldQueue.STATE.FERTILIZE_CYCLE
        queue.adWasActive         = false
        queue.adWaitTime          = 0
        queue.adFinishedNaturally = false
        queue.fertilizeStallTimer = 0   -- stall watchdog (see FieldQueueSpec:onUpdate)

        if vehicle.ad.stateModule.setStartHelper ~= nil then
            vehicle.ad.stateModule:setStartHelper(true)  -- enable CP handoff (needed for refills)
        end
        loadCpCourseForCycleMode(vehicle, job.cpCourseName)
        vehicle.ad.stateModule:setMode(4)  -- MODE_LOAD ("Abholen")
        vehicle.ad.stateModule:setFirstMarkerByName(job.adTargetName)   -- field
        if vehicle.ad.stateModule.setSecondMarkerByName ~= nil then
            vehicle.ad.stateModule:setSecondMarkerByName(job.adSecondName)  -- fillup
        end
        vehicle.ad.stateModule:setFillType(fillTypeIndex)
        vehicle.ad.stateModule:getCurrentMode():start()
        FieldQueue.wakeVehicle(vehicle)
    else
        -- AD_DRIVING: drive to field, FieldQueue starts CP on arrival. When hopping from a
        -- previous field, leave it via AD's field-exit pathfinder (honors the player's
        -- "exitField" setting) instead of cutting to the nearest waypoint; falls back to a
        -- plain MODE_DRIVETO leg on the first job or when the exit doesn't apply.
        local prevJob = queue.currentJobIndex > 1 and queue.jobs[queue.currentJobIndex - 1] or nil
        local prevFieldName = prevJob ~= nil and prevJob.adTargetName or nil
        if not startExitAndDriveLeg(vehicle, prevFieldName, job.adTargetName, FieldQueue.STATE.AD_DRIVING, queue) then
            queue.state               = FieldQueue.STATE.AD_DRIVING
            queue.adWasActive         = false
            queue.adWaitTime          = 0
            queue.adFinishedNaturally = false

            if vehicle.ad.stateModule.setStartHelper ~= nil then
                vehicle.ad.stateModule:setStartHelper(false)
            end
            vehicle.ad.stateModule:setMode(1)  -- MODE_DRIVETO
            vehicle.ad.stateModule:setFirstMarkerByName(job.adTargetName)
            vehicle.ad.stateModule:getCurrentMode():start()
            FieldQueue.wakeVehicle(vehicle)
        end
    end
    self:broadcastQueueState(vehicle)
end

local function startAdLeg(vehicle, markerName, newState, queue)
    queue.state           = newState
    queue.adWasActive         = false
    queue.adWaitTime          = 0
    queue.adFinishedNaturally = false
    setReverseDriving(vehicle, false)
    -- A return/reposition leg must never hand back to CP on arrival, so make sure the
    -- CP handoff is off (forage/fertilize cycles may have enabled it).
    if vehicle.ad.stateModule.setStartHelper ~= nil then
        vehicle.ad.stateModule:setStartHelper(false)
    end
    vehicle.ad.stateModule:setMode(1)
    vehicle.ad.stateModule:setFirstMarkerByName(markerName)
    vehicle.ad.stateModule:getCurrentMode():start()
    FieldQueue.wakeVehicle(vehicle)
    FieldQueue:broadcastQueueState(vehicle)
end

-- Forage-wagon final unload: after CP finishes the last field there is no further
-- pickup cycle to empty the wagon, so send it to its unload marker via AD mode 3
-- (MODE_DELIVERTO / single-marker "Deliver") to dump whatever it picked up since the
-- last unload trip. State stays FIELD_CYCLE; finalUnloadTriggered gates the
-- FieldQueueSpec poll so the queue waits for this run to finish before advancing.
local function startFinalUnload(vehicle, queue, job)
    queue.adWasActive          = false
    queue.adWaitTime           = 0
    queue.adFinishedNaturally  = false
    queue.finalUnloadTriggered = true
    setReverseDriving(vehicle, false)
    if vehicle.ad.stateModule.setStartHelper ~= nil then
        vehicle.ad.stateModule:setStartHelper(false)
    end
    vehicle.ad.stateModule:setMode(3)  -- MODE_DELIVERTO: drive to one marker and unload
    vehicle.ad.stateModule:setFirstMarkerByName(job.adSecondName)
    vehicle.ad.stateModule:getCurrentMode():start()
    FieldQueue.wakeVehicle(vehicle)
    FieldQueue:broadcastQueueState(vehicle)
end

-- Send a trailer/wagon to unload at its dump marker. Mode 3 (DELIVERTO) can't host AD's
-- ExitFieldTask, so when still on a field we first run an exit-only field-exit leg (phase 1,
-- honoring the player's exitField setting), and onAdFinished kicks off the actual mode-3 dump
-- (phase 2) via the dumpAfterExit flag. Falls back to a direct dump when off-field / no exit.
local function startDumpRun(vehicle, queue, job)
    if job ~= nil and job.adSecondName ~= nil and job.adSecondName ~= ""
            and startExitAndDriveLeg(vehicle, job.adTargetName, job.adSecondName,
                                     FieldQueue.STATE.AD_DRIVING, queue, true) then
        queue.dumpAfterExit = true
    else
        queue.state = FieldQueue.STATE.FIELD_CYCLE
        startFinalUnload(vehicle, queue, job)
    end
end

-- The queue's return destination: where the vehicle goes once its LAST field is done, never in
-- between. Stored on the last job (savegame and network keep their per-job field); a queue from an
-- older version may carry it on every job or on some earlier one, so the last one set wins.
function FieldQueue.returnOf(jobs)
    if jobs == nil then return nil end
    for i = #jobs, 1, -1 do
        local r = jobs[i].adReturnName
        if r ~= nil and r ~= "" then return r end
    end
    return nil
end

-- Where to drive after the current job: the return destination after the last one, else nothing
-- (straight on to the next field).
function FieldQueue:returnAfterJob(queue)
    if queue == nil or queue.jobs == nil then return nil end
    if (queue.currentJobIndex or 1) < #queue.jobs then return nil end
    local r = FieldQueue.returnOf(queue.jobs)
    if r ~= nil and self.adMarkers ~= nil and self.adMarkers[r] ~= nil then return r end
    return nil
end

local function advanceAfterFieldCycle(vehicle, queue, job)
    local ret = FieldQueue:returnAfterJob(queue)
    if ret ~= nil then
        FieldQueue.vlog(string.format("[FieldQueue] FIELD_CYCLE done, returning to '%s'...", ret))
        startAdLeg(vehicle, ret, FieldQueue.STATE.AD_RETURNING, queue)
    else
        FieldQueue.vlog(string.format("[FieldQueue] FIELD_CYCLE done, next job..."))
        queue.currentJobIndex = queue.currentJobIndex + 1
        queue.state = FieldQueue.STATE.IDLE
        FieldQueue:processNextJob(vehicle)
    end
end

function FieldQueue:onAdFinished(vehicle)
    local queue = self:getOrCreateQueue(vehicle)
    if not queue.isRunning then return end

    -- Phase 1 of a dump run (field-exit) is done → start the actual mode-3 dump (phase 2).
    if queue.dumpAfterExit then
        queue.dumpAfterExit = false
        local job = queue.jobs[queue.currentJobIndex]
        queue.state = FieldQueue.STATE.FIELD_CYCLE
        if job ~= nil then startFinalUnload(vehicle, queue, job) end
        return
    end

    -- Supplier sent home (END hotkey): arrived at its return marker -> stop the queue (do NOT advance
    -- to a next job like a normal return; the supply run is done).
    if queue.state == FieldQueue.STATE.SUPPLY_RETURNING then
        FieldQueue.vlog(string.format("[FieldQueue][SUP] %s returned home, queue stopped", vehicle:getFullName() or "vehicle"))
        queue.isRunning = false
        queue.state     = FieldQueue.STATE.IDLE
        self:broadcastQueueState(vehicle)
        return
    end

    if queue.state == FieldQueue.STATE.AD_RETURNING then
        FieldQueue.vlog(string.format("[FieldQueue] Return done for %s, next job...", vehicle:getFullName() or "vehicle"))
        queue.currentJobIndex = queue.currentJobIndex + 1
        queue.state = FieldQueue.STATE.IDLE
        self:processNextJob(vehicle)
        return
    end

    if queue.state == FieldQueue.STATE.FIELD_CYCLE then
        local job = queue.jobs[queue.currentJobIndex]
        advanceAfterFieldCycle(vehicle, queue, job)
        return
    end

    FieldQueue.vlog(string.format("[FieldQueue] AD done for %s, starting CP...", vehicle:getFullName() or "vehicle"))

    local job = queue.jobs[queue.currentJobIndex]
    -- The field-exit leg parks the AD first marker on the *previous* field (ExitFieldTask needs
    -- it to orient the exit) and never restores it. AD's harvest manager pairs unloaders to a
    -- harvester by matching first markers, so leave it on the wrong field and the combine never
    -- calls an unloader. Restore it to this field now that we've arrived.
    if vehicle.ad ~= nil and vehicle.ad.stateModule ~= nil
            and vehicle.ad.stateModule.setFirstMarkerByName ~= nil
            and job.adTargetName ~= nil and job.adTargetName ~= "" then
        vehicle.ad.stateModule:setFirstMarkerByName(job.adTargetName)
    end
    setReverseDriving(vehicle, job.reverseOnField == true)
    queue.state               = FieldQueue.STATE.CP_WORKING
    queue.cpWasActive         = false
    queue.cpStopTimer         = 0
    queue.cpFinishedNaturally = false
    queue.cpRestartPending    = false
    self:broadcastQueueState(vehicle)

    local cpStarted = self:startCpForJob(vehicle, job.cpCourseName)
    -- Only fall back to the client-side start (FQStartCpEvent: clients load the course + call
    -- startCpAtFirstWp) when the server couldn't start CP itself -- i.e. a true dedicated server with
    -- no course files. When the server already started CP, the extra client start is redundant and
    -- (seen on swathers) glitches the first field's implement effect, so skip it.
    if not cpStarted and g_server ~= nil then
        g_server:broadcastEvent(FQStartCpEvent.new(vehicle, job.cpCourseName))
    end
end

-- Load a CP course onto a vehicle without starting CP. Public so FQLoadCourseEvent can call it on
-- clients for the AD-driven cycle modes; the resulting appendLoadedCpCourse syncs the course to
-- the server via Courseplay's CoursesEvent (see FQLoadCourseEvent / loadCpCourseForCycleMode).
function FieldQueue:loadCpCourse(vehicle, cpCourseName)
    return loadCpCourseForJob(vehicle, cpCourseName)
end

-- Start Courseplay's fieldwork job FROM THE SERVER, without going through a player.
--
-- WHY NOT vehicle:startCpAtFirstWp(): that function is written for a player's machine. It sends an
-- AIJobStartRequestEvent, and when that arrives the job's getIsStartable(connection) requires the
-- "hireAssistant" permission FOR THAT CONNECTION (and that nobody else is using the vehicle). On a
-- dedicated server the request travels over the server's own loopback connection, which belongs
-- to no player, so it is rejected -- silently, and AFTER startCpAtFirstWp has already returned
-- true. The queue then believed Courseplay was starting and never asked a client instead; the
-- tractor stood on the field until the 30 s watchdog gave up.
--
-- Before the course library existed the server never got this far (it had no course file, so the
-- load failed and a client was asked to load and start), which is why this only surfaced now.
--
-- What the request event does once accepted is aiSystem:startJob(job, farmId); this does exactly
-- that with the job objects Courseplay keeps on the vehicle, prepared the way its own start
-- functions prepare them. Whoever started the queue was authorised then; the queue acts for them.
local function startCpJobDirect(vehicle, resume)
    local spec = vehicle.spec_cpAIFieldWorker
    if spec == nil then return false, "vehicle has no Courseplay field worker" end
    local job = resume and spec.cpJobStartAtLastWp or spec.cpJobStartAtFirstWp
    if job == nil then return false, "Courseplay job object missing" end
    if vehicle.updateAIFieldWorkerImplementData ~= nil then
        vehicle:updateAIFieldWorkerImplementData()
    end
    if vehicle.hasCpCourse == nil or not vehicle:hasCpCourse() then
        return false, "no course on the vehicle"
    end
    if vehicle.getCanStartCpFieldWork ~= nil and not vehicle:getCanStartCpFieldWork() then
        return false, "Courseplay says this vehicle cannot start fieldwork"
    end
    local farmId = vehicle:getOwnerFarmId()
    job:applyCurrentState(vehicle, g_currentMission, farmId, true, false)
    if not resume and job.getCpJobParameters ~= nil and vehicle.getCpLaneOffsetSetting ~= nil then
        job:getCpJobParameters().laneOffset:setValue(vehicle:getCpLaneOffsetSetting():getValue())
    end
    job:setValues()
    local valid, message = job:validate(false)   -- false, as Courseplay's own start passes
    if not valid then return false, "job did not validate: " .. tostring(message) end
    g_currentMission.aiSystem:startJob(job, farmId)
    return true
end

-- Start (or resume) Courseplay on a vehicle that already holds its course. Server only.
-- Returns whether Courseplay was started. Every outcome is printed, not vlogged: a silent refusal
-- is what made this hard to find, and on a dedicated server the log is all there is.
function FieldQueue:startCpOnServer(vehicle, resume)
    local name = vehicle:getFullName() or "vehicle"
    local dedicated = g_dedicatedServer ~= nil

    -- With a player on this machine (single player, or the host of a listen server) Courseplay's
    -- own start is the known-good path: the request goes over that player's connection and passes.
    if not dedicated then
        local ok, started = pcall(function()
            if resume and vehicle.startCpAtLastWp ~= nil then return vehicle:startCpAtLastWp() end
            return vehicle:startCpAtFirstWp()
        end)
        if ok and started then return true end
        print(string.format("[FieldQueue] %s: Courseplay's own start %s; starting the job directly",
            name, ok and "declined" or ("raised: " .. tostring(started))))
    end

    local ok, started, why = pcall(startCpJobDirect, vehicle, resume)
    if ok and started then
        print(string.format("[FieldQueue] %s: Courseplay %s (server-side start)",
            name, resume and "resumed" or "started"))
        return true
    end
    print(string.format("[FieldQueue] %s: server-side Courseplay start failed: %s",
        name, ok and tostring(why) or tostring(started)))
    return false
end

function FieldQueue:startCpForJob(vehicle, cpCourseName, resume, resumeWpIx)
    local q = self.queues[vehicle]
    if q ~= nil then q.cpStartTimer = 0 end  -- reset the "CP failed to start" watchdog
    if not loadCpCourseForJob(vehicle, cpCourseName) then
        -- A CLIENT asked to start (FQStartCpEvent) usually has no copy of a library course. The
        -- server put it on the vehicle before asking and Courseplay synced it here, so a vehicle
        -- that holds a course is good to go; anything else is a genuine miss.
        if g_currentMission:getIsServer() or vehicle.hasCpCourse == nil or not vehicle:hasCpCourse() then
            return false
        end
    end
    -- resume → startCpAtLastWp (continues at CP's remembered waypoint, even after a reload);
    -- fresh → startCpAtFirstWp. startCpAtLastWp falls back to the first waypoint internally
    -- when there is no remembered progress, so it is safe either way.
    -- After a save/reload, restore the waypoint we captured at save time (CP itself only records
    -- it on strategy teardown, so a mid-field save has none). Set it *after* (re)assigning the
    -- course so the course change can't clear it.
    if resume and resumeWpIx ~= nil and vehicle.rememberCpLastWaypointIx ~= nil then
        vehicle:rememberCpLastWaypointIx(resumeWpIx)
        FieldQueue.vlog(string.format("[FieldQueue] CP progress restored for %s: waypoint %d",
            vehicle:getFullName() or "vehicle", resumeWpIx))
    end
    if g_currentMission:getIsServer() then
        return self:startCpOnServer(vehicle, resume)
    end
    -- On a client (asked by the server through FQStartCpEvent): this IS a player's machine, which
    -- is what Courseplay's own start is written for.
    local success
    if resume and vehicle.startCpAtLastWp ~= nil then
        success = vehicle:startCpAtLastWp()
    else
        success = vehicle:startCpAtFirstWp()
    end
    if not success then
        print(string.format("[FieldQueue] startCpForJob: CP start failed for %s", vehicle:getFullName() or "vehicle"))
    end
    return success == true
end

-- ========================================================================================
-- Combine unloader (adMode 5)
-- ========================================================================================
--
-- An unloader serves ONE harvester across its fields. While the harvester works a field,
-- AutoDrive's unload mode does everything: serving, the dump when full, coming back, and the
-- hand-over between unloaders ("call next unloader at X %"). FieldQueue only decides WHEN an
-- unloader may go to the harvester's field, so that it never gets there first: one waiting in the
-- entrance blocks the harvester, and AutoDrive's waiting places at the field edge only exist once
-- the harvester has worked part of its first round.
--
-- Between fields nobody is held on a road and nobody is sent anywhere extra:
--   * those standing on the finished field stay there. The emptiest leaves as soon as the
--     harvester has driven off it towards the next field -- the same route, right behind it, and
--     AutoDrive does not overtake. The others leave once the harvester is working the next field.
--   * one on its way to the dump finishes dumping, then waits at the dump until its route to the
--     next field is clearly longer than what the harvester still has to drive.
--   * one already driving back from the dump keeps going until that holds; if it reaches the old
--     field first, it waits there with the others.
-- The harvester is found by FIELD -- a vehicle AutoDrive itself treats as a harvester whose queue
-- contains the unloader job's field -- so a mower or a swather working the same field never
-- releases an unloader, and a hand-picked entrance on either side cannot break the match.

FieldQueue.UL_ROUTE_FACTOR    = 1.3    -- an unloader may be this much faster than the harvester
FieldQueue.UL_ROUTE_MARGIN    = 100    -- m on top of that
FieldQueue.UL_LEFT_FIELD_DIST = 40     -- m between the harvester and the old field's destination
                                       -- before the lead unloader follows it off the field
FieldQueue.UL_POLL_MS         = 1000
-- From the simulator (2026-10): a harvester's course starts at its field destination, which often
-- lies just off the field, so "working the field" allows this much outside the boundary.
FieldQueue.UL_WORKING_MARGIN  = 30     -- m
FieldQueue.UL_GATE_DIST       = 30     -- m from a field destination: still in the entrance
FieldQueue.UL_GATE_MAX_MS     = 60000  -- longest an unloader in the entrance is left driving before it is held
FieldQueue.UL_LANE_DIST       = 6      -- m from an AutoDrive lane: standing on it
FieldQueue.UL_ROUTE_POLL_MS   = 5000   -- route lengths are path searches: not every second

-- A vehicle AutoDrive treats as a harvester (a combine, a self-propelled chopper, a tractor with a
-- chopper attached) -- the flag its harvest manager pairs unloaders with.
function FieldQueue.isHarvester(vehicle)
    return vehicle ~= nil and vehicle.ad ~= nil and vehicle.ad.hasCombine == true
end

function FieldQueue.ulAlive(vehicle)
    return vehicle ~= nil and vehicle.rootNode ~= nil and not vehicle.isDeleted
end

-- The harvester an unloader job belongs to: one whose queue contains the job's field. One working
-- that field right now wins, then one whose queue runs, then any.
function FieldQueue:ulFindHarvester(fieldKey)
    if fieldKey == nil then return nil end
    local best, bestRank = nil, 0
    for v, q in pairs(self.queues) do
        if FieldQueue.ulAlive(v) and FieldQueue.isHarvester(v) and q ~= nil and q.jobs ~= nil then
            local has = false
            for _, j in ipairs(q.jobs) do
                if (j.adMode or 1) ~= 5 and FieldQueue.jobFieldInfo(j) == fieldKey then
                    has = true
                    break
                end
            end
            if has then
                local rank = 1
                if q.isRunning then
                    rank = 2
                    local cur = q.jobs[q.currentJobIndex or 1]
                    if q.state == FieldQueue.STATE.CP_WORKING and cur ~= nil
                            and FieldQueue.jobFieldInfo(cur) == fieldKey then
                        rank = 3
                    end
                end
                if rank > bestRank then best, bestRank = v, rank end
            end
        end
    end
    return best
end

-- The field the harvester is on or heading for (its current job, while its queue runs), that
-- field's AutoDrive destination, and the harvester's queue.
function FieldQueue:ulHarvesterTarget(harvester)
    local q = harvester ~= nil and self.queues[harvester] or nil
    if q == nil or not q.isRunning or q.jobs == nil then return nil end
    local job = q.jobs[q.currentJobIndex or 1]
    if job == nil then return nil end
    return FieldQueue.jobFieldInfo(job), job.adTargetName, q
end

local function ulPosition(vehicle)
    if vehicle == nil or vehicle.rootNode == nil then return nil, nil end
    local ok, x, _, z = pcall(getWorldTranslation, vehicle.rootNode)
    if ok and x ~= nil then return x, z end
    return nil, nil
end

-- The catalogue field a vehicle stands on; nil anywhere else (road, yard, dump).
local function ulFieldAt(vehicle)
    local x, z = ulPosition(vehicle)
    if x == nil then return nil end
    local f = FieldQueueFields:getFieldAtWorldPosition(x, z, vehicle)
    return f ~= nil and f.key or nil
end

-- The harvester is really working this field: Courseplay running and the harvester on it. Its
-- queue saying CP_WORKING is not enough -- that is set on arrival, before Courseplay has started.
function FieldQueue:ulHarvesterWorking(harvester, fieldKey)
    local key, _, q = self:ulHarvesterTarget(harvester)
    if key == nil or key ~= fieldKey then return false end
    if q.state ~= FieldQueue.STATE.CP_WORKING or not q.cpWasActive then return false end
    -- Within UL_WORKING_MARGIN of the boundary counts: the course starts at the field destination,
    -- often just outside it, and a chopper waiting there for its first unloader would otherwise
    -- wait for one that is never released.
    local x, z = ulPosition(harvester)
    if x == nil then return false end
    local d = FieldQueueFields:distanceToField(fieldKey, x, z, harvester)
    return d ~= nil and d <= FieldQueue.UL_WORKING_MARGIN
end

-- Length of the route AutoDrive would drive from a vehicle to a destination; nil if unknown.
function FieldQueue:ulRouteLength(vehicle, markerName)
    if vehicle == nil or markerName == nil or markerName == "" then return nil end
    local env = getAdEnv(vehicle)
    if env == nil or env.ADGraphManager == nil then return nil end
    local ok, len = pcall(function()
        local marker = env.ADGraphManager:getMapMarkerByName(markerName)
        if marker == nil or marker.id == nil then return nil end
        local wps = env.ADGraphManager:getPathTo(vehicle, marker.id)
        if type(wps) ~= "table" or #wps == 0 then return nil end
        local x, _, z = getWorldTranslation(vehicle.components[1].node)
        local total = math.sqrt((wps[1].x - x) ^ 2 + (wps[1].z - z) ^ 2)
        for i = 2, #wps do
            total = total + math.sqrt((wps[i].x - wps[i - 1].x) ^ 2 + (wps[i].z - wps[i - 1].z) ^ 2)
        end
        return total
    end)
    if ok then return len end
    return nil
end

-- Is the point within maxDist of an AutoDrive lane (a waypoint or a segment between two)?
-- Pure, so it is tested offline. Only waypoints within 150 m are looked at.
function FieldQueue.ulNearLane(x, z, wayPoints, maxDist)
    local d2max = maxDist * maxDist
    for _, wp in pairs(wayPoints or {}) do
        if type(wp) == "table" and wp.x ~= nil and math.abs(wp.x - x) < 150 and math.abs(wp.z - z) < 150 then
            if (wp.x - x) ^ 2 + (wp.z - z) ^ 2 <= d2max then return true end
            for _, id in ipairs(wp.out or {}) do
                local o = wayPoints[id]
                if type(o) == "table" and o.x ~= nil then
                    local vx, vz = o.x - wp.x, o.z - wp.z
                    local len2 = vx * vx + vz * vz
                    local t = 0
                    if len2 > 0 then
                        t = math.max(0, math.min(1, ((x - wp.x) * vx + (z - wp.z) * vz) / len2))
                    end
                    local cx, cz = wp.x + t * vx, wp.z + t * vz
                    if (cx - x) ^ 2 + (cz - z) ^ 2 <= d2max then return true end
                end
            end
        end
    end
    return false
end

-- Does the rig (tractor or anything it pulls) stand on an AutoDrive lane? Held there with AD off
-- it blocks everything using the lane -- on a field, usually the only way in and out.
function FieldQueue:ulOnLane(vehicle)
    local env = getAdEnv(vehicle)
    if env == nil or env.ADGraphManager == nil then return false end
    local ok, wps = pcall(function() return env.ADGraphManager:getWayPoints() end)
    if not ok or type(wps) ~= "table" then return false end
    local parts = { vehicle }
    if vehicle.getAttachedImplements ~= nil then
        for _, impl in ipairs(vehicle:getAttachedImplements()) do
            if impl.object ~= nil then table.insert(parts, impl.object) end
        end
    end
    for _, part in ipairs(parts) do
        local x, z = ulPosition(part)
        if x ~= nil and FieldQueue.ulNearLane(x, z, wps, FieldQueue.UL_LANE_DIST) then return true end
    end
    return false
end

-- Within `dist` of any of these field destinations: in a field entrance.
local function ulNearAnyMarker(vehicle, markers, dist)
    local x, z = ulPosition(vehicle)
    if x == nil then return false end
    for _, name in pairs(markers or {}) do
        if name ~= nil and name ~= "" then
            local mx, mz = FieldQueueFields:getMarkerPosition(name, vehicle)
            if mx ~= nil and (mx - x) ^ 2 + (mz - z) ^ 2 <= dist * dist then return true end
        end
    end
    return false
end

-- May a held unloader leave for the harvester's field now? Pure, so it is tested offline.
--   heldOn     "field" (stands on a field), "dump" (just unloaded), "start" (where its queue
--              started) or "return" (driving back from the dump)
--   lead       it is the one that follows the harvester off the old field
--   working    the harvester is working its field
--   heading    the harvester is on its way there
--   fromHere   ...straight from the field this unloader stands on
--   leftField  ...and has driven off it
--   uLen,hLen  route lengths to that field: the unloader's, and what the harvester has left
function FieldQueue.ulReleaseDecision(t)
    if t.working then return true end
    if not t.heading then return false end
    if t.heldOn == "field" then
        return t.lead == true and t.fromHere == true and t.leftField == true
    end
    if t.uLen == nil or t.hLen == nil then return false end
    return t.uLen >= t.hLen * FieldQueue.UL_ROUTE_FACTOR + FieldQueue.UL_ROUTE_MARGIN
end

-- The one to follow the harvester: the emptiest, since a chopper starts filling it at once.
function FieldQueue.ulPickLead(candidates)
    local best = nil
    for _, c in ipairs(candidates or {}) do
        if best == nil or (c.fill or 0) < (best.fill or 0) then best = c end
    end
    return best ~= nil and best.vehicle or nil
end

-- Where AutoDrive's unload mode is, by the names that matter here; nil when it is not running.
local function ulAdState(vehicle)
    local ad = vehicle ~= nil and vehicle.ad or nil
    if ad == nil or ad.stateModule == nil or not ad.stateModule:isActive() then return nil end
    if ad.stateModule.getMode ~= nil and ad.stateModule:getMode() ~= 5 then return nil end
    local mode = ad.modes ~= nil and ad.modes[5] or nil
    if mode == nil or mode.state == nil then return nil end
    for _, name in ipairs({ "DRIVE_TO_UNLOAD", "EXIT_FIELD", "WAIT_FOR_RING", "DRIVE_TO_START",
                            "WAIT_TO_BE_CALLED" }) do
        local st = mode["STATE_" .. name]
        if st ~= nil and mode.state == st then return name end
    end
    return "OTHER"
end

-- HOLD: out of AutoDrive's unload mode and standing still, so the harvest manager cannot pair it
-- and nothing drives it anywhere. Only ever used where standing is harmless: on a field, at the
-- dump right after unloading, or where its queue was started.
function FieldQueue:ulHold(vehicle, queue, heldOn, heldField, heldMarker)
    local ul = queue.ul or {}
    queue.ul = ul
    ul.phase, ul.heldOn, ul.heldField, ul.heldMarker = "hold", heldOn, heldField, heldMarker
    ul.pending, ul.nextCheck, ul.nextRoute = nil, 0, 0
    queue.state               = FieldQueue.STATE.UNLOADER_WAIT
    queue.adWasActive         = false
    queue.adWaitTime          = 0
    queue.adFinishedNaturally = false
    if vehicle.ad ~= nil then
        if vehicle.ad.taskModule ~= nil and vehicle.ad.taskModule.abortCurrentTask ~= nil then
            pcall(function() vehicle.ad.taskModule:abortCurrentTask() end)
        end
        local unloadMode = vehicle.ad.modes ~= nil and vehicle.ad.modes[5] or nil
        if unloadMode ~= nil and unloadMode.reset ~= nil then
            pcall(function() unloadMode:reset() end)   -- leaves the harvest manager
        end
        -- A stop from code is a natural stop for AutoDrive (no error flag), so the queue's own
        -- stop handling leaves it alone.
        if vehicle.ad.stateModule ~= nil and vehicle.ad.stateModule:isActive()
                and vehicle.stopAutoDrive ~= nil then
            pcall(function() vehicle:stopAutoDrive() end)
        end
    end
    FieldQueue.vlog(string.format("[FieldQueue][UL] %s holds (%s%s)", vehicle:getFullName() or "vehicle",
        tostring(heldOn), heldField ~= nil and (" on " .. tostring(heldField)) or ""))
    self:broadcastQueueState(vehicle)
end

-- SERVE: AutoDrive's unload mode on the harvester's field destination (that is how its harvest
-- manager pairs the two), the dump as second destination. AutoDrive does the rest.
function FieldQueue:ulServe(vehicle, queue)
    local ul = queue.ul or {}
    queue.ul = ul
    local job = queue.jobs[queue.currentJobIndex]
    if job == nil then return end
    local targetKey, targetMarker = self:ulHarvesterTarget(ul.harvester)
    targetKey    = targetKey or ul.target
    targetMarker = targetMarker or ul.targetMarker
    if targetMarker == nil or targetMarker == "" then return end
    -- The job now names the field being served: what a save restores and the menu shows.
    job.adTargetName, job.fieldKey = targetMarker, targetKey
    ul.phase, ul.field, ul.lead, ul.pending = "serve", targetKey, nil, nil
    queue.state               = FieldQueue.STATE.UNLOADER_CYCLE
    queue.adWasActive         = false
    queue.adWaitTime          = 0
    queue.adFinishedNaturally = false
    setReverseDriving(vehicle, false)
    if vehicle.ad ~= nil and vehicle.ad.stateModule ~= nil then
        if vehicle.ad.stateModule.setStartHelper ~= nil then
            vehicle.ad.stateModule:setStartHelper(false)
        end
        -- A clean task list first, as startExitAndDriveLeg does: on a moving vehicle the mode's
        -- new task would otherwise queue behind the running one (simulator: the crew drove 1.5 km
        -- up the one-way access to the field the harvester had just left).
        if vehicle.ad.taskModule ~= nil and vehicle.ad.taskModule.abortAllTasks ~= nil then
            pcall(function() vehicle.ad.taskModule:abortAllTasks() end)
        end
        vehicle.ad.stateModule:setMode(5)  -- MODE_UNLOAD (combine unloader)
        vehicle.ad.stateModule:setFirstMarkerByName(targetMarker)
        if vehicle.ad.stateModule.setSecondMarkerByName ~= nil then
            vehicle.ad.stateModule:setSecondMarkerByName(job.adSecondName)
        end
        vehicle.ad.stateModule:getCurrentMode():start()
        FieldQueue.wakeVehicle(vehicle)
    end
    print(string.format("[FieldQueue] %s: unloading %s on '%s' (dump '%s')",
        vehicle:getFullName() or "vehicle",
        ul.harvester ~= nil and ul.harvester.getFullName ~= nil and ul.harvester:getFullName() or "the harvester",
        tostring(targetMarker), tostring(job.adSecondName)))
    self:broadcastQueueState(vehicle)
end

-- RELEASE: drive to the harvester's field destination (a drive-to leg, still out of unload mode)
-- and start serving on arrival. One still on another field leaves it by the field exit first, as
-- the harvester did.
function FieldQueue:ulRelease(vehicle, queue)
    local ul = queue.ul
    if ul == nil then return false end
    local targetKey, targetMarker = self:ulHarvesterTarget(ul.harvester)
    if targetKey == nil or targetMarker == nil or targetMarker == ""
            or self.adMarkers[targetMarker] == nil then
        return false
    end
    ul.target, ul.targetMarker = targetKey, targetMarker
    -- Straight into AutoDrive's unload mode for that field, wherever the unloader is. AD's own
    -- entrance rules -- queueing before a one-lane entrance, waiting places at the field edge --
    -- then apply from the first metre. A drive-to leg to the field destination first (as before)
    -- bypassed them: in the simulator an empty unloader sent that way along field 114's lane stood
    -- on the harvester's course, and in drive-to mode AD cannot make way.
    local wasLead = ul.lead
    self:ulServe(vehicle, queue)
    print(string.format("[FieldQueue] %s: goes to '%s'%s", vehicle:getFullName() or "vehicle",
        tostring(targetMarker), wasLead and " (behind the harvester)" or ""))
    return true
end

-- PARK: drive to the silo or the return destination (whichever is the shorter way) and hold there,
-- for one that must not be held where it stands. Leaves the field by its exit first.
function FieldQueue:ulPark(vehicle, queue, fieldKey, fieldMarker)
    local ul = queue.ul or {}
    queue.ul = ul
    local job = queue.jobs[queue.currentJobIndex]
    local options = {}
    for _, m in ipairs({ job ~= nil and job.adSecondName or nil, FieldQueue.returnOf(queue.jobs) }) do
        if m ~= nil and m ~= "" and self.adMarkers[m] ~= nil then table.insert(options, m) end
    end
    if #options == 0 then
        local f = ulFieldAt(vehicle)
        self:ulHold(vehicle, queue, f ~= nil and "field" or "start", f, nil)   -- nowhere better
        return
    end
    local best, bestLen = options[1], nil
    if #options > 1 and options[2] ~= options[1] then
        for _, m in ipairs(options) do
            local len = self:ulRouteLength(vehicle, m)
            if len ~= nil and (bestLen == nil or len < bestLen) then best, bestLen = m, len end
        end
    end
    ul.phase, ul.parkMarker, ul.pending, ul.lead = "park", best, nil, nil
    if vehicle.ad ~= nil then
        local unloadMode = vehicle.ad.modes ~= nil and vehicle.ad.modes[5] or nil
        if unloadMode ~= nil and unloadMode.reset ~= nil then
            pcall(function() unloadMode:reset() end)   -- leaves the harvest manager
        end
        if vehicle.ad.taskModule ~= nil and vehicle.ad.taskModule.abortAllTasks ~= nil then
            pcall(function() vehicle.ad.taskModule:abortAllTasks() end)
        end
    end
    local onField = ulFieldAt(vehicle)
    local exitFrom = nil
    if onField ~= nil then
        exitFrom = (onField == fieldKey) and fieldMarker or nil
        if exitFrom == nil then
            local b = FieldQueueFields:getBestMarkerForField(onField, vehicle)
            exitFrom = b ~= nil and b.name or nil
        end
    end
    if exitFrom == nil or exitFrom == best
            or not startExitAndDriveLeg(vehicle, exitFrom, best, FieldQueue.STATE.UNLOADER_WAIT, queue) then
        startAdLeg(vehicle, best, FieldQueue.STATE.UNLOADER_WAIT, queue)
    end
    print(string.format("[FieldQueue] %s: waits at '%s', not on the lane", vehicle:getFullName() or "vehicle",
        tostring(best)))
end

-- Hold one unloader where that is safe (simulator findings, 2026-10):
--   * never in a field entrance -- through it the harvester has to leave: wait until it is out,
--     at most UL_GATE_MAX_MS ("gatehold");
--   * never with AD off on a lane -- a field's entrance spur, a gap, a road: drive it to the silo
--     or its return destination and hold it there (ulPark);
--   * otherwise where it stands.
-- True when it was held where it stands on fieldKey (a candidate to lead to the next field).
function FieldQueue:ulHoldSafely(vehicle, queue, fieldKey, fieldMarker, skipGate)
    local ul = queue.ul or {}
    queue.ul = ul
    local job = queue.jobs[queue.currentJobIndex]
    if not skipGate then
        local gates = { fieldMarker, job ~= nil and job.adTargetName or nil }
        if ulNearAnyMarker(vehicle, gates, FieldQueue.UL_GATE_DIST) then
            ul.pending, ul.gateTimer, ul.gateMarkers = "gatehold", 0, gates
            ul.gateField, ul.gateFieldMarker = fieldKey, fieldMarker
            return false
        end
    end
    if self:ulOnLane(vehicle) then
        self:ulPark(vehicle, queue, fieldKey, fieldMarker)
        return false
    end
    local f = ulFieldAt(vehicle)
    self:ulHold(vehicle, queue, f ~= nil and "field" or "start", f, (f ~= nil and f == fieldKey) and fieldMarker or nil)
    return f ~= nil and f == fieldKey
end

-- A combine-unloader job starts: find its harvester; go now if the harvester is already working,
-- otherwise hold where it stands until it may go.
function FieldQueue:ulStart(vehicle, queue, job)
    local key = FieldQueue.jobFieldInfo(job)
    queue.ul = { bindField = key, nextCheck = 0, nextRoute = 0 }
    queue.ul.harvester = (FieldQueue.ulAlive(queue.crewOf) and queue.crewOf)
        or self:ulFindHarvesterFor(vehicle, key)
    local h = queue.ul.harvester
    local target = h ~= nil and self:ulHarvesterTarget(h) or nil
    if target ~= nil and self:ulHarvesterWorking(h, target) and self:ulRelease(vehicle, queue) then
        return
    end
    local onField = ulFieldAt(vehicle)
    self:ulHold(vehicle, queue, onField ~= nil and "field" or "start", onField, nil)
    if h == nil then
        print(string.format("[FieldQueue] %s: no harvester has field %s in its queue yet - waiting",
            vehicle:getFullName() or "vehicle", tostring(key)))
    end
end

-- The harvester finished a field. On its last one every unloader finishes too (final dump, then
-- its return destination). Otherwise each is held according to where it is, and when the
-- harvester drives straight on, the emptiest one on the finished field becomes the lead.
function FieldQueue:ulOnHarvesterFieldDone(harvester, doneJob, isLast, straightOn)
    local doneKey = FieldQueue.jobFieldInfo(doneJob)
    local hq = self.queues[harvester]
    if hq ~= nil then
        hq.ulCameFrom       = (not isLast and straightOn) and doneKey or nil
        hq.ulCameFromMarker = doneJob.adTargetName
    end
    if isLast then
        for v, q in pairs(self.queues) do
            if q ~= nil and q.isRunning and q.ul ~= nil and q.ul.harvester == harvester
                    and (q.state == FieldQueue.STATE.UNLOADER_CYCLE or q.state == FieldQueue.STATE.UNLOADER_WAIT) then
                self:finishUnloaderJob(v)
            end
        end
        return
    end
    local onDoneField = self:ulHoldAll(harvester, doneKey, doneJob.adTargetName)
    if straightOn then
        local lead = FieldQueue.ulPickLead(onDoneField)
        if lead ~= nil then self.queues[lead].ul.lead = true end
    end
end

function FieldQueue:ulMayGo(vehicle, queue, heldOn)
    local ul = queue.ul
    local h = ul.harvester
    local targetKey, targetMarker, hq = self:ulHarvesterTarget(h)
    if targetKey == nil then return false end
    local t = { heldOn = heldOn, lead = ul.lead == true }
    t.working = self:ulHarvesterWorking(h, targetKey)
    t.heading = t.working or hq.state == FieldQueue.STATE.AD_DRIVING
    t.fromHere = hq.ulCameFrom ~= nil and hq.ulCameFrom == ul.heldField
    if heldOn == "field" and t.lead and t.fromHere and not t.working then
        local far = true
        local mx, mz = FieldQueueFields:getMarkerPosition(hq.ulCameFromMarker or ul.heldMarker, h)
        local hx, hz = ulPosition(h)
        if mx ~= nil and hx ~= nil then
            far = math.sqrt((hx - mx) ^ 2 + (hz - mz) ^ 2) >= FieldQueue.UL_LEFT_FIELD_DIST
        end
        t.leftField = far and ulFieldAt(h) ~= ul.heldField
    end
    if heldOn ~= "field" and not t.working and t.heading then
        ul.nextRoute = (ul.nextRoute or 0) - FieldQueue.UL_POLL_MS
        if ul.nextRoute <= 0 then
            ul.nextRoute = FieldQueue.UL_ROUTE_POLL_MS
            ul.uLen = self:ulRouteLength(vehicle, targetMarker)
            ul.hLen = self:ulRouteLength(h, targetMarker)
        end
        t.uLen, t.hLen = ul.uLen, ul.hLen
    end
    return FieldQueue.ulReleaseDecision(t)
end

-- Per-frame upkeep of a running unloader (FieldQueueSpec:onUpdate), decisions once a second.
function FieldQueue:ulUpdate(vehicle, queue, dt)
    local ul = queue.ul
    if ul == nil then
        -- Adopted after a reload: rebuild what is needed from the job.
        local job = queue.jobs[queue.currentJobIndex]
        ul = { bindField = job ~= nil and FieldQueue.jobFieldInfo(job) or nil,
               phase = queue.state == FieldQueue.STATE.UNLOADER_CYCLE and "serve" or "hold",
               heldOn = "start", nextCheck = 0, nextRoute = 0 }
        queue.ul = ul
    end

    -- AutoDrive must actually start whatever we hand it: serving, or the drive to a parking place.
    if queue.state == FieldQueue.STATE.UNLOADER_CYCLE or ul.phase == "park" then
        local sm = vehicle.ad ~= nil and vehicle.ad.stateModule or nil
        if sm ~= nil then
            if sm:isActive() then
                if not queue.adWasActive then
                    queue.adWasActive = true
                    queue.adWaitTime  = 0
                end
            elseif not queue.adWasActive then
                queue.adWaitTime = (queue.adWaitTime or 0) + dt
                if queue.adWaitTime > 30000 then
                    self:handleError(vehicle, g_i18n:getText("fq_errUnloaderNoStart"))
                    return
                end
            end
        end
    end

    ul.nextCheck = (ul.nextCheck or 0) - dt
    if ul.nextCheck > 0 then return end
    ul.nextCheck = FieldQueue.UL_POLL_MS

    if not FieldQueue.ulAlive(ul.harvester) then
        ul.harvester = (FieldQueue.ulAlive(queue.crewOf) and queue.crewOf)
            or self:ulFindHarvesterFor(vehicle, ul.bindField)
    end
    local hq = ul.harvester ~= nil and self.queues[ul.harvester] or nil
    if hq ~= nil and hq.isRunning then ul.sawRunning = true end
    -- The harvester finished while this one was not told (started afterwards, or reloaded).
    if hq ~= nil and ul.sawRunning and hq.state == FieldQueue.STATE.FINISHED then
        self:finishUnloaderJob(vehicle)
        return
    end

    if queue.state == FieldQueue.STATE.UNLOADER_CYCLE then
        local st = ulAdState(vehicle)
        if ul.pending == "dump" then
            if st == "DRIVE_TO_START" then
                -- Unloaded; AutoDrive would now drive back to the old field. Wait here instead.
                self:ulHold(vehicle, queue, "dump", nil, nil)
            end
        elseif ul.pending == "return" then
            if st == "WAIT_TO_BE_CALLED" then
                -- Arrived at a place to wait for a call: hold here, if here is safe.
                self:ulHoldSafely(vehicle, queue, ulFieldAt(vehicle), nil, false)
            elseif self:ulMayGo(vehicle, queue, "return") then
                self:ulRelease(vehicle, queue)
            end
        elseif ul.pending == "gatehold" then
            ul.gateTimer = (ul.gateTimer or 0) + FieldQueue.UL_POLL_MS
            if st == "DRIVE_TO_UNLOAD" or st == "EXIT_FIELD" or st == "WAIT_FOR_RING" then
                ul.pending = "dump"       -- became full meanwhile: dump first, as anywhere else
            elseif st == "DRIVE_TO_START" then
                ul.pending = "return"
            elseif ul.gateTimer >= FieldQueue.UL_GATE_MAX_MS
                    or not ulNearAnyMarker(vehicle, ul.gateMarkers, FieldQueue.UL_GATE_DIST) then
                self:ulHoldSafely(vehicle, queue, ul.gateField, ul.gateFieldMarker, true)
            end
        end
        return
    end

    if ul.phase == "park" then
        local sm = vehicle.ad ~= nil and vehicle.ad.stateModule or nil
        if queue.adWasActive and sm ~= nil and not sm:isActive() then
            self:ulHold(vehicle, queue, "dump", nil, ul.parkMarker)   -- arrived: off the lanes
        elseif self:ulMayGo(vehicle, queue, "return") then
            self:ulRelease(vehicle, queue)                           -- no need to get there first
        end
        return
    end

    if ul.harvester ~= nil and self:ulMayGo(vehicle, queue, ul.heldOn) then
        self:ulRelease(vehicle, queue)
    end
end

-- ========================================================================================
-- Harvester crews: the unloaders a harvester takes along
-- ========================================================================================
--
-- Set up on the harvester in the map menu ("Unloaders"), one dump for the whole round. Every change
-- goes straight to the server and is kept with the harvester (its savegame), so a crew is
-- remembered without starting anything. When the harvester's queue starts or continues, each
-- member gets a one-job combine-unloader queue bound to it and goes out by the rules of the
-- combine-unloader block. One added mid-harvest joins at once; one removed finishes (final dump,
-- then home). When the harvester is stopped, its unloaders pause where that is safe.

-- A vehicle's savegame identity, stable across reloads.
function FieldQueue.vehicleUniqueId(vehicle)
    if vehicle == nil then return nil end
    if vehicle.getUniqueId ~= nil then
        local ok, id = pcall(function() return vehicle:getUniqueId() end)
        if ok and id ~= nil then return id end
    end
    return vehicle.uniqueId
end

function FieldQueue.vehicleByUniqueId(id)
    local vs = g_currentMission ~= nil and g_currentMission.vehicleSystem or nil
    if vs == nil or id == nil or vs.getVehicleByUniqueId == nil then return nil end
    local ok, v = pcall(function() return vs:getVehicleByUniqueId(id) end)
    if ok then return v end
    return nil
end

-- The crew's vehicles. Live objects as they are; savegame ids (server, after a reload) and network
-- ids (clients) resolved on use, since an unloader can load, or reach a client, after its harvester.
function FieldQueue:crewVehicles(queue)
    local crew = queue ~= nil and queue.crew or nil
    if crew == nil then return {} end
    if crew.vehicles == nil then
        local ids = crew.uniqueIds or crew.objectIds or {}
        local out = {}
        for _, id in ipairs(ids) do
            local v
            if crew.uniqueIds ~= nil then
                v = FieldQueue.vehicleByUniqueId(id)
            elseif NetworkUtil ~= nil then
                v = NetworkUtil.getObject(id)
            end
            if v ~= nil then table.insert(out, v) end
        end
        if #out < #ids then return out end   -- not all there yet: look again next time
        crew.vehicles = out
    end
    local alive = {}
    for _, v in ipairs(crew.vehicles) do
        if FieldQueue.ulAlive(v) then table.insert(alive, v) end
    end
    crew.vehicles = alive
    return alive
end

-- The harvester whose crew includes this vehicle; for a stand-alone unloader job (an older
-- queue), the one that has the job's field in its queue.
function FieldQueue:ulFindHarvesterFor(vehicle, fieldKey)
    for h, q in pairs(self.queues) do
        if FieldQueue.ulAlive(h) and FieldQueue.isHarvester(h) and q ~= nil and q.crew ~= nil then
            for _, v in ipairs(self:crewVehicles(q)) do
                if v == vehicle then return h end
            end
        end
    end
    return self:ulFindHarvester(fieldKey)
end

-- Set a harvester's crew. On the server: keep it, send new members out if the harvester runs,
-- finish removed ones, pass a new dump to those out there. On a client: show it at once and ask
-- the server.
function FieldQueue:setCrew(harvester, dumpName, vehicles)
    if harvester == nil or not FieldQueue.CREW_ENABLED then return end
    if dumpName == "" then dumpName = nil end
    local list = {}
    for _, v in ipairs(vehicles or {}) do
        if FieldQueue.ulAlive(v) and v ~= harvester then table.insert(list, v) end
    end
    local queue = self:getOrCreateQueue(harvester)
    local before = self:crewVehicles(queue)
    queue.crew = { dumpName = dumpName, vehicles = list }
    if not g_currentMission:getIsServer() then
        if g_client ~= nil and FQSetCrewEvent ~= nil then
            g_client:getServerConnection():sendEvent(FQSetCrewEvent.new(harvester, dumpName, list))
        end
        return
    end

    local keep = {}
    for _, v in ipairs(list) do keep[v] = true end
    for _, v in ipairs(before) do
        local q = self.queues[v]
        if not keep[v] and q ~= nil and q.isRunning and q.ul ~= nil and q.ul.harvester == harvester then
            print(string.format("[FieldQueue] %s: no longer an unloader of %s - finishing",
                v:getFullName() or "vehicle", harvester:getFullName() or "harvester"))
            self:finishUnloaderJob(v)
        end
    end
    -- Those already out take a new dump with them.
    for _, v in ipairs(list) do
        local q = self.queues[v]
        if q ~= nil and q.isRunning and q.ul ~= nil and q.ul.harvester == harvester and dumpName ~= nil then
            local job = q.jobs[q.currentJobIndex]
            if job ~= nil then job.adSecondName = dumpName end
            if q.state == FieldQueue.STATE.UNLOADER_CYCLE and v.ad ~= nil and v.ad.stateModule ~= nil
                    and v.ad.stateModule.setSecondMarkerByName ~= nil then
                v.ad.stateModule:setSecondMarkerByName(dumpName)
            end
        end
    end
    if queue.isRunning then self:crewStart(harvester) end
    self:broadcastQueueState(harvester)
end

-- The harvester runs: each crew member not yet out gets a one-job unloader queue bound to it. One
-- busy with a queue of its own is left alone and named in the log.
function FieldQueue:crewStart(harvester)
    if not FieldQueue.CREW_ENABLED then return end
    local hq = self.queues[harvester]
    if hq == nil or hq.crew == nil or not hq.isRunning or hq.jobs == nil then return end
    local vehicles = self:crewVehicles(hq)
    if #vehicles == 0 then return end
    local name = harvester:getFullName() or "harvester"
    local dump = hq.crew.dumpName
    if dump == nil or self.adMarkers[dump] == nil then
        print(string.format("[FieldQueue] %s: its unloaders have no valid dump ('%s') - not sent out",
            name, tostring(dump)))
        return
    end
    local job = hq.jobs[hq.currentJobIndex or 1]
    if job == nil then return end
    local harvesterReturn = FieldQueue.returnOf(hq.jobs)
    for _, v in ipairs(vehicles) do
        local q = self:getOrCreateQueue(v)
        if q.isRunning and q.ul ~= nil and q.ul.harvester == harvester then
            -- already serving it
        elseif q.isRunning then
            print(string.format("[FieldQueue] %s: %s is busy with its own queue - not sent out as unloader",
                name, v:getFullName() or "vehicle"))
        else
            q.jobs = { self:buildJob(v, {
                adMode       = 5,
                adTargetName = job.adTargetName,
                adSecondName = dump,
                -- Where the crew ends up: the harvester's return destination, else the silo --
                -- never "wherever it happened to stand".
                adReturnName = harvesterReturn or dump,
                fieldKey     = FieldQueue.jobFieldInfo(job),
            }) }
            q.currentJobIndex = 1
            q.resumable       = false
            q.state           = FieldQueue.STATE.IDLE
            q.lastError       = nil
            q.crewOf          = harvester
            print(string.format("[FieldQueue] %s: %s goes along as unloader", name, v:getFullName() or "vehicle"))
            self:startQueue(v)
        end
    end
end

-- Hold every unloader serving this harvester, each where that is safe (see the combine-unloader
-- block). Returns the ones now standing on `fieldKey`, with their fill.
function FieldQueue:ulHoldAll(harvester, fieldKey, fieldMarker)
    local onField = {}
    for v, q in pairs(self.queues) do
        if q ~= nil and q.isRunning and q.ul ~= nil and q.ul.harvester == harvester
                and q.state == FieldQueue.STATE.UNLOADER_CYCLE then
            local st = ulAdState(v)
            if st == "DRIVE_TO_UNLOAD" or st == "EXIT_FIELD" or st == "WAIT_FOR_RING" then
                q.ul.pending = "dump"     -- full: let it dump, hold it at the dump afterwards
            elseif st == "DRIVE_TO_START" or (st ~= "WAIT_TO_BE_CALLED" and ulFieldAt(v) == nil) then
                -- On its way (back from the dump, or out on the road): keep it driving -- crossing a
                -- field boundary is no reason to stop -- and send it on as soon as it may go.
                q.ul.pending = "return"
            elseif self:ulHoldSafely(v, q, fieldKey, fieldMarker, false) then
                table.insert(onField, { vehicle = v, fill = getVehicleFillRatio(v) })
            end
        end
    end
    return onField
end

-- The harvester was stopped (or stopped with an error): its unloaders pause where that is safe and
-- carry on by the usual rules once it continues.
function FieldQueue:ulPauseCrew(harvester)
    if not FieldQueue.CREW_ENABLED then return end
    local hq = self.queues[harvester]
    local job = hq ~= nil and hq.jobs ~= nil and hq.jobs[hq.currentJobIndex or 1] or nil
    self:ulHoldAll(harvester, job ~= nil and FieldQueue.jobFieldInfo(job) or nil,
        job ~= nil and job.adTargetName or nil)
end

-- ========================================================================================
-- Manual supplier (adMode 3)
-- An AD-driven support vehicle shuttles material from a source to a field via AD
-- MODE_PICKUPANDDELIVER. The player drives the worker manually; a hotkey (pressed in the worker)
-- advances every supplier delivering to the worker's current AD target to its next field, and slaves
-- the worker's own target along, so the pairing stays aligned. Pairing is by AD-target match, exactly
-- like the harvester<->unloader -- robust no matter where the supplier currently is.
-- ========================================================================================

-- Run MODE_PICKUPANDDELIVER for the current job. AD first marker = source (job.adSecondName, where it
-- loads); second marker = field (job.adTargetName, where it unloads into the worker AND the pairing
-- key the worker's AD target matches). AD owns the continuous shuttle; we only swap markers on
-- advance/end. Abort any in-progress task first so a retarget redirects immediately (carrying its load
-- straight to the new field) instead of finishing the old leg.
function FieldQueue:startSupplier(vehicle, queue, job)
    queue.state               = FieldQueue.STATE.SUPPLY_CYCLE
    queue.adWasActive         = false
    queue.adWaitTime          = 0
    queue.adFinishedNaturally = false
    setReverseDriving(vehicle, false)
    if vehicle.ad ~= nil and vehicle.ad.taskModule ~= nil and vehicle.ad.taskModule.abortCurrentTask ~= nil then
        vehicle.ad.taskModule:abortCurrentTask()
    end
    if vehicle.ad ~= nil and vehicle.ad.stateModule ~= nil then
        if vehicle.ad.stateModule.setStartHelper ~= nil then
            vehicle.ad.stateModule:setStartHelper(false)
        end
        vehicle.ad.stateModule:setMode(2)  -- MODE_PICKUPANDDELIVER
        vehicle.ad.stateModule:setFirstMarkerByName(job.adSecondName)   -- source (pickup/load)
        if vehicle.ad.stateModule.setSecondMarkerByName ~= nil then
            vehicle.ad.stateModule:setSecondMarkerByName(job.adTargetName)  -- field (deliver; pairing key)
        end
        -- Tell AD what to load at the source (PickupAndDeliverMode:getBestPickupLocationFor uses it).
        if job.fillTypeName ~= nil and job.fillTypeName ~= "" and vehicle.ad.stateModule.setFillType ~= nil then
            local ftIdx = g_fillTypeManager:getFillTypeIndexByName(job.fillTypeName)
            if ftIdx ~= nil then vehicle.ad.stateModule:setFillType(ftIdx) end
        end
        vehicle.ad.stateModule:getCurrentMode():start()
        FieldQueue.wakeVehicle(vehicle)
    end
    FieldQueue.vlog(string.format("[FieldQueue][SUP] %s RUN -> source '%s' -> field '%s'",
        vehicle:getFullName() or "vehicle", tostring(job.adSecondName), tostring(job.adTargetName)))
    self:broadcastQueueState(vehicle)
end

-- A supplier waiting at its field goes to reload once it is below AutoDrive's "unload fill level"
-- (2026-12-04). AutoDrive itself waits there until the trailer is EMPTY, so a supplier with a
-- remainder too small for another full refill of the worker stood at the field for it. The same
-- setting already decides in the fertilize mode whether a spreader refills between fields or goes
-- on (AutoDrive's LoadMode: "filledToUnload"); here it decides the same thing the other way round.
-- 0 % keeps the old behaviour (until empty), because then every non-empty trailer counts as filled.
--
-- Two guards: it only leaves when something was taken since it arrived (one that comes back with
-- little on board must not turn straight round), and only when the level has been still for a
-- moment (not in the middle of an overload).
FieldQueue.SUPPLY_SETTLE_MS = 5000

-- Pure: should a supplier waiting at its field leave to reload now?
--   s = { waiting, fillLevel, capacity, filledToUnload, arrivalLevel, stableMs }
function FieldQueue.supplyShouldReload(s)
    if s == nil or not s.waiting then return false end
    if s.fillLevel == nil or s.fillLevel <= 0.1 then return false end   -- empty: AutoDrive goes itself
    if s.filledToUnload then return false end                           -- still enough on board
    if s.arrivalLevel == nil then return false end
    local taken = s.arrivalLevel - s.fillLevel
    if taken < math.max(1, 0.001 * (s.capacity or 0)) then return false end
    return (s.stableMs or 0) >= FieldQueue.SUPPLY_SETTLE_MS
end

-- Server, every frame of a supplier's cycle: watch it while it waits at the field to be unloaded
-- (AutoDrive's UnloadAtDestinationTask, at its target), and send it on with AutoDrive's own
-- "continue" -- what its button does: the delivery ends, discharge is switched off
-- (trailerModule:reset) and it drives to load.
--
-- That includes AutoDrive unloading by itself into the worker: a digestate tanker pumping into a
-- slurry tanker counts as "active at a trigger" for as long as it is docked. The first version
-- left that case out and the supplier stood at the field with 17 % until it was empty
-- (2026-12-04, Gärreste). A discharge in progress is still never cut off: the level must have been
-- still for SUPPLY_SETTLE_MS first. Only a bunker silo, which AutoDrive drives through, is excluded.
--
-- One watch per stay at the field, not per AutoDrive task: with the player also taking from the
-- supplier it stood there until empty (2026-12-04). The watch used to start over whenever the task
-- object changed or "waiting" dropped for a single frame, and then what had been taken before no
-- longer counted. It now ends only after the supplier has not been waiting for SUPPLY_AWAY_MS. And
-- a "continue" that changed nothing is sent again after SUPPLY_RETRY_MS instead of never.
FieldQueue.SUPPLY_AWAY_MS   = 5000
FieldQueue.SUPPLY_RETRY_MS  = 10000
FieldQueue.SUPPLY_REPORT_MS = 10000

function FieldQueue:supplyUpdate(vehicle, queue, dt)
    local ad = vehicle.ad
    if ad == nil or ad.taskModule == nil or ad.stateModule == nil or ad.drivePathModule == nil then return end
    local env = getAdEnv(vehicle)
    if env == nil or env.AutoDrive == nil or env.AutoDrive.getAllUnits == nil
            or env.AutoDrive.getAllFillLevels == nil then
        return
    end
    local name = vehicle.getFullName ~= nil and vehicle:getFullName() or "supplier"
    local task = ad.taskModule.activeTask
    local waitState = (env.UnloadAtDestinationTask ~= nil and env.UnloadAtDestinationTask.STATE_DRIVING) or 2
    local waiting = task ~= nil and task.taskType == "UnloadAtDestinationTask" and task.state == waitState
        and ad.drivePathModule:isTargetReached()
        and not (ad.trailerModule ~= nil and ad.trailerModule.isUnloadingToBunkerSilo ~= nil
                 and ad.trailerModule:isUnloadingToBunkerSilo())
    local w = queue.supplyWatch
    if not waiting then
        if w ~= nil then
            w.awayMs = (w.awayMs or 0) + dt
            if w.awayMs >= FieldQueue.SUPPLY_AWAY_MS then
                FieldQueue.vlog(string.format("[FieldQueue][SUP] %s left the field (task %s)", name,
                    task ~= nil and tostring(task.taskType) or "none"))
                queue.supplyWatch = nil
            end
        end
        return
    end
    local ok, level, capacity, filledToUnload = pcall(function()
        local trailers = env.AutoDrive.getAllUnits(vehicle)
        return env.AutoDrive.getAllFillLevels(trailers)
    end)
    if not ok or type(level) ~= "number" then return end
    local pct = (type(capacity) == "number" and capacity > 0) and (level * 100 / capacity) or 0
    local function pctOf(l)
        return (type(capacity) == "number" and capacity > 0) and (l * 100 / capacity) or 0
    end

    if w == nil then
        -- Arrived: what it brought is the reference for "something taken".
        w = { arrivalLevel = level, lastLevel = level, stableMs = 0, reportMs = 0 }
        queue.supplyWatch = w
        local okSet, setting = pcall(function() return env.AutoDrive.getSetting("unloadFillLevel", vehicle) end)
        FieldQueue.vlog(string.format("[FieldQueue][SUP] %s at the field with %.0f %%, reloads below %s",
            name, pct, (okSet and type(setting) == "number") and string.format("%.0f %%", setting * 100) or "?"))
    end
    w.awayMs = 0
    if math.abs(level - w.lastLevel) > 0.5 then w.stableMs = 0 else w.stableMs = w.stableMs + dt end
    w.lastLevel = level
    if w.firedMs ~= nil then w.firedMs = w.firedMs + dt end

    -- What it sees, every SUPPLY_REPORT_MS while it waits (verbose logging only).
    w.reportMs = (w.reportMs or 0) + dt
    if w.reportMs >= FieldQueue.SUPPLY_REPORT_MS then
        w.reportMs = 0
        local unloading = ad.trailerModule ~= nil and ad.trailerModule.isActiveAtTrigger ~= nil
            and ad.trailerModule:isActiveAtTrigger()
        local mode = ad.stateModule:getCurrentMode()
        FieldQueue.vlog(string.format("[FieldQueue][SUP] %s waits: %.0f %% (came with %.0f %%), enough=%s, " ..
            "still %.0f s, AD unloading=%s, mode state=%s, entered=%s",
            name, pct, pctOf(w.arrivalLevel), tostring(filledToUnload), w.stableMs / 1000, tostring(unloading),
            tostring(mode ~= nil and mode.state), tostring(vehicle.getIsControlled ~= nil and vehicle:getIsControlled())))
    end

    if FieldQueue.supplyShouldReload({ waiting = true, fillLevel = level, capacity = capacity,
            filledToUnload = filledToUnload, arrivalLevel = w.arrivalLevel, stableMs = w.stableMs })
            and (w.firedMs == nil or w.firedMs >= FieldQueue.SUPPLY_RETRY_MS) then
        local mode = ad.stateModule:getCurrentMode()
        if mode ~= nil and mode.continue ~= nil then
            local msg = string.format("[FieldQueue] %s: %.0f %% left at the field, below AutoDrive's " ..
                "unload fill level - going to reload%s", name, pct, w.firedMs ~= nil and " (again)" or "")
            w.firedMs = 0
            print(msg)
            if not FieldQueue.DEBUG then FieldQueue.vlog(msg) end   -- to clients with verbose logging
            pcall(function() mode:continue() end)
        end
    end
end

-- The worker is driven manually but still carries an AD destination; that selected marker is the
-- pairing key. AD syncs it client->server, so the server reads the player's current selection.
function FieldQueue:getVehicleAdTargetName(vehicle)
    if vehicle == nil or vehicle.ad == nil or vehicle.ad.stateModule == nil then return nil end
    if vehicle.ad.stateModule.getFirstMarkerName == nil then return nil end
    local name = vehicle.ad.stateModule:getFirstMarkerName()
    if name == nil or name == "" then return nil end
    return name
end

-- Every running supplier (adMode 3) whose CURRENT job delivers to fieldMarker.
function FieldQueue:findSuppliersForTarget(fieldMarker)
    local result = {}
    if fieldMarker == nil or fieldMarker == "" then return result end
    for veh, q in pairs(self.queues) do
        if q ~= nil and q.isRunning and q.jobs ~= nil then
            local job = q.jobs[q.currentJobIndex]
            if job ~= nil and (job.adMode or 1) == 3 and job.adTargetName == fieldMarker then
                table.insert(result, veh)
            end
        end
    end
    return result
end

-- FQ_SUPPLY_NEXT (pressed in the worker): advance every supplier delivering to the worker's current AD
-- target to its next field (clamped at the last -- END sends them home), then slave the worker's AD
-- target to that next field so the next press pairs again. Server-authoritative.
function FieldQueue:advanceSuppliersForWorker(worker, connection)
    if not g_currentMission:getIsServer() then
        g_client:getServerConnection():sendEvent(FQAdvanceSupplierEvent.new(worker))
        return
    end
    local target = self:getVehicleAdTargetName(worker)
    if target == nil then
        self:notifyWorker(worker, g_i18n:getText("fq_notifSupplyNoTarget"), connection)
        return
    end
    local suppliers = self:findSuppliersForTarget(target)
    if #suppliers == 0 then
        self:notifyWorker(worker, g_i18n:getText("fq_notifSupplyNone"), connection)
        return
    end
    local nextTarget, moved = nil, 0
    for _, sup in ipairs(suppliers) do
        local q = self.queues[sup]
        if q ~= nil and q.jobs ~= nil then
            if q.currentJobIndex < #q.jobs then
                q.currentJobIndex = q.currentJobIndex + 1
                local job = q.jobs[q.currentJobIndex]
                if job ~= nil then
                    nextTarget = nextTarget or job.adTargetName
                    moved = moved + 1
                    self:startSupplier(sup, q, job)
                end
            else
                FieldQueue.vlog(string.format("[FieldQueue][SUP] %s already on last field '%s' (use END to send home)",
                    sup:getFullName() or "vehicle", tostring(target)))
            end
        end
    end
    -- Slave the worker's AD target to the suppliers' new field (raiseDirtyFlag syncs it to clients).
    if nextTarget ~= nil and worker.ad ~= nil and worker.ad.stateModule ~= nil
            and worker.ad.stateModule.setFirstMarkerByName ~= nil then
        worker.ad.stateModule:setFirstMarkerByName(nextTarget)
    end
    self:notifyWorker(worker, string.format(g_i18n:getText("fq_notifSupplyAdvanced"), moved), connection)
end

-- FQ_SUPPLY_END (pressed in the worker): send every supplier delivering to the worker's current AD
-- target to its return marker (or just stop if none set). Server-authoritative.
function FieldQueue:endSuppliersForWorker(worker, connection)
    if not g_currentMission:getIsServer() then
        g_client:getServerConnection():sendEvent(FQEndSupplierEvent.new(worker))
        return
    end
    local target = self:getVehicleAdTargetName(worker)
    if target == nil then
        self:notifyWorker(worker, g_i18n:getText("fq_notifSupplyNoTarget"), connection)
        return
    end
    local suppliers = self:findSuppliersForTarget(target)
    if #suppliers == 0 then
        self:notifyWorker(worker, g_i18n:getText("fq_notifSupplyNone"), connection)
        return
    end
    for _, sup in ipairs(suppliers) do
        local q   = self.queues[sup]
        -- END is the end of the whole supply run: the queue's return destination applies.
        local ret = q ~= nil and FieldQueue.returnOf(q.jobs) or nil
        if q ~= nil then
            if sup.ad ~= nil and sup.ad.taskModule ~= nil and sup.ad.taskModule.abortCurrentTask ~= nil then
                sup.ad.taskModule:abortCurrentTask()
            end
            if ret ~= nil and self.adMarkers[ret] ~= nil then
                FieldQueue.vlog(string.format("[FieldQueue][SUP] %s END -> return to '%s'",
                    sup:getFullName() or "vehicle", tostring(ret)))
                startAdLeg(sup, ret, FieldQueue.STATE.SUPPLY_RETURNING, q)
            else
                FieldQueue.vlog(string.format("[FieldQueue][SUP] %s END -> stop (no return marker)",
                    sup:getFullName() or "vehicle"))
                self:stopQueue(sup)
            end
        end
    end
    self:notifyWorker(worker, string.format(g_i18n:getText("fq_notifSupplyEnded"), #suppliers), connection)
end

-- Feedback to the player who pressed a supply hotkey. On a listen host / SP show it locally; for a
-- remote client (dedicated server) reply on its connection so the message reaches that player only.
function FieldQueue:notifyWorker(worker, msg, connection)
    if connection ~= nil and FQNotifyEvent ~= nil then
        connection:sendEvent(FQNotifyEvent.new(msg))
    else
        g_currentMission:addIngameNotification(FSBaseMission.INGAME_NOTIFICATION_OK, "[FieldQueue] " .. msg)
    end
end

function FieldQueue:finishUnloaderJob(vehicle)
    local queue = self.queues[vehicle]
    if queue == nil then return end
    local job = queue.jobs[queue.currentJobIndex]
    if job == nil then return end
    queue.ul = nil
    local hasDump = job.adSecondName ~= nil and job.adSecondName ~= ""
                    and self.adMarkers[job.adSecondName] ~= nil
    FieldQueue.vlog(string.format("[FieldQueue] Unloader %s: harvest done, fill=%.0f%%",
        vehicle:getFullName() or "vehicle", getVehicleFillRatio(vehicle) * 100))
    -- Out of the unload mode with a clean task list, so the final dump (mode 3) or the return leg
    -- (mode 1) does not queue behind what AD was doing.
    if vehicle.ad ~= nil then
        local unloadMode = vehicle.ad.modes ~= nil and vehicle.ad.modes[5] or nil
        if unloadMode ~= nil and unloadMode.reset ~= nil then
            pcall(function() unloadMode:reset() end)
        end
        if vehicle.ad.taskModule ~= nil and vehicle.ad.taskModule.abortAllTasks ~= nil then
            pcall(function() vehicle.ad.taskModule:abortAllTasks() end)
        end
    end
    if hasDump and getVehicleFillRatio(vehicle) > FieldQueue.FINAL_UNLOAD_MIN_FILL then
        -- Reuse the forage final-unload path (mode 3 dump → return/next via FIELD_CYCLE poll),
        -- preceded by a field-exit when still on the field.
        startDumpRun(vehicle, queue, job)
        return
    end
    -- Empty: straight to the return destination, leaving a field by its exit.
    local ret = self:returnAfterJob(queue)
    local onField = ulFieldAt(vehicle)
    if ret ~= nil and onField ~= nil then
        local exitFrom = job.adTargetName
        if exitFrom == nil or exitFrom == "" then
            local b = FieldQueueFields:getBestMarkerForField(onField, vehicle)
            exitFrom = b ~= nil and b.name or nil
        end
        if exitFrom ~= nil and startExitAndDriveLeg(vehicle, exitFrom, ret, FieldQueue.STATE.AD_RETURNING, queue) then
            return
        end
    end
    advanceAfterFieldCycle(vehicle, queue, job)
end

-- AutoDrive saves whether it was driving (ADStateModule #active) and, on load, simply carries on.
-- A queue restored from the same save sits at "resumable" and is not watching, so the tractor
-- drives itself to the field and then stands there: nothing hands it to Courseplay. So, for a
-- short while after loading, a resumable queue whose saved phase is an AutoDrive leg watches
-- for AutoDrive driving THAT leg -- same mode, same destination -- and takes it back over, exactly
-- as if it had dispatched the leg itself. Anything else AutoDrive might be doing is left alone,
-- and so is a Courseplay phase: Courseplay does not resume by itself, and Continue is the way
-- back into one. Called from FieldQueueSpec:onUpdate while the queue is not running.
FieldQueue.ADOPT_WINDOW_MS = 90000

function FieldQueue:adoptResumedAdLeg(vehicle, queue, dt)
    if not queue.resumable or queue.adoptDone then return end
    -- An unloader that was serving: AutoDrive resumes its unload mode by itself as well.
    local isUnloader = queue.state == FieldQueue.STATE.UNLOADER_CYCLE
    if queue.state ~= FieldQueue.STATE.AD_DRIVING and queue.state ~= FieldQueue.STATE.AD_RETURNING
            and not isUnloader then
        queue.adoptDone = true
        return
    end
    -- Only right after loading. Later, AutoDrive being active means the player started it.
    queue.adoptTimer = (queue.adoptTimer or 0) + (dt or 0)
    if queue.adoptTimer > FieldQueue.ADOPT_WINDOW_MS then
        queue.adoptDone = true
        return
    end
    local sm = vehicle.ad ~= nil and vehicle.ad.stateModule or nil
    if sm == nil or sm.isActive == nil or not sm:isActive() then return end   -- keep watching

    local job = queue.jobs[queue.currentJobIndex]
    local wanted = nil
    if job ~= nil then
        wanted = (isUnloader or queue.state == FieldQueue.STATE.AD_DRIVING) and job.adTargetName
            or FieldQueue.returnOf(queue.jobs)
    end
    local okMode, mode = pcall(function() return sm:getMode() end)
    local okMarker, marker = pcall(function() return sm:getFirstMarker() end)
    local heading = (okMarker and marker ~= nil) and marker.name or nil
    local name = vehicle:getFullName() or "vehicle"

    queue.adoptDone = true   -- AutoDrive is active: it is either our leg or it is not
    if not okMode or mode ~= (isUnloader and 5 or 1) or wanted == nil or wanted == "" or heading ~= wanted then
        print(string.format("[FieldQueue] %s: AutoDrive resumed on its own (to '%s'), which is not " ..
            "the queue's leg (to '%s'); the queue stays paused - use Continue",
            name, tostring(heading), tostring(wanted)))
        return
    end

    queue.resumable           = false
    queue.isRunning           = true
    queue.adWasActive         = true     -- it is already driving; arrival is the next event
    if isUnloader then queue.ul = nil end   -- rebuilt by ulUpdate, which finds its harvester again
    queue.adWaitTime          = 0
    queue.adFinishedNaturally = false
    print(string.format("[FieldQueue] %s: AutoDrive resumed the queue's leg to '%s' after loading; " ..
        "queue continues (job %d/%d)", name, wanted, queue.currentJobIndex, #queue.jobs))
    self:broadcastQueueState(vehicle)
end

-- Two runner jobs mean the same thing. "" and nil are both "unset": the runner stores unset
-- names as "" while everything above it uses nil. The return destination is not compared: it
-- belongs to the whole queue (FieldQueue.returnOf), not to a job.
function FieldQueue.jobsEqual(a, b)
    if a == nil or b == nil then return false end
    local function same(x, y)
        if x == nil or x == "" then return y == nil or y == "" end
        return x == y
    end
    return same(a.adTargetName, b.adTargetName) and same(a.cpCourseName, b.cpCourseName)
        and (a.adMode or 1) == (b.adMode or 1)
        and same(a.adSecondName, b.adSecondName) and same(a.fillTypeName, b.fillTypeName)
        and same(a.adWaitName, b.adWaitName)
        and same(a.seedFruit, b.seedFruit)
        and (a.missionFull == true) == (b.missionFull == true)
end

-- How many leading jobs two lists agree on. What "continue with changes" keys off: progress is
-- kept only while the current job is inside this prefix.
function FieldQueue.unchangedPrefix(oldJobs, newJobs)
    local n = 0
    while oldJobs[n + 1] ~= nil and newJobs[n + 1] ~= nil
            and FieldQueue.jobsEqual(oldJobs[n + 1], newJobs[n + 1]) do
        n = n + 1
    end
    return n
end

-- The same question asked of the map page's DRAFT against a vehicle's live jobs, before any job
-- is built. A draft entry with no destination or no width chosen ("whatever the vehicle would
-- use") matches whatever the live job has; the generate sentinel never matches, because it is a
-- request for a different course.
function FieldQueue.draftUnchangedPrefix(draft, jobs)
    local live = FieldQueue.draftFromJobs(jobs)
    local n = 0
    while draft[n + 1] ~= nil and live[n + 1] ~= nil do
        local d, l = draft[n + 1], live[n + 1]
        local function same(x, y)
            if x == nil or x == "" then return y == nil or y == "" end
            return x == y
        end
        local ok = d.fieldKey == l.fieldKey and (d.adMode or 1) == (l.adMode or 1)
            and same(d.adSecondName, l.adSecondName) and same(d.fillTypeName, l.fillTypeName)
            and same(d.adWaitName, l.adWaitName)
            and same(d.seedFruit, l.seedFruit)
            and (d.missionFull == true) == (l.missionFull == true)
            and (d.adTargetName == nil or d.adTargetName == l.adTargetName)
        -- A Courseplay course is chosen by its path; a stored variant by its width, and only a
        -- generated or captured one, never a Courseplay course that happens to share the width.
        if ok and d.cpCourse ~= nil then
            ok = d.cpCourse == l.cpCourse
        elseif ok and d.courseWidth ~= nil then
            ok = l.cpCourse == nil and type(d.courseWidth) == "number" and l.courseWidth ~= nil
                and math.abs(d.courseWidth - l.courseWidth) < 0.05
        end
        if not ok then break end
        n = n + 1
    end
    return n
end

function FieldQueue.draftDiffers(draft, jobs)
    local live = FieldQueue.draftFromJobs(jobs)
    if #draft ~= #live then return true end
    if FieldQueue.returnOf(draft) ~= FieldQueue.returnOf(live) then return true end
    return FieldQueue.draftUnchangedPrefix(draft, jobs) < #draft
end

-- One line for a queue -- the map page's status line and the fleet page's rows: what it is
-- doing, in words, with the field's name and Courseplay's progress where this machine can see it
-- (the drive strategy exists on the server only). Returns a kind -- running / paused / error /
-- finished / ready / idle -- and the text.
local function txt(key, fallback)
    return (g_i18n ~= nil and g_i18n:hasText(key)) and g_i18n:getText(key) or fallback
end

function FieldQueue:describeQueue(vehicle, q)
    if q == nil or q.jobs == nil or #q.jobs == 0 then
        return "idle", txt("fq_statusIdle", "no queue")
    end
    local ix = q.currentJobIndex or 1
    local job = q.jobs[ix] or q.jobs[1]
    local fieldKey = FieldQueue.jobFieldInfo(job)
    local f = fieldKey ~= nil and FieldQueueFields:getField(fieldKey, vehicle) or nil
    local fieldName = f ~= nil and string.format(txt("fq_statusField", "field %s"), tostring(f.name))
        or tostring(job.adTargetName)
    local pos = string.format(txt("fq_statusJob", "job %d/%d"), ix, #q.jobs)
    local S = FieldQueue.STATE

    if q.isRunning then
        local what
        if q.state == S.CP_WORKING then
            what = string.format(txt("fq_statusWorking", "working %s"), fieldName)
            if vehicle ~= nil and vehicle.getCpFieldWorkProgress ~= nil then
                local ok, progress = pcall(function() return vehicle:getCpFieldWorkProgress() end)
                if ok and type(progress) == "number" then
                    what = what .. string.format("  %d %%", math.floor(progress * 100 + 0.5))
                end
            end
        elseif q.state == S.AD_DRIVING then
            what = string.format(txt("fq_statusDriving", "driving to %s"), fieldName)
        elseif q.state == S.AD_RETURNING or q.state == S.SUPPLY_RETURNING then
            what = txt("fq_statusReturning", "returning")
        elseif q.state == S.UNLOADER_WAIT then
            -- q.ul only exists on the server; a client shows the field.
            local ul = q.ul
            if ul ~= nil and ul.phase == "park" then
                what = string.format(txt("fq_statusDriving", "driving to %s"), tostring(ul.parkMarker))
            elseif ul ~= nil and ul.harvester ~= nil and ul.harvester.getName ~= nil then
                what = string.format(txt("fq_statusUlWaiting", "waiting for %s"), ul.harvester:getName())
            elseif ul ~= nil then
                what = string.format(txt("fq_statusUlNoHarvester", "waiting for a harvester on %s"), fieldName)
            else
                what = string.format(txt("fq_statusWaiting", "waiting at %s"), fieldName)
            end
        elseif q.state == S.UNLOADER_CYCLE then
            what = string.format(txt("fq_statusUnloading", "unloading at %s"), fieldName)
        elseif q.state == S.FIELD_CYCLE or q.state == S.FERTILIZE_CYCLE or q.state == S.SUPPLY_CYCLE then
            what = string.format(txt("fq_statusCycling", "on %s (cycle)"), fieldName)
        else
            what = tostring(q.state)
        end
        return "running", what .. "  ·  " .. pos
    end
    if q.state == S.ERROR then
        return "error", string.format(txt("fq_statusError", "error: %s"),
            q.lastError or txt("fq_statusErrorNoText", "stopped with an error")) .. "  ·  " .. pos
    end
    if q.state == S.FINISHED then
        return "finished", txt("fq_statusFinished", "all jobs done")
    end
    if q.resumable then
        return "paused", string.format(txt("fq_statusPaused", "paused before %s"), fieldName) .. "  ·  " .. pos
    end
    return "ready", string.format(txt("fq_statusReady", "%d job(s), not started"), #q.jobs)
end

-- Continue a restored queue (smart Start) from its saved phase, without redoing finished work.
function FieldQueue:resumeJob(vehicle)
    local queue = self:getOrCreateQueue(vehicle)
    local job = queue.jobs[queue.currentJobIndex]
    if job == nil then self:processNextJob(vehicle); return end

    if queue.state == FieldQueue.STATE.CP_WORKING then
        -- Mid-field plain fieldwork: continue where CP left off, skipping the AD leg. Do NOT start CP
        -- here -- right after a reload (especially a server restart) the vehicle, its implements, or
        -- the restored course can still be settling, and a start fired too early silently no-ops and
        -- leaves the queue stuck. Flag the resume; FieldQueueSpec:onUpdate fires it once CP can
        -- genuinely start (getCanStartCpFieldWork) and re-fires until CP actually comes up.
        setReverseDriving(vehicle, job.reverseOnField == true)
        queue.state               = FieldQueue.STATE.CP_WORKING
        queue.cpWasActive         = false
        queue.cpStopTimer         = 0
        queue.cpStartTimer        = 0
        queue.cpFinishedNaturally = false
        queue.cpRestartPending    = false
        queue.cpResumePending     = true
        queue.cpResumeWp          = queue.resumeCpWaypointIx
        queue.cpResumeTimer       = 0
        queue.cpFireTimer         = nil
        self:broadcastQueueState(vehicle)
    elseif queue.state == FieldQueue.STATE.AD_RETURNING then
        -- The field was already finished; do the return leg (or advance) — never re-dispatch
        -- the job, which would re-work a completed field. Saved by an older version mid-queue, the
        -- return no longer applies there: straight on to the next field.
        local ret = self:returnAfterJob(queue)
        if ret ~= nil then
            startAdLeg(vehicle, ret, FieldQueue.STATE.AD_RETURNING, queue)
        else
            queue.currentJobIndex = queue.currentJobIndex + 1
            queue.state = FieldQueue.STATE.IDLE
            self:processNextJob(vehicle)
        end
    else
        -- AD_DRIVING / FIELD_CYCLE / FERTILIZE_CYCLE / UNLOADER_CYCLE / IDLE: re-dispatch the current
        -- job from its start. The cycle modes (forage/fertilize) intentionally restart the field from
        -- the beginning rather than mid-pass -- a save taken mid-refill/transit has no reliable CP
        -- waypoint, so we no longer force a (stale) mid-field continue here.
        self:processNextJob(vehicle)
    end
end

function FieldQueue:onCpJobFinished(vehicle)
    local queue = self:getOrCreateQueue(vehicle)
    if not queue.isRunning then return end
    local job = queue.jobs[queue.currentJobIndex]

    -- A harvester's unloaders: held, led off the field or finished (see the combine-unloader
    -- block). "Straight on" mirrors the branch at the end: no return leg before the next field.
    if FieldQueue.CREW_ENABLED and job ~= nil and FieldQueue.isHarvester(vehicle) then
        local isLast = queue.jobs[queue.currentJobIndex + 1] == nil
        local straightOn = self:returnAfterJob(queue) == nil
        self:ulOnHarvesterFieldDone(vehicle, job, isLast, straightOn)
    end

    if queue.state == FieldQueue.STATE.FIELD_CYCLE then
        local fillRatio       = getVehicleFillRatio(vehicle)
        local isLastJob       = queue.currentJobIndex >= #queue.jobs
        local hasUnloadMarker = job ~= nil and job.adSecondName ~= nil and job.adSecondName ~= ""
                                and self.adMarkers[job.adSecondName] ~= nil
        FieldQueue.vlog(string.format("[FieldQueue] FIELD_CYCLE CP done, fill=%.0f%%, last job=%s",
            fillRatio * 100, tostring(isLastJob)))

        if isLastJob and hasUnloadMarker and fillRatio > FieldQueue.FINAL_UNLOAD_MIN_FILL then
            -- No following job to empty the wagon → force one last unload run (field-exit first).
            FieldQueue.vlog(string.format("[FieldQueue] Last job done, final unload to '%s'...", job.adSecondName))
            startDumpRun(vehicle, queue, job)
        elseif fillRatio >= 0.5 then
            queue.finalUnloadTriggered = true
        else
            advanceAfterFieldCycle(vehicle, queue, job)
        end
        return
    end

    -- Fertilize cycle is owned by the CP↔AD handoff; once CP finishes the field, turn the
    -- handoff off so the return leg / next job isn't immediately bounced back to CP.
    if queue.state == FieldQueue.STATE.FERTILIZE_CYCLE then
        if vehicle.ad ~= nil and vehicle.ad.stateModule ~= nil
                and vehicle.ad.stateModule.setStartHelper ~= nil then
            vehicle.ad.stateModule:setStartHelper(false)
        end
    end

    -- CP_WORKING / FERTILIZE_CYCLE completion: after the last field the return leg, else the next job
    local ret = job ~= nil and self:returnAfterJob(queue) or nil
    if ret ~= nil then
        print(string.format("[FieldQueue] %s: field finished (job %d/%d) - returning to '%s'",
            vehicle:getFullName() or "vehicle", queue.currentJobIndex, #queue.jobs, ret))
        -- Leave the field via AD's field-exit pathfinder (honors exitField); plain leg as fallback.
        if not startExitAndDriveLeg(vehicle, job.adTargetName, ret, FieldQueue.STATE.AD_RETURNING, queue) then
            startAdLeg(vehicle, ret, FieldQueue.STATE.AD_RETURNING, queue)
        end
    else
        print(string.format("[FieldQueue] %s: field finished (job %d/%d) - on to the next",
            vehicle:getFullName() or "vehicle", queue.currentJobIndex, #queue.jobs))
        queue.currentJobIndex = queue.currentJobIndex + 1
        queue.state = FieldQueue.STATE.IDLE
        self:processNextJob(vehicle)
    end
end

--------------------------------------------------------
-- Broadcast helpers
--------------------------------------------------------

-- Refresh the standalone menu if it is open on this machine and showing `vehicle`. The map page
-- otherwise rebuilds only on open, so on a client a Stop pressed in the menu left the footer
-- saying "Stop queue" until the page was reopened: the new state only arrives with the event.
-- Called on the server from broadcastQueueState and on clients when the event lands.
function FieldQueue:notifyMenuQueueChanged(vehicle)
    local menu = g_fieldQueueMenu
    if menu == nil or menu.onQueueStateChanged == nil then return end
    menu:onQueueStateChanged(vehicle)
end

function FieldQueue:broadcastQueueState(vehicle)
    self:notifyMenuQueueChanged(vehicle)
    if g_server ~= nil then
        g_server:broadcastEvent(FQQueueUpdateEvent.new(vehicle, self.queues[vehicle]))
    end
end

function FieldQueue:broadcastSavedQueues()
    if g_server ~= nil then
        local names = {}
        for name, _ in pairs(self.savedQueues) do
            table.insert(names, name)
        end
        g_server:broadcastEvent(FQSavedQueuesUpdateEvent.new(names))
    end
end

--------------------------------------------------------
-- Konsolen-Befehle
--------------------------------------------------------

function FieldQueue:addCourseCmd(courseName)
    if courseName == nil then
        print("[FieldQueue] Usage: fqAddCourse <name>")
        return
    end
    local vehicle = self:getEnteredVehicle()
    if vehicle == nil then
        print("[FieldQueue] No vehicle entered!")
        return
    end
    local courses = vehicle:getCpCourses()
    if courses == nil or #courses == 0 then
        print("[FieldQueue] No course loaded in the vehicle!")
        return
    end
    self.courses[courseName] = courses[1]
    print(string.format("[FieldQueue] Course '%s' saved (%d waypoints)", courseName, #courses[1].waypoints))
end

function FieldQueue:addJobCmd(adTargetName, cpCourseName)
    if adTargetName == nil or cpCourseName == nil then
        print("[FieldQueue] Usage: fqAddJob <AD destination> <course name>")
        return
    end
    local vehicle = self:getEnteredVehicle()
    if vehicle == nil then
        print("[FieldQueue] No vehicle entered!")
        return
    end
    if self.adMarkers[adTargetName] == nil then
        print(string.format("[FieldQueue] Warning: AD destination '%s' not found!", adTargetName))
    end
    if self.cpCourseFiles[cpCourseName] == nil and self.courses[cpCourseName] == nil then
        print(string.format("[FieldQueue] Warning: course '%s' not found!", cpCourseName))
    end
    self:addJob(vehicle, adTargetName, cpCourseName)
end

function FieldQueue:startQueueCmd()
    local vehicle = self:getEnteredVehicle()
    if vehicle == nil then
        print("[FieldQueue] No vehicle entered!")
        return
    end
    self:startQueue(vehicle)
end

-- fqStop [all]
--
-- Stops the entered vehicle's queue, as it always did. On foot it no longer just refuses: the map
-- menu can start a queue on a vehicle nobody is sitting in, so "get in it first" is not always a
-- reasonable answer. With no entered vehicle it reports what is running, and `fqStop all` stops
-- every running queue.
function FieldQueue:stopQueueCmd(arg)
    local stopAll = arg ~= nil and tostring(arg):lower() == "all"

    if not stopAll then
        local vehicle = self:getEnteredVehicle()
        if vehicle ~= nil then
            self:stopQueue(vehicle)
            return
        end
    end

    local running = {}
    for veh, queue in pairs(self.queues) do
        if queue ~= nil and queue.isRunning then table.insert(running, veh) end
    end

    if #running == 0 then
        print("[FieldQueue] No queue is running.")
        return
    end
    if not stopAll then
        print(string.format("[FieldQueue] Not in a vehicle. %d queue(s) running:", #running))
        for _, veh in ipairs(running) do
            print("   " .. (veh.getFullName ~= nil and veh:getFullName() or "vehicle"))
        end
        print("[FieldQueue] Use 'fqStop all', or get into the vehicle.")
        return
    end
    for _, veh in ipairs(running) do
        self:stopQueue(veh)
    end
end

function FieldQueue:continueQueueCmd(jobIndexStr)
    local vehicle = self:getEnteredVehicle()
    if vehicle == nil then
        print("[FieldQueue] No vehicle entered!")
        return
    end
    local queue = self.queues[vehicle]
    local idx = tonumber(jobIndexStr) or (queue ~= nil and queue.currentJobIndex) or 1
    self:continueFromJob(vehicle, idx)
end

function FieldQueue:toggleDebugCmd()
    -- On a dedicated server the work logic + logs live server-side, so a client must ask the SERVER
    -- to toggle; the server then forwards its verbose lines back to us via FQDebugLogEvent.
    if not g_currentMission:getIsServer() then
        g_client:getServerConnection():sendEvent(FQVerboseEvent.new())
        print("[FieldQueue] Asked server to toggle YOUR verbose logs (only you receive them; server [FieldQueue] lines appear here).")
        return
    end
    FieldQueue.DEBUG = not FieldQueue.DEBUG
    print(string.format("[FieldQueue] Verbose logs: %s", FieldQueue.DEBUG and "ON" or "OFF"))
end

-- Keybind handler for the standalone menu, and the console fallback behind it. Both go through
-- FieldQueueMenu.show so there is one place that knows whether the menu actually loaded.
function FieldQueue:onOpenMenuAction()
    FieldQueueMenu.show()
end

function FieldQueue:openMapMenuCmd()
    FieldQueueMenu.show()
end

-- Empty a vehicle's stopped queue: on the server (a client deletes the jobs there one by one,
-- last first, with the existing event), and here. A running queue is left alone.
function FieldQueue:clearJobs(vehicle)
    local queue = vehicle ~= nil and self.queues[vehicle] or nil
    if queue == nil or queue.isRunning then return false end
    if not g_currentMission:getIsServer() then
        for i = #(queue.jobs or {}), 1, -1 do
            g_client:getServerConnection():sendEvent(FQDeleteJobEvent.new(vehicle, i))
        end
    end
    queue.jobs = {}
    queue.currentJobIndex = 1
    queue.state = FieldQueue.STATE.IDLE
    queue.resumable = false
    if g_currentMission:getIsServer() then self:broadcastQueueState(vehicle) end
    return true
end

function FieldQueue:clearQueueCmd()
    local vehicle = self:getEnteredVehicle()
    if vehicle == nil then
        print("[FieldQueue] No vehicle entered!")
        return
    end
    local queue = self:getOrCreateQueue(vehicle)
    if queue.isRunning then
        print("[FieldQueue] Queue is still running! Use fqStop first.")
        return
    end
    -- On the server too, and the map page's draft: clearing only this machine's copy left the
    -- queue to come back the next time the menu opened.
    self:clearJobs(vehicle)
    if FieldQueueMapFrame ~= nil and FieldQueueMapFrame.draftByVehicle ~= nil then
        local draft = FieldQueueMapFrame.draftByVehicle[vehicle]
        if draft ~= nil then
            for i = #draft, 1, -1 do table.remove(draft, i) end
        end
    end
    print("[FieldQueue] Queue cleared.")
end

function FieldQueue:saveQueueCmd(queueName)
    if queueName == nil then
        print("[FieldQueue] Usage: fqSave <name>  (folders allowed: Harvest/Route1)")
        return
    end
    local vehicle = self:getEnteredVehicle()
    if vehicle == nil then
        print("[FieldQueue] No vehicle entered!")
        return
    end
    self:saveQueueToFile(vehicle, queueName)
end

function FieldQueue:loadQueueCmd(queueName)
    if queueName == nil then
        print("[FieldQueue] Usage: fqLoad <name>")
        return
    end
    local vehicle = self:getEnteredVehicle()
    if vehicle == nil then
        print("[FieldQueue] No vehicle entered!")
        return
    end
    if self:loadSavedQueueIntoVehicle(vehicle, queueName) then
        g_currentMission:addIngameNotification(
            FSBaseMission.INGAME_NOTIFICATION_OK,
            string.format("[FieldQueue] " .. g_i18n:getText("fq_notifQueueLoaded"), queueName)
        )
    end
end

function FieldQueue:listQueuesCmd()
    local count = 0
    for name, _ in pairs(self.savedQueues) do
        print("  " .. name)
        count = count + 1
    end
    if count == 0 then
        print("[FieldQueue] No saved queues found.")
    else
        print(string.format("[FieldQueue] %d queue(s) saved", count))
    end
end

--------------------------------------------------------
-- Debug / Menü
--------------------------------------------------------

function FieldQueue:openMenuCmd()
    -- The PDA page this used to open is gone; the standalone menu is the menu.
    FieldQueueMenu.show()
end

function FieldQueue:debugTest()
    local vehicle = self:getEnteredVehicle()
    if vehicle == nil then
        print("[FieldQueue] No vehicle entered!")
        return
    end
    print(string.format("[FieldQueue] Vehicle: %s", vehicle:getFullName()))

    print("[FieldQueue] Loaded AD markers:")
    if next(self.adMarkers) == nil then
        print("  No markers loaded")
    else
        for name, marker in pairs(self.adMarkers) do
            print(string.format("  Name=%s, group=%s", name, marker.group))
        end
    end

    print(string.format("[FieldQueue] CP course files: %d found", (function()
        local n = 0; for _ in pairs(self.cpCourseFiles) do n = n + 1 end; return n
    end)()))
    for name, _ in pairs(self.cpCourseFiles) do
        print("  " .. name)
    end

    local queue = self:getOrCreateQueue(vehicle)
    print(string.format("[FieldQueue] Queue: %d jobs, job %d/%d, status=%s, running=%s, resumable=%s",
        #queue.jobs, queue.currentJobIndex, #queue.jobs, queue.state,
        tostring(queue.isRunning), tostring(queue.resumable)))
    for i, job in ipairs(queue.jobs) do
        local marker  = self.adMarkers[job.adTargetName] and "OK" or "?"
        local inLibrary = FieldQueueCourses ~= nil and FieldQueueCourses.library[job.cpCourseName] ~= nil
        local courseOk = (self.cpCourseFiles[job.cpCourseName] or self.courses[job.cpCourseName] or inLibrary)
            and "OK" or "MISSING"
        local waitInfo = ""
        if job.adWaitName ~= nil and job.adWaitName ~= "" then
            waitInfo = string.format(", wait=%s [%s]", job.adWaitName,
                self.adMarkers[job.adWaitName] and "OK" or "?")
        end
        print(string.format("  Job %d: AD=%s [%s], CP=%s [%s]%s",
            i, job.adTargetName, marker, job.cpCourseName, courseOk, waitInfo))
    end
end

--------------------------------------------------------
-- Dedicated server: full update rate while a queue runs
--------------------------------------------------------
-- A dedicated server with no player connected runs 5 update loops per second instead of about 58.
-- That is the game's own doing, not the hoster's: its DedicatedServer class has :lowerFramerate()
-- and :raiseFramerate() (MIN_FRAME_LIMIT = 5, MAX_FRAME_LIMIT = 60) and calls both right after the
-- map is loaded, ending on "lower" -- whether or not "pause if empty" is set. On a hosted server
-- the rate follows players joining and leaving; that this also goes through those two calls is
-- likely but was not observed.
--
-- At 5 loops per second Courseplay and AutoDrive keep running, but 4 to 5 times slower, and a
-- spreader empties by time and not by distance, so it wastes its load and has to refill far more
-- often. On a hosted server (2026-11-23) a four-field lime queue took 6 h 52 min instead of
-- about 2 h, which looked like fields being worked twice. Measured on a local dedicated server
-- (2026-11-24): empty 5.0 loops/s; after raiseFramerate() called from a mod 57.8 loops/s.
--
-- So: while any queue is running, the server keeps its full rate; when the last queue ends it
-- gets the game's idle rate back. A player being connected always means full rate -- that part
-- stays the game's business and is never touched here.
--
-- Two mechanisms, because only the first half could be tried out (a second licence would be
-- needed to join the local test server): the game's two switches are wrapped, and independently
-- the loop rate is MEASURED once a second -- slow, nobody connected and a queue running means
-- "raise", however the game got there.
FieldQueue.SERVER_RATE_SLOW = 20   -- loops per second; the idle rate is 5, the full rate about 58
FieldQueue.serverRate = {
    installed  = false,
    idleWanted = false,   -- the game's last word: true after its lowerFramerate, false after raiseFramerate
    held       = false,   -- we are keeping the full rate against the game's wish
    timer      = 0,       -- ms in the current measuring window
    loops      = 0,       -- update loops in it
}

function FieldQueue.anyQueueRunning()
    for _, queue in pairs(FieldQueue.queues) do
        if queue ~= nil and queue.isRunning then return true end
    end
    return false
end

-- Wraps the two switches on the dedicated server's class, so that the game's own calls pass
-- through here. `server` is g_dedicatedServer.
function FieldQueue.installServerRateGuard(server)
    local sr = FieldQueue.serverRate
    if sr.installed or server == nil then return false end

    local mt  = getmetatable(server)
    local cls = (mt ~= nil and type(mt.__index) == "table") and mt.__index or server
    if type(cls.lowerFramerate) ~= "function" or type(cls.raiseFramerate) ~= "function" then
        print("[FieldQueue] Dedicated server: the game's update rate switch was not found - with no player connected, queues will run slowly")
        return false
    end

    sr.installed, sr.server, sr.class = true, server, cls
    sr.lower, sr.raise = cls.lowerFramerate, cls.raiseFramerate
    -- Nobody is connected while the map loads. If the game has already switched down, this is the
    -- truth; if it has not yet, its own calls right after loading set it again.
    sr.idleWanted, sr.held, sr.timer, sr.loops = true, false, 0, 0

    cls.lowerFramerate = function(self, ...)
        sr.idleWanted = true
        if FieldQueue.anyQueueRunning() then
            if not sr.held then
                sr.held = true
                print("[FieldQueue] Dedicated server: no player connected, but a queue is running - keeping the full update rate")
            end
            return
        end
        return sr.lower(self, ...)
    end
    cls.raiseFramerate = function(self, ...)
        sr.idleWanted, sr.held = false, false
        return sr.raise(self, ...)
    end
    return true
end

function FieldQueue.removeServerRateGuard()
    local sr = FieldQueue.serverRate
    if not sr.installed then return end
    sr.class.lowerFramerate, sr.class.raiseFramerate = sr.lower, sr.raise
    sr.installed, sr.held = false, false
end

-- Is no player connected? The dedicated server itself counts as one user (measured: 1 when empty).
-- Falls back to what the game last asked for if the user list cannot be read.
function FieldQueue.serverIsEmpty()
    local ok, users = pcall(function() return g_currentMission.userManager:getNumberOfUsers() end)
    if ok and type(users) == "number" then return users <= 1 end
    return FieldQueue.serverRate.idleWanted
end

-- Every loop, server side; acts once a second. Covers what the wrapped calls cannot: a queue that
-- starts running while the server already idles (restored after a restart), the last queue
-- ending, and the game switching down by some way that does not pass the wrapper.
function FieldQueue.updateServerRate(dt)
    local sr = FieldQueue.serverRate
    if not sr.installed then return end
    sr.loops = sr.loops + 1
    sr.timer = sr.timer + (dt or 0)
    if sr.timer < 1000 then return end
    local rate = sr.loops * 1000 / sr.timer
    sr.loops, sr.timer = 0, 0

    if FieldQueue.anyQueueRunning() then
        if rate < FieldQueue.SERVER_RATE_SLOW and FieldQueue.serverIsEmpty() then
            pcall(sr.raise, sr.server)
            if not sr.held then
                print(string.format("[FieldQueue] Dedicated server: no player connected and a queue is running at %.0f loops/s - switching to the full update rate", rate))
            end
            sr.held = true
        end
    elseif sr.held then
        sr.held = false
        if FieldQueue.serverIsEmpty() then
            pcall(sr.lower, sr.server)
            print("[FieldQueue] Dedicated server: no queue is running any more - back to the idle update rate")
        end
    end
end

--------------------------------------------------------
-- Mod Initialisierung
--------------------------------------------------------

FieldQueueRegister = {}

function FieldQueueRegister:loadMap(name)
    FieldQueue:loadCpCourseFiles()
    if g_currentMission:getIsServer() then
        FieldQueue:loadAdMarkers()
        FieldQueue:ensureSavedQueueDir()
        FieldQueue:loadSavedQueues()
        FieldQueue.syncObject = FieldQueueSync.new(g_server ~= nil, g_client ~= nil)
        FieldQueue.syncObject:register(false)
        if g_dedicatedServer ~= nil then
            local okRate, errRate = pcall(FieldQueue.installServerRateGuard, g_dedicatedServer)
            if not okRate then
                print("[FieldQueue] ERROR: the update rate guard could not be set up: " .. tostring(errRate))
            end
        end
    end

    if g_gui ~= nil then
        g_gui:loadProfiles(Utils.getFilename("gui/guiProfiles.xml", FieldQueue.MOD_DIR))
        -- Saving uses the base-game TextInputDialog (see FieldQueueMapFrame:onClickSaveQueue);
        -- no custom save dialog needs to be loaded here.

        -- The standalone menu is a screen of its own, loaded after the profiles it may rely on.
        -- Guarded: a GUI XML that fails to parse would otherwise take the whole mod down with it,
        -- and everything else in FieldQueue works without this menu.
        local okMenu, errMenu = pcall(FieldQueueMenu.setupGui)
        if not okMenu then
            print("[FieldQueue] ERROR: the FieldQueue menu could not be loaded: " .. tostring(errMenu))
        end
    end

    -- NOTE: the FQ_MENU keybind is NOT registered here. Registering it during loadMap binds it to
    -- whatever input context happens to be active at that moment, and it then never fires during
    -- normal play. It is hooked into PlayerInputComponent instead, at the bottom of this file.

    FieldQueue.vlog("[FieldQueue] Ready!")
end

if g_specializationManager:getSpecializationByName("FieldQueueSpec") == nil then
    g_specializationManager:addSpecialization(
        "FieldQueueSpec",
        "FieldQueueSpec",
        Utils.getFilename("scripts/FieldQueueSpec.lua", g_currentModDirectory),
        nil
    )
end

local FQ_SPEC_NAME = g_currentModName .. ".FieldQueueSpec"

-- Register only on types that can actually be driven by a player/AI (drivable + enterable +
-- motorized, the same filter AutoDrive uses) instead of every vehicle type -- pallets, bales
-- and other non-drivables don't need our listeners or the keybind registration. IMPORTANT:
-- filter only on BASE-GAME spec names; this hook is prepended to TypeManager.validateTypes and
-- may run before CP/AD add their specs, so filtering on e.g. "cpAIWorker" would be load-order
-- fragile. Falls back to registering (old behavior) if the type table shape ever changes.
local function registerToVehicleTypes(typeManager)
    if typeManager.typeName ~= "vehicle" then return end
    for vehicleType, typeDef in pairs(typeManager.types) do
        if typeDef ~= nil and vehicleType ~= "horse" then
            local byName   = typeDef.specializationsByName
            local drivable = byName == nil   -- unknown shape -> keep old include-everything behavior
                or (byName["drivable"] ~= nil and byName["enterable"] ~= nil and byName["motorized"] ~= nil)
            if drivable and (byName == nil or byName[FQ_SPEC_NAME] == nil) then
                g_vehicleTypeManager:addSpecialization(vehicleType, FQ_SPEC_NAME)
            end
        end
    end
    FieldQueue.vlog("[FieldQueue] Specialization registered!")
end

TypeManager.validateTypes = Utils.prependedFunction(TypeManager.validateTypes, registerToVehicleTypes)
AISystem.stopJob = Utils.prependedFunction(AISystem.stopJob, FieldQueue.onAiJobStop)

function FieldQueueRegister:update(dt)
    if FieldQueue.serverRate.installed then
        FieldQueue.updateServerRate(dt)
    end
end

function FieldQueueRegister:deleteMap()
    FieldQueue.removeServerRateGuard()
    if FieldQueue.syncObject ~= nil then
        FieldQueue.syncObject:delete()
        FieldQueue.syncObject = nil
    end
end

addModEventListener(FieldQueueRegister)

-- Global keybind for the standalone menu.
--
-- It has to hang off PlayerInputComponent, not loadMap. An action event registered during loadMap
-- lands in whatever input context is current at that moment and is gone by the time the player is
-- walking around, which is why lAlt+Q did nothing. registerGlobalPlayerActionEvents is the hook
-- the base game provides for exactly this, and it re-runs whenever the player's events are rebuilt
-- (entering and leaving vehicles included). Courseplay binds its own menu the same way.
if PlayerInputComponent ~= nil and PlayerInputComponent.registerGlobalPlayerActionEvents ~= nil then
    local function addFieldQueueActionEvents(self, superFunc, ...)
        superFunc(self, ...)
        if InputAction.FQ_MENU == nil then return end
        local _, eventId = g_inputBinding:registerActionEvent(InputAction.FQ_MENU, FieldQueue,
            FieldQueue.onOpenMenuAction, false, true, false, true)
        if eventId ~= nil then
            -- Keep it off the on-screen help bar; it is a menu opener, not a context action.
            g_inputBinding:setActionEventTextVisibility(eventId, false)
        end
    end
    PlayerInputComponent.registerGlobalPlayerActionEvents = Utils.overwrittenFunction(
        PlayerInputComponent.registerGlobalPlayerActionEvents, addFieldQueueActionEvents)
else
    print("[FieldQueue] WARNING: PlayerInputComponent hook unavailable; " ..
        "the menu keybind will not work. Use the fqMap console command instead.")
end

addConsoleCommand("fqMenu",     "FieldQueue: open the menu",                        "openMenuCmd",   FieldQueue)
addConsoleCommand("fqMap",      "FieldQueue: open the standalone map menu",         "openMapMenuCmd", FieldQueue)
addConsoleCommand("fqDebug",    "FieldQueue: status, markers, courses, jobs",       "debugTest",     FieldQueue)
addConsoleCommand("fqAddCourse","FieldQueue: save the loaded CP course manually",   "addCourseCmd",  FieldQueue)
addConsoleCommand("fqAddJob",   "FieldQueue: add a job <AD destination> <course name>", "addJobCmd",  FieldQueue)
addConsoleCommand("fqStart",    "FieldQueue: start the queue",                      "startQueueCmd", FieldQueue)
addConsoleCommand("fqStop",     "FieldQueue: stop the queue",                       "stopQueueCmd",  FieldQueue)
addConsoleCommand("fqContinue", "FieldQueue: continue from a job (CP running) <jobNr>", "continueQueueCmd", FieldQueue)
addConsoleCommand("fqVerbose",  "FieldQueue: toggle verbose logs",                  "toggleDebugCmd", FieldQueue)
addConsoleCommand("fqClear",    "FieldQueue: clear the queue",                      "clearQueueCmd", FieldQueue)
addConsoleCommand("fqSave",     "FieldQueue: save the queue <name> (e.g. Harvest/Route1)", "saveQueueCmd", FieldQueue)
addConsoleCommand("fqLoad",     "FieldQueue: load a saved queue <name>",            "loadQueueCmd",  FieldQueue)
addConsoleCommand("fqQueues",   "FieldQueue: list saved queues",                    "listQueuesCmd", FieldQueue)

print("[FieldQueue] Mod loaded!")
