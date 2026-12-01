local LrFileUtils = import 'LrFileUtils'
local LrPathUtils = import 'LrPathUtils'

local ExportPresets = require 'ExportPresets'

-- Lightroom Classic watermarks (Edit Watermarks... > Save Current Settings as
-- New Preset). The SDK has no API for them either, so they are read from disk
-- like export presets: `<Lightroom>/Watermarks/<name>.lrtemplate` (and
-- `Lightroom Settings/Watermarks` beside the catalog when presets are stored
-- with it), each `s = { id = "<UUID>", title = ..., type =
-- "WatermarkingPreset", value = { items = { ... } } }`.
--
-- An export refers to a watermark by that id (LR_watermarking_id). An id that
-- matches no watermark exports without one and without an error, so
-- export_photos resolves names and checks ids here first.
local Watermarks = {}

Watermarks.PRESET_TYPE = "WatermarkingPreset"

local function stem(path)
    return LrPathUtils.removeExtension(LrPathUtils.leafName(path))
end

local function percent(value)
    if type(value) ~= "number" or value ~= value then return nil end
    return math.floor(value * 100 + 0.5)
end

-- What the watermark shows, from its first text and first image item.
local function describeItems(entry, items)
    if type(items) ~= "table" then return end
    local kinds = {}
    local seen = {}
    for _, item in ipairs(items) do
        if type(item) == "table" then
            local kind = type(item.kind) == "string" and item.kind or "text"
            if not seen[kind] then
                seen[kind] = true
                kinds[#kinds + 1] = kind
            end
            if kind == "text" and entry.text == nil and type(item.text) == "string" then
                entry.text = item.text
            elseif kind == "image" and entry.image_path == nil and type(item.imagePath) == "string" then
                entry.image_path = item.imagePath
            end
            if entry.anchor == nil then
                entry.anchor = type(item.anchor) == "string" and item.anchor or nil
                entry.opacity = percent(item.opacity)
                entry.size_kind = type(item.sizeKind) == "string" and item.sizeKind or nil
            end
        end
    end
    if #kinds > 0 then entry.kind = table.concat(kinds, "+") end
end

local function loadEntry(root, file)
    local entry = {
        name = stem(file),
        scope = root.scope,
        file = file,
        usable = false,
    }
    local source, readError = ExportPresets.readFile(file)
    local preset
    if source then
        preset, readError = ExportPresets.parseTemplate(source)
    end
    if not preset then
        entry.unusable_reason = "could not read watermark: " .. tostring(readError)
        return entry
    end
    if type(preset.title) == "string" and preset.title ~= "" then
        entry.name = preset.title
    end
    entry.internal_name = type(preset.internalName) == "string" and preset.internalName or nil
    entry.id = type(preset.id) == "string" and preset.id ~= "" and preset.id or nil
    if preset.type ~= Watermarks.PRESET_TYPE then
        entry.unusable_reason = "not a watermark"
        return entry
    end
    if not entry.id then
        entry.unusable_reason = "watermark has no id"
        return entry
    end
    if type(preset.value) == "table" then
        describeItems(entry, preset.value.items)
    end
    entry.usable = true
    return entry
end

-- Every .lrtemplate in the Watermarks folders, user before catalog, by name.
function Watermarks.list()
    local entries = {}
    for _, root in ipairs(ExportPresets.templateRoots("Watermarks")) do
        if LrFileUtils.exists(root.path) == "directory" then
            local files = {}
            for file in LrFileUtils.files(root.path) do
                local extension = LrPathUtils.extension(file)
                if type(extension) == "string" and extension:lower() == "lrtemplate" then
                    files[#files + 1] = file
                end
            end
            table.sort(files)
            for _, file in ipairs(files) do
                entries[#entries + 1] = loadEntry(root, file)
            end
        end
    end
    table.sort(entries, function(a, b)
        if a.scope ~= b.scope then return a.scope == "user" end
        if a.name ~= b.name then return a.name < b.name end
        return a.file < b.file
    end)
    return entries
end

local function matches(entry, name, fold)
    local candidates = {
        entry.name, entry.internal_name, stem(entry.file), entry.id,
        entry.file, LrPathUtils.leafName(entry.file),
    }
    for _, candidate in pairs(candidates) do
        if candidate == name or (fold and ExportPresets.folded(candidate) == ExportPresets.folded(name)) then
            return true
        end
    end
    return false
end

local function find(entries, name, fold)
    local found = {}
    for _, entry in ipairs(entries) do
        if matches(entry, name, fold) then found[#found + 1] = entry end
    end
    return found
end

-- Finds one watermark by title, file name, id or file path. An exact match
-- wins over a case-insensitive one. Raises when none or several match.
function Watermarks.resolve(name, argument)
    argument = argument or "watermark"
    if type(name) ~= "string" or name:match("^%s*$") then
        error(argument .. " must be a non-empty string", 0)
    end
    local entries = Watermarks.list()
    local found = find(entries, name, false)
    if #found == 0 then found = find(entries, name, true) end
    if #found == 0 then
        error("Watermark not found: '" .. name .. "' (use list_watermarks)", 0)
    end
    if #found > 1 then
        local files = {}
        for _, entry in ipairs(found) do files[#files + 1] = entry.file end
        error("Watermark '" .. name .. "' is ambiguous; pass its id or file from list_watermarks (found "
            .. table.concat(files, ", ") .. ")", 0)
    end
    local entry = found[1]
    if not entry.usable then
        error("Watermark '" .. entry.name .. "' cannot be used: " .. entry.unusable_reason, 0)
    end
    return entry
end

return Watermarks
