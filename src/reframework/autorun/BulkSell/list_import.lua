-- List discovery, parsing and matching for explicit Keep/Sell imports.
local export = require("BulkSell.export")
local T = require("BulkSell.lang").T
local importer = {}

-- Normalize separators from fs.glob and accept only immediate children of these folders.
function importer.file_kind(path)
    local lower = path:lower()
    local name = lower:match("^bulksell/import/([^/]+)$") or lower:match("^bulksell/([^/]+)$")
    if not name then return nil end
    local format = name:match("%.(%a+)$")
    if format ~= "csv" and format ~= "txt" then return nil end
    local stem = name:sub(1, -#format - 2)
    local keep, sell = stem:find("keep", 1, true), stem:find("sell", 1, true)
    if (not keep) == (not sell) then return nil end
    return keep and "keep" or "sell", format
end

function importer.discover()
    if type(fs) ~= "table" or type(fs.glob) ~= "function" then return nil end
    local ok, matches = pcall(fs.glob, [[^BulkSell[\\/].*$]])
    if not ok or type(matches) ~= "table" then return nil end
    local lists = { keep = {}, sell = {} }
    local seen = {}
    for _, match in ipairs(matches) do
        local path = match:gsub("\\", "/")
        local mode = importer.file_kind(path)
        local key = path:lower()
        if mode and not seen[key] then
            lists[mode][#lists[mode] + 1], seen[key] = path, true
        end
    end
    for _, paths in pairs(lists) do
        table.sort(paths, function(a, b) return a:lower() < b:lower() end)
    end
    return lists
end

local function integer(text, lo, hi)
    if type(text) ~= "string" or not text:match("^%d+$") then return nil end
    local value = tonumber(text)
    if not value or value < lo or value > hi then return nil end
    return value
end

local function csv_row(line)
    local values, pos = {}, 1
    repeat
        local value
        if line:sub(pos, pos) == '"' then
            local pieces = {}
            pos = pos + 1
            while true do
                local quote = line:find('"', pos, true)
                if not quote then return nil end
                pieces[#pieces + 1] = line:sub(pos, quote - 1)
                if line:sub(quote + 1, quote + 1) ~= '"' then
                    pos = quote + 1
                    break
                end
                pieces[#pieces + 1], pos = '"', quote + 2
            end
            value = table.concat(pieces)
            if pos <= #line and line:sub(pos, pos) ~= "," then return nil end
        else
            local sep = line:find(",", pos, true) or (#line + 1)
            value, pos = line:sub(pos, sep - 1), sep
            if value:find('"', 1, true) then return nil end
        end
        values[#values + 1] = value
        if pos > #line then break end
        pos = pos + 1
    until false
    return values
end

local function skill_name(text)
    return text:match("^%s*(.-)%s*$"):lower()
end

local function signature(fields)
    if not fields or #fields ~= 12 then return nil end
    local skills, armor, weapon = {}, {}, {}
    for i = 1, 6, 2 do
        local name = skill_name(fields[i])
        local level = integer(fields[i + 1], 0, 99)
        if not level or (name == "") ~= (level == 0) then return nil end
        if level > 0 then skills[#skills + 1] = #name .. ":" .. name .. ":" .. level end
    end
    if #skills == 0 then return nil end
    for i = 7, 12 do
        local level = integer(fields[i], 0, 3)
        if not level then return nil end
        local slots = i <= 9 and armor or weapon
        slots[#slots + 1] = level
    end
    table.sort(skills)
    table.sort(armor)
    table.sort(weapon)
    return table.concat(skills, "|") .. "/" .. table.concat(armor, ":") .. "/" .. table.concat(weapon, ":")
end

local REQUIRED = { "skill1", "level1", "skill2", "level2", "skill3", "level3", "armor1", "armor2", "armor3", "weapon1" }

-- A TXT is a Wiki DB list. CSV accepts the Bulk Sell CSV header and optional box IDs.
function importer.parse(text, format, yield_frame)
    if type(text) ~= "string" or #text == 0 or #text > 1048576 then return nil, T("import_size") end
    text = text:gsub("^\239\187\191", ""):gsub("\r\n", "\n"):gsub("\r", "\n")
    local rows, header, column_count, used_boxes = {}, nil, nil, {}
    local line_number = 0
    for line in (text .. "\n"):gmatch("(.-)\n") do
        line_number = line_number + 1
        if line:match("%S") then
            local fields = csv_row(line)
            local box, rarity
            if not fields then return nil, T("import_quoting", line_number) end
            if format == "csv" and not header then
                header, column_count = {}, #fields
                for i, name in ipairs(fields) do
                    name = name:lower():match("^%s*(.-)%s*$")
                    if name == "" or header[name] then return nil, T("import_header") end
                    header[name] = i
                end
                for _, name in ipairs(REQUIRED) do
                    if not header[name] then return nil, T("import_column", name) end
                end
            else
                if header then
                    if #fields ~= column_count then return nil, T("import_value", line_number) end
                    if header.rarity and fields[header.rarity] ~= "" then
                        rarity = integer(fields[header.rarity], 5, 8)
                        if not rarity then return nil, T("import_row", line_number) end
                    end
                    if header.box and fields[header.box] ~= "" then
                        box = integer(fields[header.box], 0, 999999)
                        if not box or used_boxes[box] then return nil, T("import_box", line_number) end
                        used_boxes[box] = true
                    end
                    local normalized = {}
                    for i, name in ipairs(REQUIRED) do
                        local value = fields[header[name]]
                        if value == nil then return nil, T("import_value", line_number) end
                        if i <= 6 and i % 2 == 0 and value == "" then value = "0" end
                        normalized[i] = value
                    end
                    normalized[11] = header.weapon2 and fields[header.weapon2] or "0"
                    normalized[12] = header.weapon3 and fields[header.weapon3] or "0"
                    fields = normalized
                end
                local key = signature(fields)
                if not key then return nil, T("import_row", line_number) end
                rows[#rows + 1] = { key = key, box = box, rarity = rarity, line = line_number }
                if #rows > 10000 then return nil, T("import_limit") end
            end
        end
        if yield_frame and line_number % 96 == 0 then yield_frame() end
    end
    if #rows == 0 then return nil, T("import_empty") end
    return rows
end

local function ordered(a, b)
    if (not not a.favorite) ~= (not not b.favorite) then return not not a.favorite end
    if not not a.protected ~= not not b.protected then return not not a.protected end
    return a.key < b.key
end

function importer.match(rows, charms, names, localized, mode, keep_picks, format, yield_frame)
    local function blocked(charm)
        return charm.favorite or charm.protected or keep_picks[charm.key] == "keep"
    end
    local function charm_signature(charm, skill_names)
        if format == "txt" then return signature(csv_row(export.wikidb_line(charm, skill_names))) end
        return signature(export.talisman_fields(charm, skill_names))
    end
    local by_signature, by_box = {}, {}
    local function add(key, charm)
        if not key then return end
        local bucket = by_signature[key] or {}
        bucket[#bucket + 1] = charm
        by_signature[key] = bucket
    end
    for i, charm in ipairs(charms) do
        local primary = charm_signature(charm, names)
        local other = localized and charm_signature(charm, localized)
        by_box[charm.key] = { charm = charm, primary = primary, other = other }
        add(primary, charm)
        if other ~= primary then add(other, charm) end
        if yield_frame and i % 96 == 0 then yield_frame() end
    end
    for _, bucket in pairs(by_signature) do table.sort(bucket, ordered) end

    local result = { mode = mode, total = #rows, keys = {}, missing = {}, protected = 0, already = 0 }
    if mode == "keep" then result.matched, result.starred, result.outside = {}, {}, {} end
    local used, reserved = {}, {}
    for _, row in ipairs(rows) do if row.box then reserved[row.box] = true end end
    for i, row in ipairs(rows) do
        local chosen
        if row.box then
            local record = by_box[row.box]
            if record and (not row.rarity or record.charm.rarity == row.rarity)
                and (record.primary == row.key or record.other == row.key) then
                chosen = record.charm
            end
        else
            for _, charm in ipairs(by_signature[row.key] or {}) do
                if not reserved[charm.key] and not used[charm.key] and (not row.rarity or charm.rarity == row.rarity) then
                    if mode == "keep" or not blocked(charm) then
                        chosen = charm
                        break
                    end
                    chosen = chosen or charm
                end
            end
        end
        if not chosen then
            result.missing[#result.missing + 1] = row.line
        else
            used[chosen.key] = true
            if mode == "keep" then result.matched[#result.matched + 1] = chosen.key end
            if mode == "keep" and chosen.favorite then
                result.starred[#result.starred + 1] = chosen.key
                result.already = result.already + 1
            elseif mode == "sell" and blocked(chosen) then
                result.protected = result.protected + 1
            else
                result.keys[#result.keys + 1] = chosen.key
            end
        end
        if yield_frame and i % 96 == 0 then yield_frame() end
    end
    if mode == "keep" then
        for _, charm in ipairs(charms) do
            if charm.favorite and not used[charm.key] then result.outside[#result.outside + 1] = charm.key end
        end
    end
    return result
end

return importer
