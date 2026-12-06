-- FieldQueueSpec.lua
-- Vehicle specialization for FieldQueue

FieldQueueSpec = {}

-- Savegame key: must match the spec name this is added to vehicle types as
-- (g_currentModName .. ".FieldQueueSpec"), so onLoad reads back what saveToXMLFile wrote.
FieldQueueSpec.SPEC_NAME = (g_currentModName or "FS25_FieldQueue") .. ".FieldQueueSpec"
FieldQueueSpec.KEY       = "." .. FieldQueueSpec.SPEC_NAME

function FieldQueueSpec.prerequisitesPresent(specializations)
    return true
end

function FieldQueueSpec.initSpecialization()
    local schema = Vehicle.xmlSchemaSavegame
    local base   = "vehicles.vehicle(?)" .. FieldQueueSpec.KEY .. ".fieldQueue"
    schema:register(XMLValueType.BOOL,   base .. "#isRunning",       "FieldQueue was running")
    schema:register(XMLValueType.BOOL,   base .. "#resumable",       "FieldQueue was paused with progress")
    schema:register(XMLValueType.INT,    base .. "#currentJobIndex", "FieldQueue current job index")
    schema:register(XMLValueType.STRING, base .. "#state",           "FieldQueue state")
    schema:register(XMLValueType.INT,    base .. "#cpWaypointIx",    "CP continue waypoint for resume")
    schema:register(XMLValueType.STRING, base .. ".job(?)#adTargetName",   "AD target marker")
    schema:register(XMLValueType.STRING, base .. ".job(?)#cpCourseName",   "CP course name")
    schema:register(XMLValueType.BOOL,   base .. ".job(?)#reverseOnField", "Reverse on field")
    schema:register(XMLValueType.STRING, base .. ".job(?)#adReturnName",   "AD return marker")
    schema:register(XMLValueType.INT,    base .. ".job(?)#adMode",         "AD mode")
    schema:register(XMLValueType.STRING, base .. ".job(?)#adSecondName",   "AD second marker")
    schema:register(XMLValueType.STRING, base .. ".job(?)#fillTypeName",   "Fill type name")
    schema:register(XMLValueType.STRING, base .. ".job(?)#adWaitName",      "Combine-unloader crew wait marker")
    schema:register(XMLValueType.STRING, base .. ".job(?)#seedFruit",       "Crop a sowing machine is set to")
    schema:register(XMLValueType.BOOL,   base .. ".job(?)#missionFull",     "On a contract field: work past 100 %")
    -- What the map page needs to show a restored queue back; absent from older saves.
    schema:register(XMLValueType.STRING, base .. ".job(?)#fieldKey",       "Field the job was built from")
    schema:register(XMLValueType.FLOAT,  base .. ".job(?)#courseWidth",    "Work width of the job's course")
    -- A harvester's unloader crew (FieldQueue:setCrew), kept whether or not a queue runs.
    schema:register(XMLValueType.STRING, base .. ".crew#dump",             "Where the unloaders dump")
    schema:register(XMLValueType.STRING, base .. ".crew.unloader(?)#id",   "Unloader vehicle (unique id)")
end

function FieldQueueSpec.registerEventListeners(vehicleType)
    SpecializationUtil.registerEventListener(vehicleType, "onLoad",                 FieldQueueSpec)
    SpecializationUtil.registerEventListener(vehicleType, "onDelete",               FieldQueueSpec)
    SpecializationUtil.registerEventListener(vehicleType, "onCpFinished",           FieldQueueSpec)
    SpecializationUtil.registerEventListener(vehicleType, "onUpdate",               FieldQueueSpec)
    SpecializationUtil.registerEventListener(vehicleType, "onStopAutoDrive",        FieldQueueSpec)
    SpecializationUtil.registerEventListener(vehicleType, "onRegisterActionEvents", FieldQueueSpec)
    SpecializationUtil.registerEventListener(vehicleType, "onWriteStream",          FieldQueueSpec)
    SpecializationUtil.registerEventListener(vehicleType, "onReadStream",           FieldQueueSpec)
end

-- Join-time sync of this vehicle's queue. The change event (FQQueueUpdateEvent) reaches only the
-- clients present when the change happened; a player joining while a queue runs would otherwise
-- see an idle vehicle until the next state change, and could start a second queue over it. Same
-- encoding as the change event, through FQNet, so the two cannot disagree.
-- Guarded by direction exactly as the base game's own specializations are (Cover, RidgeMarker):
-- written only towards a client, read only from the server.
function FieldQueueSpec:onWriteStream(streamId, connection)
    if not connection:getIsServer() then
        FQNet.writeQueue(streamId, FieldQueue.queues[self])
    end
end

function FieldQueueSpec:onReadStream(streamId, connection)
    if connection:getIsServer() then
        local queue = FQNet.readQueue(streamId)
        if queue ~= nil then
            FieldQueue.queues[self] = queue
        end
    end
end

-- Register the FQ_CONTINUE keybind on the entered vehicle so the player can adopt a manually-started
-- Courseplay run into the queue without opening the menu (the "Continue" action moved out of the GUI
-- into a rebindable key — see modDesc <inputBinding>). Continues from the queue's current job.
function FieldQueueSpec:onRegisterActionEvents(isActiveForInput, isActiveForInputIgnoreSelection)
    if not self.isClient then return end
    if InputAction.FQ_CONTINUE == nil then return end
    -- Only the root/driven vehicle owns the keybind, never an attachment (e.g. a forage header):
    -- registering it on both makes the input system see a conflict and drop the binding entirely.
    if self.getRootVehicle ~= nil and self:getRootVehicle() ~= self then return end
    self.fqActionEvents = self.fqActionEvents or {}
    self:clearActionEventsTable(self.fqActionEvents)
    -- Gate exactly like Courseplay's own hotkeys: getIsActiveForInput(true, true) stays true even while
    -- a helper (CP/AD) drives the vehicle the player is sitting in. The isActiveForInputIgnoreSelection
    -- PARAMETER flips to false on AI takeover, which wiped this keybind at the one moment it's needed --
    -- to hand a manually-started CP run to the queue.
    if not self:getIsActiveForInput(true, true) then return end
    -- HIGH priority + visible so the bindings show in the F1 help list even while CP/AD is driving
    -- (during AI the help menu only surfaces higher-priority action events).
    local function registerFq(action, handler, textKey)
        if action == nil then return end
        local ok, eventId = self:addActionEvent(self.fqActionEvents, action, self, handler, false, true, false, true, nil)
        if ok and eventId ~= nil then
            g_inputBinding:setActionEventText(eventId, g_i18n:getText(textKey))
            if GS_PRIO_HIGH ~= nil then
                g_inputBinding:setActionEventTextPriority(eventId, GS_PRIO_HIGH)
            end
            g_inputBinding:setActionEventTextVisibility(eventId, true)
        end
    end
    registerFq(InputAction.FQ_CONTINUE,    FieldQueueSpec.onActionContinue,   "input_FQ_CONTINUE")
    -- Manual-supplier hotkeys (pressed in the worker): advance / send-home the suppliers paired to
    -- this vehicle's AD target. See FieldQueue:advanceSuppliersForWorker / :endSuppliersForWorker.
    registerFq(InputAction.FQ_SUPPLY_NEXT, FieldQueueSpec.onActionSupplyNext, "input_FQ_SUPPLY_NEXT")
    registerFq(InputAction.FQ_SUPPLY_END,  FieldQueueSpec.onActionSupplyEnd,  "input_FQ_SUPPLY_END")
end

function FieldQueueSpec.onActionSupplyNext(self, actionName, inputValue, callbackState, isAnalog)
    FieldQueue:advanceSuppliersForWorker(self)
end

function FieldQueueSpec.onActionSupplyEnd(self, actionName, inputValue, callbackState, isAnalog)
    FieldQueue:endSuppliersForWorker(self)
end

function FieldQueueSpec.onActionContinue(self, actionName, inputValue, callbackState, isAnalog)
    local queue = FieldQueue.queues[self]
    -- The queue's own current job. Choosing a different one is the map page's run button.
    local jobIndex = (queue ~= nil and queue.currentJobIndex) or 1
    local cpActive = self.getIsCpFieldWorkActive ~= nil and self:getIsCpFieldWorkActive()
    -- Give feedback on the client where Alt-C was pressed: on a dedicated server continueFromJob runs
    -- server-side and its notifications never reach the client, so without this Alt-C looks silent.
    if not cpActive then
        g_currentMission:addIngameNotification(FSBaseMission.INGAME_NOTIFICATION_CRITICAL,
            "[FieldQueue] " .. g_i18n:getText("fq_notifContinueNoCp"))
        return
    end
    FieldQueue:continueFromJob(self, jobIndex)
end

-- Drop the queue reference when the vehicle is sold/deleted so FieldQueue.queues doesn't
-- accumulate dangling entries on a long-running (dedicated) server. The engine stops the
-- vehicle's AI/AD/CP on deletion, so there's nothing else to tear down here.
function FieldQueueSpec:onDelete()
    if FieldQueue.queues ~= nil then
        FieldQueue.queues[self] = nil
    end
end

-- Persist the vehicle's queue (jobs + progress) into the savegame. Called automatically by
-- Vehicle:saveToXMLFile on every game save (manual + autosave → covers server crashes).
-- A harvester's unloader crew, by savegame id: the unloaders may load after the harvester, so they
-- are looked up again on first use (FieldQueue:crewVehicles).
function FieldQueueSpec.saveCrew(xmlFile, base, queue)
    if queue.crew == nil then return end
    local i = 0
    for _, v in ipairs(FieldQueue:crewVehicles(queue)) do
        local id = FieldQueue.vehicleUniqueId(v)
        if id ~= nil then
            xmlFile:setValue(string.format("%s.crew.unloader(%d)#id", base, i), id)
            i = i + 1
        end
    end
    if i > 0 or queue.crew.dumpName ~= nil then
        xmlFile:setValue(base .. ".crew#dump", queue.crew.dumpName or "")
    end
end

function FieldQueueSpec.loadCrew(vehicle, xmlFile, base)
    local dump = xmlFile:getValue(base .. ".crew#dump")
    local ids, i = {}, 0
    while true do
        local id = xmlFile:getValue(string.format("%s.crew.unloader(%d)#id", base, i))
        if id == nil then break end
        table.insert(ids, id)
        i = i + 1
    end
    if dump == nil and #ids == 0 then return end
    local queue = FieldQueue:getOrCreateQueue(vehicle)
    queue.crew = { dumpName = (dump ~= nil and dump ~= "") and dump or nil, uniqueIds = ids }
end

function FieldQueueSpec:saveToXMLFile(xmlFile, key, usedModNames)
    if not g_currentMission:getIsServer() then return end
    local queue = FieldQueue.queues[self]
    if queue == nil then return end
    local base = key .. ".fieldQueue"
    -- The crew is remembered whether or not a queue runs.
    FieldQueueSpec.saveCrew(xmlFile, base, queue)
    if queue.jobs == nil or #queue.jobs == 0 then return end
    -- Only auto-persist a run that's actually in progress (running, or restored-and-resumable). A
    -- finished or never-started queue must not linger across a save/reload -- it would otherwise
    -- reappear when you go to build a new one. Use the named Save/Load to keep a recipe on purpose.
    if not (queue.isRunning or queue.resumable) then return end
    xmlFile:setValue(base .. "#isRunning",       queue.isRunning == true)
    -- A paused queue is saved because it is resumable; without this flag the next load read
    -- "not running" and offered Start (from job 1) where Continue was meant.
    xmlFile:setValue(base .. "#resumable",       queue.resumable == true)
    xmlFile:setValue(base .. "#currentJobIndex", queue.currentJobIndex or 1)
    xmlFile:setValue(base .. "#state",           tostring(queue.state or FieldQueue.STATE.IDLE))

    -- Persist CP's continue-waypoint ONLY for plain fieldwork (CP_WORKING). CP records it itself
    -- only when its strategy is torn down (stop/finish), not on a mid-field save, so we force the
    -- live strategy to remember now and resume restores it (rememberCpLastWaypointIx -> startCpAtLastWp).
    -- The cycle modes (forage/fertilize) are skipped on purpose: at save time the vehicle may be
    -- mid-refill/transit, where the remembered waypoint is stale (from an earlier pass) and would make
    -- CP resume in the middle of the field. Those modes re-dispatch the field from the start instead.
    if queue.state == FieldQueue.STATE.CP_WORKING and self.getCpDriveStrategy ~= nil then
        local strategy = self:getCpDriveStrategy()
        if strategy ~= nil and strategy.rememberWaypointToContinueFieldWork ~= nil then
            strategy:rememberWaypointToContinueFieldWork()
            if self.getCpLastRememberedWaypointIx ~= nil then
                local ix = self:getCpLastRememberedWaypointIx()
                if ix ~= nil then
                    xmlFile:setValue(base .. "#cpWaypointIx", ix)
                    FieldQueue.vlog(string.format("[FieldQueue] CP progress saved for %s: waypoint %d",
                        self:getFullName() or "vehicle", ix))
                end
            end
        end
    end

    for i, job in ipairs(queue.jobs) do
        FieldQueue.writeJobToXml(xmlFile, string.format("%s.job(%d)", base, i - 1), job)
    end
end

-- Restore the queue on load. We never auto-start (AI workers don't resume on load); a queue
-- that was running becomes "resumable" so the player's next Start continues from progress.
function FieldQueueSpec:onLoad(savegame)
    if savegame == nil or savegame.resetVehicles then return end
    if not g_currentMission:getIsServer() then return end
    local xmlFile = savegame.xmlFile
    local base    = savegame.key .. FieldQueueSpec.KEY .. ".fieldQueue"
    FieldQueueSpec.loadCrew(self, xmlFile, base)

    local jobs = {}
    local i = 0
    while true do
        local job = FieldQueue.readJobFromXml(xmlFile, string.format("%s.job(%d)", base, i))
        if job == nil then break end
        table.insert(jobs, job)
        i = i + 1
    end
    if #jobs == 0 then return end

    local wasRunning   = xmlFile:getValue(base .. "#isRunning", false)
    local wasResumable = xmlFile:getValue(base .. "#resumable", false)
    local queue = FieldQueue:getOrCreateQueue(self)
    queue.jobs            = jobs
    queue.currentJobIndex = math.min(math.max(xmlFile:getValue(base .. "#currentJobIndex", 1), 1), #jobs)
    queue.state           = xmlFile:getValue(base .. "#state", FieldQueue.STATE.IDLE)
    queue.isRunning       = false                 -- never auto-run on load
    queue.resumable       = wasRunning or wasResumable   -- smart Start continues from progress
    queue.resumeCpWaypointIx = xmlFile:getValue(base .. "#cpWaypointIx")  -- CP continue waypoint
    FieldQueue.vlog(string.format("[FieldQueue] Queue loaded for %s: %d jobs, job %d, resumable=%s, cpWaypointIx=%s",
        self:getFullName() or "vehicle", #jobs, queue.currentJobIndex, tostring(queue.resumable),
        tostring(queue.resumeCpWaypointIx)))
end

function FieldQueueSpec.registerFunctions(vehicleType)
end

function FieldQueueSpec.registerOverwrittenFunctions(vehicleType)
end

-- Diagnostic (2026-10-25, a dedicated server): after a field change Courseplay drove the Krone Swadro
-- over the next field with its rotors standing still - the rake had not been turned on - and
-- nothing in the server log said why. While CP works, every implement the AI has to turn on is
-- checked every few seconds; one that is in a work line and has stayed off for
-- TURNED_OFF_REPORT_MS is reported once per field, with the game's own reason (the warning a
-- player gets when the turn-on key is refused: unfold first, not enough power, attach to power)
-- and its fold position against the window in which it may be turned on.
FieldQueueSpec.TURNED_ON_CHECK_MS  = 5000
FieldQueueSpec.TURNED_OFF_REPORT_MS = 20000

function FieldQueueSpec.checkImplementsTurnedOn(vehicle, queue, dt)
    queue.turnOnCheck = (queue.turnOnCheck or 0) + dt
    if queue.turnOnCheck < FieldQueueSpec.TURNED_ON_CHECK_MS then return end
    local step = queue.turnOnCheck
    queue.turnOnCheck = 0
    if vehicle.getChildVehicles == nil then return end
    queue.turnedOff = queue.turnedOff or {}
    for _, impl in ipairs(vehicle:getChildVehicles()) do
        if impl.getIsTurnedOn ~= nil and impl.getAIRequiresTurnOn ~= nil and impl:getAIRequiresTurnOn()
                and impl.getCanToggleTurnedOn ~= nil and impl:getCanToggleTurnedOn() then
            local inLine = impl.getIsAIImplementInLine == nil or impl:getIsAIImplementInLine()
            if impl:getIsTurnedOn() or not inLine then
                if queue.turnedOff[impl] ~= true then queue.turnedOff[impl] = nil end
            elseif queue.turnedOff[impl] ~= true then
                local off = (queue.turnedOff[impl] or 0) + step
                queue.turnedOff[impl] = off
                if off >= FieldQueueSpec.TURNED_OFF_REPORT_MS then
                    queue.turnedOff[impl] = true   -- reported for this field
                    local okCan, can = pcall(function() return impl:getCanBeTurnedOn() end)
                    local okWarn, warn = pcall(function() return impl:getTurnedOnNotAllowedWarning() end)
                    local okPow, powered = pcall(function() return impl:getIsPowered() end)
                    local fold = ""
                    local f = impl.spec_foldable
                    if f ~= nil and f.hasFoldingParts then
                        fold = string.format(", fold %.4f (may turn on within %.3f..%.3f)", f.foldAnimTime or -1,
                            f.turnOnFoldMinLimit or -1, f.turnOnFoldMaxLimit or -1)
                    end
                    print(string.format("[FieldQueue] %s: '%s' is in a work line but has been off for %d s - can be turned on: %s, reason: %s, powered: %s%s",
                        vehicle:getFullName() or "vehicle", impl:getFullName() or "implement", math.floor(off / 1000),
                        okCan and tostring(can) or "?", (okWarn and warn ~= nil) and tostring(warn) or "none given",
                        okPow and tostring(powered) or "?", fold))
                end
            end
        end
    end
end

-- AutoDrive took the vehicle off the field in the middle of Courseplay's work and has brought it
-- back: refuelling or a repair. AutoDrive answers Courseplay's "fuel empty" and "broken" by itself
-- (AutoDrive:onCpFuelEmpty / onCpBroken, when its auto-refuel / auto-repair is on), drives to the
-- station and back to the field destination, and stops there -- in plain fieldwork FieldQueue keeps
-- AutoDrive's hand-back to Courseplay switched off, so carrying on is ours to do.
--
-- CONTINUE, do not start again. This used to load the job's course anew and start it: assigning a
-- course makes Courseplay forget where it was (CpCourseManager:onCpCourseChange clears the
-- remembered waypoint), and the start was at the first waypoint -- so after every refuelling trip
-- the field was worked a second time from the beginning. It shows on long unattended runs, which
-- is when a tank runs dry: "fields get done twice when I am not on the server" (2026-11-24).
-- The course is still on the vehicle and Courseplay remembered its waypoint when it stopped
-- (AIDriveStrategyFieldWorkCourse), so resuming is all it takes.
function FieldQueueSpec.resumeAfterAdTrip(vehicle, queue)
    local job = queue.jobs[queue.currentJobIndex]
    if job == nil then return false end
    local name = vehicle:getFullName() or "vehicle"
    if vehicle.hasCpCourse ~= nil and vehicle:hasCpCourse() then
        print(string.format("[FieldQueue] %s: back from an AutoDrive trip (refuel/repair)", name))
        return FieldQueue:resumeCpAfterTrip(vehicle, queue)
    end
    -- Its course is gone (cleared by hand meanwhile): only then load it again, from the start.
    print(string.format("[FieldQueue] %s: back from an AutoDrive trip without its course - loading it again, the field starts over (job %d/%d)",
        name, queue.currentJobIndex or 0, #queue.jobs))
    return FieldQueue:startCpForJob(vehicle, job.cpCourseName)
end

-- A stop of Courseplay by a player (HUD stop button or CP keybind) is handled in
-- FieldQueue.onAiJobStop, on AISystem.stopJob: on a client's stop the server never calls this
-- vehicle's stopCurrentAIJob, which is where it used to be caught.

-- AutoDrive raises onStopAutoDrive for every stop — natural completion and manual/error stops.
-- InputManager sets isStoppingWithError=true before calling stopAutoDrive() for manual stops.
-- Routing failures also set isStoppingWithError=true in DrivePathModule.
-- Natural route completion leaves isStoppingWithError=false.
function FieldQueueSpec:onStopAutoDrive()
    if not g_currentMission:getIsServer() then return end
    local queue = FieldQueue.queues[self]
    if queue == nil or not queue.isRunning then return end

    -- AD finished an unload run that CP triggered internally → schedule CP restart.
    -- cpRestartPending is consumed by onUpdate next frame; if onCpFinished fires in the
    -- same frame the state will have changed away from CP_WORKING, so there is no race.
    if queue.state == FieldQueue.STATE.CP_WORKING then
        if self.ad ~= nil and not self.ad.isStoppingWithError then
            queue.cpRestartPending = true
            FieldQueue.vlog(string.format("[FieldQueue] AD trip done, CP resume pending for %s", self:getFullName()))
        end
        return
    end

    -- FERTILIZE_CYCLE: AD stops here repeatedly to hand control to CP (initial load and
    -- every refill round-trip). Those are normal handoffs (isStoppingWithError = false)
    -- and are owned by the CP↔AD integration — FieldQueue must not react. Only a genuine
    -- error / manual stop aborts the queue.
    if queue.state == FieldQueue.STATE.FERTILIZE_CYCLE then
        if self.ad ~= nil and self.ad.isStoppingWithError then
            FieldQueue:handleError(self, g_i18n:getText("fq_errAdStoppedFert"))
        end
        return
    end

    -- UNLOADER_CYCLE: AD MODE_UNLOAD stops repeatedly (drive-to-dump, return-to-field) while serving;
    -- UNLOADER_WAIT: arriving at the wait point is a normal stop. Both ignore natural stops -- only a
    -- genuine error / manual stop aborts the queue.
    if queue.state == FieldQueue.STATE.UNLOADER_CYCLE or queue.state == FieldQueue.STATE.UNLOADER_WAIT then
        if self.ad ~= nil and self.ad.isStoppingWithError then
            FieldQueue:handleError(self, g_i18n:getText("fq_errAdStoppedUnloader"))
        end
        return
    end

    -- SUPPLY_CYCLE: AD MODE_PICKUPANDDELIVER stops repeatedly (at the source to load, at the field to
    -- unload) -- those are normal. Only a genuine error / manual stop aborts the queue.
    if queue.state == FieldQueue.STATE.SUPPLY_CYCLE then
        if self.ad ~= nil and self.ad.isStoppingWithError then
            FieldQueue:handleError(self, g_i18n:getText("fq_errAdStoppedSupply"))
        end
        return
    end

    if queue.state ~= FieldQueue.STATE.AD_DRIVING
        and queue.state ~= FieldQueue.STATE.FIELD_CYCLE
        and queue.state ~= FieldQueue.STATE.AD_RETURNING
        and queue.state ~= FieldQueue.STATE.SUPPLY_RETURNING then return end
    if not queue.adWasActive then return end

    if self.ad ~= nil and self.ad.isStoppingWithError then
        FieldQueue:handleError(self, g_i18n:getText("fq_errAdStopped"))
    elseif queue.state == FieldQueue.STATE.FIELD_CYCLE then
        if queue.finalUnloadTriggered then
            queue.adFinishedNaturally = true
        end
    else
        queue.adFinishedNaturally = true
    end
end

function FieldQueueSpec:onUpdate(dt)
    if not g_currentMission:getIsServer() then return end
    local queue = FieldQueue.queues[self]
    if queue == nil then return end
    if not queue.isRunning then
        -- A restored queue whose AutoDrive leg AutoDrive itself resumed after loading.
        FieldQueue:adoptResumedAdLeg(self, queue, dt)
        return
    end

    -- A contract field: Courseplay ends at 100 % (FieldQueue:missionUpdate, "Contracts").
    FieldQueue:missionUpdate(self, queue, dt)

    if queue.state == FieldQueue.STATE.AD_DRIVING
        or queue.state == FieldQueue.STATE.AD_RETURNING
        or queue.state == FieldQueue.STATE.SUPPLY_RETURNING then
        if self.ad == nil or self.ad.stateModule == nil then return end

        if not queue.adWasActive then
            -- Waiting for AD to become active; stop if it never does (can't reach target)
            queue.adWaitTime = (queue.adWaitTime or 0) + dt
            if self.ad.stateModule:isActive() then
                queue.adWasActive = true
                queue.adWaitTime  = 0
            elseif queue.adWaitTime > 30000 then
                FieldQueue:handleError(self, g_i18n:getText("fq_errAdUnreachable"))
            end
            return
        end

        -- onStopAutoDrive sets adFinishedNaturally or calls handleError.
        -- Poll here in case onStopAutoDrive fired before onUpdate in the same frame.
        if queue.adFinishedNaturally and not self.ad.stateModule:isActive() then
            queue.adFinishedNaturally = false
            FieldQueue:onAdFinished(self)
        end
        return
    end

    -- CP state: wait for CP to become active, then detect if it stops without onCpFinished
    if queue.state == FieldQueue.STATE.CP_WORKING then
        if self.getIsCpActive == nil then return end

        if not queue.cpWasActive then
            if self:getIsCpActive() then
                queue.cpWasActive     = true
                queue.turnedOff       = {}   -- FieldQueueSpec.checkImplementsTurnedOn reports once per field
                queue.cpStartTimer    = 0
                queue.cpStopTimer     = 0
                queue.cpResumePending = false
            elseif queue.cpResumePending then
                -- Resume after a reload: don't start CP until it can genuinely start. Right after a
                -- server restart the vehicle/implements/course are still settling, and a start fired
                -- too early no-ops and leaves the queue stuck. Poll getCanStartCpFieldWork(); once
                -- it's ready, fire the start (and re-fire every few seconds until CP actually comes
                -- up). Generous timeout for the cold-restart case.
                queue.cpResumeTimer = (queue.cpResumeTimer or 0) + dt
                local canStart = (self.getCanStartCpFieldWork == nil or self:getCanStartCpFieldWork())
                if canStart then
                    queue.cpFireTimer = (queue.cpFireTimer or 99999) + dt
                    if queue.cpFireTimer >= 3000 then   -- fire immediately when first ready, then every 3s
                        queue.cpFireTimer = 0
                        local job = queue.jobs[queue.currentJobIndex]
                        if self.hasCpCourse ~= nil and self:hasCpCourse() and self.startCpAtLastWp ~= nil then
                            if queue.cpResumeWp ~= nil and self.rememberCpLastWaypointIx ~= nil then
                                self:rememberCpLastWaypointIx(queue.cpResumeWp)
                            end
                            FieldQueue.vlog(string.format("[FieldQueue] Resuming CP for %s at waypoint %s (vehicle ready)",
                                self:getFullName() or "vehicle", tostring(queue.cpResumeWp)))
                            FieldQueue:startCpOnServer(self, true)   -- not self:startCpAtLastWp(): see startCpOnServer
                        elseif job ~= nil then
                            -- Course not on the server's vehicle -> clients load it + start (dedicated server).
                            FieldQueue:startCpForJob(self, job.cpCourseName, true, queue.cpResumeWp)
                            if g_server ~= nil and FQStartCpEvent ~= nil then
                                g_server:broadcastEvent(FQStartCpEvent.new(self, job.cpCourseName))
                            end
                        end
                    end
                end
                if queue.cpResumeTimer > 60000 then
                    FieldQueue:handleError(self, g_i18n:getText("fq_errCpNoStart"))
                end
            else
                -- Normal (fresh) CP start: time out if CP never comes up so the queue can't hang.
                queue.cpStartTimer = (queue.cpStartTimer or 0) + dt
                if queue.cpStartTimer > 30000 then
                    FieldQueue:handleError(self, g_i18n:getText("fq_errCpNoStart"))
                end
            end
            return
        end

        if not self:getIsCpActive() then
            -- If AD is already active, CP handed off for an unload run — not a stop.
            if self.ad ~= nil and self.ad.stateModule ~= nil and self.ad.stateModule:isActive() then
                queue.cpStopTimer = 0
                return
            end

            if queue.cpFinishedNaturally then
                queue.cpFinishedNaturally = false
                queue.cpStopTimer = 0
                return
            end

            -- AutoDrive took the vehicle away mid-field and has brought it back.
            if queue.cpRestartPending then
                queue.cpRestartPending = false
                queue.cpStopTimer = 0
                FieldQueueSpec.resumeAfterAdTrip(self, queue)
                return
            end

            -- Count time CP has been inactive.
            -- Jobs with an unload point get 5 s for CP's native AD handover to start AD.
            -- Jobs without an unload point get 2 s — enough to survive frame-order variance.
            local job = queue.jobs[queue.currentJobIndex]
            local hasUnload = job ~= nil and job.adSecondName ~= nil and job.adSecondName ~= ""
            local timeout   = hasUnload and 5000 or 2000
            queue.cpStopTimer = (queue.cpStopTimer or 0) + dt
            if queue.cpStopTimer >= timeout then
                queue.cpStopTimer = 0
                FieldQueue:handleError(self, g_i18n:getText("fq_errCpStopped"))
            end
        else
            queue.cpStopTimer = 0
            -- Courseplay is working, so there is nothing to restart. Left set, a stale flag would
            -- turn Courseplay's next stop for any other reason into a restart instead of a report.
            queue.cpRestartPending = false
            FieldQueueSpec.checkImplementsTurnedOn(self, queue, dt)
        end
    end

    -- FIELD_CYCLE: wait for AD to start, then wait for finalUnloadTriggered + AD done
    if queue.state == FieldQueue.STATE.FIELD_CYCLE then
        if self.ad == nil or self.ad.stateModule == nil then return end

        if not queue.adWasActive then
            queue.adWaitTime = (queue.adWaitTime or 0) + dt
            if self.ad.stateModule:isActive() then
                queue.adWasActive = true
                queue.adWaitTime  = 0
            elseif queue.adWaitTime > 30000 then
                FieldQueue:handleError(self, g_i18n:getText("fq_errAdUnreachable"))
            end
            return
        end

        if queue.finalUnloadTriggered then
            -- Poll directly — adFinishedNaturally may never be set when AD stops
            -- in the same frame as onCpFinished (ordering race).  Errors are already
            -- handled by onStopAutoDrive → handleError before we get here.
            if not self.ad.stateModule:isActive() then
                queue.adFinishedNaturally = false
                FieldQueue.vlog(string.format("[FieldQueue] FIELD_CYCLE final unload detected for %s, continuing...", self:getFullName()))
                FieldQueue:onAdFinished(self)
            end
        end
        return
    end

    -- Combine unloader, held, on its way, or serving: FieldQueue:ulUpdate decides when it may go to
    -- the harvester's field; AutoDrive does the serving.
    if queue.state == FieldQueue.STATE.UNLOADER_WAIT or queue.state == FieldQueue.STATE.UNLOADER_CYCLE then
        FieldQueue:ulUpdate(self, queue, dt)
        return
    end

    -- SUPPLY_CYCLE: supplier shuttling via AD MODE_PICKUPANDDELIVER. Just confirm AD actually started
    -- (else the source/field markers can't be reached); the shuttle loops on its own after that, and
    -- advance/end are driven by the worker's hotkeys, not polled here.
    if queue.state == FieldQueue.STATE.SUPPLY_CYCLE then
        if self.ad == nil or self.ad.stateModule == nil then return end
        if not queue.adWasActive then
            queue.adWaitTime = (queue.adWaitTime or 0) + dt
            if self.ad.stateModule:isActive() then
                queue.adWasActive = true
                queue.adWaitTime  = 0
            elseif queue.adWaitTime > 30000 then
                FieldQueue:handleError(self, g_i18n:getText("fq_errAdStoppedSupply"))
            end
        else
            -- At the field: below AutoDrive's unload fill level it goes to reload (FieldQueue:supplyUpdate).
            FieldQueue:supplyUpdate(self, queue, dt)
        end
        return
    end

    -- FERTILIZE_CYCLE: owned by the native CP↔AD refill handoff, so AD and CP take turns and
    -- there's no single thing to poll for completion (that's onCpFinished). But if the handoff
    -- breaks — AD ends without CP starting (e.g. the course never loaded) — nothing would advance
    -- or abort the queue and it hangs silently. Guard it: whenever AD or CP is active all is well;
    -- if BOTH stay inactive long enough to be more than a normal handoff gap, abort with a
    -- notification instead of hanging. The threshold is generous so refill round-trips (CP→AD→CP,
    -- including the wait/pathfinding at each handoff) never false-trigger.
    if queue.state == FieldQueue.STATE.FERTILIZE_CYCLE then
        local adActive = self.ad ~= nil and self.ad.stateModule ~= nil and self.ad.stateModule:isActive()
        local cpActive = self.getIsCpActive ~= nil and self:getIsCpActive()
        if adActive or cpActive then
            queue.fertilizeStallTimer = 0
            queue.cycleRescueTried    = false
        else
            queue.fertilizeStallTimer = (queue.fertilizeStallTimer or 0) + dt
            -- Dedicated server only: AutoDrive's hand-off to Courseplay calls startCpAtLastWp on
            -- the server, which is refused there for the reason given at FieldQueue:startCpOnServer.
            -- Both helpers idle for a few seconds with a course on the vehicle is that refusal;
            -- start Courseplay the way that works. Once per idle spell, so a genuine stall still
            -- reaches the error below.
            if g_dedicatedServer ~= nil and not queue.cycleRescueTried and queue.fertilizeStallTimer > 4000
                    and self.hasCpCourse ~= nil and self:hasCpCourse() then
                queue.cycleRescueTried = true
                -- The first start on the field, and every start after fetching lime or fertiliser.
                FieldQueue:resumeCpAfterTrip(self, queue)
            end
            if queue.fertilizeStallTimer > 45000 then
                queue.fertilizeStallTimer = 0
                FieldQueue:handleError(self, g_i18n:getText("fq_errFertStall"))
            end
        end
        return
    end
end

function FieldQueueSpec:onCpFinished()
    if not g_currentMission:getIsServer() then return end
    local queue = FieldQueue.queues[self]
    if queue == nil or not queue.isRunning then return end
    queue.cpFinishedNaturally = true
    FieldQueue.vlog(string.format("[FieldQueue] onCpFinished: %s (state=%s, job=%d/%d)",
        self:getFullName(), queue.state, queue.currentJobIndex, #queue.jobs))
    FieldQueue:onCpJobFinished(self)
end
