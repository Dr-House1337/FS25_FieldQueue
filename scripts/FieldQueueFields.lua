-- FieldQueueFields.lua
--
-- The field catalogue and the AutoDrive-marker resolver. Two jobs, both feeding the map UI:
--
--   1. Enumerate the fields a player can pick: the map's own fields PLUS Courseplay's custom
--      fields (hand-drawn boundaries for ground the game doesn't register as a field -- on some
--      maps that is most of the workable land, so ignoring them would make the map picker
--      useless there).
--
--   2. Work out which AutoDrive destination marker belongs to which field, BY POSITION. Matching
--      marker names against field numbers ("Feld 12" / "F12" / "Acker 12 Einfahrt" / "12er oben")
--      guesses differently on every map and fails silently, which is the worst property for
--      something that then drives unattended. A marker has a waypoint, a waypoint has
--      coordinates, and coordinates resolve to a field exactly -- so we use that, and keep name
--      matching only as the last tier before giving up.
--
-- Everything here is read-only with respect to CP and AD: we look at their live in-memory state
-- and never write to it.

FieldQueueFields = {}

-- How far off a field a marker may sit and still be considered that field's entrance. Field
-- entrances are normally placed just off the crop, on the track, so 0 would match almost nothing.
-- Deliberately generous: a wrong-but-visible suggestion the player can override beats no
-- suggestion at all, and every match carries its distance so the UI can show how sure it is.
FieldQueueFields.NEAR_RADIUS = 60

-- Match quality, worst to best. Ordering matters: resolveMarkers keeps the best tier per marker.
FieldQueueFields.TIER_NAME   = 1   -- marker name contains the field number, position says nothing
FieldQueueFields.TIER_NEAR   = 2   -- marker lies within NEAR_RADIUS of the field boundary
FieldQueueFields.TIER_ON     = 3   -- marker lies inside the field boundary

FieldQueueFields.fields         = nil   -- key -> field descriptor
FieldQueueFields.fieldOrder     = nil   -- array of keys, display order
FieldQueueFields.markersByField = nil   -- field key -> array of { name, group, tier, dist }
FieldQueueFields.fieldByMarker  = nil   -- marker name -> field key

--------------------------------------------------------
-- Courseplay environment bridge
--------------------------------------------------------

-- Same trick and the same caveats as getAdEnv in FieldQueue.lua: our mod runs in its own Lua env,
-- so CP's globals (g_customFieldManager, CourseGeneratorInterface, ...) are nil here. Vehicle
-- METHODS registered by CP's specializations are ordinary CP functions, so getfenv on one hands
-- back CP's environment table. Fragile by nature (it depends on CP internals keeping their
-- names), hence the validation and the one-shot warning rather than silent degradation.
-- Both bridges need SOME vehicle carrying the other mod's methods -- not specifically the one the
-- player happens to be sitting in. Tying them to the entered vehicle made `fqFields` on foot
-- report "vehicle: none": no custom fields in the catalogue and every marker unresolved. That is
-- not an edge case, it is the normal state for a standalone menu opened from the map, so the
-- bridges look for any suitable vehicle and only prefer the entered one.
local function findBridgeVehicle(isSuitable)
    local entered = FieldQueue.getEnteredVehicle ~= nil and FieldQueue:getEnteredVehicle() or nil
    if isSuitable(entered) then return entered end
    -- AD's own guarded accessor shape: vehicleSystem is absent very early in loading.
    local list = (g_currentMission ~= nil and g_currentMission.vehicleSystem ~= nil
                  and g_currentMission.vehicleSystem.vehicles) or nil
    if type(list) ~= "table" then return nil end
    for _, cand in pairs(list) do
        if isSuitable(cand) then return cand end
    end
    return nil
end

local function hasCpMethods(v)
    return v ~= nil and v.cpDetectFieldBoundary ~= nil
end

local function hasAdMethods(v)
    return v ~= nil and v.ad ~= nil and v.ad.taskModule ~= nil
end

local cpEnvCache = nil
local warnedCpEnvBroken = false
local function warnCpEnvBroken(reason)
    if warnedCpEnvBroken then return end
    warnedCpEnvBroken = true
    print("[FieldQueue] WARNING: live Courseplay bridge unavailable (" .. reason .. "). " ..
        "Custom fields will not be listed and courses cannot be generated; the map picker still " ..
        "works for the map's own fields.")
end

function FieldQueueFields.getCpEnv(vehicle)
    if cpEnvCache ~= nil then return cpEnvCache end
    if not hasCpMethods(vehicle) then
        vehicle = findBridgeVehicle(hasCpMethods)
    end
    if vehicle == nil then
        return nil   -- no CP-capable vehicle exists yet; transient, not a bridge failure
    end
    if getfenv == nil then
        warnCpEnvBroken("getfenv removed by the engine")
        return nil
    end
    local fn = vehicle.cpDetectFieldBoundary
    if type(fn) ~= "function" then return nil end
    local ok, env = pcall(getfenv, fn)
    if ok and type(env) == "table"
            and env.CourseGeneratorInterface ~= nil
            and env.CpFieldUtil ~= nil then
        cpEnvCache = env
    else
        warnCpEnvBroken("Courseplay environment validation failed -- CP update renamed internals?")
    end
    return cpEnvCache
end

--------------------------------------------------------
-- Geometry
--------------------------------------------------------

-- Standard crossing-count test. Polygon is an array of { x =, z = }.
local function isPointInPolygon(poly, x, z)
    local inside, n = false, #poly
    local j = n
    for i = 1, n do
        local a, b = poly[i], poly[j]
        if ((a.z > z) ~= (b.z > z))
                and (x < (b.x - a.x) * (z - a.z) / ((b.z - a.z) ~= 0 and (b.z - a.z) or 1e-9) + a.x) then
            inside = not inside
        end
        j = i
    end
    return inside
end

-- Also for the course library: which map fields lie inside a boundary Courseplay detected.
FieldQueueFields.isPointInPolygon = isPointInPolygon

local function distToSegmentSq(px, pz, ax, az, bx, bz)
    local dx, dz = bx - ax, bz - az
    local lenSq = dx * dx + dz * dz
    local t = 0
    if lenSq > 1e-9 then
        t = ((px - ax) * dx + (pz - az) * dz) / lenSq
        if t < 0 then t = 0 elseif t > 1 then t = 1 end
    end
    local cx, cz = ax + t * dx, az + t * dz
    local ex, ez = px - cx, pz - cz
    return ex * ex + ez * ez
end

-- Distance from a point to the polygon BOUNDARY (0 when the point is inside). Only called for
-- markers the cheap bbox test already placed near this field, so the O(vertices) cost is bounded.
local function distToPolygon(poly, x, z)
    if isPointInPolygon(poly, x, z) then return 0 end
    local best, n = math.huge, #poly
    local j = n
    for i = 1, n do
        local d = distToSegmentSq(x, z, poly[i].x, poly[i].z, poly[j].x, poly[j].z)
        if d < best then best = d end
        j = i
    end
    return math.sqrt(best)
end

local function polygonBounds(poly)
    local minX, minZ, maxX, maxZ = math.huge, math.huge, -math.huge, -math.huge
    for _, v in ipairs(poly) do
        if v.x < minX then minX = v.x end
        if v.x > maxX then maxX = v.x end
        if v.z < minZ then minZ = v.z end
        if v.z > maxZ then maxZ = v.z end
    end
    return { minX = minX, minZ = minZ, maxX = maxX, maxZ = maxZ }
end

-- Shoelace area in hectares. Shown in the UI because "field 15" alone says nothing about whether a
-- job is five minutes or an hour, and the polygon is already in hand.
local function polygonAreaHa(poly)
    local n = #poly
    if n < 3 then return 0 end
    local sum, j = 0, n
    for i = 1, n do
        sum = sum + (poly[j].x * poly[i].z - poly[i].x * poly[j].z)
        j = i
    end
    return math.abs(sum) * 0.5 / 10000
end

local function polygonCenter(poly)
    local sx, sz, n = 0, 0, #poly
    if n == 0 then return 0, 0 end
    for _, v in ipairs(poly) do sx, sz = sx + v.x, sz + v.z end
    return sx / n, sz / n
end

-- A point GUARANTEED to lie inside the polygon, and comfortably inside rather than near an edge.
--
-- The average of the vertices is not good enough: for a concave field -- L-shaped, curved, or
-- wrapped around an island -- it can fall outside the field entirely. Courseplay's own custom-field
-- code concedes as much ("should be fine as long as the field is more or less concave"), and using
-- it as the course generation anchor made field boundary detection come back empty.
--
-- Sample horizontal lines across the bounding box, collect the crossings with the boundary, and
-- keep the midpoint of the widest interior span found. Crossings sort into entry/exit pairs, so
-- odd-indexed gaps are inside the polygon by construction.
local function polygonInteriorPoint(poly, bounds)
    local bestX, bestZ, bestW = nil, nil, -1
    local samples = 9
    local n = #poly
    for i = 1, samples do
        local z = bounds.minZ + (bounds.maxZ - bounds.minZ) * (i / (samples + 1))
        local xs = {}
        local j = n
        for k = 1, n do
            local a, b = poly[k], poly[j]
            if (a.z > z) ~= (b.z > z) then
                local dz = b.z - a.z
                if math.abs(dz) > 1e-9 then
                    local t = (z - a.z) / dz
                    table.insert(xs, a.x + t * (b.x - a.x))
                end
            end
            j = k
        end
        table.sort(xs)
        for k = 1, #xs - 1, 2 do
            local w = xs[k + 1] - xs[k]
            if w > bestW then
                bestW, bestX, bestZ = w, (xs[k] + xs[k + 1]) * 0.5, z
            end
        end
    end
    return bestX, bestZ
end

--------------------------------------------------------
-- Field catalogue
--------------------------------------------------------

-- Normalize the two polygon shapes we get handed: the game's density-map polygon is a FLAT list
-- (x1, z1, x2, z2, ...), Courseplay's custom fields are already { x =, z = } (sometimes with y).
local function verticesToPolygon(list)
    local poly = {}
    if type(list) ~= "table" then return poly end
    if type(list[1]) == "table" then
        for _, v in ipairs(list) do
            if v.x ~= nil and v.z ~= nil then
                table.insert(poly, { x = v.x, z = v.z })
            end
        end
    else
        for i = 1, #list - 1, 2 do
            table.insert(poly, { x = list[i], z = list[i + 1] })
        end
    end
    return poly
end

-- anchorX/anchorZ: the game's own field position when there is one. Courseplay uses exactly that
-- to start its field boundary detection, so it is the authoritative "this point is on the field".
-- It is still verified, and replaced when it does not hold -- custom fields supply only a centroid,
-- and nothing guarantees a map's field position sits inside an awkward boundary.
local function makeDescriptor(kind, id, name, poly, anchorX, anchorZ)
    if #poly < 3 then return nil end   -- degenerate; nothing to click on or generate for
    local bounds = polygonBounds(poly)
    local cx, cz = polygonCenter(poly)

    local dx, dz = anchorX, anchorZ
    if dx == nil or dz == nil or not isPointInPolygon(poly, dx, dz) then
        dx, dz = polygonInteriorPoint(poly, bounds)
    end
    if dx == nil or dz == nil then
        dx, dz = cx, cz   -- nothing better available; the generator will report it if this fails
    end

    local farmland = g_farmlandManager ~= nil and g_farmlandManager:getFarmlandAtWorldPosition(dx, dz) or nil
    return {
        key     = kind .. ":" .. tostring(id),   -- stable id; this is what a saved queue stores
        kind    = kind,
        id      = id,
        name    = name,
        cx      = cx,
        cz      = cz,
        areaHa  = polygonAreaHa(poly),
        -- Where to start field detection / course generation. Deliberately separate from cx/cz,
        -- which is only a display and distance reference and may lie off the field.
        dx      = dx,
        dz      = dz,
        polygon = poly,
        bounds  = bounds,
        -- Unowned fields stay selectable on purpose: contracts are a legitimate reason to queue a
        -- field you do not own. The UI marks them rather than hiding them.
        isOwned = farmland ~= nil and farmland.isOwned == true,
    }
end

-- Build (or rebuild) the catalogue. One-shot and cached: polygon extraction for every field on a
-- big map is not something to repeat per frame. Call invalidate() when custom fields change.
function FieldQueueFields:buildCatalogue(vehicle)
    local fields, order = {}, {}

    -- The map's own fields.
    if g_fieldManager ~= nil and g_fieldManager.getFields ~= nil then
        local ok, gameFields = pcall(function() return g_fieldManager:getFields() end)
        if ok and type(gameFields) == "table" then
            for _, f in pairs(gameFields) do
                local okPoly, poly = pcall(function()
                    return verticesToPolygon(f:getDensityMapPolygon():getVerticesList())
                end)
                if okPoly and poly ~= nil then
                    local okId, id = pcall(function() return f:getId() end)
                    if okId and id ~= nil then
                        -- f.posX/posZ is the field position the game itself publishes and the one
                        -- Courseplay anchors its detection to (CpFieldUtil.saveNextField).
                        local desc = makeDescriptor("game", id, tostring(id), poly, f.posX, f.posZ)
                        if desc ~= nil then
                            fields[desc.key] = desc
                            table.insert(order, desc.key)
                        end
                    end
                end
            end
        end
    end

    -- Courseplay's custom fields. Only reachable through the CP env bridge, and only once CP has
    -- finished loading -- a nil manager here is normal early on, not an error.
    local env = self.getCpEnv(vehicle)
    local cfm = env ~= nil and env.g_customFieldManager or nil
    if cfm ~= nil and type(cfm.fields) == "table" then
        for _, f in pairs(cfm.fields) do
            local okPoly, poly = pcall(function() return verticesToPolygon(f:getVertices()) end)
            if okPoly and poly ~= nil then
                local name = "?"
                local okName, n = pcall(function() return f:getName() end)
                if okName and n ~= nil then name = tostring(n) end
                -- CustomField:getCenter is a plain vertex average, so it is offered as a hint and
                -- discarded by makeDescriptor whenever it falls outside the drawn boundary.
                local ax, az = nil, nil
                local okC, cx0, cz0 = pcall(function() return f:getCenter() end)
                if okC then ax, az = cx0, cz0 end
                local desc = makeDescriptor("custom", name, name, poly, ax, az)
                if desc ~= nil then
                    fields[desc.key] = desc
                    table.insert(order, desc.key)
                end
            end
        end
    end

    -- Map fields first in numeric order, then custom fields by name, so the list reads the way the
    -- map does rather than in whatever order the managers happened to store things.
    table.sort(order, function(a, b)
        local fa, fb = fields[a], fields[b]
        if fa.kind ~= fb.kind then return fa.kind == "game" end
        local na, nb = tonumber(fa.name), tonumber(fb.name)
        if na ~= nil and nb ~= nil then return na < nb end
        return tostring(fa.name) < tostring(fb.name)
    end)

    self.fields         = fields
    self.fieldOrder     = order
    self.builtWithCpEnv = (env ~= nil)
    FieldQueue.vlog(string.format("[FieldQueue] Field catalogue: %d fields (%s custom fields)",
        #order, cfm ~= nil and "incl." or "no"))
    return fields
end

function FieldQueueFields:invalidate()
    self.fields         = nil
    self.fieldOrder     = nil
    self.builtWithCpEnv  = nil
    self.markersByField  = nil
    self.fieldByMarker   = nil
    self.markerPositions = nil
end

function FieldQueueFields:getFields(vehicle)
    -- Rebuild when we have nothing, or exactly once more when Courseplay first becomes reachable.
    -- A catalogue built before CP finished loading contains no custom fields, and caching that for
    -- the rest of the session would hide them entirely on maps that depend on them. The
    -- builtWithCpEnv flag (not "did we find any custom fields") is what stops this retrying
    -- forever on maps that simply have none.
    if self.fields == nil or (not self.builtWithCpEnv and self.getCpEnv(vehicle) ~= nil) then
        self:buildCatalogue(vehicle)
    end
    return self.fields, self.fieldOrder
end

function FieldQueueFields:getField(key, vehicle)
    local fields = self:getFields(vehicle)
    return fields[key]
end

-- Which field is at this world position? Used by the map picker for click-anywhere-in-the-field,
-- alongside hotspot clicks. Custom fields win a tie: they are drawn on top of map fields and a
-- player who went to the trouble of drawing one means to use it.
function FieldQueueFields:getFieldAtWorldPosition(x, z, vehicle)
    local fields, order = self:getFields(vehicle)
    local hit = nil
    for _, key in ipairs(order) do
        local f = fields[key]
        local b = f.bounds
        if x >= b.minX and x <= b.maxX and z >= b.minZ and z <= b.maxZ then
            if isPointInPolygon(f.polygon, x, z) then
                if f.kind == "custom" then return f end
                hit = hit or f
            end
        end
    end
    return hit
end

--------------------------------------------------------
-- AutoDrive marker resolution
--------------------------------------------------------

-- Read AD's live markers together with their waypoint coordinates. FieldQueue.adMarkers keeps only
-- name and group (that is all the old name-driven UI needed), so this reads the graph directly
-- rather than extending that structure -- the two serve different callers and different lifetimes.
local function readAdMarkerPositions(vehicle)
    if not hasAdMethods(vehicle) then
        vehicle = findBridgeVehicle(hasAdMethods)
    end
    local getAdEnv = FieldQueue.getAdEnvForFields
    local env = (getAdEnv ~= nil and vehicle ~= nil) and getAdEnv(vehicle) or nil
    if env == nil or env.ADGraphManager == nil then return nil end

    local ok, markers = pcall(function() return env.ADGraphManager:getMapMarkers() end)
    if not ok or type(markers) ~= "table" then return nil end

    local out = {}
    for _, m in pairs(markers) do
        if type(m) == "table" and m.name ~= nil and m.id ~= nil then
            local okWp, wp = pcall(function() return env.ADGraphManager:getWayPointById(m.id) end)
            if okWp and type(wp) == "table" and wp.x ~= nil and wp.z ~= nil then
                table.insert(out, {
                    name  = m.name,
                    group = m.group or "All",
                    x     = wp.x,
                    z     = wp.z,
                })
            end
        end
    end
    return out
end

-- Last-tier fallback: does the marker name carry this field's number? Matched on a whole-number
-- boundary so "Feld 1" does not claim field 12, and only ever used when position said nothing.
local function nameMentionsField(markerName, fieldName)
    local n = tonumber(fieldName)
    if n == nil then return false end
    for token in tostring(markerName):gmatch("%d+") do
        if tonumber(token) == n then return true end
    end
    return false
end

-- Resolve every AD marker to a field. Returns field key -> array of markers (best match first)
-- and marker name -> array of field keys.
--
-- A field can have many markers: big fields often have several entrances and the player should be
-- offered all of them, not whichever one we happened to pick. A marker can also serve several
-- fields, but ONLY when its name says so ("F-200/201"); position alone attaches it to one field,
-- otherwise every marker on a dense map would be offered for all its neighbours.
function FieldQueueFields:resolveMarkers(vehicle)
    local markers = readAdMarkerPositions(vehicle)
    if markers == nil then
        FieldQueue.vlog("[FieldQueue] Marker resolution skipped: no live AutoDrive graph")
        return nil, nil
    end

    local fields, order = self:getFields(vehicle)
    local byField, byMarker = {}, {}
    local r = self.NEAR_RADIUS

    for _, m in ipairs(markers) do
        -- 1. Collect everything within reach, not just the nearest. A marker sitting between two
        --    adjacent fields is the normal case on a dense map, and silently taking the closer one
        --    is how field 250's own marker ended up attached to field 198.
        local candidates = {}
        for _, key in ipairs(order) do
            local f = fields[key]
            local b = f.bounds
            -- Cheap rejection first: only fields whose bbox (grown by the radius) contains the
            -- marker can possibly match, which keeps the polygon walk off the other 200 fields.
            if m.x >= b.minX - r and m.x <= b.maxX + r
                    and m.z >= b.minZ - r and m.z <= b.maxZ + r then
                local d = distToPolygon(f.polygon, m.x, m.z)
                if d <= 0 then
                    table.insert(candidates, { key = key, tier = self.TIER_ON, dist = 0 })
                elseif d <= r then
                    table.insert(candidates, { key = key, tier = self.TIER_NEAR, dist = d })
                end
            end
        end

        -- 2. Does the name single any of them out? A marker called "F-250" is the player stating
        --    which field it serves, and that beats being a couple of metres closer to the
        --    neighbour. Applied only among candidates position already allows, so a name can
        --    refine the answer but never invent a match on the far side of the map -- which is
        --    what keeps an incidental number like "Hof-252" from claiming a distant field 252.
        local named = {}
        for _, c in ipairs(candidates) do
            if nameMentionsField(m.name, fields[c.key].name) then
                table.insert(named, c)
            end
        end

        local chosen
        if #named > 0 then
            -- Several named at once: the marker serves them all ("F-200/201"). Attaching it to
            -- just one of them left the other field with no marker at all.
            chosen = named
        elseif #candidates > 0 then
            table.sort(candidates, function(a, b)
                if a.tier ~= b.tier then return a.tier > b.tier end
                return a.dist < b.dist
            end)
            chosen = { candidates[1] }
        else
            -- Nothing positional at all: last resort, the field number in the marker name.
            chosen = {}
            for _, key in ipairs(order) do
                if nameMentionsField(m.name, fields[key].name) then
                    table.insert(chosen, { key = key, tier = self.TIER_NAME, dist = math.huge })
                    break
                end
            end
        end

        for _, c in ipairs(chosen) do
            byField[c.key] = byField[c.key] or {}
            table.insert(byField[c.key], {
                name  = m.name,
                group = m.group,
                tier  = c.tier,
                dist  = c.dist,
            })
            byMarker[m.name] = byMarker[m.name] or {}
            table.insert(byMarker[m.name], c.key)
        end
    end

    -- Best match first within each field: stronger tier wins, then shorter distance.
    for _, list in pairs(byField) do
        table.sort(list, function(a, b)
            if a.tier ~= b.tier then return a.tier > b.tier end
            if a.dist ~= b.dist then return a.dist < b.dist end
            return a.name < b.name
        end)
    end

    self.markersByField = byField
    self.fieldByMarker  = byMarker
    return byField, byMarker
end

-- Every AutoDrive destination with its position, cached. Exposed because the map page needs to
-- answer "which destination did the player just click near?", which is the only way of choosing one
-- that scales: this map has around 250 markers, and cycling a selector through them is unusable.
function FieldQueueFields:getMarkerPositions(vehicle)
    if self.markerPositions == nil then
        self.markerPositions = readAdMarkerPositions(vehicle) or {}
    end
    return self.markerPositions
end

-- Distance from a point to a field's BOUNDARY (0 when inside it). Distance to the centre is the
-- wrong measure for ranking destinations: on a 20 ha field the centre can be 300 m from an
-- entrance that is right on the edge.
function FieldQueueFields:distanceToField(key, x, z, vehicle)
    local f = self:getField(key, vehicle)
    if f == nil then return nil end
    return distToPolygon(f.polygon, x, z)
end

-- Nearest destination to a point, within maxDist metres. Returns the marker and the distance.
function FieldQueueFields:getNearestMarker(x, z, vehicle, maxDist)
    local best, bestD = nil, (maxDist or 150)
    for _, m in ipairs(self:getMarkerPositions(vehicle)) do
        local dx, dz = m.x - x, m.z - z
        local d = math.sqrt(dx * dx + dz * dz)
        if d <= bestD then best, bestD = m, d end
    end
    return best, bestD
end

function FieldQueueFields:getMarkersForField(key, vehicle)
    if self.markersByField == nil then self:resolveMarkers(vehicle) end
    return self.markersByField ~= nil and self.markersByField[key] or nil
end

-- The single best marker for a field, or nil. This is what the UI pre-selects when a field is
-- picked; it is always shown and always overridable, never applied silently.
-- World position of an AutoDrive destination, by name. nil, nil when it is not in the graph.
function FieldQueueFields:getMarkerPosition(name, vehicle)
    if name == nil or name == "" then return nil, nil end
    for _, m in ipairs(self:getMarkerPositions(vehicle)) do
        if m.name == name then return m.x, m.z end
    end
    return nil, nil
end

function FieldQueueFields:getBestMarkerForField(key, vehicle)
    local list = self:getMarkersForField(key, vehicle)
    return list ~= nil and list[1] or nil
end

--------------------------------------------------------
-- Console command
--------------------------------------------------------

local TIER_NAMES = { [1] = "name", [2] = "near", [3] = "on-field" }

-- fqFields -- dump the catalogue and the resolved markers. This exists to be run on real maps:
-- marker placement conventions vary wildly and the only honest way to tune NEAR_RADIUS is to look
-- at what it actually matched.
function FieldQueueFields:dumpCmd(filter)
    local vehicle = FieldQueue:getEnteredVehicle()
    self:invalidate()
    local fields, order = self:getFields(vehicle)
    local byField = self:resolveMarkers(vehicle)

    if order == nil or #order == 0 then
        print("[FieldQueue] No fields found.")
        return
    end

    -- Report the vehicles the BRIDGES went through, not the one the player is sitting in: naming
    -- the latter said "vehicle: none" on foot, which read as "nothing to bridge through" when the
    -- real problem was that we never looked past the entered vehicle.
    local cpVeh = findBridgeVehicle(hasCpMethods)
    local adVeh = findBridgeVehicle(hasAdMethods)
    print(string.format("[FieldQueue] %d fields (radius %.0f m)", #order, self.NEAR_RADIUS))
    print(string.format("[FieldQueue]   CP bridge: %s   AD bridge: %s",
        cpVeh ~= nil and cpVeh:getName() or "NONE (no custom fields listed)",
        adVeh ~= nil and adVeh:getName() or "NONE (markers unresolved)"))
    if byField == nil then
        print("[FieldQueue]   (no live AutoDrive graph -- markers unresolved)")
    end

    local shown, matched = 0, 0
    for _, key in ipairs(order) do
        local f = fields[key]
        if filter == nil or tostring(f.name):find(tostring(filter), 1, true) ~= nil then
            shown = shown + 1
            local list = byField ~= nil and byField[key] or nil
            -- The anchor, not the centroid: this is the point generation actually starts from, so
            -- it is the one worth being able to check against the map.
            print(string.format("  %-14s %-7s %s  x=%.0f z=%.0f  %d marker(s)",
                f.key, f.kind, f.isOwned and "owned " or "-     ", f.dx, f.dz,
                list ~= nil and #list or 0))
            if list ~= nil then
                matched = matched + 1
                for _, mk in ipairs(list) do
                    print(string.format("      %-28s [%s] %s%s",
                        mk.name, mk.group, TIER_NAMES[mk.tier] or "?",
                        mk.dist < math.huge and string.format(" %.0fm", mk.dist) or ""))
                end
            end
        end
    end
    print(string.format("[FieldQueue] %d shown, %d with at least one marker", shown, matched))
end

addConsoleCommand("fqFields", "FieldQueue: list fields and their AutoDrive markers [filter]",
    "dumpCmd", FieldQueueFields)
