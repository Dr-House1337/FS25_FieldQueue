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
    -- Rounded arithmetically first, not left to %.1f: a width crosses the network as a 32-bit
    -- float, and 6.05 formats as "6.0" from the client's double but "6.1" from the server's
    -- float (6.0500002). Rounding to a tenth before formatting gives both ends the same key.
    local w = math.floor((tonumber(workWidth) or 0) * 10 + 0.5) / 10
    return string.format("%s@%.1f", tostring(fieldKey), w)
end

-- Courseplay's own saved courses live in the library under their Courseplay path, "cp:Feld
-- 045/24m" (see FieldQueueCpSync.lua). Not keyed by field and width: a player may well have two
-- courses of one width on one field, and the path is what they know a course by.
FieldQueueCourses.CP_PREFIX = "cp:"

function FieldQueueCourses.cpKey(path)
    return FieldQueueCourses.CP_PREFIX .. tostring(path)
end

function FieldQueueCourses.isCpKey(key)
    return type(key) == "string" and key:sub(1, #FieldQueueCourses.CP_PREFIX) == FieldQueueCourses.CP_PREFIX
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

-- Which course a machine drives on a field depends on what it does there, not only on its width.
-- Chopping maize, the header's own width. Picking up grass, the swaths -- and they lie where the
-- swather drove, so a chopper with a 3 m pickup follows the swather's 13.7 m course (2026-11-01).
local function anyChild(vehicle, test)
    if vehicle == nil or vehicle.getChildVehicles == nil then return false end
    local ok, children = pcall(function() return vehicle:getChildVehicles() end)
    if not ok or children == nil then return false end
    for _, v in ipairs(children) do
        if test(v) then return true end
    end
    return false
end

-- A rake on the rig (rotary or belt): its courses are where the swaths end up.
function FieldQueueCourses.hasWindrower(vehicle)
    return anyChild(vehicle, function(v) return v.spec_windrower ~= nil end)
end

-- A pickup on the rig: a chopper's pickup header (a cutter with a fill type converter collects
-- windrows, not standing crop -- a maize or grain header has none), or a forage wagon's or
-- baler's pickup.
function FieldQueueCourses.picksUpWindrows(vehicle)
    return anyChild(vehicle, function(v)
        return v.spec_pickup ~= nil or (v.spec_cutter ~= nil and v.spec_cutter.fillTypeConverter ~= nil)
    end)
end

-- The course a vehicle drives on a field when nobody chose another: for a pickup the swather's
-- (the widest course a rake has driven there), for everything else its own width. Returns that
-- width and the stored entry, which is nil when the course is still to be generated -- and then
-- the width is always the vehicle's own, the width generation uses.
--
-- A Courseplay course of the vehicle's own width comes first: it is one the player made and saved
-- for this field, which is exactly what "no need to generate in single player" asks for
-- (2026-12-04). Of several, the first by path.
function FieldQueueCourses:defaultFor(fieldKey, vehicle)
    local width = self.getWorkWidth(vehicle)
    if fieldKey ~= nil and width ~= nil then
        local best = nil
        for _, e in ipairs(self:getVariants(fieldKey)) do
            if e.origin == "courseplay" and math.abs((e.workWidth or 0) - width) < 0.05
                    and (best == nil or tostring(e.path) < tostring(best.path)) then
                best = e
            end
        end
        if best ~= nil then return best.workWidth, best end
    end
    if fieldKey ~= nil and self.picksUpWindrows(vehicle) then
        for _, e in ipairs(self:getVariants(fieldKey)) do   -- widest first
            if e.windrower and (width == nil or e.workWidth > width + 0.05) then
                return e.workWidth, e
            end
        end
    end
    if width == nil then return nil, nil end
    return width, fieldKey ~= nil and self:get(fieldKey, width) or nil
end

--------------------------------------------------------
-- Library access
--------------------------------------------------------

-- The course for a field at a width: its own, or -- for a field merged with another -- the
-- partner's, when that course works this field too (see "Merged fields" below).
function FieldQueueCourses:get(fieldKey, workWidth)
    local own = self.library[self.libKey(fieldKey, workWidth)]
    if own ~= nil or fieldKey == nil then return own end
    for _, partner in ipairs(self:partnersOf(fieldKey)) do
        local e = self.library[self.libKey(partner, workWidth)]
        if e ~= nil and FieldQueueCourses.covers(e, fieldKey) then return e end
    end
    return nil
end

-- Every stored course for a field, widest first: its own and those of merged partners that work
-- it too. The UI lists these so the player can pick a variant explicitly -- which is the whole
-- answer to the pickup-header case.
function FieldQueueCourses:getVariants(fieldKey)
    local out = {}
    for _, entry in pairs(self.library) do
        if entry.fieldKey == fieldKey or FieldQueueCourses.covers(entry, fieldKey) then
            table.insert(out, entry)
        end
    end
    table.sort(out, function(a, b)
        if a.workWidth ~= b.workWidth then return a.workWidth > b.workWidth end
        return tostring(a.path or a.libKey or "") < tostring(b.path or b.libKey or "")
    end)
    return out
end

--------------------------------------------------------
-- Merged fields
--------------------------------------------------------
-- In FS25 two map fields become one when the ground between them is worked. The map still lists
-- them apart, but Courseplay finds field boundaries on the ground, so a course made for one of them
-- covers both -- and a queue holding both worked the area twice (2026-12-05).
--
-- So every course records the map fields it works (entry.covers). Fields that one course works
-- together are merged. Known only once a course exists there: before the first one is made, the
-- fields stand apart. A merge undone in the game is forgotten once the course that recorded it is
-- deleted or made again.
--
-- WHAT "WORKS A FIELD" MEANS: the course passes through the middle of it -- it comes within reach
-- of the field's interior anchor (the game's field position, the point Courseplay starts its
-- detection from). On a merged field the rows run straight across the partner, so its anchor is
-- never more than about half a work width from a waypoint. The first version counted a field as
-- worked when a few percent of the waypoints lay inside its map outline. Headlands run right
-- along the edge, and the outlines of neighbours touch or overlap there, so fields that were never
-- merged got named together, "12+13+20", chained over several courses (2026-12-05, in game).

FieldQueueCourses.ANCHOR_REACH_EXTRA = 10   -- m beyond half a work width
-- Fields further apart than this (between their outlines' extents) are never merged: merging needs
-- the ground between them worked, so they touch. A course that passes through the middle of a field
-- across the map is filed under the wrong field, not proof of a merge (2026-12-05: field 86 was given
-- field 73's course, and 73 is nowhere near 86).
FieldQueueCourses.MERGE_MAX_GAP = 30

function FieldQueueCourses.covers(entry, fieldKey)
    if entry == nil or fieldKey == nil or type(entry.covers) ~= "table" then return false end
    for _, k in ipairs(entry.covers) do
        if k == fieldKey then return true end
    end
    return false
end

-- covers as one string, for the network: "game:12|game:13". A field key never holds "|" (custom
-- field names come from Courseplay's file names).
function FieldQueueCourses.joinCovers(list)
    return table.concat(list or {}, "|")
end

function FieldQueueCourses.splitCovers(s)
    local out = {}
    for k in tostring(s or ""):gmatch("[^|]+") do table.insert(out, k) end
    return out
end

-- THE OUTLINE OF A MERGED FIELD. The map knows only the fields apart, so the map page outlined the
-- one clicked and left its partner bare (2026-12-06). Courseplay's boundary detection, which every
-- generation starts with, finds the merged area on the ground. That outline is kept with the course
-- (entry.boundary, a list of {x, z}), saved, and sent with the catalogue, so the map page can draw it
-- round the whole merged area. Only for a course over several fields: for a single field the map's
-- own outline is the same thing. A course that was not generated here (captured, Courseplay's own,
-- or made before 2026-12-06) has none; the map page then outlines every field of the group.
FieldQueueCourses.BOUNDARY_TOLERANCE  = 1.0   -- m: a point closer than this to the line is left out
FieldQueueCourses.BOUNDARY_MAX_POINTS = 300   -- a few kB in the savegame and on the wire

-- A closed outline thinned to the points that shape it (Ramer-Douglas-Peucker), rounded to 0.1 m.
-- Takes {x, z} or Courseplay's {x, y, z} vertices; a repeated first point at the end is dropped. The
-- tolerance doubles until at most maxPoints are left. nil for fewer than three points.
function FieldQueueCourses.simplifyPolygon(points, tolerance, maxPoints)
    local pts = {}
    for _, p in ipairs(type(points) == "table" and points or {}) do
        local x, z = tonumber(p.x), tonumber(p.z)
        if x ~= nil and z ~= nil then
            local last = pts[#pts]
            if last == nil or last.x ~= x or last.z ~= z then table.insert(pts, { x = x, z = z }) end
        end
    end
    if #pts > 1 and pts[1].x == pts[#pts].x and pts[1].z == pts[#pts].z then table.remove(pts) end
    if #pts < 3 then return nil end
    tolerance = tolerance or FieldQueueCourses.BOUNDARY_TOLERANCE
    maxPoints = maxPoints or FieldQueueCourses.BOUNDARY_MAX_POINTS

    -- Run as an open line that ends where it starts; the first "segment" is then a point, and the
    -- point furthest from it is kept first.
    local ring = {}
    for i, p in ipairs(pts) do ring[i] = p end
    ring[#ring + 1] = pts[1]
    local function distance(p, a, b)
        local dx, dz = b.x - a.x, b.z - a.z
        local len2 = dx * dx + dz * dz
        local t = 0
        if len2 > 0 then t = math.max(0, math.min(1, ((p.x - a.x) * dx + (p.z - a.z) * dz) / len2)) end
        local ex, ez = p.x - (a.x + t * dx), p.z - (a.z + t * dz)
        return math.sqrt(ex * ex + ez * ez)
    end
    local function round(v) return math.floor(v * 10 + 0.5) / 10 end
    while true do
        local keep = { [1] = true }
        local stack = { { 1, #ring } }
        while #stack > 0 do
            local seg = table.remove(stack)
            local i0, i1 = seg[1], seg[2]
            local best, bestD = nil, tolerance
            for i = i0 + 1, i1 - 1 do
                local d = distance(ring[i], ring[i0], ring[i1])
                if d > bestD then best, bestD = i, d end
            end
            if best ~= nil then
                keep[best] = true
                table.insert(stack, { i0, best })
                table.insert(stack, { best, i1 })
            end
        end
        local out = {}
        for i = 1, #ring - 1 do
            if keep[i] then table.insert(out, { x = round(ring[i].x), z = round(ring[i].z) }) end
        end
        if #out <= maxPoints then
            return #out >= 3 and out or nil
        end
        tolerance = tolerance * 2
    end
end

-- An outline as one string, for the savegame and the network: "x,z;x,z;...". "" for none.
function FieldQueueCourses.joinPolygon(poly)
    if type(poly) ~= "table" or #poly < 3 then return "" end
    local parts = {}
    for _, p in ipairs(poly) do table.insert(parts, string.format("%.1f,%.1f", p.x, p.z)) end
    return table.concat(parts, ";")
end

function FieldQueueCourses.splitPolygon(s)
    local out = {}
    for x, z in tostring(s or ""):gmatch("(-?[%d%.]+),(-?[%d%.]+)") do
        local nx, nz = tonumber(x), tonumber(z)
        if nx ~= nil and nz ~= nil then table.insert(out, { x = nx, z = nz }) end
    end
    if #out < 3 then return nil end
    return out
end

-- The ground outline of the merged area a field belongs to: from a course that works this field and
-- at least one other and carries one. Among several, the one over the most fields, then the newest,
-- so the drawing does not flip between frames. nil when no such course has one.
function FieldQueueCourses:mergedBoundary(fieldKey)
    if fieldKey == nil then return nil end
    local best = nil
    for _, e in pairs(self.library) do
        if e.boundary ~= nil and type(e.covers) == "table" and #e.covers >= 2
                and FieldQueueCourses.covers(e, fieldKey) then
            if best == nil then
                best = e
            else
                local n, bn = #e.covers, #best.covers
                local d, bd = e.savedDay or 0, best.savedDay or 0
                if n > bn or (n == bn and (d > bd or (d == bd and tostring(e.libKey) < tostring(best.libKey)))) then
                    best = e
                end
            end
        end
    end
    return best ~= nil and best.boundary or nil
end

-- Does a course pass through the middle of a field: within half its work width plus
-- ANCHOR_REACH_EXTRA of the field's interior anchor?
function FieldQueueCourses.passesAnchor(course, field, workWidth)
    local wps = course ~= nil and course.waypoints or nil
    if type(wps) ~= "table" or field == nil or field.dx == nil then return false end
    local width = tonumber(workWidth) or tonumber(course.workWidth) or 6
    local reach = width / 2 + FieldQueueCourses.ANCHOR_REACH_EXTRA
    local reach2 = reach * reach
    for _, wp in ipairs(wps) do
        if wp.x ~= nil and wp.z ~= nil then
            local dx, dz = wp.x - field.dx, wp.z - field.dz
            if dx * dx + dz * dz <= reach2 then return true end
        end
    end
    return false
end

-- The map fields a course works: its own, and every field it passes through the middle of
-- (passesAnchor) that is joined to its own one -- next to it (MERGE_MAX_GAP), or next to a field
-- already joined, so three merged in a row are found. Only fields whose outline overlaps the
-- course's extent are looked at. Sorted keys.
function FieldQueueCourses.coveredFields(fieldKey, course, workWidth, vehicle)
    local set = {}
    if fieldKey ~= nil then set[fieldKey] = true end
    local wps = course ~= nil and course.waypoints or nil
    if type(wps) == "table" and #wps > 0 then
        local minX, maxX, minZ, maxZ = math.huge, -math.huge, math.huge, -math.huge
        for _, wp in ipairs(wps) do
            if wp.x ~= nil and wp.z ~= nil then
                if wp.x < minX then minX = wp.x end
                if wp.x > maxX then maxX = wp.x end
                if wp.z < minZ then minZ = wp.z end
                if wp.z > maxZ then maxZ = wp.z end
            end
        end
        local width = tonumber(workWidth) or tonumber(course.workWidth) or 6
        local fields, order = FieldQueueFields:getFields(vehicle)
        local candidates = {}
        for _, key in ipairs(order or {}) do
            local f = fields[key]
            local b = f ~= nil and f.bounds or nil
            if not set[key] and f.dx ~= nil and b ~= nil
                    and b.maxX >= minX and b.minX <= maxX and b.maxZ >= minZ and b.minZ <= maxZ
                    and FieldQueueCourses.passesAnchor(course, f, width) then
                table.insert(candidates, f)
            end
        end
        local gap = FieldQueueCourses.MERGE_MAX_GAP
        local function near(a, b)
            return a ~= nil and b ~= nil and a.minX - b.maxX <= gap and b.minX - a.maxX <= gap
                and a.minZ - b.maxZ <= gap and b.minZ - a.maxZ <= gap
        end
        local own = fieldKey ~= nil and fields[fieldKey] or nil
        local joined = { own ~= nil and own.bounds or nil }
        local open = true
        while open do
            open = false
            for i = #candidates, 1, -1 do
                local f = candidates[i]
                local ok = own == nil
                for _, jb in ipairs(joined) do
                    if near(f.bounds, jb) then ok = true break end
                end
                if ok then
                    set[f.key] = true
                    table.insert(joined, f.bounds)
                    table.remove(candidates, i)
                    open = true
                end
            end
        end
    end
    local out = {}
    for k in pairs(set) do table.insert(out, k) end
    table.sort(out)
    return out
end

-- The map field most of a course's waypoints lie on, and that share (0..1). For telling a course
-- filed under the wrong field.
function FieldQueueCourses.courseHome(course, vehicle)
    local wps = course ~= nil and course.waypoints or nil
    if type(wps) ~= "table" or #wps == 0 then return nil, 0 end
    local n = #wps
    local count = math.min(n, 200)
    local hits, best, bestN, seen = {}, nil, 0, 0
    for i = 0, count - 1 do
        local wp = wps[count > 1 and (math.floor(i * (n - 1) / (count - 1) + 0.5) + 1) or 1]
        if wp ~= nil and wp.x ~= nil and wp.z ~= nil then
            seen = seen + 1
            local f = FieldQueueFields:getFieldAtWorldPosition(wp.x, wp.z, vehicle)
            if f ~= nil then
                hits[f.key] = (hits[f.key] or 0) + 1
                if hits[f.key] > bestN then best, bestN = f.key, hits[f.key] end
            end
        end
    end
    return best, seen > 0 and bestN / seen or 0
end

-- A course filed under the wrong field: it lies mostly (60 %) on another field and never passes
-- through the middle of its own. Then it drives that other field whenever its own is queued. How one
-- came about (2026-12-05, field 73 holding field 86's course): Courseplay loads every course it
-- generates into the vehicle, and "take the vehicle's course" filed what the vehicle held -- the
-- last field generated -- under the field selected. Returns true and the field it lies on.
function FieldQueueCourses.misfiled(fieldKey, course, workWidth, vehicle)
    if fieldKey == nil or course == nil then return false, nil end
    local home, share = FieldQueueCourses.courseHome(course, vehicle)
    if home == nil or home == fieldKey or share < 0.6 then return false, home end
    local own = FieldQueueFields:getField(fieldKey, vehicle)
    if own == nil or FieldQueueCourses.passesAnchor(course, own, workWidth) then return false, home end
    return true, home
end

-- Every field in a merged group -> all keys of its group, sorted; fields on their own are absent.
-- Built from scratch each time: the library is small, and a cache would have to follow every
-- path that changes it (store, remove, catalogue, Courseplay's folder).
function FieldQueueCourses:mergeGroups()
    local parent = {}
    local function find(k)
        while parent[k] ~= nil and parent[k] ~= k do k = parent[k] end
        return k
    end
    local function union(a, b)
        parent[a] = parent[a] or a
        parent[b] = parent[b] or b
        local ra, rb = find(a), find(b)
        if ra ~= rb then parent[rb] = ra end
    end
    for _, e in pairs(self.library) do
        if type(e.covers) == "table" and #e.covers >= 2 then
            for i = 2, #e.covers do union(e.covers[1], e.covers[i]) end
        end
    end
    local byRoot = {}
    for k in pairs(parent) do
        local r = find(k)
        byRoot[r] = byRoot[r] or {}
        table.insert(byRoot[r], k)
    end
    local groups = {}
    for _, members in pairs(byRoot) do
        if #members >= 2 then
            table.sort(members)
            for _, k in ipairs(members) do groups[k] = members end
        end
    end
    return groups
end

-- The other fields merged with this one, sorted; empty when it stands alone.
function FieldQueueCourses:partnersOf(fieldKey)
    local group = fieldKey ~= nil and self:mergeGroups()[fieldKey] or nil
    local out = {}
    for _, k in ipairs(group or {}) do
        if k ~= fieldKey then table.insert(out, k) end
    end
    return out
end

function FieldQueueCourses:sameGroup(a, b)
    if a == nil or b == nil or a == b then return false end
    local group = self:mergeGroups()[a]
    if group == nil then return false end
    for _, k in ipairs(group) do
        if k == b then return true end
    end
    return false
end

-- A library course's waypoints where they can be had here: in memory, or for a Courseplay course
-- read from its file on first use (on the server, and in single player). nil on a client, which
-- asks for it instead (ensureBody).
function FieldQueueCourses:bodyOf(libKey, vehicle)
    local entry = self.library[libKey]
    if entry == nil then return nil end
    if entry.course ~= nil then return entry.course end
    if entry.file == nil or FieldQueueCpSync == nil then return nil end
    local course, err = FieldQueueCpSync.loadCourse(entry.file, entry.path, vehicle)
    if course == nil then
        print(string.format("[FieldQueue] Courseplay course '%s' could not be read: %s",
            tostring(entry.path), tostring(err)))
        return nil
    end
    entry.course = course
    return course
end

-- Provenance is stored, not just the numbers: a bare list of widths gives the player no way to
-- tell which entry is the mower's course, which is exactly the choice they have to make.
-- boundary: the field outline Courseplay detected for it, kept only when the course works merged
-- fields (see "THE OUTLINE OF A MERGED FIELD").
function FieldQueueCourses:store(fieldKey, course, workWidth, vehicle, origin, boundary)
    if fieldKey == nil or course == nil or workWidth == nil then return nil end
    local key = self.libKey(fieldKey, workWidth)
    local covers = FieldQueueCourses.coveredFields(fieldKey, course, workWidth, vehicle)
    local entry = {
        covers      = covers,   -- merged fields
        boundary    = #covers >= 2 and FieldQueueCourses.simplifyPolygon(boundary) or nil,
        libKey      = key,
        fieldKey    = fieldKey,
        workWidth   = workWidth,
        course      = course,
        vehicleName = vehicle ~= nil and vehicle:getName() or "?",
        origin      = origin or "generated",   -- "generated" | "captured" | "loaded"
        windrower   = FieldQueueCourses.hasWindrower(vehicle),   -- a rake's: where the swaths lie
        savedDay    = g_currentMission ~= nil and g_currentMission.environment ~= nil
                      and g_currentMission.environment.currentDay or 0,
        waypoints   = course.waypoints ~= nil and #course.waypoints or 0,
    }
    self.library[key] = entry
    FieldQueue.vlog(string.format("[FieldQueue] Course stored: %s (%d wp, %s, %s)",
        key, entry.waypoints, entry.vehicleName, entry.origin))
    -- Into Courseplay's "FieldQueue" folder in single player; its file hash on a server.
    if FieldQueueCpSync ~= nil then FieldQueueCpSync:onStored(entry) end
    self:changed(nil)
    return entry
end

function FieldQueueCourses:remove(libKey)
    local entry = self.library[libKey]
    if entry == nil then return false end
    self.library[libKey] = nil
    if FieldQueueCpSync ~= nil then FieldQueueCpSync:onRemoved(entry) end
    self:changed(libKey)
    return true
end

--------------------------------------------------------
-- Multiplayer
--------------------------------------------------------
-- The server holds the library (it is in the savegame). Clients hold its CATALOGUE -- every entry
-- minus the waypoints -- which is all a client needs: to offer stored variants, to know what not
-- to generate, to list and delete on the courses page. Course bodies travel one way only, client
-- to server (FQCourseSyncEvent), because clients are where Courseplay's generator runs.

-- After any change: the server re-broadcasts its catalogue; a client that removed an entry tells
-- the server. A client's own store() is local until the body is shipped (see pushToServer and
-- FieldQueue:startQueueFromJobs).
function FieldQueueCourses:changed(removedKey)
    if g_currentMission == nil then return end
    if g_currentMission:getIsServer() then
        if g_server ~= nil and FQCourseCatalogEvent ~= nil then
            g_server:broadcastEvent(FQCourseCatalogEvent.new())
        end
    elseif removedKey ~= nil and g_client ~= nil and FQCourseDeleteEvent ~= nil then
        g_client:getServerConnection():sendEvent(FQCourseDeleteEvent.new(removedKey))
    end
end

-- The server's catalogue, applied on a client. Entries this client generated itself keep their
-- body (it is what gets shipped when the queue starts); their provenance is the server's once the
-- server has them. A body fetched from the server (fromServer) is kept only while the server's
-- entry is evidently the same one -- same waypoint count, same day -- and dropped otherwise, to
-- be fetched again if wanted. Everything else is replaced by what the server says exists.
function FieldQueueCourses:applyCatalog(entries)
    local fetched, fresh = {}, {}
    for key, e in pairs(self.library) do
        if e.course ~= nil then
            if e.fromServer then fetched[key] = e else fresh[key] = e end
        end
    end
    for _, e in ipairs(entries or {}) do
        local mine = fresh[e.libKey]
        local got  = fetched[e.libKey]
        if mine ~= nil then
            e.course = mine.course
            -- Until the server has it, the outline detected here exists only here.
            if e.boundary == nil then e.boundary = mine.boundary end
        elseif got ~= nil and got.waypoints == e.waypoints and got.savedDay == e.savedDay then
            e.course = got.course
            e.fromServer = true
        end
        fresh[e.libKey] = e
    end
    self.library = fresh
    if g_fieldQueueMenu ~= nil and g_fieldQueueMenu.onCoursesChanged ~= nil then
        g_fieldQueueMenu:onCoursesChanged()
    end
end

-- A body the server sent on request (see ensureBody). Attached to the catalogue entry, or filed
-- as a new one if the catalogue has moved on meanwhile; either way marked as the server's, so it
-- is never shipped back and is dropped when the server's entry changes.
-- libKey names the entry when the server sent it (a Courseplay course is not keyed by field and
-- width); without it the key is rebuilt from field and width as before.
function FieldQueueCourses:attachBody(fieldKey, workWidth, course, libKey)
    if fieldKey == nil or workWidth == nil or course == nil then return end
    local key = (libKey ~= nil and libKey ~= "") and libKey or self.libKey(fieldKey, workWidth)
    local entry = self.library[key]
    if entry == nil then
        entry = {
            libKey = key, fieldKey = fieldKey, workWidth = workWidth, vehicleName = "?",
            origin = "loaded", savedDay = 0,
        }
        self.library[key] = entry
    end
    entry.course        = course
    entry.waypoints     = course.waypoints ~= nil and #course.waypoints or entry.waypoints
    entry.fromServer    = true
    entry.bodyRequested = nil
    if g_fieldQueueMenu ~= nil and g_fieldQueueMenu.onCoursesChanged ~= nil then
        g_fieldQueueMenu:onCoursesChanged()
    end
end

-- The waypoints of a library course, for LOOKING at it. On the server and in single player they
-- are here. On a client they are asked for -- once per entry -- and this returns nil until the
-- answer arrives, so a caller that draws every frame just draws the course when it is there.
function FieldQueueCourses:ensureBody(libKey, vehicle)
    local entry = self.library[libKey]
    if entry == nil then return nil end
    if entry.course ~= nil then return entry.course end
    if g_currentMission == nil or g_currentMission:getIsServer() then return self:bodyOf(libKey, vehicle) end
    if entry.bodyRequested then return nil end
    if g_client == nil or FQCourseRequestEvent == nil or vehicle == nil then return nil end
    entry.bodyRequested = true
    g_client:getServerConnection():sendEvent(FQCourseRequestEvent.new(vehicle, libKey))
    return nil
end

-- Ship a course body to the server (client only). The queue start does this for its own jobs;
-- the courses page needs it for a regenerate or capture that is not about to be started.
function FieldQueueCourses:pushToServer(entry, vehicle)
    if entry == nil or entry.course == nil or vehicle == nil then return end
    if g_currentMission == nil or g_currentMission:getIsServer() then return end
    if g_client == nil or FQCourseSyncEvent == nil then return end
    g_client:getServerConnection():sendEvent(FQCourseSyncEvent.new(vehicle, entry.fieldKey,
        entry.workWidth, entry.course, vehicle.getName ~= nil and vehicle:getName() or "?", nil,
        entry.boundary))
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
    -- File a COPY. Courseplay edits the course a vehicle holds in place, so storing the live
    -- object would let the next edit in CP's course editor silently rewrite the library entry.
    if course.copy ~= nil then
        local okCopy, copy = pcall(function() return course:copy() end)
        if okCopy and copy ~= nil then course = copy end
    end
    -- Prefer the course's OWN work width over the vehicle's current setting: the course is the
    -- artefact being filed, and its width is what makes it reusable or not.
    local width = course.workWidth
    if width == nil or width <= 0 then width = self.getWorkWidth(vehicle) end
    if width == nil then return nil, "could not determine a work width" end
    -- The vehicle may hold another field's course: Courseplay loads every course it generates.
    local wrong, home = FieldQueueCourses.misfiled(fieldKey, course, width, vehicle)
    if wrong then
        local hf = FieldQueueFields:getField(home, vehicle)
        local of = FieldQueueFields:getField(fieldKey, vehicle)
        local text = (g_i18n ~= nil and g_i18n:hasText("fq_coursesCaptureWrongField"))
            and g_i18n:getText("fq_coursesCaptureWrongField") or "the vehicle's course lies on field %s, not on field %s"
        return nil, string.format(text, hf ~= nil and tostring(hf.name) or tostring(home),
            of ~= nil and tostring(of.name) or tostring(fieldKey))
    end
    return self:store(fieldKey, course, width, vehicle, "captured")
end

-- The course a vehicle currently holds, or nil. What the map page's "vehicle's loaded course"
-- choice and the courses page's capture are about.
function FieldQueueCourses.vehicleLoadedCourse(vehicle)
    if vehicle == nil or vehicle.getCpCourses == nil then return nil end
    local ok, courses = pcall(function() return vehicle:getCpCourses() end)
    if not ok or courses == nil or courses[1] == nil then return nil end
    local course = courses[1]
    if course.waypoints == nil or #course.waypoints == 0 then return nil end
    return course
end

-- The other direction: put a library course ON a vehicle, to drive it by hand with Courseplay,
-- edit it in CP's course editor, or save it through CP's own menu. The vehicle gets a COPY (see
-- captureFromVehicle for why). Courseplay syncs the assignment itself -- setFieldWorkCourse raises
-- onCpCourseChange, which sends CP's CoursesEvent -- so on a client only the request travels and
-- the server, which has the body, does the assignment.
function FieldQueueCourses:loadIntoVehicle(libKey, vehicle)
    if vehicle == nil or libKey == nil then return false, "no vehicle" end
    if g_currentMission ~= nil and not g_currentMission:getIsServer() then
        if g_client ~= nil and FQLoadLibraryCourseEvent ~= nil then
            g_client:getServerConnection():sendEvent(FQLoadLibraryCourseEvent.new(vehicle, libKey))
            return true
        end
        return false, "no connection to the server"
    end
    local body = self:bodyOf(libKey, vehicle)
    if body == nil then return false, "course is not in the library" end
    if vehicle.setFieldWorkCourse == nil then return false, "vehicle has no Courseplay" end
    local ok, err = pcall(function()
        local course = body
        if course.copy ~= nil then course = course:copy(vehicle) end
        vehicle:setFieldWorkCourse(course)
    end)
    if not ok then return false, tostring(err) end
    FieldQueue.vlog(string.format("[FieldQueue] Course %s loaded onto %s", libKey,
        vehicle.getName ~= nil and vehicle:getName() or "vehicle"))
    return true
end

--------------------------------------------------------
-- Generation
--------------------------------------------------------

-- Queue a course generation. Returns false only when the request cannot be formed at all; an
-- accepted request reports its outcome through the callback, which always fires exactly once.
---@param callback function|nil callback(entry, err) -- entry is nil on failure
-- Where a generated course should START: at the AutoDrive destination the tractor arrives at,
-- because that is where it will be standing when Courseplay takes over. Started anywhere else,
-- the first thing a fresh job does is drive across the field it is about to work.
function FieldQueueCourses.startHintForMarker(markerName, vehicle)
    local x, z = FieldQueueFields:getMarkerPosition(markerName, vehicle)
    if x == nil then return nil end
    return { x = x, z = z }
end

---@param startHint table|nil {x, z} where the course should start; defaults to the field's best
---                 AutoDrive destination, then to the field's interior anchor
---@param opts table|nil { reuseMerged = true }: when, by the time it is this request's turn, a
---                 course made for a merged partner works this field, take that one instead of
---                 making a second course of the same ground (a queue start; never "regenerate")
function FieldQueueCourses:generate(fieldKey, vehicle, callback, startHint, opts)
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

    if startHint == nil then
        local best = FieldQueueFields:getBestMarkerForField(fieldKey, vehicle)
        if best ~= nil then startHint = self.startHintForMarker(best.name, vehicle) end
    end

    table.insert(self.pending, {
        fieldKey  = fieldKey,
        field     = field,
        vehicle   = vehicle,
        workWidth = width,
        startPos  = startHint,
        callback  = callback,
        elapsed   = 0,
        reuseMerged = opts ~= nil and opts.reuseMerged == true,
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

    -- Two merged fields queued together: the first one's course, made just now, works this one.
    if req.reuseMerged then
        local covering = self:get(req.fieldKey, req.workWidth)
        if covering ~= nil then
            table.remove(self.pending, 1)
            FieldQueue.vlog(string.format("[FieldQueue] %s is merged with %s: its course is reused",
                tostring(req.fieldKey), tostring(covering.fieldKey)))
            finish(req, covering, nil)
            return
        end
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

    -- TWO positions, because Courseplay's generator takes two steps that want different things.
    --
    -- DETECTION must start ON the field, so it uses the field's verified interior anchor dx/dz --
    -- not the vehicle (usually nowhere near the field while a queue is planned) and not the
    -- centroid cx/cz (the centroid of a concave field can sit outside it, and detection started
    -- off the field returns no polygon at all, which reads as "generator returned no course").
    --
    -- GENERATION then takes a start location of its own, which need not be on the field: it picks
    -- the corner and baseline edge nearest to it. That is the AutoDrive destination the tractor
    -- arrives at (req.startPos), so the course begins where the tractor is standing.
    local detectPos = { x = req.field.dx, z = req.field.dz }
    local startPos  = req.startPos or detectPos

    FieldQueue.vlog(string.format(
        "[FieldQueue] Generating course: %s @ %.1fm, detect at x=%.0f z=%.0f, start near x=%.0f z=%.0f",
        req.fieldKey, req.workWidth, detectPos.x, detectPos.z, startPos.x, startPos.z))

    -- May fire on a later frame, or synchronously if CP fails fast; either is fine.
    local function onCourse(_, course)
        if FieldQueueCourses.active ~= req then return end
        FieldQueueCourses.active = nil
        if course == nil then
            finish(req, nil, "generator returned no course (field too small or unreachable?)")
        else
            local entry = FieldQueueCourses:store(req.fieldKey, course, req.workWidth,
                vehicle, "generated", req.boundary)
            finish(req, entry, nil)
        end
    end

    local ok = pcall(function()
        if cgi.startGeneration == nil then
            -- An older Courseplay without the two-step interface: one position has to serve both.
            cgi:startGenerationWithDetection(detectPos, vehicle, settings, self, onCourse)
            return
        end
        vehicle:cpDetectFieldBoundary(detectPos.x, detectPos.z, self,
            function(_, _, fieldPolygon, islandPolygons)
                if FieldQueueCourses.active ~= req then return end
                if fieldPolygon == nil then
                    FieldQueueCourses.active = nil
                    finish(req, nil, "field boundary detection found no field")
                    return
                end
                -- The field as the ground shows it: the outline of a merged field (store keeps it
                -- only then).
                req.boundary = fieldPolygon
                local okGen, errGen = pcall(function()
                    cgi:startGeneration(startPos, vehicle, settings, self, onCourse,
                        fieldPolygon, islandPolygons)
                end)
                if not okGen and FieldQueueCourses.active == req then
                    FieldQueueCourses.active = nil
                    finish(req, nil, "course generation raised an error: " .. tostring(errGen))
                end
            end)
    end)
    if not ok then
        self.active = nil
        finish(req, nil, "starting the field boundary detection raised an error")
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
    schema:register(XMLValueType.BOOL,   base .. "#windrower",   "Driven by a rake: where the swaths lie")
    schema:register(XMLValueType.STRING, base .. "#boundary",    "Outline of the merged fields it works: x,z;x,z;...")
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
        -- Courseplay's own courses are files (Courseplay's folder, or the savegame copy of the
        -- uploaded ones) and are read from there; only FieldQueue's own go into this store.
        if entry.origin ~= "courseplay" and entry.course ~= nil and entry.course.saveToXml ~= nil then
            local base = string.format("%s.course(%d)", self.XML_ROOT, i)
            xmlFile:setValue(base .. "#fieldKey",    entry.fieldKey)
            xmlFile:setValue(base .. "#workWidth",   entry.workWidth)
            xmlFile:setValue(base .. "#vehicleName", entry.vehicleName or "?")
            xmlFile:setValue(base .. "#origin",      entry.origin or "generated")
            xmlFile:setValue(base .. "#savedDay",    entry.savedDay or 0)
            xmlFile:setValue(base .. "#windrower",   entry.windrower == true)
            if entry.boundary ~= nil then
                xmlFile:setValue(base .. "#boundary", FieldQueueCourses.joinPolygon(entry.boundary))
            end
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
    -- Clients get the catalogue from the server; a file on this machine is some other game's.
    if g_currentMission ~= nil and not g_currentMission:getIsServer() then return false end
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
        local wrong, home = false, nil
        if ok and course ~= nil and width ~= nil then
            wrong, home = FieldQueueCourses.misfiled(fieldKey, course, width, nil)
        end
        if wrong then
            -- Dropped, not kept: queued, it would drive the other field. Made again when needed.
            print(string.format("[FieldQueue] WARNING: the stored course %s lies on %s, not on %s - " ..
                "dropped; it is generated again when %s is queued", self.libKey(fieldKey, width),
                tostring(home), tostring(fieldKey), tostring(fieldKey)))
        elseif ok and course ~= nil and width ~= nil then
            local key = self.libKey(fieldKey, width)
            -- Worked out on every load rather than stored: a store saved by 2.0.2.0 carried
            -- merges that were none (see "Merged fields").
            local covers = FieldQueueCourses.coveredFields(fieldKey, course, width, nil)
            self.library[key] = {
                covers      = covers,
                boundary    = #covers >= 2
                              and FieldQueueCourses.splitPolygon(xmlFile:getValue(base .. "#boundary")) or nil,
                libKey      = key,
                fieldKey    = fieldKey,
                workWidth   = width,
                course      = course,
                vehicleName = xmlFile:getValue(base .. "#vehicleName") or "?",
                origin      = xmlFile:getValue(base .. "#origin") or "generated",
                savedDay    = xmlFile:getValue(base .. "#savedDay") or 0,
                windrower   = xmlFile:getValue(base .. "#windrower") == true,
                waypoints   = course.waypoints ~= nil and #course.waypoints or 0,
            }
            loaded = loaded + 1
        end
        i = i + 1
    end

    xmlFile:delete()
    FieldQueue.vlog(string.format("[FieldQueue] Course store loaded: %d courses from %s", loaded, path))
    self:changed(nil)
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
        -- Courseplay's courses join the library (single player: its folder; server: the
        -- uploaded copies), whether or not a store was found.
        if FieldQueueCpSync ~= nil then FieldQueueCpSync:afterLibraryLoad() end
    end
    FieldQueueCourses:updateGeneration(dt)
end

addModEventListener(FieldQueueCoursesRegister)

-- Saving rides on the career save, the same hook Courseplay uses, so the store is written whenever
-- the savegame is -- and into that savegame's own directory.
local function onSaveMission(missionInfo)
    if missionInfo ~= nil and missionInfo.isValid then
        FieldQueueCourses:save(nil)
        if FieldQueueCpSync ~= nil then FieldQueueCpSync:onSave(missionInfo) end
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

-- Which fields each stored course works, and the merged groups that follow (verbose detail for a
-- report: where a course lies when this machine has its waypoints).
function FieldQueueCourses:mergedCmd()
    local keys = {}
    for key in pairs(self.library) do table.insert(keys, key) end
    table.sort(keys)
    print(string.format("[FieldQueue] %d stored courses", #keys))
    for _, key in ipairs(keys) do
        local e = self.library[key]
        local where = "no waypoints here (server has them)"
        if e.course ~= nil then
            local home, share = FieldQueueCourses.courseHome(e.course, nil)
            where = string.format("mostly on %s (%.0f %%)", tostring(home), share * 100)
        end
        print(string.format("  %-28s field %-12s works %-28s %s", tostring(key), tostring(e.fieldKey),
            FieldQueueCourses.joinCovers(e.covers), where))
    end
    local seen = {}
    for k, members in pairs(self:mergeGroups()) do
        if not seen[members] then
            seen[members] = true
            print("  merged: " .. table.concat(members, " + "))
        end
    end
end

addConsoleCommand("fqMerged",     "FieldQueue: list which fields each stored course works (merged fields)", "mergedCmd", FieldQueueCourses)
addConsoleCommand("fqGenerate",   "FieldQueue: generate a course for a field <field>",  "generateCmd", FieldQueueCourses)
addConsoleCommand("fqCapture",    "FieldQueue: file the vehicle's CP course for <field>", "captureCmd", FieldQueueCourses)
addConsoleCommand("fqCourses",    "FieldQueue: list the course library [filter]",       "listCmd",     FieldQueueCourses)
addConsoleCommand("fqDropCourse", "FieldQueue: remove a stored course <fieldKey@width>", "dropCmd",    FieldQueueCourses)
