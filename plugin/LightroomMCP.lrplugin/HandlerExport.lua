local LrApplication = import 'LrApplication'
local LrDate = import 'LrDate'
local LrExportSession = import 'LrExportSession'
local LrFileUtils = import 'LrFileUtils'
local LrFunctionContext = import 'LrFunctionContext'
local LrPathUtils = import 'LrPathUtils'
local LrProgressScope = import 'LrProgressScope'
local LrTasks = import 'LrTasks'

local JSON = require 'JSON'
local KeywordTree = require 'KeywordTree'
local PhotoLookup = require 'PhotoLookup'
local Log = require 'Log'
local ExportPresets = require 'ExportPresets'
local ExportSettings = require 'ExportSettings'
local Watermarks = require 'Watermarks'

local ExportHandler = {}

-- Lightroom's default collision handling is "ask", which opens a modal
-- ("The following files already exist") and blocks the export task until a
-- human clicks. Over the bridge that hangs the request until the server
-- timeout and queues every later request behind it, so re-exporting the same
-- photo to the same folder wedged the plugin. Never prompt.
local COLLISION_HANDLING = {
    rename = 'rename',
    overwrite = 'overwrite',
    skip = 'skip',
}
local DEFAULT_COLLISION_HANDLING = 'rename'
local DEFAULT_JPEG_QUALITY = 90
-- Lightroom's largest exported edge; leaves an edge nobody limited unconstrained.
local MAX_EXPORT_EDGE = 65000
-- Upper bound for photos_per_session; a group must finish well inside the
-- server timeout because a running session cannot be cancelled.
local MAX_PHOTOS_PER_SESSION = 50

local EXPORT_FORMATS = {
    jpeg = 'JPEG',
    png = 'PNG',
    tiff = 'TIFF',
    original = 'ORIGINAL',
}

-- Expands a leading ~/ and refuses a relative path: one resolves against
-- Lightroom's working directory ("/" on macOS), which fails with an unhelpful
-- "Read-only file system".
local function absolutePath(destination)
    if destination:match("^~[/\\]") then
        destination = LrPathUtils.child(LrPathUtils.getStandardFilePath("home"), destination:sub(3))
    end
    local absolute
    if WIN_ENV then
        absolute = destination:match("^%a:[/\\]") or destination:match("^\\\\")
    else
        absolute = destination:match("^/")
    end
    if not absolute then
        error("destination must be an absolute path")
    end
    return destination
end

local function requireFormat(requestedFormat)
    if requestedFormat ~= nil and type(requestedFormat) ~= "string" then
        error("format must be one of: jpeg, png, tiff, original")
    end
    local resolvedFormat = EXPORT_FORMATS[requestedFormat and requestedFormat:lower() or 'jpeg']
    if not resolvedFormat then
        error("format must be one of: jpeg, png, tiff, original")
    end
    return resolvedFormat
end

-- Lightroom's jpeg_quality is 0-1; the tool's quality is 0-100.
local function jpegQuality(quality)
    if type(quality) ~= "number" or quality ~= quality or quality < 0 or quality > 100 then
        error("quality must be a number between 0 and 100")
    end
    return quality / 100
end

-- Export settings when no preset is given: the tool's own defaults.
local function defaultSettings(args)
    local settings = {
        LR_jpeg_quality = jpegQuality(args.quality or DEFAULT_JPEG_QUALITY),
    }
    local format = requireFormat(args.format)
    settings.LR_format = format
    if format == 'JPEG' then
        settings.LR_export_colorSpace = 'sRGB'
    elseif format == 'TIFF' then
        settings.LR_tiff_compressionMethod = 'compressionMethod_LZW'
    end
    return settings
end

-- Export settings from a saved preset, with only the arguments the caller
-- passed layered on top: the preset's sharpening, renaming, metadata and
-- watermark settings survive a quality or size override.
local function presetSettings(preset, args)
    local settings = preset.settings
    if args.format ~= nil then
        settings.LR_format = requireFormat(args.format)
    end
    if args.quality ~= nil then
        settings.LR_jpeg_quality = jpegQuality(args.quality)
        -- Lightroom ignores the quality while a file size limit is on.
        settings.LR_jpeg_useLimitSize = false
    end
    -- Opening another application would leave it waiting for a user.
    settings.LR_export_postProcessing = 'doNothing'
    return settings
end

-- width and height limit each edge in pixels. 'wh' is the only resize type that
-- reads them that way: 'longEdge' ignores width and treats height as the long
-- edge. A preset's other edge survives only if it already means the same thing.
local function applySizeLimit(settings, args)
    if not args.width and not args.height then return end
    local keepsOtherEdge = settings.LR_size_doConstrain
        and settings.LR_size_resizeType == 'wh'
        and (settings.LR_size_units == nil or settings.LR_size_units == 'pixels')
    settings.LR_size_maxWidth = args.width or (keepsOtherEdge and settings.LR_size_maxWidth) or MAX_EXPORT_EDGE
    settings.LR_size_maxHeight = args.height or (keepsOtherEdge and settings.LR_size_maxHeight) or MAX_EXPORT_EDGE
    settings.LR_size_doConstrain = true
    settings.LR_size_resizeType = 'wh'
    settings.LR_size_units = 'pixels'
    settings.LR_size_doNotEnlarge = true
end

-- Lightroom's export session ignores size_percentage and truncates
-- size_megapixels to a whole number (0.5 writes no file), so these sizes are
-- turned into a long edge for each photo.
local function scaleForPhoto(settings, dimensions)
    if settings.LR_size_resizeType == 'percentage' then
        return settings.LR_size_percentage / 100
    end
    return math.sqrt(settings.LR_size_megapixels * 1000000 / (dimensions.width * dimensions.height))
end

local function needsProportionalSize(settings)
    if not settings.LR_size_doConstrain then return false end
    local megapixels = settings.LR_size_megapixels
    return settings.LR_size_resizeType == 'percentage'
        or (settings.LR_size_resizeType == 'megapixels' and megapixels ~= math.floor(megapixels))
end

-- Each photo gets its own session so a batch can be cancelled between photos,
-- so what Lightroom would count across one session is set for each photo here.
-- Returns nil and a reason when the photo's size cannot be worked out.
local function settingsForPhoto(baseSettings, photo, index, total)
    local settings = {}
    for key, value in pairs(baseSettings) do settings[key] = value end
    settings.LR_initialSequenceNumber = (settings.LR_initialSequenceNumber or 1) + index - 1
    if type(settings.LR_tokens) == "string" then
        settings.LR_tokens = settings.LR_tokens:gsub("{{naming_sequenceTotal_(%d)Digits?}}", function(digits)
            return string.format("%0" .. digits .. "d", total)
        end)
    end
    if needsProportionalSize(settings) then
        local dimensions = photo:getRawMetadata('croppedDimensions')
        if type(dimensions) ~= "table" or not dimensions.width or not dimensions.height then
            return nil, "Lightroom reported no dimensions for this photo"
        end
        local edge = math.max(dimensions.width, dimensions.height) * scaleForPhoto(settings, dimensions)
        edge = math.max(1, math.floor(edge + 0.5))
        settings.LR_size_resizeType = 'longEdge'
        settings.LR_size_units = 'pixels'
        settings.LR_size_maxWidth = edge
        settings.LR_size_maxHeight = edge
    end
    return settings
end

-- Ids Lightroom writes for its built-in watermarks start with "<" (no file).
local function isBuiltInWatermarkId(id)
    return type(id) == "string" and id:sub(1, 1) == "<"
end

-- Applies the watermark argument, or checks a watermark id passed in settings.
-- Lightroom silently exports without a watermark when the id matches none, so
-- an unknown id is refused before anything is exported. Returns the watermark
-- used (name, id) or nil.
local function applyWatermark(exportSettings, args)
    local watermark = args.watermark
    if watermark == false then
        exportSettings.LR_useWatermark = false
        return nil
    end
    if watermark ~= nil then
        if type(watermark) ~= "string" then
            error("watermark must be a watermark name, id or file from list_watermarks, or false", 0)
        end
        local entry = Watermarks.resolve(watermark)
        exportSettings.LR_useWatermark = true
        exportSettings.LR_watermarking_id = entry.id
        return { name = entry.name, id = entry.id }
    end
    local settings = type(args.settings) == "table" and args.settings or {}
    if settings.useWatermark == nil and settings.watermarking_id == nil then return nil end
    if not exportSettings.LR_useWatermark then return nil end
    local id = exportSettings.LR_watermarking_id
    if id == nil then
        error("settings.useWatermark needs a watermark: pass watermark or settings.watermarking_id", 0)
    end
    if isBuiltInWatermarkId(id) then return { id = id } end
    for _, entry in ipairs(Watermarks.list()) do
        if entry.usable and entry.id == id then return { name = entry.name, id = id } end
    end
    error("settings.watermarking_id '" .. tostring(id) .. "' matches no watermark (use list_watermarks)", 0)
end

-- Checks every argument, resolves the photos and builds the export settings,
-- then creates the destination folder. Shared by the per-group export and the
-- background export.
local function prepareExport(args)
    if not args.photo_ids or #args.photo_ids == 0 then
        error("photo_ids is required")
    end

    local preset
    if args.export_preset ~= nil then
        preset = ExportPresets.resolve(args.export_preset, args.export_preset_folder)
    elseif args.export_preset_folder ~= nil then
        error("export_preset_folder requires export_preset")
    end

    local destination
    if args.destination ~= nil then
        if type(args.destination) ~= "string" or args.destination:match("^%s*$") then
            error("destination is required")
        end
        if args.destination:find("[%z\1-\31]") then
            error("destination must not contain control characters")
        end
        destination = absolutePath(args.destination)
    elseif not preset then
        error("destination is required")
    else
        local destinationType = preset.settings.LR_export_destinationType
        if not ExportPresets.FIXED_DESTINATION_TYPES[destinationType]
            or (destinationType == 'specificFolder' and not preset.settings.LR_export_destinationPathPrefix) then
            error("Export preset '" .. preset.name .. "' has no fixed destination ("
                .. tostring(destinationType) .. "); pass destination")
        end
    end

    -- Every argument is checked before the folder is created, so a rejected
    -- call leaves nothing behind.
    local collisionHandling = args.on_existing or DEFAULT_COLLISION_HANDLING
    if not COLLISION_HANDLING[collisionHandling] then
        error("on_existing must be one of: rename, overwrite, skip")
    end

    ExportSettings.requireNoConflict(args)
    local extraSettings = ExportSettings.validate(args.settings)

    local exportSettings = preset and presetSettings(preset, args) or defaultSettings(args)
    if extraSettings then
        for key, value in pairs(extraSettings) do exportSettings[key] = value end
        -- Lightroom ignores the quality while a file size limit is on.
        if extraSettings.LR_jpeg_quality ~= nil and extraSettings.LR_jpeg_useLimitSize == nil then
            exportSettings.LR_jpeg_useLimitSize = false
        end
    end
    exportSettings.LR_collisionHandling = COLLISION_HANDLING[collisionHandling]
    local watermarkUsed = applyWatermark(exportSettings, args)

    applySizeLimit(exportSettings, args)

    -- One session per photo by default, so a batch can be cancelled between
    -- photos. photos_per_session > 1 hands Lightroom several photos at once,
    -- which it renders in parallel; cancelling then waits for the running
    -- group. A size Lightroom cannot apply to a whole session (percentage,
    -- fractional megapixels) keeps one photo per session.
    local perSession = 1
    if args.photos_per_session ~= nil then
        if args.background then
            error("photos_per_session does not apply with background: Lightroom exports all photos in one session", 0)
        end
        local n = args.photos_per_session
        if type(n) ~= "number" or n ~= math.floor(n) or n < 1 or n > MAX_PHOTOS_PER_SESSION then
            error("photos_per_session must be a whole number from 1 to " .. MAX_PHOTOS_PER_SESSION)
        end
        perSession = n
    end
    if needsProportionalSize(exportSettings) then perSession = 1 end

    local catalog = LrApplication.activeCatalog()

    -- Resolved without read access: the lookup runs catalog queries, which
    -- must not nest inside withReadAccessDo. Never hold read access across
    -- the export either: doExportOnCurrentTask() can run for minutes on a
    -- large batch, and holding it for that span blocks every other handler
    -- (list_collections, get_selected_photos, ...) and on macOS wedged the
    -- bridge until a manual restart (issue #128). LrExportSession acquires
    -- its own catalog access during rendering.
    local photosToExport = {}
    local missingIds = {}
    for _, entry in ipairs(PhotoLookup.resolveMany(catalog, args.photo_ids)) do
        if entry.photo then
            table.insert(photosToExport, entry.photo)
        else
            missingIds[#missingIds + 1] = tostring(entry.id)
        end
    end

    if #photosToExport == 0 then
        error("No photos found to export")
    end

    local presetFolder
    if not destination and exportSettings.LR_export_destinationType == 'specificFolder' then
        presetFolder = ExportPresets.specificFolderPath(exportSettings.LR_export_destinationPathPrefix,
            exportSettings.LR_export_useSubfolder, exportSettings.LR_export_destinationPathSuffix)
    end

    local exportFolder = destination or presetFolder
    if exportFolder then
        -- Lightroom refuses a missing folder with its own error, in the UI
        -- language; create it as export_photo_metadata and export_develop_preset do.
        local existing = LrFileUtils.exists(exportFolder)
        if existing == false then
            LrFileUtils.createAllDirectories(exportFolder)
            if LrFileUtils.exists(exportFolder) ~= "directory" then
                error("could not create destination folder: " .. exportFolder)
            end
        elseif existing ~= "directory" then
            error("destination is not a directory: " .. exportFolder)
        end
    end

    -- destinationType=specificFolder makes LR honour
    -- LR_export_destinationPathPrefix; sourceFolder ignores it and
    -- writes next to the original. Without a destination argument the
    -- preset's own destination (type, folder, subfolder) is kept.
    if destination then
        exportSettings.LR_export_destinationType = 'specificFolder'
        exportSettings.LR_export_destinationPathPrefix = destination
        exportSettings.LR_export_useSubfolder = false
    else
        destination = presetFolder or exportSettings.LR_export_destinationType
    end

    return {
        photos = photosToExport,
        missingIds = missingIds,
        exportSettings = exportSettings,
        destination = destination,
        preset = preset,
        watermark = watermarkUsed,
        collisionHandling = collisionHandling,
        perSession = perSession,
        renumber = preset ~= nil or extraSettings ~= nil,
    }
end

local function presetSummary(preset)
    if not preset then return nil end
    return { name = preset.name, folder = preset.folder, scope = preset.scope, file = preset.file }
end

-- Reads a session's renditions in order and calls record(key, ok, reason, path) for
-- each. Returns the set of photo ids Lightroom made a rendition for; a photo
-- without one was skipped (on_existing skip) or not rendered.
local function readRenditions(exportSession, group, renditionParams, record)
    local inGroup = {}
    for _, groupPhoto in ipairs(group) do inGroup[groupPhoto] = true end
    local rendered = {}
    local renditionIndex = 0
    for _, rendition in exportSession:renditions(renditionParams) do
        renditionIndex = renditionIndex + 1
        -- Renditions come in the session's photo order; rendition.photo
        -- names the photo when Lightroom provides it.
        local renditionPhoto = rendition.photo
        if not inGroup[renditionPhoto] then renditionPhoto = group[renditionIndex] or group[1] end
        local key = tostring(renditionPhoto.localIdentifier)
        rendered[key] = true
        local ok, pathOrMessage = rendition:waitForRender()
        if ok and LrFileUtils.exists(pathOrMessage) then
            record(key, true, nil, pathOrMessage)
        else
            record(key, false, ok and "Lightroom wrote no file" or tostring(pathOrMessage))
        end
    end
    return rendered
end

local function runExport(args, context, run)
    local prep = prepareExport(args)
    local photosToExport = prep.photos
    local exportSettings = prep.exportSettings
    local collisionHandling = prep.collisionHandling
    local destination = prep.destination
    local perSession = prep.perSession
    local renumber = prep.renumber

    local exportedCount = 0
    local skippedCount = 0
    local failed = {}
    local remainingIds = {}
    local lastName
    local index = 1
    while index <= #photosToExport do
        if context and context:isCanceled() then
            for nextIndex = index, #photosToExport do
                remainingIds[#remainingIds + 1] = tostring(photosToExport[nextIndex].localIdentifier)
            end
            break
        end
        run.lastPhotoAt = LrDate.currentTime()
        local photo = photosToExport[index]
        local group = {}
        for i = index, math.min(index + perSession - 1, #photosToExport) do
            group[#group + 1] = photosToExport[i]
        end
        local name = photo:getFormattedMetadata("fileName") or tostring(photo.localIdentifier)
        if context then context:report(exportedCount, #photosToExport, name) end
        local groupSettings, settingsError = exportSettings, nil
        if renumber then
            groupSettings, settingsError = settingsForPhoto(exportSettings, photo, index, #photosToExport)
        end
        if groupSettings then
            local exportSession = LrExportSession {
                photosToExport = group,
                exportSettings = groupSettings,
            }
            exportSession:doExportOnCurrentTask()
            local rendered = readRenditions(exportSession, group, nil, function(key, ok, reason)
                if ok then
                    exportedCount = exportedCount + 1
                    if context and #group > 1 then context:report(exportedCount, #photosToExport, name) end
                else
                    failed[#failed + 1] = { id = key, reason = reason }
                end
            end)
            for _, groupPhoto in ipairs(group) do
                local key = tostring(groupPhoto.localIdentifier)
                if not rendered[key] then
                    if collisionHandling == 'skip' then
                        skippedCount = skippedCount + 1
                    else
                        failed[#failed + 1] = { id = key, reason = "Lightroom rendered no file" }
                    end
                end
            end
        else
            for _, groupPhoto in ipairs(group) do
                failed[#failed + 1] = { id = tostring(groupPhoto.localIdentifier), reason = settingsError }
            end
        end
        lastName = name
        index = index + #group
    end
    if context and lastName then context:report(exportedCount, #photosToExport, lastName) end

    Log.info(string.format("Exported %d photos to: %s (skipped %d, failed %d)",
        exportedCount, destination, skippedCount, #failed))

    return {
        success = #failed == 0,
        exported = exportedCount,
        skipped = skippedCount,
        failed = #failed > 0 and failed or nil,
        missing = prep.missingIds,
        complete = #remainingIds == 0,
        remaining_ids = #remainingIds > 0 and remainingIds or nil,
        destination = destination,
        preset = presetSummary(prep.preset),
        watermark = prep.watermark,
    }
end

-- Parallel export sessions wrote no file at all (6 calls, empty folder, LrC 15.6).
local currentRun = nil
-- An export session can hang without an error and never return. Without a limit
-- that one call would refuse every later export until the plug-in reloads.
local STALE_PHOTO_SECONDS = 300

-- Background exports, newest last. Kept in memory only: a plug-in reload or a
-- Lightroom restart forgets them (the files on disk stay).
local jobs = {}
local jobOrder = {}
local MAX_KEPT_JOBS = 20
local jobCounter = 0

local function copyList(list)
    if #list == 0 then return nil end
    local copy = {}
    for i, value in ipairs(list) do copy[i] = value end
    return copy
end

-- What get_export_status and cancel_export report about a job.
local function jobStatus(job)
    local now = LrDate.currentTime()
    local finishedAt = job.finishedAt or now
    local success
    if job.state ~= "running" then success = #job.failed == 0 and job.error == nil end
    return {
        job_id = job.id,
        state = job.state,
        running = job.state == "running",
        total = job.total,
        exported = job.exported,
        skipped = job.skipped,
        failed = copyList(job.failed),
        missing = job.missing,
        remaining_ids = copyList(job.remaining),
        last_file = job.lastFile,
        elapsed_seconds = math.floor(finishedAt - job.startedAt + 0.5),
        -- Seconds since a photo last finished while the job runs. A large value
        -- usually means a Lightroom dialog (AI Updates Recommended) waits for a click.
        seconds_since_progress = job.state == "running"
            and math.floor(now - job.lastProgressAt + 0.5) or nil,
        cancel_requested = job.cancelRequested or nil,
        success = success,
        error = job.error,
        destination = job.destination,
        preset = job.preset,
        watermark = job.watermark,
        sessions = job.sessions,
    }
end

local function rememberJob(job)
    jobs[job.id] = job
    jobOrder[#jobOrder + 1] = job.id
    while #jobOrder > MAX_KEPT_JOBS do
        local oldest = table.remove(jobOrder, 1)
        if jobs[oldest] and jobs[oldest].state ~= "running" then
            jobs[oldest] = nil
        else
            table.insert(jobOrder, 1, oldest)
            break
        end
    end
end

local function isCancelled(job, scope)
    return job.cancelRequested or (scope ~= nil and scope:isCanceled())
end

-- Runs a background job: normally one export session holding every photo, as
-- Lightroom's own Export dialog does, so Lightroom renders them in parallel
-- with a single progress bar. A size it cannot apply to a whole session
-- (percentage, fractional megapixels) falls back to one session per photo.
local function runBackgroundJob(job, prep, scope, run)
    local photos = prep.photos
    local groups = {}
    if needsProportionalSize(prep.exportSettings) then
        for _, photo in ipairs(photos) do groups[#groups + 1] = { photo } end
    else
        groups[1] = photos
    end
    job.sessions = #groups

    local done = 0
    local index = 1
    local stoppedAt
    for groupIndex, group in ipairs(groups) do
        if isCancelled(job, scope) then
            stoppedAt = groupIndex
            break
        end
        local settings, settingsError = prep.exportSettings, nil
        if #groups > 1 and prep.renumber then
            settings, settingsError = settingsForPhoto(prep.exportSettings, group[1], index, #photos)
        end
        if settings then
            local exportSession = LrExportSession {
                photosToExport = group,
                exportSettings = settings,
            }
            -- Iterating the renditions drives the export; stopIfCanceled ends it
            -- when the progress bar is cancelled (its x button or cancel_export).
            local rendered = readRenditions(exportSession, group, {
                progressScope = #groups == 1 and scope or nil,
                renderProgressPortion = 1,
                stopIfCanceled = true,
            }, function(key, ok, reason, path)
                done = done + 1
                local now = LrDate.currentTime()
                run.lastPhotoAt = now
                job.lastProgressAt = now
                if ok then
                    job.exported = job.exported + 1
                    job.lastFile = path:match("[^/\\]+$") or path
                elseif isCancelled(job, scope) then
                    job.remaining[#job.remaining + 1] = key
                else
                    job.failed[#job.failed + 1] = { id = key, reason = reason }
                end
                if scope then
                    scope:setPortionComplete(done, #photos)
                    scope:setCaption(string.format("%d / %d", done, #photos))
                end
            end)
            for _, groupPhoto in ipairs(group) do
                local key = tostring(groupPhoto.localIdentifier)
                if not rendered[key] then
                    if isCancelled(job, scope) then
                        job.remaining[#job.remaining + 1] = key
                    elseif prep.collisionHandling == 'skip' then
                        job.skipped = job.skipped + 1
                    else
                        job.failed[#job.failed + 1] = { id = key, reason = "Lightroom rendered no file" }
                    end
                end
            end
        else
            for _, groupPhoto in ipairs(group) do
                job.failed[#job.failed + 1] = { id = tostring(groupPhoto.localIdentifier), reason = settingsError }
            end
            done = done + #group
        end
        index = index + #group
    end
    if stoppedAt then
        for groupIndex = stoppedAt, #groups do
            for _, photo in ipairs(groups[groupIndex]) do
                job.remaining[#job.remaining + 1] = tostring(photo.localIdentifier)
            end
        end
    end
end

-- Starts one export of all photos on its own Lightroom task and returns at once
-- with a job id; get_export_status follows it and cancel_export stops it. The
-- export no longer depends on the tool call, so a client timeout cannot cut
-- it short.
local function startBackgroundExport(args, run)
    local prep = prepareExport(args)
    local now = LrDate.currentTime()
    jobCounter = jobCounter + 1
    local job = {
        id = string.format("export-%d-%d", math.floor(now), jobCounter),
        state = "running",
        total = #prep.photos,
        exported = 0,
        skipped = 0,
        failed = {},
        remaining = {},
        missing = prep.missingIds,
        destination = prep.destination,
        preset = presetSummary(prep.preset),
        watermark = prep.watermark,
        startedAt = now,
        lastProgressAt = now,
    }
    rememberJob(job)
    Log.info(string.format("Background export %s: %d photos to %s", job.id, job.total, tostring(job.destination)))

    LrFunctionContext.postAsyncTaskWithContext("LightroomMCPExport", function(functionContext)
        local scope = LrProgressScope {
            title = string.format("Export: %d Fotos", job.total),
            functionContext = functionContext,
        }
        scope:setCancelable(true)
        job.scope = scope
        local ok, message = LrTasks.pcall(runBackgroundJob, job, prep, scope, run)
        if not ok then job.error = tostring(message) end
        if job.error then
            job.state = "failed"
        elseif #job.remaining > 0 or isCancelled(job, scope) then
            job.state = "cancelled"
        else
            job.state = "done"
        end
        job.finishedAt = LrDate.currentTime()
        job.scope = nil
        scope:done()
        if currentRun == run then currentRun = nil end
        Log.info(string.format("Background export %s %s: exported %d, skipped %d, failed %d, remaining %d",
            job.id, job.state, job.exported, job.skipped, #job.failed, #job.remaining))
    end)

    local status = jobStatus(job)
    status.started = true
    return status
end

function ExportHandler.exportPhotos(args, context)
    local now = LrDate.currentTime()
    if currentRun and now - currentRun.lastPhotoAt < STALE_PHOTO_SECONDS then
        if currentRun.jobId then
            error("A background export (" .. currentRun.jobId .. ") is running; follow it with "
                .. "get_export_status, then call again", 0)
        end
        error("export_photos is already running; wait for it to finish, then call again")
    end
    if args.background ~= nil and type(args.background) ~= "boolean" then
        error("background must be true or false", 0)
    end
    local run = { lastPhotoAt = now }
    currentRun = run
    if args.background then
        local ok, result = LrTasks.pcall(startBackgroundExport, args, run)
        if not ok then
            if currentRun == run then currentRun = nil end
            error(result, 0)
        end
        if result.state == "running" then
            run.jobId = result.job_id
        else
            -- The job already finished (its task ran inline); report the final state.
            result = jobStatus(jobs[result.job_id])
            result.started = true
        end
        return result
    end
    local ok, result = LrTasks.pcall(runExport, args, context, run)
    if currentRun == run then currentRun = nil end
    if not ok then error(result, 0) end
    return result
end

local function findJob(jobId)
    if jobId ~= nil then
        if type(jobId) ~= "string" or jobId == "" then error("job_id must be a job id from export_photos", 0) end
        local job = jobs[jobId]
        if not job then
            error("No export job '" .. jobId .. "' (jobs are forgotten when the plug-in reloads)", 0)
        end
        return job
    end
    local latest = jobOrder[#jobOrder]
    return latest and jobs[latest] or nil
end

-- Reports a background export: by job_id, or the latest one when omitted.
function ExportHandler.getExportStatus(args)
    args = args or {}
    if type(args) ~= "table" then error("arguments must be an object", 0) end
    local job = findJob(args.job_id)
    if not job then
        return { running = false, message = "No background export has run since the plug-in started" }
    end
    return jobStatus(job)
end

-- Cancels a running background export, as the x on its progress bar does.
-- Photos Lightroom is already rendering still finish; the rest are listed in
-- remaining_ids.
function ExportHandler.cancelExport(args)
    args = args or {}
    if type(args) ~= "table" then error("arguments must be an object", 0) end
    local job = findJob(args.job_id)
    if not job then error("No background export to cancel", 0) end
    if job.state == "running" then
        job.cancelRequested = true
        if job.scope then job.scope:cancel() end
        Log.info("Cancel requested for background export " .. job.id)
    end
    return jobStatus(job)
end

-- Lists the export presets saved on disk, including ones that cannot run over
-- the bridge (other export services) with the reason, so a failed lookup in
-- export_photos can be explained.
function ExportHandler.listExportPresets(args)
    args = args or {}
    if args.folder ~= nil and (type(args.folder) ~= "string" or args.folder:match("^%s*$")) then
        error("folder must be a non-empty string")
    end
    if args.include_settings ~= nil and type(args.include_settings) ~= "boolean" then
        error("include_settings must be true or false")
    end
    local presets = ExportPresets.list(args.folder, args.include_settings == true)
    return {
        presets = presets,
        count = #presets,
    }
end

-- Lists the watermarks saved in Lightroom (Edit Watermarks), with the id that
-- export_photos needs, so an export can name one.
function ExportHandler.listWatermarks(args)
    args = args or {}
    if type(args) ~= "table" then error("arguments must be an object", 0) end
    local watermarks = Watermarks.list()
    return {
        watermarks = watermarks,
        count = #watermarks,
    }
end

-- Same cap as an explicit photo_ids list. The selection has none of its own:
-- with nothing selected getTargetPhotos() is the whole filmstrip, which can
-- outlast the server timeout and hold the read gate throughout.
local MAX_METADATA_PHOTOS = 1000
local RECORD_RAW_KEYS = {
    'keywords', 'gps', 'gpsAltitude', 'uuid', 'path', 'fileFormat', 'isVirtualCopy',
    'dateTimeOriginalISO8601', 'dimensions', 'croppedDimensions', 'rating',
    'colorNameForLabel', 'pickStatus',
}
local RECORD_FORMATTED_KEYS = {
    'fileName', 'title', 'caption', 'location', 'city', 'stateProvince', 'country', 'isoCountryCode',
}

-- Only groups that carry a value are written, as get_photo_metadata does.
local function nonEmptyGroup(fields)
    for _, v in pairs(fields) do
        if v ~= nil and v ~= "" then return fields end
    end
    return nil
end

local function sizeOf(dimensions)
    if type(dimensions) ~= "table" then return nil end
    return { width = dimensions.width, height = dimensions.height }
end

-- Writes the catalog metadata of many photos to one JSON file.
--
-- get_photo_metadata answers for a single photo and carries its develop
-- settings, so reading a few hundred photos means a few hundred large replies.
-- This writes the organisational metadata (file, capture time, dimensions,
-- rating, title/caption, GPS, location, keywords and keyword paths) for the
-- given photos -- or the current selection / filmstrip when photo_ids is
-- omitted -- to disk, where a script can read it without it passing through
-- the client.
function ExportHandler.exportPhotoMetadata(args)
    args = args or {}

    local destination = args.destination
    if type(destination) ~= "string" or destination:match("^%s*$") then
        error("destination is required")
    end
    -- io.open stops at a NUL byte, so "/x/.zshrc\0.json" would pass the .json
    -- check and write to ".zshrc".
    if destination:find("[%z\1-\31]") then
        error("destination must not contain control characters")
    end
    if not destination:lower():match("%.json$") then
        error("destination must be a .json file path")
    end
    destination = absolutePath(destination)
    if args.photo_ids ~= nil and (type(args.photo_ids) ~= "table" or #args.photo_ids == 0) then
        error("photo_ids must be a non-empty array when given")
    end
    if args.overwrite ~= nil and type(args.overwrite) ~= "boolean" then
        error("overwrite must be a boolean")
    end
    -- Refuse to replace a file unless asked, like export_photos: the path can
    -- come from text an attacker controls (a caption), and any .json the
    -- Lightroom process can write would otherwise be clobbered.
    local function checkDestination()
        local existing = LrFileUtils.exists(destination)
        if existing == "directory" then
            error("destination is a directory: " .. destination)
        end
        if existing and args.overwrite ~= true then
            error("destination already exists: " .. destination .. " (pass overwrite: true to replace it)")
        end
        return existing
    end
    checkDestination()

    local catalog = LrApplication.activeCatalog()

    -- Both lookups run OUTSIDE the read gate: getTargetPhotos() yields to the
    -- UI thread and deadlocks inside it on Windows (#124/#134).
    local photos = {}
    local missingIds = {}
    if args.photo_ids then
        -- The same photo can be named twice, by id and by path.
        local seen = {}
        for _, entry in ipairs(PhotoLookup.resolveMany(catalog, args.photo_ids)) do
            if entry.photo then
                if not seen[entry.photo] then
                    seen[entry.photo] = true
                    table.insert(photos, entry.photo)
                end
            else
                table.insert(missingIds, tostring(entry.id))
            end
        end
    else
        photos = catalog:getTargetPhotos() or {}
        if #photos > MAX_METADATA_PHOTOS then
            error(string.format("%d photos are selected (or in the filmstrip); export at most %d "
                .. "at a time by selecting fewer or passing photo_ids", #photos, MAX_METADATA_PHOTOS))
        end
    end

    if #photos == 0 then
        if #missingIds > 0 then
            error("No photos found to export metadata for (not found: "
                .. table.concat(missingIds, ", ") .. ")")
        end
        error("No photos found to export metadata for")
    end

    local raw = catalog:batchGetRawMetadata(photos, RECORD_RAW_KEYS) or {}
    local formatted = catalog:batchGetFormattedMetadata(photos, RECORD_FORMATTED_KEYS) or {}
    local records = {}
    catalog:withReadAccessDo(function()
        local pathOfKeyword = {}
        for _, photo in ipairs(photos) do
            local r = raw[photo] or {}
            local f = formatted[photo] or {}
            local keywords = {}
            local keywordPaths = {}
            for _, kw in ipairs(r.keywords or {}) do
                local path = pathOfKeyword[kw]
                if not path then
                    path = KeywordTree.pathOf(kw)
                    pathOfKeyword[kw] = path
                end
                table.insert(keywords, kw:getName())
                table.insert(keywordPaths, path)
            end

            local gpsData = nil
            if r.gps then
                gpsData = nonEmptyGroup({
                    latitude = r.gps.latitude,
                    longitude = r.gps.longitude,
                    altitude = r.gpsAltitude,
                })
            end

            table.insert(records, {
                id = photo.localIdentifier,
                uuid = r.uuid,
                path = r.path,
                filename = f.fileName,
                fileFormat = r.fileFormat,
                isVirtualCopy = r.isVirtualCopy,
                captureTime = r.dateTimeOriginalISO8601,
                dimensions = sizeOf(r.dimensions),
                croppedDimensions = sizeOf(r.croppedDimensions),
                rating = r.rating,
                colorLabel = r.colorNameForLabel,
                pickStatus = r.pickStatus,
                title = f.title,
                caption = f.caption,
                gps = gpsData,
                location = nonEmptyGroup({
                    sublocation = f.location,
                    city = f.city,
                    stateProvince = f.stateProvince,
                    country = f.country,
                    isoCountryCode = f.isoCountryCode,
                }),
                keywords = keywords,
                keywordPaths = keywordPaths,
            })
        end
    end)

    local parent = LrPathUtils.parent(destination)
    if parent and not LrFileUtils.exists(parent) then
        LrFileUtils.createAllDirectories(parent)
    end

    -- Encoded before the file is opened, so an encoding error leaves nothing
    -- behind, and checked again: a file may have appeared while photos were read.
    local text = JSON:encode({ version = 1, count = #records, photos = records })
    local existedBefore = checkDestination()

    local file, openError = io.open(destination, "w")
    if not file then
        error("Could not write " .. destination .. ": " .. tostring(openError))
    end
    local written, writeError = file:write(text)
    local closed, closeError = file:close()
    if not written or not closed then
        -- A partial file this call created would make every retry fail with
        -- "already exists"; one it replaced was given up by overwrite: true.
        if not existedBefore then
            LrFileUtils.delete(destination)
        end
        error("Could not write " .. destination .. " (the file may be incomplete): "
            .. tostring(writeError or closeError))
    end

    Log.info(string.format("Exported metadata for %d photos to: %s", #records, destination))

    return {
        success = true,
        exported = #records,
        destination = destination,
        missing = missingIds,
    }
end

return ExportHandler
