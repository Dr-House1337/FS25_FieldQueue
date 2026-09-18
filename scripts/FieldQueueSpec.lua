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
end

function FieldQueueSpec.registerEventListeners(vehicleType)
    SpecializationUtil.registerEventListener(vehicleType, "onLoad",                 FieldQueueSpec)
    SpecializationUtil.registerEventListener(vehicleType, "onDelete",               FieldQueueSpec)
    SpecializationUtil.registerEventListener(vehicleType, "onCpFinished",           FieldQueueSpec)
    SpecializationUtil.registerEventListener(vehicleType, "onUpdate",               FieldQueueSpec)
    SpecializationUtil.registerEventListener(vehicleType, "onStopAutoDrive",        FieldQueueSpec)
    SpecializationUtil.registerEventListener(vehicleType, "onRegisterActionEvents", FieldQueueSpec)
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
    local jobIndex = (queue ~= nil and queue.currentJobIndex) or 1
    -- Prefer the job the player highlighted in the menu, so Alt-C continues from the selected job
    -- instead of always the first. Captured on menu close (client-side, per vehicle); clamped here.
    if FieldQueue.menuJobSel ~= nil and FieldQueue.menuJobSel[self] ~= nil
            and queue ~= nil and queue.jobs ~= nil
            and FieldQueue.menuJobSel[self] >= 1 and FieldQueue.menuJobSel[self] <= #queue.jobs then
        jobIndex = FieldQueue.menuJobSel[self]
    end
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
    -- Client-side menu-selection memory (set in FieldQueuePDAFrame:onFrameClose) is keyed by this
    -- vehicle object too -- clean it so a sold vehicle's table isn't pinned for the session.
    if FieldQueue.menuJobSel ~= nil then
        FieldQueue.menuJobSel[self] = nil
    end
end

-- Persist the vehicle's queue (jobs + progress) into the savegame. Called automatically by
-- Vehicle:saveToXMLFile on every game save (manual + autosave → covers server crashes).
function FieldQueueSpec:saveToXMLFile(xmlFile, key, usedModNames)
    if not g_currentMission:getIsServer() then return end
    local queue = FieldQueue.queues[self]
    if queue == nil or queue.jobs == nil or #queue.jobs == 0 then return end
    -- Only auto-persist a run that's actually in progress (running, or restored-and-resumable). A
    -- finished or never-started queue must not linger across a save/reload -- it would otherwise
    -- reappear when you go to build a new one. Use the named Save/Load to keep a recipe on purpose.
    if not (queue.isRunning or queue.resumable) then return end
    local base = key .. ".fieldQueue"
    xmlFile:setValue(base .. "#isRunning",       queue.isRunning == true)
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

    local jobs = {}
    local i = 0
    while true do
        local job = FieldQueue.readJobFromXml(xmlFile, string.format("%s.job(%d)", base, i))
        if job == nil then break end
        table.insert(jobs, job)
        i = i + 1
    end
    if #jobs == 0 then return end

    local wasRunning = xmlFile:getValue(base .. "#isRunning", false)
    local queue = FieldQueue:getOrCreateQueue(self)
    queue.jobs            = jobs
    queue.currentJobIndex = math.min(math.max(xmlFile:getValue(base .. "#currentJobIndex", 1), 1), #jobs)
    queue.state           = xmlFile:getValue(base .. "#state", FieldQueue.STATE.IDLE)
    queue.isRunning       = false                 -- never auto-run on load
    queue.resumable       = wasRunning            -- smart Start will continue from progress
    queue.resumeCpWaypointIx = xmlFile:getValue(base .. "#cpWaypointIx")  -- CP continue waypoint
    FieldQueue.vlog(string.format("[FieldQueue] Queue loaded for %s: %d jobs, job %d, resumable=%s, cpWaypointIx=%s",
        self:getFullName() or "vehicle", #jobs, queue.currentJobIndex, tostring(queue.resumable),
        tostring(queue.resumeCpWaypointIx)))
end

function FieldQueueSpec.registerFunctions(vehicleType)
end

function FieldQueueSpec.registerOverwrittenFunctions(vehicleType)
    SpecializationUtil.registerOverwrittenFunction(vehicleType, "stopCurrentAIJob", FieldQueueSpec.stopCurrentAIJob)
end

-- A manual Courseplay stop (HUD stop button or CP keybind) ends the AI job with
-- AIMessageSuccessStoppedByUser. Treat that like a manual AutoDrive stop: abort the queue, instead of
-- letting CP's onCpFinished make the queue think the field is finished and drive on to the next job.
-- A natural field finish ends with a different message, so it still advances the queue normally.
-- Server-side only (queue state is server-authoritative); the stopped state syncs to clients.
function FieldQueueSpec:stopCurrentAIJob(superFunc, message, ...)
    if g_currentMission:getIsServer() and message ~= nil and message.isa ~= nil
            and AIMessageSuccessStoppedByUser ~= nil and message:isa(AIMessageSuccessStoppedByUser) then
        local queue = FieldQueue.queues[self]
        if queue ~= nil and queue.isRunning then
            FieldQueue.vlog(string.format("[FieldQueue] CP stopped by user -- aborting queue for %s",
                self:getFullName() or "vehicle"))
            FieldQueue:stopQueue(self)
        end
    end
    return superFunc(self, message, ...)
end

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
            FieldQueue.vlog(string.format("[FieldQueue] AD unload run done, CP restart pending for %s", self:getFullName()))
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
    if queue == nil or not queue.isRunning then return end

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
                            self:startCpAtLastWp()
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

            -- AD returned from CP-triggered unload run → restart CP on the same course.
            if queue.cpRestartPending then
                queue.cpRestartPending = false
                queue.cpStopTimer = 0
                local job = queue.jobs[queue.currentJobIndex]
                if job ~= nil then
                    FieldQueue.vlog(string.format("[FieldQueue] Restarting CP after AD unload run for %s", self:getFullName()))
                    FieldQueue:startCpForJob(self, job.cpCourseName)
                end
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

    -- UNLOADER_WAIT: parked at (or driving to) the wait point. Engage AD MODE_UNLOAD the moment the
    -- harvester is actually cutting our field; AD then owns serving + dumping + the early-call rotation.
    if queue.state == FieldQueue.STATE.UNLOADER_WAIT then
        local job = queue.jobs[queue.currentJobIndex]
        if job ~= nil and FieldQueue:harvesterWorkingField(job.adTargetName) then
            FieldQueue.vlog(string.format("[FieldQueue][UL] %s ENGAGE (harvester cutting '%s')",
                self:getFullName() or "vehicle", tostring(job.adTargetName)))
            FieldQueue:startUnloaderServe(self, queue, job)
        end
        return
    end

    -- UNLOADER_CYCLE: serving via AD. Just confirm MODE_UNLOAD actually started; completion/recall is
    -- driven by the harvester's finish signal (holdUnloaders / notifyUnloaders), not polled here, and
    -- AD's own dump/return stops mid-cycle must be ignored.
    if queue.state == FieldQueue.STATE.UNLOADER_CYCLE then
        if self.ad == nil or self.ad.stateModule == nil then return end
        if not queue.adWasActive then
            queue.adWaitTime = (queue.adWaitTime or 0) + dt
            if self.ad.stateModule:isActive() then
                queue.adWasActive = true
                queue.adWaitTime  = 0
            elseif queue.adWaitTime > 30000 then
                FieldQueue:handleError(self, g_i18n:getText("fq_errUnloaderNoStart"))
            end
        end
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
        else
            queue.fertilizeStallTimer = (queue.fertilizeStallTimer or 0) + dt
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
