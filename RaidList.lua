----------------------------------------------------------------------
-- RaidList.lua: "Raid night" shopping lists (WoW Forever only).
--
-- What top raiders used in WoW Forever raid boss fights (Hyjal Summit and Barrow Deeps, the first raid week,
-- measured 2026-12-10 from their combat logs): the flasks, elixirs, potions, weapon oils and stones, and drinks
-- each spec had on at the pull or used in the fight. An item is on a spec's list when at least 1 in 5 of that
-- spec's top raiders used it, most used first. Left out: items that bind when picked up (not on the Auction
-- House), items that need a profession to use (explosives, bandages), and specs with too few raiders to tell.
-- Food isn't listed: the logs show the Well Fed buff, not which food gave it.
--
-- The lists go onto the normal shopping list (Scan tab), which prices them from your scans like any other row.
-- Retail: no lists (Specs returns nil).
----------------------------------------------------------------------
local M = {}
VoidAH_RaidList = M

M.IS_FOREVER = (select(4, GetBuildInfo()) or 0) < 100000
M.WHERE = "Hyjal Summit and Barrow Deeps"

-- item IDs (WoW Forever)
local SUPREME_POWER, TITANS, WISDOM = 13512, 13510, 13511               -- flasks
local MONGOOSE, ARCANE, SHADOW_POWER = 13452, 13454, 9264                -- elixirs
local GREATER_STRENGTH, GREATER_AGILITY, GREATER_DEFENSE = 9206, 9187, 13445
local FIREWATER = 12820                                                  -- Winterfall Firewater
local MANA_POT, HEAL_POT, RAGE_POT, STONESHIELD = 13444, 13446, 13442, 13455
local WIZARD_OIL, MANA_OIL, SHADOW_OIL = 20750, 20747, 3824
local SHARPENING, WEIGHTSTONE = 12404, 12643                             -- Dense stones
local THISTLE_TEA, RUMSEY = 7676, 21151

local CASTER = { SUPREME_POWER, WIZARD_OIL, ARCANE, MANA_POT, MONGOOSE }
local HEALER = { WISDOM, MANA_POT, MANA_OIL, MONGOOSE }

-- per class (UnitClass file name): one list per spec, in the order the game lists the specs. role = "tank" or
-- "healer" when the spec fills it (shown in the menu).
M.LISTS = {
    DRUID = {
        { spec = "Balance", items = CASTER },
        { spec = "Feral", items = { MONGOOSE, FIREWATER, WEIGHTSTONE, TITANS, THISTLE_TEA, GREATER_STRENGTH, RUMSEY, RAGE_POT } },
        { spec = "Guardian", role = "tank", items = { TITANS, MONGOOSE, RUMSEY, FIREWATER, WEIGHTSTONE, STONESHIELD, GREATER_STRENGTH } },
        { spec = "Restoration", role = "healer", items = HEALER },
    },
    HUNTER = {
        { spec = "Beast Mastery", items = { MONGOOSE, MANA_OIL, WISDOM, MANA_POT } },
        { spec = "Marksmanship", items = { MONGOOSE, MANA_OIL, WISDOM, MANA_POT } },
        { spec = "Survival", items = { MONGOOSE, SHARPENING, WISDOM, GREATER_STRENGTH, MANA_POT, FIREWATER } },
    },
    MAGE = {
        { spec = "Arcane", items = CASTER },
        { spec = "Fire", items = { SUPREME_POWER, WIZARD_OIL, ARCANE, MANA_POT, MONGOOSE, RUMSEY } },
        { spec = "Frost", items = CASTER },
    },
    PALADIN = {
        { spec = "Holy", role = "healer", items = HEALER },
        { spec = "Protection", role = "tank", items = { WIZARD_OIL, TITANS, MONGOOSE, ARCANE, RUMSEY, FIREWATER, STONESHIELD, GREATER_STRENGTH, SUPREME_POWER, HEAL_POT } },
        { spec = "Retribution", items = { SUPREME_POWER, SHADOW_OIL, ARCANE, MONGOOSE, FIREWATER, RUMSEY, MANA_POT, GREATER_STRENGTH } },
    },
    PRIEST = {
        { spec = "Discipline", role = "healer", items = HEALER },
        { spec = "Holy", role = "healer", items = HEALER },
        { spec = "Shadow", items = { SUPREME_POWER, WIZARD_OIL, SHADOW_POWER, ARCANE, MANA_POT, MONGOOSE } },
    },
    ROGUE = {
        { spec = "Assassination", items = { SHARPENING, MONGOOSE, THISTLE_TEA, FIREWATER, TITANS, GREATER_STRENGTH, HEAL_POT, RUMSEY } },
        { spec = "Combat", items = { MONGOOSE, SHARPENING, THISTLE_TEA, FIREWATER, TITANS, GREATER_STRENGTH, HEAL_POT, RUMSEY } },
        { spec = "Subtlety", items = { MONGOOSE, SHARPENING, THISTLE_TEA, FIREWATER, TITANS, GREATER_STRENGTH, WEIGHTSTONE, HEAL_POT, RUMSEY } },
    },
    SHAMAN = {
        { spec = "Elemental", items = { SUPREME_POWER, WIZARD_OIL, ARCANE, MONGOOSE, MANA_POT } },
        { spec = "Enhancement", items = { SUPREME_POWER, FIREWATER, ARCANE, SHADOW_OIL, MANA_POT, MONGOOSE, GREATER_AGILITY, RUMSEY, GREATER_STRENGTH } },
        { spec = "Restoration", role = "healer", items = { WISDOM, MANA_POT, MANA_OIL, MONGOOSE, RUMSEY } },
    },
    WARLOCK = {
        { spec = "Affliction", items = { SUPREME_POWER, WIZARD_OIL, SHADOW_POWER, ARCANE, MONGOOSE, MANA_POT, RUMSEY } },
        { spec = "Demonology", items = { SUPREME_POWER, WIZARD_OIL, ARCANE, SHADOW_POWER, MONGOOSE, MANA_POT } },
    },
    WARRIOR = {
        { spec = "Fury", items = { SHARPENING, TITANS, MONGOOSE, FIREWATER, RAGE_POT, WEIGHTSTONE, RUMSEY, GREATER_STRENGTH } },
        { spec = "Protection", role = "tank", items = { TITANS, MONGOOSE, SHARPENING, FIREWATER, RUMSEY, STONESHIELD, GREATER_STRENGTH, GREATER_DEFENSE, HEAL_POT } },
    },
}

-- The lists for a class (UnitClass file name), or nil (retail, or a class with no list).
function M.Specs(classFile)
    if not M.IS_FOREVER then return nil end
    return M.LISTS[classFile]
end

-- "Protection (tank)"
function M.Label(entry)
    return entry.spec .. (entry.role and (" (" .. entry.role .. ")") or "")
end

-- Put a spec's items on a shopping list (the config's shoppingList table: { itemID, itemName, threshold, need }).
-- nameOf(id) = the item's name or nil while it isn't loaded (skipped, so a row never says "Item 13452" and its Buy
-- never searches for that); thresholdOf(id) = the alert price for a new row (0 = auto).
-- Returns added, already (on the list before), missing (no name yet).
function M.AddItems(list, ids, nameOf, thresholdOf)
    local added, already, missing = 0, 0, 0
    local onList = {}
    for _, e in ipairs(list) do if e.itemID then onList[e.itemID] = true end end
    for _, id in ipairs(ids or {}) do
        if onList[id] then
            already = already + 1
        else
            local name = nameOf(id)
            if type(name) == "string" and name ~= "" then
                list[#list + 1] = { itemID = id, itemName = name, threshold = (thresholdOf and thresholdOf(id)) or 0 }
                onList[id] = true
                added = added + 1
            else
                missing = missing + 1
            end
        end
    end
    return added, already, missing
end
