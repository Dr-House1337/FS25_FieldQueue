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

-- Combine-unloader mode. The unloader pre-stages at a wait point (set on the harvester's Fieldwork
-- jobs as "Unloader Wait", OUT of AD's unload mode) while the harvester drives to a field, then hands
-- to AD MODE_UNLOAD once it's cutting -- AD owns serving, dumping and the early-call rotation. See
-- FieldQueue:startUnloaderWait / :startUnloaderServe / :holdUnloaders and docs/unloader-rework.md.
FieldQueue.ENABLE_UNLOADER = true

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
-- Combine-unloader start lives in FieldQueue:startUnloaderServe / :startUnloaderWait (defined below,
-- after the AD-leg helpers). The unloader pre-stages at its wait point (MODE_DRIVETO) until the
-- harvester is actually cutting its field, then hands to AD MODE_UNLOAD which owns serving + dumping
-- + the early-call rotation between unloaders. See docs/unloader-rework.md.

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
end

function FieldQueue.readJobFromXml(xmlFile, key)
    local adTargetName = xmlFile:getValue(key .. "#adTargetName")
    if adTargetName == nil or adTargetName == "" then return nil end
    -- nil vehicle: a restored job keeps its stored reverseOnField rather than re-reading whatever
    -- the tractor is doing now.
    return FieldQueue:buildJob(nil, {
        adTargetName   = adTargetName,
        cpCourseName   = xmlFile:getValue(key .. "#cpCourseName", ""),
        reverseOnField = xmlFile:getValue(key .. "#reverseOnField", false),
        adReturnName   = xmlFile:getValue(key .. "#adReturnName", ""),
        adMode         = xmlFile:getValue(key .. "#adMode", 1),
        adSecondName   = xmlFile:getValue(key .. "#adSecondName", ""),
        fillTypeName   = xmlFile:getValue(key .. "#fillTypeName", ""),
        adWaitName     = xmlFile:getValue(key .. "#adWaitName", ""),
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
        table.insert(queue.jobs, self:buildJob(nil, {
            adTargetName   = adName,
            cpCourseName   = cpName,
            reverseOnField = reverse,
            adReturnName   = adReturn,
            adMode         = adMode,
            adSecondName   = adSecond,
            fillTypeName   = fillType,
            adWaitName     = adWait,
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

function FieldQueue:handleError(vehicle, message)
    local queue = self:getOrCreateQueue(vehicle)
    queue.isRunning = false
    queue.state = FieldQueue.STATE.ERROR
    local vehicleName = vehicle:getFullName() or "vehicle"
    g_currentMission:addIngameNotification(
        FSBaseMission.INGAME_NOTIFICATION_CRITICAL,
        string.format("[FieldQueue] %s: %s", vehicleName, message)
    )
    print(string.format("[FieldQueue] ERROR - %s: %s", vehicleName, message))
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
        reverseOnField = reverseOnField,
        -- Which field this came from, when it was built from the map. Nothing in the runner reads
        -- it; it is here so a queue can later be re-resolved from fields rather than marker names.
        fieldKey       = spec.fieldKey,
    }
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
function FieldQueue:startQueueFromJobs(vehicle, jobs)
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
            if course ~= nil and j.fieldKey ~= nil then
                conn:sendEvent(FQCourseSyncEvent.new(vehicle, j.fieldKey, j.courseWidth or 0,
                    course, vehicle.getName ~= nil and vehicle:getName() or "?"))
                sent = sent + 1
            end
        end
        FieldQueue.vlog(string.format("[FieldQueue] Sent %d course(s) to the server, requesting start",
            sent))
        conn:sendEvent(FQStartFromJobsEvent.new(vehicle, jobs))
        return true
    end

    local queue = self:getOrCreateQueue(vehicle)
    if queue.isRunning then
        self:handleError(vehicle, g_i18n:getText("fq_errAlreadyRunning"))
        return false
    end

    queue.jobs = {}
    for _, j in ipairs(jobs) do
        table.insert(queue.jobs, self:buildJob(vehicle, j))
    end
    queue.currentJobIndex = 1
    queue.resumable = false
    queue.state = FieldQueue.STATE.IDLE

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

function FieldQueue:startQueue(vehicle)
    if not g_currentMission:getIsServer() then
        g_client:getServerConnection():sendEvent(FQStartQueueEvent.new(vehicle))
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
    -- Smart Start: if a saved/restored queue was running (resumable), continue from where
    -- it left off; otherwise start fresh from the first job.
    if queue.resumable and queue.currentJobIndex >= 1 and queue.currentJobIndex <= #queue.jobs then
        queue.resumable = false
        queue.isRunning = true
        FieldQueue.vlog(string.format("[FieldQueue] Queue resumed for %s at job %d/%d (%s)",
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
end

function FieldQueue:stopQueue(vehicle)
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
    if vehicle.getIsAIActive ~= nil and vehicle:getIsAIActive() then
        local ok, err = pcall(function()
            vehicle:stopCurrentAIJob(AIMessageSuccessStoppedByUser.new())
        end)
        if not ok then
            FieldQueue.vlog("[FieldQueue] stopCurrentAIJob failed: " .. tostring(err))
        end
    end

    print(string.format("[FieldQueue] Queue stopped for %s (AutoDrive and Courseplay stopped too)",
        vehicle:getFullName() or "vehicle"))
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
    FieldQueue.vlog(string.format("[FieldQueue] Starting job %d/%d: AD=%s, CP=%s",
        queue.currentJobIndex, #queue.jobs, job.adTargetName, job.cpCourseName))

    if self.adMarkers[job.adTargetName] == nil then
        self:handleError(vehicle, string.format(g_i18n:getText("fq_errAdDestNotFound"), job.adTargetName))
        return
    end

    setReverseDriving(vehicle, false)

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
    elseif (job.adMode or 1) == 5 and hasSecondMarker then
        -- Combine-unloader: pre-stage at the wait point until the harvester is actually cutting this
        -- field, then hand to AD MODE_UNLOAD (it owns serving + dumping + early-call rotation).
        if self:harvesterWorkingField(job.adTargetName) then
            self:startUnloaderServe(vehicle, queue, job)
        else
            self:startUnloaderWait(vehicle, queue, job, self:findHarvesterWaitMarker(job.adTargetName))
        end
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

local function advanceAfterFieldCycle(vehicle, queue, job)
    if job ~= nil and job.adReturnName ~= nil and job.adReturnName ~= ""
            and FieldQueue.adMarkers[job.adReturnName] ~= nil then
        FieldQueue.vlog(string.format("[FieldQueue] FIELD_CYCLE done, returning to '%s'...", job.adReturnName))
        startAdLeg(vehicle, job.adReturnName, FieldQueue.STATE.AD_RETURNING, queue)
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

    -- Now that the harvester has actually reached this field, bring its unloader crew over from
    -- the previous field (so they don't arrive first and block the harvester's start waypoint).
    if queue.currentJobIndex > 1 then
        local prevJob = queue.jobs[queue.currentJobIndex - 1]
        if prevJob ~= nil and prevJob.adTargetName ~= nil and prevJob.adTargetName ~= ""
                and job.adTargetName ~= nil and job.adTargetName ~= "" then
            -- Crew relocation now happens when the harvester LEAVES a field (holdUnloaders); the crew
            -- pairs itself once it sees the harvester working the new field (staging poll in
            -- FieldQueueSpec:onUpdate). Nothing to trigger on the harvester's arrival here.
            local _ = prevJob
        end
    end
end

-- Load a CP course onto a vehicle without starting CP. Public so FQLoadCourseEvent can call it on
-- clients for the AD-driven cycle modes; the resulting appendLoadedCpCourse syncs the course to
-- the server via Courseplay's CoursesEvent (see FQLoadCourseEvent / loadCpCourseForCycleMode).
function FieldQueue:loadCpCourse(vehicle, cpCourseName)
    return loadCpCourseForJob(vehicle, cpCourseName)
end

function FieldQueue:startCpForJob(vehicle, cpCourseName, resume, resumeWpIx)
    local q = self.queues[vehicle]
    if q ~= nil then q.cpStartTimer = 0 end  -- reset the "CP failed to start" watchdog
    if not loadCpCourseForJob(vehicle, cpCourseName) then return false end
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

-- Forage-harvest crew: when a harvester finishes a field, redirect or wrap up the
-- combine-unloaders bound to that field marker. nextFieldMarker = the harvester's next
-- field (follow there) or nil (harvest done → final dump + return).
function FieldQueue:notifyUnloaders(fieldMarker, nextFieldMarker, nextWaitMarker)
    if fieldMarker == nil or fieldMarker == "" then return end
    for v, q in pairs(self.queues) do
        if q ~= nil and q.isRunning
                and (q.state == FieldQueue.STATE.UNLOADER_CYCLE or q.state == FieldQueue.STATE.UNLOADER_WAIT) then
            local job = q.jobs[q.currentJobIndex]
            if job ~= nil and (job.adMode or 1) == 5 and job.adTargetName == fieldMarker then
                if nextFieldMarker ~= nil and nextFieldMarker ~= "" then
                    job.adTargetName = nextFieldMarker
                    self:startUnloaderWait(v, q, job, nextWaitMarker)
                else
                    FieldQueue.vlog(string.format("[FieldQueue][UL] %s finish (harvest done on '%s')",
                        v:getFullName() or "vehicle", tostring(fieldMarker)))
                    self:finishUnloaderJob(v)
                end
            end
        end
    end
end

-- When the harvester finishes a field but has more to go, recall its bound combine-unloader to the
-- wait point so it doesn't chase the harvester across the map during the road transit. It re-engages
-- (AD MODE_UNLOAD) once the harvester is actually cutting the next field (onUpdate UNLOADER_WAIT poll).
function FieldQueue:holdUnloaders(fieldMarker, nextFieldMarker, nextWaitMarker)
    if fieldMarker == nil or fieldMarker == "" then return end
    for v, q in pairs(self.queues) do
        if q ~= nil and q.isRunning
                and (q.state == FieldQueue.STATE.UNLOADER_CYCLE or q.state == FieldQueue.STATE.UNLOADER_WAIT) then
            local ujob = q.jobs[q.currentJobIndex]
            if ujob ~= nil and (ujob.adMode or 1) == 5 and ujob.adTargetName == fieldMarker then
                if nextFieldMarker ~= nil and nextFieldMarker ~= "" then
                    -- Re-target our served field and recall to the wait point. A full trailer carries
                    -- its load along; AD dumps it first when we re-engage MODE_UNLOAD at the new field.
                    FieldQueue.vlog(string.format("[FieldQueue][UL] %s recall: '%s' -> '%s' (wait '%s')",
                        v:getFullName() or "vehicle", tostring(fieldMarker), tostring(nextFieldMarker), tostring(nextWaitMarker)))
                    ujob.adTargetName = nextFieldMarker
                    self:startUnloaderWait(v, q, ujob, nextWaitMarker)
                else
                    self:finishUnloaderJob(v)
                end
            end
        end
    end
end

-- True when some FieldQueue harvester (a non-unloader job) is actively working the given field
-- marker right now -- the staging poll uses this to know when the crew should pair to the new field.
function FieldQueue:harvesterWorkingField(fieldMarker)
    if fieldMarker == nil or fieldMarker == "" then return false end
    for _, q in pairs(self.queues) do
        if q ~= nil and q.isRunning and q.state == FieldQueue.STATE.CP_WORKING then
            local hjob = q.jobs[q.currentJobIndex]
            if hjob ~= nil and (hjob.adMode or 1) ~= 5 and hjob.adTargetName == fieldMarker then
                return true
            end
        end
    end
    return false
end

-- The wait point an unloader should pre-stage at for a given field = the wait marker set on the
-- harvester job currently bound to that field. Lets the unloader reuse the harvester's per-field
-- wait spots without its own marker; reusable when the same marker is set on several fields.
function FieldQueue:findHarvesterWaitMarker(fieldMarker)
    if fieldMarker == nil or fieldMarker == "" then return nil end
    -- Find the harvester queue that includes this field (running or NOT -- the player may start the
    -- unloader before the harvester) and return ANY wait marker set on it, so one wait spot set on a
    -- single field is reused for the harvester's whole run.
    for _, q in pairs(self.queues) do
        if q ~= nil and q.jobs ~= nil then
            local servesField, anyWait = false, nil
            for _, hjob in ipairs(q.jobs) do
                if (hjob.adMode or 1) ~= 5 then
                    if hjob.adTargetName == fieldMarker then servesField = true end
                    if anyWait == nil and hjob.adWaitName ~= nil and hjob.adWaitName ~= "" then
                        anyWait = hjob.adWaitName
                    end
                end
            end
            if servesField and anyWait ~= nil then return anyWait end
        end
    end
    return nil
end

-- SERVE: hand the trailer to AD MODE_UNLOAD on the field marker (= the harvester's marker, so AD's
-- harvest manager pairs them) with the dump as the second marker. AD then owns serving, dumping
-- (drive to dump when full, return) and the early-call rotation between unloaders.
function FieldQueue:startUnloaderServe(vehicle, queue, job)
    queue.state               = FieldQueue.STATE.UNLOADER_CYCLE
    queue.adWasActive         = false
    queue.adWaitTime          = 0
    queue.adFinishedNaturally = false
    setReverseDriving(vehicle, false)
    if vehicle.ad ~= nil and vehicle.ad.stateModule ~= nil then
        if vehicle.ad.stateModule.setStartHelper ~= nil then
            vehicle.ad.stateModule:setStartHelper(false)
        end
        vehicle.ad.stateModule:setMode(5)  -- MODE_UNLOAD (combine unloader)
        vehicle.ad.stateModule:setFirstMarkerByName(job.adTargetName)   -- the field (pairs w/ harvester)
        if vehicle.ad.stateModule.setSecondMarkerByName ~= nil then
            vehicle.ad.stateModule:setSecondMarkerByName(job.adSecondName)  -- dump (AD handles dumping)
        end
        vehicle.ad.stateModule:getCurrentMode():start()
    end
    FieldQueue.vlog(string.format("[FieldQueue][UL] %s SERVE -> MODE_UNLOAD on '%s' (dump '%s')",
        vehicle:getFullName() or "vehicle", tostring(job.adTargetName), tostring(job.adSecondName)))
    self:broadcastQueueState(vehicle)
end

-- WAIT: pre-stage the trailer at its wait point with a plain MODE_DRIVETO leg, OUT of MODE_UNLOAD so
-- AD's CombineUnloaderMode can't drive an idle trailer onto the crop. First release it from the
-- harvest manager (abort + mode reset) so it isn't paired while parked. onUpdate(UNLOADER_WAIT) re-
-- engages SERVE once the harvester is actually cutting job.adTargetName. With no wait point it just
-- stops in place. State stays UNLOADER_WAIT the whole time (driving to the wait point + parked).
function FieldQueue:startUnloaderWait(vehicle, queue, job, waitMarker)
    queue.state               = FieldQueue.STATE.UNLOADER_WAIT
    queue.adWasActive         = false
    queue.adWaitTime          = 0
    queue.adFinishedNaturally = false
    setReverseDriving(vehicle, false)
    if vehicle.ad ~= nil and vehicle.ad.taskModule ~= nil and vehicle.ad.taskModule.abortCurrentTask ~= nil then
        vehicle.ad.taskModule:abortCurrentTask()
    end
    local unloadMode = vehicle.ad ~= nil and vehicle.ad.modes ~= nil and vehicle.ad.modes[5] or nil
    if unloadMode ~= nil and unloadMode.reset ~= nil then
        unloadMode:reset()   -- unregister from the harvest manager so we don't get paired while parked
    end
    if vehicle.ad ~= nil and vehicle.ad.stateModule ~= nil and vehicle.ad.stateModule.setStartHelper ~= nil then
        vehicle.ad.stateModule:setStartHelper(false)
    end

    local hasWait = waitMarker ~= nil and waitMarker ~= "" and self.adMarkers[waitMarker] ~= nil
    if hasWait then
        FieldQueue.vlog(string.format("[FieldQueue][UL] %s WAIT -> drive to wait point '%s' (will serve '%s')",
            vehicle:getFullName() or "vehicle", tostring(waitMarker), tostring(job.adTargetName)))
        -- Leave the field via AD's exit pathfinder when still on it; plain drive leg otherwise.
        if not startExitAndDriveLeg(vehicle, job.adTargetName, waitMarker, FieldQueue.STATE.UNLOADER_WAIT, queue) then
            startAdLeg(vehicle, waitMarker, FieldQueue.STATE.UNLOADER_WAIT, queue)
        end
    else
        -- No wait point anywhere -> drive straight to the field marker with a plain MODE_DRIVETO leg
        -- (still NOT unload mode, so we park at the field entry without chasing). onUpdate(UNLOADER_WAIT)
        -- engages SERVE once the harvester is cutting. Better than parking where Start was pressed.
        FieldQueue.vlog(string.format("[FieldQueue][UL] %s WAIT -> no wait point, drive to field '%s'",
            vehicle:getFullName() or "vehicle", tostring(job.adTargetName)))
        startAdLeg(vehicle, job.adTargetName, FieldQueue.STATE.UNLOADER_WAIT, queue)
    end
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
    end
    FieldQueue.vlog(string.format("[FieldQueue][SUP] %s RUN -> source '%s' -> field '%s'",
        vehicle:getFullName() or "vehicle", tostring(job.adSecondName), tostring(job.adTargetName)))
    self:broadcastQueueState(vehicle)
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
        local job = (q ~= nil and q.jobs ~= nil) and q.jobs[q.currentJobIndex] or nil
        if q ~= nil then
            if sup.ad ~= nil and sup.ad.taskModule ~= nil and sup.ad.taskModule.abortCurrentTask ~= nil then
                sup.ad.taskModule:abortCurrentTask()
            end
            if job ~= nil and job.adReturnName ~= nil and job.adReturnName ~= ""
                    and self.adMarkers[job.adReturnName] ~= nil then
                FieldQueue.vlog(string.format("[FieldQueue][SUP] %s END -> return to '%s'",
                    sup:getFullName() or "vehicle", tostring(job.adReturnName)))
                startAdLeg(sup, job.adReturnName, FieldQueue.STATE.SUPPLY_RETURNING, q)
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
    local hasDump = job.adSecondName ~= nil and job.adSecondName ~= ""
                    and self.adMarkers[job.adSecondName] ~= nil
    FieldQueue.vlog(string.format("[FieldQueue] Unloader %s: harvest done, fill=%.0f%%",
        vehicle:getFullName() or "vehicle", getVehicleFillRatio(vehicle) * 100))
    -- Abort the active MODE_UNLOAD chase task before switching modes (same crash-safety as
    -- retarget): the final-dump (mode 3) / return (mode 1) leg starts cleanly afterwards.
    if vehicle.ad ~= nil and vehicle.ad.taskModule ~= nil
            and vehicle.ad.taskModule.abortCurrentTask ~= nil then
        vehicle.ad.taskModule:abortCurrentTask()
    end
    if hasDump and getVehicleFillRatio(vehicle) > FieldQueue.FINAL_UNLOAD_MIN_FILL then
        -- Reuse the forage final-unload path (mode 3 dump → return/next via FIELD_CYCLE poll),
        -- preceded by a field-exit when still on the field.
        startDumpRun(vehicle, queue, job)
    else
        advanceAfterFieldCycle(vehicle, queue, job)
    end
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
        -- the job, which would re-work a completed field.
        if job.adReturnName ~= nil and job.adReturnName ~= "" and self.adMarkers[job.adReturnName] ~= nil then
            startAdLeg(vehicle, job.adReturnName, FieldQueue.STATE.AD_RETURNING, queue)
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

    -- Forage-harvest crew: when the harvester finishes its LAST field, wrap up the unloaders
    -- (final dump + return). Relocation to the *next* field is NOT done here — it would send the
    -- crew racing to the next field before the harvester arrives and block its start waypoint.
    -- Instead the crew is moved once the harvester actually reaches the next field (onAdFinished).
    if job ~= nil and job.adTargetName ~= nil and job.adTargetName ~= "" then
        if queue.jobs[queue.currentJobIndex + 1] == nil then
            self:notifyUnloaders(job.adTargetName, nil)       -- last field: final dump + return
        else
            -- more fields: hold crew (or dump-then-relocate if mostly full) until harvester arrives
            local nextJob = queue.jobs[queue.currentJobIndex + 1]
            self:holdUnloaders(job.adTargetName, nextJob ~= nil and nextJob.adTargetName or nil,
                nextJob ~= nil and nextJob.adWaitName or nil)
        end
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

    -- CP_WORKING / FERTILIZE_CYCLE completion: return leg or next job
    if job ~= nil and job.adReturnName ~= nil and job.adReturnName ~= "" and self.adMarkers[job.adReturnName] ~= nil then
        FieldQueue.vlog(string.format("[FieldQueue] CP done, starting return to '%s'...", job.adReturnName))
        -- Leave the field via AD's field-exit pathfinder (honors exitField); plain leg as fallback.
        if not startExitAndDriveLeg(vehicle, job.adTargetName, job.adReturnName, FieldQueue.STATE.AD_RETURNING, queue) then
            startAdLeg(vehicle, job.adReturnName, FieldQueue.STATE.AD_RETURNING, queue)
        end
    else
        FieldQueue.vlog(string.format("[FieldQueue] CP done, starting next job (%d -> %d of %d)...",
            queue.currentJobIndex, queue.currentJobIndex + 1, #queue.jobs))
        queue.currentJobIndex = queue.currentJobIndex + 1
        queue.state = FieldQueue.STATE.IDLE
        self:processNextJob(vehicle)
    end
end

--------------------------------------------------------
-- Broadcast helpers
--------------------------------------------------------

function FieldQueue:broadcastQueueState(vehicle)
    local frame = FieldQueuePDAFrame.instance
    if frame ~= nil and self:getEnteredVehicle() == vehicle then
        frame:refreshJobList()
    end
    if g_server ~= nil then
        g_server:broadcastEvent(FQQueueUpdateEvent.new(vehicle, self.queues[vehicle]))
    end
end

function FieldQueue:broadcastSavedQueues()
    local frame = FieldQueuePDAFrame.instance
    if frame ~= nil then
        frame:refreshSavedQueueList()
    end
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
    queue.jobs = {}
    queue.currentJobIndex = 1
    queue.state = FieldQueue.STATE.IDLE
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
    if FieldQueuePDAFrame.instance ~= nil then
        FieldQueuePDAFrame.show()
    else
        print("[FieldQueue] GUI not loaded!")
    end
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
    print(string.format("[FieldQueue] Queue: %d jobs, job %d/%d, status=%s",
        #queue.jobs, queue.currentJobIndex, #queue.jobs, queue.state))
    for i, job in ipairs(queue.jobs) do
        local marker  = self.adMarkers[job.adTargetName] and "OK" or "?"
        local courseOk = (self.cpCourseFiles[job.cpCourseName] or self.courses[job.cpCourseName]) and "OK" or "MISSING"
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
    end

    if g_gui ~= nil then
        g_gui:loadProfiles(Utils.getFilename("gui/guiProfiles.xml", FieldQueue.MOD_DIR))
        -- Saving uses the base-game TextInputDialog (see FieldQueuePDAFrame:onClickSaveQueue);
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

function FieldQueueRegister:deleteMap()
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
