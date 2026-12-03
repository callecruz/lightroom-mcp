local helper = require 'spec_helper'

local function setup(opts)
    opts = opts or {}
    local exportSessionCalls = {}
    local catalog = helper.fakeCatalog({ photos = opts.photos or {} })
    -- path -> false | "file" | "directory", as LrFileUtils.exists answers; unlisted paths are directories
    local paths = opts.paths or {}
    local createdDirs = {}
    helper.installImport({
        LrApplication = { activeCatalog = function() return catalog end },
        LrLogger = helper.defaultLrLogger(),
        LrFileUtils = {
            exists = function(path)
                if paths[path] == nil then return "directory" end
                return paths[path]
            end,
            createAllDirectories = function(path)
                table.insert(createdDirs, path)
                if not opts.createFails then paths[path] = "directory" end
            end,
        },
        LrPathUtils = {
            child = function(dir, name) return dir .. "/" .. name end,
            getStandardFilePath = function() return "/home/u" end,
        },
        LrExportSession = function(args)
            table.insert(exportSessionCalls, args)
            return {
                doExportOnCurrentTask = function() end,
                renditions = function() return helper.fakeRenditions(args) end,
            }
        end,
    })
    if opts.clock then
        helper.installImport({
            LrApplication = { activeCatalog = function() return catalog end },
            LrLogger = helper.defaultLrLogger(),
            LrDate = { currentTime = opts.clock },
            LrFileUtils = { exists = function() return "directory" end },
            LrPathUtils = {},
            LrExportSession = function(args)
                table.insert(exportSessionCalls, args)
                return {
                    doExportOnCurrentTask = function() end,
                    renditions = function() return helper.fakeRenditions(args) end,
                }
            end,
        })
    end
    package.loaded.ExportPresets = nil
    package.loaded.HandlerExport = nil
    return catalog, require 'HandlerExport', exportSessionCalls, createdDirs
end

describe("HandlerExport.exportPhotos", function()
    it("converts quality to Lightroom's 0 to 1 scale", function()
        local p = helper.fakePhoto({ id = "1", path = "/a.jpg" })
        local _, Handler, calls = setup({ photos = { p } })
        Handler.exportPhotos({ photo_ids = { "1" }, destination = "/out", quality = 50 })
        Handler.exportPhotos({ photo_ids = { "1" }, destination = "/out" })
        assert.are.equal(0.5, calls[1].exportSettings.LR_jpeg_quality)
        assert.are.equal(0.9, calls[2].exportSettings.LR_jpeg_quality)
    end)

    it("refuses a second export while one runs, and frees the lock afterwards", function()
        local p = helper.fakePhoto({ id = "1", path = "/a.jpg" })
        local _, Handler = setup({ photos = { p } })
        local secondError
        local context = {
            isCanceled = function()
                local ok, message = pcall(Handler.exportPhotos, { photo_ids = { "1" }, destination = "/out" })
                secondError = not ok and message or nil
                return false
            end,
            report = function() end,
        }
        Handler.exportPhotos({ photo_ids = { "1" }, destination = "/out" }, context)
        assert.is_truthy(secondError:find("export_photos is already running; wait for it to finish, then call again", 1, true))

        assert.has_error(function() Handler.exportPhotos({ photo_ids = { "1" } }) end, "destination is required")
        assert.are.equal(1, Handler.exportPhotos({ photo_ids = { "1" }, destination = "/out" }).exported)
    end)

    it("stops waiting for an export stuck on one photo", function()
        local now = 1000
        local p = helper.fakePhoto({ id = "1", path = "/a.jpg" })
        local _, Handler = setup({ photos = { p }, clock = function() return now end })
        local outcomes = {}
        local function retryAfter(seconds)
            now = now + seconds
            local ok = pcall(Handler.exportPhotos, { photo_ids = { "1" }, destination = "/out" })
            table.insert(outcomes, ok)
        end
        local called = false
        Handler.exportPhotos({ photo_ids = { "1" }, destination = "/out" }, {
            isCanceled = function()
                if called then return false end
                called = true
                retryAfter(299)
                retryAfter(1)
                return false
            end,
            report = function() end,
        })
        assert.are.same({ false, true }, outcomes)
    end)

    it("counts each photo of a group and reports one Lightroom did not render", function()
        local photos = { helper.fakePhoto({ id = "1", path = "/1.jpg" }), helper.fakePhoto({ id = "2", path = "/2.jpg" }),
            helper.fakePhoto({ id = "3", path = "/3.jpg" }) }
        local _, Handler, calls = setup({ photos = photos })
        local r = Handler.exportPhotos({ photo_ids = { "1", "2", "3" }, destination = "/out", photos_per_session = 3 })
        assert.are.equal(1, #calls)
        assert.are.equal(3, r.exported)

        local original = helper.fakeRenditions
        helper.fakeRenditions = function(session)
            local onlyFirst = { photosToExport = { session.photosToExport[1] }, exportSettings = session.exportSettings }
            return original(onlyFirst)
        end
        local ok, result = pcall(Handler.exportPhotos, { photo_ids = { "1", "2" }, destination = "/out", photos_per_session = 2 })
        helper.fakeRenditions = original
        assert.is_true(ok, tostring(result))
        assert.are.equal(1, result.exported)
        assert.are.same({ { id = "2", reason = "Lightroom rendered no file" } }, result.failed)
    end)

    it("lists ids that match no photo", function()
        local p = helper.fakePhoto({ id = "1", path = "/a.jpg" })
        local _, Handler = setup({ photos = { p } })
        local r = Handler.exportPhotos({ photo_ids = { "1", "999" }, destination = "/out" })
        assert.are.equal(1, r.exported)
        assert.are.same({ "999" }, r.missing)
    end)

    describe("rendition results", function()
        local function exportWith(renditions, args)
            local p = helper.fakePhoto({ id = "1", path = "/a.jpg" })
            local catalog = helper.fakeCatalog({ photos = { p } })
            helper.installImport({
                LrApplication = { activeCatalog = function() return catalog end },
                LrLogger = helper.defaultLrLogger(),
                LrFileUtils = { exists = function(path) return path == "/out" and "directory" or false end },
                LrPathUtils = { child = function(dir, name) return dir .. "/" .. name end },
                LrExportSession = function()
                    return {
                        doExportOnCurrentTask = function() end,
                        renditions = function()
                            local index = 0
                            return function()
                                index = index + 1
                                if renditions[index] then return index, renditions[index] end
                            end
                        end,
                    }
                end,
            })
            package.loaded.HandlerExport = nil
            local request = { photo_ids = { "1" }, destination = "/out" }
            for key, value in pairs(args or {}) do request[key] = value end
            return require('HandlerExport').exportPhotos(request)
        end

        it("counts a skipped existing file as skipped, not exported", function()
            local r = exportWith({}, { on_existing = "skip" })
            assert.is_true(r.success)
            assert.are.equal(0, r.exported)
            assert.are.equal(1, r.skipped)
        end)

        it("reports a render Lightroom refused", function()
            local r = exportWith({ { waitForRender = function() return false, "could not be written" end } })
            assert.is_false(r.success)
            assert.are.equal(0, r.exported)
            assert.are.same({ { id = "1", reason = "could not be written" } }, r.failed)
        end)

        it("reports a render that left no file", function()
            local r = exportWith({ { waitForRender = function() return true, "/out/a.jpg" end } })
            assert.is_false(r.success)
            assert.are.equal("Lightroom wrote no file", r.failed[1].reason)
        end)

        it("reports no rendition when not skipping", function()
            local r = exportWith({})
            assert.is_false(r.success)
            assert.are.equal(0, r.skipped)
        end)
    end)

    it("reports rising progress with the photo currently being exported", function()
        local photos = {
            helper.fakePhoto({ id = "1", path = "/a.jpg", fileName = "a.jpg" }),
            helper.fakePhoto({ id = "2", path = "/b.jpg", fileName = "b.jpg" }),
        }
        local _, Handler, calls = setup({ photos = photos })
        local progress = {}
        local context = {
            isCanceled = function() return false end,
            report = function(_, completed, total, message)
                progress[#progress + 1] = { completed, total, message, exported = #calls }
            end,
        }

        Handler.exportPhotos({ photo_ids = { "1", "2" }, destination = "/out" }, context)

        assert.are.same({
            { 0, 2, "a.jpg", exported = 0 },
            { 1, 2, "b.jpg", exported = 1 },
            { 2, 2, "b.jpg", exported = 2 },
        }, progress)
    end)

    it("cancel keeps finished exports and leaves later photos untouched", function()
        local photos = {
            helper.fakePhoto({ id = "1", path = "/a.jpg" }),
            helper.fakePhoto({ id = "2", path = "/b.jpg" }),
            helper.fakePhoto({ id = "3", path = "/c.jpg" }),
            helper.fakePhoto({ id = "4", path = "/d.jpg" }),
            helper.fakePhoto({ id = "5", path = "/e.jpg" }),
        }
        local _, Handler, calls = setup({ photos = photos })
        local context = { isCanceled = function() return #calls >= 2 end, report = function() end }

        local r = Handler.exportPhotos({ photo_ids = { "1", "2", "3", "4", "5" }, destination = "/out" }, context)

        assert.are.equal(2, r.exported)
        assert.is_nil(r.message)
        assert.is_false(r.complete)
        assert.are.same({ "3", "4", "5" }, r.remaining_ids)
        assert.are.equal(2, #calls)
    end)

    it("exports found photos with default JPEG settings", function()
        local p = helper.fakePhoto({ id = "1", path = "/a.jpg" })
        local _, Handler, calls = setup({ photos = { p } })

        local r = Handler.exportPhotos({ photo_ids = { "1" }, destination = "/out" })

        assert.is_true(r.success)
        assert.are.equal(1, r.exported)
        assert.are.equal("/out", r.destination)
        assert.are.equal("JPEG", calls[1].exportSettings.LR_format)
        -- Lightroom's jpeg_quality is 0-1; the tool's quality is 0-100.
        assert.are.equal(0.9, calls[1].exportSettings.LR_jpeg_quality)
    end)

    it("creates a missing destination folder before exporting", function()
        local p = helper.fakePhoto({ id = "1", path = "/a.jpg" })
        local _, Handler, calls, createdDirs = setup({ photos = { p }, paths = { ["/out/new"] = false } })

        local r = Handler.exportPhotos({ photo_ids = { "1" }, destination = "/out/new" })

        assert.is_true(r.success)
        assert.are.same({ "/out/new" }, createdDirs)
        assert.are.equal("/out/new", calls[1].exportSettings.LR_export_destinationPathPrefix)
    end)

    it("leaves an existing destination folder alone", function()
        local p = helper.fakePhoto({ id = "1", path = "/a.jpg" })
        local _, Handler, _, createdDirs = setup({ photos = { p } })

        Handler.exportPhotos({ photo_ids = { "1" }, destination = "/out" })

        assert.are.same({}, createdDirs)
    end)

    it("rejects a destination that is a file, without exporting", function()
        local p = helper.fakePhoto({ id = "1", path = "/a.jpg" })
        local _, Handler, calls = setup({ photos = { p }, paths = { ["/out.jpg"] = "file" } })

        assert.has_error(function()
            Handler.exportPhotos({ photo_ids = { "1" }, destination = "/out.jpg" })
        end, "destination is not a directory: /out.jpg")
        assert.are.equal(0, #calls)
    end)

    it("says the folder could not be created when creating it fails", function()
        local p = helper.fakePhoto({ id = "1", path = "/a.jpg" })
        local _, Handler, calls = setup({ photos = { p }, paths = { ["/ro/sub"] = false }, createFails = true })

        assert.has_error(function()
            Handler.exportPhotos({ photo_ids = { "1" }, destination = "/ro/sub" })
        end, "could not create destination folder: /ro/sub")
        assert.are.equal(0, #calls)
    end)

    it("creates no folder when another argument is rejected", function()
        local p = helper.fakePhoto({ id = "1", path = "/a.jpg" })
        for _, bad in ipairs({
            { format = "gif", err = "format must be one of: jpeg, png, tiff, original" },
            { on_existing = "bogus", err = "on_existing must be one of: rename, overwrite, skip" },
            { quality = "high", err = "quality must be a number between 0 and 100" },
            { quality = 101, err = "quality must be a number between 0 and 100" },
            { quality = -1, err = "quality must be a number between 0 and 100" },
        }) do
            local _, Handler, calls, createdDirs = setup({ photos = { p }, paths = { ["/out/new"] = false } })

            assert.has_error(function()
                Handler.exportPhotos({
                    photo_ids = { "1" }, destination = "/out/new", format = bad.format,
                    on_existing = bad.on_existing, quality = bad.quality,
                })
            end, bad.err)
            assert.are.same({}, createdDirs)
            assert.are.equal(0, #calls)
        end
    end)

    it("rejects an empty, relative or control-character destination before creating anything", function()
        local p = helper.fakePhoto({ id = "1", path = "/a.jpg" })
        for destination, err in pairs({
            [""] = "destination is required",
            ["  "] = "destination is required",
            ["relative/x"] = "destination must be an absolute path",
            ["~x"] = "destination must be an absolute path",
            ["/out/a\nb"] = "destination must not contain control characters",
        }) do
            local _, Handler, calls, createdDirs = setup({ photos = { p }, paths = { [destination] = false } })

            assert.has_error(function()
                Handler.exportPhotos({ photo_ids = { "1" }, destination = destination })
            end, err)
            assert.are.same({}, createdDirs)
            assert.are.equal(0, #calls)
        end
    end)

    it("expands a leading ~/ to the home folder", function()
        local p = helper.fakePhoto({ id = "1", path = "/a.jpg" })
        local _, Handler, calls, createdDirs = setup({ photos = { p }, paths = { ["/home/u/out"] = false } })

        local r = Handler.exportPhotos({ photo_ids = { "1" }, destination = "~/out" })

        assert.are.same({ "/home/u/out" }, createdDirs)
        assert.are.equal("/home/u/out", calls[1].exportSettings.LR_export_destinationPathPrefix)
        assert.are.equal("/home/u/out", r.destination)
    end)

    it("accepts only Windows absolute paths on Windows", function()
        local p = helper.fakePhoto({ id = "1", path = "/a.jpg" })
        local _, Handler = setup({ photos = { p } })
        _G.WIN_ENV = true
        local results = {}
        for _, path in ipairs({ "C:\\out", "C:/out", "\\\\srv\\s", "C:out", "/out" }) do
            results[path] = pcall(Handler.exportPhotos, { photo_ids = { "1" }, destination = path })
        end
        _G.WIN_ENV = nil

        assert.are.same({
            ["C:\\out"] = true,
            ["C:/out"] = true,
            ["\\\\srv\\s"] = true,
            ["C:out"] = false,
            ["/out"] = false,
        }, results)
    end)

    it("never lets Lightroom prompt about existing files", function()
        local p = helper.fakePhoto({ id = "1", path = "/a.jpg" })
        local _, Handler, calls = setup({ photos = { p } })

        Handler.exportPhotos({ photo_ids = { "1" }, destination = "/out" })
        assert.are.equal("rename", calls[1].exportSettings.LR_collisionHandling)

        Handler.exportPhotos({ photo_ids = { "1" }, destination = "/out", on_existing = "overwrite" })
        assert.are.equal("overwrite", calls[2].exportSettings.LR_collisionHandling)

        Handler.exportPhotos({ photo_ids = { "1" }, destination = "/out", on_existing = "skip" })
        assert.are.equal("skip", calls[3].exportSettings.LR_collisionHandling)
    end)

    it("rejects an unknown on_existing mode, including Lightroom's own ask", function()
        local p = helper.fakePhoto({ id = "1", path = "/a.jpg" })
        local _, Handler = setup({ photos = { p } })

        assert.has_error(function()
            Handler.exportPhotos({ photo_ids = { "1" }, destination = "/out", on_existing = "ask" })
        end, "on_existing must be one of: rename, overwrite, skip")
    end)

    it("rejects an unsupported format instead of silently exporting another", function()
        local p = helper.fakePhoto({ id = "1", path = "/a.jpg" })
        local _, Handler = setup({ photos = { p } })

        assert.has_error(function()
            Handler.exportPhotos({ photo_ids = { "1" }, destination = "/out", format = "bmp" })
        end, "format must be one of: jpeg, png, tiff, original")
        assert.has_error(function()
            Handler.exportPhotos({ photo_ids = { "1" }, destination = "/out", format = 7 })
        end, "format must be one of: jpeg, png, tiff, original")
    end)

    it("applies width/height constraint", function()
        local p = helper.fakePhoto({ id = "1", path = "/a.jpg" })
        local _, Handler, calls = setup({ photos = { p } })

        Handler.exportPhotos({ photo_ids = { "1" }, destination = "/out", width = 2000 })

        local s = calls[1].exportSettings
        assert.is_true(s.LR_size_doConstrain)
        assert.are.equal("wh", s.LR_size_resizeType)
        assert.are.equal("pixels", s.LR_size_units)
        assert.are.equal(2000, s.LR_size_maxWidth)
        assert.are.equal(65000, s.LR_size_maxHeight)
        assert.is_true(s.LR_size_doNotEnlarge)
    end)

    it("maps format strings", function()
        local p = helper.fakePhoto({ id = "1", path = "/a.jpg" })
        local _, Handler, calls = setup({ photos = { p } })

        Handler.exportPhotos({ photo_ids = { "1" }, destination = "/out", format = "tiff" })
        assert.are.equal("TIFF", calls[1].exportSettings.LR_format)
    end)

    it("requires photo_ids and destination", function()
        local _, Handler = setup({})
        assert.has_error(function() Handler.exportPhotos({ destination = "/x" }) end)
        assert.has_error(function() Handler.exportPhotos({ photo_ids = { "1" } }) end)
    end)

    it("errors when no photos match", function()
        local _, Handler = setup({ photos = {} })
        assert.has_error(function()
            Handler.exportPhotos({ photo_ids = { "missing" }, destination = "/out" })
        end)
    end)

    it("resolves photos OUTSIDE the read-access gate", function()
        local p = helper.fakePhoto({ id = "1", path = "/a.jpg" })
        local catalog, Handler = setup({ photos = { p } })

        local r = Handler.exportPhotos({ photo_ids = { "/a.jpg" }, destination = "/out" })

        assert.are.equal(1, r.exported)
        assert.is_false(catalog.getQueriedInsideReadAccess())
    end)

    it("runs the export after releasing catalog read access", function()
        -- Holding read access for the whole export wedged the bridge on
        -- macOS (issue #128). The lock must be released before
        -- doExportOnCurrentTask runs.
        local p = helper.fakePhoto({ id = "1", path = "/a.jpg" })
        local insideReadAccess = false
        local exportRanInsideReadAccess = nil
        local catalog = helper.fakeCatalog({ photos = { p } })
        local realWithRead = catalog.withReadAccessDo
        catalog.withReadAccessDo = function(self, fn)
            insideReadAccess = true
            realWithRead(self, fn)
            insideReadAccess = false
        end
        helper.installImport({
            LrApplication = { activeCatalog = function() return catalog end },
            LrLogger = helper.defaultLrLogger(),
            LrFileUtils = { exists = function() return "directory" end },
            LrPathUtils = {},
            LrExportSession = function()
                return {
                    doExportOnCurrentTask = function()
                        exportRanInsideReadAccess = insideReadAccess
                    end,
                    renditions = function() return helper.fakeRenditions({ photosToExport = { "x" }, exportSettings = {} }) end,
                }
            end,
        })
        package.loaded.ExportPresets = nil
        package.loaded.HandlerExport = nil
        local Handler = require 'HandlerExport'

        local r = Handler.exportPhotos({ photo_ids = { "1" }, destination = "/out" })

        assert.is_true(r.success)
        assert.are.equal(1, r.exported)
        assert.is_false(exportRanInsideReadAccess)
    end)
end)

describe("HandlerExport background export", function()
    -- Installs fakes for a background run. Posted tasks wait in `posted` until
    -- the test runs them, as Lightroom starts them after the call returns.
    -- Renditions honour stopIfCanceled with the passed progress scope.
    local function backgroundSetup(opts)
        opts = opts or {}
        local catalog = helper.fakeCatalog({ photos = opts.photos or {} })
        local sessions = {}
        local posted = {}
        local scopes = {}
        helper.installImport({
            LrApplication = { activeCatalog = function() return catalog end },
            LrLogger = helper.defaultLrLogger(),
            LrFileUtils = {
                exists = function(path) return (opts.paths or {})[path] or "directory" end,
                createAllDirectories = function() end,
            },
            LrPathUtils = {},
            LrFunctionContext = {
                postAsyncTaskWithContext = function(_, fn)
                    if opts.inline then
                        fn({})
                    else
                        posted[#posted + 1] = fn
                    end
                end,
            },
            LrProgressScope = function(params)
                local scope = helper.fakeProgressScope(params)
                scopes[#scopes + 1] = scope
                return scope
            end,
            LrExportSession = function(args)
                local session = { args = args, renditionParams = {}, exported = {} }
                sessions[#sessions + 1] = session
                function session.doExportOnCurrentTask() session.ranOnCurrentTask = true end
                function session.renditions(_, params)
                    session.renditionParams[#session.renditionParams + 1] = params or false
                    local index = 0
                    local photos = args.photosToExport
                    return function()
                        local scope = params and params.progressScope
                        if params and params.stopIfCanceled and scope and scope:isCanceled() then return nil end
                        index = index + 1
                        local photo = photos[index]
                        if not photo then return nil end
                        if opts.unrendered and opts.unrendered[tostring(photo.localIdentifier)] then
                            index = index + 1
                            photo = photos[index]
                            if not photo then return nil end
                        end
                        local path = "/out/" .. tostring(photo.localIdentifier) .. ".jpg"
                        return index, {
                            photo = photo,
                            waitForRender = function()
                                if opts.onRender then opts.onRender(photo, scopes[#scopes]) end
                                session.exported[#session.exported + 1] = tostring(photo.localIdentifier)
                                return true, path
                            end,
                        }
                    end
                end
                return session
            end,
        })
        package.loaded.ExportPresets = nil
        package.loaded.HandlerExport = nil
        return require 'HandlerExport', sessions, posted, scopes
    end

    local function photosNamed(...)
        local photos = {}
        for _, id in ipairs({ ... }) do
            photos[#photos + 1] = helper.fakePhoto({ id = id, path = "/" .. id .. ".jpg", fileName = id .. ".jpg" })
        end
        return photos
    end

    it("exports every photo in one session driven by its renditions", function()
        local Handler, sessions = backgroundSetup({ photos = photosNamed("1", "2", "3"), inline = true })
        local r = Handler.exportPhotos({ photo_ids = { "1", "2", "3" }, destination = "/out", background = true })
        assert.are.equal(1, #sessions)
        assert.are.equal(3, #sessions[1].args.photosToExport)
        assert.is_nil(sessions[1].ranOnCurrentTask)
        assert.is_true(sessions[1].renditionParams[1].stopIfCanceled)
        assert.is_truthy(sessions[1].renditionParams[1].progressScope)
        assert.is_true(r.started)
        assert.are.equal("done", r.state)
        assert.are.equal(3, r.total)
        assert.are.equal(3, r.exported)
        assert.is_true(r.success)
        assert.are.equal(1, r.sessions)
    end)

    it("returns at once with a running job that get_export_status follows", function()
        local Handler, sessions, posted = backgroundSetup({ photos = photosNamed("1", "2") })
        local r = Handler.exportPhotos({ photo_ids = { "1", "2", "999" }, destination = "/out", background = true })
        assert.are.equal("running", r.state)
        assert.is_true(r.running)
        assert.are.equal(0, r.exported)
        assert.are.same({ "999" }, r.missing)
        assert.is_truthy(r.job_id:match("^export%-"))
        assert.are.equal(0, #sessions)

        local status = Handler.getExportStatus({ job_id = r.job_id })
        assert.are.equal("running", status.state)
        assert.are.same(status, Handler.getExportStatus({}))

        local ok, message = pcall(Handler.exportPhotos, { photo_ids = { "1" }, destination = "/out" })
        assert.is_false(ok)
        assert.is_truthy(message:find(r.job_id, 1, true))
        assert.is_truthy(message:find("get_export_status", 1, true))

        posted[1]({})
        status = Handler.getExportStatus({ job_id = r.job_id })
        assert.are.equal("done", status.state)
        assert.is_false(status.running)
        assert.are.equal(2, status.exported)
        assert.are.equal("2.jpg", status.last_file)
        assert.is_nil(status.seconds_since_progress)

        -- The lock is free again.
        assert.are.equal(1, Handler.exportPhotos({ photo_ids = { "1" }, destination = "/out" }).exported)
    end)

    it("cancel_export stops the session and lists the photos it did not render", function()
        local Handler, _, posted, scopes = backgroundSetup({
            photos = photosNamed("1", "2", "3", "4"),
            onRender = function(photo, _)
                if tostring(photo.localIdentifier) == "2" then
                    local status = require('HandlerExport').cancelExport({})
                    assert.is_true(status.cancel_requested)
                end
            end,
        })
        local r = Handler.exportPhotos({ photo_ids = { "1", "2", "3", "4" }, destination = "/out", background = true })
        posted[1]({})
        assert.is_true(scopes[1].cancelled)
        assert.is_true(scopes[1].done_)
        local status = Handler.getExportStatus({ job_id = r.job_id })
        assert.are.equal("cancelled", status.state)
        assert.are.equal(2, status.exported)
        assert.are.same({ "3", "4" }, status.remaining_ids)
        assert.is_nil(status.failed)
    end)

    it("cancelling before the task starts exports nothing", function()
        local Handler, sessions, posted = backgroundSetup({ photos = photosNamed("1", "2") })
        local r = Handler.exportPhotos({ photo_ids = { "1", "2" }, destination = "/out", background = true })
        Handler.cancelExport({ job_id = r.job_id })
        posted[1]({})
        local status = Handler.getExportStatus({ job_id = r.job_id })
        assert.are.equal("cancelled", status.state)
        assert.are.equal(0, status.exported)
        assert.are.same({ "1", "2" }, status.remaining_ids)
        assert.are.equal(0, #sessions)
    end)

    it("counts a photo Lightroom skipped as an existing file", function()
        local Handler = backgroundSetup({ photos = photosNamed("1", "2", "3"), inline = true, unrendered = { ["2"] = true } })
        local r = Handler.exportPhotos({ photo_ids = { "1", "2", "3" }, destination = "/out", background = true,
            on_existing = "skip" })
        assert.are.equal("done", r.state)
        assert.are.equal(2, r.exported)
        assert.are.equal(1, r.skipped)
    end)

    it("reports a photo Lightroom did not render when not skipping", function()
        local Handler = backgroundSetup({ photos = photosNamed("1", "2"), inline = true, unrendered = { ["2"] = true } })
        local r = Handler.exportPhotos({ photo_ids = { "1", "2" }, destination = "/out", background = true })
        assert.are.equal("done", r.state)
        assert.is_false(r.success)
        assert.are.same({ { id = "2", reason = "Lightroom rendered no file" } }, r.failed)
    end)

    it("refuses photos_per_session and a non-boolean background before exporting", function()
        local Handler, sessions = backgroundSetup({ photos = photosNamed("1"), inline = true })
        assert.has_error(function()
            Handler.exportPhotos({ photo_ids = { "1" }, destination = "/out", background = true, photos_per_session = 5 })
        end, "photos_per_session does not apply with background: Lightroom exports all photos in one session")
        assert.has_error(function()
            Handler.exportPhotos({ photo_ids = { "1" }, destination = "/out", background = "yes" })
        end, "background must be true or false")
        assert.are.equal(0, #sessions)
        -- A refused call leaves no lock behind.
        assert.are.equal("done", Handler.exportPhotos({ photo_ids = { "1" }, destination = "/out", background = true }).state)
    end)

    it("falls back to one session per photo for a percentage size", function()
        local photos = photosNamed("1", "2")
        for _, photo in ipairs(photos) do
            local original = photo.getRawMetadata
            photo.getRawMetadata = function(self, key)
                if key == "croppedDimensions" then return { width = 4000, height = 3000 } end
                return original(self, key)
            end
        end
        local Handler, sessions = backgroundSetup({ photos = photos, inline = true })
        local r = Handler.exportPhotos({ photo_ids = { "1", "2" }, destination = "/out", background = true,
            settings = { size_doConstrain = true, size_resizeType = "percentage", size_percentage = 50 } })
        assert.are.equal(2, #sessions)
        assert.are.equal(2, r.sessions)
        assert.are.equal(2, r.exported)
        assert.are.equal(2000, sessions[1].args.exportSettings.LR_size_maxWidth)
    end)

    it("reports no job before any background export and refuses an unknown job id", function()
        local Handler = backgroundSetup({})
        assert.are.same({ running = false, message = "No background export has run since the plug-in started" },
            Handler.getExportStatus({}))
        assert.has_error(function() Handler.getExportStatus({ job_id = "export-1-1" }) end,
            "No export job 'export-1-1' (jobs are forgotten when the plug-in reloads)")
        assert.has_error(function() Handler.cancelExport({}) end, "No background export to cancel")
    end)
end)

describe("HandlerExport.exportPhotoMetadata", function()
    local JSON = require 'JSON'
    local createdDirs

    local function setupMetadata(opts)
        opts = opts or {}
        createdDirs = {}
        local catalog = helper.fakeCatalog({ photos = opts.photos or {}, targetPhotos = opts.targetPhotos })
        helper.installImport({
            LrApplication = { activeCatalog = function() return catalog end },
            LrLogger = helper.defaultLrLogger(),
            LrFileUtils = {
                exists = function(path)
                    if opts.existingDir == path then return "directory" end
                    if opts.missingDir == path then return false end
                    local f = io.open(path, "r")
                    if f then f:close() return "file" end
                    return false
                end,
                createAllDirectories = function(path) table.insert(createdDirs, path) end,
                delete = function(path) os.remove(path) end,
            },
            LrPathUtils = {
                parent = function(path) return (path:match("^(.*)[/\\][^/\\]*$")) end,
                child = function(dir, name) return dir .. "/" .. name end,
                getStandardFilePath = function() return opts.home or "/home/u" end,
            },
            LrExportSession = function() return { doExportOnCurrentTask = function() end } end,
        })
        package.loaded.ExportPresets = nil
        package.loaded.HandlerExport = nil
        return catalog, require 'HandlerExport'
    end

    local function tempJson()
        local base = os.tmpname()
        os.remove(base)
        return base .. ".json"
    end

    local function readJson(path)
        local file = assert(io.open(path, "r"))
        local text = file:read("*a")
        file:close()
        os.remove(path)
        return JSON:decode(text)
    end

    local function photoOne()
        local places = helper.fakeKeyword("Places")
        local paris = helper.fakeKeyword("Paris", { parent = places })
        return helper.fakePhoto({
            id = 11,
            uuid = "UUID-11",
            path = "/p/a.dng",
            fileName = "a.dng",
            fileFormat = "DNG",
            isVirtualCopy = false,
            dateTimeOriginalISO8601 = "2016-03-13T15:03:39",
            dimensions = { width = 3648, height = 5472 },
            croppedDimensions = { width = 3000, height = 4500 },
            rating = 4,
            title = "A title",
            caption = "",
            gps = { latitude = 51.5, longitude = -0.12 },
            gpsAltitude = 14,
            city = "London",
            keywords = { paris, helper.fakeKeyword("summer") },
        })
    end

    it("writes the given photos' metadata, with keyword paths, to the file", function()
        local p1 = photoOne()
        local p2 = helper.fakePhoto({ id = 12, path = "/p/b.jpg", fileName = "b.jpg", keywords = {} })
        local _, Handler = setupMetadata({ photos = { p1, p2 } })
        local out = tempJson()

        local r = Handler.exportPhotoMetadata({ photo_ids = { 11, 12 }, destination = out })
        assert.is_nil(r.message)

        assert.is_true(r.success)
        assert.are.equal(2, r.exported)
        assert.are.same({}, r.missing)

        local data = readJson(out)
        assert.are.equal(1, data.version)
        assert.are.equal(2, data.count)
        local a = data.photos[1]
        assert.are.equal(11, a.id)
        assert.are.equal("UUID-11", a.uuid)
        assert.are.equal("/p/a.dng", a.path)
        assert.are.equal("a.dng", a.filename)
        assert.are.equal("2016-03-13T15:03:39", a.captureTime)
        assert.are.same({ width = 3648, height = 5472 }, a.dimensions)
        assert.are.same({ width = 3000, height = 4500 }, a.croppedDimensions)
        assert.are.equal(4, a.rating)
        assert.are.equal("A title", a.title)
        assert.are.same({ latitude = 51.5, longitude = -0.12, altitude = 14 }, a.gps)
        assert.are.equal("London", a.location.city)
        assert.are.same({ "Paris", "summer" }, a.keywords)
        assert.are.same({ "Places|Paris", "summer" }, a.keywordPaths)
        assert.is_nil(a.developSettings)

        local b = data.photos[2]
        assert.are.equal(12, b.id)
        assert.is_nil(b.gps)
        assert.is_nil(b.location)
        assert.are.same({}, b.keywordPaths)
    end)

    it("exports the current selection when photo_ids is omitted", function()
        local p1 = photoOne()
        local p2 = helper.fakePhoto({ id = 12, path = "/p/b.jpg", fileName = "b.jpg", keywords = {} })
        local catalog, Handler = setupMetadata({ photos = { p1, p2 }, targetPhotos = { p2 } })
        local out = tempJson()

        local r = Handler.exportPhotoMetadata({ destination = out })

        assert.are.equal(1, r.exported)
        assert.are.equal(12, readJson(out).photos[1].id)
        assert.is_false(catalog.getQueriedInsideReadAccess())
    end)

    it("reports unknown ids and still writes the photos it found", function()
        local _, Handler = setupMetadata({ photos = { photoOne() } })
        local out = tempJson()

        local r = Handler.exportPhotoMetadata({ photo_ids = { 11, "nope" }, destination = out })

        assert.are.equal(1, r.exported)
        assert.are.same({ "nope" }, r.missing)
        assert.are.equal(1, readJson(out).count)
    end)

    it("creates the destination folder when it does not exist", function()
        local out = tempJson()
        local dir = out:match("^(.*)[/\\][^/\\]*$")
        local _, Handler = setupMetadata({ photos = { photoOne() }, missingDir = dir })

        Handler.exportPhotoMetadata({ photo_ids = { 11 }, destination = out })
        os.remove(out)

        assert.are.same({ dir }, createdDirs)
    end)

    it("validates destination and photo_ids, and refuses an empty export", function()
        local _, Handler = setupMetadata({ photos = { photoOne() }, targetPhotos = {} })
        local out = tempJson()

        assert.has_error(function() Handler.exportPhotoMetadata({}) end, "destination is required")
        assert.has_error(function() Handler.exportPhotoMetadata({ destination = "/tmp/out.txt" }) end,
            "destination must be a .json file path")
        assert.has_error(function()
            Handler.exportPhotoMetadata({ destination = out, photo_ids = {} })
        end, "photo_ids must be a non-empty array when given")
        assert.has_error(function() Handler.exportPhotoMetadata({ destination = out }) end,
            "No photos found to export metadata for")
        assert.has_error(function()
            Handler.exportPhotoMetadata({ destination = out, photo_ids = { "nope" } })
        end, "No photos found to export metadata for (not found: nope)")
        assert.has_error(function()
            Handler.exportPhotoMetadata({ destination = "out.json", photo_ids = { 11 } })
        end, "destination must be an absolute path")
        assert.has_error(function()
            Handler.exportPhotoMetadata({ destination = "/tmp/.zshrc\0.json", photo_ids = { 11 } })
        end, "destination must not contain control characters")
        assert.has_error(function()
            Handler.exportPhotoMetadata({ destination = "/tmp/a\nb.json", photo_ids = { 11 } })
        end, "destination must not contain control characters")
        assert.has_error(function()
            Handler.exportPhotoMetadata({ destination = out, photo_ids = { 11 }, overwrite = "yes" })
        end, "overwrite must be a boolean")
    end)

    it("refuses to replace an existing file unless overwrite is true", function()
        local _, Handler = setupMetadata({ photos = { photoOne() } })
        local out = tempJson()
        local f = assert(io.open(out, "w"))
        f:write("previous")
        f:close()

        assert.has_error(function()
            Handler.exportPhotoMetadata({ photo_ids = { 11 }, destination = out })
        end, "destination already exists: " .. out .. " (pass overwrite: true to replace it)")
        local kept = assert(io.open(out, "r"))
        assert.are.equal("previous", kept:read("*a"))
        kept:close()

        Handler.exportPhotoMetadata({ photo_ids = { 11 }, destination = out, overwrite = true })

        assert.are.equal(1, readJson(out).count)
    end)

    it("refuses a file that appears at the destination while photos are read", function()
        local catalog, Handler = setupMetadata({ photos = { photoOne() } })
        local out = tempJson()
        local read = catalog.withReadAccessDo
        catalog.withReadAccessDo = function(self, fn)
            read(self, fn)
            local f = assert(io.open(out, "w"))
            f:write("raced")
            f:close()
        end

        assert.has_error(function()
            Handler.exportPhotoMetadata({ photo_ids = { 11 }, destination = out })
        end, "destination already exists: " .. out .. " (pass overwrite: true to replace it)")
        local kept = assert(io.open(out, "r"))
        assert.are.equal("raced", kept:read("*a"))
        kept:close()
        os.remove(out)
    end)

    it("accepts only Windows absolute paths on Windows", function()
        local _, Handler = setupMetadata({ photos = { photoOne() }, targetPhotos = {} })
        _G.WIN_ENV = true
        local results = {}
        for _, path in ipairs({ "C:\\x.json", "C:/x.json", "\\\\srv\\s\\x.json", "C:x.json", "/x.json" }) do
            local ok, err = pcall(Handler.exportPhotoMetadata, { destination = path })
            results[path] = ok or tostring(err):match("absolute path") == nil
        end
        _G.WIN_ENV = nil

        -- Accepted paths get past the path check and fail later on the empty selection.
        assert.are.same({
            ["C:\\x.json"] = true,
            ["C:/x.json"] = true,
            ["\\\\srv\\s\\x.json"] = true,
            ["C:x.json"] = false,
            ["/x.json"] = false,
        }, results)
    end)

    it("removes a partial file it created when the write fails", function()
        local _, Handler = setupMetadata({ photos = { photoOne() } })
        local out = tempJson()
        local realOpen = io.open
        io.open = function(path, mode)
            local f = realOpen(path, mode)
            if path ~= out or not f then return f end
            return setmetatable({
                write = function(_, text) f:write(text:sub(1, 5)) return nil, "No space left on device" end,
                close = function() return f:close() end,
            }, {})
        end

        local ok, err = pcall(Handler.exportPhotoMetadata, { photo_ids = { 11 }, destination = out })
        io.open = realOpen

        assert.is_false(ok)
        assert.truthy(tostring(err):find("No space left on device", 1, true))
        assert.is_nil(realOpen(out, "r"))
    end)

    it("refuses a directory as destination", function()
        local _, Handler = setupMetadata({ photos = { photoOne() }, existingDir = "/data/dir.json" })

        assert.has_error(function()
            Handler.exportPhotoMetadata({ photo_ids = { 11 }, destination = "/data/dir.json", overwrite = true })
        end, "destination is a directory: /data/dir.json")
    end)

    it("expands ~/ to the home folder", function()
        local out = tempJson()
        local home, name = out:match("^(.*)/([^/]*)$")
        local _, Handler = setupMetadata({ photos = { photoOne() }, home = home })

        local r = Handler.exportPhotoMetadata({ photo_ids = { 11 }, destination = "~/" .. name })

        assert.are.equal(out, r.destination)
        assert.are.equal(1, readJson(out).count)
    end)

    it("writes a photo named twice, by id and by path, once", function()
        local _, Handler = setupMetadata({ photos = { photoOne() } })
        local out = tempJson()

        local r = Handler.exportPhotoMetadata({ photo_ids = { 11, 11, "/p/a.dng" }, destination = out })

        assert.are.equal(1, r.exported)
        assert.are.equal(1, readJson(out).count)
    end)

    it("refuses a selection larger than the per-call cap before reading it", function()
        local many = {}
        for i = 1, 1001 do
            many[i] = helper.fakePhoto({ id = i, path = "/p/" .. i .. ".jpg" })
        end
        local catalog, Handler = setupMetadata({ photos = {}, targetPhotos = many })
        local out = tempJson()

        assert.has_error(function()
            Handler.exportPhotoMetadata({ destination = out })
        end, "1001 photos are selected (or in the filmstrip); export at most 1000 at a time "
            .. "by selecting fewer or passing photo_ids")
        assert.are.equal(0, catalog.getReadAccessCount())
    end)
end)
