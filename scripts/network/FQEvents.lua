-- scripts/network/FQEvents.lua
-- Network events for FieldQueue multiplayer support.

local STATE_TO_INT = { IDLE=0, AD_DRIVING=1, CP_WORKING=2, AD_RETURNING=3, ERROR=4, FINISHED=5, FIELD_CYCLE=6, FERTILIZE_CYCLE=7, UNLOADER_CYCLE=8, UNLOADER_WAIT=9, SUPPLY_CYCLE=10, SUPPLY_RETURNING=11 }
local INT_TO_STATE = { [0]="IDLE", [1]="AD_DRIVING", [2]="CP_WORKING", [3]="AD_RETURNING", [4]="ERROR", [5]="FINISHED", [6]="FIELD_CYCLE", [7]="FERTILIZE_CYCLE", [8]="UNLOADER_CYCLE", [9]="UNLOADER_WAIT", [10]="SUPPLY_CYCLE", [11]="SUPPLY_RETURNING" }

------------------------------------------------------------
-- FQAddJobEvent  (client → server)
------------------------------------------------------------
FQAddJobEvent = {}
FQAddJobEvent_mt = Class(FQAddJobEvent, Event)
InitEventClass(FQAddJobEvent, "FQAddJobEvent")

function FQAddJobEvent.emptyNew()
    local self = Event.new(FQAddJobEvent_mt)
    return self
end

function FQAddJobEvent.new(vehicle, adName, cpName, adReturnName, adMode, adSecondName, fillTypeName, adWaitName)
    local self = FQAddJobEvent.emptyNew()
    self.vehicle      = vehicle
    self.adName       = adName or ""   -- streamWriteString(nil) errors hard mid-serialization
    self.cpName       = cpName or ""
    self.adReturnName = adReturnName or ""
    self.adMode       = adMode or 1
    self.adSecondName = adSecondName or ""
    self.fillTypeName = fillTypeName or ""
    self.adWaitName   = adWaitName or ""
    return self
end

function FQAddJobEvent:writeStream(streamId, connection)
    NetworkUtil.writeNodeObjectId(streamId, NetworkUtil.getObjectId(self.vehicle))
    streamWriteString(streamId, self.adName)
    streamWriteString(streamId, self.cpName)
    streamWriteString(streamId, self.adReturnName)
    streamWriteUInt8(streamId,  self.adMode)
    streamWriteString(streamId, self.adSecondName)
    streamWriteString(streamId, self.fillTypeName)
    streamWriteString(streamId, self.adWaitName)
end

function FQAddJobEvent:readStream(streamId, connection)
    self.vehicle      = NetworkUtil.getObject(NetworkUtil.readNodeObjectId(streamId))
    self.adName       = streamReadString(streamId)
    self.cpName       = streamReadString(streamId)
    self.adReturnName = streamReadString(streamId)
    self.adMode       = streamReadUInt8(streamId)
    self.adSecondName = streamReadString(streamId)
    self.fillTypeName = streamReadString(streamId)
    self.adWaitName   = streamReadString(streamId)
    self:run(connection)
end

function FQAddJobEvent:run(connection)
    if self.vehicle ~= nil then
        FieldQueue:addJob(self.vehicle, self.adName, self.cpName, self.adReturnName, self.adMode, self.adSecondName, self.fillTypeName, self.adWaitName)
    end
end

------------------------------------------------------------
-- FQCourseSyncEvent  (client -> server)
------------------------------------------------------------
--
-- Ships a generated course to the server so a dedicated server can run a queue built on a client.
--
-- THE PROBLEM THIS SOLVES: courses are generated on the machine that has Courseplay's generator
-- running for that vehicle, which on a dedicated server is a CLIENT. The server then looks the
-- course up by name, misses, and drives the field with no course. Until now the map menu simply
-- refused to start from a client and said so.
--
-- Course:writeStream / Course.createFromStream are Courseplay's own, the same pair its CoursesEvent
-- uses, so waypoints cross the wire in the format CP already trusts. The course object itself is
-- reached through the CP environment bridge, since Course is a CP global and invisible from here.
--
-- One course per event on purpose: a queue of ten fields is ten events rather than one enormous
-- one, which keeps any single message well inside sane limits and means a failure loses one field
-- rather than the lot.
FQCourseSyncEvent = {}
FQCourseSyncEvent_mt = Class(FQCourseSyncEvent, Event)
InitEventClass(FQCourseSyncEvent, "FQCourseSyncEvent")

function FQCourseSyncEvent.emptyNew()
    return Event.new(FQCourseSyncEvent_mt)
end

function FQCourseSyncEvent.new(vehicle, fieldKey, workWidth, course, vehicleName)
    local self = FQCourseSyncEvent.emptyNew()
    self.vehicle     = vehicle
    self.fieldKey    = fieldKey or ""
    self.workWidth   = workWidth or 0
    self.course      = course
    self.vehicleName = vehicleName or "?"
    return self
end

function FQCourseSyncEvent:writeStream(streamId, connection)
    NetworkUtil.writeNodeObjectId(streamId, NetworkUtil.getObjectId(self.vehicle))
    streamWriteString(streamId, self.fieldKey)
    streamWriteFloat32(streamId, self.workWidth)
    streamWriteString(streamId, self.vehicleName)
    local ok = self.course ~= nil and self.course.writeStream ~= nil
    streamWriteBool(streamId, ok)
    if ok then
        self.course:writeStream(self.vehicle, streamId, connection)
    end
end

function FQCourseSyncEvent:readStream(streamId, connection)
    self.vehicle     = NetworkUtil.getObject(NetworkUtil.readNodeObjectId(streamId))
    self.fieldKey    = streamReadString(streamId)
    self.workWidth   = streamReadFloat32(streamId)
    self.vehicleName = streamReadString(streamId)
    if streamReadBool(streamId) then
        local env = FieldQueueFields ~= nil and FieldQueueFields.getCpEnv(self.vehicle) or nil
        if env ~= nil and env.Course ~= nil and env.Course.createFromStream ~= nil then
            local ok, course = pcall(function()
                return env.Course.createFromStream(self.vehicle, streamId, connection)
            end)
            if ok then self.course = course end
        end
        -- If the bridge is unavailable the stream MUST still be consumed or every later event on
        -- this connection reads garbage. There is no safe way to skip an unknown number of bytes,
        -- so this is reported rather than hidden: a desynced connection is far worse than a
        -- missing course.
        if self.course == nil then
            print("[FieldQueue] ERROR: a course arrived but Courseplay was not reachable to " ..
                "decode it. The connection may be out of step; reconnect if queues misbehave.")
        end
    end
    self:run(connection)
end

function FQCourseSyncEvent:run(connection)
    if self.course == nil or self.fieldKey == "" then return end
    if not g_currentMission:getIsServer() then return end
    FieldQueueCourses:store(self.fieldKey, self.course, self.workWidth, nil, "synced")
    -- Name the machine it came from, not the server, so the library still says who made it.
    local entry = FieldQueueCourses:get(self.fieldKey, self.workWidth)
    if entry ~= nil then entry.vehicleName = self.vehicleName end
    FieldQueue.vlog(string.format("[FieldQueue] Course received from a client: %s @ %.1fm",
        self.fieldKey, self.workWidth))
end

------------------------------------------------------------
-- FQStartFromJobsEvent  (client -> server)
------------------------------------------------------------
--
-- Hands the server a whole queue at once, which is how the map menu builds one. The per-job
-- addJob event still exists for the old menu; this exists because rebuilding a ten-field queue as
-- ten separate events would also clear and re-broadcast the queue ten times.
--
-- Sent AFTER the courses it refers to (see FQCourseSyncEvent). Events are ordered per connection,
-- so by the time the server handles this, every course is already in its library.
FQStartFromJobsEvent = {}
FQStartFromJobsEvent_mt = Class(FQStartFromJobsEvent, Event)
InitEventClass(FQStartFromJobsEvent, "FQStartFromJobsEvent")

function FQStartFromJobsEvent.emptyNew()
    return Event.new(FQStartFromJobsEvent_mt)
end

function FQStartFromJobsEvent.new(vehicle, jobs)
    local self = FQStartFromJobsEvent.emptyNew()
    self.vehicle = vehicle
    self.jobs = jobs or {}
    return self
end

function FQStartFromJobsEvent:writeStream(streamId, connection)
    NetworkUtil.writeNodeObjectId(streamId, NetworkUtil.getObjectId(self.vehicle))
    streamWriteInt32(streamId, #self.jobs)
    for _, j in ipairs(self.jobs) do
        -- Every string guarded: a nil here aborts serialization mid-message and desyncs the
        -- connection, which is far worse than a wrong name.
        streamWriteString(streamId, j.adTargetName or "")
        streamWriteString(streamId, j.cpCourseName or "")
        streamWriteString(streamId, j.adReturnName or "")
        streamWriteUInt8(streamId,  j.adMode or 1)
        streamWriteString(streamId, j.adSecondName or "")
        streamWriteString(streamId, j.fillTypeName or "")
        streamWriteString(streamId, j.adWaitName or "")
        streamWriteString(streamId, j.fieldKey or "")
        streamWriteFloat32(streamId, type(j.courseWidth) == "number" and j.courseWidth or 0)
    end
end

function FQStartFromJobsEvent:readStream(streamId, connection)
    self.vehicle = NetworkUtil.getObject(NetworkUtil.readNodeObjectId(streamId))
    local count = streamReadInt32(streamId)
    self.jobs = {}
    for _ = 1, count do
        local job = {
            adTargetName = streamReadString(streamId),
            cpCourseName = streamReadString(streamId),
            adReturnName = streamReadString(streamId),
            adMode       = streamReadUInt8(streamId),
            adSecondName = streamReadString(streamId),
            fillTypeName = streamReadString(streamId),
            adWaitName   = streamReadString(streamId),
            fieldKey     = streamReadString(streamId),
            courseWidth  = streamReadFloat32(streamId),
        }
        if job.fieldKey == "" then job.fieldKey = nil end
        if job.courseWidth == 0 then job.courseWidth = nil end
        table.insert(self.jobs, job)
    end
    self:run(connection)
end

function FQStartFromJobsEvent:run(connection)
    if self.vehicle == nil or #self.jobs == 0 then return end
    if not g_currentMission:getIsServer() then return end

    -- Publish the synced courses under the names the jobs reference, which is what
    -- loadCpCourseForJob looks up. Without this the server holds the courses in its library but
    -- cannot connect them to the jobs asking for them.
    for _, j in ipairs(self.jobs) do
        if j.cpCourseName ~= nil and j.cpCourseName ~= "" and j.fieldKey ~= nil then
            local entry = FieldQueueCourses:get(j.fieldKey, j.courseWidth or 0)
            if entry ~= nil and entry.course ~= nil then
                FieldQueue.courses[j.cpCourseName] = entry.course
            end
        end
    end

    FieldQueue:startQueueFromJobs(self.vehicle, self.jobs)
end

------------------------------------------------------------
-- FQDeleteJobEvent  (client → server)
------------------------------------------------------------
FQDeleteJobEvent = {}
FQDeleteJobEvent_mt = Class(FQDeleteJobEvent, Event)
InitEventClass(FQDeleteJobEvent, "FQDeleteJobEvent")

function FQDeleteJobEvent.emptyNew()
    local self = Event.new(FQDeleteJobEvent_mt)
    return self
end

function FQDeleteJobEvent.new(vehicle, index)
    local self = FQDeleteJobEvent.emptyNew()
    self.vehicle = vehicle
    self.index   = index
    return self
end

function FQDeleteJobEvent:writeStream(streamId, connection)
    NetworkUtil.writeNodeObjectId(streamId, NetworkUtil.getObjectId(self.vehicle))
    streamWriteInt32(streamId, self.index)
end

function FQDeleteJobEvent:readStream(streamId, connection)
    self.vehicle = NetworkUtil.getObject(NetworkUtil.readNodeObjectId(streamId))
    self.index   = streamReadInt32(streamId)
    self:run(connection)
end

function FQDeleteJobEvent:run(connection)
    if self.vehicle ~= nil then
        FieldQueue:deleteJob(self.vehicle, self.index)
    end
end

------------------------------------------------------------
-- FQMoveJobEvent  (client → server)
------------------------------------------------------------
FQMoveJobEvent = {}
FQMoveJobEvent_mt = Class(FQMoveJobEvent, Event)
InitEventClass(FQMoveJobEvent, "FQMoveJobEvent")

function FQMoveJobEvent.emptyNew()
    local self = Event.new(FQMoveJobEvent_mt)
    return self
end

function FQMoveJobEvent.new(vehicle, index, direction)
    local self = FQMoveJobEvent.emptyNew()
    self.vehicle   = vehicle
    self.index     = index
    self.direction = direction
    return self
end

function FQMoveJobEvent:writeStream(streamId, connection)
    NetworkUtil.writeNodeObjectId(streamId, NetworkUtil.getObjectId(self.vehicle))
    streamWriteInt32(streamId, self.index)
    streamWriteInt32(streamId, self.direction)
end

function FQMoveJobEvent:readStream(streamId, connection)
    self.vehicle   = NetworkUtil.getObject(NetworkUtil.readNodeObjectId(streamId))
    self.index     = streamReadInt32(streamId)
    self.direction = streamReadInt32(streamId)
    self:run(connection)
end

function FQMoveJobEvent:run(connection)
    if self.vehicle ~= nil then
        FieldQueue:moveJob(self.vehicle, self.index, self.direction)
    end
end

------------------------------------------------------------
-- FQStartQueueEvent  (client → server)
------------------------------------------------------------
FQStartQueueEvent = {}
FQStartQueueEvent_mt = Class(FQStartQueueEvent, Event)
InitEventClass(FQStartQueueEvent, "FQStartQueueEvent")

function FQStartQueueEvent.emptyNew()
    local self = Event.new(FQStartQueueEvent_mt)
    return self
end

function FQStartQueueEvent.new(vehicle)
    local self = FQStartQueueEvent.emptyNew()
    self.vehicle = vehicle
    return self
end

function FQStartQueueEvent:writeStream(streamId, connection)
    NetworkUtil.writeNodeObjectId(streamId, NetworkUtil.getObjectId(self.vehicle))
end

function FQStartQueueEvent:readStream(streamId, connection)
    self.vehicle = NetworkUtil.getObject(NetworkUtil.readNodeObjectId(streamId))
    self:run(connection)
end

function FQStartQueueEvent:run(connection)
    if self.vehicle ~= nil then
        FieldQueue:startQueue(self.vehicle)
    end
end

------------------------------------------------------------
-- FQContinueQueueEvent  (client → server)
------------------------------------------------------------
FQContinueQueueEvent = {}
FQContinueQueueEvent_mt = Class(FQContinueQueueEvent, Event)
InitEventClass(FQContinueQueueEvent, "FQContinueQueueEvent")

function FQContinueQueueEvent.emptyNew()
    local self = Event.new(FQContinueQueueEvent_mt)
    return self
end

function FQContinueQueueEvent.new(vehicle, jobIndex)
    local self = FQContinueQueueEvent.emptyNew()
    self.vehicle  = vehicle
    self.jobIndex = jobIndex
    return self
end

function FQContinueQueueEvent:writeStream(streamId, connection)
    NetworkUtil.writeNodeObjectId(streamId, NetworkUtil.getObjectId(self.vehicle))
    streamWriteInt32(streamId, self.jobIndex)
end

function FQContinueQueueEvent:readStream(streamId, connection)
    self.vehicle  = NetworkUtil.getObject(NetworkUtil.readNodeObjectId(streamId))
    self.jobIndex = streamReadInt32(streamId)
    self:run(connection)
end

function FQContinueQueueEvent:run(connection)
    if self.vehicle ~= nil then
        FieldQueue:continueFromJob(self.vehicle, self.jobIndex)
    end
end

------------------------------------------------------------
-- FQStopQueueEvent  (client → server)
------------------------------------------------------------
FQStopQueueEvent = {}
FQStopQueueEvent_mt = Class(FQStopQueueEvent, Event)
InitEventClass(FQStopQueueEvent, "FQStopQueueEvent")

function FQStopQueueEvent.emptyNew()
    local self = Event.new(FQStopQueueEvent_mt)
    return self
end

function FQStopQueueEvent.new(vehicle)
    local self = FQStopQueueEvent.emptyNew()
    self.vehicle = vehicle
    return self
end

function FQStopQueueEvent:writeStream(streamId, connection)
    NetworkUtil.writeNodeObjectId(streamId, NetworkUtil.getObjectId(self.vehicle))
end

function FQStopQueueEvent:readStream(streamId, connection)
    self.vehicle = NetworkUtil.getObject(NetworkUtil.readNodeObjectId(streamId))
    self:run(connection)
end

function FQStopQueueEvent:run(connection)
    if self.vehicle ~= nil then
        FieldQueue:stopQueue(self.vehicle)
    end
end

------------------------------------------------------------
-- FQSaveQueueEvent  (client → server)
------------------------------------------------------------
FQSaveQueueEvent = {}
FQSaveQueueEvent_mt = Class(FQSaveQueueEvent, Event)
InitEventClass(FQSaveQueueEvent, "FQSaveQueueEvent")

function FQSaveQueueEvent.emptyNew()
    local self = Event.new(FQSaveQueueEvent_mt)
    return self
end

function FQSaveQueueEvent.new(vehicle, name)
    local self = FQSaveQueueEvent.emptyNew()
    self.vehicle = vehicle
    self.name    = name
    return self
end

function FQSaveQueueEvent:writeStream(streamId, connection)
    NetworkUtil.writeNodeObjectId(streamId, NetworkUtil.getObjectId(self.vehicle))
    streamWriteString(streamId, self.name)
end

function FQSaveQueueEvent:readStream(streamId, connection)
    self.vehicle = NetworkUtil.getObject(NetworkUtil.readNodeObjectId(streamId))
    self.name    = streamReadString(streamId)
    self:run(connection)
end

function FQSaveQueueEvent:run(connection)
    if self.vehicle ~= nil then
        FieldQueue:saveQueueToFile(self.vehicle, self.name)
    end
end

------------------------------------------------------------
-- FQLoadQueueEvent  (client → server)
------------------------------------------------------------
FQLoadQueueEvent = {}
FQLoadQueueEvent_mt = Class(FQLoadQueueEvent, Event)
InitEventClass(FQLoadQueueEvent, "FQLoadQueueEvent")

function FQLoadQueueEvent.emptyNew()
    local self = Event.new(FQLoadQueueEvent_mt)
    return self
end

function FQLoadQueueEvent.new(vehicle, queueName)
    local self = FQLoadQueueEvent.emptyNew()
    self.vehicle   = vehicle
    self.queueName = queueName
    return self
end

function FQLoadQueueEvent:writeStream(streamId, connection)
    NetworkUtil.writeNodeObjectId(streamId, NetworkUtil.getObjectId(self.vehicle))
    streamWriteString(streamId, self.queueName)
end

function FQLoadQueueEvent:readStream(streamId, connection)
    self.vehicle   = NetworkUtil.getObject(NetworkUtil.readNodeObjectId(streamId))
    self.queueName = streamReadString(streamId)
    self:run(connection)
end

function FQLoadQueueEvent:run(connection)
    if self.vehicle ~= nil then
        FieldQueue:loadSavedQueueIntoVehicle(self.vehicle, self.queueName)
    end
end

------------------------------------------------------------
-- FQDeleteSavedQueueEvent  (client → server)
------------------------------------------------------------
FQDeleteSavedQueueEvent = {}
FQDeleteSavedQueueEvent_mt = Class(FQDeleteSavedQueueEvent, Event)
InitEventClass(FQDeleteSavedQueueEvent, "FQDeleteSavedQueueEvent")

function FQDeleteSavedQueueEvent.emptyNew()
    local self = Event.new(FQDeleteSavedQueueEvent_mt)
    return self
end

function FQDeleteSavedQueueEvent.new(name)
    local self = FQDeleteSavedQueueEvent.emptyNew()
    self.name = name
    return self
end

function FQDeleteSavedQueueEvent:writeStream(streamId, connection)
    streamWriteString(streamId, self.name)
end

function FQDeleteSavedQueueEvent:readStream(streamId, connection)
    self.name = streamReadString(streamId)
    self:run(connection)
end

function FQDeleteSavedQueueEvent:run(connection)
    FieldQueue:deleteSavedQueue(self.name)
end

------------------------------------------------------------
-- FQQueueUpdateEvent  (server → all clients)
------------------------------------------------------------
FQQueueUpdateEvent = {}
FQQueueUpdateEvent_mt = Class(FQQueueUpdateEvent, Event)
InitEventClass(FQQueueUpdateEvent, "FQQueueUpdateEvent")

function FQQueueUpdateEvent.emptyNew()
    local self = Event.new(FQQueueUpdateEvent_mt)
    return self
end

function FQQueueUpdateEvent.new(vehicle, queue)
    local self = FQQueueUpdateEvent.emptyNew()
    self.vehicle = vehicle
    self.queue   = queue
    return self
end

function FQQueueUpdateEvent:writeStream(streamId, connection)
    NetworkUtil.writeNodeObjectId(streamId, NetworkUtil.getObjectId(self.vehicle))
    local q = self.queue
    streamWriteBool(streamId, q ~= nil)
    if q == nil then return end
    streamWriteInt32(streamId, #q.jobs)
    for _, job in ipairs(q.jobs) do
        streamWriteString(streamId, job.adTargetName or "")   -- nil would abort MP serialization
        streamWriteString(streamId, job.cpCourseName or "")
        streamWriteBool(streamId,   job.reverseOnField == true)
        streamWriteString(streamId, job.adReturnName or "")
        streamWriteUInt8(streamId,  job.adMode or 1)
        streamWriteString(streamId, job.adSecondName or "")
        streamWriteString(streamId, job.fillTypeName or "")
        streamWriteString(streamId, job.adWaitName or "")
    end
    streamWriteInt32(streamId, q.currentJobIndex)
    streamWriteBool(streamId,  q.isRunning)
    streamWriteUInt8(streamId, STATE_TO_INT[q.state] or 0)
end

function FQQueueUpdateEvent:readStream(streamId, connection)
    self.vehicle = NetworkUtil.getObject(NetworkUtil.readNodeObjectId(streamId))
    local hasQueue = streamReadBool(streamId)
    if not hasQueue then
        self.queue = nil
        self:run(connection)
        return
    end
    local jobCount = streamReadInt32(streamId)
    local jobs = {}
    for _ = 1, jobCount do
        table.insert(jobs, {
            adTargetName   = streamReadString(streamId),
            cpCourseName   = streamReadString(streamId),
            reverseOnField = streamReadBool(streamId),
            adReturnName   = streamReadString(streamId),
            adMode         = streamReadUInt8(streamId),
            adSecondName   = streamReadString(streamId),
            fillTypeName   = streamReadString(streamId),
            adWaitName     = streamReadString(streamId),
        })
    end
    self.queue = {
        jobs            = jobs,
        currentJobIndex = streamReadInt32(streamId),
        isRunning       = streamReadBool(streamId),
        state           = FieldQueue.STATE[INT_TO_STATE[streamReadUInt8(streamId)]] or FieldQueue.STATE.IDLE,
    }
    self:run(connection)
end

function FQQueueUpdateEvent:run(connection)
    if self.vehicle == nil then return end
    if g_currentMission:getIsServer() then return end
    local prev = FieldQueue.queues[self.vehicle]
    FieldQueue.queues[self.vehicle] = self.queue
    if self.queue ~= nil
        and self.queue.state == FieldQueue.STATE.FINISHED
        and (prev == nil or prev.isRunning) then
        g_currentMission:addIngameNotification(
            FSBaseMission.INGAME_NOTIFICATION_OK,
            string.format("[FieldQueue] %s: %s", self.vehicle:getFullName() or "vehicle", g_i18n:getText("fq_notifAllJobsDone"))
        )
    end
    local frame = FieldQueuePDAFrame.instance
    if frame ~= nil and FieldQueue:getEnteredVehicle() == self.vehicle then
        if frame._reorderSel ~= nil then
            -- This sync is just the server confirming OUR own reorder. The client already shows the
            -- right order and selection (applied optimistically in moveJob/moveSelectedJob), so skip
            -- the re-render: doing reloadData here briefly flashes the selection to the top before it
            -- settles back. A reorder never changes the job contents, only their order, so nothing is lost.
            frame._reorderSel = nil
        else
            frame:refreshJobList()
        end
    end
end

------------------------------------------------------------
-- FQSavedQueuesUpdateEvent  (server → all clients)
------------------------------------------------------------
FQSavedQueuesUpdateEvent = {}
FQSavedQueuesUpdateEvent_mt = Class(FQSavedQueuesUpdateEvent, Event)
InitEventClass(FQSavedQueuesUpdateEvent, "FQSavedQueuesUpdateEvent")

function FQSavedQueuesUpdateEvent.emptyNew()
    local self = Event.new(FQSavedQueuesUpdateEvent_mt)
    return self
end

function FQSavedQueuesUpdateEvent.new(names)
    local self = FQSavedQueuesUpdateEvent.emptyNew()
    self.names = names
    return self
end

function FQSavedQueuesUpdateEvent:writeStream(streamId, connection)
    streamWriteInt32(streamId, #self.names)
    for _, name in ipairs(self.names) do
        streamWriteString(streamId, name)
    end
end

function FQSavedQueuesUpdateEvent:readStream(streamId, connection)
    local count = streamReadInt32(streamId)
    self.names = {}
    for _ = 1, count do
        table.insert(self.names, streamReadString(streamId))
    end
    self:run(connection)
end

function FQSavedQueuesUpdateEvent:run(connection)
    if g_currentMission:getIsServer() then return end
    FieldQueue.savedQueues = {}
    for _, name in ipairs(self.names) do
        FieldQueue.savedQueues[name] = true
    end
    local frame = FieldQueuePDAFrame.instance
    if frame ~= nil then
        frame:refreshSavedQueueList()
    end
end

------------------------------------------------------------
-- FQStartCpEvent  (server → all clients)
-- Tells clients to load the CP course from their local filesystem
-- and call startCpAtFirstWp(), which sends AIJobStartRequestEvent to the server.
------------------------------------------------------------
FQStartCpEvent = {}
FQStartCpEvent_mt = Class(FQStartCpEvent, Event)
InitEventClass(FQStartCpEvent, "FQStartCpEvent")

function FQStartCpEvent.emptyNew()
    local self = Event.new(FQStartCpEvent_mt)
    return self
end

function FQStartCpEvent.new(vehicle, cpCourseName)
    local self = FQStartCpEvent.emptyNew()
    self.vehicle      = vehicle
    self.cpCourseName = cpCourseName
    return self
end

function FQStartCpEvent:writeStream(streamId, connection)
    NetworkUtil.writeNodeObjectId(streamId, NetworkUtil.getObjectId(self.vehicle))
    streamWriteString(streamId, self.cpCourseName)
end

function FQStartCpEvent:readStream(streamId, connection)
    self.vehicle      = NetworkUtil.getObject(NetworkUtil.readNodeObjectId(streamId))
    self.cpCourseName = streamReadString(streamId)
    self:run(connection)
end

function FQStartCpEvent:run(connection)
    if g_currentMission:getIsServer() then return end  -- server already called directly in onAdFinished
    if self.vehicle ~= nil then
        FieldQueue:startCpForJob(self.vehicle, self.cpCourseName)
    end
end

------------------------------------------------------------
-- FQLoadCourseEvent  (server → all clients)
-- For the AD-driven cycle modes (forage FIELD_CYCLE / fertilize FERTILIZE_CYCLE) the server
-- never starts CP itself — AutoDrive's native handoff (passToExternalMod_CP → startCpAtLastWp)
-- does, on field arrival. But a dedicated server has no Courseplay course files on disk (they
-- live in each client's modSettings), so it can't put the course on the vehicle, and AD's
-- handoff then finds no course and silently does nothing.
-- So at job start the server tells clients to LOAD the course locally (no CP start). The
-- client's appendLoadedCpCourse syncs the course back to the server via Courseplay's
-- CoursesEvent, so the server has the course on the vehicle before AD arrives and hands off.
------------------------------------------------------------
FQLoadCourseEvent = {}
FQLoadCourseEvent_mt = Class(FQLoadCourseEvent, Event)
InitEventClass(FQLoadCourseEvent, "FQLoadCourseEvent")

function FQLoadCourseEvent.emptyNew()
    local self = Event.new(FQLoadCourseEvent_mt)
    return self
end

function FQLoadCourseEvent.new(vehicle, cpCourseName)
    local self = FQLoadCourseEvent.emptyNew()
    self.vehicle      = vehicle
    self.cpCourseName = cpCourseName
    return self
end

function FQLoadCourseEvent:writeStream(streamId, connection)
    NetworkUtil.writeNodeObjectId(streamId, NetworkUtil.getObjectId(self.vehicle))
    streamWriteString(streamId, self.cpCourseName)
end

function FQLoadCourseEvent:readStream(streamId, connection)
    self.vehicle      = NetworkUtil.getObject(NetworkUtil.readNodeObjectId(streamId))
    self.cpCourseName = streamReadString(streamId)
    self:run(connection)
end

function FQLoadCourseEvent:run(connection)
    if g_currentMission:getIsServer() then return end  -- server loads (or fails to) directly in processNextJob
    if self.vehicle ~= nil then
        FieldQueue:loadCpCourse(self.vehicle, self.cpCourseName)
    end
end

------------------------------------------------------------
-- FQVerboseEvent  (client → server)
-- All FieldQueue work logic runs server-side, so its verbose logs print to the (unreadable on a
-- dedicated server) server log. A client typing `fqVerbose` sends this to flip the SERVER's verbose
-- flag; the server then forwards each log line back to clients via FQDebugLogEvent (see vlog).
------------------------------------------------------------
FQVerboseEvent = {}
FQVerboseEvent_mt = Class(FQVerboseEvent, Event)
InitEventClass(FQVerboseEvent, "FQVerboseEvent")

function FQVerboseEvent.emptyNew()
    return Event.new(FQVerboseEvent_mt)
end

function FQVerboseEvent.new()
    return FQVerboseEvent.emptyNew()
end

function FQVerboseEvent:writeStream(streamId, connection)
end

function FQVerboseEvent:readStream(streamId, connection)
    self:run(connection)
end

function FQVerboseEvent:run(connection)
    if not g_currentMission:getIsServer() then return end
    -- Per-client opt-in: flip just THIS connection's subscription so one player's debugging never
    -- spams the others. vlog forwards only to subscribed connections.
    FieldQueue.debugSubs = FieldQueue.debugSubs or {}
    local nowOn = FieldQueue.debugSubs[connection] == nil
    FieldQueue.debugSubs[connection] = nowOn or nil
    local count = 0
    for _ in pairs(FieldQueue.debugSubs) do count = count + 1 end
    local state = nowOn and "ON" or "OFF"
    print(string.format("[FieldQueue] Verbose logs %s for one client (%d now subscribed)", state, count))
    connection:sendEvent(FQDebugLogEvent.new(string.format("[FieldQueue] Your FieldQueue verbose logs: %s", state)))
end

------------------------------------------------------------
-- FQDebugLogEvent  (server → client)
-- Carries one already-formatted server log line to clients so players can read FieldQueue's
-- server-side verbose output (the dedicated-server log isn't accessible to them). Broadcast from
-- FieldQueue.vlog while DEBUG is ON; the client just prints it.
------------------------------------------------------------
FQDebugLogEvent = {}
FQDebugLogEvent_mt = Class(FQDebugLogEvent, Event)
InitEventClass(FQDebugLogEvent, "FQDebugLogEvent")

function FQDebugLogEvent.emptyNew()
    return Event.new(FQDebugLogEvent_mt)
end

function FQDebugLogEvent.new(text)
    local self = FQDebugLogEvent.emptyNew()
    self.text = text or ""
    return self
end

function FQDebugLogEvent:writeStream(streamId, connection)
    streamWriteString(streamId, self.text)
end

function FQDebugLogEvent:readStream(streamId, connection)
    self.text = streamReadString(streamId)
    self:run(connection)
end

function FQDebugLogEvent:run(connection)
    if g_currentMission:getIsServer() then return end  -- clients only; server already printed locally
    print(self.text)
end

------------------------------------------------------------
-- FQAdvanceSupplierEvent  (client → server)
-- Player pressed FQ_SUPPLY_NEXT in the worker: advance every supplier paired to the worker's AD
-- target to its next field. self.vehicle is the worker. Result feedback comes back via FQNotifyEvent.
------------------------------------------------------------
FQAdvanceSupplierEvent = {}
FQAdvanceSupplierEvent_mt = Class(FQAdvanceSupplierEvent, Event)
InitEventClass(FQAdvanceSupplierEvent, "FQAdvanceSupplierEvent")

function FQAdvanceSupplierEvent.emptyNew()
    return Event.new(FQAdvanceSupplierEvent_mt)
end

function FQAdvanceSupplierEvent.new(vehicle)
    local self = FQAdvanceSupplierEvent.emptyNew()
    self.vehicle = vehicle
    return self
end

function FQAdvanceSupplierEvent:writeStream(streamId, connection)
    NetworkUtil.writeNodeObjectId(streamId, NetworkUtil.getObjectId(self.vehicle))
end

function FQAdvanceSupplierEvent:readStream(streamId, connection)
    self.vehicle = NetworkUtil.getObject(NetworkUtil.readNodeObjectId(streamId))
    self:run(connection)
end

function FQAdvanceSupplierEvent:run(connection)
    if not g_currentMission:getIsServer() then return end
    if self.vehicle ~= nil then
        FieldQueue:advanceSuppliersForWorker(self.vehicle, connection)
    end
end

------------------------------------------------------------
-- FQEndSupplierEvent  (client → server)
-- Player pressed FQ_SUPPLY_END in the worker: send every paired supplier to its return marker (or
-- stop it). self.vehicle is the worker.
------------------------------------------------------------
FQEndSupplierEvent = {}
FQEndSupplierEvent_mt = Class(FQEndSupplierEvent, Event)
InitEventClass(FQEndSupplierEvent, "FQEndSupplierEvent")

function FQEndSupplierEvent.emptyNew()
    return Event.new(FQEndSupplierEvent_mt)
end

function FQEndSupplierEvent.new(vehicle)
    local self = FQEndSupplierEvent.emptyNew()
    self.vehicle = vehicle
    return self
end

function FQEndSupplierEvent:writeStream(streamId, connection)
    NetworkUtil.writeNodeObjectId(streamId, NetworkUtil.getObjectId(self.vehicle))
end

function FQEndSupplierEvent:readStream(streamId, connection)
    self.vehicle = NetworkUtil.getObject(NetworkUtil.readNodeObjectId(streamId))
    self:run(connection)
end

function FQEndSupplierEvent:run(connection)
    if not g_currentMission:getIsServer() then return end
    if self.vehicle ~= nil then
        FieldQueue:endSuppliersForWorker(self.vehicle, connection)
    end
end

------------------------------------------------------------
-- FQNotifyEvent  (server → client)
-- One-shot localized feedback string shown to the player who triggered a server-side action (the
-- supply hotkeys). Sent on the requesting connection so only that player sees it.
------------------------------------------------------------
FQNotifyEvent = {}
FQNotifyEvent_mt = Class(FQNotifyEvent, Event)
InitEventClass(FQNotifyEvent, "FQNotifyEvent")

function FQNotifyEvent.emptyNew()
    return Event.new(FQNotifyEvent_mt)
end

function FQNotifyEvent.new(text)
    local self = FQNotifyEvent.emptyNew()
    self.text = text or ""
    return self
end

function FQNotifyEvent:writeStream(streamId, connection)
    streamWriteString(streamId, self.text)
end

function FQNotifyEvent:readStream(streamId, connection)
    self.text = streamReadString(streamId)
    self:run(connection)
end

function FQNotifyEvent:run(connection)
    if g_currentMission:getIsServer() then return end
    g_currentMission:addIngameNotification(FSBaseMission.INGAME_NOTIFICATION_OK, "[FieldQueue] " .. self.text)
end

------------------------------------------------------------
-- FieldQueueSync  (Object-based initial sync)
-- GIANTS calls writeStream on the server for every client that
-- connects; readStream fires on that client automatically.
------------------------------------------------------------
FieldQueueSync = {}
FieldQueueSync_mt = Class(FieldQueueSync, Object)
InitObjectClass(FieldQueueSync, "FieldQueueSync")

function FieldQueueSync.new(isServer, isClient)
    local self = Object.new(isServer, isClient, FieldQueueSync_mt)
    registerObjectClassName(self, "FieldQueueSync")
    return self
end

function FieldQueueSync:delete()
    unregisterObjectClassName(self)
    FieldQueueSync:superClass().delete(self)
end

function FieldQueueSync:writeStream(streamId, connection)
    local markerList = {}
    for name, marker in pairs(FieldQueue.adMarkers) do
        table.insert(markerList, { name = name, group = marker.group or "" })
    end
    streamWriteInt32(streamId, #markerList)
    for _, m in ipairs(markerList) do
        streamWriteString(streamId, m.name)
        streamWriteString(streamId, m.group)
    end
    local names = {}
    for name, _ in pairs(FieldQueue.savedQueues) do
        table.insert(names, name)
    end
    streamWriteInt32(streamId, #names)
    for _, name in ipairs(names) do
        streamWriteString(streamId, name)
    end
    FieldQueue.vlog(string.format("[FieldQueue] FieldQueueSync:writeStream: %d markers, %d queues", #markerList, #names))
    FieldQueueSync:superClass().writeStream(self, streamId, connection)
end

function FieldQueueSync:readStream(streamId, connection)
    if connection:getIsServer() then
        local markerCount = streamReadInt32(streamId)
        FieldQueue.adMarkers = {}
        for _ = 1, markerCount do
            local name  = streamReadString(streamId)
            local group = streamReadString(streamId)
            FieldQueue.adMarkers[name] = { group = group }
        end
        local nameCount = streamReadInt32(streamId)
        FieldQueue.savedQueues = {}
        for _ = 1, nameCount do
            local name = streamReadString(streamId)
            FieldQueue.savedQueues[name] = true
        end
        FieldQueue.vlog(string.format("[FieldQueue] FieldQueueSync:readStream: %d markers, %d queues", markerCount, nameCount))
        local frame = FieldQueuePDAFrame.instance
        if frame ~= nil then
            frame:buildAdGroupList()
            frame:applyAdGroupFilter()
            frame:refreshSavedQueueList()
        end
        FieldQueueSync:superClass().readStream(self, streamId, connection)
    end
end

