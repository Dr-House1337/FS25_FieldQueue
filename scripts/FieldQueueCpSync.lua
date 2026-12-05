-- FieldQueueCpSync.lua
--
-- Courseplay's own saved courses and FieldQueue's course library, kept in step.
--
-- WHAT A PLAYER SEES
--   The courses they saved in Courseplay's course manager ("Feld 045/24m") are offered on the map
--   page for the field they lie on, in Courseplay's own folders. The courses FieldQueue generates
--   show up in Courseplay too, in a folder of their own, "FieldQueue".
--
-- SINGLE PLAYER: always in step
--   Courseplay's folder for this map IS the source. Its courses are indexed into the library as
--   "cp:<path>" entries every time the menu opens (and once after loading), and FieldQueue's
--   generated courses are written into <that folder>/FieldQueue. Nothing of Courseplay's is copied
--   into the savegame: the files are there on every load.
--
-- MULTIPLAYER: on request, because every transfer is traffic
--   Courseplay keeps its courses per machine, so a dedicated server has none -- which is why the
--   library exists at all (see FieldQueueCourses.lua). Two buttons on the courses page move files:
--     Upload    the player's Courseplay folder -> <savegame>/FieldQueue_CpCourses on the server,
--               only what the server does not have in exactly that form.
--     Download  the server's courses -> the player's Courseplay folder, the generated ones into
--               "FieldQueue"; a course the player has in another form is asked about.
--   What the server holds there is in the savegame, so it drives queues when the player who
--   uploaded it has long gone.
--
-- FILES ARE MOVED AS TEXT, NOT AS COURSES
--   A course sent through Courseplay's own stream format loses precision (float32) and is rounded
--   again when it is written, so the same course would look different on every machine and every
--   download would be a "conflict". Files are therefore moved as their XML text and compared by a
--   hash of that text in one normal form (the engine's own serialisation), which is the same on
--   every machine for the same course.

FieldQueueCpSync = {}

FieldQueueCpSync.FQ_FOLDER        = "FieldQueue"            -- our folder inside Courseplay's
FieldQueueCpSync.SERVER_FOLDER    = "FieldQueue_CpCourses"  -- inside the savegame, server side
FieldQueueCpSync.COURSE_KEY       = "Courses.Course(0)"     -- Courseplay's file layout
FieldQueueCpSync.CHUNK_BYTES      = 16000                   -- per network event
FieldQueueCpSync.EVENTS_PER_FRAME = 2                       -- send rate of a transfer
FieldQueueCpSync.SAMPLES          = 60                      -- waypoints looked at to find the field
FieldQueueCpSync.MIN_SHARE        = 0.5                     -- of them that must lie on that field
FieldQueueCpSync.MAX_DEPTH        = 8                       -- folder levels followed

FieldQueueCpSync.outbox   = {}    -- { conn = connection|nil (nil: to the server), event = ... }
FieldQueueCpSync.incoming = {}    -- [connection or "server"][path] = { parts, got, chunks, ... }
FieldQueueCpSync.transfer = nil   -- this machine's running upload or download, for the GUI
FieldQueueCpSync.listener = nil   -- function(text, done), set by the courses page while it is open

local function i18n(key, fallback)
    return (g_i18n ~= nil and g_i18n:hasText(key)) and g_i18n:getText(key) or fallback
end

-- done: the transfer is over (the page then rebuilds its list); progress lines only set the text.
local function tell(text, done)
    if FieldQueueCpSync.listener ~= nil then
        pcall(FieldQueueCpSync.listener, text, done == true)
    end
    FieldQueue.vlog("[FieldQueue] " .. tostring(text))
end

--------------------------------------------------------
-- Where things are
--------------------------------------------------------

function FieldQueueCpSync.isMultiplayer()
    local m = g_currentMission
    if m == nil then return false end
    local info = m.missionDynamicInfo
    return info ~= nil and info.isMultiplayer == true
end

-- Courseplay's folder for this map on THIS machine. Courseplay's course manager always stores
-- under "Singleplayer", in multiplayer games too (FileSystem:fixCourseStorageRoot).
function FieldQueueCpSync.localRoot()
    local m = g_currentMission
    if m == nil or m.missionInfo == nil or m.missionInfo.mapId == nil then return nil end
    return getUserProfileAppPath() .. "modSettings/FS25_Courseplay/Courses/"
        .. tostring(m.missionInfo.mapId) .. "/Singleplayer"
end

-- The server's copy of uploaded courses, in the savegame. nil for a game never saved yet.
function FieldQueueCpSync.serverRoot()
    local m = g_currentMission
    local dir = m ~= nil and m.missionInfo ~= nil and m.missionInfo.savegameDirectory or nil
    if dir == nil or dir == "" then return nil end
    return dir .. "/" .. FieldQueueCpSync.SERVER_FOLDER
end

-- Where the library's "cp:" entries come from on this machine: Courseplay's folder in single
-- player, the savegame copy on a multiplayer server, nothing on a client (it has the catalogue).
function FieldQueueCpSync.libraryRoot()
    if not FieldQueueCpSync.isMultiplayer() then return FieldQueueCpSync.localRoot() end
    if g_currentMission ~= nil and g_currentMission:getIsServer() then
        return FieldQueueCpSync.serverRoot()
    end
    return nil
end

-- A relative course path we are willing to create: Courseplay's "folder/name" shape and nothing
-- that could leave the folder it is written into. Paths arrive over the network, so this is
-- what stops one machine writing anywhere on another's disk.
function FieldQueueCpSync.safePath(path)
    if type(path) ~= "string" or path == "" or #path > 240 then return false end
    if path:find("\\", 1, true) or path:find(":", 1, true) or path:sub(1, 1) == "/" then
        return false
    end
    local depth = 0
    for segment in (path .. "/"):gmatch("([^/]*)/") do
        if segment == "" or segment == "." or segment == ".." then return false end
        if segment:find("[%c<>|%*%?\"]") then return false end
        depth = depth + 1
    end
    return depth <= FieldQueueCpSync.MAX_DEPTH
end

function FieldQueueCpSync.inFqFolder(path)
    local prefix = FieldQueueCpSync.FQ_FOLDER .. "/"
    return type(path) == "string" and path:sub(1, #prefix) == prefix
end

--------------------------------------------------------
-- Files
--------------------------------------------------------

-- Every file under root as { path = "Feld 045/24m", file = absolute }, sorted by path. skipFq
-- leaves out our own folder: those files mirror library entries and are not Courseplay's.
function FieldQueueCpSync.listFiles(root, skipFq)
    local out = {}
    if root == nil then return out end
    local function scan(dir, prefix, depth)
        if depth > FieldQueueCpSync.MAX_DEPTH then return end
        local scanner = { files = {}, dirs = {} }
        function scanner:onEntry(name, isDirectory)
            if name == nil or name == "" or name:sub(1, 1) == "." then return end
            if isDirectory then table.insert(self.dirs, name) else table.insert(self.files, name) end
        end
        if not pcall(getFiles, dir, "onEntry", scanner) then return end
        for _, name in ipairs(scanner.files) do
            table.insert(out, { path = prefix == "" and name or (prefix .. "/" .. name),
                                file = dir .. "/" .. name })
        end
        for _, name in ipairs(scanner.dirs) do
            if not (skipFq and prefix == "" and name == FieldQueueCpSync.FQ_FOLDER) then
                scan(dir .. "/" .. name, prefix == "" and name or (prefix .. "/" .. name), depth + 1)
            end
        end
    end
    scan(root, "", 0)
    table.sort(out, function(a, b) return a.path < b.path end)
    return out
end

-- How many <wp> a course element has, without reading them all.
local function countWaypoints(xml, base)
    local function has(i) return hasXMLProperty(xml, string.format("%s.wp(%d)", base, i)) end
    if not has(0) then return 0 end
    local lo, hi = 0, 1
    while has(hi) do
        lo, hi = hi, hi * 2
        if hi > 1048576 then return lo + 1 end
    end
    while hi - lo > 1 do
        local mid = math.floor((lo + hi) / 2)
        if has(mid) then lo = mid else hi = mid end
    end
    return lo + 1
end

local function parsePosition(s)
    if type(s) ~= "string" then return nil end
    local x, _, z = s:match("^%s*(%S+)%s+(%S+)%s+(%S+)")
    x, z = tonumber(x), tonumber(z)
    if x == nil or z == nil then return nil end
    return x, z
end

-- What a course file is, cheaply: its width, a sample of its waypoints (to find the field) and a
-- signature that changes when the file does. Courses for several vehicles keep their waypoints
-- per lane; the first lane stands for the lot. nil for anything that is not a Courseplay course.
function FieldQueueCpSync.readHeader(file)
    local okLoad, xml = pcall(loadXMLFile, "fqCpHeader", file)
    if not okLoad or xml == nil or xml == 0 then return nil end
    local info = nil
    pcall(function()
        local base = FieldQueueCpSync.COURSE_KEY
        if not hasXMLProperty(xml, base) then return end
        local width = getXMLFloat(xml, base .. "#workWidth")
        if width == nil or width <= 0 then return end
        local wpBase = base
        if not hasXMLProperty(xml, base .. ".wp(0)") then
            wpBase = base .. ".multiVehicleData.waypoints(0)"
        end
        local n = countWaypoints(xml, wpBase)
        if n == 0 then return end
        local first = getXMLString(xml, wpBase .. ".wp(0)#position") or ""
        local last  = getXMLString(xml, string.format("%s.wp(%d)#position", wpBase, n - 1)) or ""
        local samples = {}
        local count = math.min(n, FieldQueueCpSync.SAMPLES)
        for i = 0, count - 1 do
            local ix = count > 1 and math.floor(i * (n - 1) / (count - 1) + 0.5) or 0
            local x, z = parsePosition(getXMLString(xml, string.format("%s.wp(%d)#position", wpBase, ix)))
            if x ~= nil then table.insert(samples, { x = x, z = z }) end
        end
        info = {
            workWidth = width,
            count     = n,
            samples   = samples,
            name      = getXMLString(xml, base .. "#name"),
            sig       = string.format("%.2f|%d|%s|%s", width, n, first, last),
        }
    end)
    delete(xml)
    return info
end

-- The engine's own serialisation of an XML text: the one form every machine agrees on.
function FieldQueueCpSync.normalize(text)
    if type(text) ~= "string" or text == "" then return nil end
    local okLoad, h = pcall(loadXMLFileFromMemory, "fqCpNorm", text)
    if not okLoad or h == nil or h == 0 then return nil end
    local okSave, out = pcall(saveXMLFileToMemory, h)
    delete(h)
    if not okSave or type(out) ~= "string" or out == "" then return nil end
    return out
end

-- A course file's text in normal form, or nil.
function FieldQueueCpSync.fileText(file)
    local okLoad, h = pcall(loadXMLFile, "fqCpText", file)
    if not okLoad or h == nil or h == 0 then return nil end
    local okSave, raw = pcall(saveXMLFileToMemory, h)
    delete(h)
    if not okSave then return nil end
    return FieldQueueCpSync.normalize(raw)
end

function FieldQueueCpSync.hash(text)
    if type(text) ~= "string" then return "" end
    if getMD5 ~= nil then
        local ok, h = pcall(getMD5, text)
        if ok and type(h) == "string" and h ~= "" then return h end
    end
    -- Without the engine's MD5: two running sums over the bytes and the length. Only ever
    -- compared with hashes made the same way.
    local a, b = 1, 0
    for i = 1, #text, 4096 do
        for _, c in ipairs({ string.byte(text, i, math.min(i + 4095, #text)) }) do
            a = (a + c) % 2147483629
            b = (b + a) % 2147483629
        end
    end
    return string.format("%d:%x:%x", #text, a, b)
end

-- Every folder of an absolute path, outermost first. createFolder makes one level and is
-- harmless on one that exists.
local function makeFolders(dir)
    local acc = nil
    for segment in dir:gmatch("[^/]+") do
        acc = acc == nil and segment or (acc .. "/" .. segment)
        if not acc:match("^%a:$") then pcall(createFolder, acc) end
    end
end

-- Write an XML text as root/path, making the folders on the way. The text goes through the
-- engine's parser, so what lands on disk is its normal form.
function FieldQueueCpSync.writeText(root, path, text)
    if root == nil or not FieldQueueCpSync.safePath(path) or type(text) ~= "string" then
        return false
    end
    local file = root .. "/" .. path
    local dir = file:match("^(.*)/[^/]+$")
    if dir ~= nil then makeFolders(dir) end
    local okLoad, h = pcall(loadXMLFileFromMemory, "fqCpWrite", text)
    if not okLoad or h == nil or h == 0 then return false end
    local okSave, saved = pcall(saveXMLFileTo, h, file)
    delete(h)
    return okSave and saved ~= false
end

--------------------------------------------------------
-- Courses
--------------------------------------------------------

-- The field a course lies on: the one most sampled waypoints fall in, if that is at least half of
-- them. A course that crosses a road between two fields is not on either.
function FieldQueueCpSync.assignField(samples, vehicle)
    if samples == nil or #samples == 0 then return nil end
    local hits, best, bestN = {}, nil, 0
    for _, p in ipairs(samples) do
        local f = FieldQueueFields:getFieldAtWorldPosition(p.x, p.z, vehicle)
        if f ~= nil then
            hits[f.key] = (hits[f.key] or 0) + 1
            if hits[f.key] > bestN then best, bestN = f.key, hits[f.key] end
        end
    end
    if best ~= nil and bestN >= #samples * FieldQueueCpSync.MIN_SHARE then return best end
    return nil
end

-- A Courseplay course object from a file, named like the file (as Courseplay names it when it
-- loads one). Needs Courseplay's environment for its schema and Course class.
function FieldQueueCpSync.loadCourse(file, path, vehicle)
    local env = FieldQueueFields.getCpEnv(vehicle)
    if env == nil or env.Course == nil or env.Course.createFromXml == nil
            or env.CpCourseManager == nil or env.CpCourseManager.xmlSchema == nil then
        return nil, "Courseplay not reachable"
    end
    local xml = XMLFile.load("fqCpCourse", file, env.CpCourseManager.xmlSchema)
    if xml == nil then return nil, "file could not be read" end
    local ok, course = pcall(function()
        return env.Course.createFromXml(nil, xml, FieldQueueCpSync.COURSE_KEY)
    end)
    xml:delete()
    if not ok or course == nil then return nil, "not a Courseplay course" end
    local name = type(path) == "string" and path:match("([^/]+)$") or nil
    if name ~= nil then
        if course.setName ~= nil then pcall(course.setName, course, name) else course.name = name end
    end
    return course
end

-- The field a Courseplay course belongs to and every field it works. It belongs to the field at
-- least half its sampled waypoints lie on (assignField), else simply the one most lie on (three
-- merged fields). Which others it works is the rule in FieldQueueCourses ("Merged fields"), which
-- needs the whole course: it is read only when the samples touch more than one field at all.
-- Returns fieldKey, covers, and the course when it was read.
function FieldQueueCpSync.placeCourse(samples, vehicle, readCourse, workWidth)
    local hits, best, bestN, touched = {}, nil, 0, 0
    for _, p in ipairs(samples or {}) do
        local f = FieldQueueFields:getFieldAtWorldPosition(p.x, p.z, vehicle)
        if f ~= nil then
            if hits[f.key] == nil then touched = touched + 1 end
            hits[f.key] = (hits[f.key] or 0) + 1
            if hits[f.key] > bestN then best, bestN = f.key, hits[f.key] end
        end
    end
    local fieldKey = FieldQueueCpSync.assignField(samples, vehicle) or best
    if fieldKey == nil then return nil, {}, nil end
    if touched <= 1 or readCourse == nil then return fieldKey, { fieldKey }, nil end
    local course = readCourse()
    if course == nil then return fieldKey, { fieldKey }, nil end
    return fieldKey, FieldQueueCourses.coveredFields(fieldKey, course, workWidth, vehicle), course
end

-- A library entry for a Courseplay course file.
function FieldQueueCpSync.makeEntry(path, file, header, withHash, vehicle, who)
    local fieldKey, covers, course = FieldQueueCpSync.placeCourse(header.samples, vehicle,
        function() return (FieldQueueCpSync.loadCourse(file, path, vehicle)) end, header.workWidth)
    return {
        course      = course,   -- when it had to be read to place it; otherwise read on first use
        libKey      = FieldQueueCourses.cpKey(path),
        path        = path,
        file        = file,
        fieldKey    = fieldKey,
        covers      = covers,
        workWidth   = header.workWidth,
        origin      = "courseplay",
        vehicleName = who or "Courseplay",
        windrower   = false,
        savedDay    = g_currentMission ~= nil and g_currentMission.environment ~= nil
                      and g_currentMission.environment.currentDay or 0,
        waypoints   = header.count,
        fileSig     = header.sig,
        hash        = withHash and FieldQueueCpSync.hash(FieldQueueCpSync.fileText(file)) or nil,
    }
end

-- Bring the library's "cp:" entries in line with the files under root: new and changed files are
-- (re)read, vanished ones dropped. A course whose field could not be told yet (a custom field not
-- loaded at the time) is tried again. Bodies are read only when a course is driven or looked at.
function FieldQueueCpSync:indexRoot(root, withHash, vehicle)
    local lib = FieldQueueCourses.library
    local seen, changed = {}, false
    for _, f in ipairs(self.listFiles(root, true)) do
        local key = FieldQueueCourses.cpKey(f.path)
        local header = self.readHeader(f.file)
        local entry = lib[key]
        if header ~= nil then
            seen[key] = true
            if entry == nil or entry.fileSig ~= header.sig or entry.file ~= f.file then
                local fresh = self.makeEntry(f.path, f.file, header, withHash, vehicle,
                    entry ~= nil and entry.vehicleName or nil)
                lib[key] = fresh
                changed = true
            else
                if entry.fieldKey == nil then
                    local fk, covers, course = self.placeCourse(header.samples, vehicle,
                        function() return (self.loadCourse(f.file, f.path, vehicle)) end, header.workWidth)
                    if fk ~= nil then
                        entry.fieldKey, entry.covers = fk, covers
                        entry.course = entry.course or course
                        changed = true
                    end
                end
                if withHash and (entry.hash == nil or entry.hash == "") then
                    entry.hash = self.hash(self.fileText(f.file))
                    changed = true
                end
            end
        end
    end
    for key, e in pairs(lib) do
        if e.origin == "courseplay" and not seen[key] then
            lib[key] = nil
            changed = true
        end
    end
    return changed
end

--------------------------------------------------------
-- FieldQueue's own courses, as Courseplay files
--------------------------------------------------------

-- "Feld 45 6,0m": what a generated course is called in Courseplay's "FieldQueue" folder.
function FieldQueueCpSync.exportName(entry)
    if entry == nil or entry.fieldKey == nil or entry.workWidth == nil then return nil end
    local f = FieldQueueFields:getField(entry.fieldKey, nil)
    local label
    if f == nil then
        label = tostring(entry.fieldKey):gsub("^%a+:", "")
    elseif f.kind == "game" then
        label = string.format(i18n("fq_cpExportField", "Field %s"), tostring(f.name))
    else
        label = tostring(f.name)
    end
    local width = string.format("%.1f", entry.workWidth)
    if g_i18n ~= nil and g_i18n.getDecimalSeparator ~= nil then
        local ok, sep = pcall(g_i18n.getDecimalSeparator, g_i18n)
        if ok and type(sep) == "string" and sep ~= "" then width = width:gsub("%.", sep) end
    end
    local name = string.format("%s %sm", label, width)
    return (name:gsub("[/\\:%*%?\"<>|%c]", "_"))
end

function FieldQueueCpSync.exportPath(entry)
    local name = FieldQueueCpSync.exportName(entry)
    if name == nil then return nil end
    return FieldQueueCpSync.FQ_FOLDER .. "/" .. name
end

local function tempFile()
    return getUserProfileAppPath() .. "modSettings/FieldQueue_export.tmp"
end

-- A course as the text of a Courseplay course file, in normal form.
function FieldQueueCpSync.courseText(course, name)
    if course == nil then return nil end
    local env = FieldQueueFields.getCpEnv(nil)
    if env == nil or env.CpCourseManager == nil or env.CpCourseManager.xmlSchema == nil then return nil end
    local tmp = tempFile()
    local xml = XMLFile.create("fqCpExport", tmp, "Courses", env.CpCourseManager.xmlSchema)
    if xml == nil then return nil end
    local text = nil
    local ok = pcall(function()
        if course.name == nil or course.name == "" then course.name = name end
        course:saveToXml(xml, FieldQueueCpSync.COURSE_KEY)
        if name ~= nil then xml:setValue(FieldQueueCpSync.COURSE_KEY .. "#name", name) end
    end)
    if ok then
        if xml.handle ~= nil then
            local okMem, t = pcall(saveXMLFileToMemory, xml.handle)
            if okMem and type(t) == "string" then text = t end
        end
        if text == nil then
            -- No handle on this XMLFile: through a temporary file instead.
            xml:save()
            local okLoad, h = pcall(loadXMLFile, "fqCpExportTmp", tmp)
            if okLoad and h ~= nil and h ~= 0 then
                local okMem, t = pcall(saveXMLFileToMemory, h)
                if okMem and type(t) == "string" then text = t end
                delete(h)
            end
            pcall(deleteFile, tmp)
        end
    end
    xml:delete()
    return FieldQueueCpSync.normalize(text)
end

-- Single player: write a generated course into Courseplay's folder.
function FieldQueueCpSync:exportLocal(entry)
    local root = self.localRoot()
    if root == nil or entry == nil or entry.course == nil then return false end
    local path = self.exportPath(entry)
    if path == nil then return false end
    local text = self.courseText(entry.course, path:match("([^/]+)$"))
    if text == nil then return false end
    if not self.writeText(root, path, text) then return false end
    entry.exportPath = path
    entry.exportHash = self.hash(text)
    return true
end

-- Multiplayer server: the hash a generated course has as a Courseplay file, so a client can tell
-- whether its copy in "FieldQueue" is current without downloading it.
function FieldQueueCpSync:prepareExport(entry)
    if entry == nil or entry.course == nil or entry.origin == "courseplay" then return end
    local path = self.exportPath(entry)
    if path == nil then return end
    local text = self.courseText(entry.course, path:match("([^/]+)$"))
    entry.exportPath = path
    entry.exportHash = text ~= nil and self.hash(text) or ""
end

--------------------------------------------------------
-- Library hooks (called by FieldQueueCourses)
--------------------------------------------------------

function FieldQueueCpSync:onStored(entry)
    if entry == nil or entry.origin == "courseplay" then return end
    if g_currentMission == nil or not g_currentMission:getIsServer() then return end
    if self.isMultiplayer() then
        self:prepareExport(entry)
    else
        self:exportLocal(entry)
    end
end

function FieldQueueCpSync:onRemoved(entry)
    if entry == nil or g_currentMission == nil or not g_currentMission:getIsServer() then return end
    if entry.origin == "courseplay" then
        -- The server's copy of an uploaded course. In single player the file is the player's own
        -- in Courseplay's folder and is never deleted from here.
        if self.isMultiplayer() and entry.file ~= nil then pcall(deleteFile, entry.file) end
    elseif not self.isMultiplayer() and entry.exportPath ~= nil then
        local root = self.localRoot()
        if root ~= nil then pcall(deleteFile, root .. "/" .. entry.exportPath) end
    end
end

-- When the game is saved (multiplayer server): every uploaded course is in this savegame's
-- folder. They are written there as they arrive; this covers a save into another directory (the
-- first save of a new game, "save as") and anything that happened to the folder in between, the
-- same way the library store is written at this moment.
function FieldQueueCpSync:onSave(missionInfo)
    if not self.isMultiplayer() or g_currentMission == nil or not g_currentMission:getIsServer() then return end
    local dir = missionInfo ~= nil and missionInfo.savegameDirectory or nil
    if dir == nil or dir == "" then return end
    local root = dir .. "/" .. self.SERVER_FOLDER
    for _, e in pairs(FieldQueueCourses.library) do
        if e.origin == "courseplay" and e.path ~= nil and e.file ~= nil then
            local target = root .. "/" .. e.path
            if target ~= e.file or not fileExists(target) then
                local text = fileExists(e.file) and self.fileText(e.file) or nil
                if text ~= nil and self.writeText(root, e.path, text) then e.file = target end
            end
        end
    end
end

-- After the library has been read from the savegame (or found empty).
function FieldQueueCpSync:afterLibraryLoad()
    if g_currentMission == nil or not g_currentMission:getIsServer() then return end
    if self.isMultiplayer() then
        local root = self.serverRoot()
        if root ~= nil then self:indexRoot(root, true, nil) end
        for _, e in pairs(FieldQueueCourses.library) do
            if e.origin ~= "courseplay" then self:prepareExport(e) end
        end
        FieldQueueCourses:changed(nil)
    else
        self:syncSingleplayer(nil)
    end
end

-- Single player, every time the menu opens: Courseplay's folder in, our courses out.
function FieldQueueCpSync:syncSingleplayer(vehicle)
    if self.isMultiplayer() then return false end
    local root = self.localRoot()
    if root == nil then return false end
    local changed = self:indexRoot(root, false, vehicle)
    for _, e in pairs(FieldQueueCourses.library) do
        if e.origin ~= "courseplay" and e.course ~= nil then
            if e.exportPath == nil or not fileExists(root .. "/" .. e.exportPath) then
                self:exportLocal(e)
            end
        end
    end
    return changed
end

--------------------------------------------------------
-- Upload (multiplayer)
--------------------------------------------------------

local function nicknameOf(connection)
    local um = g_currentMission ~= nil and g_currentMission.userManager or nil
    if um == nil then return "?" end
    local ok, name = pcall(function()
        local user
        if connection ~= nil then
            user = um:getUserByConnection(connection)
        else
            user = um:getUserByUserId(g_currentMission.playerUserId)
        end
        return user ~= nil and user:getNickname() or nil
    end)
    return (ok and name ~= nil) and name or "?"
end

-- What an upload would send: every course in this player's Courseplay folder (not our own
-- folder) that the server does not hold in exactly this form. Returns the list and how many are
-- the same already.
function FieldQueueCpSync:planUpload(vehicle)
    local have = {}
    for _, e in pairs(FieldQueueCourses.library) do
        if e.origin == "courseplay" and e.path ~= nil then have[e.path] = e.hash or "" end
    end
    local items, same = {}, 0
    for _, f in ipairs(self.listFiles(self.localRoot(), true)) do
        if self.safePath(f.path) then
            local header = self.readHeader(f.file)
            local text = header ~= nil and self.fileText(f.file) or nil
            if text ~= nil then
                if have[f.path] == self.hash(text) then
                    same = same + 1
                else
                    table.insert(items, { path = f.path, text = text,
                        fieldKey = self.assignField(header.samples, vehicle) or "" })
                end
            end
        end
    end
    return items, same
end

-- Server side: one uploaded course arrived whole.
function FieldQueueCpSync:storeUploaded(path, text, fieldHint, who)
    if not self.safePath(path) or self.inFqFolder(path) then return false end
    local root = self.serverRoot()
    if root == nil then return false end
    if not self.writeText(root, path, text) then return false end
    local file = root .. "/" .. path
    local header = self.readHeader(file)
    if header == nil then
        pcall(deleteFile, file)
        return false
    end
    local entry = self.makeEntry(path, file, header, true, nil, who)
    -- The server cannot see a player's own custom fields; the uploader's reading of the field is
    -- the next best thing.
    if entry.fieldKey == nil and fieldHint ~= nil and fieldHint ~= ""
            and FieldQueueFields:getField(fieldHint, nil) ~= nil then
        entry.fieldKey = fieldHint
        entry.covers = { fieldHint }
    end
    FieldQueueCourses.library[entry.libKey] = entry
    return true
end

function FieldQueueCpSync:startUpload(vehicle)
    if self.transfer ~= nil then return false, "busy" end
    if not self.isMultiplayer() then return false, "single player" end
    local items, same = self:planUpload(vehicle)
    if #items == 0 then
        tell(string.format(i18n("fq_cpUploadNothing", "Nothing to upload - the server has all %d of your courses"), same), true)
        return true
    end
    if g_currentMission:getIsServer() then
        -- The host is the server: straight into the savegame copy.
        if self.serverRoot() == nil then
            tell(i18n("fq_cpNotSaved", "Save the game once first - uploaded courses are kept in the savegame"), true)
            return false
        end
        local stored = 0
        for _, it in ipairs(items) do
            if self:storeUploaded(it.path, it.text, it.fieldKey, nicknameOf(nil)) then stored = stored + 1 end
        end
        FieldQueueCourses:changed(nil)
        tell(string.format(i18n("fq_cpUploadDone", "Uploaded %d course(s), %d unchanged"), stored, same), true)
        return true
    end
    local events = 0
    for i, it in ipairs(items) do
        local parts = math.max(1, math.ceil(#it.text / self.CHUNK_BYTES))
        for p = 1, parts do
            local chunk = it.text:sub((p - 1) * self.CHUNK_BYTES + 1, p * self.CHUNK_BYTES)
            table.insert(self.outbox, { conn = nil, event = FQCpFileEvent.new(it.path, it.path, p, parts,
                chunk, it.fieldKey, i == #items and p == parts) })
            events = events + 1
        end
    end
    self.transfer = { kind = "upload", files = #items, same = same, events = events }
    tell(string.format(i18n("fq_cpUploading", "Uploading %d course(s)..."), #items))
    return true
end

--------------------------------------------------------
-- Download (multiplayer)
--------------------------------------------------------

-- What the server offers as Courseplay files: { path, hash } for every course it holds, ours
-- under "FieldQueue".
function FieldQueueCpSync.offered()
    local out = {}
    for _, e in pairs(FieldQueueCourses.library) do
        local path = e.origin == "courseplay" and e.path or e.exportPath
        local hash = e.origin == "courseplay" and e.hash or e.exportHash
        if path ~= nil and path ~= "" and hash ~= nil and hash ~= "" and FieldQueueCpSync.safePath(path) then
            table.insert(out, { path = path, hash = hash })
        end
    end
    table.sort(out, function(a, b) return a.path < b.path end)
    return out
end

-- Compare the server's courses with this player's folder: wanted (missing here, or ours and out
-- of date) and conflicts (the player's own course, in another form than the server's).
function FieldQueueCpSync:planDownload()
    local root = self.localRoot()
    local wants, conflicts, same = {}, {}, 0
    if root == nil then return wants, conflicts, same end
    for _, o in ipairs(self.offered()) do
        local file = root .. "/" .. o.path
        if not fileExists(file) then
            table.insert(wants, { path = o.path, target = o.path })
        elseif self.hash(self.fileText(file)) == o.hash then
            same = same + 1
        elseif self.inFqFolder(o.path) then
            -- Our own folder mirrors the server; an older copy there is simply replaced.
            table.insert(wants, { path = o.path, target = o.path })
        else
            table.insert(conflicts, { path = o.path, target = o.path })
        end
    end
    return wants, conflicts, same
end

-- "Feld 045/24m" -> "Feld 045/24m (Server)": where the server's version goes when both are kept.
function FieldQueueCpSync.serverCopyPath(path)
    return path .. " " .. i18n("fq_cpServerSuffix", "(Server)")
end

-- The text of a course the server holds, by its Courseplay path.
function FieldQueueCpSync:textForPath(path)
    local e = FieldQueueCourses.library[FieldQueueCourses.cpKey(path)]
    if e ~= nil and e.origin == "courseplay" and e.file ~= nil then
        return self.fileText(e.file)
    end
    for _, g in pairs(FieldQueueCourses.library) do
        if g.origin ~= "courseplay" and g.exportPath == path and g.course ~= nil then
            return self.courseText(g.course, path:match("([^/]+)$"))
        end
    end
    return nil
end

-- items: { { path, target } }. Asks the server, or on the host copies straight across.
function FieldQueueCpSync:startDownload(items, kept)
    if self.transfer ~= nil then return false end
    kept = kept or 0
    if #items == 0 then
        tell(string.format(i18n("fq_cpDownloadDone", "Downloaded %d course(s), %d kept"), 0, kept), true)
        return true
    end
    if g_currentMission:getIsServer() then
        local root, written = self.localRoot(), 0
        for _, it in ipairs(items) do
            local text = self:textForPath(it.path)
            if text ~= nil and self.writeText(root, it.target, text) then written = written + 1 end
        end
        tell(string.format(i18n("fq_cpDownloadDone", "Downloaded %d course(s), %d kept"), written, kept), true)
        return true
    end
    self.transfer = { kind = "download", expected = #items, received = 0, written = 0, kept = kept,
                      targets = {} }
    for _, it in ipairs(items) do self.transfer.targets[it.path] = it.target end
    g_client:getServerConnection():sendEvent(FQCpDownloadRequestEvent.new(items))
    tell(string.format(i18n("fq_cpDownloading", "Downloading %d course(s)..."), #items))
    return true
end

-- Server side: a client asked for these. Queued, and sent a few events per frame.
function FieldQueueCpSync:queueDownload(connection, items)
    for _, it in ipairs(items or {}) do
        local text = self.safePath(it.path) and self:textForPath(it.path) or nil
        if text == nil then
            -- Still answered, so the client's count completes; an empty text is "could not".
            table.insert(self.outbox, { conn = connection,
                event = FQCpFileEvent.new(it.path, it.target, 1, 1, "", "", false) })
        else
            local parts = math.max(1, math.ceil(#text / self.CHUNK_BYTES))
            for p = 1, parts do
                table.insert(self.outbox, { conn = connection, event = FQCpFileEvent.new(it.path, it.target,
                    p, parts, text:sub((p - 1) * self.CHUNK_BYTES + 1, p * self.CHUNK_BYTES), "", false) })
            end
        end
    end
end

--------------------------------------------------------
-- Chunks
--------------------------------------------------------

-- Collect a file's chunks; returns the whole text once the last one is in.
function FieldQueueCpSync:collect(from, ev)
    local byFrom = self.incoming[from]
    if byFrom == nil then
        byFrom = {}
        self.incoming[from] = byFrom
    end
    local key = tostring(ev.path) .. "\n" .. tostring(ev.target)
    local buf = byFrom[key]
    if buf == nil or buf.parts ~= ev.parts then
        buf = { parts = ev.parts, got = 0, chunks = {} }
        byFrom[key] = buf
    end
    if buf.chunks[ev.part] == nil then
        buf.chunks[ev.part] = ev.text or ""
        buf.got = buf.got + 1
    end
    if buf.got < buf.parts then return nil end
    byFrom[key] = nil
    return table.concat(buf.chunks)
end

-- Server: a chunk of an upload.
function FieldQueueCpSync:receiveUpload(connection, ev)
    local text = self:collect(connection or "local", ev)
    if text ~= nil and text ~= "" then
        local who = nicknameOf(connection)
        if self:storeUploaded(ev.path, text, ev.fieldKey, who) then
            self.uploadCount = (self.uploadCount or 0) + 1
        end
    end
    if ev.batchLast and text ~= nil then
        local n = self.uploadCount or 0
        self.uploadCount = 0
        FieldQueueCourses:changed(nil)
        print(string.format("[FieldQueue] %d Courseplay course(s) uploaded by %s", n, nicknameOf(connection)))
        if connection ~= nil and FQNotifyEvent ~= nil then
            connection:sendEvent(FQNotifyEvent.new(string.format(
                i18n("fq_cpUploadStored", "%d course(s) stored on the server"), n)))
        end
    end
end

-- Client: a chunk of a download.
function FieldQueueCpSync:receiveDownload(ev)
    local t = self.transfer
    local text = self:collect("server", ev)
    if text == nil then return end
    if t == nil or t.kind ~= "download" then return end
    t.received = t.received + 1
    local target = t.targets[ev.path] or ev.target
    if text ~= "" and self.writeText(self.localRoot(), target, text) then
        t.written = t.written + 1
    end
    if t.received >= t.expected then
        self.transfer = nil
        tell(string.format(i18n("fq_cpDownloadDone", "Downloaded %d course(s), %d kept"), t.written, t.kept), true)
    else
        tell(string.format(i18n("fq_cpDownloadProgress", "Downloading... %d of %d"), t.received, t.expected))
    end
end

function FieldQueueCpSync:update(dt)
    local sent = 0
    while sent < self.EVENTS_PER_FRAME and #self.outbox > 0 do
        local item = table.remove(self.outbox, 1)
        pcall(function()
            if item.conn ~= nil then
                item.conn:sendEvent(item.event)
            elseif g_client ~= nil then
                g_client:getServerConnection():sendEvent(item.event)
            end
        end)
        sent = sent + 1
    end
    local t = self.transfer
    if t ~= nil and t.kind == "upload" and sent > 0 then
        local left = 0
        for _, item in ipairs(self.outbox) do
            if item.conn == nil then left = left + 1 end
        end
        if left == 0 then
            self.transfer = nil
            tell(string.format(i18n("fq_cpUploadDone", "Uploaded %d course(s), %d unchanged"), t.files, t.same), true)
        else
            local pct = math.floor((t.events - left) * 100 / math.max(t.events, 1) / 10) * 10
            if pct ~= t.lastPct then
                t.lastPct = pct
                tell(string.format(i18n("fq_cpUploadProgress", "Uploading... %d%%"), pct))
            end
        end
    end
end

FieldQueueCpSyncRegister = {}

function FieldQueueCpSyncRegister:update(dt)
    FieldQueueCpSync:update(dt)
end

function FieldQueueCpSyncRegister:deleteMap()
    FieldQueueCpSync.outbox   = {}
    FieldQueueCpSync.incoming = {}
    FieldQueueCpSync.transfer = nil
    FieldQueueCpSync.listener = nil
end

addModEventListener(FieldQueueCpSyncRegister)
