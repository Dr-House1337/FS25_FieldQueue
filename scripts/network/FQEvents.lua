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

-- libKey: set when the server answers a request, so a Courseplay course ("cp:...") is filed
-- under its own key on the client; empty when a client ships a generated course.
-- boundary: the outline Courseplay detected on the client that generated it, for a course over
-- merged fields (FieldQueueCourses "THE OUTLINE OF A MERGED FIELD"); none the other way.
function FQCourseSyncEvent.new(vehicle, fieldKey, workWidth, course, vehicleName, libKey, boundary)
    local self = FQCourseSyncEvent.emptyNew()
    self.vehicle     = vehicle
    self.fieldKey    = fieldKey or ""
    self.workWidth   = workWidth or 0
    self.course      = course
    self.vehicleName = vehicleName or "?"
    self.libKey      = libKey or ""
    self.boundary    = boundary
    return self
end

function FQCourseSyncEvent:writeStream(streamId, connection)
    NetworkUtil.writeNodeObjectId(streamId, NetworkUtil.getObjectId(self.vehicle))
    streamWriteString(streamId, self.fieldKey)
    streamWriteFloat32(streamId, self.workWidth)
    streamWriteString(streamId, self.vehicleName)
    streamWriteString(streamId, self.libKey or "")
    streamWriteString(streamId, FieldQueueCourses.joinPolygon(self.boundary))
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
    self.libKey      = streamReadString(streamId)
    self.boundary    = FieldQueueCourses.splitPolygon(streamReadString(streamId))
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
    if not g_currentMission:getIsServer() then
        -- Server -> client: a body this client asked for (FQCourseRequestEvent), to look at.
        FieldQueueCourses:attachBody(self.fieldKey, self.workWidth, self.course, self.libKey)
        return
    end
    -- The vehicle is passed so the entry learns whether a rake made it (FieldQueueCourses:store).
    FieldQueueCourses:store(self.fieldKey, self.course, self.workWidth, self.vehicle, "synced", self.boundary)
    -- Name the machine it came from, not the server, so the library still says who made it.
    local entry = FieldQueueCourses:get(self.fieldKey, self.workWidth)
    if entry ~= nil then entry.vehicleName = self.vehicleName end
    FieldQueue.vlog(string.format("[FieldQueue] Course received from a client: %s @ %.1fm",
        self.fieldKey, self.workWidth))
end

------------------------------------------------------------
-- FQCourseRequestEvent  (client -> server)
------------------------------------------------------------
--
-- "Send me the waypoints of library course X." The catalogue a client holds has none (see
-- FQNet.writeCourseCatalog); when the client wants to LOOK at a course -- the map page's overlay
-- -- it asks for that one, once, and the server answers on this connection with the same
-- FQCourseSyncEvent that carries bodies the other way. Cached on the client for the session.
FQCourseRequestEvent = {}
FQCourseRequestEvent_mt = Class(FQCourseRequestEvent, Event)
InitEventClass(FQCourseRequestEvent, "FQCourseRequestEvent")

function FQCourseRequestEvent.emptyNew()
    return Event.new(FQCourseRequestEvent_mt)
end

function FQCourseRequestEvent.new(vehicle, libKey)
    local self = FQCourseRequestEvent.emptyNew()
    self.vehicle = vehicle   -- Course:writeStream wants a vehicle; any one the client has will do
    self.libKey  = libKey or ""
    return self
end

function FQCourseRequestEvent:writeStream(streamId, connection)
    NetworkUtil.writeNodeObjectId(streamId, NetworkUtil.getObjectId(self.vehicle))
    streamWriteString(streamId, self.libKey)
end

function FQCourseRequestEvent:readStream(streamId, connection)
    self.vehicle = NetworkUtil.getObject(NetworkUtil.readNodeObjectId(streamId))
    self.libKey  = streamReadString(streamId)
    self:run(connection)
end

function FQCourseRequestEvent:run(connection)
    if not g_currentMission:getIsServer() or self.vehicle == nil or self.libKey == "" then return end
    local entry = FieldQueueCourses.library[self.libKey]
    if entry == nil or connection == nil then return end
    -- A Courseplay course is read from its file on first use.
    local course = FieldQueueCourses:bodyOf(self.libKey, self.vehicle)
    if course == nil then return end
    connection:sendEvent(FQCourseSyncEvent.new(self.vehicle, entry.fieldKey or "", entry.workWidth,
        course, entry.vehicleName, self.libKey))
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

function FQStartFromJobsEvent.new(vehicle, jobs, keepProgress)
    local self = FQStartFromJobsEvent.emptyNew()
    self.vehicle = vehicle
    self.jobs = jobs or {}
    self.keepProgress = keepProgress == true
    return self
end

function FQStartFromJobsEvent:writeStream(streamId, connection)
    NetworkUtil.writeNodeObjectId(streamId, NetworkUtil.getObjectId(self.vehicle))
    streamWriteBool(streamId, self.keepProgress)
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
        streamWriteString(streamId, j.seedFruit or "")
        streamWriteBool(streamId,   j.missionFull == true)
        streamWriteString(streamId, j.fieldKey or "")
        streamWriteFloat32(streamId, type(j.courseWidth) == "number" and j.courseWidth or 0)
    end
end

function FQStartFromJobsEvent:readStream(streamId, connection)
    self.vehicle = NetworkUtil.getObject(NetworkUtil.readNodeObjectId(streamId))
    self.keepProgress = streamReadBool(streamId)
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
            seedFruit    = streamReadString(streamId),
            missionFull  = streamReadBool(streamId),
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
            -- By the name the job gives: a Courseplay course ("cp:...") is not the generated one
            -- of the same width on that field, and is read from its file here.
            local course
            if FieldQueueCourses.library[j.cpCourseName] ~= nil then
                course = FieldQueueCourses:bodyOf(j.cpCourseName, self.vehicle)
            elseif not FieldQueueCourses.isCpKey(j.cpCourseName) then
                local entry = FieldQueueCourses:get(j.fieldKey, j.courseWidth or 0)
                course = entry ~= nil and entry.course or nil
            end
            if course ~= nil then
                FieldQueue.courses[j.cpCourseName] = course
            end
        end
    end

    FieldQueue:startQueueFromJobs(self.vehicle, self.jobs, self.keepProgress)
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

function FQStartQueueEvent.new(vehicle, fromJob)
    local self = FQStartQueueEvent.emptyNew()
    self.vehicle = vehicle
    self.fromJob = fromJob or 0   -- 0: from where the queue stopped
    return self
end

function FQStartQueueEvent:writeStream(streamId, connection)
    NetworkUtil.writeNodeObjectId(streamId, NetworkUtil.getObjectId(self.vehicle))
    streamWriteInt32(streamId, self.fromJob)
end

function FQStartQueueEvent:readStream(streamId, connection)
    self.vehicle = NetworkUtil.getObject(NetworkUtil.readNodeObjectId(streamId))
    self.fromJob = streamReadInt32(streamId)
    self:run(connection)
end

function FQStartQueueEvent:run(connection)
    if self.vehicle ~= nil then
        FieldQueue:startQueue(self.vehicle, self.fromJob > 0 and self.fromJob or nil)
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
    FQNet.writeQueue(streamId, self.queue)
end

function FQQueueUpdateEvent:readStream(streamId, connection)
    self.vehicle = NetworkUtil.getObject(NetworkUtil.readNodeObjectId(streamId))
    self.queue   = FQNet.readQueue(streamId)
    self:run(connection)
end

function FQQueueUpdateEvent:run(connection)
    if self.vehicle == nil then return end
    if g_currentMission:getIsServer() then return end
    local prev = FieldQueue.queues[self.vehicle]
    FieldQueue.queues[self.vehicle] = self.queue
    FieldQueue:notifyMenuQueueChanged(self.vehicle)
    if self.queue ~= nil
        and self.queue.state == FieldQueue.STATE.FINISHED
        and (prev == nil or prev.isRunning) then
        g_currentMission:addIngameNotification(
            FSBaseMission.INGAME_NOTIFICATION_OK,
            string.format("[FieldQueue] %s: %s", self.vehicle:getFullName() or "vehicle", g_i18n:getText("fq_notifAllJobsDone"))
        )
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
-- FQNet -- shared stream helpers
------------------------------------------------------------
-- One writer and one reader per structure, used by the change events AND the join-time sync, so
-- the two cannot drift apart. A field added to one and forgotten in the other is how a client that
-- was there from the start sees something a client that joined later does not -- and that is the
-- class of bug no single-machine test finds.
FQNet = {}

local function optString(s)
    if s == nil or s == "" then return nil end
    return s
end

-- A vehicle's queue: jobs plus progress. `resumable` travels too: without it a client that pressed
-- Stop saw "Start queue" (rebuild from job 1) where the host saw "Continue (2/3)".
function FQNet.writeQueue(streamId, q)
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
        streamWriteString(streamId, job.seedFruit or "")
        streamWriteBool(streamId,   job.missionFull == true)
        -- So a client's map page can show the queue back (see FieldQueue.draftFromJobs).
        streamWriteString(streamId, job.fieldKey or "")
        streamWriteFloat32(streamId, type(job.courseWidth) == "number" and job.courseWidth or 0)
    end
    streamWriteInt32(streamId, q.currentJobIndex or 1)
    streamWriteBool(streamId,  q.isRunning == true)
    streamWriteBool(streamId,  q.resumable == true)
    streamWriteUInt8(streamId, STATE_TO_INT[q.state] or 0)
    streamWriteString(streamId, q.lastError or "")
    -- A harvester's unloader crew: shown and edited in the menu.
    local crew = q.crew
    FQNet.writeCrew(streamId, crew ~= nil and crew.dumpName or nil,
        crew ~= nil and FieldQueue:crewVehicles(q) or {})
end

function FQNet.readQueue(streamId)
    if not streamReadBool(streamId) then return nil end
    local jobCount = streamReadInt32(streamId)
    local jobs = {}
    for _ = 1, jobCount do
        local job = {
            adTargetName   = streamReadString(streamId),
            cpCourseName   = streamReadString(streamId),
            reverseOnField = streamReadBool(streamId),
            adReturnName   = streamReadString(streamId),
            adMode         = streamReadUInt8(streamId),
            adSecondName   = streamReadString(streamId),
            fillTypeName   = streamReadString(streamId),
            adWaitName     = streamReadString(streamId),
            seedFruit      = streamReadString(streamId),
            missionFull    = streamReadBool(streamId),
            fieldKey       = streamReadString(streamId),
            courseWidth    = streamReadFloat32(streamId),
        }
        if job.fieldKey == "" then job.fieldKey = nil end
        if job.courseWidth == 0 then job.courseWidth = nil end
        table.insert(jobs, job)
    end
    local q = {
        jobs            = jobs,
        currentJobIndex = streamReadInt32(streamId),
        isRunning       = streamReadBool(streamId),
        resumable       = streamReadBool(streamId),
        state           = FieldQueue.STATE[INT_TO_STATE[streamReadUInt8(streamId)]] or FieldQueue.STATE.IDLE,
        lastError       = optString(streamReadString(streamId)),
    }
    local crewDump, crewIds = FQNet.readCrew(streamId)
    if crewDump ~= nil or #crewIds > 0 then
        q.crew = { dumpName = crewDump, objectIds = crewIds }   -- resolved on use
    end
    return q
end

-- A crew: its dump and its vehicles as network object ids. Read back as ids; at join the unloaders
-- may not exist on the client yet, so they are looked up on use (FieldQueue:crewVehicles).
function FQNet.writeCrew(streamId, dumpName, vehicles)
    streamWriteString(streamId, dumpName or "")
    local n = math.min(#(vehicles or {}), 255)
    streamWriteUInt8(streamId, n)
    for i = 1, n do
        NetworkUtil.writeNodeObjectId(streamId, NetworkUtil.getObjectId(vehicles[i]))
    end
end

function FQNet.readCrew(streamId)
    local dumpName = optString(streamReadString(streamId))
    local n = streamReadUInt8(streamId)
    local ids = {}
    for _ = 1, n do table.insert(ids, NetworkUtil.readNodeObjectId(streamId)) end
    return dumpName, ids
end

-- One saved queue's jobs. The saved form (see FieldQueueSaved) carries no vehicle and no course
-- name, only what to do.
function FQNet.writeSavedJobs(streamId, jobs)
    streamWriteInt32(streamId, #jobs)
    for _, j in ipairs(jobs) do
        streamWriteString(streamId, j.fieldKey or "")
        streamWriteUInt8(streamId,  j.adMode or 1)
        streamWriteString(streamId, j.adTargetName or "")
        streamWriteString(streamId, j.adSecondName or "")
        streamWriteString(streamId, j.fillTypeName or "")
        streamWriteString(streamId, j.adWaitName or "")
        streamWriteString(streamId, j.adReturnName or "")
        streamWriteString(streamId, j.seedFruit or "")
        streamWriteBool(streamId,   j.missionFull == true)
        streamWriteFloat32(streamId, type(j.courseWidth) == "number" and j.courseWidth or 0)
        streamWriteString(streamId, j.cpCourse or "")
    end
end

function FQNet.readSavedJobs(streamId)
    local n = streamReadInt32(streamId)
    local jobs = {}
    for _ = 1, n do
        local j = {
            fieldKey     = optString(streamReadString(streamId)),
            adMode       = streamReadUInt8(streamId),
            adTargetName = optString(streamReadString(streamId)),
            adSecondName = optString(streamReadString(streamId)),
            fillTypeName = optString(streamReadString(streamId)),
            adWaitName   = optString(streamReadString(streamId)),
            adReturnName = optString(streamReadString(streamId)),
            seedFruit    = optString(streamReadString(streamId)),
            missionFull  = streamReadBool(streamId) or nil,
            courseWidth  = streamReadFloat32(streamId),
            cpCourse     = optString(streamReadString(streamId)),
        }
        if j.courseWidth == 0 then j.courseWidth = nil end
        table.insert(jobs, j)
    end
    return jobs
end

-- The whole saved-queue list in the player's order. Small (names and field keys), so a full
-- resend on every change is simpler than deltas and cannot get out of step.
function FQNet.writeSavedQueues(streamId)
    local names = FieldQueueSaved:names()
    streamWriteInt32(streamId, #names)
    for i, name in ipairs(names) do
        streamWriteString(streamId, name)
        streamWriteInt32(streamId, FieldQueueSaved.order[name] or i)
        streamWriteString(streamId, FieldQueueSaved.crewDump ~= nil and FieldQueueSaved.crewDump[name] or "")
        FQNet.writeSavedJobs(streamId, FieldQueueSaved:get(name) or {})
    end
end

-- Returns queues (name -> jobs), order (name -> position) and the unloader dumps (name -> dump).
function FQNet.readSavedQueues(streamId)
    local n = streamReadInt32(streamId)
    local queues, order, dumps = {}, {}, {}
    for _ = 1, n do
        local name = streamReadString(streamId)
        order[name]  = streamReadInt32(streamId)
        dumps[name]  = optString(streamReadString(streamId))
        queues[name] = FQNet.readSavedJobs(streamId)
    end
    return queues, order, dumps
end

-- The course catalogue: every library entry WITHOUT its waypoints. A client needs to know what the
-- server holds -- to offer stored variants, to skip generating what exists, to list and delete on
-- the courses page -- but never drives a course itself: Courseplay runs on the server, which has
-- the bodies. The waypoints are nearly all of a course's bytes, and this leaves them out; a
-- client that wants to see one asks for that one (FQCourseRequestEvent).
function FQNet.writeCourseCatalog(streamId)
    local keys = {}
    for key, _ in pairs(FieldQueueCourses.library) do table.insert(keys, key) end
    streamWriteInt32(streamId, #keys)
    for _, key in ipairs(keys) do
        local e = FieldQueueCourses.library[key]
        streamWriteString(streamId, key)
        streamWriteString(streamId, e.fieldKey or "")
        streamWriteFloat32(streamId, e.workWidth or 0)
        streamWriteString(streamId, e.vehicleName or "?")
        streamWriteString(streamId, e.origin or "generated")
        streamWriteInt32(streamId, e.savedDay or 0)
        streamWriteInt32(streamId, e.waypoints or 0)
        streamWriteBool(streamId, e.windrower == true)
        -- Where the course is as a Courseplay file, and the hash of that file: what upload and
        -- download compare (FieldQueueCpSync). For FieldQueue's own courses, their file in
        -- Courseplay's "FieldQueue" folder.
        if e.origin == "courseplay" then
            streamWriteString(streamId, e.path or "")
            streamWriteString(streamId, e.hash or "")
        else
            streamWriteString(streamId, e.exportPath or "")
            streamWriteString(streamId, e.exportHash or "")
        end
        -- The map fields it works: how a client knows which fields are merged. And, for a merged
        -- one, its outline on the ground, which the map page draws.
        streamWriteString(streamId, FieldQueueCourses.joinCovers(e.covers))
        streamWriteString(streamId, FieldQueueCourses.joinPolygon(e.boundary))
    end
end

function FQNet.readCourseCatalog(streamId)
    local n = streamReadInt32(streamId)
    local out = {}
    for _ = 1, n do
        table.insert(out, {
            libKey      = streamReadString(streamId),
            fieldKey    = streamReadString(streamId),
            workWidth   = streamReadFloat32(streamId),
            vehicleName = streamReadString(streamId),
            origin      = streamReadString(streamId),
            savedDay    = streamReadInt32(streamId),
            waypoints   = streamReadInt32(streamId),
            windrower   = streamReadBool(streamId),
        })
        local e = out[#out]
        local path, hash = streamReadString(streamId), streamReadString(streamId)
        if e.fieldKey == "" then e.fieldKey = nil end
        if e.origin == "courseplay" then
            e.path, e.hash = path, hash
        else
            e.exportPath, e.exportHash = optString(path), optString(hash)
        end
        e.covers = FieldQueueCourses.splitCovers(streamReadString(streamId))
        e.boundary = FieldQueueCourses.splitPolygon(streamReadString(streamId))
    end
    return out
end

------------------------------------------------------------
-- FQSavedQueuesSyncEvent  (server -> all clients)
-- The server owns the saved-queue list: it is the one copy that is written to disk. After any
-- change it sends the whole list; a joining client gets it through FieldQueueSync.
------------------------------------------------------------
FQSavedQueuesSyncEvent = {}
FQSavedQueuesSyncEvent_mt = Class(FQSavedQueuesSyncEvent, Event)
InitEventClass(FQSavedQueuesSyncEvent, "FQSavedQueuesSyncEvent")

function FQSavedQueuesSyncEvent.emptyNew()
    return Event.new(FQSavedQueuesSyncEvent_mt)
end

function FQSavedQueuesSyncEvent.new()
    return FQSavedQueuesSyncEvent.emptyNew()
end

function FQSavedQueuesSyncEvent:writeStream(streamId, connection)
    FQNet.writeSavedQueues(streamId)
end

function FQSavedQueuesSyncEvent:readStream(streamId, connection)
    self.queues, self.order, self.dumps = FQNet.readSavedQueues(streamId)
    self:run(connection)
end

function FQSavedQueuesSyncEvent:run(connection)
    if g_currentMission:getIsServer() then return end
    FieldQueueSaved:applySync(self.queues, self.order, self.dumps)
end

------------------------------------------------------------
-- FQSavedQueueOpEvent  (client -> server)
-- One change to the saved-queue list. The server applies it through the same FieldQueueSaved
-- methods the host uses, and those broadcast the resulting list.
------------------------------------------------------------
FQSavedQueueOpEvent = {}
FQSavedQueueOpEvent_mt = Class(FQSavedQueueOpEvent, Event)
InitEventClass(FQSavedQueueOpEvent, "FQSavedQueueOpEvent")

FQSavedQueueOpEvent.OP = { set = 0, delete = 1, move = 2 }
local OP_NAMES = { [0] = "set", [1] = "delete", [2] = "move" }

function FQSavedQueueOpEvent.emptyNew()
    return Event.new(FQSavedQueueOpEvent_mt)
end

function FQSavedQueueOpEvent.new(op, name, jobs, delta, crewDump)
    local self = FQSavedQueueOpEvent.emptyNew()
    self.op       = op
    self.name     = name or ""
    self.jobs     = jobs or {}
    self.delta    = delta or 0
    self.crewDump = crewDump or ""
    return self
end

function FQSavedQueueOpEvent:writeStream(streamId, connection)
    streamWriteUInt8(streamId, FQSavedQueueOpEvent.OP[self.op] or 0)
    streamWriteString(streamId, self.name)
    if self.op == "set" then
        FQNet.writeSavedJobs(streamId, self.jobs)
        streamWriteString(streamId, self.crewDump)
    end
    if self.op == "move" then streamWriteInt32(streamId, self.delta) end
end

function FQSavedQueueOpEvent:readStream(streamId, connection)
    self.op   = OP_NAMES[streamReadUInt8(streamId)] or "set"
    self.name = streamReadString(streamId)
    if self.op == "set" then
        self.jobs     = FQNet.readSavedJobs(streamId)
        self.crewDump = optString(streamReadString(streamId))
    end
    if self.op == "move" then self.delta = streamReadInt32(streamId) end
    self:run(connection)
end

function FQSavedQueueOpEvent:run(connection)
    if not g_currentMission:getIsServer() then return end
    if self.name == "" then return end
    if self.op == "set" then
        FieldQueueSaved:save(self.name, self.jobs, self.crewDump)
    elseif self.op == "delete" then
        FieldQueueSaved:delete(self.name)
    elseif self.op == "move" then
        FieldQueueSaved:move(self.name, self.delta)
    end
end

------------------------------------------------------------
-- FQCourseCatalogEvent  (server -> all clients)
-- The library's catalogue (no waypoints), after any change on the server.
------------------------------------------------------------
FQCourseCatalogEvent = {}
FQCourseCatalogEvent_mt = Class(FQCourseCatalogEvent, Event)
InitEventClass(FQCourseCatalogEvent, "FQCourseCatalogEvent")

function FQCourseCatalogEvent.emptyNew()
    return Event.new(FQCourseCatalogEvent_mt)
end

function FQCourseCatalogEvent.new()
    return FQCourseCatalogEvent.emptyNew()
end

function FQCourseCatalogEvent:writeStream(streamId, connection)
    FQNet.writeCourseCatalog(streamId)
end

function FQCourseCatalogEvent:readStream(streamId, connection)
    self.entries = FQNet.readCourseCatalog(streamId)
    self:run(connection)
end

function FQCourseCatalogEvent:run(connection)
    if g_currentMission:getIsServer() then return end
    FieldQueueCourses:applyCatalog(self.entries)
end

------------------------------------------------------------
-- FQCourseDeleteEvent  (client -> server)
-- A client removed a library entry (courses page, or "regenerate" on the map page). The server
-- drops it and its published copy, and the catalogue broadcast follows from remove().
------------------------------------------------------------
FQCourseDeleteEvent = {}
FQCourseDeleteEvent_mt = Class(FQCourseDeleteEvent, Event)
InitEventClass(FQCourseDeleteEvent, "FQCourseDeleteEvent")

function FQCourseDeleteEvent.emptyNew()
    return Event.new(FQCourseDeleteEvent_mt)
end

function FQCourseDeleteEvent.new(libKey)
    local self = FQCourseDeleteEvent.emptyNew()
    self.libKey = libKey or ""
    return self
end

function FQCourseDeleteEvent:writeStream(streamId, connection)
    streamWriteString(streamId, self.libKey)
end

function FQCourseDeleteEvent:readStream(streamId, connection)
    self.libKey = streamReadString(streamId)
    self:run(connection)
end

function FQCourseDeleteEvent:run(connection)
    if not g_currentMission:getIsServer() or self.libKey == "" then return end
    FieldQueueCourses:remove(self.libKey)
    if FieldQueue.courses ~= nil then FieldQueue.courses[self.libKey] = nil end
end

------------------------------------------------------------
-- FQLoadLibraryCourseEvent  (client -> server)
-- "Put library course X on vehicle Y." The server has the body and Courseplay syncs the
-- assignment back to every client; the requester gets a one-line result (FQNotifyEvent).
------------------------------------------------------------
FQLoadLibraryCourseEvent = {}
FQLoadLibraryCourseEvent_mt = Class(FQLoadLibraryCourseEvent, Event)
InitEventClass(FQLoadLibraryCourseEvent, "FQLoadLibraryCourseEvent")

function FQLoadLibraryCourseEvent.emptyNew()
    return Event.new(FQLoadLibraryCourseEvent_mt)
end

function FQLoadLibraryCourseEvent.new(vehicle, libKey)
    local self = FQLoadLibraryCourseEvent.emptyNew()
    self.vehicle = vehicle
    self.libKey  = libKey or ""
    return self
end

function FQLoadLibraryCourseEvent:writeStream(streamId, connection)
    NetworkUtil.writeNodeObjectId(streamId, NetworkUtil.getObjectId(self.vehicle))
    streamWriteString(streamId, self.libKey)
end

function FQLoadLibraryCourseEvent:readStream(streamId, connection)
    self.vehicle = NetworkUtil.getObject(NetworkUtil.readNodeObjectId(streamId))
    self.libKey  = streamReadString(streamId)
    self:run(connection)
end

function FQLoadLibraryCourseEvent:run(connection)
    if not g_currentMission:getIsServer() or self.vehicle == nil or self.libKey == "" then return end
    local ok, err = FieldQueueCourses:loadIntoVehicle(self.libKey, self.vehicle)
    if connection ~= nil and FQNotifyEvent ~= nil then
        local text = ok
            and string.format(g_i18n:getText("fq_coursesLoadedNotify"), self.libKey,
                self.vehicle.getName ~= nil and self.vehicle:getName() or "vehicle")
            or string.format(g_i18n:getText("fq_coursesLoadFailed"), tostring(err))
        connection:sendEvent(FQNotifyEvent.new(text))
    end
end

------------------------------------------------------------
-- FQCpFileEvent  (both ways)
-- One piece of a Courseplay course file, as text (FieldQueueCpSync). Client -> server: an
-- upload; server -> client: a download the client asked for. A file goes in pieces of
-- FieldQueueCpSync.CHUNK_BYTES, a few per frame, so a big course does not arrive as one huge
-- message. batchLast marks the last piece of an upload.
------------------------------------------------------------
FQCpFileEvent = {}
FQCpFileEvent_mt = Class(FQCpFileEvent, Event)
InitEventClass(FQCpFileEvent, "FQCpFileEvent")

function FQCpFileEvent.emptyNew()
    return Event.new(FQCpFileEvent_mt)
end

function FQCpFileEvent.new(path, target, part, parts, text, fieldKey, batchLast)
    local self = FQCpFileEvent.emptyNew()
    self.path      = path or ""
    self.target    = target or path or ""
    self.part      = part or 1
    self.parts     = parts or 1
    self.text      = text or ""
    self.fieldKey  = fieldKey or ""
    self.batchLast = batchLast == true
    return self
end

function FQCpFileEvent:writeStream(streamId, connection)
    streamWriteString(streamId, self.path)
    streamWriteString(streamId, self.target)
    streamWriteInt32(streamId, self.part)
    streamWriteInt32(streamId, self.parts)
    streamWriteString(streamId, self.text)
    streamWriteString(streamId, self.fieldKey)
    streamWriteBool(streamId, self.batchLast)
end

function FQCpFileEvent:readStream(streamId, connection)
    self.path      = streamReadString(streamId)
    self.target    = streamReadString(streamId)
    self.part      = streamReadInt32(streamId)
    self.parts     = streamReadInt32(streamId)
    self.text      = streamReadString(streamId)
    self.fieldKey  = streamReadString(streamId)
    self.batchLast = streamReadBool(streamId)
    self:run(connection)
end

function FQCpFileEvent:run(connection)
    if self.parts < 1 or self.part < 1 or self.part > self.parts or self.parts > 4096 then return end
    if g_currentMission:getIsServer() then
        FieldQueueCpSync:receiveUpload(connection, self)
    else
        FieldQueueCpSync:receiveDownload(self)
    end
end

------------------------------------------------------------
-- FQCpDownloadRequestEvent  (client -> server)
-- "Send me these courses": { path = on the server, target = where it goes on the client }.
------------------------------------------------------------
FQCpDownloadRequestEvent = {}
FQCpDownloadRequestEvent_mt = Class(FQCpDownloadRequestEvent, Event)
InitEventClass(FQCpDownloadRequestEvent, "FQCpDownloadRequestEvent")

function FQCpDownloadRequestEvent.emptyNew()
    return Event.new(FQCpDownloadRequestEvent_mt)
end

function FQCpDownloadRequestEvent.new(items)
    local self = FQCpDownloadRequestEvent.emptyNew()
    self.items = items or {}
    return self
end

function FQCpDownloadRequestEvent:writeStream(streamId, connection)
    streamWriteInt32(streamId, #self.items)
    for _, it in ipairs(self.items) do
        streamWriteString(streamId, it.path or "")
        streamWriteString(streamId, it.target or it.path or "")
    end
end

function FQCpDownloadRequestEvent:readStream(streamId, connection)
    local n = streamReadInt32(streamId)
    self.items = {}
    for _ = 1, n do
        table.insert(self.items, { path = streamReadString(streamId), target = streamReadString(streamId) })
    end
    self:run(connection)
end

function FQCpDownloadRequestEvent:run(connection)
    if not g_currentMission:getIsServer() or connection == nil then return end
    FieldQueueCpSync:queueDownload(connection, self.items)
end

------------------------------------------------------------
-- FQSetCrewEvent  (client -> server)
-- A harvester's unloader crew changed in the menu (FieldQueue:setCrew).
------------------------------------------------------------
FQSetCrewEvent = {}
FQSetCrewEvent_mt = Class(FQSetCrewEvent, Event)
InitEventClass(FQSetCrewEvent, "FQSetCrewEvent")

function FQSetCrewEvent.emptyNew()
    return Event.new(FQSetCrewEvent_mt)
end

function FQSetCrewEvent.new(harvester, dumpName, vehicles)
    local self = FQSetCrewEvent.emptyNew()
    self.harvester = harvester
    self.dumpName  = dumpName
    self.vehicles  = vehicles or {}
    return self
end

function FQSetCrewEvent:writeStream(streamId, connection)
    NetworkUtil.writeNodeObjectId(streamId, NetworkUtil.getObjectId(self.harvester))
    FQNet.writeCrew(streamId, self.dumpName, self.vehicles)
end

function FQSetCrewEvent:readStream(streamId, connection)
    self.harvester = NetworkUtil.getObject(NetworkUtil.readNodeObjectId(streamId))
    local ids
    self.dumpName, ids = FQNet.readCrew(streamId)
    self.vehicles = {}
    for _, id in ipairs(ids) do
        local v = NetworkUtil.getObject(id)
        if v ~= nil then table.insert(self.vehicles, v) end
    end
    self:run(connection)
end

function FQSetCrewEvent:run(connection)
    if not g_currentMission:getIsServer() or self.harvester == nil then return end
    FieldQueue:setCrew(self.harvester, self.dumpName, self.vehicles)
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
    -- The map menu's two global stores. Change events only reach clients present at the change;
    -- this is how a client that joins later gets the same picture.
    FQNet.writeSavedQueues(streamId)
    FQNet.writeCourseCatalog(streamId)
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
        local savedQueues, savedOrder, savedDumps = FQNet.readSavedQueues(streamId)
        FieldQueueSaved:applySync(savedQueues, savedOrder, savedDumps)
        FieldQueueCourses:applyCatalog(FQNet.readCourseCatalog(streamId))
        FieldQueue.vlog(string.format("[FieldQueue] FieldQueueSync:readStream: %d markers, %d queues", markerCount, nameCount))
        FieldQueueSync:superClass().readStream(self, streamId, connection)
    end
end

