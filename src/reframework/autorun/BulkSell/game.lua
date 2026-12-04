-- Game access for Bulk Sell: reads talismans from the Equipment Box and sells them.
--
-- Field names come from the RSZ dump of this game version, and the talisman
-- encoding matches what other mods use on this build:
--   Category_Gender            bit 0x80 marks an unused box entry
--   FreeVal0                   amulet type; 189..192 are appraised talismans of rarity 5..8
--   FreeVal1                   talisman level; appraised talismans are always 1
--   FreeVal4                   favorite flag (also exposed as isFavorite())
--   BowgunCustomizeId[0..2]    skills: level * 1000 + app.HunterDef.Skill value (0 = none)
--   BowgunCustomizeId[3]       slots: lv1 * 1000 + lv2 * 100 + lv3 * 10 + flag; a non-zero flag
--                              means the first slot is the weapon slot (appraised talismans
--                              have at most one, always first)
--   EquipmentAccessoryIdArray  attached decorations (-1 = none)
--
-- Selling repeats, in the same order, the calls the game's own View/Sell
-- Equipment makes (recorded with the dev probe): removeAccessory for each slot,
-- addMoney(price, true), cEquipWork:init(), cEquipParam:updateEquipMyset().
-- The box is not compacted afterwards, so other box indices never move.

local files = require("BulkSell.files")
local sidecar = require("BulkSell.sidecar")

local T = require("BulkSell.lang").T

local game = {}

local AMULET_CATEGORY = 2   -- app.EquipDef.CATEGORY.AMULET
local INVALID_CATEGORY = -1
local AMULET_SLOT = 6       -- app.EquipDef.EQUIP_INDEX.AMULET
local EMPTY_BOX_FLAG = 0x80
local APPRAISED_LEVEL = 1
local RARITY_BY_TYPE = { [189] = 5, [190] = 6, [191] = 7, [192] = 8 }
local NAMES_BY_RARITY = { [5] = "Unknown Charm", [6] = "Historical Charm", [7] = "Secret Charm", [8] = "Golden Age Charm" }

local SELL_METHODS = {
    { "in_myset", "app.savedata.cEquipParam", "isEquipIndexInMyset(System.Int32)" },
    { "remove_accessory", "app.savedata.cEquipParam", "removeAccessory(app.savedata.cEquipWork, System.Int32, System.Boolean)" },
    { "update_myset", "app.savedata.cEquipParam", "updateEquipMyset()" },
    { "add_money", "app.savedata.cBasicParam", "addMoney(System.Int32, System.Boolean)" },
    { "get_money", "app.savedata.cBasicParam", "getMoney()" },
    { "work_init", "app.savedata.cEquipWork", "init()" },
    { "full_screen_ui", "app.GUIManager", "isOpenFullScreenUI()" },
}

local cache = { methods = nil, skill_names = {}, prices = {}, names_in = {} }
local equip_list_open = false   -- app.GUI080001 (equipment lists, including View/Sell Equipment)
local equip_list_opened = false -- set when such a list opens; read (and cleared) by take_list_opened()

local function method(type_name, signature)
    local td = sdk.find_type_definition(type_name)
    return td and td:get_method(signature)
end

local function methods()
    if not cache.methods then
        local m = {
            current_save = method("app.SaveDataManager", "getCurrentUserSaveData()"),
            skill_name = method("app.MessageUtil", "getHunterSkillName(app.HunterDef.Skill)"),
            text = method("app.MessageUtil", "getText(System.Guid, System.Int32)"),
            amulet_data = method("app.AmuletUtil", "getAmuletData(app.savedata.cEquipWork)"),
            is_favorite = method("app.savedata.cEquipWork", "isFavorite()"),
            equip_set = method("app.EquipUtil", "getEquipSet(System.Int32)"),
            game_price = method("app.EquipUtil", "getEquipSellingRate(app.EquipDef.EquipSet)"),
            save_flow = method("app.SaveDataManager", "get_IsSaveLoadFlowRunning()"),
            show_saving = method("app.SaveDataManager", "get_IsShowSaving()"),
            empty_box_num = method("app.savedata.cEquipParam", "getEmptyBoxNum()"),
            change_favorite = method("app.savedata.cEquipWork", "changeFavorite(System.Boolean)"),
            message_get = method("via.gui.message", "get(System.Guid, via.Language)"),
        }
        for _, entry in ipairs(SELL_METHODS) do m[entry[1]] = method(entry[2], entry[3]) end
        cache.methods = m
    end
    return cache.methods
end

-- Array elements and some fields come back as boxed System.Int16/Int32 objects.
local function number(value)
    if type(value) == "userdata" then
        local ok, inner = pcall(function() return value:get_field("m_value") end)
        value = ok and inner or nil
    end
    if type(value) ~= "number" then return nil end
    return math.tointeger(value) or value
end

local function field(obj, name)
    if obj == nil then return nil end
    local ok, value = pcall(function() return obj:get_field(name) end)
    if ok then return value end
    return nil
end

local function size(array)
    if array == nil then return 0 end
    local ok, value = pcall(function() return array:get_size() end)
    return ok and number(value) or 0
end

local function element(array, index)
    local ok, value = pcall(function() return array:get_element(index) end)
    if ok then return value end
    return nil
end

local function amulet_box_index(equip_index)
    return number(element(field(equip_index, "Index"), AMULET_SLOT))
end

local function is_empty(work)
    local flags = number(field(work, "Category_Gender")) or EMPTY_BOX_FLAG
    return (flags & EMPTY_BOX_FLAG) ~= 0
end

local function category(work)
    local ok, value = pcall(function() return work:call("get_Category") end)
    return ok and number(value) or nil
end

function game.save()
    local manager = sdk.get_managed_singleton("app.SaveDataManager")
    local getter = methods().current_save
    if not manager or not getter then return nil, "Save data manager is not ready." end
    local ok, save = pcall(getter.call, getter, manager)
    if not ok or not save then return nil, "No save data loaded." end
    return save, manager
end

-- Box indices that must never be sold, with the reason shown to the player.
-- Loadouts are checked even when marked empty: a stale index only makes this more careful.
local function protected_boxes(equip)
    local reasons = {}
    local equipped = amulet_box_index(field(equip, "_EquipIndex"))
    if equipped and equipped >= 0 then reasons[equipped] = "equipped" end
    local loadouts = field(equip, "_EquipMySet")
    for i = 0, size(loadouts) - 1 do
        local box = amulet_box_index(field(field(element(loadouts, i), "_MysetParam"), "_EquipIndex"))
        if box and box >= 0 and not reasons[box] then reasons[box] = "loadout" end
    end
    return reasons
end

-- RNG Charm Crafting bonus talismans of the current save slot (see sidecar.lua).
local function special_bonus(manager)
    local slot = number(field(manager, "CurrentUserDataIndex"))
    local read = math.tointeger(slot) and files.reader(sidecar.paths(slot)) or files.read_json
    local result = sidecar.load(slot, read)
    log.info("[BulkSell] RCC sidecar: " .. table.concat(result.files, ", ") .. (result.blocked and " BLOCKED" or ""))
    return result
end

local function has_decorations(work)
    local decorations = field(work, "EquipmentAccessoryIdArray")
    for i = 0, size(decorations) - 1 do
        local id = number(element(decorations, i))
        if id and id >= 0 then return true end
    end
    return false
end

local function is_favorite(work)
    local getter = methods().is_favorite
    if getter then
        local ok, value = pcall(getter.call, getter, work)
        if ok and type(value) == "boolean" then return value end
    end
    return (number(field(work, "FreeVal4")) or 0) ~= 0
end

-- AmuletData._Price for the talisman type (3000 / 6000 / 9000 / 16000 for rarity 5..8).
local function base_price(work, amulet_type)
    if cache.prices[amulet_type] == nil then
        local getter = methods().amulet_data
        local value = false
        if getter then
            local ok, data = pcall(getter.call, getter, nil, work)
            if ok and data then value = number(field(data, "_Price")) or false end
        end
        cache.prices[amulet_type] = value
    end
    return cache.prices[amulet_type] or nil
end

local function decode_slots(value)
    local slots = {}
    local weapon_first = value % 10 ~= 0
    local levels = { value // 1000 % 10, value // 100 % 10, value // 10 % 10 }
    for i, level in ipairs(levels) do
        if level > 0 then
            slots[#slots + 1] = { kind = (i == 1 and weapon_first) and "W" or "A", level = level }
        end
    end
    return slots
end

-- Decodes one appraised talisman, or returns nil for crafted or unknown amulets.
local function decode(work, index)
    local amulet_type = number(field(work, "FreeVal0"))
    local rarity = RARITY_BY_TYPE[amulet_type]
    if not rarity or number(field(work, "FreeVal1")) ~= APPRAISED_LEVEL then return nil end
    local packed = field(work, "BowgunCustomizeId")
    if size(packed) < 4 then return nil end

    local values = {}
    for i = 0, 3 do values[i + 1] = number(element(packed, i)) or 0 end
    local skills = {}
    for i = 1, 3 do
        if values[i] > 0 then skills[#skills + 1] = { id = values[i] % 1000, level = values[i] // 1000 } end
    end

    return {
        key = index,
        rarity = rarity,
        name = NAMES_BY_RARITY[rarity],
        amulet_type = amulet_type,
        skills = skills,
        slots = decode_slots(values[4]),
        base_price = base_price(work, amulet_type),
        -- Re-checked right before selling, so a moved or changed box entry is never sold.
        fingerprint = table.concat({ amulet_type, values[1], values[2], values[3], values[4] }, ":"),
    }
end

-- Sale price as the game computes it for this box entry, and where it came from.
-- Despite its name, EquipUtil.getEquipSellingRate returns the price itself
-- (1500 / 3000 / 4500 / 8000 for rarity 5..8, the same as the View/Sell Equipment
-- dialog), which is always half the talisman value. When both can be read they must
-- agree ("mismatch" otherwise, never sold). Half the value is the fallback when the
-- game's price cannot be read for exactly this entry.
-- Returns price, source ("game" | "fallback"), or nil, "mismatch" | "unavailable".
local function sale_price(base, index)
    local m = methods()
    local from_game
    if m.equip_set and m.game_price then
        local ok, price = pcall(function()
            local set = m.equip_set:call(nil, index)
            if not set or number(set:call("get_WorkInfo"):call("get_BoxIndex")) ~= index then return nil end
            return number(m.game_price:call(nil, set))
        end)
        if ok and price and price > 0 then from_game = price end
    end
    if from_game and base and from_game ~= base // 2 then return nil, "mismatch" end
    if from_game then return from_game, "game" end
    if base then return base // 2, "fallback" end
    return nil, "unavailable"
end

-- Save slot and character of the loaded save: picks files are kept per slot and ignored
-- for another character (PlayStartDateTime differs).
local function save_identity(save, manager)
    local slot = number(field(manager, "CurrentUserDataIndex"))
    local start = field(save, "PlayStartDateTime")
    if type(start) == "userdata" then start = number(start) end
    return slot, start ~= nil and tostring(start) or nil
end

-- Reads every appraised talisman in the Equipment Box. `yield` (optional) is
-- called every 64 entries so the caller can spread the work over frames.
-- Returns charms and box statistics, or nil and a reason.
function game.read_talismans(yield)
    local save, manager = game.save()
    if not save then return nil, manager end
    local equip = field(save, "_Equip")
    local box = field(equip, "_EquipBox")
    if not box then return nil, T("game_box_missing") end

    local protected = protected_boxes(equip)
    local bonus = special_bonus(manager)
    if yield then yield() end   -- the files above take a frame of their own
    local charms = {}
    local stats = {
        slots = size(box), used = 0, amulets = 0, appraised = 0, protected = 0, categories = {},
        blocked = bonus.blocked,   -- selling must stay off (shown to the player)
    }
    stats.save_slot, stats.play_start = save_identity(save, manager)
    local empty_box_num = methods().empty_box_num
    if empty_box_num then
        local ok, value = pcall(empty_box_num.call, empty_box_num, equip)
        stats.empty_reported = ok and number(value) or nil
    end

    for index = 0, stats.slots - 1 do
        local work = element(box, index)
        if work and not is_empty(work) then
            stats.used = stats.used + 1
            local cat = category(work)
            if cat then stats.categories[cat] = (stats.categories[cat] or 0) + 1 end
            if cat == AMULET_CATEGORY then
                stats.amulets = stats.amulets + 1
                local charm = decode(work, index)
                if charm then
                    stats.appraised = stats.appraised + 1
                    charm.price, charm.price_source = sale_price(charm.base_price, index)
                    charm.favorite = is_favorite(work)
                    charm.protected = protected[index]
                        or (is_favorite(work) and "favorite")
                        or (sidecar.protects(bonus, index, charm.fingerprint) and "special bonus")
                        or (has_decorations(work) and "decorations")
                        or nil
                    if charm.protected then stats.protected = stats.protected + 1 end
                    charms[#charms + 1] = charm
                end
            end
        end
        if yield and index % 64 == 63 then yield() end
    end
    return charms, stats
end

-- Localized skill name; must be called on the game thread the first time for each id.
function game.skill_name(id)
    local name = cache.skill_names[id]
    if name == nil then
        local m = methods()
        local ok, text = pcall(function()
            local guid = m.skill_name:call(nil, id)
            return m.text:call(nil, guid, 0)
        end)
        name = (ok and type(text) == "string" and text ~= "") and text or ("Skill #" .. tostring(id))
        cache.skill_names[id] = name
    end
    return name
end

-- A skill name in another text language (via.Language: 0 Japanese, 1 English, 11 Korean,
-- 12 Traditional Chinese, 13 Simplified Chinese), or nil when the game cannot give it.
-- Must be called on the game thread the first time for each id and language.
function game.skill_name_in(id, language)
    local by_id = cache.names_in[language]
    if not by_id then
        by_id = {}
        cache.names_in[language] = by_id
    end
    if by_id[id] == nil then
        local m = methods()
        local ok, text = false, nil
        if m.skill_name and m.message_get then
            ok, text = pcall(function() return m.message_get:call(nil, m.skill_name:call(nil, id), language) end)
        end
        by_id[id] = (ok and type(text) == "string" and text ~= "") and text or false
    end
    return by_id[id] or nil
end

-- Tracks the equipment list screen, so the box is never changed under an open list.
function game.install_hooks()
    local td = sdk.find_type_definition("app.GUI080001")
    if not td then return end
    local function track(signature, open)
        local target = td:get_method(signature)
        if target then
            pcall(sdk.hook, target, function() end, function(retval)
                equip_list_open = open
                if open then equip_list_opened = true end
                return retval
            end)
        end
    end
    track("onOpen()", true)
    track("onClose()", false)
end

-- True once after an equipment list was opened (the box may have changed since).
function game.take_list_opened()
    local opened = equip_list_opened
    equip_list_opened = false
    return opened
end

-- nil when selling is possible on this build, otherwise the reason it is not.
function game.sell_unavailable()
    local m = methods()
    for _, entry in ipairs(SELL_METHODS) do
        if not m[entry[1]] then return "Game method missing: " .. entry[2] .. "::" .. entry[3] end
    end
    return nil
end

-- nil when selling can run now, otherwise why it must wait: a game menu is open
-- or the game is saving. The second value is true when the open menu could have
-- changed the Equipment Box (the scan must then be made again).
function game.menu_block_reason()
    if equip_list_open then return T("game_close_equipment"), true end
    local m = methods()
    local manager = sdk.get_managed_singleton("app.GUIManager")
    local check = m.full_screen_ui
    if not manager or not check then return T("game_menus_not_ready") end
    local ok, open = pcall(check.call, check, manager)
    if not ok then return T("game_menu_check_failed") end
    if open then return T("game_close_menu"), true end
    -- A getter missing after a game update is skipped; one that fails or is not false waits.
    local save_manager = sdk.get_managed_singleton("app.SaveDataManager")
    for _, name in ipairs({ "save_flow", "show_saving" }) do
        local getter = m[name]
        if getter then
            local saving_ok, saving = pcall(getter.call, getter, save_manager)
            if not saving_ok or saving ~= false then return T("game_saving") end
        end
    end
    return nil
end

-- Starts a sale session: resolves the objects every sale needs.
function game.begin_sale()
    local save, manager = game.save()
    if not save then return nil, manager end
    local equip = field(save, "_Equip")
    local ctx = {
        m = methods(),
        equip = equip,
        basic = field(save, "_BasicData"),
        box = field(equip, "_EquipBox"),
        bonus = special_bonus(manager),   -- read again: it may have changed since the scan
    }
    if not ctx.equip or not ctx.basic or not ctx.box then return nil, T("game_save_incomplete") end
    if ctx.bonus.blocked then return nil, ctx.bonus.blocked end
    return ctx
end

-- Free Equipment Box entries and the box size, for the auto-clean watch while the
-- REFramework menu is closed. Returns nil when the game cannot tell.
function game.box_free()
    local save = game.save()
    local equip = save and field(save, "_Equip")
    local getter = methods().empty_box_num
    if not equip or not getter then return nil end
    local ok, free = pcall(getter.call, getter, equip)
    free = ok and number(free) or nil
    return free, size(field(equip, "_EquipBox"))
end

-- Quest and save state for the auto-clean watch. Each value is true, false, or nil when
-- the getter is missing or fails (a game update): the watch then treats it as unknown.
local GUARDS = {
    { "quest_active", "app.MissionManager", "get_IsActiveQuest()" },
    { "quest_playing", "app.MissionManager", "get_IsPlayingQuest()" },
    { "quest_result", "app.MissionManager", "get_IsQuestResult()" },
    { "result_flow", "app.GUIManager", "isQuestResultFlowActive()" },
    { "save_flow", "app.SaveDataManager", "get_IsSaveLoadFlowRunning()" },
    { "show_saving", "app.SaveDataManager", "get_IsShowSaving()" },
}
game.GUARD_NAMES = {}
for i, guard in ipairs(GUARDS) do game.GUARD_NAMES[i] = guard[1] end

function game.guard_state()
    cache.guards = cache.guards or {}
    local state = {}
    for _, guard in ipairs(GUARDS) do
        local m = cache.guards[guard[1]]
        if m == nil then
            m = method(guard[2], guard[3]) or false
            cache.guards[guard[1]] = m
        end
        local owner = m and sdk.get_managed_singleton(guard[2])
        if owner then
            local ok, value = pcall(m.call, m, owner)
            if ok and type(value) == "boolean" then state[guard[1]] = value end
        end
    end
    return state
end

-- What a star job needs: the Equipment Box and the favorite methods.
function game.begin_star()
    local save, reason = game.save()
    if not save then return nil, reason end
    local m = methods()
    if not m.change_favorite or not m.is_favorite then
        return nil, "Game method missing: app.savedata.cEquipWork::changeFavorite / isFavorite"
    end
    local box = field(field(save, "_Equip"), "_EquipBox")
    if not box then return nil, T("game_box_missing") end
    return { m = m, box = box }
end

-- Sets the favorite star of one talisman after checking it is still the scanned one.
--   { done = true }                          changed
--   { done = false, already = true }         it already was as asked
--   { done = false, reason = "..." }         skipped, nothing changed
--   { done = false, fatal = true, reason }   the star did not change as asked: stop
function game.set_favorite(ctx, charm, want)
    local work = element(ctx.box, charm.key)
    if not work or is_empty(work) or category(work) ~= AMULET_CATEGORY then return { done = false, reason = "no longer in the box" } end
    local current = decode(work, charm.key)
    if not current or current.fingerprint ~= charm.fingerprint then return { done = false, reason = "changed since the scan" } end
    if is_favorite(work) == want then return { done = false, already = true } end
    local ok = pcall(ctx.m.change_favorite.call, ctx.m.change_favorite, work, want)
    if not ok or is_favorite(work) ~= want then
        return { done = false, fatal = true, reason = T("game_star_failed") }
    end
    return { done = true }
end

-- True when the box entry still holds exactly the scanned talisman.
function game.unchanged(ctx, charm)
    local work = element(ctx.box, charm.key)
    if not work or is_empty(work) or category(work) ~= AMULET_CATEGORY then return false end
    local current = decode(work, charm.key)
    return current ~= nil and current.fingerprint == charm.fingerprint
end

-- Sells one talisman after re-checking it. Returns a result table:
--   { sold = true, price = n, price_source = s }    sold
--   { sold = false, reason = "..." }                skipped, nothing changed
--   { sold = false, fatal = true, reason = "..." }  stop the whole run
function game.sell_one(ctx, charm)
    local index = charm.key
    local m = ctx.m
    local work = element(ctx.box, index)
    if not work or is_empty(work) or category(work) ~= AMULET_CATEGORY then
        return { sold = false, reason = "no longer in the box" }
    end
    local current = decode(work, index)
    if not current or current.fingerprint ~= charm.fingerprint then return { sold = false, reason = "changed since the scan" } end
    if index == amulet_box_index(field(ctx.equip, "_EquipIndex")) then return { sold = false, reason = "equipped" } end
    local ok, in_myset = pcall(m.in_myset.call, m.in_myset, ctx.equip, index)
    if not ok or in_myset ~= false then return { sold = false, reason = "in a loadout" } end
    if is_favorite(work) then return { sold = false, reason = "favorite" } end
    if has_decorations(work) then return { sold = false, reason = "has decorations" } end
    if sidecar.protects(ctx.bonus, index, current.fingerprint) then return { sold = false, reason = "RNG Charm Crafting bonus" } end

    local price, source = sale_price(current.base_price, index)
    if source == "mismatch" then
        return { sold = false, fatal = true, reason = T("game_sale_price_mismatch") }
    end
    if not price or price <= 0 then return { sold = false, fatal = true, reason = T("game_sale_price_unavailable") } end
    local before = number(m.get_money:call(ctx.basic))

    for slot = 0, 2 do m.remove_accessory:call(ctx.equip, work, slot, true) end
    m.add_money:call(ctx.basic, price, true)
    m.work_init:call(work)
    m.update_myset:call(ctx.equip)

    if category(work) ~= INVALID_CATEGORY or not is_empty(work) then
        return { sold = false, fatal = true, reason = T("game_sale_entry_not_cleared") }
    end
    local after = number(m.get_money:call(ctx.basic))
    if not before or not after or after - before ~= price then
        return { sold = true, price = price, price_source = source, fatal = true,
            reason = T("game_zenny_mismatch", tostring(after and before and after - before), price) }
    end
    return { sold = true, price = price, price_source = source }
end

function game.money(ctx)
    return number(ctx.m.get_money:call(ctx.basic))
end

return game
