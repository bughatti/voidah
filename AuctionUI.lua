----------------------------------------------------------------------
-- VoidUI AuctionUI Module
-- Full AH replacement panel: Browse, Sell, My Auctions, Deals, Scan
----------------------------------------------------------------------
-- Borders are one screen pixel (tools/cmd/pixelfix, 2026-11-09). WoW snaps each border
-- piece to the pixel grid, and a thin line on a fractional position can snap to 0 px: a side
-- of a box vanishes. VoidPX() asks for one real pixel, and the hook below (installed once, by
-- the first Void addon loaded) turns snapping off on the edges of flat WHITE8X8 borders, like
-- Blizzard's NineSliceUtil.DisableSharpening, so a 1 px line always covers a pixel. It also
-- moves the border 1/8 px up-left: a side sitting exactly on a pixel's middle (a box centred
-- in an odd-width window) covered no pixel and vanished (2026-11-12).
local function VoidPX()
    local s = UIParent and UIParent:GetEffectiveScale()
    if s and s > 0 and PixelUtil and PixelUtil.GetPixelToUIUnitFactor then return PixelUtil.GetPixelToUIUnitFactor() / s end
    return 1
end
if not _G.__VoidBorderHook2 and hooksecurefunc and NineSliceUtil and NineSliceUtil.ApplyLayout then
    _G.__VoidBorderHook2 = true
    local EDGES = { "TopEdge", "BottomEdge", "LeftEdge", "RightEdge",
                    "TopLeftCorner", "TopRightCorner", "BottomLeftCorner", "BottomRightCorner" }
    hooksecurefunc(NineSliceUtil, "ApplyLayout", function(c)
        local i = type(c) == "table" and c.backdropInfo
        local e = i and i.edgeFile
        if type(e) ~= "string" or not e:lower():find("white8x8", 1, true) or (tonumber(i.edgeSize) or 0) > 3 then return end
        for _, k in ipairs(EDGES) do
            local t = c[k]
            if t and t.SetSnapToPixelGrid then
                t:SetSnapToPixelGrid(false)
                t:SetTexelSnappingBias(0)
            end
        end
        -- the corners hold the box's own points; the edges and the background hang off them
        local sc = c.GetEffectiveScale and c:GetEffectiveScale()
        if not (sc and sc > 0 and PixelUtil and PixelUtil.GetPixelToUIUnitFactor) then return end
        local d = PixelUtil.GetPixelToUIUnitFactor() / sc / 8
        for n = 5, 8 do
            local t = c[EDGES[n]]
            if t and t.GetNumPoints and t:GetNumPoints() == 1 then
                local p, rel, rp, x, y = t:GetPoint(1)
                if rel == c then
                    t:ClearAllPoints()
                    t:SetPoint(p, c, rp, (x or 0) - d, (y or 0) + d)
                end
            end
        end
    end)
end
local _, ns = ...   -- ns.Move (VoidMove.lua)
local AH = VoidUI.AH

-- WoW Forever's client drops the old global item functions (retail still
-- aliases them) — use the C_Item versions where they exist.
local GetItemClassInfo    = (C_Item and C_Item.GetItemClassInfo) or GetItemClassInfo
local GetItemSubClassInfo = (C_Item and C_Item.GetItemSubClassInfo) or GetItemSubClassInfo
local GetItemInfoInstant  = (C_Item and C_Item.GetItemInfoInstant) or GetItemInfoInstant
local GetItemCount        = (C_Item and C_Item.GetItemCount) or GetItemCount
-- Global IsPlayerSpell only exists via the deprecation fallbacks (loadDeprecationFallbacks).
local IsPlayerSpell       = (C_SpellBook and C_SpellBook.IsSpellKnown) or IsPlayerSpell

local PANEL_W, PANEL_H = 900, 620
local TAB_NAMES = { "Browse", "Sell", "My Auctions", "Deals", "Scan", "Professions" }
local ROW_HEIGHT = 24
local VISIBLE_ROWS = 16
local LIST_WIDTH = 860

-- State
local panel, tabFrames, tabButtons, statusBar
local activeTab = 1  -- default to Browse tab
local browseResults = {}
local dealResults = {}

-- Shopping list scan state
local shopQueryPending = {}    -- map[itemID] = true during scan
local shopQueryActive = false
local shopAlertResults = {}    -- { {itemID, name, price, threshold}, ... }

-- Buy target — set when user clicks "Buy" on Professions tab. Browse tab shows
-- a banner: "Need 940x Tranquility Bloom (have 0 in bags)". Resets when reached.
local currentBuyTarget = nil  -- { itemName, itemID, qtyNeeded }

-- Global so all tabs and event handlers can refresh the banner.
function VoidAH_UpdateBuyTargetBanner()
    if not tabFrames or not tabFrames[1] or not tabFrames[1]._buyBanner then return end
    local banner = tabFrames[1]._buyBanner
    local t = currentBuyTarget
    if not t then
        banner:Hide()
        return
    end
    local have = 0
    if t.itemID and GetItemCount then
        have = GetItemCount(t.itemID, true) or 0  -- include bank
    end
    local pct = math.min(100, math.floor(have / math.max(1, t.qtyNeeded) * 100))
    local color, status
    if have >= t.qtyNeeded then
        color = "|cff00ff00"
        status = "DONE — clear to remove banner"
    else
        color = "|cffffd200"
        status = string.format("(%d%% — need %d more)", pct, t.qtyNeeded - have)
    end
    banner._text:SetText(string.format(
        "%sTarget:|r %dx %s  —  |cffffffffhave %d|r  %s%s|r",
        color, t.qtyNeeded, t.itemName, have, color, status))
    banner:Show()
end

-- Auto-refresh banner when bags change (any item picked up/bought)
local buyTargetWatcher = CreateFrame("Frame")
buyTargetWatcher:RegisterEvent("BAG_UPDATE_DELAYED")
buyTargetWatcher:SetScript("OnEvent", function()
    if currentBuyTarget then VoidAH_UpdateBuyTargetBanner() end
end)

----------------------------------------------------------------------
-- Profession Recipe Cache
-- When the trade skill window is open we snapshot every learned recipe
-- + its reagents, store in VoidUIAuctionDB.profCache, so the Professions
-- tab can compute cheapest leveling paths against live AH price data.
----------------------------------------------------------------------
local function CaptureTradeSkillSnapshot()
    if not C_TradeSkillUI or not C_TradeSkillUI.GetBaseProfessionInfo then return end
    local prof = C_TradeSkillUI.GetBaseProfessionInfo()
    if not prof or not prof.professionName then return end

    -- 12.0.7 removed GetAllRecipeIDs; GetFilteredRecipeIDs is the replacement
    -- (Blizzard's own Professions UI uses it). With default filters it returns
    -- the full learned set, which we then gate per-recipe on rInfo.learned.
    -- ...but it honours the profession window's search box and filters: a filtered
    -- list would replace the cache with a subset. Only snapshot an unfiltered list.
    local T = C_TradeSkillUI
    local function on(fn) return T[fn] and T[fn]() end
    if (T.GetRecipeItemNameFilter and (T.GetRecipeItemNameFilter() or "") ~= "")
       or on("GetOnlyShowMakeableRecipes") or on("GetOnlyShowSkillUpRecipes")
       or on("GetOnlyShowFirstCraftRecipes") or on("AreAnyInventorySlotsFiltered")
       or on("AnyRecipeCategoriesFiltered")
       or (T.GetShowLearned and not T.GetShowLearned()) then
        return
    end
    local recipeIDs = C_TradeSkillUI.GetFilteredRecipeIDs()
    if not recipeIDs or #recipeIDs == 0 then return end

    VoidUIAuctionDB = VoidUIAuctionDB or {}
    VoidUIAuctionDB.profCache = VoidUIAuctionDB.profCache or {}
    -- known recipes keep their reagents (they never change): no schematic lookup for every recipe on every craft,
    -- which was the screen hitch while crafting (the user, 2026-11-26, Blacksmithing / Engineering)
    local prevCache = VoidUIAuctionDB.profCache[prof.professionName]
    local prevRecipes = prevCache and prevCache.professionID == prof.professionID and prevCache.recipes or nil

    local cache = {
        professionID  = prof.professionID,
        skillLine     = prof.skillLine,
        lastSync      = time(),
        skillRank     = 0,
        skillMaxRank  = 0,
        recipes       = {},
        learnedCount  = 0,
    }

    -- Player's current skill. 12.0.7 removed GetTradeSkillLineInfoByID, but
    -- GetBaseProfessionInfo's ProfessionInfo already carries skillLevel/
    -- maxSkillLevel, so read them straight off prof.
    cache.skillRank    = prof.skillLevel or 0
    cache.skillMaxRank = prof.maxSkillLevel or 100

    -- Skill per expansion line (Midnight Alchemy 51/100, Khaz Algar ...): the
    -- base numbers above can belong to another line (the tab showed 100/75 for a
    -- 51/100 Midnight Alchemy, 2026-10-30). The planner reads its own line here.
    cache.tiers = {}
    local okKids, kids = pcall(C_TradeSkillUI.GetChildProfessionInfos)
    for _, k in ipairs(okKids and kids or {}) do
        if k.professionID and (k.maxSkillLevel or 0) > 0 then
            cache.tiers[k.professionID] = { skill = k.skillLevel or 0, max = k.maxSkillLevel }
        end
    end

    for _, rID in ipairs(recipeIDs) do
        local rInfo = C_TradeSkillUI.GetRecipeInfo(rID)
        local old = prevRecipes and prevRecipes[rID]
        if rInfo and rInfo.learned and old and old.reagents and next(old.reagents) ~= nil then   -- an empty list = the lookup failed: ask again
            cache.recipes[rID] = { id = rID, name = rInfo.name, difficulty = rInfo.relativeDifficulty,
                categoryID = rInfo.categoryID, reagents = old.reagents }
            cache.learnedCount = cache.learnedCount + 1
        elseif rInfo and rInfo.learned then
            local reagents = {}
            local ok, schematic = pcall(C_TradeSkillUI.GetRecipeSchematic, rID, false)
            if ok and schematic and schematic.reagentSlotSchematics then
                for _, slot in ipairs(schematic.reagentSlotSchematics) do
                    if slot.reagents and slot.reagents[1] and slot.reagents[1].itemID then
                        reagents[#reagents + 1] = {
                            itemID = slot.reagents[1].itemID,
                            qty    = slot.quantityRequired or 1,
                        }
                    end
                end
            end
            cache.recipes[rID] = {
                id         = rID,
                name       = rInfo.name,
                difficulty = rInfo.relativeDifficulty,  -- 1=orange 2=yellow 3=green 4=grey
                categoryID = rInfo.categoryID,
                reagents   = reagents,
            }
            cache.learnedCount = cache.learnedCount + 1
        end
    end

    VoidUIAuctionDB.profCache[prof.professionName] = cache
    -- Notify the Professions tab if it's currently rendering this profession
    if VoidUI._onProfCacheUpdate then VoidUI._onProfCacheUpdate(prof.professionName) end
end

local profCacheFrame = CreateFrame("Frame")
profCacheFrame:RegisterEvent("TRADE_SKILL_LIST_UPDATE")
profCacheFrame:RegisterEvent("TRADE_SKILL_SHOW")
-- TRADE_SKILL_LIST_UPDATE fires after recipes finish loading (that's when GetFilteredRecipeIDs returns a complete
-- list), and several times per craft: wait for the burst to end, then capture once.
local profCapturePending = false
profCacheFrame:SetScript("OnEvent", function(_, event)
    if event == "TRADE_SKILL_LIST_UPDATE" and not profCapturePending then
        profCapturePending = true
        C_Timer.After(1, function()
            profCapturePending = false
            CaptureTradeSkillSnapshot()
        end)
    end
end)

----------------------------------------------------------------------
-- Browse tab state machine
----------------------------------------------------------------------
local BROWSE_VIEW_TREE = 1
local BROWSE_VIEW_RESULTS = 2
local browseView = BROWSE_VIEW_TREE
local selectedClassID = nil
local selectedSubClassID = nil
local expandedCategories = {}
local treeFlatList = {}
local pendingItems = {}
local ilvlCache = {}
local ilvlSortOrder = nil  -- nil / "asc" / "desc"
local pendingRefresh = false
local pendingRefilter = false  -- coalesces the Midnight-only re-filter after item data loads
local browseOffset = 0
local BROWSE_VISIBLE = 20

-- Listings view (item detail / buy flow)
local BROWSE_VIEW_LISTINGS = 3
local buyItemKey = nil
local buyItemName = nil
local buyListings = {}
local buyIsCommodity = false
local pendingCommodityPurchase = nil  -- {itemID, quantity} while awaiting price confirmation

local AH_CATEGORIES = {}
local AH_CLASS_ORDER = { 2, 4, 0, 7, 3, 8, 9, 1, 15, 5, 16, 17 }

-- AH session token: bumped on every AH_HOUSE_CLOSED. Long-running C_Timer
-- callbacks capture the value at scheduling and compare at fire time, so
-- stale callbacks from a previous session don't mutate fresh state on
-- rapid close+reopen.
local ahSessionID = 0

local function BuildCategoryData()
    wipe(AH_CATEGORIES)
    for _, classID in ipairs(AH_CLASS_ORDER) do
        local name = GetItemClassInfo(classID)
        if name then
            local subs = C_AuctionHouse.GetAuctionItemSubClasses(classID)
            local subList = {}
            if subs then
                for _, subClassID in ipairs(subs) do
                    local subName = GetItemSubClassInfo(classID, subClassID)
                    if subName then
                        subList[#subList + 1] = { subClassID = subClassID, name = subName }
                    end
                end
            end
            AH_CATEGORIES[#AH_CATEGORIES + 1] = {
                classID = classID,
                name = name,
                subClasses = subList,
            }
        end
    end
end

local function GetBrowseDataCount()
    if browseView == BROWSE_VIEW_TREE then
        return #treeFlatList
    elseif browseView == BROWSE_VIEW_LISTINGS then
        return #buyListings
    else
        return #browseResults
    end
end

-- Forward declarations: these locals are referenced by functions above
-- their definition but must be visible as upvalues
local RefreshBrowseRows
local SortBrowseResults
local UpdateBrowseResults   -- re-filter loaded results (filters menu, max price)
local filtersDirty          -- filters changed while viewing listings: "client" | "server", applied on Back
local SendCategoryBrowseQuery
local BuildSellableBagItems
local RefreshSellItemList
-- What never changes about an item (name, quality, stack size, icon, vendor price...), kept once the game has told
-- us. A full scan makes the game load ~200,000 listings' items and drop others from its own cache, your bag items
-- among them: the Sell list then rebuilt with nameless rows and unmerged stacks for a moment, and snapped back
-- (the user, 2026-12-04: "flickered for a sec everytime i came back to it"). This copy doesn't get dropped.
local itemStaticCache = {}
local function ItemStatic(itemID)
    local s = itemStaticCache[itemID]
    if s then return s end
    local name, _, quality, _, _, _, subClassName, maxStack, _, icon, sellPrice, _, _, _, _, _, isCraftingReagent = C_Item.GetItemInfo(itemID)
    if not name then return nil end
    s = { name = name, quality = quality, subClassName = subClassName, maxStack = maxStack, icon = icon,
          sellPrice = sellPrice, isCraftingReagent = isCraftingReagent }
    itemStaticCache[itemID] = s
    return s
end
local QueueSellRebuild          -- automatic Sell-list updates, one per burst (see its definition)
local sellRebuildPending = false
local sellShownSig              -- what the Sell list last drew (SellSignature)
local sellUncachedTries = 0     -- rebuilds in a row that still had item info loading
local SELL_UNCACHED_TRIES = 6
local SELL_REBUILD_DELAY = 0.3

----------------------------------------------------------------------
-- Profession → reagent subclass mappings (mirrors VoidBags' PROF_REAGENT_MAP)
-- Inlined here so VoidAH never touches _G.VoidBags (taint-safety).
----------------------------------------------------------------------
local PROF_REAGENT_MAP = {
    ["Blacksmithing"]  = { "Metal & Stone", "Ore", "Reagent", "Parts", "Optional Reagents", "Finishing Reagents" },
    ["Enchanting"]     = { "Enchanting", "Optional Reagents", "Finishing Reagents" },
    ["Alchemy"]        = { "Herb", "Elemental", "Optional Reagents", "Finishing Reagents" },
    ["Herbalism"]      = { "Herb" },
    ["Mining"]         = { "Metal & Stone", "Ore" },
    ["Skinning"]       = { "Leather", "Cloth" },
    ["Leatherworking"] = { "Leather", "Cloth", "Optional Reagents", "Finishing Reagents" },
    ["Tailoring"]      = { "Cloth", "Optional Reagents", "Finishing Reagents" },
    ["Jewelcrafting"]  = { "Gem", "Metal & Stone", "Jewelcrafting", "Optional Reagents", "Finishing Reagents" },
    ["Inscription"]    = { "Herb", "Inscription", "Optional Reagents", "Finishing Reagents" },
    ["Engineering"]    = { "Parts", "Metal & Stone", "Engineering", "Optional Reagents", "Finishing Reagents" },
    ["Cooking"]        = { "Cooking", "Meat", "Fish" },
    ["Fishing"]        = { "Fish" },
    ["First Aid"]      = { "Cloth" },   -- WoW Forever: bandages are cloth
}

-- WoW Forever: material -> professions with a Forever recipe that uses it (ForeverReagents.lua,
-- generated; nil on retail). This addon's own copy: VoidAH never reads VoidBags' tables.
local FOREVER_REAGENTS = select(2, ...).FOREVER_REAGENTS
local FOREVER_TOOL_KEPT = select(2, ...).ToolKept   -- ForeverTools.lua: is this bag copy the one kept (nil on retail)

local REAGENT_TO_PROF = {}
for prof, subs in pairs(PROF_REAGENT_MAP) do
    for _, sub in ipairs(subs) do
        REAGENT_TO_PROF[sub] = REAGENT_TO_PROF[sub] or {}
        REAGENT_TO_PROF[sub][prof] = true
    end
end

-- Player-profession cache (60s TTL so we don't re-query every bag scan).
local _playerProfCache, _playerProfCacheAt = nil, 0

local function GetPlayerProfs()
    local now = GetTime()
    if _playerProfCache and (now - _playerProfCacheAt) < 60 then
        return _playerProfCache
    end
    local profs = {}
    -- all of them: on WoW Forever First Aid comes after cooking (2026-11-09)
    local list = { GetProfessions() }
    for i = 1, 8 do   -- not ipairs: missing professions are nil holes
        local profID = list[i]
        if profID then
            local ok, name = pcall(GetProfessionInfo, profID)
            if ok and name then profs[name] = true end
        end
    end
    _playerProfCache = profs
    _playerProfCacheAt = now
    return profs
end

-- Profitability check — is AH value high enough to cover posting + earn meaningful profit?
local TRASH_PROFIT_MULTIPLIER = 3   -- total must exceed posting cost × 3

-- User-configurable minimum total value floor (persisted in VoidUIAuctionDB.config.Auction.trashMinFloorGold)
local TRASH_MIN_FLOOR_DEFAULT_GOLD = 5

local function GetTrashFloorCopper()
    local cfg = VoidUI and VoidUI.GetModuleConfig and VoidUI:GetModuleConfig("Auction") or nil
    local g = (cfg and cfg.trashMinFloorGold) or TRASH_MIN_FLOOR_DEFAULT_GOLD
    return math.max(0, math.floor(g)) * 10000
end

local function SetTrashFloorGold(gold)
    gold = tonumber(gold) or TRASH_MIN_FLOOR_DEFAULT_GOLD
    gold = math.max(0, math.floor(gold))
    VoidUIAuctionDB = VoidUIAuctionDB or {}
    VoidUIAuctionDB.config = VoidUIAuctionDB.config or {}
    VoidUIAuctionDB.config.Auction = VoidUIAuctionDB.config.Auction or {}
    VoidUIAuctionDB.config.Auction.trashMinFloorGold = gold
end

local function GetPostingCost(itemID, quantity)
    quantity = quantity or 1
    if C_AuctionHouse and C_AuctionHouse.CalculateCommodityDeposit then
        local ok, deposit = pcall(C_AuctionHouse.CalculateCommodityDeposit, itemID, 2, quantity)
        if ok and deposit and deposit > 0 then return deposit end
    end
    local sellPrice = select(11, C_Item.GetItemInfo(itemID)) or 0
    return math.max(100, math.floor(sellPrice * quantity * 0.15))
end

local function IsProfitableOnAH(itemID, quantity, vendorSellPrice)
    local ahPrice = AH and AH.GetPrice and AH:GetPrice(itemID) or nil
    if not ahPrice then return false end
    local q = quantity or 1
    local total = ahPrice * q
    if total < GetTrashFloorCopper() then return false end
    local cost = GetPostingCost(itemID, q)
    if total < cost * TRASH_PROFIT_MULTIPLIER then return false end
    return true
end
local UpdateShoppingList
local LoadShoppingList
local ResolveAndAddItem
local AddShoppingEntry
local RemoveShoppingEntry
local StartShoppingListScan
local OnShoppingSearchResult
local ScanTrashItems
local trashScanState = nil  -- { pending = {[itemID]=true}, total = N, done = 0, started = time }
local FireShoppingAlert
local CheckShoppingScanComplete
local BrowseRowOnClick
local PopulateBuyRow
local ShowConfirmBar
local HideConfirmBar
local ApplySellLivePrice
local UpdateSellBreakdown
-- Price lookups read result #1 as the lowest. Commodities come back price-sorted
-- anyway; items (gear) do NOT unless asked, so an unsorted query priced gear wrong.
local PRICE_SORT = {{ sortOrder = Enum.AuctionHouseSortOrder.Price, reverseSort = false }}
-- "AH prices must be in silver increments" (Blizzard_AuctionHouseSellFrame).
-- A price with copper in it is silently dropped by the server -- for single
-- items as well as commodities -- and a % undercut nearly always makes copper.
-- WoW Forever takes copper prices for COMMODITIES (stackables; most of its market is
-- under 1s), so there a commodity is only floored to whole copper. Single items
-- ("Item" listings: gear, the big catfish) still need whole silver on Forever: a copper
-- buyout fails with "Internal auction error", and none of the 140k item auctions in
-- Forever's AH data (2026-11-06) has copper in its price.
local function CopperAllowed()
    return C_AuctionHouse.SupportsCopperValues and C_AuctionHouse.SupportsCopperValues() and true or false
end
local function ToSilver(copper, isItem)
    if CopperAllowed() and not isItem then return math.max(1, math.floor(copper)) end
    return math.max(100, math.floor(copper / 100) * 100)
end
-- Market price -> the price we'd post at: the % undercut (0% = match), or the
-- legacy flat copper undercut, then rounded to what the AH accepts (isItem: a
-- single-item listing, whole silver everywhere).
local function UndercutPrice(price, cfg, isItem)
    cfg = cfg or VoidUI:GetModuleConfig("Auction")
    local pct = tonumber(cfg.undercutPercent)
    if isItem and CopperAllowed() and pct and pct >= 0 then
        -- Forever single items: whole silver, rounded UP, but never above the lowest
        -- listing. Rounding down turned "1% under 19s" into 18s (4% less, a lot at low
        -- level); this ties the lowest seller instead, and a bigger item that lands on
        -- whole silver still undercuts.
        -- to whole copper first: 1000 * 0.3 is 300.00000000000006, which would ceil to 4s
        local target = math.floor(price * (1 - pct / 100) + 0.5)
        local up = math.ceil(target / 100) * 100
        local cap = math.floor(price / 100) * 100
        return math.max(100, math.min(up, cap))
    end
    if pct and pct >= 0 then return ToSilver(price * (1 - pct / 100), isItem) end
    local flat = cfg.undercutCopper or 100
    if CopperAllowed() and not isItem and flat >= price then flat = 1 end   -- 1s off an 8c stack = 1c
    return ToSilver(price - flat, isItem)
end
-- Is the bag slot a single-item listing (not a commodity)? Unknown (data not loaded) counts
-- as a commodity here; the post itself checks again before sending.
local function IsItemListing(bag, slot)
    if not (bag and slot and ItemLocation and C_AuctionHouse.GetItemCommodityStatus) then return false end
    local ok, status = pcall(C_AuctionHouse.GetItemCommodityStatus, ItemLocation:CreateFromBagAndSlot(bag, slot))
    return ok and status == Enum.ItemCommodityStatus.Item
end

local function BuildTreeFlatList()
    wipe(treeFlatList)
    for catIndex, cat in ipairs(AH_CATEGORIES) do
        treeFlatList[#treeFlatList + 1] = {
            type = "category",
            catIndex = catIndex,
            classID = cat.classID,
            name = cat.name,
        }
        if expandedCategories[catIndex] then
            -- "All <Category>" entry
            treeFlatList[#treeFlatList + 1] = {
                type = "sub",
                catIndex = catIndex,
                subIndex = 0,
                classID = cat.classID,
                subClassID = nil,
                name = "All " .. cat.name,
            }
            for subIndex, sub in ipairs(cat.subClasses) do
                treeFlatList[#treeFlatList + 1] = {
                    type = "sub",
                    catIndex = catIndex,
                    subIndex = subIndex,
                    classID = cat.classID,
                    subClassID = sub.subClassID,
                    name = sub.name,
                }
            end
        end
    end
end

-- Single shared click handler — reads entry from row._treeEntry, zero closures
local function TreeRowOnClick(self)
    local entry = self._treeEntry
    if not entry then return end
    if entry.type == "category" then
        if expandedCategories[entry.catIndex] then
            expandedCategories[entry.catIndex] = nil
        else
            expandedCategories[entry.catIndex] = true
        end
        BuildTreeFlatList()
        -- Clamp scroll so we don't overrun the shorter/longer list
        local maxOffset = math.max(#treeFlatList - BROWSE_VISIBLE, 0)
        browseOffset = math.min(browseOffset, maxOffset)
        RefreshBrowseRows()
    else
        selectedClassID = entry.classID
        selectedSubClassID = entry.subClassID
        browseView = BROWSE_VIEW_RESULTS
        browseOffset = 0
        SendCategoryBrowseQuery()
        RefreshBrowseRows()
    end
end

local function PopulateTreeRow(row, entry, visualIndex)
    if not entry then row:Hide() return end
    if row._upArrow then row._upArrow:Hide() end
    row._itemID = nil
    row._treeEntry = entry
    row._icon:SetTexture(nil)
    row._qty:SetText("")
    row._price:SetText("")
    row._market:SetText("")
    row._deal:SetText("")
    row._extra:SetText("")
    if row._ilvl then row._ilvl:SetText("") end

    local even = (visualIndex % 2 == 0)
    local bgVal = even and 0.14 or 0.10
    row._bgR, row._bgG, row._bgB, row._bgA = bgVal, bgVal, bgVal, 0.9
    row._bg:SetColorTexture(bgVal, bgVal, bgVal, 0.9)

    if entry.type == "category" then
        local prefix = expandedCategories[entry.catIndex] and "[-] " or "[+] "
        row._name:SetText("|cffffffff" .. prefix .. entry.name .. "|r")
        row._name:SetWidth(750)
    else
        row._name:SetText((entry.subIndex == 0 and "|cff00ffff" or "|cffcccccc") .. "      " .. entry.name .. "|r")
        row._name:SetWidth(700)
        row._extra:SetText("|cff666666>|r")
    end

    row:SetScript("OnClick", TreeRowOnClick)
    row:Show()
end


----------------------------------------------------------------------
-- Helpers
----------------------------------------------------------------------
local function StripColor(text)
    if not text then return "" end
    return text:gsub("|c%x%x%x%x%x%x%x%x", ""):gsub("|r", "")
end

local function CreateButton(parent, width, height, text, onClick)
    local btn = CreateFrame("Button", nil, parent)
    btn:SetSize(width, height)

    local bg = btn:CreateTexture(nil, "BACKGROUND")
    bg:SetAllPoints()
    bg:SetColorTexture(0.15, 0.15, 0.15, 1)
    btn._bg = bg

    local fs = btn:CreateFontString(nil, "OVERLAY")
    VoidUI:SetFont(fs, 10, "")
    fs:SetPoint("CENTER")
    fs:SetText(text)
    btn._text = fs

    btn:SetScript("OnClick", onClick)
    btn:SetScript("OnEnter", function() bg:SetColorTexture(0.25, 0.25, 0.25, 1) end)
    btn:SetScript("OnLeave", function() bg:SetColorTexture(0.15, 0.15, 0.15, 1) end)

    return btn
end

local function CreateEditBox(parent, width, height, placeholder)
    local box = CreateFrame("EditBox", nil, parent, "BackdropTemplate")
    box:SetSize(width, height)
    box:SetAutoFocus(false)
    box:SetBackdrop({
        bgFile = VoidUI.media.flat,
        edgeFile = VoidUI.media.flat,
        edgeSize = VoidPX(),
    })
    box:SetBackdropColor(0.08, 0.08, 0.08, 1)
    box:SetBackdropBorderColor(0.2, 0.2, 0.2, 1)
    VoidUI:SetFont(box, 10, "")
    box:SetTextInsets(6, 6, 0, 0)

    if placeholder then
        local ph = box:CreateFontString(nil, "OVERLAY")
        VoidUI:SetFont(ph, 10, "")
        ph:SetPoint("LEFT", 6, 0)
        ph:SetText("|cff555555" .. placeholder .. "|r")
        box._placeholder = ph
        box:SetScript("OnTextChanged", function(self)
            if self:GetText() == "" then
                ph:Show()
            else
                ph:Hide()
            end
        end)
    end

    box:SetScript("OnEscapePressed", function(self) self:ClearFocus() end)
    return box
end

----------------------------------------------------------------------
-- Scroll list helper
----------------------------------------------------------------------
local function CreateScrollList(parent, rowCount, rowHeight, createRowFunc, updateRowFunc)
    local container = CreateFrame("Frame", nil, parent)
    container:SetPoint("TOPLEFT", 10, -40)
    container:SetPoint("BOTTOMRIGHT", -10, 36)

    local scrollFrame = CreateFrame("ScrollFrame", nil, container, "UIPanelScrollFrameTemplate")
    -- UIPanelScrollFrameTemplate hangs its bar OUTSIDE the frame on the right;
    -- inset so the bar sits inside the panel instead of past its edge.
    scrollFrame:SetPoint("TOPLEFT")
    scrollFrame:SetPoint("BOTTOMRIGHT", -22, 0)

    local scrollChild = CreateFrame("Frame", nil, scrollFrame)
    scrollChild:SetWidth(container:GetWidth() or LIST_WIDTH)
    scrollChild:SetHeight(1)  -- adjusted dynamically
    scrollFrame:SetScrollChild(scrollChild)

    -- Style scrollbar
    local sb = scrollFrame.ScrollBar
    if sb then
        sb:ClearAllPoints()
        sb:SetPoint("TOPRIGHT", container, "TOPRIGHT", -2, -18)
        sb:SetPoint("BOTTOMRIGHT", container, "BOTTOMRIGHT", -2, 18)
    end

    -- Create rows
    local rows = {}
    for i = 1, rowCount do
        local row = createRowFunc(scrollChild, i)
        row:SetSize(LIST_WIDTH - 20, rowHeight)
        row:SetPoint("TOPLEFT", scrollChild, "TOPLEFT", 0, -(i - 1) * rowHeight)
        rows[i] = row
    end

    container._rows = rows
    container._scrollChild = scrollChild
    container._updateRow = updateRowFunc
    container._data = {}

    function container:SetData(data)
        self._data = data
        local childHeight = #data * rowHeight
        self._scrollChild:SetHeight(math.max(childHeight, 1))
        self:Refresh()
    end

    function container:Refresh()
        for i, row in ipairs(self._rows) do
            if self._data[i] then
                self._updateRow(row, self._data[i], i)
                row:Show()
            else
                row:Hide()
            end
        end
    end

    return container
end

----------------------------------------------------------------------
-- Build: Row template for item lists
----------------------------------------------------------------------
-- List rows: the item tooltip goes BESIDE the Auction House window, never over the list, and
-- the "Equipped" comparisons stack under it in the same column (the user, 2026-11-12: "see
-- how the tooltips are covering what im trying to look at"). Done by the shared VoidTip.lua
-- since 2026-11-29: VoidAH's own older copy of it moved the comparisons only on the next
-- frame, so a tooltip rebuilt under the cursor flashed them over the window for one frame
-- (caught in VoidBags at 100 frames a second).
function AH.ListTooltip(row)
    VoidTip.Place(row, _G.VoidUI_AuctionPanel)
end

local function CreateItemRow(parent, index)
    local row = CreateFrame("Button", nil, parent)

    local evenRow = (index % 2 == 0)
    local bgR = evenRow and 0.14 or 0.10
    local bgG = bgR
    local bgB = bgR
    local bgA = 0.9

    local bg = row:CreateTexture(nil, "BACKGROUND")
    bg:SetAllPoints()
    bg:SetColorTexture(bgR, bgG, bgB, bgA)
    row._bg = bg
    row._bgR, row._bgG, row._bgB, row._bgA = bgR, bgG, bgB, bgA

    row:SetScript("OnEnter", function(self)
        bg:SetColorTexture(0.20, 0.20, 0.28, 1)
        if self._itemID then
            AH.ListTooltip(self)
            -- Use SetItemKey for AH items so tooltip shows scaled ilvl/stats
            if self._itemKey and self._itemKey.itemLevel and self._itemKey.itemLevel > 0 then
                GameTooltip:SetItemKey(self._itemKey.itemID, self._itemKey.itemLevel, self._itemKey.itemSuffix or 0)
            else
                GameTooltip:SetItemByID(self._itemID)
            end
            -- WoW Forever: the AH's item-group tooltip has no "Requires Level" line, and equipping goes by it, not the
            -- item level (seen 2026-11-21 at Booty Bay: Assassination Blade, item level 57, requires 52). Say it:
            -- green when you can wear it, red when you can't.
            if (select(4, GetBuildInfo()) or 0) < 100000 and AH.RequiredLevel
                    and C_Item.IsEquippableItem and C_Item.IsEquippableItem(self._itemID) then
                local req, me = AH.RequiredLevel(self._itemID), UnitLevel("player") or 0
                if req then
                    local okLvl = me >= req
                    GameTooltip:AddLine(("Requires level %d%s"):format(req, okLvl and "" or (" (you're %d)"):format(me)),
                        okLvl and 0.25 or 1, okLvl and 1 or 0.25, 0.25)
                end
            end
            GameTooltip:Show()
        end
    end)
    row:SetScript("OnLeave", function(self)
        bg:SetColorTexture(self._bgR, self._bgG, self._bgB, self._bgA)
        GameTooltip:Hide()
    end)

    -- Icon
    local icon = row:CreateTexture(nil, "ARTWORK")
    icon:SetSize(20, 20)
    icon:SetPoint("LEFT", 4, 0)
    icon:SetTexCoord(0.08, 0.92, 0.08, 0.92)
    row._icon = icon
    -- green "upgrade" arrow on the icon (Browse results only; hidden in other views)
    local up = row:CreateTexture(nil, "OVERLAY")
    up:SetAtlas("bags-greenarrow")
    up:SetSize(14, 14)
    up:SetPoint("BOTTOMRIGHT", icon, "BOTTOMRIGHT", 4, -3)
    up:Hide()
    row._upArrow = up

    -- Name
    local name = row:CreateFontString(nil, "OVERLAY")
    VoidUI:SetFont(name, 10, "")
    name:SetTextColor(1, 1, 1)
    name:SetPoint("LEFT", icon, "RIGHT", 6, 0)
    name:SetWidth(220)
    name:SetJustifyH("LEFT")
    name:SetWordWrap(false)
    row._name = name

    -- Item Level
    local ilvl = row:CreateFontString(nil, "OVERLAY")
    VoidUI:SetFont(ilvl, 10, "")
    ilvl:SetTextColor(0.9, 0.8, 0.5)
    ilvl:SetPoint("LEFT", row, "LEFT", 230, 0)
    ilvl:SetWidth(40)
    ilvl:SetJustifyH("CENTER")
    row._ilvl = ilvl

    -- Quantity
    local qty = row:CreateFontString(nil, "OVERLAY")
    VoidUI:SetFont(qty, 10, "")
    qty:SetTextColor(0.9, 0.9, 0.9)
    qty:SetPoint("LEFT", row, "LEFT", 275, 0)
    qty:SetWidth(40)
    qty:SetJustifyH("CENTER")
    row._qty = qty

    -- Price
    local price = row:CreateFontString(nil, "OVERLAY")
    VoidUI:SetFont(price, 10, "")
    price:SetTextColor(1, 1, 1)
    price:SetPoint("LEFT", row, "LEFT", 320, 0)
    price:SetWidth(140)
    price:SetJustifyH("RIGHT")
    row._price = price

    -- Market comparison
    local market = row:CreateFontString(nil, "OVERLAY")
    VoidUI:SetFont(market, 10, "")
    market:SetTextColor(0.7, 0.7, 0.7)
    market:SetPoint("LEFT", row, "LEFT", 470, 0)
    market:SetWidth(120)
    market:SetJustifyH("RIGHT")
    row._market = market

    -- Deal %
    local deal = row:CreateFontString(nil, "OVERLAY")
    VoidUI:SetFont(deal, 10, "")
    deal:SetTextColor(1, 1, 1)
    deal:SetPoint("LEFT", row, "LEFT", 600, 0)
    deal:SetWidth(60)
    deal:SetJustifyH("CENTER")
    row._deal = deal

    -- Extra (time left, action, etc.)
    local extra = row:CreateFontString(nil, "OVERLAY")
    VoidUI:SetFont(extra, 10, "")
    extra:SetTextColor(1, 1, 1)
    extra:SetPoint("LEFT", row, "LEFT", 670, 0)
    extra:SetWidth(100)
    extra:SetJustifyH("CENTER")
    row._extra = extra

    return row
end

----------------------------------------------------------------------
-- Build Panel
----------------------------------------------------------------------
local function CreatePanel()
    if panel then return panel end

    panel = CreateFrame("Frame", "VoidUI_AuctionPanel", UIParent, "BackdropTemplate")
    panel:SetSize(PANEL_W, PANEL_H)
    panel:SetPoint("CENTER")
    panel:SetFrameStrata("HIGH")
    panel:SetFrameLevel(50)
    panel:EnableMouse(true)
    panel:SetMovable(true)
    panel:SetClampedToScreen(true)
    local P = VoidUI.palette
    local aR, aG, aB = P.accent[1], P.accent[2], P.accent[3]
    VoidUI:CreateBackdrop(panel, 0.08, 0.08, 0.10, 0.97)
    panel:SetBackdropBorderColor(aR, aG, aB, 0.4)
    VoidUI:CreateShadow(panel)
    panel:Hide()

    -- Title bar
    local titleBar = CreateFrame("Frame", nil, panel)
    titleBar:SetPoint("TOPLEFT", 0, 0)
    titleBar:SetPoint("TOPRIGHT", 0, 0)
    titleBar:SetHeight(30)
    titleBar:EnableMouse(true)
    titleBar:RegisterForDrag("LeftButton")
    titleBar:SetScript("OnDragStart", function() panel:StartMoving() end)
    titleBar:SetScript("OnDragStop", function() panel:StopMovingOrSizing() end)
    ns.Move(panel, { db = function() return VoidUIAuctionDB end, key = "auction", handle = titleBar })   -- drag + kept after a restart (VoidMove.lua)

    local titleBg = titleBar:CreateTexture(nil, "BACKGROUND")
    titleBg:SetAllPoints()
    titleBg:SetColorTexture(0.06, 0.06, 0.08, 1)

    local title = titleBar:CreateFontString(nil, "OVERLAY")
    title:SetFont(STANDARD_TEXT_FONT, 14, "")
    title:SetTextColor(aR, aG, aB)
    title:SetPoint("CENTER")
    title:SetText("Auction House")

    -- Close button
    local closeBtn = CreateFrame("Button", nil, titleBar)
    closeBtn:SetSize(20, 20)
    closeBtn:SetPoint("RIGHT", titleBar, "RIGHT", -6, 0)
    closeBtn:SetFrameLevel(titleBar:GetFrameLevel() + 5)
    local closeTxt = closeBtn:CreateFontString(nil, "OVERLAY")
    closeTxt:SetFont(STANDARD_TEXT_FONT, 16, "")
    closeTxt:SetTextColor(0.8, 0.2, 0.2)
    closeTxt:SetText("X")
    closeTxt:SetAllPoints()
    closeBtn:SetScript("OnClick", function() panel:Hide() end)
    closeBtn:SetScript("OnEnter", function() closeTxt:SetTextColor(1, 0.3, 0.3) end)
    closeBtn:SetScript("OnLeave", function() closeTxt:SetTextColor(0.8, 0.2, 0.2) end)

    -- Tab buttons (below title bar)
    tabButtons = {}
    tabFrames = {}
    local tabW = math.floor(PANEL_W / #TAB_NAMES)
    for i, name in ipairs(TAB_NAMES) do
        local btn = CreateFrame("Button", nil, panel, "BackdropTemplate")
        btn:SetSize(tabW, 26)
        btn:SetPoint("TOPLEFT", panel, "TOPLEFT", (i - 1) * tabW, -30)
        btn:SetBackdrop({ bgFile = "Interface\\Buttons\\WHITE8X8", edgeFile = "Interface\\Buttons\\WHITE8X8", edgeSize = VoidPX() })
        btn:SetBackdropColor(0.06, 0.06, 0.08, 1)
        btn:SetBackdropBorderColor(0.2, 0.2, 0.22, 1)

        local lbl = btn:CreateFontString(nil, "OVERLAY")
        lbl:SetFont(STANDARD_TEXT_FONT, 11, "")
        lbl:SetPoint("CENTER")
        lbl:SetText(name)
        lbl:SetTextColor(P.textDim[1], P.textDim[2], P.textDim[3])
        btn._label = lbl
        btn._bg = nil  -- removed, using backdrop now
        btn._text = lbl -- alias for SetActiveTab compat

        btn:SetScript("OnClick", function() SetActiveTab(i) end)
        btn:SetScript("OnEnter", function(self)
            if activeTab ~= i then self:SetBackdropColor(0.1, 0.1, 0.12, 1) end
        end)
        btn:SetScript("OnLeave", function(self)
            if activeTab ~= i then self:SetBackdropColor(0.06, 0.06, 0.08, 1) end
        end)

        tabButtons[i] = btn

        -- Content frame for this tab
        local content = CreateFrame("Frame", nil, panel)
        content:SetPoint("TOPLEFT", panel, "TOPLEFT", 0, -56)
        content:SetPoint("BOTTOMRIGHT", panel, "BOTTOMRIGHT", 0, 28)
        content:Hide()
        tabFrames[i] = content
    end

    -- Status bar at bottom
    statusBar = CreateFrame("Frame", nil, panel, "BackdropTemplate")
    statusBar:SetPoint("BOTTOMLEFT", 0, 0)
    statusBar:SetPoint("BOTTOMRIGHT", 0, 0)
    statusBar:SetHeight(28)

    local sbBg = statusBar:CreateTexture(nil, "BACKGROUND")
    sbBg:SetAllPoints()
    sbBg:SetColorTexture(0.06, 0.06, 0.06, 1)

    statusBar._throttle = statusBar:CreateFontString(nil, "OVERLAY")
    VoidUI:SetFont(statusBar._throttle, 9, "")
    statusBar._throttle:SetPoint("LEFT", 10, 0)
    statusBar._throttle:SetText("|cff888888Throttle: Ready|r")

    statusBar._scanInfo = statusBar:CreateFontString(nil, "OVERLAY")
    VoidUI:SetFont(statusBar._scanInfo, 9, "")
    statusBar._scanInfo:SetPoint("CENTER", 0, 0)

    statusBar._profit = statusBar:CreateFontString(nil, "OVERLAY")
    VoidUI:SetFont(statusBar._profit, 9, "")
    statusBar._profit:SetPoint("RIGHT", -10, 0)

    -- Build individual tabs
    if VoidSpy and VoidSpy.Log then
        VoidSpy:Log("VoidAH", "building %d tabs, ProfPlans=%s",
            #TAB_NAMES, tostring(VoidProf and VoidProf.Planner and #VoidProf.Planner:List() or "nil"))
    end
    BuildBrowseTab(tabFrames[1])
    BuildSellTab(tabFrames[2])
    BuildMyAuctionsTab(tabFrames[3])
    BuildDealsTab(tabFrames[4])
    BuildScanTab(tabFrames[5])
    local _ok, _err = pcall(BuildProfessionsTab, tabFrames[6])
    if not _ok then
        print("|cffff5050VoidAH:|r BuildProfessionsTab error: " .. tostring(_err))
    end

    -- When our panel hides, close the AH connection properly
    panel:SetScript("OnHide", function()
        if AH.ahOpen then
            C_AuctionHouse.CloseAuctionHouse()
        end
    end)

    -- Escape to close
    tinsert(UISpecialFrames, "VoidUI_AuctionPanel")

    return panel
end

----------------------------------------------------------------------
-- Tab Switching
----------------------------------------------------------------------
function SetActiveTab(index)
    activeTab = index
    local P = VoidUI.palette
    local aR, aG, aB = P.accent[1], P.accent[2], P.accent[3]
    for i, frame in ipairs(tabFrames) do
        local btn = tabButtons[i]
        local sel = (i == index)
        if sel then
            frame:Show()
        else
            frame:Hide()
        end
        btn:SetBackdropColor(sel and 0.12 or 0.06, sel and 0.12 or 0.06, sel and 0.14 or 0.08, 1)
        btn:SetBackdropBorderColor(
            sel and aR or 0.2, sel and aG or 0.2, sel and aB or 0.22, sel and 0.6 or 1
        )
        btn._label:SetTextColor(
            sel and aR or P.textDim[1], sel and aG or P.textDim[2], sel and aB or P.textDim[3]
        )
    end
    -- Refresh visible rows when switching to Browse tab
    if index == 1 then
        RefreshBrowseRows()
    end
    -- Refresh bag grid when switching to Sell tab
    if index == 2 then
        BuildSellableBagItems()
        RefreshSellItemList()
    end
    -- Auto-query owned auctions when switching to My Auctions tab
    if index == 3 then
        AH:QueryOwnedAuctions()
    end
end

----------------------------------------------------------------------
-- Status Bar Update
----------------------------------------------------------------------
local function UpdateStatusBar()
    if not statusBar then return end

    -- Throttle
    local qSize = AH:GetThrottleQueueSize()
    if qSize > 0 then
        statusBar._throttle:SetText("|cffffaa00Throttle: " .. qSize .. " queued|r")
    else
        statusBar._throttle:SetText("|cff888888Throttle: Ready|r")
    end

    -- Scan info
    local lastFull = AH:GetLastFullScan()
    local lastBrowse = AH:GetLastBrowseScan()
    -- "5m ago" / "3h ago" / "161d ago" (VoidUI:FormatTime only does minutes,
    -- so an old scan read "232276m 56s").
    local function Age(sec)
        if sec < 3600 then return math.floor(sec / 60) .. "m ago" end
        if sec < 86400 then return math.floor(sec / 3600) .. "h ago" end
        return math.floor(sec / 86400) .. "d ago"
    end
    local fullAge = lastFull > 0 and Age(time() - lastFull) or "never"
    local browseAge = lastBrowse > 0 and Age(time() - lastBrowse) or "never"
    statusBar._scanInfo:SetText("|cff888888Full: " .. fullAge .. " | Browse: " .. browseAge .. " | DB: " .. AH:GetDBStats() .. " items|r")

    -- Profit
    local profit = AH.sessionProfit
    if AH.ahOpen then
        profit = GetMoney() - AH.sessionStartGold
    end
    if profit ~= 0 then
        local color = profit > 0 and "|cff00ff00+" or "|cffff4444"
        statusBar._profit:SetText("Session: " .. color .. VoidUI:FormatMoney(math.abs(profit)) .. "|r")
    else
        statusBar._profit:SetText("|cff888888Session: 0g|r")
    end
end

----------------------------------------------------------------------
-- "Current expansion only". ON by default: an older expansion's enchant/gem/
-- consumable won't work on current-season gear, and buying one by mistake is
-- wasted gold. Toggle on the Browse tab.
--
-- Filtered CLIENT-SIDE on GetItemInfo's expansionID (15th return). Blizzard's
-- own Enum.AuctionHouseFilter.CurrentExpansionOnly returned ZERO results for
-- Item Enhancement > Finger on 12.1.5 (tested 2026-10-19) even though Midnight
-- ring enchants were listed -- while expansionID was right (Amani Mastery = 11,
-- older ring enchants 5-8).
----------------------------------------------------------------------
-- Below max level the filter is off whatever the checkbox says: a leveling character
-- (often in Chromie Time) needs older-expansion gear, and with "Usable only" on the two
-- filters left nothing (a level-58 rogue got zero daggers, 2026-10-24).
local function IsLeveling()
    local maxLvl = GetMaxLevelForPlayerExpansion and GetMaxLevelForPlayerExpansion()
    return maxLvl and (UnitLevel("player") or 0) < maxLvl
end

local function CurrentExpansionOnly()
    -- WoW Forever: every item is Classic (expansion 0), so at the level-60 cap this would hide
    -- everything; it means nothing there (Forever audit, 2026-11-09)
    if (select(4, GetBuildInfo()) or 0) < 100000 then return false end
    if IsLeveling() then return false end
    return not (VoidUIAuctionDB and VoidUIAuctionDB.currentExpansionOnly == false)
end

-- "Usable only" (Browse tab checkbox, off by default): hide items your character can't
-- use (class/armor/weapon type, required level). Filtered CLIENT-SIDE in
-- UpdateBrowseResults -- Blizzard's server-side Enum.AuctionHouseFilter.UsableOnly
-- returned nothing at all (level-58 rogue, Weapons > Daggers, 2026-10-24), the same
-- way its CurrentExpansionOnly filter did.
local function UsableOnly()
    return VoidUIAuctionDB and VoidUIAuctionDB.usableOnly == true
end

-- Items whose data wasn't loaded when a client-side filter ran (expansion, stat, usable):
-- re-filtered when it loads (ITEM_DATA_LOAD_RESULT).
local expansionPending = {}

local function AuctionDB()
    VoidUIAuctionDB = VoidUIAuctionDB or {}
    return VoidUIAuctionDB
end

-- Item quality filters. Blizzard's search treats the quality flags as filters too and
-- its own default turns ALL of them on: a query that sends some other flag (Usable,
-- Upgrades...) without the qualities matches nothing -- that's why UsableOnly and
-- CurrentExpansionOnly looked broken before (2026-10-24). So qualities always go out.
local QUALITY_FILTERS = {
    { key = "PoorQuality", q = 0 }, { key = "CommonQuality", q = 1 }, { key = "UncommonQuality", q = 2 },
    { key = "RareQuality", q = 3 }, { key = "EpicQuality", q = 4 }, { key = "LegendaryQuality", q = 5 },
    { key = "ArtifactQuality", q = 6 },
}
local function QualityOn(key)
    local off = VoidUIAuctionDB and VoidUIAuctionDB.qualityOff
    return not (off and off[key])
end

-- Server-side filters (Blizzard does these): qualities + Upgrades / Uncollected.
-- Usable, expansion, primary stat and price are filtered here (UpdateBrowseResults).
local function BrowseFilters()
    local out, E = {}, Enum.AuctionHouseFilter
    if not E then return out end
    for _, qf in ipairs(QUALITY_FILTERS) do
        if E[qf.key] and QualityOn(qf.key) then out[#out + 1] = E[qf.key] end
    end
    local db = VoidUIAuctionDB or {}
    if db.upgradesOnly and E.UpgradesOnly then out[#out + 1] = E.UpgradesOnly end
    if db.uncollectedOnly and E.UncollectedOnly then out[#out + 1] = E.UncollectedOnly end
    return out
end

-- Primary-stat filter: "any" | "spec" | "AGI" | "STR" | "INT".
local STAT_WORD = { AGI = "AGILITY", STR = "STRENGTH", INT = "INTELLECT" }
local STAT_NAMES = { AGI = "Agility", STR = "Strength", INT = "Intellect" }
local SPEC_PRIMARY = { [1] = "STR", [2] = "AGI", [4] = "INT" }   -- GetSpecializationInfo's primaryStat
-- Current spec: (specID, primaryStat) from GetSpecializationInfo.
local function SpecInfo()
    local CS = C_SpecializationInfo
    local getSpec = (CS and CS.GetSpecialization) or GetSpecialization
    local getInfo = (CS and CS.GetSpecializationInfo) or GetSpecializationInfo
    local i = getSpec and getSpec()
    if not (i and getInfo) then return nil end
    local id, _, _, _, _, primary = getInfo(i)
    return id, primary
end
-- WoW Forever has no specs: its spec stub reports Intellect for every class (seen on a
-- rogue, 2026-11-04), so go by class there. Hybrids (Paladin, Druid, Shaman) get nil = Any.
local IS_FOREVER = (select(4, GetBuildInfo()) or 0) < 100000
local CLASS_PRIMARY = { WARRIOR = "STR", DEATHKNIGHT = "STR", ROGUE = "AGI", HUNTER = "AGI",
    DEMONHUNTER = "AGI", MAGE = "INT", PRIEST = "INT", WARLOCK = "INT", EVOKER = "INT" }
local function SpecStat()
    if IS_FOREVER then return CLASS_PRIMARY[select(2, UnitClass("player"))] end
    local _, primary = SpecInfo()
    return SPEC_PRIMARY[primary]
end
local function WantedStat()
    local s = VoidUIAuctionDB and VoidUIAuctionDB.statFilter or "any"
    if s == "spec" then return SpecStat() end
    if STAT_WORD[s] then return s end
end

-- Does an item carry a primary stat other than `want`? Items with no primary stat
-- (rings, necks, most trinkets) never count as wrong. nil = item data not loaded yet.
-- An item's stat table (C_Item.GetItemStats keys), {} if it has none, nil if its data
-- isn't loaded yet.
local function ItemStats(itemID, itemKey)
    local _, link = C_Item.GetItemInfo(itemID)
    if not link then return nil end
    local stats
    -- random-suffix items ("of the ..."): their stats come from the suffix, so ask for that variant
    local suffix = itemKey and itemKey.itemSuffix
    if suffix and suffix ~= 0 and C_Item.GetItemStats then
        stats = C_Item.GetItemStats(("item:%d:0:0:0:0:0:%d"):format(itemID, suffix))
    end
    return stats or (C_Item.GetItemStats and C_Item.GetItemStats(link)) or {}
end

local function HasOtherPrimary(itemID, want, itemKey)
    local stats = ItemStats(itemID, itemKey)
    if not stats then return nil end
    local anyPrimary, hasWanted = false, false
    for key in pairs(stats) do
        for code, word in pairs(STAT_WORD) do
            if key:find(word, 1, true) and not key:find("RATING", 1, true) then
                anyPrimary = true
                if code == want then hasWanted = true end
            end
        end
    end
    return anyPrimary and not hasWanted
end

-- true = hide (stat filter on and the item is for another primary stat)
local function IsWrongStat(itemID, itemKey)
    local want = WantedStat()
    if not want then return false end
    local other = HasOtherPrimary(itemID, want, itemKey)
    if other == nil then
        expansionPending[itemID] = true
        if C_Item.RequestLoadItemDataByID then C_Item.RequestLoadItemDataByID(itemID) end
        return false
    end
    return other
end

-- true = hide (cheapest listing above the max price in gold)
local function OverPrice(minPrice)
    local g = VoidUIAuctionDB and VoidUIAuctionDB.maxPriceG
    return g and g > 0 and type(minPrice) == "number" and minPrice > g * 10000 or false
end

local function ActiveFilterCount()
    local db, n = VoidUIAuctionDB or {}, 0
    if db.usableOnly then n = n + 1 end
    if db.upgradesOnly then n = n + 1 end
    if db.uncollectedOnly then n = n + 1 end
    if db.statFilter and db.statFilter ~= "any" then n = n + 1 end
    if db.maxPriceG then n = n + 1 end
    for _, qf in ipairs(QUALITY_FILTERS) do
        if not QualityOn(qf.key) then n = n + 1; break end
    end
    return n
end

-- Upgrade arrow: item level over what you wear in that slot (the lower of a pair for
-- rings, trinkets and one-handers). Only for gear this character can use now, with your
-- spec's primary stat (or none).
local INV_SLOTS = {
    INVTYPE_HEAD = { 1 }, INVTYPE_NECK = { 2 }, INVTYPE_SHOULDER = { 3 }, INVTYPE_CHEST = { 5 },
    INVTYPE_ROBE = { 5 }, INVTYPE_WAIST = { 6 }, INVTYPE_LEGS = { 7 }, INVTYPE_FEET = { 8 },
    INVTYPE_WRIST = { 9 }, INVTYPE_HAND = { 10 }, INVTYPE_FINGER = { 11, 12 }, INVTYPE_TRINKET = { 13, 14 },
    INVTYPE_CLOAK = { 15 }, INVTYPE_WEAPON = { 16, 17 }, INVTYPE_2HWEAPON = { 16 },
    INVTYPE_WEAPONMAINHAND = { 16 }, INVTYPE_WEAPONOFFHAND = { 17 }, INVTYPE_HOLDABLE = { 17 },
    INVTYPE_SHIELD = { 17 }, INVTYPE_RANGED = { 16 }, INVTYPE_RANGEDRIGHT = { 16 },
}
local function EquippedIlvl(slot)
    local link = GetInventoryItemLink("player", slot)
    if not link then return 0 end   -- empty slot: anything is an upgrade
    return (C_Item.GetDetailedItemLevelInfo(link)) or 0
end
local function UpgradeGain(itemID, ilvl, itemKey)
    if not ilvl or ilvl <= 0 then return nil end
    local equipLoc = select(4, C_Item.GetItemInfoInstant(itemID))
    local slots = equipLoc and INV_SLOTS[equipLoc]
    if not slots then return nil end
    local req = itemKey and C_AuctionHouse.GetItemKeyRequiredLevel and C_AuctionHouse.GetItemKeyRequiredLevel(itemKey)
    if type(req) == "number" and req > (UnitLevel("player") or 0) then return nil end
    if C_PlayerInfo and C_PlayerInfo.CanUseItem then
        local ok, can = pcall(C_PlayerInfo.CanUseItem, itemID)
        if ok and can == false then return nil end
    end
    local mine = SpecStat()
    if mine and HasOtherPrimary(itemID, mine, itemKey) then return nil end
    -- a one-hander only counts against the off hand if you can dual wield
    if equipLoc == "INVTYPE_WEAPON" and not (CanDualWield and CanDualWield()) then slots = { 16 } end
    local worst
    for _, s in ipairs(slots) do
        local e = EquippedIlvl(s)
        if not worst or e < worst then worst = e end
    end
    local gain = ilvl - (worst or 0)
    return gain > 0 and gain or nil
end

-- How good an upgrade is, from your spec's secondary stat priority (StatPriority.lua --
-- the stats the top Mythic+ players of your spec wear, Blizzard data):
--   "best" = every secondary stat on the item is one of your top two (green arrow)
--   "ok"   = it carries a weaker one, e.g. Versatility for Outlaw (orange arrow)
-- No data for your spec, or no secondaries / data not loaded yet: "best" (item level decides).
local SECONDARY_KEY = { CRIT = "CRIT_RATING", HASTE = "HASTE_RATING", MASTERY = "MASTERY_RATING", VERS = "VERSATILITY" }

-- The secondaries the row's own hover tooltip shows ("+57 Haste"), read from Blizzard's
-- tooltip data for that auction item key -- what you see is what's judged. The base item's
-- stats aren't enough: crafted gear has no fixed secondaries on the base item, and a
-- Haste/Versatility pair came out green (2026-10-24). Cached per item key; an empty read
-- (item data not loaded yet) isn't cached so it's tried again.
local statLabelPatterns
local tooltipSecCache = {}
local function TooltipSecondaries(itemKey)
    if not (itemKey and C_TooltipInfo and C_TooltipInfo.GetItemKey) then return nil end
    local ck = ("%d:%d:%d"):format(itemKey.itemID or 0, itemKey.itemLevel or 0, itemKey.itemSuffix or 0)
    if tooltipSecCache[ck] then return tooltipSecCache[ck] end
    if not statLabelPatterns then
        -- lowercased stat name -> code, from the game's own (localized) short and long names
        statLabelPatterns = {}
        for code, globals in pairs({
                CRIT = { "ITEM_MOD_CRIT_RATING_SHORT", "STAT_CRITICAL_STRIKE", "CRIT_ABBR" },
                HASTE = { "ITEM_MOD_HASTE_RATING_SHORT", "STAT_HASTE" },
                MASTERY = { "ITEM_MOD_MASTERY_RATING_SHORT", "STAT_MASTERY" },
                VERS = { "ITEM_MOD_VERSATILITY", "STAT_VERSATILITY" } }) do
            for _, g in ipairs(globals) do
                local label = _G[g]
                if type(label) == "string" and label ~= "" then statLabelPatterns[label:lower()] = code end
            end
        end
    end
    local req = C_AuctionHouse.GetItemKeyRequiredLevel and C_AuctionHouse.GetItemKeyRequiredLevel(itemKey)
    local ok, data = pcall(C_TooltipInfo.GetItemKey, itemKey.itemID, itemKey.itemLevel, itemKey.itemSuffix, req)
    if not (ok and type(data) == "table" and data.lines) then return nil end
    local found, any = {}, false
    for _, line in ipairs(data.lines) do
        local t = line.leftText
        if type(t) == "string" and not (issecretvalue and issecretvalue(t)) then
            t = t:gsub("|c%x%x%x%x%x%x%x%x", ""):gsub("|r", "")
            -- "+57 Haste", or a RANGE on auction rows: "+6-11 Critical Strike" (all ranges
            -- went grey before, 2026-10-24)
            local name = t:match("^%+%s*[%d,%.]+%s*%-?%s*[%d,%.]*%s+(.-)%s*$")
            local code = name and statLabelPatterns[name:lower()]
            if code then found[code] = true; any = true end
        end
    end
    if any then tooltipSecCache[ck] = found end
    return any and found or nil
end

-- "best" | "ok" | "unknown" (secondaries couldn't be read: grey arrow, check the tooltip).
-- No stat data for your spec: "best" (item level decides).
local function UpgradeTier(itemID, itemKey)
    local prio = AH.StatPriority and AH.StatPriority[(SpecInfo()) or 0]
    if not prio then return "best" end
    local top = { [prio.order[1]] = true, [prio.order[2]] = true }
    local secs = TooltipSecondaries(itemKey)
    if not secs then   -- fall back to the item's own stats (fixed-stat gear)
        local stats = ItemStats(itemID, itemKey)
        for key in pairs(stats or {}) do
            for code, word in pairs(SECONDARY_KEY) do
                if key:find(word, 1, true) then secs = secs or {}; secs[code] = true end
            end
        end
    end
    if not secs then return "unknown" end
    for code in pairs(secs) do
        if not top[code] then return "ok" end
    end
    return "best"
end

-- true = hide this item (known to be from an older expansion). Items whose data
-- isn't loaded yet stay visible (and get requested) rather than vanishing.
-- Items whose expansion wasn't known yet when the list was filtered. When their
-- data loads, the browse list is re-filtered so old-expansion items drop out
-- (before, they were kept and never re-checked -- the "Midnight only" box let
-- every not-yet-cached old item through).
-- (expansionPending is declared above AuctionDB: the stat filter shares it)

local function IsOldExpansionItem(itemID)
    if not CurrentExpansionOnly() then return false end
    local cur = LE_EXPANSION_LEVEL_CURRENT or (GetExpansionLevel and GetExpansionLevel())
    if not cur then return false end
    local expac = select(15, C_Item.GetItemInfo(itemID))
    if expac == nil then
        expansionPending[itemID] = true
        if C_Item.RequestLoadItemDataByID then C_Item.RequestLoadItemDataByID(itemID) end
        return false
    end
    return expac < cur
end

-- The level an item needs before you can wear it: "Requires Level" from the item's own data. On WoW Forever this is
-- what equipping checks (classic rules), not the item level, and C_AuctionHouse.GetItemKeyRequiredLevel returns nil
-- there (measured 2026-11-21: level 1 character, Featherskin Cape requires 49, the key lookup gave nothing). The
-- user, 2026-11-21: "i see an item level at an ilvl above me, i buy it and then find i cant equip it".
-- nil = not loaded yet / no requirement.
local function RequiredLevel(itemID)
    local m = itemID and select(5, C_Item.GetItemInfo(itemID))
    return (type(m) == "number" and m > 0) and m or nil
end
-- gear you're too low to wear: its required level, else nil
local function TooLowFor(itemID)
    local r = RequiredLevel(itemID)
    if not (r and r > (UnitLevel("player") or 0)) then return nil end
    local equip = C_Item.IsEquippableItem and C_Item.IsEquippableItem(itemID)
    return equip and r or nil
end
AH.RequiredLevel, AH.TooLowFor = RequiredLevel, TooLowFor

-- true = hide (Usable only is on and this character can't use it). An item whose data hasn't loaded yet is hidden
-- too until it loads (then re-filtered: shares expansionPending): shown and filtered later left a window to buy one
-- you can't wear (2026-11-21).
local function IsUnusableResult(itemKey)
    if not UsableOnly() then return false end
    local itemID = itemKey and itemKey.itemID
    if not itemID then return false end
    local req = C_AuctionHouse.GetItemKeyRequiredLevel and C_AuctionHouse.GetItemKeyRequiredLevel(itemKey)
    if type(req) == "number" and req > (UnitLevel("player") or 0) then return true end
    if C_Item.IsItemDataCachedByID and not C_Item.IsItemDataCachedByID(itemID) then
        expansionPending[itemID] = true
        if C_Item.RequestLoadItemDataByID then C_Item.RequestLoadItemDataByID(itemID) end
        return true   -- hidden until we can check it
    end
    local r = RequiredLevel(itemID)
    if r and r > (UnitLevel("player") or 0) then return true end
    if C_PlayerInfo and C_PlayerInfo.CanUseItem then
        local ok, can = pcall(C_PlayerInfo.CanUseItem, itemID)
        if ok and can == false then return true end
    end
    return false
end

local function CurrentExpansionName()
    local lvl = LE_EXPANSION_LEVEL_CURRENT or (GetExpansionLevel and GetExpansionLevel())
    return (lvl and _G["EXPANSION_NAME" .. lvl]) or "Current expansion"
end

----------------------------------------------------------------------
-- TAB 1: Browse  (category drill-down + virtual scroll)
----------------------------------------------------------------------
SendCategoryBrowseQuery = function()
    if not AH.ahOpen then return end

    browseResults = {}
    browseOffset = 0

    local classFilters = {}
    if selectedClassID then
        local f = { classID = selectedClassID }
        if selectedSubClassID then
            f.subClassID = selectedSubClassID
        end
        classFilters[1] = f
    end

    local searchText = ""
    if tabFrames and tabFrames[1] and tabFrames[1]._searchBox then
        searchText = tabFrames[1]._searchBox:GetText() or ""
    end

    AH:_Enqueue(function()
        C_AuctionHouse.SendBrowseQuery({
            searchString = searchText,
            sorts = {{ sortOrder = Enum.AuctionHouseSortOrder.Price, reverseSort = false }},
            filters = BrowseFilters(),
            itemClassFilters = classFilters,
        })
    end)
end

----------------------------------------------------------------------
-- Buy / Purchase Flow
----------------------------------------------------------------------
StaticPopupDialogs["VOIDUI_AH_CONFIRM_BUY"] = {
    text = "Buy %s for %s?",
    button1 = "Buy",
    button2 = "Cancel",
    OnAccept = function(self, data)
        if data and data.auctionID and data.price then
            C_AuctionHouse.PlaceBid(data.auctionID, data.price)
            print("|cff00ff00[VoidAH]|r Purchase placed!")
            -- Refresh listings after brief delay
            C_Timer.After(0.5, function()
                if buyItemKey and browseView == BROWSE_VIEW_LISTINGS then
                    AH:_Enqueue(function()
                        C_AuctionHouse.SendSearchQuery(buyItemKey,
                            {{ sortOrder = Enum.AuctionHouseSortOrder.Price, reverseSort = false }}, false)
                    end)
                end
            end)
        end
    end,
    timeout = 0,
    whileDead = true,
    hideOnEscape = true,
    preferredIndex = 3,
}

-- StaticPopup edit box: 12.x dialogs expose GetEditBox()/.EditBox; the old
-- lowercase .editBox field is gone (nil).
local function PopupEditBox(p)
    return p and ((p.GetEditBox and p:GetEditBox()) or p.EditBox or p.editBox)
end

StaticPopupDialogs["VOIDUI_AH_BUY_COMMODITY"] = {
    text = "How many %s do you want to buy?\n(Cheapest: %s each)",
    button1 = "Buy",
    button2 = "Cancel",
    hasEditBox = true,
    editBoxWidth = 80,
    OnShow = function(self)
        local eb = PopupEditBox(self)
        if eb then
            eb:SetText("1")
            eb:SetFocus()
        end
    end,
    OnAccept = function(self, data)
        local eb = PopupEditBox(self)
        local qty = tonumber(eb and eb:GetText()) or 1
        if qty > 0 and data and data.itemID then
            pendingCommodityPurchase = { itemID = data.itemID, quantity = qty }
            C_AuctionHouse.StartCommoditiesPurchase(data.itemID, qty)
        end
    end,
    timeout = 0,
    whileDead = true,
    hideOnEscape = true,
}

StaticPopupDialogs["VOIDUI_AH_CONFIRM_COMMODITY_PRICE"] = {
    text = "Confirm purchase:\n%s\nTotal cost: %s",
    button1 = "Confirm",
    button2 = "Cancel",
    OnAccept = function(self, data)
        if data and data.itemID and data.quantity then
            C_AuctionHouse.ConfirmCommoditiesPurchase(data.itemID, data.quantity)
            print("|cff00ff00[VoidAH]|r Commodity purchase confirmed!")
        end
    end,
    OnCancel = function()
        C_AuctionHouse.CancelCommoditiesPurchase()
        pendingCommodityPurchase = nil
    end,
    timeout = 0,
    whileDead = true,
    hideOnEscape = true,
}

local BUY_TIME_LEFT = {
    [0] = "|cffff4444Short|r",
    [1] = "|cffffd700Medium|r",
    [2] = "|cff00ff00Long|r",
    [3] = "|cff00ff00Very Long|r",
}

-- Modified clicks on AH rows: Ctrl = preview appearance (dress-up), Shift = link
-- to chat. Blizzard's HandleModifiedItemClick respects the player's own bindings.
-- Returns true if it consumed the click (caller should stop). Needs an item link,
-- built from the itemID (falls back to a bare link if the item isn't cached yet).
local function HandleRowModifiedClick(itemID)
    if not itemID then return false end
    if not (IsControlKeyDown() or IsShiftKeyDown()) then return false end
    local link = select(2, C_Item.GetItemInfo(itemID)) or ("item:" .. itemID)
    return (link and HandleModifiedItemClick(link)) or false
end

BrowseRowOnClick = function(self)
    if HandleRowModifiedClick(self._itemID) then return end
    if not self._itemKey then return end
    buyItemKey = self._itemKey
    buyItemName = self._name and self._name:GetText() or ("Item " .. (self._itemID or "?"))
    buyListings = {}
    -- Determine commodity-ness at click time so the listing row populates
    -- correctly on first paint. (Was force-set to false and only flipped
    -- inside the commodity search-result handler — caused commodity rows
    -- to render as items briefly.)
    local keyInfo = C_AuctionHouse.GetItemKeyInfo and C_AuctionHouse.GetItemKeyInfo(buyItemKey)
    buyIsCommodity = keyInfo and keyInfo.isCommodity or false
    browseOffset = 0
    browseView = BROWSE_VIEW_LISTINGS

    -- SendSearchQuery handles both items and commodities for a given itemKey
    -- (12.0.7 removed the separate SendCommoditySearchQuery). buyIsCommodity
    -- still routes how results are READ (commodity- vs item-specific getters).
    AH:_Enqueue(function()
        C_AuctionHouse.SendSearchQuery(buyItemKey,
            {{ sortOrder = Enum.AuctionHouseSortOrder.Price, reverseSort = false }}, false)
    end)

    RefreshBrowseRows()
end

----------------------------------------------------------------------
-- Inline Confirm Bar (replaces StaticPopup for buy flow)
----------------------------------------------------------------------
local multiByAuction, FinishMultiBuy = {}   -- multi-buy from a grouped item row: auctionID -> batch

-- What makes two auctions under one item key the same thing to a buyer: enchant, gems, suffix
-- and bonus IDs (sockets, tertiaries), or a pet's level / quality / stats. nil = unknown.
local function AuctionVariant(link)
    if type(link) ~= "string" or VoidLib.Secrets.IsSecret(link) then return nil end
    local pet = link:match("battlepet:([%d:]+)")
    if pet then return "p" .. (pet:match("^(%d+:%d+:%d+:%d+:%d+:%d+)") or pet) end
    local body = link:match("item:([%-%d:]*)")
    if not body then return nil end
    local f = {}
    for v in (body .. ":"):gmatch("([^:]*):") do f[#f + 1] = v end
    -- 1 itemID, 2 enchant, 3-6 gems, 7 suffix, 8 unique, 9 linkLevel, 10 spec, 11 mods, 12 context, 13 #bonus
    local bonus = {}
    for i = 1, tonumber(f[13]) or 0 do bonus[i] = tonumber(f[13 + i]) or 0 end
    table.sort(bonus)
    return table.concat({ f[1] or "", f[2] or "", f[3] or "", f[4] or "", f[5] or "", f[6] or "", f[7] or "" }, ":")
        .. "|" .. table.concat(bonus, ",")
end
ShowConfirmBar = function(opts)
    -- opts = { isCommodity, itemName, unitPrice, auctionID, buyoutAmount, itemID }
    if not tabFrames or not tabFrames[1] then return end
    local bar = tabFrames[1]._confirmBar
    if not bar then return end

    bar._pendingOpts = opts

    if opts.isCommodity then
        -- Commodity: show qty box, confirm triggers StartCommoditiesPurchase
        bar._info:SetText("|cff00c7ff" .. (opts.itemName or "item") .. "|r  —  " ..
            VoidUI.AH.SafeMoney(opts.unitPrice) .. " each")
        bar._qtyLabel:Show()
        bar._qtyBox:Show()
        bar._qtyBox:SetText("1")
        bar._confirmBtn._text:SetText("|cff00ff00Get Price|r")
        -- Step 1 asks the server for the real total (a big quantity eats into
        -- pricier listings); step 2 -- "Buy Now" in OnCommodityPriceUpdated -- pays.
        bar._confirmBtn:SetScript("OnClick", function()
            local qty = tonumber(bar._qtyBox:GetText()) or 1
            if qty < 1 then qty = 1 end
            if opts.itemID then
                pendingCommodityPurchase = { itemID = opts.itemID, quantity = qty, name = opts.itemName }
                C_AuctionHouse.StartCommoditiesPurchase(opts.itemID, qty)
                bar._info:SetText("|cffffd700Getting total price...|r")
                bar._confirmBtn:Disable()
            end
        end)
    else
        -- Item: direct PlaceBid on confirm
        local buyoutSafe = VoidUI.AH.SafeNum(opts.buyoutAmount)
        local avail = VoidUI.AH.SafeNum(opts.quantity) or 1
        bar._multi = nil
        bar._info:SetText("|cff00c7ff" .. (opts.itemName or "item") .. "|r  —  " ..
            (buyoutSafe and VoidUI:FormatMoney(buyoutSafe) or "—") ..
            (avail > 1 and (" each  |cff888888(%d available)|r"):format(avail) or ""))
        -- gear you can't wear yet: say so before the click (WoW Forever equips by required level, not item level)
        local tooLow = TooLowFor(opts.itemID)
        if tooLow then
            bar._info:SetText(bar._info:GetText() .. ("  |cffff4040Requires level %d (you're %d): you can't wear it yet.|r"):format(tooLow, UnitLevel("player") or 0))
        end
        -- Bait listings: a starting bid near the real price with a huge buyout. The server sorts items by the bid, so
        -- it sat on top as the "cheapest" (the user paid 103g 31s for a 4g 99s Runecloth Bag, 2026-11-23). Say so
        -- whenever this buyout is over twice the cheapest other one.
        local cheapest
        for _, l in ipairs(buyListings or {}) do
            local b = VoidUI.AH.SafeNum(l.buyoutAmount)
            if b and b > 0 and l.auctionID ~= opts.auctionID and (not cheapest or b < cheapest) then cheapest = b end
        end
        local what = "the cheapest"
        if not cheapest and opts.itemID then   -- the only one up: against the price from your scans
            cheapest, what = VoidUI.AH.SafeNum(AH:GetPrice(opts.itemID)), "the market price"
            if cheapest and cheapest <= 0 then cheapest = nil end
        end
        local overpriced = buyoutSafe and cheapest and buyoutSafe > cheapest * 2
        if overpriced then   -- first, so it is the one thing never cut off
            bar._info:SetText(("|cffff4040%dx %s (%s)!|r  "):format(math.floor(buyoutSafe / cheapest + 0.5), what,
                VoidUI:FormatMoney(cheapest)) .. bar._info:GetText())
        end
        -- Several identical auctions in one row: ask how many. Each one is its own auction,
        -- and PlaceBid needs a click per auction (restricted API), so Confirm Buy steps
        -- through them one click at a time, never above the starting price.
        bar._qtyLabel:SetShown(avail > 1)
        bar._qtyBox:SetShown(avail > 1)
        bar._qtyBox:SetText("1")
        bar._confirmBtn._text:SetText((tooLow or overpriced) and "|cffff4040Buy anyway|r" or "|cff00ff00Confirm Buy|r")
        bar._confirmBtn:SetScript("OnClick", function()
            if opts.auctionID and buyoutSafe then
                local m = bar._multi
                if not m then
                    local want = math.max(1, math.min(tonumber(bar._qtyBox:GetText()) or 1, avail))
                    m = { want = want, done = 0, got = 0, ids = {}, maxPrice = buyoutSafe, name = opts.itemName,
                          variant = opts.variant }   -- only the same version of the item (Codex review)
                    bar._multi = m
                    bar._qtyBox:Hide(); bar._qtyLabel:Hide()
                end
                m.ids[opts.auctionID] = true
                -- AUCTION_HOUSE_PURCHASE_COMPLETED counts real purchases, per batch
                if m.want > 1 and not multiByAuction[opts.auctionID] then multiByAuction[opts.auctionID] = m end
                -- PlaceBid with bidAmount==buyout works for both bid-only and buyout listings.
                -- (For pure buyouts, this completes the purchase; for bid-only, it places the bid.)
                -- opts.buyoutAmount: the CURRENT auction's price (ContinueMultiBuy moves it on)
                C_AuctionHouse.PlaceBid(opts.auctionID, VoidUI.AH.SafeNum(opts.buyoutAmount) or buyoutSafe)
                m.done = m.done + 1
                if m.done < m.want then
                    -- wait for the refreshed listings, then point at the next auction
                    m.waiting = true
                    bar._confirmBtn:Disable()
                    bar._info:SetText(("|cffffd700Bought %d of %d -- finding the next one...|r"):format(m.done, m.want))
                else
                    if m.want > 1 then FinishMultiBuy(m) else print("|cff00ff00[VoidAH]|r Purchase placed!") end
                    bar._multi = nil
                    bar:Hide()
                end
                -- Refresh listings (the key can be cleared by Back before this runs)
                local key = buyItemKey
                C_Timer.After(0.5, function()
                    if key and buyItemKey == key and browseView == BROWSE_VIEW_LISTINGS then
                        AH:_Enqueue(function()
                            if buyItemKey ~= key then return end
                            C_AuctionHouse.SendSearchQuery(key,
                                {{ sortOrder = Enum.AuctionHouseSortOrder.Price, reverseSort = false }}, false)
                        end)
                    end
                end)
            end
        end)
    end

    bar._confirmBtn:Enable()
    bar:Show()
end

HideConfirmBar = function()
    if not tabFrames or not tabFrames[1] then return end
    local bar = tabFrames[1]._confirmBar
    if bar then bar._multi = nil; bar:Hide() end
end

-- Report a multi-buy by what the server CONFIRMED (a click on an auction someone else just
-- bought, or with too little gold, fails) -- give the last confirmations 3s to land. Each
-- batch keeps its own auction IDs, so starting another buy doesn't steal its confirmations.
FinishMultiBuy = function(m)
    C_Timer.After(3, function()
        print(("|cff00ff00[VoidAH]|r Bought %d %s%s."):format(m.got, m.name or "item",
            m.got < m.done and (" (%d click%s not confirmed -- already sold, or not enough gold)"):format(
                m.done - m.got, (m.done - m.got) == 1 and "" or "s") or ""))
        for id in pairs(m.ids) do
            if multiByAuction[id] == m then multiByAuction[id] = nil end
        end
    end)
end
do
    local f = CreateFrame("Frame")
    f:RegisterEvent("AUCTION_HOUSE_PURCHASE_COMPLETED")
    f:SetScript("OnEvent", function(_, _, auctionID)
        local m = auctionID and multiByAuction[auctionID]
        if m then m.got = m.got + 1; multiByAuction[auctionID] = nil end
    end)
end

-- Buying several from a grouped item row: once the refreshed listings arrive, point the
-- confirm bar at the next auction at or under the starting price (one click each).
local function ContinueMultiBuy()
    local bar = tabFrames and tabFrames[1] and tabFrames[1]._confirmBar
    local m = bar and bar._multi
    if not (m and m.waiting and bar:IsShown()) then return end
    m.waiting = nil
    local opts = bar._pendingOpts
    local nextL
    for _, l in ipairs(buyListings or {}) do
        local price = VoidUI.AH.SafeNum(l.buyoutAmount)
        if l.auctionID and l.auctionID ~= opts.auctionID and not l.containsOwnerItem
           and price and price <= m.maxPrice and m.variant and l.variant == m.variant then
            nextL = l; break
        end
    end
    if not nextL then
        -- the listing we just bought can still show if the refresh beat the sale: ask again
        local stale = false
        for _, l in ipairs(buyListings or {}) do if l.auctionID == opts.auctionID then stale = true; break end end
        m.tries = (m.tries or 0) + 1
        if stale and m.tries <= 3 and buyItemKey then
            m.waiting = true
            local key = buyItemKey   -- Back clears it; only ask again for this same buy
            C_Timer.After(1, function()
                if bar._multi ~= m or buyItemKey ~= key then return end
                AH:_Enqueue(function()
                    if bar._multi ~= m or buyItemKey ~= key then return end
                    C_AuctionHouse.SendSearchQuery(key,
                        {{ sortOrder = Enum.AuctionHouseSortOrder.Price, reverseSort = false }}, false)
                end)
            end)
            return
        end
        print(("|cff00ff00[VoidAH]|r None left at %s or less -- stopping."):format(VoidUI:FormatMoney(m.maxPrice)))
        FinishMultiBuy(m)
        bar._multi = nil
        bar:Hide()
        return
    end
    opts.auctionID, opts.buyoutAmount = nextL.auctionID, VoidUI.AH.SafeNum(nextL.buyoutAmount)
    m.tries = 0   -- the stale-refresh retries count per auction (Codex review)
    bar._info:SetText(("|cffffd700Bought %d of %d|r -- next %s: click |cff00ff00Confirm Buy|r (one click each)"):format(
        m.done, m.want, VoidUI:FormatMoney(opts.buyoutAmount)))
    bar._confirmBtn:Enable()
end

PopulateBuyRow = function(row, listing, visualIndex)
    if row._upArrow then row._upArrow:Hide() end
    if not listing then
        row:Hide()
        return
    end

    row._itemID = buyItemKey and buyItemKey.itemID or nil
    row._itemKey = buyItemKey

    -- Icon: cached item texture
    local _, _, _, _, _, _, _, _, _, itemTexture = C_Item.GetItemInfo(row._itemID or 0)
    row._icon:SetTexture(itemTexture or 134400)

    -- Seller name
    local sellerName = "Unknown"
    if listing.owners and #listing.owners > 0 then
        sellerName = listing.owners[1]
    end
    if listing.containsAccountItem then
        sellerName = "|cff00ffffYou|r"
    end
    row._name:SetText(sellerName)
    row._name:SetWidth(220)

    -- iLvl
    if row._ilvl then
        local ilvl = buyItemKey and buyItemKey.itemLevel or 0
        row._ilvl:SetText(ilvl > 0 and tostring(ilvl) or "")
    end

    -- Qty
    local qty = VoidUI.AH.SafeNum(listing.quantity) or 1
    row._qty:SetText(tostring(qty))

    if buyIsCommodity then
        -- Commodity listing
        row._price:SetText(VoidUI.AH.SafeMoney(listing.unitPrice))
        local total = VoidUI.AH.SafeMul(listing.unitPrice, listing.quantity)
        row._market:SetText(total and total > 0 and VoidUI:FormatMoney(total) or "")
        row._deal:SetText("")
        row._extra:SetText("|cff00ff00[BUY]|r")
        row:SetScript("OnClick", function()
            if HandleRowModifiedClick(buyItemKey and buyItemKey.itemID) then return end
            if not buyItemKey then return end
            local unitPriceSafe = VoidUI.AH.SafeNum(listing.unitPrice)
            if not unitPriceSafe then return end
            ShowConfirmBar({
                isCommodity = true,
                itemName = StripColor(buyItemName or "item"),
                unitPrice = unitPriceSafe,
                itemID = buyItemKey.itemID,
            })
        end)
    else
        -- Item listing
        local buyout = VoidUI.AH.SafeNum(listing.buyoutAmount)
        -- A bid must be at least minBid; the CURRENT bid (bidAmount) is rejected
        -- as too low, which made bid-only listings unbuyable.
        local bid = VoidUI.AH.SafeNum(listing.minBid)
        local price = buyout or bid
        row._price:SetText(price and ((buyout and "" or "|cffaaaaaaBid|r ") .. VoidUI:FormatMoney(price)) or "N/A")
        row._market:SetText(BUY_TIME_LEFT[listing.timeLeft] or "")
        -- a listing with a buyout can also take bids: show the bid (minBid: the least a bid can be now) when lower
        row._deal:SetText((buyout and bid and bid < buyout) and VoidUI:FormatMoney(bid) or "")
        row._extra:SetText(listing.containsOwnerItem and "|cff888888[YOURS]|r"
            or (listing.baitX and "|cffff4040[BAIT]|r")
            or (buyout and "|cff00ff00[BUY]|r" or "|cffffd100[BID]|r"))
        -- bait (set where the listings arrive): say it in plain words next to the seller
        if listing.baitX and not listing.containsOwnerItem then
            row._name:SetText(sellerName .. ("  |cffff4040bait: buyout %dx the price|r"):format(listing.baitX))
        end
        row:SetScript("OnClick", function()
            if HandleRowModifiedClick(buyItemKey and buyItemKey.itemID) then return end
            if not listing.auctionID or listing.containsOwnerItem then return end
            local buyPrice = buyout or bid
            if not buyPrice then return end
            ShowConfirmBar({
                isCommodity = false,
                itemName = StripColor(buyItemName or "item"),
                buyoutAmount = buyPrice,
                itemID = buyItemKey and buyItemKey.itemID,   -- the "requires level" warning needs it (2026-11-21)
                auctionID = listing.auctionID,
                variant = listing.variant,
                -- identical auctions grouped in one row ("Qty 15" bags): lets you buy several
                quantity = buyout and listing.quantity or 1,
            })
        end)
    end

    local even = (visualIndex % 2 == 0)
    local bgVal = even and 0.14 or 0.10
    row._bgR, row._bgG, row._bgB, row._bgA = bgVal, bgVal, bgVal, 0.9
    row._bg:SetColorTexture(bgVal, bgVal, bgVal, 0.9)
    row:Show()
end

local function PopulateBrowseRow(row, data, visualIndex)
    if not data then
        row:Hide()
        return
    end
    row:SetScript("OnClick", BrowseRowOnClick)
    row._itemID = data.itemID
    row._itemKey = data.itemKey  -- for tooltip: includes itemLevel for scaled items
    local itemName, _, _, itemLevel, _, _, _, _, _, itemTexture = C_Item.GetItemInfo(data.itemID)

    if not itemName then
        -- Item not cached yet — request async load
        if not pendingItems[data.itemID] then
            pendingItems[data.itemID] = true
            C_Item.RequestLoadItemDataByID(data.itemID)
        end
    else
        -- Cache base ilvl as fallback (don't overwrite itemKey.itemLevel)
        if itemLevel and not ilvlCache[data.itemID] then
            ilvlCache[data.itemID] = itemLevel
        end
        if not data.ilvl and ilvlCache[data.itemID] then
            data.ilvl = ilvlCache[data.itemID]
        end
    end

    -- Caged battle pets all share the Pet Cage itemID: name/icon come from the item key.
    local speciesID = data.itemKey and data.itemKey.battlePetSpeciesID
    if speciesID and speciesID > 0 and C_AuctionHouse.GetItemKeyInfo then
        local keyInfo = C_AuctionHouse.GetItemKeyInfo(data.itemKey)
        if keyInfo and keyInfo.itemName then
            itemName, itemTexture = keyInfo.itemName, keyInfo.iconFileID or itemTexture
        end
    end

    row._icon:SetTexture(itemTexture or 134400)
    -- gear you can't wear yet says so: WoW Forever equips by required level, not item level (2026-11-21)
    local tooLow = TooLowFor(data.itemID)
    row._name:SetText((itemName or ("Item " .. data.itemID)) .. (tooLow and (" |cffff4040(requires %d)|r"):format(tooLow) or ""))
    row._name:SetWidth(220)

    -- iLvl (green + arrow on the icon when it beats what you wear in that slot)
    local gain = UpgradeGain(data.itemID, data.ilvl, data.itemKey)
    -- green = upgrade with your best secondary stats, orange = upgrade with weaker ones
    local tier = gain and UpgradeTier(data.itemID, data.itemKey)
    local gainColor = (tier == "ok") and "|cffff9933" or (tier == "unknown") and "|cffcccccc" or "|cff33ff33"
    if row._ilvl then
        local txt = data.ilvl and data.ilvl > 0 and tostring(data.ilvl) or ""
        row._ilvl:SetText((gain and txt ~= "") and (gainColor .. txt .. "|r") or txt)
    end
    if row._upArrow then
        row._upArrow:SetShown(gain ~= nil)
        row._upArrow:SetDesaturated(tier == "ok" or tier == "unknown")
        -- Orange: a tint can only darken, and grey x orange came out brown, so draw it
        -- additive -- bright orange on the dark rows. Green as drawn; grey when desaturated.
        if tier == "ok" then
            row._upArrow:SetBlendMode("ADD")
            row._upArrow:SetVertexColor(1, 0.55, 0.05)
        else
            row._upArrow:SetBlendMode("BLEND")
            row._upArrow:SetVertexColor(1, 1, 1)
        end
    end

    local totalQty = VoidUI.AH.SafeNum(data.totalQuantity) or 0
    row._qty:SetText(totalQty > 0 and totalQty or "")
    row._price:SetText(VoidUI.AH.SafeMoney(data.minPrice))

    local mean = AH:GetMarketMean(data.itemID, 7)
    row._market:SetText(mean and VoidUI:FormatMoney(mean) or "")

    -- Deal % = what's listed RIGHT NOW vs your 7-day market average. (It used
    -- AH:GetDealPercent, which divides the stored price by the stored average --
    -- both from the same scan data -- so every row read ~100%.)
    local pct
    local live = VoidUI.AH.SafeNum(data.minPrice)
    if live and live > 0 and mean and mean > 0 then
        pct = math.floor(live / mean * 100 + 0.5)
    end
    if pct then
        local color = pct <= 80 and "|cff00ff00" or (pct <= 100 and "|cffffffff" or "|cffff4444")
        row._deal:SetText(color .. pct .. "%|r")
    else
        row._deal:SetText("")
    end
    row._extra:SetText(data.containsOwnerItem and "|cff00ffffYours|r"
        or (gain and (gainColor .. "+" .. gain .. " ilvl|r")) or "")

    local even = (visualIndex % 2 == 0)
    local bgVal = even and 0.14 or 0.10
    row._bgR, row._bgG, row._bgB, row._bgA = bgVal, bgVal, bgVal, 0.9
    row._bg:SetColorTexture(bgVal, bgVal, bgVal, 0.9)
    row:Show()
end

RefreshBrowseRows = function()
    if not tabFrames or not tabFrames[1] then return end
    local parent = tabFrames[1]
    if not parent._rows then return end

    local dataCount = GetBrowseDataCount()

    -- Back button visibility + breadcrumb positioning
    if parent._backBtn then
        parent._breadcrumb:ClearAllPoints()
        if browseView == BROWSE_VIEW_RESULTS or browseView == BROWSE_VIEW_LISTINGS then
            parent._backBtn:Show()
            parent._breadcrumb:SetPoint("LEFT", parent._backBtn, "RIGHT", 8, 0)
        else
            parent._backBtn:Hide()
            parent._breadcrumb:SetPoint("LEFT", parent._navBar, "LEFT", 8, 0)
        end
    end

    -- Breadcrumb text
    if parent._breadcrumb then
        local bc = "Categories"
        if (browseView == BROWSE_VIEW_RESULTS or browseView == BROWSE_VIEW_LISTINGS) and selectedClassID then
            for _, cat in ipairs(AH_CATEGORIES) do
                if cat.classID == selectedClassID then
                    bc = bc .. "  |cff666666>|r  " .. cat.name
                    if selectedSubClassID then
                        for _, sub in ipairs(cat.subClasses) do
                            if sub.subClassID == selectedSubClassID then
                                bc = bc .. "  |cff666666>|r  " .. sub.name
                                break
                            end
                        end
                    end
                    break
                end
            end
        end
        if browseView == BROWSE_VIEW_LISTINGS and buyItemName then
            bc = bc .. "  |cff666666>|r  " .. StripColor(buyItemName)
        end
        parent._breadcrumb:SetText("|cffaaaaaa" .. bc .. "|r")
    end

    -- Column headers
    if parent._colHeader then
        if browseView == BROWSE_VIEW_RESULTS then
            parent._colHeader:Show()
        else
            parent._colHeader:Hide()
        end
    end
    if parent._buyColHeader then
        if browseView == BROWSE_VIEW_LISTINGS then
            -- commodities (herbs, ore, cloth...) have no time left per listing: that column holds the total price
            -- (quantity x price) and there is no bid (the user, 2026-11-27: "why does the time left have a price under it")
            if parent._buyColTime then parent._buyColTime:SetText(buyIsCommodity and "Total" or "Time Left") end
            if parent._buyColBid then parent._buyColBid:SetText(buyIsCommodity and "" or "Bid") end
            parent._buyColHeader:Show()
        else
            parent._buyColHeader:Hide()
        end
    end
    -- Hide confirm bar when not in listings view
    if parent._confirmBar and browseView ~= BROWSE_VIEW_LISTINGS then
        parent._confirmBar:Hide()
    end

    -- Populate rows
    for i = 1, BROWSE_VISIBLE do
        local dataIndex = browseOffset + i
        local row = parent._rows[i]
        if not row then break end

        if dataIndex <= dataCount then
            if browseView == BROWSE_VIEW_TREE then
                PopulateTreeRow(row, treeFlatList[dataIndex], i)
            elseif browseView == BROWSE_VIEW_LISTINGS then
                PopulateBuyRow(row, buyListings[dataIndex], i)
            else
                PopulateBrowseRow(row, browseResults[dataIndex], i)
            end
        else
            row:Hide()
        end
    end

    -- Scroll indicator
    if parent._scrollIndicator and dataCount > BROWSE_VISIBLE then
        local maxOffset = math.max(dataCount - BROWSE_VISIBLE, 1)
        local pct = browseOffset / maxOffset
        local trackH = parent._scrollTrack:GetHeight()
        local thumbH = parent._scrollIndicator:GetHeight()
        parent._scrollIndicator:SetPoint("TOP", parent._scrollTrack, "TOP", 0, -pct * (trackH - thumbH))
        parent._scrollIndicator:Show()
        parent._scrollTrack:Show()
    elseif parent._scrollIndicator then
        parent._scrollIndicator:Hide()
        parent._scrollTrack:Hide()
    end

    -- Count label
    if parent._countLabel then
        if (browseView == BROWSE_VIEW_RESULTS or browseView == BROWSE_VIEW_LISTINGS) and dataCount > 0 then
            local first = browseOffset + 1
            local last = math.min(browseOffset + BROWSE_VISIBLE, dataCount)
            local suffix = browseView == BROWSE_VIEW_LISTINGS and " listings" or " results"
            parent._countLabel:SetText("|cffaaaaaa" .. first .. "-" .. last .. " of " .. dataCount .. suffix .. "|r")
        elseif browseView == BROWSE_VIEW_RESULTS then
            parent._countLabel:SetText("|cff666666No results|r")
        elseif browseView == BROWSE_VIEW_LISTINGS then
            parent._countLabel:SetText("|cff666666Loading listings...|r")
        else
            parent._countLabel:SetText("")
        end
    end
end

function BuildBrowseTab(parent)
    -- Navigation bar
    local navBar = CreateFrame("Frame", nil, parent)
    navBar:SetPoint("TOPLEFT", 10, -4)
    navBar:SetPoint("TOPRIGHT", -10, -4)
    navBar:SetHeight(30)
    parent._navBar = navBar

    -- Buy-target banner: "Need 940x Item — have 0 in bags"
    local banner = CreateFrame("Frame", nil, parent, "BackdropTemplate")
    banner:SetPoint("TOPLEFT", navBar, "BOTTOMLEFT", 0, -2)
    banner:SetPoint("TOPRIGHT", navBar, "BOTTOMRIGHT", 0, -2)
    banner:SetHeight(22)
    VoidUI:CreateBackdrop(banner, 0.05, 0.18, 0.10, 0.95)
    banner:Hide()
    parent._buyBanner = banner

    local bnText = banner:CreateFontString(nil, "OVERLAY")
    VoidUI:SetFont(bnText, 11, "OUTLINE")
    bnText:SetPoint("LEFT", 8, 0)
    banner._text = bnText

    local bnClose = CreateButton(banner, 50, 18, "Clear", function()
        currentBuyTarget = nil
        if VoidAH_UpdateBuyTargetBanner then VoidAH_UpdateBuyTargetBanner() end
    end)
    bnClose:SetPoint("RIGHT", -4, 0)

    local backBtn = CreateButton(navBar, 60, 24, "< Back", function()
        if browseView == BROWSE_VIEW_LISTINGS then
            browseView = BROWSE_VIEW_RESULTS
            browseOffset = 0
            buyListings = {}
            buyItemKey = nil
            buyItemName = nil
            RefreshBrowseRows()
            if filtersDirty then   -- filters changed while on the listings screen
                local server = filtersDirty == "server"
                filtersDirty = nil
                if server then
                    local t = parent._searchBox and parent._searchBox:GetText() or ""
                    if t ~= "" then BrowseSearch(t) else SendCategoryBrowseQuery() end
                elseif UpdateBrowseResults then
                    UpdateBrowseResults()
                end
            end
        elseif browseView == BROWSE_VIEW_RESULTS then
            browseView = BROWSE_VIEW_TREE
            browseOffset = 0
            ilvlSortOrder = nil
            -- back at Categories: a search from here is for everything, not the last category
            selectedClassID, selectedSubClassID = nil, nil
            if parent._ilvlHeaderText then
                parent._ilvlHeaderText:SetText("iLvl")
                parent._ilvlHeaderText:SetTextColor(0.67, 0.67, 0.67)
            end
            RefreshBrowseRows()
        end
    end)
    backBtn:SetPoint("LEFT", 0, 0)
    backBtn:Hide()
    parent._backBtn = backBtn

    local breadcrumb = navBar:CreateFontString(nil, "OVERLAY")
    VoidUI:SetFont(breadcrumb, 10, "")
    breadcrumb:SetPoint("LEFT", navBar, "LEFT", 8, 0)
    breadcrumb:SetWidth(450)
    breadcrumb:SetJustifyH("LEFT")
    breadcrumb:SetWordWrap(false)
    parent._breadcrumb = breadcrumb

    local searchBox = CreateEditBox(navBar, 250, 24, "Search items...")
    searchBox:SetPoint("RIGHT", navBar, "RIGHT", 0, 0)
    parent._searchBox = searchBox

    searchBox:SetScript("OnEnterPressed", function(self)
        self:ClearFocus()
        BrowseSearch(self:GetText())
    end)

    -- Filters dropdown + max price, just left of the search box. Server-side filters
    -- (quality, upgrades, uncollected) re-run the search; client-side ones (usable,
    -- expansion, primary stat, price) just re-filter what's already loaded.
    local function Rerun(server)
        if browseView == BROWSE_VIEW_LISTINGS then   -- apply when you go Back to the results
            filtersDirty = (server or filtersDirty == "server") and "server" or "client"
            return
        end
        if browseView ~= BROWSE_VIEW_RESULTS then return end
        if server then
            local t = searchBox:GetText()
            if t and t ~= "" then BrowseSearch(t) else SendCategoryBrowseQuery() end
        elseif UpdateBrowseResults then
            UpdateBrowseResults()
        end
    end

    local filterBtn = CreateFrame("Button", nil, navBar, "UIPanelButtonTemplate")
    filterBtn:SetSize(84, 20)
    filterBtn:SetPoint("RIGHT", searchBox, "LEFT", -10, 0)
    local function FilterLabel()
        local n = ActiveFilterCount()
        filterBtn:SetText(n > 0 and ("Filters (" .. n .. ")") or "Filters")
    end
    FilterLabel()
    filterBtn:SetScript("OnClick", function(self)
        MenuUtil.CreateContextMenu(self, function(_, root)
            local function Flag(text, key, server, tip)
                local cb = root:CreateCheckbox(text,
                    function() return VoidUIAuctionDB and VoidUIAuctionDB[key] == true end,
                    function()
                        local db = AuctionDB()
                        db[key] = not db[key]
                        FilterLabel(); Rerun(server)
                    end)
                if tip then cb:SetTooltip(function(t) GameTooltip_AddNormalLine(t, tip) end) end
                return cb
            end
            root:CreateTitle("Show only")
            Flag("Usable only", "usableOnly", false, "Items your character can use now: class, armor/weapon type and level.")
            Flag("Upgrades only", "upgradesOnly", true, "Blizzard's own upgrade check against what you're wearing.")
            Flag("Uncollected only", "uncollectedOnly", true, "Appearances, pets, mounts and toys you don't have yet.")
            if not IS_FOREVER then   -- no expansions on WoW Forever (see CurrentExpansionOnly)
                local exp = root:CreateCheckbox(CurrentExpansionName() .. " only",
                    function() return CurrentExpansionOnly() end,
                    function()
                        local db = AuctionDB()
                        db.currentExpansionOnly = not CurrentExpansionOnly()
                        FilterLabel(); Rerun(false)
                    end)
                if IsLeveling() then exp:SetEnabled(false) end   -- off while leveling (see CurrentExpansionOnly)
            end

            root:CreateDivider()
            root:CreateTitle("Quality")
            for _, qf in ipairs(QUALITY_FILTERS) do
                local color = ITEM_QUALITY_COLORS and ITEM_QUALITY_COLORS[qf.q]
                local label = _G["ITEM_QUALITY" .. qf.q .. "_DESC"] or qf.key
                if color and color.hex then label = color.hex .. label .. "|r" end
                root:CreateCheckbox(label,
                    function() return QualityOn(qf.key) end,
                    function()
                        local db = AuctionDB()
                        db.qualityOff = db.qualityOff or {}
                        db.qualityOff[qf.key] = QualityOn(qf.key) or nil
                        FilterLabel(); Rerun(true)
                    end)
            end

            root:CreateDivider()
            root:CreateTitle("Primary stat")
            local function Stat(text, val)
                root:CreateRadio(text,
                    function() return (VoidUIAuctionDB and VoidUIAuctionDB.statFilter or "any") == val end,
                    function()
                        AuctionDB().statFilter = val
                        FilterLabel(); Rerun(false)
                    end)
            end
            local mine = SpecStat()
            Stat("Any", "any")
            Stat("Your spec" .. (mine and (" (" .. STAT_NAMES[mine] .. ")") or ""), "spec")
            Stat("Agility", "AGI")
            Stat("Strength", "STR")
            Stat("Intellect", "INT")

            root:CreateDivider()
            root:CreateButton("|cffff8888Reset filters|r", function()
                local db = AuctionDB()
                db.usableOnly, db.upgradesOnly, db.uncollectedOnly = nil, nil, nil
                db.qualityOff, db.statFilter, db.maxPriceG = nil, nil, nil
                db.currentExpansionOnly = nil   -- back to its default (on at max level)
                if parent._maxPrice then parent._maxPrice:SetText("") end
                FilterLabel(); Rerun(true)
            end)
        end)
    end)
    filterBtn:SetScript("OnEnter", function(self)
        GameTooltip:SetOwner(self, "ANCHOR_TOP")
        GameTooltip:SetText("Filters")
        GameTooltip:AddLine("Usable / upgrades / uncollected, quality, primary stat. Rows show a green arrow and +ilvl when an item beats what you wear.", 1, 1, 1, true)
        GameTooltip:Show()
    end)
    filterBtn:SetScript("OnLeave", function() GameTooltip:Hide() end)
    parent._filterBtn = filterBtn
    parent._filterLabel = FilterLabel

    -- Max price (gold). Empty = no limit.
    local maxBox = CreateFrame("EditBox", nil, navBar, "InputBoxTemplate")
    maxBox:SetSize(54, 18)
    maxBox:SetAutoFocus(false)
    maxBox:SetNumeric(true)
    maxBox:SetMaxLetters(7)
    maxBox:SetPoint("RIGHT", filterBtn, "LEFT", -18, 0)
    local mg = VoidUIAuctionDB and VoidUIAuctionDB.maxPriceG
    maxBox:SetText(mg and tostring(mg) or "")
    local maxLabel = navBar:CreateFontString(nil, "OVERLAY")
    VoidUI:SetFont(maxLabel, 10, "")
    maxLabel:SetText("Max g")
    maxLabel:SetTextColor(0.9, 0.9, 0.9)
    maxLabel:SetPoint("RIGHT", maxBox, "LEFT", -8, 0)
    local function ApplyMax(self)
        local v = tonumber(self:GetText() or "")
        AuctionDB().maxPriceG = (v and v > 0) and v or nil
        FilterLabel(); Rerun(false)
    end
    maxBox:SetScript("OnEnterPressed", function(self) self:ClearFocus(); ApplyMax(self) end)
    maxBox:SetScript("OnEditFocusLost", ApplyMax)
    maxBox:SetScript("OnEscapePressed", function(self) self:ClearFocus() end)
    maxBox:SetScript("OnEnter", function(self)
        GameTooltip:SetOwner(self, "ANCHOR_TOP")
        GameTooltip:SetText("Max price")
        GameTooltip:AddLine("Hide items whose cheapest listing costs more than this many gold. Empty = no limit.", 1, 1, 1, true)
        GameTooltip:Show()
    end)
    maxBox:SetScript("OnLeave", function() GameTooltip:Hide() end)
    parent._maxPrice = maxBox

    local countLabel = navBar:CreateFontString(nil, "OVERLAY")
    VoidUI:SetFont(countLabel, 9, "")
    countLabel:SetTextColor(0.7, 0.7, 0.7)
    countLabel:SetPoint("RIGHT", maxLabel, "LEFT", -10, 0)
    parent._countLabel = countLabel

    -- Column headers (results view only)
    local colHeader = CreateFrame("Frame", nil, parent)
    colHeader:SetPoint("TOPLEFT", 10, -36)
    colHeader:SetPoint("TOPRIGHT", -10, -36)
    colHeader:SetHeight(20)
    colHeader:Hide()
    parent._colHeader = colHeader

    local colBg = colHeader:CreateTexture(nil, "BACKGROUND")
    colBg:SetAllPoints()
    colBg:SetColorTexture(0.1, 0.1, 0.1, 0.8)

    local cols = {
        { "Item", "LEFT", 4, 220 },
        { "Qty", "CENTER", 275, 40 },
        { "Price", "RIGHT", 320, 140 },
        { "Market", "RIGHT", 470, 120 },
        { "Deal", "CENTER", 600, 60 },
        { "Status", "CENTER", 670, 100 },
    }
    for _, col in ipairs(cols) do
        local fs = colHeader:CreateFontString(nil, "OVERLAY")
        VoidUI:SetFont(fs, 9, "OUTLINE")
        fs:SetTextColor(0.67, 0.67, 0.67)
        fs:SetPoint("LEFT", col[3], 0)
        fs:SetWidth(col[4])
        fs:SetJustifyH(col[2])
        fs:SetText(col[1])
    end

    -- Clickable iLvl sort header
    local ilvlHeader = CreateFrame("Button", nil, colHeader)
    ilvlHeader:SetSize(40, 20)
    ilvlHeader:SetPoint("LEFT", 230, 0)
    local ilvlHeaderText = ilvlHeader:CreateFontString(nil, "OVERLAY")
    VoidUI:SetFont(ilvlHeaderText, 9, "OUTLINE")
    ilvlHeaderText:SetTextColor(0.67, 0.67, 0.67)
    ilvlHeaderText:SetPoint("CENTER")
    ilvlHeaderText:SetText("iLvl")
    parent._ilvlHeaderText = ilvlHeaderText

    ilvlHeader:SetScript("OnClick", function()
        if ilvlSortOrder == nil or ilvlSortOrder == "asc" then
            ilvlSortOrder = "desc"
        else
            ilvlSortOrder = "asc"
        end
        SortBrowseResults()
        browseOffset = 0
        RefreshBrowseRows()
        -- Update indicator
        local arrow = ilvlSortOrder == "desc" and " v" or " ^"
        ilvlHeaderText:SetText("|cff00ffffiLvl" .. arrow .. "|r")
    end)
    ilvlHeader:SetScript("OnEnter", function()
        ilvlHeaderText:SetTextColor(0, 1, 1)
    end)
    ilvlHeader:SetScript("OnLeave", function()
        if ilvlSortOrder then
            ilvlHeaderText:SetTextColor(0, 1, 1)
        else
            ilvlHeaderText:SetTextColor(0.67, 0.67, 0.67)
        end
    end)

    -- Listing column headers (BROWSE_VIEW_LISTINGS)
    local buyColHeader = CreateFrame("Frame", nil, parent)
    buyColHeader:SetPoint("TOPLEFT", 10, -36)
    buyColHeader:SetPoint("TOPRIGHT", -10, -36)
    buyColHeader:SetHeight(20)
    buyColHeader:Hide()
    parent._buyColHeader = buyColHeader

    local buyColBg = buyColHeader:CreateTexture(nil, "BACKGROUND")
    buyColBg:SetAllPoints()
    buyColBg:SetColorTexture(0.1, 0.1, 0.1, 0.8)

    local buyCols = {
        { "Seller", "LEFT", 4, 220 },
        { "iLvl", "CENTER", 230, 40 },
        { "Qty", "CENTER", 275, 40 },
        { "Price", "RIGHT", 320, 140 },
        { "Time Left", "RIGHT", 470, 120 },
        { "Bid", "CENTER", 600, 60 },   -- the starting bid, when lower than the buyout
        { "Action", "CENTER", 670, 100 },
    }
    for _, col in ipairs(buyCols) do
        local fs = buyColHeader:CreateFontString(nil, "OVERLAY")
        VoidUI:SetFont(fs, 9, "OUTLINE")
        fs:SetTextColor(0.67, 0.67, 0.67)
        fs:SetPoint("LEFT", col[3], 0)
        fs:SetWidth(col[4])
        fs:SetJustifyH(col[2])
        fs:SetText(col[1])
        -- relabelled per list (commodity: "Total", no bid) where the header is shown
        if col[1] == "Time Left" then parent._buyColTime = fs elseif col[1] == "Bid" then parent._buyColBid = fs end
    end

    -- List area
    local listArea = CreateFrame("Frame", nil, parent)
    listArea:SetPoint("TOPLEFT", 10, -58)
    listArea:SetPoint("BOTTOMRIGHT", -14, 4)

    local scrollTrack = CreateFrame("Frame", nil, listArea)
    scrollTrack:SetWidth(4)
    scrollTrack:SetPoint("TOPRIGHT", listArea, "TOPRIGHT", 0, 0)
    scrollTrack:SetPoint("BOTTOMRIGHT", listArea, "BOTTOMRIGHT", 0, 0)
    local trackBg = scrollTrack:CreateTexture(nil, "BACKGROUND")
    trackBg:SetAllPoints()
    trackBg:SetColorTexture(0.15, 0.15, 0.15, 0.5)
    parent._scrollTrack = scrollTrack

    local scrollIndicator = scrollTrack:CreateTexture(nil, "ARTWORK")
    scrollIndicator:SetWidth(4)
    scrollIndicator:SetHeight(40)
    scrollIndicator:SetPoint("TOP", scrollTrack, "TOP", 0, 0)
    scrollIndicator:SetColorTexture(0, 0.55, 0.55, 0.8)
    parent._scrollIndicator = scrollIndicator

    parent._rows = {}
    for i = 1, BROWSE_VISIBLE do
        local row = CreateItemRow(listArea, i)
        row:SetSize(LIST_WIDTH - 24, ROW_HEIGHT)
        row:SetPoint("TOPLEFT", listArea, "TOPLEFT", 0, -(i - 1) * ROW_HEIGHT)
        row:Hide()
        parent._rows[i] = row
    end

    -- Mouse wheel scroll
    listArea:EnableMouseWheel(true)
    listArea:SetScript("OnMouseWheel", function(self, delta)
        local dataCount = GetBrowseDataCount()
        local maxOffset = math.max(dataCount - BROWSE_VISIBLE, 0)
        browseOffset = math.max(0, math.min(browseOffset - delta * 3, maxOffset))
        RefreshBrowseRows()
    end)
    for _, row in ipairs(parent._rows) do
        row:EnableMouseWheel(true)
        row:SetScript("OnMouseWheel", function(self, delta)
            local dataCount = GetBrowseDataCount()
            local maxOffset = math.max(dataCount - BROWSE_VISIBLE, 0)
            browseOffset = math.max(0, math.min(browseOffset - delta * 3, maxOffset))
            RefreshBrowseRows()
        end)
    end

    -- Inline confirmation bar (replaces StaticPopup for buy flow)
    local confirmBar = CreateFrame("Frame", nil, parent, "BackdropTemplate")
    confirmBar:SetPoint("BOTTOMLEFT", parent, "BOTTOMLEFT", 0, 0)
    confirmBar:SetPoint("BOTTOMRIGHT", parent, "BOTTOMRIGHT", 0, 0)
    confirmBar:SetHeight(44)
    confirmBar:SetFrameLevel(parent:GetFrameLevel() + 20)
    VoidUI:CreateBackdrop(confirmBar, 0.06, 0.06, 0.08, 0.98)
    local P = VoidUI.palette
    confirmBar:SetBackdropBorderColor(P.accent[1], P.accent[2], P.accent[3], 0.6)
    confirmBar:Hide()
    parent._confirmBar = confirmBar

    -- Top border accent line
    local confirmAccent = confirmBar:CreateTexture(nil, "OVERLAY")
    confirmAccent:SetPoint("TOPLEFT", 1, -1)
    confirmAccent:SetPoint("TOPRIGHT", -1, -1)
    confirmAccent:SetHeight(1)
    confirmAccent:SetColorTexture(P.accent[1], P.accent[2], P.accent[3], 0.5)

    -- Item info text (left side)
    local confirmInfo = confirmBar:CreateFontString(nil, "OVERLAY")
    VoidUI:SetFont(confirmInfo, 11, "")
    confirmInfo:SetPoint("LEFT", 14, 0)
    confirmInfo:SetWidth(400)
    confirmInfo:SetJustifyH("LEFT")
    -- wraps (up to 3 lines fit the 44px bar): a price warning must never be cut off (Sol, 1.15.1)
    confirmInfo:SetWordWrap(true)
    if confirmInfo.SetMaxLines then confirmInfo:SetMaxLines(3) end
    confirmBar._info = confirmInfo

    -- Qty editbox (for commodities)
    local qtyLabel = confirmBar:CreateFontString(nil, "OVERLAY")
    VoidUI:SetFont(qtyLabel, 10, "")
    qtyLabel:SetTextColor(0.7, 0.7, 0.7)
    qtyLabel:SetPoint("LEFT", confirmInfo, "RIGHT", 10, 0)
    qtyLabel:SetText("Qty:")
    confirmBar._qtyLabel = qtyLabel

    local qtyBox = CreateFrame("EditBox", nil, confirmBar, "BackdropTemplate")
    qtyBox:SetSize(50, 22)
    qtyBox:SetPoint("LEFT", qtyLabel, "RIGHT", 4, 0)
    qtyBox:SetBackdrop({ bgFile = "Interface\\Buttons\\WHITE8X8", edgeFile = "Interface\\Buttons\\WHITE8X8", edgeSize = VoidPX() })
    qtyBox:SetBackdropColor(0.1, 0.1, 0.12, 1)
    qtyBox:SetBackdropBorderColor(0.3, 0.3, 0.35, 1)
    qtyBox:SetAutoFocus(false)
    qtyBox:SetNumeric(true)
    qtyBox:SetMaxLetters(5)
    VoidUI:SetFont(qtyBox, 11, "")
    qtyBox:SetTextColor(1, 1, 1)
    qtyBox:SetTextInsets(6, 6, 0, 0)
    qtyBox:SetText("1")
    qtyBox:SetScript("OnEscapePressed", function(self) self:ClearFocus() end)
    qtyBox:SetScript("OnEnterPressed", function(self) self:ClearFocus() end)
    confirmBar._qtyBox = qtyBox

    -- Confirm button
    local confirmBtn = CreateButton(confirmBar, 100, 26, "|cff00ff00Confirm Buy|r", nil)
    confirmBtn:SetPoint("RIGHT", confirmBar, "RIGHT", -90, 0)
    confirmBar._confirmBtn = confirmBtn

    -- Cancel button
    local cancelBtn = CreateButton(confirmBar, 60, 26, "Cancel", function()
        -- A started commodity purchase must be released server-side too, or a
        -- late price event would still try to finish it.
        if pendingCommodityPurchase then
            pendingCommodityPurchase = nil
            C_AuctionHouse.CancelCommoditiesPurchase()
        end
        confirmBar:Hide()
    end)
    cancelBtn:SetPoint("LEFT", confirmBtn, "RIGHT", 6, 0)
    confirmBar._cancelBtn = cancelBtn
end

SortBrowseResults = function()
    if not ilvlSortOrder then return end
    table.sort(browseResults, function(a, b)
        local aLvl = a.ilvl or 0
        local bLvl = b.ilvl or 0
        if ilvlSortOrder == "desc" then
            return aLvl > bLvl
        else
            return aLvl < bLvl
        end
    end)
end

function BrowseSearch(text)
    if not AH.ahOpen then return end
    if not text or text == "" then return end

    browseResults = {}
    browseOffset = 0
    browseView = BROWSE_VIEW_RESULTS

    local classFilters = {}
    if selectedClassID then
        local f = { classID = selectedClassID }
        if selectedSubClassID then
            f.subClassID = selectedSubClassID
        end
        classFilters[1] = f
    end

    AH:_Enqueue(function()
        C_AuctionHouse.SendBrowseQuery({
            searchString = text,
            sorts = {{ sortOrder = Enum.AuctionHouseSortOrder.Price, reverseSort = false }},
            filters = BrowseFilters(),
            itemClassFilters = classFilters,
        })
    end)
    RefreshBrowseRows()
end

UpdateBrowseResults = function()
    if not tabFrames or not tabFrames[1] then return end
    local parent = tabFrames[1]
    if not parent._rows then return end

    browseResults = {}
    local results = C_AuctionHouse.GetBrowseResults()
    if results and #results > 0 then
        for _, r in ipairs(results) do
            local itemID = r.itemKey.itemID
          if not IsOldExpansionItem(itemID) and not IsUnusableResult(r.itemKey)
             and not IsWrongStat(itemID, r.itemKey) and not OverPrice(VoidUI.AH.SafeNum(r.minPrice)) then
            -- Two ilvl sources — take the higher (more accurate) one:
            --   itemKey.itemLevel = actual listing ilvl (M+ / raid / etc), 0 for commodities
            --   GetItemInfo = base template ilvl (correct for fixed-ilvl gear, low for variable)
            local keyIlvl = r.itemKey.itemLevel or 0
            local infoIlvl = ilvlCache[itemID]
            if not infoIlvl then
                local _, _, _, itemLevel = C_Item.GetItemInfo(itemID)
                if itemLevel and itemLevel > 0 then
                    ilvlCache[itemID] = itemLevel
                    infoIlvl = itemLevel
                end
            end
            local ilvl = math.max(keyIlvl, infoIlvl or 0)
            if ilvl == 0 then ilvl = nil end

            browseResults[#browseResults + 1] = {
                itemKey = r.itemKey,
                itemID = itemID,
                minPrice = VoidUI.AH.SafeNum(r.minPrice),
                totalQuantity = VoidUI.AH.SafeNum(r.totalQuantity) or 0,
                containsOwnerItem = r.containsOwnerItem,
                ilvl = ilvl,
            }
          end
        end
    end

    -- Apply sort if active
    if ilvlSortOrder then
        SortBrowseResults()
    end

    browseOffset = 0
    RefreshBrowseRows()
end

----------------------------------------------------------------------
-- TAB 2: Sell
----------------------------------------------------------------------
local sellPending = {}  -- {itemLocation, itemID, suggestedPrice, duration, quantity, isCommodity}

-- Sell tab bag grid state
local sellBagItems = {}       -- flat array of {bag, slot, itemID, icon, quality, count, name}
local sellListOffset = 0     -- scroll offset for sell item list
local sellBagSelected = nil  -- {bag=N, slot=N} of selected item
local SELL_LIST_VISIBLE = 20 -- visible rows in sell item list

----------------------------------------------------------------------
-- Sell tab: Bag grid helpers
----------------------------------------------------------------------
local SELL_BAG_SORT_ORDER = { [2] = 1, [4] = 2, [0] = 3, [7] = 4 }

-- Hidden tooltip for binding checks — classic addon technique, works everywhere
local scanTip = CreateFrame("GameTooltip", "VoidUI_SellScanTip", nil, "GameTooltipTemplate")

-- An item is postable on the AH only if it isn't bound. C_Item.IsBound() is the
-- reliable, localization-proof test: it returns true for Soulbound AND Warbound /
-- account-bound items (incl. "Warbound until equipped") -- none of which can be
-- listed -- so we filter them all out of the sell list. (The old code avoided
-- IsBound and matched the tooltip string "Account Bound", which 12.0 renamed to
-- "Warbound", so warbound items were slipping through.) The tooltip scan stays as
-- a fallback for quest items, which aren't always flagged as bound.
local function IsUnsellable(bag, slot)
    local loc = ItemLocation:CreateFromBagAndSlot(bag, slot)
    if not C_Item.DoesItemExist(loc) then return "gone" end
    -- WoW Forever: a tool / class item this character needs (ForeverTools.lua, VoidAH's own copy: no
    -- cross-addon reads here) stays off the Sell list. The user, 2026-11-10: the Mining Pick went up in
    -- the middle of a run of recipe listings. A deliberate shift-click still puts it on the Sell tab.
    if FOREVER_TOOL_KEPT and FOREVER_TOOL_KEPT(bag, slot) then return "tool" end   -- one copy per kind; spares stay sellable
    if C_Item.IsBound(loc) then return "bound" end
    -- "Warbound until equipped" items aren't bound yet (IsBound = false) but
    -- still can't be listed -- they leaked into the sell list.
    if C_Item.IsBoundToAccountUntilEquip and C_Item.IsBoundToAccountUntilEquip(loc) then return "warbound" end
    -- Blizzard's own "can this be posted?" check (no error popup) catches
    -- anything else the AH refuses.
    -- Only meaningful while the AH is open (it answers "no" to everything otherwise), and not while a full scan
    -- runs: from the ReplicateItems request until the scan is read, the game answers "no" for nearly every bag item
    -- (measured 2026-12-04 on WoW Forever: 25 of 30 left out 3.4 s after opening, all 30 back once the scan ended).
    -- The bound / tooltip checks below still apply then; the list is rebuilt when the scan ends (OnScanComplete).
    local fullScanOn = AH and AH.scanning and AH.scanType == "full"
    if AH and AH.ahOpen and not fullScanOn and C_AuctionHouse and C_AuctionHouse.IsSellItemValid then
        local ok, valid = pcall(C_AuctionHouse.IsSellItemValid, loc, false)
        if ok and valid == false then return "ah-says-no" end
    end
    scanTip:SetOwner(UIParent, "ANCHOR_NONE")
    scanTip:ClearLines()
    scanTip:SetBagItem(bag, slot)
    for i = 2, math.min(scanTip:NumLines(), 6) do
        local line = _G["VoidUI_SellScanTipTextLeft" .. i]
        local text = line and line:GetText()
        if text and (text == ITEM_SOULBOUND          -- "Soulbound"
            or text == ITEM_ACCOUNTBOUND              -- "Account Bound" (legacy)
            or text == ITEM_BIND_QUEST)               -- "Quest Item"
        then
            return "tooltip:" .. text
        end
    end
    return false
end

-- TEMP diagnosis (2026-12-04, the user: the Sell tab "i see very little, then go to another tab then come back and i
-- see it all", and the Relic Coffer Keys missing): every build keeps what it left out and why, and how long after the
-- AH opened it ran, in VoidUIAuctionDB.sellDiag (last 6 builds). Remove once the cause is known.
local function sellDiagStart()
    local db = VoidUIAuctionDB
    if type(db) ~= "table" then return nil end
    db.sellDiag = db.sellDiag or {}
    local d = { t = date("%H:%M:%S"), since = AH and AH.openedAt and math.floor((GetTime() - AH.openedAt) * 10) / 10 or -1,
        ahOpen = AH and AH.ahOpen and true or false, out = {}, listed = 0, slots = 0 }
    table.insert(db.sellDiag, 1, d)
    for i = #db.sellDiag, 7, -1 do db.sellDiag[i] = nil end
    return d
end

BuildSellableBagItems = function()
    wipe(sellBagItems)
    local hasUncached = false
    local diag = sellDiagStart()
    -- Stackables (mats, flasks...) split across bag slots show as ONE row with the
    -- bag total; the post uses GetAvailablePostCount so it sells all of them.
    local stackRow = {}
    -- NOTE: Do NOT access _G.VoidBags or any external addon namespace here.
    -- Cross-addon table access can propagate taint into AH POST buttons.
    -- Trash detection is done entirely with inline heuristics below.
    for bag = 0, NUM_TOTAL_EQUIPPED_BAG_SLOTS or 4 do
        local numSlots = C_Container.GetContainerNumSlots(bag)
        for slot = 1, numSlots do
            local ok, _ = pcall(function()
                local info = C_Container.GetContainerItemInfo(bag, slot)
                if not info or not info.itemID then return end
                if diag then diag.slots = diag.slots + 1 end
                local loc = ItemLocation:CreateFromBagAndSlot(bag, slot)
                if not C_Item.DoesItemExist(loc) then return end
                local why = IsUnsellable(bag, slot)
                if why then
                    if diag then diag.out[#diag.out + 1] = info.itemID .. " " .. tostring(info.itemName or "?") .. " = " .. tostring(why) end
                    return
                end
                if diag then diag.listed = diag.listed + 1 end
                local name, quality, subClassName, maxStack, icon, sellPrice, isCraftingReagent
                local st = ItemStatic(info.itemID)
                if st then
                    name, quality, subClassName, maxStack, icon, sellPrice, isCraftingReagent =
                        st.name, st.quality, st.subClassName, st.maxStack, st.icon, st.sellPrice, st.isCraftingReagent
                else
                    hasUncached = true
                end
                local merged = (maxStack or 1) > 1 and stackRow[info.itemID]
                if merged then
                    merged.count = merged.count + (info.stackCount or 1)
                    -- Profitability depends on the quantity: re-judge with the bag total.
                    if merged._profitCheck then
                        merged.isProfitable = IsProfitableOnAH(info.itemID, merged.count, sellPrice)
                        merged.section = merged.isProfitable and "ah" or "vt"
                    end
                    return
                end
                local _, _, _, _, instIcon, classID = GetItemInfoInstant(info.itemID)

                -- Section membership:
                --   "vt"   = Vendor Trash: quality 0 (grey), OR a scanned non-prof
                --           tradegood that came back below the AH floor.
                --   "ah"   = Auction House: non-prof tradegood/reagent that is
                --           either unscanned (no AH data yet — keep visible for
                --           Scan T) or scanned + above floor.
                --   "main" = items you use (gear, consumables, prof mats, etc.)
                local q = quality or info.quality or 1
                local qty = info.stackCount or 1
                local section = "main"
                local isProfitable = false
                local profitCheck = false   -- section came from IsProfitableOnAH (quantity-dependent)

                if q == 0 then
                    section = "vt"
                elseif classID == 7 or isCraftingReagent then
                    local profs = GetPlayerProfs()
                    local playerUses = false
                    if subClassName then
                        local profsForSub = REAGENT_TO_PROF[subClassName]
                        if profsForSub then
                            for prof in pairs(profsForSub) do
                                if profs[prof] then
                                    playerUses = true
                                    break
                                end
                            end
                        end
                    end
                    -- WoW Forever: a Forever recipe of one of your professions uses it (Tigerseye
                    -- for a blacksmith; the subclass map says Jewelcrafting only). Audit 2026-11-09.
                    local fUsers = FOREVER_REAGENTS and FOREVER_REAGENTS[info.itemID]
                    if fUsers and not playerUses then
                        for prof in pairs(fUsers) do
                            if profs[prof] then playerUses = true; break end
                        end
                    end
                    if not playerUses then
                        local ahPrice = AH and AH.GetPrice and AH:GetPrice(info.itemID) or nil
                        if ahPrice then
                            -- We have scan data — classify by profitability.
                            profitCheck = true
                            if IsProfitableOnAH(info.itemID, qty, sellPrice) then
                                section = "ah"
                                isProfitable = true
                            else
                                -- Known below the floor: demote to VT so it
                                -- doesn't clutter the Auction House section.
                                section = "vt"
                            end
                        else
                            -- No AH data yet: keep in AH so Scan T picks it up.
                            section = "ah"
                        end
                    end
                end

                local row = {
                    bag = bag,
                    slot = slot,
                    itemID = info.itemID,
                    icon = icon or instIcon or info.iconFileID or 134400,
                    quality = q,
                    count = qty,
                    name = name or info.itemName or ("Item " .. info.itemID),
                    classID = classID or 99,
                    section = section,
                    isProfitable = isProfitable,
                    _profitCheck = profitCheck,
                }
                sellBagItems[#sellBagItems + 1] = row
                if (maxStack or 1) > 1 then stackRow[info.itemID] = row end
            end)
        end
    end
    -- Sort: section order (main -> ah -> vt). Within AH, profitable first.
    -- Within each sub-group: classID order, then alpha.
    local SECTION_ORDER = { main = 1, ah = 2, vt = 3 }
    table.sort(sellBagItems, function(a, b)
        local sa = SECTION_ORDER[a.section or "main"] or 1
        local sb = SECTION_ORDER[b.section or "main"] or 1
        if sa ~= sb then return sa < sb end
        if a.section == "ah" and b.section == "ah" then
            if (a.isProfitable and 1 or 0) ~= (b.isProfitable and 1 or 0) then
                return a.isProfitable
            end
        end
        local oa = SELL_BAG_SORT_ORDER[a.classID] or 5
        local ob = SELL_BAG_SORT_ORDER[b.classID] or 5
        if oa ~= ob then return oa < ob end
        return a.name < b.name
    end)

    -- Insert visual section dividers: one before first "ah" item, one before first "vt" item
    local firstAH, firstVT
    local ahCount, vtCount, profCount = 0, 0, 0
    for i, item in ipairs(sellBagItems) do
        if item.section == "ah" then
            if not firstAH then firstAH = i end
            ahCount = ahCount + 1
            if item.isProfitable then profCount = profCount + 1 end
        elseif item.section == "vt" then
            if not firstVT then firstVT = i end
            vtCount = vtCount + 1
        end
    end

    -- Insert VT divider first (higher index), then AH divider, so indices don't shift
    if firstVT then
        table.insert(sellBagItems, firstVT, {
            isDivider = true,
            isVTHeader = true,
            name = "-- Vendor Trash — " .. vtCount .. " items --",
        })
    end
    if firstAH then
        local subtitle = ahCount .. " items"
        if profCount > 0 then
            subtitle = subtitle .. " — " .. profCount .. " above floor"
        end
        table.insert(sellBagItems, firstAH, {
            isDivider = true,
            isAHHeader = true,
            name = "-- Auction House — " .. subtitle .. " --",
        })
    end
    -- Deferred retry: if any items had uncached GetItemInfo, rebuild once more shortly. At most SELL_UNCACHED_TRIES
    -- in a row: an item the game never answers for kept this going every 0.5 s (no redraw loops on data events).
    if hasUncached then
        sellUncachedTries = sellUncachedTries + 1
        if sellUncachedTries <= SELL_UNCACHED_TRIES then QueueSellRebuild() end
    else
        sellUncachedTries = 0
    end
end

-- What the Sell list shows, as one string: a rebuild that changes nothing isn't drawn again.
local function SellSignature()
    local parts = {}
    for i, it in ipairs(sellBagItems) do
        if it.isDivider then
            parts[i] = it.name
        else
            -- bag + slot too: the rows click through to them (a stack moved to another slot must redraw, Sol 12-04)
            parts[i] = table.concat({ it.bag, it.slot, it.itemID, it.count, it.section or "", it.name, it.quality or "",
                tostring(AH and AH.GetPrice and AH:GetPrice(it.itemID) or "") }, ":")
        end
    end
    return table.concat(parts, "|")
end

-- Every automatic Sell-list update (bags changing, the scan ending, item info arriving) goes through here: one
-- rebuild per burst, and drawn only when what you see changes. The user, 2026-12-04, saw it flicker when a scan
-- ended: 4 rebuilds in 2 s (tab, item-info retry, scan end, retry). A click (tab, floor, after a post) still redraws
-- at once.
QueueSellRebuild = function()
    if sellRebuildPending then return end
    sellRebuildPending = true
    C_Timer.After(SELL_REBUILD_DELAY, function()
        sellRebuildPending = false
        if not (panel and panel:IsShown() and activeTab == 2) then return end
        BuildSellableBagItems()
        if SellSignature() ~= sellShownSig then RefreshSellItemList() end
    end)
end

local function CreateSellItemRow(parent, index)
    local row = CreateFrame("Button", nil, parent)

    local even = (index % 2 == 0)
    local bgVal = even and 0.14 or 0.10

    local bg = row:CreateTexture(nil, "BACKGROUND")
    bg:SetAllPoints()
    bg:SetColorTexture(bgVal, bgVal, bgVal, 0.9)
    row._bg = bg
    row._bgR, row._bgG, row._bgB, row._bgA = bgVal, bgVal, bgVal, 0.9

    row:SetScript("OnEnter", function(self)
        if self._isDivider then return end  -- no hover effect on section headers
        bg:SetColorTexture(0.20, 0.20, 0.28, 1)
        if self._bagID and self._slotID then
            AH.ListTooltip(self)
            GameTooltip:SetBagItem(self._bagID, self._slotID)
            GameTooltip:Show()
        end
    end)
    row:SetScript("OnLeave", function(self)
        bg:SetColorTexture(self._bgR, self._bgG, self._bgB, self._bgA)
        GameTooltip:Hide()
    end)
    row:SetScript("OnClick", function(self)
        local bag, slot = self._bagID, self._slotID
        if not bag or not slot then return end
        local loc = ItemLocation:CreateFromBagAndSlot(bag, slot)
        if loc and C_Item.DoesItemExist(loc) then
            sellBagSelected = { bag = bag, slot = slot }
            SellTab_SetItem(tabFrames[2], loc)
        end
    end)

    -- Icon
    local icon = row:CreateTexture(nil, "ARTWORK")
    icon:SetSize(20, 20)
    icon:SetPoint("LEFT", 4, 0)
    icon:SetTexCoord(0.08, 0.92, 0.08, 0.92)
    row._icon = icon

    -- Name
    local name = row:CreateFontString(nil, "OVERLAY")
    VoidUI:SetFont(name, 10, "")
    name:SetPoint("LEFT", icon, "RIGHT", 6, 0)
    name:SetWidth(220)
    name:SetJustifyH("LEFT")
    name:SetWordWrap(false)
    row._name = name

    -- Quantity
    local qty = row:CreateFontString(nil, "OVERLAY")
    VoidUI:SetFont(qty, 10, "")
    qty:SetTextColor(0.9, 0.9, 0.9)
    qty:SetPoint("LEFT", row, "LEFT", 250, 0)
    qty:SetWidth(40)
    qty:SetJustifyH("CENTER")
    row._qty = qty

    -- Price
    local price = row:CreateFontString(nil, "OVERLAY")
    VoidUI:SetFont(price, 10, "")
    price:SetTextColor(1, 1, 1)
    price:SetPoint("LEFT", row, "LEFT", 300, 0)
    price:SetWidth(140)
    price:SetJustifyH("RIGHT")
    row._price = price

    -- Floor EditBox (only shown on the AH/VT divider row)
    local floorLabel = row:CreateFontString(nil, "OVERLAY")
    VoidUI:SetFont(floorLabel, 10, "OUTLINE")
    floorLabel:SetText("Floor:")
    floorLabel:SetTextColor(1, 0.82, 0.30)
    floorLabel:SetPoint("RIGHT", row, "RIGHT", -140, 0)
    floorLabel:Hide()
    row._floorLabel = floorLabel

    local floorBox = CreateFrame("EditBox", nil, row, "BackdropTemplate")
    floorBox:SetSize(45, 18)
    floorBox:SetPoint("LEFT", floorLabel, "RIGHT", 4, 0)
    floorBox:SetAutoFocus(false)
    floorBox:SetNumeric(true)
    floorBox:SetMaxLetters(6)
    floorBox:SetFontObject("GameFontHighlightSmall")
    floorBox:SetJustifyH("CENTER")
    floorBox:SetBackdrop({
        bgFile = "Interface\\Buttons\\WHITE8X8",
        edgeFile = "Interface\\Buttons\\WHITE8X8",
        edgeSize = VoidPX(),
    })
    floorBox:SetBackdropColor(0.05, 0.05, 0.07, 0.95)
    floorBox:SetBackdropBorderColor(0.25, 0.60, 0.85, 1)
    local goldSuffix = floorBox:CreateFontString(nil, "OVERLAY")
    VoidUI:SetFont(goldSuffix, 10, "OUTLINE")
    goldSuffix:SetText("g")
    goldSuffix:SetTextColor(1, 0.84, 0.00)
    goldSuffix:SetPoint("LEFT", floorBox, "RIGHT", 2, 0)
    floorBox:SetScript("OnEscapePressed", function(self) self:ClearFocus() end)
    floorBox:SetScript("OnEnterPressed", function(self)
        local txt = self:GetText()
        local g = tonumber(txt) or TRASH_MIN_FLOOR_DEFAULT_GOLD
        SetTrashFloorGold(g)
        self:ClearFocus()
        if panel and panel:IsShown() then
            BuildSellableBagItems()
            RefreshSellItemList()
        end
        print("|cff00c7ff[VoidAH]|r AH/VT floor set to " .. g .. "g.")
    end)
    floorBox:Hide()
    row._floorBox = floorBox

    -- Scan button (only shown on the AH/VT divider row)
    local scanBtn = CreateFrame("Button", nil, row, "BackdropTemplate")
    scanBtn:SetSize(60, 18)
    scanBtn:SetPoint("RIGHT", row, "RIGHT", -8, 0)
    scanBtn:SetBackdrop({
        bgFile = "Interface\\Buttons\\WHITE8X8",
        edgeFile = "Interface\\Buttons\\WHITE8X8",
        edgeSize = VoidPX(),
    })
    scanBtn:SetBackdropColor(0.12, 0.40, 0.60, 0.9)
    scanBtn:SetBackdropBorderColor(0.25, 0.70, 0.95, 1)
    local scanText = scanBtn:CreateFontString(nil, "OVERLAY")
    VoidUI:SetFont(scanText, 10, "OUTLINE")
    scanText:SetPoint("CENTER")
    scanText:SetText("Scan T")
    scanText:SetTextColor(1, 1, 1)
    scanBtn._label = scanText
    scanBtn:SetScript("OnEnter", function(self)
        self:SetBackdropColor(0.20, 0.55, 0.80, 0.95)
    end)
    scanBtn:SetScript("OnLeave", function(self)
        self:SetBackdropColor(0.12, 0.40, 0.60, 0.9)
    end)
    scanBtn:SetScript("OnClick", function()
        if ScanTrashItems then ScanTrashItems() end
    end)
    scanBtn:Hide()
    row._scanBtn = scanBtn

    row:Hide()
    return row
end

RefreshSellItemList = function()
    if not tabFrames or not tabFrames[2] then return end
    local parent = tabFrames[2]
    local rows = parent._sellItemRows
    if not rows then return end

    sellShownSig = SellSignature()
    local total = #sellBagItems
    local maxOffset = math.max(total - SELL_LIST_VISIBLE, 0)
    sellListOffset = math.max(0, math.min(sellListOffset, maxOffset))

    local cfg = VoidUI:GetModuleConfig("Auction")

    for i = 1, SELL_LIST_VISIBLE do
        local row = rows[i]
        if not row then break end
        local dataIdx = sellListOffset + i
        local item = sellBagItems[dataIdx]
        if item and item.isDivider then
            -- Section header row (not clickable/selectable)
            row._bagID = nil
            row._slotID = nil
            row._isDivider = true
            row._icon:SetTexture(nil)
            row._name:SetTextColor(1, 0.55, 0.10)
            row._name:SetText("|cffff8c1a" .. item.name .. "|r")
            row._qty:SetText("")
            row._price:SetText("")
            row._bgR, row._bgG, row._bgB, row._bgA = 0.18, 0.10, 0.05, 0.85
            row._bg:SetColorTexture(0.18, 0.10, 0.05, 0.85)
            -- Show the scan button + floor editbox ONLY on the Auction House header
            if item.isAHHeader and row._scanBtn then
                if trashScanState then
                    local pct = (trashScanState.total > 0)
                        and math.floor((trashScanState.done / trashScanState.total) * 100)
                        or 0
                    row._scanBtn._label:SetText(pct .. "%")
                else
                    row._scanBtn._label:SetText("Scan T")
                end
                row._scanBtn:Show()
                if row._floorBox then
                    local floorGold = math.floor(GetTrashFloorCopper() / 10000)
                    if not row._floorBox:HasFocus() then
                        row._floorBox:SetText(tostring(floorGold))
                    end
                    row._floorBox:Show()
                    row._floorLabel:Show()
                end
            elseif row._scanBtn then
                row._scanBtn:Hide()
                if row._floorBox then
                    row._floorBox:Hide()
                    row._floorLabel:Hide()
                end
            end
            row:Show()
        elseif item then
            if row._scanBtn then row._scanBtn:Hide() end
            if row._floorBox then
                row._floorBox:Hide()
                row._floorLabel:Hide()
            end
            row._bagID = item.bag
            row._slotID = item.slot
            row._isDivider = nil
            row._icon:SetTexture(item.icon)

            -- Name colored by quality (trash items get a prefix tag)
            local r, g, b = C_Item.GetItemQualityColor(item.quality)
            if r then
                row._name:SetTextColor(r, g, b)
            else
                row._name:SetTextColor(1, 1, 1)
            end
            local displayName = item.name
            if item.section == "ah" then
                displayName = "|cff4db8e8[AH]|r " .. item.name
            elseif item.section == "vt" then
                displayName = "|cff888888[VT]|r " .. item.name
            end
            row._name:SetText(displayName)

            -- Quantity
            row._qty:SetText(item.count > 1 and tostring(item.count) or "1")

            -- Price from DB with the same undercut the post box uses (this list
            -- took a flat 1s off, so every Forever item under 1s showed 1c)
            local price = AH:GetPrice(item.itemID)
            if price then
                row._price:SetText(VoidUI:FormatMoney(UndercutPrice(price, cfg, IsItemListing(item.bag, item.slot))))
            else
                row._price:SetText("|cff666666no data|r")
            end

            -- Selected highlight
            local isSelected = sellBagSelected and sellBagSelected.bag == item.bag and sellBagSelected.slot == item.slot
            if isSelected then
                row._bgR, row._bgG, row._bgB, row._bgA = 0.0, 0.25, 0.30, 0.9
                row._bg:SetColorTexture(0.0, 0.25, 0.30, 0.9)
            else
                local even = (i % 2 == 0)
                local bgVal = even and 0.14 or 0.10
                row._bgR, row._bgG, row._bgB, row._bgA = bgVal, bgVal, bgVal, 0.9
                row._bg:SetColorTexture(bgVal, bgVal, bgVal, 0.9)
            end

            row:Show()
        else
            row._bagID = nil
            row._slotID = nil
            row._isDivider = nil
            if row._scanBtn then row._scanBtn:Hide() end
            if row._floorBox then
                row._floorBox:Hide()
                row._floorLabel:Hide()
            end
            row:Hide()
        end
    end

    -- Scroll indicator
    if parent._sellScrollTrack then
        if total > SELL_LIST_VISIBLE then
            local pct = maxOffset > 0 and (sellListOffset / maxOffset) or 0
            local trackH = parent._sellScrollTrack:GetHeight()
            local thumbH = parent._sellScrollThumb:GetHeight()
            parent._sellScrollThumb:ClearAllPoints()
            parent._sellScrollThumb:SetPoint("TOP", parent._sellScrollTrack, "TOP", 0, -pct * (trackH - thumbH))
            parent._sellScrollTrack:Show()
            parent._sellScrollThumb:Show()
        else
            parent._sellScrollTrack:Hide()
            parent._sellScrollThumb:Hide()
        end
    end

    -- Update count in header (exclude divider rows from the count)
    if parent._sellBagCount then
        local itemCount = 0
        for _, it in ipairs(sellBagItems) do
            if it and not it.isDivider then itemCount = itemCount + 1 end
        end
        parent._sellBagCount:SetText("|cff00ffffSellable Items|r |cff888888(" .. itemCount .. ")|r")
    end
end

function BuildSellTab(parent)
    -- Item display area
    local itemFrame = CreateFrame("Frame", nil, parent, "BackdropTemplate")
    itemFrame:SetSize(380, 200)
    itemFrame:SetPoint("TOPLEFT", 20, -10)
    VoidUI:CreateBackdrop(itemFrame, 0.06, 0.06, 0.06, 0.9)
    parent._itemFrame = itemFrame

    local dropLabel = itemFrame:CreateFontString(nil, "OVERLAY")
    VoidUI:SetFont(dropLabel, 11, "")
    -- Sits where the item icon/name appear (the price row below is always
    -- visible, so a CENTER anchor drew this text underneath the duration buttons).
    dropLabel:SetPoint("TOP", 0, -28)
    dropLabel:SetText("|cff555555Pick an item from the list, or drag one here to sell it|r")
    parent._dropLabel = dropLabel

    -- Drop box (the user, 2026-11-10: "we need a drop box though in case someone wants to sell it, for
    -- example i get a better pole"): drag any bag item here, kept tools included, to sell it on purpose.
    -- Same as Blizzard's sell frame: take the cursor's item location, then put the item back.
    itemFrame:EnableMouse(true)
    local function TakeCursorItem()
        local item = C_Cursor and C_Cursor.GetCursorItem and C_Cursor.GetCursorItem()
        if item and item.IsBagAndSlot and item:IsBagAndSlot() then
            ClearCursor()
            SellTab_SetItem(parent, item)
        end
    end
    itemFrame:SetScript("OnReceiveDrag", TakeCursorItem)
    itemFrame:SetScript("OnMouseUp", function() if GetCursorInfo() == "item" then TakeCursorItem() end end)

    -- Item icon + name
    local sellIcon = itemFrame:CreateTexture(nil, "ARTWORK")
    sellIcon:SetSize(40, 40)
    sellIcon:SetPoint("TOPLEFT", 10, -10)
    sellIcon:SetTexCoord(0.08, 0.92, 0.08, 0.92)
    sellIcon:Hide()
    parent._sellIcon = sellIcon

    local sellName = itemFrame:CreateFontString(nil, "OVERLAY")
    VoidUI:SetFont(sellName, 12, "")
    sellName:SetPoint("TOPLEFT", sellIcon, "TOPRIGHT", 8, -2)
    sellName:SetWidth(300)
    sellName:SetJustifyH("LEFT")
    parent._sellName = sellName

    local sellInfo = itemFrame:CreateFontString(nil, "OVERLAY")
    VoidUI:SetFont(sellInfo, 10, "")
    sellInfo:SetPoint("TOPLEFT", sellName, "BOTTOMLEFT", 0, -4)
    sellInfo:SetWidth(300)
    sellInfo:SetJustifyH("LEFT")
    parent._sellInfo = sellInfo

    -- Form grid: labels in one column, inputs in another, rows 28px apart
    -- (inputs and buttons are 22px tall; rows chained 10px under the label's
    -- text made the price boxes overlap the duration buttons and those the
    -- quantity box). Everything has to end inside the 380px frame.
    local LABEL_X, INPUT_X = 10, 92
    local ROW_PRICE, ROW_DUR, ROW_QTY = -70, -98, -126
    local function RowLabel(text, y)
        local fs = itemFrame:CreateFontString(nil, "OVERLAY")
        VoidUI:SetFont(fs, 10, "")
        fs:SetPoint("LEFT", itemFrame, "TOPLEFT", LABEL_X, y)
        fs:SetText(text)
        return fs
    end

    -- Price input area
    local priceLabel = RowLabel("Price per unit:", ROW_PRICE)
    parent._priceLabel = priceLabel

    local goldBox = CreateEditBox(itemFrame, 52, 22, "Gold")
    goldBox:SetPoint("LEFT", itemFrame, "TOPLEFT", INPUT_X, ROW_PRICE)
    goldBox:SetNumeric(true)
    parent._goldBox = goldBox

    local goldSuffix = itemFrame:CreateFontString(nil, "OVERLAY")
    VoidUI:SetFont(goldSuffix, 10, "")
    goldSuffix:SetPoint("LEFT", goldBox, "RIGHT", 2, 0)
    goldSuffix:SetText("|cffffd700g|r")

    local silverBox = CreateEditBox(itemFrame, 34, 22, "Sv")
    silverBox:SetPoint("LEFT", goldSuffix, "RIGHT", 4, 0)
    silverBox:SetNumeric(true)
    parent._silverBox = silverBox

    local silverSuffix = itemFrame:CreateFontString(nil, "OVERLAY")
    VoidUI:SetFont(silverSuffix, 10, "")
    silverSuffix:SetPoint("LEFT", silverBox, "RIGHT", 2, 0)
    silverSuffix:SetText("|cffc0c0c0s|r")

    local copperBox = CreateEditBox(itemFrame, 34, 22, "Cu")
    copperBox:SetPoint("LEFT", silverSuffix, "RIGHT", 4, 0)
    copperBox:SetNumeric(true)
    parent._copperBox = copperBox

    local copperSuffix = itemFrame:CreateFontString(nil, "OVERLAY")
    VoidUI:SetFont(copperSuffix, 10, "")
    copperSuffix:SetPoint("LEFT", copperBox, "RIGHT", 2, 0)
    copperSuffix:SetText("|cffeda55fc|r")

    -- Typing a price (userInput) marks it as the player's: live search results
    -- for this item then stop overwriting it (ApplySellLivePrice).
    for _, box in ipairs({ goldBox, silverBox, copperBox }) do
        box:HookScript("OnTextChanged", function(_, userInput)
            if userInput then sellPending._priceEdited = true end
        end)
    end

    -- % undercut input — recomputes price from current market when changed.
    -- IMPORTANT: build WITHOUT a placeholder arg, because CreateEditBox sets
    -- its own OnTextChanged for placeholder show/hide that would conflict
    -- with our recalc handler.
    local undercutBox = CreateEditBox(itemFrame, 30, 22, nil)
    undercutBox:SetPoint("LEFT", copperSuffix, "RIGHT", 12, 0)
    undercutBox:SetNumeric(false)  -- allow decimal like 2.5
    parent._undercutBox = undercutBox

    local undercutSuffix = itemFrame:CreateFontString(nil, "OVERLAY")
    VoidUI:SetFont(undercutSuffix, 10, "")
    undercutSuffix:SetPoint("LEFT", undercutBox, "RIGHT", 2, 0)
    undercutSuffix:SetText("|cffffd700% undercut|r")

    -- Initialize cfg.undercutPercent IMMEDIATELY so the very first item
    -- selection uses the % path (not the legacy copper undercut fallback).
    do
        local cfg = VoidUI:GetModuleConfig("Auction")
        if cfg.undercutPercent == nil then cfg.undercutPercent = 5 end
        undercutBox:SetText(tostring(cfg.undercutPercent))
    end

    -- Recalc price boxes when % changes — bound function used by all
    -- commit triggers (typing, Enter, focus-lost) for consistency.
    local function CommitUndercutChange()
        local pct = tonumber(undercutBox:GetText())
        if not pct or pct < 0 then return end
        local cfg = VoidUI:GetModuleConfig("Auction")
        cfg.undercutPercent = pct
        if not sellPending.itemID then return end
        local marketPrice = AH:GetPrice(sellPending.itemID)
        if not marketPrice or marketPrice <= 0 then return end
        local newPrice = UndercutPrice(marketPrice, cfg, sellPending.isItem)
        -- the % undercut is the "Sell fast" price: the plan follows it, and that's the goal now (Sol 11-22)
        if sellPending._planIn and sellPending._planIn.id == sellPending.itemID then sellPending._planIn.fast = newPrice end
        cfg.sellGoal = "fast"
        parent._goldBox:SetText(tostring(math.floor(newPrice / 10000)))
        parent._silverBox:SetText(tostring(math.floor((newPrice % 10000) / 100)))
        parent._copperBox:SetText(tostring(newPrice % 100))
        sellPending._priceEdited = nil   -- the player chose %-pricing again
    end
    undercutBox:SetScript("OnTextChanged",    CommitUndercutChange)
    undercutBox:SetScript("OnEnterPressed",   function(self) self:ClearFocus(); CommitUndercutChange() end)
    undercutBox:SetScript("OnEditFocusLost",  CommitUndercutChange)

    -- Duration buttons
    local durLabel = RowLabel("Duration:", ROW_DUR)
    parent._durLabel = durLabel

    local durations = { { 12, "12h" }, { 24, "24h" }, { 48, "48h" } }
    local durButtons = {}
    -- Post* take duration as a luaIndex: 1=12h, 2=24h, 3=48h (Blizzard's sell
    -- frame). Verified live 2026-10-23: the old 0-based "48h" (2) posted auctions
    -- with 86,399s left = 24h. (Posts that failed that day were the copper bug.)
    sellPending.duration = 3
    for di, d in ipairs(durations) do
        local dbtn = CreateButton(itemFrame, 50, 22, d[2], function()
            sellPending.duration = di
            if UpdateSellBreakdown then UpdateSellBreakdown(parent) end
            for j, b in ipairs(durButtons) do
                if j == di then
                    b._bg:SetColorTexture(0, 0.55, 0.55, 1)
                else
                    b._bg:SetColorTexture(0.15, 0.15, 0.15, 1)
                end
            end
        end)
        dbtn:SetPoint("LEFT", itemFrame, "TOPLEFT", INPUT_X + (di - 1) * 56, ROW_DUR)
        durButtons[di] = dbtn
    end
    durButtons[3]._bg:SetColorTexture(0, 0.55, 0.55, 1)  -- default 48h
    parent._durButtons = durButtons

    -- Quantity
    RowLabel("Quantity:", ROW_QTY)

    local qtyBox = CreateEditBox(itemFrame, 52, 22, "1")
    qtyBox:SetPoint("LEFT", itemFrame, "TOPLEFT", INPUT_X, ROW_QTY)
    qtyBox:SetNumeric(true)
    parent._qtyBox = qtyBox

    -- Deposit info
    local depositText = itemFrame:CreateFontString(nil, "OVERLAY")
    VoidUI:SetFont(depositText, 10, "")
    depositText:SetPoint("TOPLEFT", itemFrame, "TOPLEFT", LABEL_X, ROW_QTY - 18)
    depositText:SetWidth(360)
    depositText:SetJustifyH("LEFT")
    depositText:SetWordWrap(true)
    depositText:SetSpacing(2)
    depositText:SetText("")
    parent._depositText = depositText
    -- What this listing costs and earns (VoidAH_Money): redrawn on every price,
    -- quantity or duration change.
    for _, box in ipairs({ parent._goldBox, parent._silverBox, parent._copperBox, qtyBox }) do
        if box then box:HookScript("OnTextChanged", function() UpdateSellBreakdown(parent) end) end
    end

    -- POST button (hardware event — calls PostItem/PostCommodity in OnClick)
    local postBtn = CreateFrame("Button", "VoidUI_AH_PostButton", parent)
    postBtn:SetSize(380, 36)
    postBtn:SetPoint("TOPLEFT", itemFrame, "BOTTOMLEFT", 0, -8)

    local postBg = postBtn:CreateTexture(nil, "BACKGROUND")
    postBg:SetAllPoints()
    postBg:SetColorTexture(0.0, 0.4, 0.2, 1)
    postBtn._bg = postBg

    local postText = postBtn:CreateFontString(nil, "OVERLAY")
    VoidUI:SetFont(postText, 12, "OUTLINE")
    postText:SetPoint("CENTER")
    postText:SetText("|cffffffffPost Auction|r")

    postBtn:SetScript("OnClick", function()
        SellTab_PostAuction(parent)
    end)
    postBtn:SetScript("OnEnter", function() postBg:SetColorTexture(0.0, 0.5, 0.3, 1) end)
    postBtn:SetScript("OnLeave", function() postBg:SetColorTexture(0.0, 0.4, 0.2, 1) end)
    parent._postBtn = postBtn

    -- Recent Posts (below Post button, left side)
    local recentLabel = parent:CreateFontString(nil, "OVERLAY")
    VoidUI:SetFont(recentLabel, 10, "OUTLINE")
    recentLabel:SetPoint("TOPLEFT", postBtn, "BOTTOMLEFT", 0, -10)
    recentLabel:SetText("|cff00ffffRecent Posts|r")

    parent._recentPosts = {}
    parent._recentLabel = recentLabel

    for i = 1, 3 do
        local fs = parent:CreateFontString(nil, "OVERLAY")
        VoidUI:SetFont(fs, 9, "")
        fs:SetPoint("TOPLEFT", recentLabel, "BOTTOMLEFT", 0, -2 - (i - 1) * 16)
        fs:SetWidth(370)
        fs:SetJustifyH("LEFT")
        fs:SetWordWrap(false)
        fs:SetText("")
        parent._recentPosts[i] = fs
    end

    -- What sells (economy steps 1-2): the market's sales from your scans, and how YOUR listings of this item did
    local salesLabel = parent:CreateFontString(nil, "OVERLAY")
    VoidUI:SetFont(salesLabel, 10, "OUTLINE")
    salesLabel:SetPoint("TOPLEFT", parent._recentPosts[3], "BOTTOMLEFT", 0, -14)
    salesLabel:SetText("|cff00ffffWhat sells|r")
    salesLabel:Hide()
    parent._salesLabel = salesLabel
    local salesText = parent:CreateFontString(nil, "OVERLAY")
    VoidUI:SetFont(salesText, 9, "")
    salesText:SetPoint("TOPLEFT", salesLabel, "BOTTOMLEFT", 0, -3)
    salesText:SetWidth(370)
    salesText:SetJustifyH("LEFT")
    salesText:SetWordWrap(true)
    salesText:SetSpacing(2)
    salesText:SetText("")
    parent._salesText = salesText

    -- step 3: pick a goal. Each button shows its price and how long it should take; a click puts that price in the
    -- boxes and keeps the goal for the next item.
    local function PickGoal(goal)
        local plan = sellPending._lastPlan
        local opt = plan and plan[goal]
        if not opt then return end
        VoidUI:GetModuleConfig("Auction").sellGoal = goal
        sellPending._priceEdited = nil   -- a goal picked: its price follows the plan again, not a typed one (Sol 11-22)
        local p = opt.price
        sellPending._applyingGoal = true
        parent._goldBox:SetText(tostring(math.floor(p / 10000)))
        parent._silverBox:SetText(tostring(math.floor((p % 10000) / 100)))
        parent._copperBox:SetText(tostring(p % 100))
        sellPending._applyingGoal = nil
        UpdateSellBreakdown(parent)
    end
    local fastBtn = CreateButton(parent, 182, 22, "", function() PickGoal("fast") end)
    fastBtn:SetPoint("TOPLEFT", salesText, "BOTTOMLEFT", 0, -6)
    fastBtn:Hide()
    local bestBtn = CreateButton(parent, 182, 22, "", function() PickGoal("best") end)
    bestBtn:SetPoint("LEFT", fastBtn, "RIGHT", 6, 0)
    bestBtn:Hide()
    parent._fastBtn, parent._bestBtn = fastBtn, bestBtn
    local planNote = parent:CreateFontString(nil, "OVERLAY")
    VoidUI:SetFont(planNote, 9, "")
    planNote:SetPoint("TOPLEFT", fastBtn, "BOTTOMLEFT", 0, -6)
    planNote:SetWidth(370)
    planNote:SetJustifyH("LEFT")
    planNote:SetWordWrap(true)
    planNote:SetSpacing(2)
    planNote:SetText("")
    parent._planNote = planNote

    -- Sellable Items header (right side)
    local sellBagHeader = parent:CreateFontString(nil, "OVERLAY")
    VoidUI:SetFont(sellBagHeader, 11, "OUTLINE")
    sellBagHeader:SetPoint("TOPLEFT", 420, -4)
    sellBagHeader:SetText("|cff00ffffSellable Items|r |cff888888(0)|r")
    parent._sellBagCount = sellBagHeader

    -- Column headers
    local sellColHeader = CreateFrame("Frame", nil, parent)
    sellColHeader:SetPoint("TOPLEFT", 420, -20)
    sellColHeader:SetSize(460, 18)
    local sellColBg = sellColHeader:CreateTexture(nil, "BACKGROUND")
    sellColBg:SetAllPoints()
    sellColBg:SetColorTexture(0.1, 0.1, 0.1, 0.8)

    local sellCols = {
        { "Item", "LEFT", 28, 220 },
        { "Qty", "CENTER", 250, 40 },
        { "Price", "RIGHT", 300, 140 },
    }
    for _, col in ipairs(sellCols) do
        local fs = sellColHeader:CreateFontString(nil, "OVERLAY")
        VoidUI:SetFont(fs, 9, "OUTLINE")
        fs:SetTextColor(0.67, 0.67, 0.67)
        fs:SetPoint("LEFT", col[3], 0)
        fs:SetWidth(col[4])
        fs:SetJustifyH(col[2])
        fs:SetText(col[1])
    end

    -- List area
    local listArea = CreateFrame("Frame", nil, parent)
    listArea:SetPoint("TOPLEFT", 420, -40)
    listArea:SetPoint("BOTTOMRIGHT", -14, 4)

    -- Create row pool
    parent._sellItemRows = {}
    for i = 1, SELL_LIST_VISIBLE do
        local row = CreateSellItemRow(listArea, i)
        row:SetSize(460, ROW_HEIGHT)
        row:SetPoint("TOPLEFT", listArea, "TOPLEFT", 0, -(i - 1) * ROW_HEIGHT)
        parent._sellItemRows[i] = row
    end

    -- Mouse wheel scroll on list
    listArea:EnableMouseWheel(true)
    listArea:SetScript("OnMouseWheel", function(self, delta)
        local total = #sellBagItems
        local maxOffset = math.max(total - SELL_LIST_VISIBLE, 0)
        sellListOffset = math.max(0, math.min(sellListOffset - delta * 3, maxOffset))
        RefreshSellItemList()
    end)
    for _, row in ipairs(parent._sellItemRows) do
        row:EnableMouseWheel(true)
        row:SetScript("OnMouseWheel", function(self, delta)
            local total = #sellBagItems
            local maxOffset = math.max(total - SELL_LIST_VISIBLE, 0)
            sellListOffset = math.max(0, math.min(sellListOffset - delta * 3, maxOffset))
            RefreshSellItemList()
        end)
    end

    -- Scroll indicator (right edge of list)
    local scrollTrack = CreateFrame("Frame", nil, listArea)
    scrollTrack:SetWidth(4)
    scrollTrack:SetPoint("TOPRIGHT", listArea, "TOPRIGHT", 0, 0)
    scrollTrack:SetPoint("BOTTOMRIGHT", listArea, "BOTTOMRIGHT", 0, 0)
    local trackBg = scrollTrack:CreateTexture(nil, "BACKGROUND")
    trackBg:SetAllPoints()
    trackBg:SetColorTexture(0.15, 0.15, 0.15, 0.5)
    scrollTrack:Hide()
    parent._sellScrollTrack = scrollTrack

    local scrollThumb = scrollTrack:CreateTexture(nil, "ARTWORK")
    scrollThumb:SetWidth(4)
    scrollThumb:SetHeight(30)
    scrollThumb:SetPoint("TOP", scrollTrack, "TOP", 0, 0)
    scrollThumb:SetColorTexture(0, 0.55, 0.55, 0.8)
    scrollThumb:Hide()
    parent._sellScrollThumb = scrollThumb
end

local sellSelectSeq = 0  -- bumped on every pick; a delayed retry for an older pick is dropped

function SellTab_SetItem(parent, itemLocation)
    sellSelectSeq = sellSelectSeq + 1
    local mySeq = sellSelectSeq
    if not itemLocation or not C_Item.DoesItemExist(itemLocation) then return end

    local itemID = C_Item.GetItemID(itemLocation)
    if not itemID then return end

    local itemName, itemLink, quality, _, _, _, _, _, _, itemTexture = C_Item.GetItemInfo(itemID)
    if not itemName then
        -- Item info not cached yet, retry (unless another item was picked meanwhile)
        C_Timer.After(0.3, function()
            if mySeq ~= sellSelectSeq then return end
            SellTab_SetItem(parent, itemLocation)
        end)
        return
    end

    local count = C_Item.GetStackCount(itemLocation)
    -- GetItemCommodityStatus can return Unknown if item data isn't loaded yet.
    -- Request load and resolve before allowing post.
    local commodityStatus = C_AuctionHouse.GetItemCommodityStatus(itemLocation)
    local isCommodity = (commodityStatus == Enum.ItemCommodityStatus.Commodity)

    -- Commodities (mats, flasks): default to everything in your bags, so a stack
    -- split across slots posts in one go. NOT for single items (gear, decor):
    -- PostItem with quantity > 1 starts Blizzard's multisell, which VoidAH doesn't
    -- drive -- tested live 2026-10-23, the server silently posted nothing.
    if isCommodity and C_AuctionHouse.GetAvailablePostCount then
        local postable = C_AuctionHouse.GetAvailablePostCount(itemLocation)
        if postable and postable > count then count = postable end
    end

    -- Store pending
    sellPending.itemLocation = itemLocation
    sellPending.itemID = itemID
    sellPending._outlier, sellPending._dump = nil, nil   -- set again when this item's live price comes in
    sellPending._priceEdited = nil   -- set when the player types a price (live prices then leave it alone)
    sellPending.isCommodity = isCommodity
    -- Single-item listing (whole silver on Forever). Unknown status (data not loaded)
    -- is NOT treated as an item: the re-check below prices it again once it's known.
    sellPending.isItem = (commodityStatus == Enum.ItemCommodityStatus.Item)
    sellPending.stackCount = count

    -- If commodity status unknown, request data load and re-check
    if commodityStatus == Enum.ItemCommodityStatus.Unknown then
        C_Item.RequestLoadItemData(itemLocation)
        C_Timer.After(0.3, function()
            if not C_Item.DoesItemExist(itemLocation) then return end
            if sellPending.itemID ~= itemID then return end  -- user selected something else
            local status = C_AuctionHouse.GetItemCommodityStatus(itemLocation)
            sellPending.isCommodity = (status == Enum.ItemCommodityStatus.Commodity)
            sellPending.isItem = (status == Enum.ItemCommodityStatus.Item)
            local label = sellPending.isCommodity and "Commodity" or "Item"
            sellPending._baseInfo = label .. " | Stack: " .. count
            parent._sellInfo:SetText(sellPending._baseInfo)
            -- Now that the type is known, price it again (single items round to whole
            -- silver on Forever), unless the player already typed a price.
            local p = not sellPending._priceEdited and AH:GetPrice(itemID)
            if p then
                p = UndercutPrice(p, nil, sellPending.isItem)
                parent._goldBox:SetText(tostring(math.floor(p / 10000)))
                parent._silverBox:SetText(tostring(math.floor((p % 10000) / 100)))
                parent._copperBox:SetText(tostring(p % 100))
            end
        end)
    end

    -- Update display
    parent._dropLabel:Hide()
    parent._sellIcon:SetTexture(itemTexture)
    parent._sellIcon:Show()
    parent._sellName:SetText(itemLink or itemName)
    sellPending._baseInfo = (isCommodity and "Commodity" or "Item") .. " | Stack: " .. count
    parent._sellInfo:SetText(sellPending._baseInfo)
    parent._qtyBox:SetText(tostring(count))

    -- Query current price
    AH:QueryItemPrice(itemID)

    -- Set price from DB as default — apply % undercut if set, else fall back
    -- to copper undercut for backwards compatibility
    local price = AH:GetPrice(itemID)
    if price then price = UndercutPrice(price, nil, sellPending.isItem) end
    if price then
        parent._goldBox:SetText(tostring(math.floor(price / 10000)))
        parent._silverBox:SetText(tostring(math.floor((price % 10000) / 100)))
        parent._copperBox:SetText(tostring(price % 100))
    else
        parent._goldBox:SetText("")
        parent._silverBox:SetText("")
        parent._copperBox:SetText("")
    end

    -- Update bag grid selection + remember which section this item was in
    local bag, slot = itemLocation:GetBagAndSlot()
    if bag and slot then
        sellBagSelected = { bag = bag, slot = slot }
        -- Look up the item's section in the current sellBagItems so that
        -- after a successful post we can auto-advance to the next item
        -- in the same section (AH keeps selling AH, VT keeps selling VT).
        sellPending._section = "main"
        for _, it in ipairs(sellBagItems) do
            if it and not it.isDivider and it.bag == bag and it.slot == slot then
                sellPending._section = it.section or "main"
                break
            end
        end
    end
    RefreshSellItemList()
end

-- The game asked for confirmation before posting (Blizzard's equivalent is the
-- AUCTION_HOUSE_POST_WARNING popup). The Accept click is a fresh hardware event,
-- so the protected Confirm* call is allowed there.
StaticPopupDialogs["VOIDAH_CONFIRM_POST"] = {
    text = "Post %s?\n\nThe game wants confirmation before posting (often a price far from the usual).",
    button1 = "Post",
    button2 = "Cancel",
    OnShow = function() StaticPopup_Hide("AUCTION_HOUSE_POST_WARNING") end,
    OnAccept = function(self, data)
        if not (data and data.args and C_Item.DoesItemExist(data.args[1])) then return end
        -- same item still in that slot? (bags may have been sorted while the popup was up)
        if data.itemID and C_Item.GetItemID(data.args[1]) ~= data.itemID then
            print("|cffff0000VoidAH|r: That item moved in your bags -- not posted. Pick it again.")
            return
        end
        local a = data.args
        if data.commodity then
            C_AuctionHouse.ConfirmPostCommodity(a[1], a[2], a[3], a[4])
        else
            C_AuctionHouse.ConfirmPostItem(a[1], a[2], a[3], nil, a[5])
        end
    end,
    timeout = 0,
    whileDead = true,
    hideOnEscape = true,
    preferredIndex = 3,
}

-- VoidAH's own check before a likely-mistaken price (SellTab_PostAuction): post anyway, or not.
StaticPopupDialogs["VOIDAH_LOW_PRICE"] = {
    text = "%s\n\n%s",
    button1 = "Post anyway",
    button2 = "Cancel",
    OnAccept = function(_, data)
        if not (data and data.parent) or sellPending.itemID ~= data.itemID then return end
        sellPending._lowPriceOK = data.price
        SellTab_PostAuction(data.parent)
    end,
    timeout = 0,
    whileDead = true,
    hideOnEscape = true,
    preferredIndex = 3,
}

local function ShowPostConfirm(commodity, args, itemName)
    StaticPopup_Show("VOIDAH_CONFIRM_POST", itemName, nil,
        { commodity = commodity, args = args, itemID = sellPending.itemID })
end

function SellTab_PostAuction(parent)
    if not sellPending.itemLocation then
        print("|cffffaa00VoidAH|r: Pick an item to sell first (from the list or your bags).")
        return
    end

    if not C_Item.DoesItemExist(sellPending.itemLocation) then
        print("|cffff0000VoidAH|r: No item selected or item no longer exists.")
        return
    end
    -- The bag slot must still hold the item you picked: sorting bags after selecting
    -- would otherwise post whatever moved into that slot at the first item's price.
    if C_Item.GetItemID(sellPending.itemLocation) ~= sellPending.itemID then
        print("|cffff0000VoidAH|r: That item moved in your bags -- pick it again before posting.")
        return
    end

    local gold = tonumber(parent._goldBox:GetText()) or 0
    local silver = tonumber(parent._silverBox:GetText()) or 0
    local copper = tonumber(parent._copperBox:GetText()) or 0
    local totalPrice = gold * 10000 + silver * 100 + copper

    if totalPrice <= 0 then
        print("|cffff0000VoidAH|r: Price must be greater than 0.")
        return
    end

    local qty = tonumber(parent._qtyBox:GetText()) or 1
    local duration = sellPending.duration or 3
    local itemName = C_Item.GetItemInfo(sellPending.itemID) or "?"

    -- A price under half the item's usual, or under what a vendor pays, is likely a mistake
    -- (ours or a typo): ask first. Accept re-runs this from that click (a fresh hardware
    -- event, so the post is allowed). The user, 2026-11-09: "we cant make these mistakes".
    -- approval covers that exact price only (Sol: a live update while the popup was up could
    -- post a lower one); any other price asks again
    if VoidAH_Money and VoidAH_Money.PriceWarning and sellPending._lowPriceOK ~= totalPrice then
        local mean, nDays = AH:GetMarketMean(sellPending.itemID, 7)
        local loc = sellPending.itemLocation
        local link = C_Item.DoesItemExist(loc) and C_Item.GetItemLink(loc)
        local vendorEach = VoidAH_Money.VendorEach and VoidAH_Money.VendorEach(link or sellPending.itemID) or 0
        local why, ref = VoidAH_Money.PriceWarning(totalPrice, mean, nDays, vendorEach, (VoidAH_Money.CutRate()))
        if why then
            StaticPopup_Show("VOIDAH_LOW_PRICE",
                ("Post %s at %s each?"):format(itemName, VoidUI:FormatMoney(totalPrice)),
                ("That's %s (%s)."):format(why, VoidUI:FormatMoney(ref)),
                { parent = parent, itemID = sellPending.itemID, price = totalPrice })
            return
        end
    end
    sellPending._lowPriceOK = nil

    local rawStatus = C_AuctionHouse.GetItemCommodityStatus(sellPending.itemLocation)
    local isCommodity = (rawStatus == 2 or sellPending.isCommodity)
    if not isCommodity and qty > 1 then
        -- Single items post one per click (see SellTab_SetItem); the Sell list
        -- moves on to the next copy after each post.
        qty = 1
        parent._qtyBox:SetText("1")
    end

    -- Deposit for the ledger, read before posting (the item still sits in the bag).
    if VoidAH_Money then
        sellPending._lastPostDeposit = VoidAH_Money.Deposit(sellPending.itemLocation, sellPending.itemID, duration, qty, isCommodity)
    end

    -- ONE post call per click, no pcall -- the same way Blizzard's sell frames do it.
    -- PostItem/PostCommodity return needsConfirmation, NOT success: false = posted
    -- (success arrives as AUCTION_HOUSE_AUCTION_CREATED), true = the game wants a
    -- confirm (e.g. price warning) before it posts. The old code read false as
    -- "failed" and fired up to two more posts from the same click -> the second
    -- protected call is ADDON_ACTION_BLOCKED (reported 2026-10-21), and a
    -- needs-confirmation post was silently never confirmed.
    local args
    local postedUnit = totalPrice
    if isCommodity then
        -- PostCommodity silently fails when unitPrice has any copper component
        -- (retail). ToSilver rounds to whole silver there, whole copper on Forever.
        local commodityPrice = ToSilver(totalPrice, false)
        postedUnit = commodityPrice
        if commodityPrice ~= totalPrice then
            print(("|cffffaa00VoidAH|r: Commodity price rounded to %s (PostCommodity rejects copper)."):format(
                VoidUI:FormatMoney(commodityPrice)))
        end
        args = { sellPending.itemLocation, duration, qty, commodityPrice }
        if C_AuctionHouse.PostCommodity(unpack(args)) then
            ShowPostConfirm(true, args, itemName)
        end
    else
        -- Same silver rule as commodities: a copper price here was silently
        -- dropped -- every gear/decor post failed while commodities worked.
        local itemPrice = ToSilver(totalPrice, true)
        if itemPrice ~= totalPrice then
            print(("|cffffaa00VoidAH|r: Price rounded to %s (the auction house only takes whole silver)."):format(
                VoidUI:FormatMoney(itemPrice)))
            totalPrice = itemPrice
        end
        postedUnit = totalPrice
        args = { sellPending.itemLocation, duration, qty, nil, totalPrice }
        if C_AuctionHouse.PostItem(args[1], args[2], args[3], nil, totalPrice) then
            ShowPostConfirm(false, args, itemName)
        end
    end

    print(("|cff00ffffVoidAH|r: Posting %d x %s at %s each (%s)..."):format(
        qty, itemName, VoidUI:FormatMoney(totalPrice), ({ "12h", "24h", "48h" })[duration] or tostring(duration)))

    -- Store pending post info for OnAuctionCreated to confirm
    sellPending._lastPostName = itemName
    sellPending._lastPostQty = qty
    sellPending._lastPostPrice = totalPrice
    -- what your own sales are read from (VoidAH_Money, economy step 2): item, price each as posted, duration, house
    sellPending._lastPostInfo = { id = sellPending.itemID, unit = postedUnit, dur = duration, house = AH:HouseKey() }
end

----------------------------------------------------------------------
-- TAB 3: My Auctions
----------------------------------------------------------------------
function BuildMyAuctionsTab(parent)
    -- Header
    local refreshBtn = CreateButton(parent, 100, 24, "Refresh", function()
        AH:QueryOwnedAuctions()
    end)
    refreshBtn:SetPoint("TOPLEFT", 10, -4)

    local cancelAllBtn = CreateButton(parent, 100, 24, "|cffff4444Cancel All|r", function()
        -- Confirm before cancelling all
        print("|cff00ffffVoidAH|r: Cancel All is not yet implemented for safety.")
    end)
    cancelAllBtn:SetPoint("LEFT", refreshBtn, "RIGHT", 6, 0)

    -- What selling earned after costs (VoidAH_Money ledger); hover for the breakdown.
    local ledger = CreateFrame("Button", nil, parent)
    ledger:SetSize(420, 24)
    ledger:SetPoint("TOPRIGHT", -10, -4)
    local ledgerText = ledger:CreateFontString(nil, "OVERLAY")
    VoidUI:SetFont(ledgerText, 10, "")
    ledgerText:SetPoint("RIGHT")
    ledgerText:SetJustifyH("RIGHT")
    ledger:SetScript("OnShow", function()
        if VoidAH_Money then ledgerText:SetText(VoidAH_Money.SummaryLine() .. "  |cff888888(hover)|r") end
    end)
    ledger:SetScript("OnEnter", function(self)
        if not VoidAH_Money then return end
        GameTooltip:SetOwner(self, "ANCHOR_BOTTOMLEFT")
        GameTooltip:AddLine("What selling earned you, after its costs")
        VoidAH_Money.AddLedgerTooltip(GameTooltip)
        GameTooltip:Show()
    end)
    ledger:SetScript("OnLeave", function() GameTooltip:Hide() end)
    parent._ledger = ledger

    -- Column headers
    local colHeader = CreateFrame("Frame", nil, parent)
    colHeader:SetPoint("TOPLEFT", 10, -34)
    colHeader:SetPoint("TOPRIGHT", -10, -34)
    colHeader:SetHeight(20)

    local colBg = colHeader:CreateTexture(nil, "BACKGROUND")
    colBg:SetAllPoints()
    colBg:SetColorTexture(0.1, 0.1, 0.1, 0.8)

    local cols = {
        { "Item", "LEFT", 4, 220 },
        { "Qty", "CENTER", 275, 40 },
        { "Your Price", "RIGHT", 320, 140 },
        { "Market", "RIGHT", 470, 120 },
        { "Status", "CENTER", 600, 60 },
        { "Time Left", "CENTER", 670, 60 },
        { "", "CENTER", 780, 50 },
    }
    for _, col in ipairs(cols) do
        local fs = colHeader:CreateFontString(nil, "OVERLAY")
        VoidUI:SetFont(fs, 9, "OUTLINE")
        fs:SetPoint("LEFT", col[3], 0)
        fs:SetWidth(col[4])
        fs:SetJustifyH(col[2])
        fs:SetText("|cffaaaaaa" .. col[1] .. "|r")
    end

    -- Auctions scroll list
    local listContainer = CreateFrame("Frame", nil, parent)
    listContainer:SetPoint("TOPLEFT", 10, -56)
    listContainer:SetPoint("BOTTOMRIGHT", -10, 4)

    local scrollFrame = CreateFrame("ScrollFrame", "VoidUI_AuctionsScroll", listContainer, "UIPanelScrollFrameTemplate")
    -- UIPanelScrollFrameTemplate hangs its bar OUTSIDE the frame on the right;
    -- inset so the bar sits inside the panel instead of past its edge.
    scrollFrame:SetPoint("TOPLEFT")
    scrollFrame:SetPoint("BOTTOMRIGHT", -22, 0)

    local scrollChild = CreateFrame("Frame", nil, scrollFrame)
    scrollChild:SetWidth(LIST_WIDTH - 20)
    scrollChild:SetHeight(1)
    scrollFrame:SetScrollChild(scrollChild)

    parent._scrollChild = scrollChild
    parent._rows = {}

    for i = 1, 30 do
        local row = CreateItemRow(scrollChild, i)
        row:SetSize(LIST_WIDTH - 20, ROW_HEIGHT)
        row:SetPoint("TOPLEFT", 0, -(i - 1) * ROW_HEIGHT)

        -- Cancel button per row
        local cancelBtn = CreateFrame("Button", nil, row)
        cancelBtn:SetSize(50, 20)
        cancelBtn:SetPoint("LEFT", row, "LEFT", 780, 0)

        local cbg = cancelBtn:CreateTexture(nil, "BACKGROUND")
        cbg:SetAllPoints()
        cbg:SetColorTexture(0.4, 0.1, 0.1, 1)

        local ctext = cancelBtn:CreateFontString(nil, "OVERLAY")
        VoidUI:SetFont(ctext, 9, "")
        ctext:SetPoint("CENTER")
        ctext:SetText("Cancel")

        cancelBtn:SetScript("OnEnter", function() cbg:SetColorTexture(0.6, 0.15, 0.15, 1) end)
        cancelBtn:SetScript("OnLeave", function() cbg:SetColorTexture(0.4, 0.1, 0.1, 1) end)
        cancelBtn:SetScript("OnClick", function()
            if not row._auctionID then
                print("|cffff6060[VoidAH]|r No auction ID on this row.")
                return
            end
            -- CancelAuction is HasRestrictions: it must run inside THIS click, like
            -- Blizzard's cancel popup. The old throttle-queue route ran it later from
            -- an event handler whenever anything was queued -> ADDON_ACTION_BLOCKED,
            -- and the queue then waited forever for a throttle event that never came.
            local auctionID = row._auctionID
            if C_AuctionHouse.IsThrottledMessageSystemReady
               and not C_AuctionHouse.IsThrottledMessageSystemReady() then
                print("|cffffaa00[VoidAH]|r Auction house is busy -- click Cancel again in a moment.")
                return
            end
            do
                C_AuctionHouse.CancelAuction(auctionID)
                -- Cancel doesn't refresh the owned list on its own, so re-query (like the
                -- post path does) so the cancelled row disappears right away instead of
                -- needing a close/reopen. The re-query fires OWNED_AUCTIONS_UPDATED -> UpdateMyAuctions.
                C_Timer.After(0.5, function() if AH.QueryOwnedAuctions then AH:QueryOwnedAuctions() end end)
            end
            print("|cff00ff00[VoidAH]|r Cancelling auction...")
        end)
        row._cancelBtn = cancelBtn

        row:Hide()
        parent._rows[i] = row
    end
end

local function UpdateMyAuctions()
    if not tabFrames or not tabFrames[3] then return end
    local parent = tabFrames[3]
    if not parent._rows then return end

    local numOwned = C_AuctionHouse.GetNumOwnedAuctions()
    local child = parent._scrollChild
    child:SetHeight(math.max(numOwned * ROW_HEIGHT, 1))

    -- Grow row pool if needed
    while #parent._rows < numOwned do
        local i = #parent._rows + 1
        local row = CreateItemRow(child, i)
        row:SetSize(LIST_WIDTH - 20, ROW_HEIGHT)
        row:SetPoint("TOPLEFT", 0, -(i - 1) * ROW_HEIGHT)

        local cancelBtn = CreateFrame("Button", nil, row)
        cancelBtn:SetSize(50, 20)
        cancelBtn:SetPoint("LEFT", row, "LEFT", 780, 0)
        local cbg = cancelBtn:CreateTexture(nil, "BACKGROUND")
        cbg:SetAllPoints()
        cbg:SetColorTexture(0.4, 0.1, 0.1, 1)
        local ctext = cancelBtn:CreateFontString(nil, "OVERLAY")
        VoidUI:SetFont(ctext, 9, "")
        ctext:SetPoint("CENTER")
        ctext:SetText("Cancel")
        cancelBtn:SetScript("OnEnter", function() cbg:SetColorTexture(0.6, 0.15, 0.15, 1) end)
        cancelBtn:SetScript("OnLeave", function() cbg:SetColorTexture(0.4, 0.1, 0.1, 1) end)
        cancelBtn:SetScript("OnClick", function()
            if not row._auctionID then
                print("|cffff6060[VoidAH]|r No auction ID on this row.")
                return
            end
            -- CancelAuction is HasRestrictions: it must run inside THIS click, like
            -- Blizzard's cancel popup. The old throttle-queue route ran it later from
            -- an event handler whenever anything was queued -> ADDON_ACTION_BLOCKED,
            -- and the queue then waited forever for a throttle event that never came.
            local auctionID = row._auctionID
            if C_AuctionHouse.IsThrottledMessageSystemReady
               and not C_AuctionHouse.IsThrottledMessageSystemReady() then
                print("|cffffaa00[VoidAH]|r Auction house is busy -- click Cancel again in a moment.")
                return
            end
            do
                C_AuctionHouse.CancelAuction(auctionID)
                -- Cancel doesn't refresh the owned list on its own, so re-query (like the
                -- post path does) so the cancelled row disappears right away instead of
                -- needing a close/reopen. The re-query fires OWNED_AUCTIONS_UPDATED -> UpdateMyAuctions.
                C_Timer.After(0.5, function() if AH.QueryOwnedAuctions then AH:QueryOwnedAuctions() end end)
            end
            print("|cff00ff00[VoidAH]|r Cancelling auction...")
        end)
        row._cancelBtn = cancelBtn

        row:Hide()
        parent._rows[i] = row
    end

    local timeLabels = { [0] = "Short", [1] = "Medium", [2] = "Long", [3] = "Very Long" }

    for i = 1, math.max(numOwned, #parent._rows) do
        local row = parent._rows[i]
        if not row then break end

        if i <= numOwned then
            local auction = C_AuctionHouse.GetOwnedAuctionInfo(i)
            if auction then
                local itemID = auction.itemKey and auction.itemKey.itemID
                row._itemID = itemID
                row._auctionID = auction.auctionID

                local itemName, _, _, _, _, _, _, _, _, itemTexture = C_Item.GetItemInfo(itemID or 0)
                row._icon:SetTexture(itemTexture or 134400)
                row._name:SetText(itemName or ("Item " .. (itemID or "?")))
                local qty = VoidUI.AH.SafeNum(auction.quantity) or 1
                local buyout = VoidUI.AH.SafeNum(auction.buyoutAmount)
                row._qty:SetText(qty)
                row._price:SetText(buyout and VoidUI:FormatMoney(buyout) or "Bid")

                -- Undercut detection
                local market = AH:GetPrice(itemID)
                row._market:SetText(market and VoidUI:FormatMoney(market) or "")

                -- buyoutAmount is already per unit (Blizzard's own My Auctions shows it as is)
                local perUnit = buyout
                local sold = Enum.AuctionStatus and auction.status == Enum.AuctionStatus.Sold
                if sold then
                    -- Sold, awaiting mail: no undercut verdict, nothing to cancel.
                    row._deal:SetText("|cff00ff00Sold|r")
                elseif market and perUnit and market < perUnit then
                    row._deal:SetText("|cffff4444UNDERCUT|r")
                elseif market and perUnit and market == perUnit then
                    row._deal:SetText("|cffffaa00Matched|r")
                else
                    row._deal:SetText("|cff00ff00Lowest|r")
                end

                -- timeLeft is Enum.AuctionHouseTimeLeftBand (0=Short..3=VeryLong).
                -- Was reading `timeLeftSeconds and 3 or 0` (boolean coercion!) which
                -- always showed Long/Short regardless of actual time remaining.
                -- Owned auctions come back with timeLeft = nil (seen live 12.1.5),
                -- so every row read "Short". timeLeftSeconds is filled: show it.
                local secs = VoidUI.AH.SafeNum(auction.timeLeftSeconds)
                if secs and secs > 0 then
                    row._extra:SetText(secs >= 3600 and (math.floor(secs / 3600) .. "h")
                        or (math.max(1, math.floor(secs / 60)) .. "m"))
                else
                    row._extra:SetText(timeLabels[auction.timeLeft] or (sold and "" or "?"))
                end
                if row._cancelBtn then row._cancelBtn:SetShown(not sold) end
                row:Show()
            else
                row:Hide()
            end
        else
            row:Hide()
        end
    end
end

----------------------------------------------------------------------
-- TAB 4: Deals
----------------------------------------------------------------------
function BuildDealsTab(parent)
    -- "Below market" is one deal type of several (DealModes.lua adds the type picker and
    -- the others); its widgets live in their own frame so the picker can swap it out
    local below = CreateFrame("Frame", nil, parent)
    below:SetAllPoints()
    parent._below = below

    local label = below:CreateFontString(nil, "OVERLAY")
    VoidUI:SetFont(label, 11, "OUTLINE")
    label:SetPoint("TOPLEFT", VoidAH_BuildDealModes and 190 or 10, -8)
    label:SetText(VoidAH_BuildDealModes and "|cff888888Listings under their usual price (your scans)|r"
        or "|cff00ffffDeals — Items below market value|r")

    local refreshBtn = CreateButton(below, 120, 24, "Find Deals", function()
        FindDeals()
    end)
    refreshBtn:SetPoint("TOPRIGHT", -10, -4)

    -- Column headers
    local colHeader = CreateFrame("Frame", nil, below)
    colHeader:SetPoint("TOPLEFT", 10, -34)
    colHeader:SetPoint("TOPRIGHT", -10, -34)
    colHeader:SetHeight(20)

    local colBg = colHeader:CreateTexture(nil, "BACKGROUND")
    colBg:SetAllPoints()
    colBg:SetColorTexture(0.1, 0.1, 0.1, 0.8)

    local cols = {
        { "Item", "LEFT", 4, 220 },
        { "Qty", "CENTER", 275, 40 },
        { "AH Price", "RIGHT", 320, 140 },
        { "7d Market", "RIGHT", 470, 120 },
        { "Deal %", "CENTER", 600, 60 },
        { "Savings", "RIGHT", 670, 100 },
    }
    for _, col in ipairs(cols) do
        local fs = colHeader:CreateFontString(nil, "OVERLAY")
        VoidUI:SetFont(fs, 9, "OUTLINE")
        fs:SetPoint("LEFT", col[3], 0)
        fs:SetWidth(col[4])
        fs:SetJustifyH(col[2])
        fs:SetText("|cffaaaaaa" .. col[1] .. "|r")
    end

    -- Deals list
    local listContainer = CreateFrame("Frame", nil, below)
    listContainer:SetPoint("TOPLEFT", 10, -56)
    listContainer:SetPoint("BOTTOMRIGHT", -10, 4)

    local scrollFrame = CreateFrame("ScrollFrame", "VoidUI_DealsScroll", listContainer, "UIPanelScrollFrameTemplate")
    -- UIPanelScrollFrameTemplate hangs its bar OUTSIDE the frame on the right;
    -- inset so the bar sits inside the panel instead of past its edge.
    scrollFrame:SetPoint("TOPLEFT")
    scrollFrame:SetPoint("BOTTOMRIGHT", -22, 0)

    local scrollChild = CreateFrame("Frame", nil, scrollFrame)
    scrollChild:SetWidth(LIST_WIDTH - 20)
    scrollChild:SetHeight(1)
    scrollFrame:SetScrollChild(scrollChild)

    parent._scrollChild = scrollChild
    parent._rows = {}

    for i = 1, 50 do
        local row = CreateItemRow(scrollChild, i)
        row:SetSize(LIST_WIDTH - 20, ROW_HEIGHT)
        row:SetPoint("TOPLEFT", 0, -(i - 1) * ROW_HEIGHT)
        row:Hide()
        parent._rows[i] = row
    end
    if VoidAH_BuildDealModes then
        local ok, err = pcall(VoidAH_BuildDealModes, parent, below)
        if not ok then print("|cffff5050VoidAH:|r Deals types error: " .. tostring(err)) end
    end
end

function FindDeals()
    dealResults = {}
    local cfg = VoidUI:GetModuleConfig("Auction")
    local threshold = cfg.dealThreshold or 80
    local db = VoidUIAuctionDB and VoidUIAuctionDB[VoidUI.AH.Realm()]
    if not db then
        print("|cff00ffffVoidAH|r: No price data. Run a scan first.")
        return
    end

    for key, entry in pairs(db) do
        local itemID = tonumber(key)
        if itemID and entry.m and entry.m > 0 then
            local mean, nDays = AH:GetMarketMean(itemID, 7)
            if mean and mean > 0 and nDays >= AH.MIN_DEAL_DAYS then
                local pct = math.floor((entry.m / mean) * 100)
                if pct <= threshold then
                    dealResults[#dealResults + 1] = {
                        itemID = itemID,
                        price = entry.m,
                        mean = mean,
                        pct = pct,
                        savings = mean - entry.m,
                    }
                end
            end
        end
    end

    -- Sort by deal % ascending (best deals first)
    table.sort(dealResults, function(a, b) return a.pct < b.pct end)

    -- Update UI
    local parent = tabFrames[4]
    if not parent or not parent._rows then return end
    local child = parent._scrollChild
    child:SetHeight(math.max(#dealResults * ROW_HEIGHT, 1))

    while #parent._rows < #dealResults do
        local i = #parent._rows + 1
        local row = CreateItemRow(child, i)
        row:SetSize(LIST_WIDTH - 20, ROW_HEIGHT)
        row:SetPoint("TOPLEFT", 0, -(i - 1) * ROW_HEIGHT)
        parent._rows[i] = row
    end

    local function PaintRows()
        local uncached = false
        for i, row in ipairs(parent._rows) do
            local data = dealResults[i]
            if data then
                local itemName, _, _, _, _, _, _, _, _, itemTexture = C_Item.GetItemInfo(data.itemID)
                if not itemName then
                    uncached = true
                    C_Item.RequestLoadItemDataByID(data.itemID)
                end
                row._itemID = data.itemID
                row._icon:SetTexture(itemTexture or select(5, GetItemInfoInstant(data.itemID)) or 134400)
                local tooLow = TooLowFor(data.itemID)
                row._name:SetText((itemName or ("Item " .. data.itemID)) .. (tooLow and (" |cffff4040(requires %d)|r"):format(tooLow) or ""))
                row._qty:SetText("")
                row._price:SetText(VoidUI:FormatMoney(data.price))
                row._market:SetText(VoidUI:FormatMoney(data.mean))
                row._deal:SetText("|cff00ff00" .. data.pct .. "%|r")
                -- Positive "you save X" (a leading "-" read as a loss next to a green %).
                row._extra:SetText("|cff00ff00" .. VoidUI:FormatMoney(data.savings) .. "|r")
                -- Click = open this item's listings in Browse.
                row._itemKey = C_AuctionHouse.MakeItemKey(data.itemID)
                row:SetScript("OnClick", function(self)
                    SetActiveTab(1)
                    BrowseRowOnClick(self)
                end)
                row:Show()
            else
                row:Hide()
            end
        end
        return uncached
    end
    -- Names not cached yet showed as "Item 266384" with a ? icon: request them
    -- and repaint once they've had a moment to load.
    if PaintRows() then
        C_Timer.After(1, function() if parent:IsVisible() then PaintRows() end end)
    end

    print("|cff00ffffVoidAH|r: Found " .. #dealResults .. " deals at <=" .. threshold .. "% of market." ..
        (#dealResults == 0 and (" (Items need " .. AH.MIN_DEAL_DAYS .. " days of scans to judge a deal.)") or ""))
end

----------------------------------------------------------------------
-- TAB 5: Scan
----------------------------------------------------------------------
function BuildScanTab(parent)
    -- Scan buttons
    local fullScanBtn = CreateButton(parent, 160, 32, "Full Scan", function()
        AH:StartFullScan()
    end)
    fullScanBtn:SetPoint("TOPLEFT", 20, -20)
    parent._fullScanBtn = fullScanBtn

    local fullCooldown = parent:CreateFontString(nil, "OVERLAY")
    VoidUI:SetFont(fullCooldown, 9, "")
    fullCooldown:SetPoint("LEFT", fullScanBtn, "RIGHT", 10, 0)
    parent._fullCooldown = fullCooldown

    local browseScanBtn = CreateButton(parent, 160, 32, "Browse Scan", function()
        AH:StartBrowseScan()
    end)
    browseScanBtn:SetPoint("TOPLEFT", fullScanBtn, "BOTTOMLEFT", 0, -8)
    parent._browseScanBtn = browseScanBtn

    local abortBtn = CreateButton(parent, 100, 32, "|cffff4444Abort|r", function()
        AH:AbortScan()
    end)
    abortBtn:SetPoint("LEFT", browseScanBtn, "RIGHT", 10, 0)

    -- Progress bar
    local progressBg = CreateFrame("Frame", nil, parent, "BackdropTemplate")
    progressBg:SetSize(400, 24)
    progressBg:SetPoint("TOPLEFT", browseScanBtn, "BOTTOMLEFT", 0, -16)
    VoidUI:CreateBackdrop(progressBg, 0.08, 0.08, 0.08, 1)

    local progressBar = progressBg:CreateTexture(nil, "ARTWORK")
    progressBar:SetPoint("TOPLEFT", 1, -1)
    progressBar:SetHeight(22)
    progressBar:SetWidth(1)
    progressBar:SetColorTexture(0, 0.6, 0.6, 1)
    parent._progressBar = progressBar
    parent._progressBg = progressBg

    local progressText = progressBg:CreateFontString(nil, "OVERLAY")
    VoidUI:SetFont(progressText, 10, "OUTLINE")
    progressText:SetPoint("CENTER")
    progressText:SetText("Idle")
    parent._progressText = progressText

    -- DB Stats
    local statsLabel = parent:CreateFontString(nil, "OVERLAY")
    VoidUI:SetFont(statsLabel, 11, "OUTLINE")
    statsLabel:SetPoint("TOPLEFT", progressBg, "BOTTOMLEFT", 0, -20)
    statsLabel:SetText("|cff00ffffDatabase Stats|r")

    local statsText = parent:CreateFontString(nil, "OVERLAY")
    VoidUI:SetFont(statsText, 10, "")
    statsText:SetPoint("TOPLEFT", statsLabel, "BOTTOMLEFT", 0, -6)
    statsText:SetWidth(400)
    statsText:SetJustifyH("LEFT")
    parent._statsText = statsText

    -- Shopping Lists section (right side)
    local shopLabel = parent:CreateFontString(nil, "OVERLAY")
    VoidUI:SetFont(shopLabel, 11, "OUTLINE")
    shopLabel:SetPoint("TOPLEFT", 480, -20)
    shopLabel:SetText("|cff00ffffShopping List|r")
    parent._shopLabel = shopLabel

    -- WoW Forever: "Raid night" puts what top raiders of your class and spec used onto this list (RaidList.lua)
    local RL = VoidAH_RaidList
    local myClass = select(2, UnitClass("player"))
    if RL and RL.Specs(myClass) then
        local raidBtn = CreateButton(parent, 100, 20, "|cffffd200Raid night|r", nil)
        raidBtn:SetPoint("TOPLEFT", 760, -16)
        raidBtn:SetScript("OnClick", function(self)
            local specs = RL.Specs(myClass)
            if not (MenuUtil and MenuUtil.CreateContextMenu) then
                print("|cff00ffffVoidAH|r: Raid night needs the game's menus, which aren't available here.")
                return
            end
            MenuUtil.CreateContextMenu(self, function(_, root)
                root:CreateTitle("Raid night: add to the shopping list")
                for _, s in ipairs(specs) do
                    root:CreateButton(("%s  |cff888888(%d items)|r"):format(RL.Label(s), #s.items), function()
                        AH.AddRaidNight(s, parent)
                    end)
                end
            end)
        end)
        raidBtn:HookScript("OnEnter", function(self)
            GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
            GameTooltip:AddLine("Raid night", 1, 0.82, 0)
            GameTooltip:AddLine("Pick your spec: the flasks, elixirs, potions, weapon oils and stones that top raiders of it used in "
                .. RL.WHERE .. " go onto your shopping list, with prices from your scans.", 1, 1, 1, true)
            GameTooltip:AddLine("Only what at least 1 in 5 of them used. Food isn't listed: the fights show the Well Fed buff, not which food.", 0.7, 0.7, 0.7, true)
            GameTooltip:Show()
        end)
        raidBtn:HookScript("OnLeave", function() GameTooltip:Hide() end)
    end

    local shopAddBox = CreateEditBox(parent, 200, 22, "Item name or ID...")
    shopAddBox:SetPoint("TOPLEFT", shopLabel, "BOTTOMLEFT", 0, -6)
    parent._shopAddBox = shopAddBox

    -- Threshold input
    local shopThreshBox = CreateEditBox(parent, 80, 22, "Gold (0=auto)")
    shopThreshBox:SetPoint("LEFT", shopAddBox, "RIGHT", 4, 0)
    shopThreshBox:SetNumeric(false)
    parent._shopThreshBox = shopThreshBox

    local shopAddBtn = CreateButton(parent, 60, 22, "Add", function()
        local text = shopAddBox:GetText()
        if text and text ~= "" then
            local threshText = shopThreshBox:GetText() or "0"
            local threshGold = tonumber(threshText) or 0
            ResolveAndAddItem(text, math.floor(threshGold * 10000), parent)
            shopAddBox:SetText("")
            shopThreshBox:SetText("")
        end
    end)
    shopAddBtn:SetPoint("LEFT", shopThreshBox, "RIGHT", 4, 0)

    shopAddBox:SetScript("OnEnterPressed", function(self)
        shopAddBtn:GetScript("OnClick")(shopAddBtn)
        self:ClearFocus()
    end)

    parent._shopRows = {}
    for i = 1, 10 do
        local row = CreateFrame("Frame", nil, parent)
        row:SetSize(380, 18)
        row:SetPoint("TOPLEFT", 480, -66 - (i - 1) * 20)

        local fs = row:CreateFontString(nil, "OVERLAY")
        VoidUI:SetFont(fs, 9, "")
        fs:SetPoint("LEFT", 0, 0)
        fs:SetWidth(290)
        fs:SetJustifyH("LEFT")
        row._text = fs

        -- Buy button: jumps to Browse tab and auto-searches this item.
        -- Wired in UpdateShoppingList per-entry so we always read current data.
        local buyBtn = CreateButton(row, 44, 18, "|cff00ff00Buy|r", nil)
        buyBtn:SetPoint("RIGHT", row, "RIGHT", -22, 0)
        row._buyBtn = buyBtn

        local removeBtn = CreateButton(row, 18, 18, "x", function()
            RemoveShoppingEntry(i + (parent._shopOffset or 0), parent)   -- the list scrolls (more than 10 rows)
        end)
        removeBtn:SetPoint("RIGHT", row, "RIGHT", 0, 0)
        row._removeBtn = removeBtn

        -- hover: when it's cheapest, by server time (Times.lua; the user, 2026-11-23: "cheapest around 11pm server
        -- time"). row._itemID is set in UpdateShoppingList.
        row:EnableMouse(true)
        row:SetScript("OnEnter", function(self)
            local id = self._itemID
            local Tm = AH.Times
            if not id or not Tm then return end
            GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
            GameTooltip:AddLine((self._itemName or ("Item " .. id)) .. ": by server time (last 30 days)", 0, 0.78, 1)
            local rows = Tm.WatchRows(id)
            if #rows == 0 then
                GameTooltip:AddLine("No scans yet. Each visit to the auction house adds one.", 0.7, 0.7, 0.7)
            else
                for _, r in ipairs(rows) do GameTooltip:AddDoubleLine(r[1], r[2], 1, 1, 1, 0.85, 0.85, 0.85) end
            end
            local line = Tm.TooltipText(id)
            if line then GameTooltip:AddLine(line, 0.55, 0.8, 0.95, true) end
            GameTooltip:Show()
        end)
        row:SetScript("OnLeave", function() GameTooltip:Hide() end)
        -- more than 10 on the list (a Raid night list adds up to 10): the mouse wheel scrolls it
        row:EnableMouseWheel(true)
        row:SetScript("OnMouseWheel", function(_, delta)
            local n = #(VoidUI:GetModuleConfig("Auction").shoppingList or {})
            local off = math.max(0, math.min((parent._shopOffset or 0) - delta, n - 10))
            if off ~= (parent._shopOffset or 0) then
                parent._shopOffset = off
                UpdateShoppingList(parent)
            end
        end)

        row:Hide()
        parent._shopRows[i] = row
    end
end

----------------------------------------------------------------------
-- Shopping List: persistence + management
----------------------------------------------------------------------
function LoadShoppingList()
    local cfg = VoidUI:GetModuleConfig("Auction")
    return cfg.shoppingList or {}
end

function ResolveAndAddItem(text, thresholdCopper, parent)
    local id = tonumber(text)
    if id then
        -- Direct itemID
        local name = C_Item.GetItemNameByID(id)
        if name then
            AddShoppingEntry(id, name, thresholdCopper, parent)
        else
            -- Item not cached yet, request it
            local item = Item:CreateFromItemID(id)
            item:ContinueOnItemLoad(function()
                local n = C_Item.GetItemNameByID(id) or ("Item " .. id)
                AddShoppingEntry(id, n, thresholdCopper, parent)
            end)
        end
    else
        -- Name search — try GetItemInfoInstant for exact match
        local found = false
        -- Use C_Item.GetItemIDForItemInfo if available, otherwise search DB
        local ok, info1 = pcall(C_Item.GetItemInfoInstant, text)
        if ok and info1 then
            local itemID = info1
            local name = C_Item.GetItemNameByID(itemID) or text
            AddShoppingEntry(itemID, name, thresholdCopper, parent)
            found = true
        end
        if not found then
            -- Fallback: use GetItemInfo (works if item is cached)
            local itemName, itemLink = C_Item.GetItemInfo(text)
            local itemID_out
            if itemLink then
                itemID_out = tonumber(itemLink:match("item:(%d+)"))
            end
            if itemName and itemID_out then
                AddShoppingEntry(itemID_out, itemName, thresholdCopper, parent)
            else
                print("|cff00ffffVoidAH|r: Could not resolve '" .. text .. "'. Try an item ID instead.")
            end
        end
    end
end

-- VoidProf's "add mats" in the game's profession window (2026-11-29): put an item on the list with how many you
-- need (bags + bank count toward it). Already on it: the amount is raised to this one. Returns "added" / "updated".
-- No chat line per item: the caller says one line for the whole recipe.
function VoidAH_AddToShoppingList(itemID, name, need)
    if type(itemID) ~= "number" then return nil end
    local cfg = VoidUI:GetModuleConfig("Auction")
    if not cfg.shoppingList then cfg.shoppingList = {} end
    need = (type(need) == "number" and need > 0) and math.ceil(need) or nil
    for _, entry in ipairs(cfg.shoppingList) do
        if entry.itemID == itemID then
            if need then entry.need = math.max(entry.need or 0, need) end
            if tabFrames and tabFrames[5] then UpdateShoppingList(tabFrames[5]) end
            return "updated"
        end
    end
    local threshold = 0
    local mean = AH:GetMarketMean(itemID, 7)
    if mean and mean > 0 then threshold = math.floor(mean * (cfg.shopAlertThresholdPct or 80) / 100) end
    cfg.shoppingList[#cfg.shoppingList + 1] = {
        itemID = itemID,
        itemName = name or (C_Item.GetItemNameByID(itemID)) or ("Item " .. itemID),
        threshold = threshold,
        need = need,
    }
    if tabFrames and tabFrames[5] then UpdateShoppingList(tabFrames[5]) end
    return "added"
end

function AddShoppingEntry(itemID, name, thresholdCopper, parent)
    local cfg = VoidUI:GetModuleConfig("Auction")
    if not cfg.shoppingList then cfg.shoppingList = {} end

    -- Dedup
    for _, entry in ipairs(cfg.shoppingList) do
        if entry.itemID == itemID then
            print("|cff00ffffVoidAH|r: " .. name .. " is already on the shopping list.")
            return
        end
    end

    -- Auto threshold: use shopAlertThresholdPct of 7d mean
    if thresholdCopper == 0 then
        local mean = AH:GetMarketMean(itemID, 7)
        if mean and mean > 0 then
            local pct = (cfg.shopAlertThresholdPct or 80) / 100
            thresholdCopper = math.floor(mean * pct)
        end
    end

    cfg.shoppingList[#cfg.shoppingList + 1] = {
        itemID = itemID,
        itemName = name,
        threshold = thresholdCopper,
    }

    local threshStr = thresholdCopper > 0 and VoidUI:FormatMoney(thresholdCopper) or "auto"
    print("|cff00ffffVoidAH|r: Added " .. name .. " (threshold: " .. threshStr .. ")")

    if parent then UpdateShoppingList(parent) end
end

function RemoveShoppingEntry(index, parent)
    local cfg = VoidUI:GetModuleConfig("Auction")
    if not cfg.shoppingList then return end
    local entry = cfg.shoppingList[index]
    if entry then
        local name = entry.itemName or "?"
        table.remove(cfg.shoppingList, index)
        print("|cff00ffffVoidAH|r: Removed " .. name)
    end
    if parent then UpdateShoppingList(parent) end
end

-- WoW Forever "Raid night" (RaidList.lua): put one spec's list on the shopping list. Item names load first (a
-- row stores its name and Buy searches by it), at most 5 seconds; one chat line for the whole list.
function AH.AddRaidNight(spec, parent)
    local RL = VoidAH_RaidList
    if not (RL and spec and spec.items) then return end
    local pending, done = 1, false   -- 1 = the loop below, so an item that loads at once can't finish early
    local function finish()
        if done then return end
        done = true
        local cfg = VoidUI:GetModuleConfig("Auction")
        cfg.shoppingList = cfg.shoppingList or {}
        local pct = (cfg.shopAlertThresholdPct or 80) / 100
        local added, already, missing = RL.AddItems(cfg.shoppingList, spec.items,
            function(id) return C_Item.GetItemNameByID(id) end,
            function(id)   -- same alert price as any new row: 80% of the 7-day average, else automatic
                local mean = AH:GetMarketMean(id, 7)
                return (mean and mean > 0) and math.floor(mean * pct) or 0
            end)
        print(("|cff00ffffVoidAH|r: Raid night (%s): added %d to your shopping list%s%s."):format(RL.Label(spec), added,
            already > 0 and (", %d already on it"):format(already) or "",
            missing > 0 and ("; %d didn't load, try again in a moment"):format(missing) or ""))
        if parent then UpdateShoppingList(parent) end
    end
    local function one()
        pending = pending - 1
        if pending == 0 then finish() end
    end
    for _, id in ipairs(spec.items) do
        if not C_Item.GetItemNameByID(id) then
            pending = pending + 1
            Item:CreateFromItemID(id):ContinueOnItemLoad(one)
        end
    end
    one()
    if not done then C_Timer.After(5, finish) end
end

-- For the "Auction House anywhere" window (Anywhere.lua): the shopping list is checked
-- automatically the next time you open the AH, so adding from anywhere = plan away, buy there.
function AH:ShoppingIndex(itemID)
    local cfg = VoidUI:GetModuleConfig("Auction")
    for i, e in ipairs(cfg.shoppingList or {}) do
        if e.itemID == itemID then return i end
    end
end

function AH:ToggleShopping(itemID, name)
    local i = self:ShoppingIndex(itemID)
    if i then RemoveShoppingEntry(i) else AddShoppingEntry(itemID, name or ("Item " .. itemID), 0) end
    return self:ShoppingIndex(itemID) ~= nil
end

----------------------------------------------------------------------
-- Scan every T (AH/VT) item currently in the sell list. Populates the
-- price DB, then rebuilds/resorts so profitable items float to the top.
----------------------------------------------------------------------
ScanTrashItems = function()
    if not AH or not AH.ahOpen then
        print("|cff00c7ff[VoidAH]|r AH must be open to scan.")
        return
    end
    if trashScanState then
        print("|cff00c7ff[VoidAH]|r Scan already in progress: " ..
            trashScanState.done .. "/" .. trashScanState.total)
        return
    end

    -- Collect unique itemIDs from the Auction House section
    local ids = {}
    local seen = {}
    for _, it in ipairs(sellBagItems) do
        if it and it.section == "ah" and it.itemID and not it.isDivider and not seen[it.itemID] then
            seen[it.itemID] = true
            ids[#ids + 1] = it.itemID
        end
    end

    if #ids == 0 then
        print("|cff00c7ff[VoidAH]|r No Auction House items to scan.")
        return
    end

    trashScanState = {
        pending = {},
        total   = #ids,
        done    = 0,
        started = GetTime(),
    }
    for _, id in ipairs(ids) do trashScanState.pending[id] = true end

    print("|cff00c7ff[VoidAH]|r Scanning " .. #ids .. " Auction House items...")

    for _, itemID in ipairs(ids) do
        AH:_Enqueue(function()
            local itemKey = C_AuctionHouse.MakeItemKey(itemID)
            if itemKey then
                C_AuctionHouse.SendSearchQuery(itemKey, PRICE_SORT, false)
            end
        end)
    end

    -- Refresh header label to show "0%"
    RefreshSellItemList()

    -- Safety timeout: 60s after which we clean up + rebuild anyway.
    -- Capture sessionID; if AH closes and reopens during the wait, this
    -- callback becomes a no-op against fresh state.
    local mySession = ahSessionID
    C_Timer.After(60, function()
        if mySession ~= ahSessionID then return end
        if trashScanState and (GetTime() - trashScanState.started) >= 59 then
            local done = trashScanState.done
            local total = trashScanState.total
            trashScanState = nil
            print("|cff00c7ff[VoidAH]|r Scan timed out (" .. done .. "/" .. total .. " returned). Rebuilding.")
            if panel and panel:IsShown() then
                BuildSellableBagItems()
                RefreshSellItemList()
            end
        end
    end)
end

-- Called from OnItemSearchResults / OnCommoditySearchResults when we get a
-- price back for an item during a trash scan.
local function OnTrashScanResult(itemID, livePrice)
    if not trashScanState or not trashScanState.pending[itemID] then return end
    trashScanState.pending[itemID] = nil
    trashScanState.done = trashScanState.done + 1
    if livePrice and livePrice > 0 then
        AH:SetPrice(itemID, livePrice)
    end
    -- Update header percentage
    if panel and panel:IsShown() then
        RefreshSellItemList()
    end
    if trashScanState.done >= trashScanState.total then
        local total = trashScanState.total
        trashScanState = nil
        print("|cff00c7ff[VoidAH]|r Scan complete (" .. total .. " items). Re-sorting.")
        if panel and panel:IsShown() then
            BuildSellableBagItems()
            RefreshSellItemList()
        end
    end
end

----------------------------------------------------------------------
-- Shopping List: auto-scan on AH open
----------------------------------------------------------------------
function StartShoppingListScan()
    local cfg = VoidUI:GetModuleConfig("Auction")
    if not cfg.shopAlertOnOpen then return end
    local list = cfg.shoppingList
    if not list or #list == 0 then return end
    -- Only a BROWSE scan competes for search queries. A full scan (ReplicateItems)
    -- doesn't, and the stale auto-scan starts 1s before this runs -- gating on any
    -- scan meant shopping alerts never fired on the first visit after 12h.
    if AH.scanning and AH.scanType == "browse" then return end

    wipe(shopQueryPending)
    wipe(shopAlertResults)
    shopQueryActive = true

    local count = 0
    for _, entry in ipairs(list) do
        if entry.itemID then
            shopQueryPending[entry.itemID] = true
            count = count + 1
            AH:_Enqueue(function()
                local itemKey = C_AuctionHouse.MakeItemKey(entry.itemID)
                if itemKey then
                    C_AuctionHouse.SendSearchQuery(itemKey, PRICE_SORT, false)
                end
            end)
        end
    end

    if count > 0 then
        print("|cff00ffffVoidAH|r: Checking shopping list (" .. count .. " items)...")
    end

    -- Safety timeout: if results never arrive, clean up after 30s.
    -- Session token guard: no-op if AH closed and reopened.
    local mySession = ahSessionID
    C_Timer.After(30, function()
        if mySession ~= ahSessionID then return end
        if shopQueryActive then
            shopQueryActive = false
            wipe(shopQueryPending)
            print("|cff00ffffVoidAH|r: Shopping list scan timed out.")
        end
    end)
end

function OnShoppingSearchResult(itemID, livePrice)
    if not shopQueryPending[itemID] then return end
    shopQueryPending[itemID] = nil

    -- Update price DB
    if livePrice and livePrice > 0 then
        AH:SetPrice(itemID, livePrice)
    end

    -- Find entry in shopping list
    local cfg = VoidUI:GetModuleConfig("Auction")
    local list = cfg.shoppingList or {}
    for _, entry in ipairs(list) do
        if entry.itemID == itemID then
            local threshold = entry.threshold
            -- If threshold is 0 (auto), compute from 7d mean
            if (not threshold or threshold == 0) then
                local mean = AH:GetMarketMean(itemID, 7)
                if mean and mean > 0 then
                    threshold = math.floor(mean * ((cfg.shopAlertThresholdPct or 80) / 100))
                end
            end

            -- the cheapest one up counts (livePrice leaves single dumps out of the market price, but a cheap
            -- one is exactly what you're waiting for); Watch.lua logged it from this same search
            local price = livePrice
            local cheap = AH.Watch and AH.Watch.Cheapest(itemID, 120)
            if cheap and (not price or cheap < price) then price = cheap end
            if price and price > 0 and threshold and threshold > 0 and price <= threshold then
                shopAlertResults[#shopAlertResults + 1] = {
                    itemID = itemID,
                    name = entry.itemName,
                    price = price,
                    threshold = threshold,
                }
                -- one alert per find: Watch.lua already alerted from the search itself (it skips a repeat)
                if AH.Watch then AH.Watch.Alert(itemID, entry.itemName, price, threshold)
                else FireShoppingAlert(entry.itemName, price, threshold) end
            end
            break
        end
    end

    CheckShoppingScanComplete()
end

function FireShoppingAlert(name, price, threshold)
    local pct = threshold > 0 and math.floor((price / threshold) * 100) or 0
    local msg = name .. " is " .. VoidUI:FormatMoney(price) .. " (" .. pct .. "% of threshold)"
    print("|cff00ff00VoidAH DEAL|r: " .. msg)

    local cfg = VoidUI:GetModuleConfig("Auction")
    if cfg.shopAlertRaidWarning then
        RaidNotice_AddMessage(RaidWarningFrame, "|cff00ff00AH Deal: " .. name .. " — " .. VoidUI:FormatMoney(price) .. "|r", ChatTypeInfo["RAID_WARNING"])
    end
end

function CheckShoppingScanComplete()
    -- Check if any queries still pending
    for _ in pairs(shopQueryPending) do return end

    shopQueryActive = false
    local count = #shopAlertResults
    if count > 0 then
        print("|cff00ffffVoidAH|r: Shopping scan complete — |cff00ff00" .. count .. " deal(s) found!|r")
    else
        print("|cff00ffffVoidAH|r: Shopping scan complete — no deals below threshold.")
    end

    -- Refresh UI if scan tab is open
    if tabFrames and tabFrames[5] then
        UpdateShoppingList(tabFrames[5])
    end
end

----------------------------------------------------------------------
-- VoidGear suggestions: when VoidGear is loaded, what its Prep tab says to buy
-- (enchants, gems, consumables for your spec) shows under your own list, with
-- the same price and Buy jump. VoidAH never needs VoidGear: without it this
-- section simply isn't built. VoidGear.Prep:GetShoppingList() returns
-- { { id, count, have, consumable }, ... } or nil.
----------------------------------------------------------------------
local VG_ROWS = 11
local VG_TOP = -66 - 10 * 20 - 10   -- under the 10 shopping-list rows

-- The list is worked out ONCE per Auction House visit / finished scan, not on
-- every redraw: the shopping list redraws on every scan-progress tick, and
-- re-running VoidGear each time made the rows flicker while prices filled in
-- (seen 2026-10-30). While a scan or the shopping-list price check runs, the
-- section just says it's waiting.
local vgSnapshot          -- { list = {...}, mode = "Best"|"Budget" } or nil = work it out next time
local vgSnapshotKey       -- AH visit + spec + Best/Budget it was made for
local vgRetryQueued = false   -- VoidGear said "still loading": ask again in a second
local vgRetries, vgRetryKey = 0, nil   -- per list key; a gear or bag change starts over
local VG_MAX_RETRIES = 10

-- Your gear or bags changed (an enchant or gem put on, something bought): work
-- the list out again. Without this, items you'd bought and used still showed
-- as needed until the next scan (2026-10-30). Batched: one redraw per burst.
local vgDirtyPending = false
local vgWatch = CreateFrame("Frame")
vgWatch:RegisterEvent("PLAYER_EQUIPMENT_CHANGED")
vgWatch:RegisterEvent("BAG_UPDATE_DELAYED")
vgWatch:RegisterUnitEvent("UNIT_INVENTORY_CHANGED", "player")
vgWatch:SetScript("OnEvent", function()
    vgSnapshot = nil
    vgRetries = 0
    if vgDirtyPending then return end
    vgDirtyPending = true
    C_Timer.After(0.5, function()
        vgDirtyPending = false
        local scanTab = tabFrames and tabFrames[5]
        if scanTab and scanTab:IsVisible() then UpdateShoppingList(scanTab) end
    end)
end)

local function VoidGearPrep()
    local vg = _G.VoidGear
    return vg and vg.Prep and vg.Prep.GetShoppingList and vg.Prep or nil
end

-- Jump to Browse and search an item by name (same as the shopping list's Buy).
local function BuyByName(name)
    if not AH or not AH.ahOpen then
        print("|cff00c7ffVoidAH|r: Open the Auction House first.")
        return
    end
    currentBuyTarget = nil
    if SetActiveTab then SetActiveTab(1) end
    if tabFrames and tabFrames[1] and tabFrames[1]._searchBox then
        tabFrames[1]._searchBox:SetText(name or "")
    end
    if BrowseSearch then BrowseSearch(name or "") end
    if VoidAH_UpdateBuyTargetBanner then VoidAH_UpdateBuyTargetBanner() end
end
-- For other addons (VoidGear's Prep tab "Search AH"): search an item by name in
-- VoidAH's Browse tab. Blizzard's own AH window is hidden while VoidAH's is up,
-- so filling Blizzard's search box there did nothing you could see.
VoidAH_SearchItem = BuyByName

local function UpdateVoidGearSuggestions(parent)
    local prep = VoidGearPrep()
    if not prep then return end
    if not parent._vgRows then
        local head = parent:CreateFontString(nil, "OVERLAY")
        VoidUI:SetFont(head, 11, "OUTLINE")
        head:SetPoint("TOPLEFT", 480, VG_TOP)
        parent._vgHead = head
        parent._vgRows = {}
        for i = 1, VG_ROWS do
            local row = CreateFrame("Frame", nil, parent)
            row:SetSize(380, 18)
            row:SetPoint("TOPLEFT", 480, VG_TOP - 20 - (i - 1) * 20)
            local fs = row:CreateFontString(nil, "OVERLAY")
            VoidUI:SetFont(fs, 9, "")
            fs:SetPoint("LEFT", 0, 0)
            fs:SetWidth(310)
            fs:SetJustifyH("LEFT")
            fs:SetWordWrap(false)
            row._text = fs
            row._buyBtn = CreateButton(row, 44, 18, "|cff00ff00Buy|r", nil)
            row._buyBtn:SetPoint("RIGHT", row, "RIGHT", 0, 0)
            row:Hide()
            parent._vgRows[i] = row
        end
    end

    local busy = (AH.scanning) or shopQueryActive
    if busy then
        parent._vgHead:SetText("|cff00ffffVoidGear suggestions|r  |cff888888waiting for the scan to finish...|r")
        for i = 1, VG_ROWS do parent._vgRows[i]:Hide() end
        vgSnapshot = nil   -- prices are changing: work it out again afterwards
        return
    end
    -- a new AH visit, another spec or a Best/Budget switch in VoidGear: new list
    local specIdx = GetSpecialization and GetSpecialization() or 0
    local modeNow = (prep.GetMode and prep:GetMode() == "budget") and "Budget" or "Best"
    local key = ahSessionID .. ":" .. specIdx .. ":" .. modeNow
    if not vgSnapshot or vgSnapshotKey ~= key then
        local ok, l, pending = pcall(prep.GetShoppingList, prep)
        if not ok or not l then
            -- not ready (no data for this spec, or still loading): say so, try again next redraw
            parent._vgHead:SetText("|cff00ffffVoidGear suggestions|r  |cff888888not available for this spec yet|r")
            for i = 1, VG_ROWS do parent._vgRows[i]:Hide() end
            vgSnapshot = nil
            return
        end
        -- only what's still to buy (a gem you already carry enough of isn't)
        local todo = {}
        for _, e in ipairs(l) do
            if e.consumable or (e.count or 1) - (e.have or 0) > 0 then todo[#todo + 1] = e end
        end
        vgSnapshot, vgSnapshotKey = { list = todo, mode = modeNow, pending = pending }, key
    end
    -- Some of your gear (or a consumable's tooltip) was still loading: show what
    -- there is, then work it out again shortly. A just-equipped ring reported no
    -- socket, and its gem stayed off the list until the AH was reopened (2026-11-03).
    local list, mode = vgSnapshot.list, vgSnapshot.mode
    if vgSnapshot.pending then
        if vgRetryKey ~= key then vgRetryKey, vgRetries = key, 0 end
        if vgRetries < VG_MAX_RETRIES then   -- something that never loads must not poll forever
            vgSnapshot = nil
            if not vgRetryQueued then
                vgRetryQueued = true
                vgRetries = vgRetries + 1
                C_Timer.After(1, function()
                    vgRetryQueued = false
                    local scanTab = tabFrames and tabFrames[5]
                    if scanTab and scanTab:IsVisible() then UpdateShoppingList(scanTab) end
                end)
            end
        end
    end
    parent._vgHead:SetText(("|cff00ffffVoidGear suggestions|r  |cff888888(%s -- set in VoidGear's Prep tab)|r"):format(mode))
    if #list == 0 then
        parent._vgHead:SetText("|cff00ffffVoidGear suggestions|r  |cff66ff66nothing to buy|r")
    end

    for i = 1, VG_ROWS do
        local row = parent._vgRows[i]
        local e = list[i]
        if i == VG_ROWS and #list > VG_ROWS then
            row._text:SetText(("|cff888888+%d more in VoidGear's Prep tab (/vgear prep)|r"):format(#list - VG_ROWS + 1))
            row._buyBtn:Hide()
            row:Show()
        elseif e then
            local name = C_Item.GetItemNameByID(e.id)
            if not name then C_Item.RequestLoadItemDataByID(e.id) end
            local price = AH:GetPrice(e.id)
            local priceStr = price and VoidUI:FormatMoney(price) or "|cff888888no price yet|r"
            local what
            if e.consumable then
                what = (name or "?") .. "  |cff888888(none in bags)|r"
            else
                local need = math.max((e.count or 1) - (e.have or 0), 0)
                what = ("%dx %s"):format(need, name or "?")
            end
            row._text:SetText(what .. " -- " .. priceStr)
            row._buyBtn:SetScript("OnClick", function()
                local n = C_Item.GetItemNameByID(e.id) or name
                if not n then   -- item data still loading: an empty search would list everything
                    C_Item.RequestLoadItemDataByID(e.id)
                    return
                end
                BuyByName(n)
            end)
            row._buyBtn:Show()
            row:Show()
        else
            row:Hide()
        end
    end
end

----------------------------------------------------------------------
-- Shopping List: UI display
----------------------------------------------------------------------
function UpdateShoppingList(parent)
    if not parent._shopRows then return end
    local cfg = VoidUI:GetModuleConfig("Auction")
    local list = cfg.shoppingList or {}
    -- scrolled (mouse wheel on the rows): keep the offset inside the list as rows come and go
    local off = math.max(0, math.min(parent._shopOffset or 0, #list - 10))
    parent._shopOffset = off
    if parent._shopLabel then
        parent._shopLabel:SetText("|cff00ffffShopping List|r" .. (#list > 10
            and ("  |cff888888%d-%d of %d (scroll)|r"):format(off + 1, off + 10, #list) or ""))
    end

    for i = 1, 10 do
        local row = parent._shopRows[i]
        local entry = list[i + off]
        if entry then
            local price = AH:GetPrice(entry.itemID)
            -- the cheapest one seen in the last hour (Watch.lua): the market price leaves a lone cheap listing out,
            -- and that one is what you're waiting for
            local cheap = AH.Watch and AH.Watch.Cheapest(entry.itemID, 3600)
            if cheap and (not price or cheap < price) then price = cheap end
            local priceStr = price and VoidUI:FormatMoney(price) or "no data"
            local threshStr = (entry.threshold and entry.threshold > 0) and VoidUI:FormatMoney(entry.threshold) or "auto"

            -- Color green if price is at or below threshold
            local color = "|cffffffff"
            if price and entry.threshold and entry.threshold > 0 and price <= entry.threshold then
                color = "|cff00ff00"
            end

            -- an amount (VoidProf's "add mats"): what's in your bags and bank toward it
            local needStr = ""
            if entry.need then
                local have = C_Item.GetItemCount(entry.itemID, true) or 0
                needStr = have >= entry.need and ("  |cff00ff00%d / %d: done|r"):format(have, entry.need)
                    or ("  |cffffd200%d / %d|r"):format(have, entry.need)
            end
            row._text:SetText(color .. entry.itemName .. "|r — " .. priceStr .. "  |cff888888(max: " .. threshStr .. ")|r" .. needStr)
            row._itemID, row._itemName = entry.itemID, entry.itemName   -- the hover's time table (Times.lua)
            row._removeBtn:Show()

            -- Wire Buy button: switch to Browse tab and search this item
            local buyName = entry.itemName
            local buyID   = entry.itemID
            row._buyBtn:SetScript("OnClick", function()
                if not AH or not AH.ahOpen then
                    print("|cff00c7ffVoidAH|r: Open the Auction House first.")
                    return
                end
                -- an entry with an amount tracks it like the Professions tab's Buy ("12 / 29 in bags")
                local need = entry.need
                currentBuyTarget = need and { itemName = buyName, itemID = buyID, qtyNeeded = need } or nil
                if SetActiveTab then SetActiveTab(1) end
                if tabFrames and tabFrames[1] and tabFrames[1]._searchBox then
                    tabFrames[1]._searchBox:SetText(buyName or "")
                end
                if BrowseSearch then
                    BrowseSearch(buyName or "")
                end
                if VoidAH_UpdateBuyTargetBanner then VoidAH_UpdateBuyTargetBanner() end
            end)
            row._buyBtn:Show()
            row:Show()
        else
            row._text:SetText("")
            row._removeBtn:Hide()
            if row._buyBtn then row._buyBtn:Hide() end
            row:Hide()
        end
    end
    UpdateVoidGearSuggestions(parent)
end

----------------------------------------------------------------------
-- Scan progress update (called via callbacks)
----------------------------------------------------------------------
local function UpdateScanProgress()
    if not tabFrames or not tabFrames[5] then return end
    local parent = tabFrames[5]

    if AH.scanning then
        local pct = math.floor(AH.scanProgress * 100)
        local label
        local pr = AH._pricing
        local fin = AH._finishing
        if pr and pr.ids and #pr.ids > 0 then
            label = "Pricing items: " .. math.floor((pr.i - 1) * 100 / #pr.ids) .. "% (" .. (pr.i - 1) .. " / " .. #pr.ids .. ")"
        elseif fin and fin.steps and fin.steps[fin.i] then
            label = "Saving: " .. fin.steps[fin.i][1]
        elseif AH.scanType == "browse" and AH._browseCatIndex then
            local catName = GetItemClassInfo(AH._browseCatClassID) or ""
            label = "Browse: " .. pct .. "% — " .. AH._browseCatIndex .. "/" .. AH.scanTotal .. " " .. catName .. " (" .. AH.scanProcessed .. " items)"
        else
            label = (AH.scanType or "Scan") .. ": " .. pct .. "% (" .. AH.scanProcessed .. " / " .. AH.scanTotal .. ")"
        end
        parent._progressText:SetText(label)
        local barW = math.max(1, (parent._progressBg:GetWidth() - 2) * AH.scanProgress)
        parent._progressBar:SetWidth(barW)
    else
        parent._progressText:SetText("Idle")
        parent._progressBar:SetWidth(1)
    end

    -- Cooldown display
    if AH.scanning and AH.scanType == "full" then
        parent._fullCooldown:SetText((AH.scanTotal or 0) == 0
            and "|cffffd100Waiting for Blizzard...|r" or "|cffffd100Scanning...|r")
    elseif AH:CanFullScan() then
        parent._fullCooldown:SetText("|cff00ff00Ready|r")
    else
        parent._fullCooldown:SetText("|cffff4444Cooldown: " .. VoidUI:FormatTime(AH:FullScanCooldownLeft()) .. "|r")
    end

    -- Stats
    local lastFull = AH:GetLastFullScan()
    local lastBrowse = AH:GetLastBrowseScan()
    local stats = "Items in DB: |cffffffff" .. AH:GetDBStats() .. "|r\n"
    stats = stats .. "Last full scan: |cffffffff" .. (lastFull > 0 and date("%H:%M:%S", lastFull) or "Never") .. "|r\n"
    stats = stats .. "Last browse scan: |cffffffff" .. (lastBrowse > 0 and date("%H:%M:%S", lastBrowse) or "Never") .. "|r\n"
    stats = stats .. "Realm: |cffffffff" .. VoidUI.AH.Realm() .. "|r"
    -- WoW Forever: each auction house has its own prices (Auction.lua HouseKey)
    if AH.openHouse then stats = stats .. "\nPrices for: |cffffffff" .. AH:HouseName() .. "|r" end
    parent._statsText:SetText(stats)

    UpdateShoppingList(parent)
end

----------------------------------------------------------------------
-- AH Callbacks — wire engine events to UI
----------------------------------------------------------------------
function AH:OnScanStart(scanType)
    UpdateScanProgress()
end

function AH:OnScanProgress(progress)
    UpdateScanProgress()
    UpdateStatusBar()
end

function AH:OnScanComplete(scanType)
    UpdateScanProgress()
    UpdateStatusBar()
    -- The Sell list: built while the full scan ran (no AH "can it be posted?" check then, see IsUnsellable) and
    -- sorted by the old prices. Build it again with the new ones. (The user, 2026-12-04: the list stayed short until
    -- another tab or closing the AH.)
    if scanType == "full" and panel and panel:IsShown() and activeTab == 2 then QueueSellRebuild() end
end

function AH:OnAHShow()
    CreatePanel()

    -- Hide Blizzard AH so only VoidUI is visible (no timer — immediate to prevent flicker)
    if AuctionHouseFrame then
        AuctionHouseFrame:SetAlpha(0)
        AuctionHouseFrame:EnableMouse(false)
        AuctionHouseFrame:SetFrameStrata("BACKGROUND")
        for _, child in pairs({AuctionHouseFrame:GetChildren()}) do
            pcall(function() child:EnableMouse(false) end)
            pcall(function() child:EnableKeyboard(false) end)
        end
        if not AuctionHouseFrame._voidHooked then
            hooksecurefunc(AuctionHouseFrame, "Show", function(self)
                self:SetAlpha(0)
                self:EnableMouse(false)
                self:SetFrameStrata("BACKGROUND")
                for _, child in pairs({self:GetChildren()}) do
                    pcall(function() child:EnableMouse(false) end)
                    pcall(function() child:EnableKeyboard(false) end)
                end
            end)
            AuctionHouseFrame._voidHooked = true
        end
    end

    BuildCategoryData()
    BuildTreeFlatList()
    browseView = BROWSE_VIEW_TREE
    selectedClassID = nil
    selectedSubClassID = nil
    browseOffset = 0
    ilvlSortOrder = nil
    buyItemKey = nil
    buyItemName = nil
    buyListings = {}
    buyIsCommodity = false
    pendingCommodityPurchase = nil
    wipe(pendingItems)
    sellUncachedTries, sellShownSig = 0, nil   -- a new visit: item info may load now, and draw the list fresh
    BuildSellableBagItems()
    panel:Show()
    SetActiveTab(1)
    UpdateStatusBar()
    UpdateScanProgress()

    -- Auto-scan shopping list after a short delay (this AH session only: a quick
    -- close + reopen must not start two scans)
    local mySession = ahSessionID
    C_Timer.After(1.5, function()
        if AH.ahOpen and mySession == ahSessionID then
            StartShoppingListScan()
        end
    end)
end

function AH:OnAHClose()
    -- Bump session token so any pending long-running C_Timer callbacks
    -- (60s trash scan timeout, 30s shopping timeout) become no-ops when
    -- they fire post-close, even if the user reopens the AH quickly.
    ahSessionID = ahSessionID + 1
    shopQueryActive = false
    wipe(shopQueryPending)
    trashScanState = nil
    if panel and panel:IsShown() then panel:Hide() end
    UpdateStatusBar()
end

-- Step 3 (SellPlan.lua): the plan for the Sell tab's item at the quantity and duration chosen now. Needs the live
-- listings (sellPending._planIn, set when the search came back). Returns plan, rate, pace.
local function CurrentPlan(parent)
    local pin = sellPending._planIn
    if not (pin and pin.id == sellPending.itemID and AH.SellPlan and AH.SellPace) then return nil end
    local qty = math.max(1, tonumber(parent and parent._qtyBox and parent._qtyBox:GetText()) or 1)
    if not sellPending.isCommodity then qty = 1 end
    local isItem = sellPending.isItem
    local rate, pace = AH:SellPace(sellPending.itemID)
    local mine = VoidAH_Money and VoidAH_Money.MySales and VoidAH_Money.MySales(sellPending.itemID)
    local plan = AH.SellPlan(pin.rows, qty, pin.fast, rate, pace, {
        step = (isItem or not CopperAllowed()) and 100 or 1,
        round = function(p) return ToSilver(p, isItem) end,
        hours = ({ 12, 24, 48 })[sellPending.duration or 3],
        ownHigh = mine and mine.soldHigh,
        ownExpired = mine and mine.expLow,
    })
    return plan, rate, pace
end

-- Sell tab "What sells": the market's sales (Sales.lua) and your own (VoidAH_Money.MySales) for the selected item,
-- at the house you're posting to; then the goals (step 3) with their prices and times.
local function UpdateSellSales(parent)
    local label, txt = parent and parent._salesLabel, parent and parent._salesText
    if not (label and txt) then return end
    local fastBtn, bestBtn, note = parent._fastBtn, parent._bestBtn, parent._planNote
    local id = sellPending.itemID
    if not (VoidAH_Money and VoidAH_Money.MySales and id) then
        label:Hide(); txt:SetText("")
        if fastBtn then fastBtn:Hide(); bestBtn:Hide(); note:SetText("") end
        sellPending._lastPlan = nil
        return
    end
    local market = VoidAH_Money.MarketSalesText(id)
    local mine = VoidAH_Money.MySalesText(VoidAH_Money.MySales(id))
    local lines = {}
    lines[1] = market and ("Market here: " .. market)
        or "|cff888888Market: no sales seen yet (two full scans within 3 hours show them).|r"
    if mine then lines[#lines + 1] = "Your listings here (14 days): " .. mine end
    -- when it sells best, by server time (Times.lua; the user, 2026-11-23: "add the sell time-of-day")
    local when = AH.Times and AH.Times.SellText(id)
    if when then lines[#lines + 1] = when end
    label:Show()
    txt:SetText(table.concat(lines, "\n"))
    if not fastBtn then return end

    local function Money(c) return VoidUI:FormatMoney(math.max(0, math.floor(c or 0))) end
    local plan, rate, pace = CurrentPlan(parent)
    sellPending._lastPlan = plan
    if not plan then fastBtn:Hide(); bestBtn:Hide(); note:SetText(""); return end
    local goal = VoidUI:GetModuleConfig("Auction").sellGoal or "fast"
    -- "Best price" chosen: the boxes follow it as quantity / duration change (more units = a lower best, or none:
    -- then the fast price), never over a price the player typed (Sol 11-22). Setting the boxes runs this again.
    if goal == "best" and not sellPending._priceEdited and not sellPending._applyingGoal then
        local want = plan.best and plan.best.price or plan.fast.price
        local cur = (tonumber(parent._goldBox:GetText()) or 0) * 10000 + (tonumber(parent._silverBox:GetText()) or 0) * 100
            + (tonumber(parent._copperBox:GetText()) or 0)
        if cur ~= want then
            sellPending._applyingGoal = true
            parent._goldBox:SetText(tostring(math.floor(want / 10000)))
            parent._silverBox:SetText(tostring(math.floor((want % 10000) / 100)))
            parent._copperBox:SetText(tostring(want % 100))
            sellPending._applyingGoal = nil
            UpdateSellBreakdown(parent)   -- once more with the final price (the boxes changed one at a time)
            return
        end
    end
    local function label_(name, opt, on)
        local t = (on and "|cff3ddc84" or "|cffdddddd") .. name .. "|r " .. Money(opt.price)
        local e = AH.EtaText(opt.eta)
        return e and (t .. " |cff888888" .. e .. "|r") or t
    end
    fastBtn._text:SetText(label_("Sell fast", plan.fast, goal ~= "best" or not plan.best))
    fastBtn:Show()
    if plan.best then
        bestBtn._text:SetText(label_("Best price", plan.best, goal == "best"))
        bestBtn:Show()
    else
        bestBtn:Hide()
    end
    local notes = {}
    if plan.above then
        notes[#notes + 1] = ("|cffffd200Nothing has been seen selling above %s here (the cheaper ones sold first): at %s it may sit.|r"):format(
            Money(plan.above), Money(plan.fast.price))
    elseif not rate or not pace then
        notes[#notes + 1] = "|cff888888How long it takes: run two full scans a little apart (each pair watches the market).|r"
    elseif pace.few then
        notes[#notes + 1] = ("|cff888888Too few sales seen to time it (%d in %s of watching).|r"):format(pace.sales,
            pace.hours >= 1 and (math.floor(pace.hours + 0.5) .. "h") or (math.floor(pace.hours * 60) .. " min"))
    elseif not plan.best then
        local why = {
            ceiling = ("nothing has been seen selling above %s here."):format(Money(plan.ceiling)),
            expired = "your own listing at a higher price expired.",
            slow = "a higher price wouldn't sell within 12h at the pace seen.",
            top = "nothing is listed higher.",
        }
        notes[#notes + 1] = "|cff888888Best price is the fast price: " .. (why[plan.why] or why.slow) .. "|r"
    end
    if plan.best then
        notes[#notes + 1] = ("|cff888888Best price waits behind %d listed under it; buyers take the cheapest first.|r"):format(plan.best.ahead)
    end
    if plan.slow then
        notes[#notes + 1] = ("|cffffd200At the pace seen, about %d of these sell within %dh: list fewer, or expect the rest back.|r"):format(
            plan.slow.fits, ({ 12, 24, 48 })[sellPending.duration or 3] or 48)
    end
    if plan.hold then
        notes[#notes + 1] = ("|cffffd200Cheap today: it usually sells around %s. Best price waits for buyers, or keep it for later.|r"):format(
            Money(plan.hold.usual))
    end
    note:SetText(table.concat(notes, "\n"))
end

-- Sell tab: what this listing costs and earns (deposit, AH cut, what you get, vs vendor),
-- under Quantity. Redrawn on every price / quantity / duration change.
function UpdateSellBreakdown(parent)
    local txt = parent and parent._depositText
    if not txt then return end
    UpdateSellSales(parent)
    if not VoidAH_Money or not sellPending.itemID then txt:SetText(""); return end
    local unit = (tonumber(parent._goldBox:GetText()) or 0) * 10000
        + (tonumber(parent._silverBox:GetText()) or 0) * 100
        + (tonumber(parent._copperBox:GetText()) or 0)
    if unit <= 0 then txt:SetText(""); return end
    -- the price as it will actually post (whole silver where the AH requires it)
    unit = ToSilver(unit, not sellPending.isCommodity)
    local qty = math.max(1, tonumber(parent._qtyBox:GetText()) or 1)
    if not sellPending.isCommodity then qty = 1 end   -- single items post one at a time
    local duration = sellPending.duration or 3
    local dep, exact = VoidAH_Money.Deposit(sellPending.itemLocation, sellPending.itemID, duration, qty, sellPending.isCommodity, false)
    -- vendor price from this copy's link: scaled gear sells for more than its base item
    local loc = sellPending.itemLocation
    local link = loc and C_Item.DoesItemExist(loc) and C_Item.GetItemLink(loc)
    local b = VoidAH_Money.Breakdown(link or sellPending.itemID, unit, qty, dep)
    local note = sellPending._outlier and ("\n|cffffd200The cheapest listing is far under its usual %s (7-day median): "
        .. "priced near that, not under the dump. Buying the cheap one to relist can pay.|r"):format(VoidUI:FormatMoney(sellPending._outlier)) or ""
    -- listings far under the rest right now (AH.MarketPrice left them out): say so, so nobody wonders
    local d = sellPending._dump
    if d and note == "" then
        note = ("\n|cffffd200%d listed far under the rest (from %s): left out, priced from the market. "
            .. "Buying the cheap ones to relist can pay.|r"):format(d.lowN, VoidUI:FormatMoney(d.low))
    end
    txt:SetText(VoidAH_Money.BreakdownText(b, exact, ({ "12h", "24h", "48h" })[duration]) .. note)
end

-- Live lowest price arrived for the item on the Sell tab: price it with the same
-- % undercut SellTab_SetItem uses (the old path used the legacy flat 1s undercut,
-- silently replacing the % price) and rebuild the info line instead of appending.
-- mk (optional): AH.MarketPrice's info for this search (how many dumps it left out)
function ApplySellLivePrice(parent, perUnit, mk)
    -- One listing far under the item's usual price is a dump, not the market: don't chase it
    -- down. The user, 2026-11-09: Recipe: Heavy Crocolisk Stew was 30-63s for days (40s 4h
    -- earlier), one listing at 2s 57c, and the tab said "vendor it" for 5s. Under half the
    -- 7-day median (3+ days of data): price just under the median and say why.
    local undercutFrom, outlier = perUnit, nil
    local mean, nDays = AH:GetMarketMean(sellPending.itemID, 7)
    if mean and nDays and nDays >= 3 and perUnit < mean * 0.5 then
        undercutFrom, outlier = mean, mean
    end
    local price = UndercutPrice(undercutFrom, nil, sellPending.isItem)
    -- step 3: the plan queues behind what's listed now. With "Best price" chosen (and a best price known), post there.
    sellPending._planIn = (mk and mk.rows) and { id = sellPending.itemID, rows = mk.rows, fast = price } or nil
    if VoidUI:GetModuleConfig("Auction").sellGoal == "best" then
        local plan = CurrentPlan(parent)
        if plan and plan.best then price = plan.best.price end
    end
    -- Never replace a price the player typed while the search was in flight.
    if not sellPending._priceEdited then
        parent._goldBox:SetText(tostring(math.floor(price / 10000)))
        parent._silverBox:SetText(tostring(math.floor((price % 10000) / 100)))
        parent._copperBox:SetText(tostring(price % 100))
    end
    parent._sellInfo:SetText((sellPending._baseInfo or "") ..
        " | |cff00ff00Current: " .. VoidUI:FormatMoney(perUnit) .. "|r")
    sellPending._outlier = outlier   -- said under the breakdown (UpdateSellBreakdown)
    sellPending._dump = (mk and mk.lowN and mk.lowN > 0 and mk.low) and mk or nil
    UpdateSellBreakdown(parent)
end

-- The market price from an item's search results (AH.MarketPrice: dumps and trolls left out), + its info.
-- Every row, not row 1: WoW Forever doesn't hand them back cheapest first (2026-11-21, Scroll: UPDOG: single
-- troll listings at 30g / 9g / 49g / 70g sat above ~20 rows at 3s, and the price saved was 30g).
-- Bid-only auctions (no buyout) don't count.
-- Only the WHOLE market: a search can come back in pages and on Forever the first page isn't the cheapest one
-- (Sol 11-21), so a partial set asks the AH for the rest and returns nil, nil, true; the next results event
-- (more rows) prices it again.
local lastMore, retryMore = {}, {}
local function WholeMarket(hasFull, requestMore, arg, id)
    if not hasFull then return true end
    local ok, full = pcall(hasFull, arg)
    if not ok or full ~= false then return true end
    local now = GetTime()
    if requestMore and lastMore[id] ~= now then   -- once per results event (callers in one event share a frame)
        lastMore[id] = now
        pcall(requestMore, arg)
    elseif requestMore and not retryMore[id] and C_Timer then
        -- asked already this frame: the next page can arrive in the same frame, and then nothing would ask for the
        -- page after it (Sol 11-22). Ask again a moment later if it's still not all in.
        retryMore[id] = true
        C_Timer.After(0.3, function()
            retryMore[id] = nil
            local ok2, full2 = pcall(hasFull, arg)
            if ok2 and full2 == false then lastMore[id] = GetTime(); pcall(requestMore, arg) end
        end)
    end
    return false
end

-- the listings -> AH.MarketPrice, judged against the item's usual daily low (3+ days), the plain low kept in history
local function MarketFrom(list, itemID)
    local usual, nDays = AH:GetMarketMean(itemID, 7)
    local price, info, rows = AH.MarketPrice(list, (nDays or 0) >= 3 and usual or nil)
    if price and info and info.min then AH:NoteLow(itemID, info.min) end
    -- a watched item (Watch.lua): the cheapest and how many are up, logged; an alert at or under your max. The whole
    -- result is in (WholeMarket), so an empty list means none are up.
    if AH.Watch then
        local lo, units = nil, 0
        for _, r in ipairs(list) do
            if r[1] and r[1] > 0 and (not lo or r[1] < lo) then lo = r[1] end
            units = units + (r[2] or 1)
        end
        pcall(AH.Watch.Seen, itemID, lo, units)
    end
    if info then info.rows = rows end   -- every listing, cheapest first: the Sell tab's plan (step 3) queues behind them
    return price, info
end

local function MarketItemPrice(searchItemKey)
    if not WholeMarket(C_AuctionHouse.HasFullItemSearchResults, C_AuctionHouse.RequestMoreItemSearchResults,
                       searchItemKey, searchItemKey.itemID) then return nil, nil, true end
    local n = C_AuctionHouse.GetNumItemSearchResults(searchItemKey) or 0
    local list = {}
    for i = 1, n do
        local r = C_AuctionHouse.GetItemSearchResultInfo(searchItemKey, i)
        local b = r and VoidUI.AH.SafeNum(r.buyoutAmount)   -- per item (quantity = identical listings grouped)
        if b and b > 0 then list[#list + 1] = { b, VoidUI.AH.SafeNum(r.quantity) or 1 } end
    end
    return MarketFrom(list, searchItemKey.itemID)
end

-- the same for a commodity (unit prices)
local function MarketCommodityPrice(itemID)
    if not WholeMarket(C_AuctionHouse.HasFullCommoditySearchResults, C_AuctionHouse.RequestMoreCommoditySearchResults,
                       itemID, itemID) then return nil, nil, true end
    local n = C_AuctionHouse.GetNumCommoditySearchResults(itemID) or 0
    local list = {}
    for i = 1, n do
        local r = C_AuctionHouse.GetCommoditySearchResultInfo(itemID, i)
        local u = r and VoidUI.AH.SafeNum(r.unitPrice)
        if u and u > 0 then list[#list + 1] = { u, VoidUI.AH.SafeNum(r.quantity) or 1 } end
    end
    return MarketFrom(list, itemID)
end

function AH:OnItemSearchResults(itemKey)
    -- Trash scan routing: always check first so the price DB updates even
    -- if this result was also interesting to another flow.
    if trashScanState and itemKey and itemKey.itemID and trashScanState.pending[itemKey.itemID] then
        local searchItemKey = C_AuctionHouse.MakeItemKey(itemKey.itemID)
        local livePrice, partial = nil, false
        if searchItemKey then
            local _
            livePrice, _, partial = MarketItemPrice(searchItemKey)
        end
        if not partial then OnTrashScanResult(itemKey.itemID, livePrice) end   -- partial: wait for the rest
        -- Fall through so other flows (buy listings, sell pending) can still use it
    end

    -- Shopping list routing: if this item is from a shopping scan, handle it there
    if shopQueryActive and itemKey and itemKey.itemID and shopQueryPending[itemKey.itemID] then
        local searchItemKey = C_AuctionHouse.MakeItemKey(itemKey.itemID)
        local livePrice, partial = nil, false
        if searchItemKey then
            local _
            livePrice, _, partial = MarketItemPrice(searchItemKey)
        end
        if not partial then OnShoppingSearchResult(itemKey.itemID, livePrice) end   -- partial: wait for the rest
        return
    end

    -- Buy listing routing: populate listings view
    if browseView == BROWSE_VIEW_LISTINGS and buyItemKey and itemKey
    and itemKey.itemID == buyItemKey.itemID then
        buyListings = {}
        buyIsCommodity = false
        local numBuyResults = C_AuctionHouse.GetNumItemSearchResults(buyItemKey)
        for idx = 1, (numBuyResults or 0) do
            local r = C_AuctionHouse.GetItemSearchResultInfo(buyItemKey, idx)
            if r then
                buyListings[#buyListings + 1] = {
                    auctionID = r.auctionID,
                    buyoutAmount = VoidUI.AH.SafeNum(r.buyoutAmount),
                    bidAmount = VoidUI.AH.SafeNum(r.bidAmount),
                    minBid = VoidUI.AH.SafeNum(r.minBid),
                    quantity = VoidUI.AH.SafeNum(r.quantity) or 1,
                    itemKey = r.itemKey,
                    owners = r.owners or {},
                    timeLeft = r.timeLeft,
                    containsAccountItem = r.containsAccountItem,
                    containsOwnerItem = r.containsOwnerItem,
                    variant = AuctionVariant(r.itemLink),
                    order = idx,
                }
            end
        end
        -- Sort by what you'd pay to buy it now (the buyout; a bid-only listing by its bid), cheapest first. The
        -- server's price order isn't that on WoW Forever: a 103g 31s Runecloth Bag sat above the 4g 99s 99c ones
        -- (the user, 2026-11-23), likely a cheap starting bid under a huge buyout.
        local function payNow(l) return l.buyoutAmount or l.minBid end
        table.sort(buyListings, function(a, b)
            local pa, pb = payNow(a), payNow(b)
            if pa and pb and pa ~= pb then return pa < pb end
            if (pa == nil) ~= (pb == nil) then return pa ~= nil end
            return a.order < b.order
        end)
        -- WoW Forever bait listings (Money.lua BaitTimes): a small bid under a buyout several times what the item goes for.
        -- The item's price = the cheapest OTHER buyout listed, or your scans' price when that's lower or none is up.
        local c1, c1l, c2
        for _, l in ipairs(buyListings) do
            local b = l.buyoutAmount
            if b and b > 0 then
                if not c1 or b < c1 then c1, c1l, c2 = b, l, c1
                elseif not c2 or b < c2 then c2 = b end
            end
        end
        local scanned = VoidUI.AH.SafeNum(AH:GetPrice(itemKey.itemID))
        if scanned and scanned <= 0 then scanned = nil end
        for _, l in ipairs(buyListings) do
            local known = (l == c1l) and c2 or c1
            if scanned and (not known or scanned < known) then known = scanned end
            l.baitX = IS_FOREVER and VoidAH_Money and VoidAH_Money.BaitTimes(l.minBid, l.buyoutAmount, known) or nil
        end
        -- a watched item you opened to buy (Watch.lua): its cheapest is logged too (sorted by price, so the first
        -- page has it; the count only when the whole list is in)
        if AH.Watch and #buyListings > 0 then
            local lo, units = nil, 0
            for _, l in ipairs(buyListings) do
                local b = l.buyoutAmount
                if b and b > 0 and (not lo or b < lo) then lo = b end
                units = units + (l.quantity or 1)
            end
            local full = C_AuctionHouse.HasFullItemSearchResults and C_AuctionHouse.HasFullItemSearchResults(buyItemKey)
            if lo then pcall(AH.Watch.Seen, itemKey.itemID, lo, full and units or nil) end
        end
        browseOffset = 0
        RefreshBrowseRows()
        ContinueMultiBuy()   -- buying several from a grouped row: on to the next auction
        -- Don't return — also let sell tab update if applicable
    end

    -- Update sell tab with results -- only for the item being sold (every trash-
    -- scan / buy-list result used to re-price it and clobber a typed price).
    if not tabFrames or not tabFrames[2] then return end
    if not sellPending.itemID or not itemKey or itemKey.itemID ~= sellPending.itemID then return end

    -- Get search results for the pending item
    local searchItemKey = C_AuctionHouse.MakeItemKey(sellPending.itemID)
    if not searchItemKey then return end

    -- the market price (buyoutAmount is per item; quantity counts identical listings grouped together:
    -- 14 at 36s read as 2s 57c each, 2026-11-09)
    local perUnit, mk = MarketItemPrice(searchItemKey)
    if perUnit then
        AH:SetPrice(sellPending.itemID, perUnit)
        ApplySellLivePrice(tabFrames[2], perUnit, mk)
    end
end

function AH:OnCommoditySearchResults(itemID)
    -- Trash scan routing: always check first to populate the price DB.
    if trashScanState and itemID and trashScanState.pending[itemID] then
        local livePrice, _, partial = MarketCommodityPrice(itemID)
        if not partial then OnTrashScanResult(itemID, livePrice) end   -- partial: wait for the rest
        -- Fall through so other flows can still use the result
    end

    -- Shopping list routing: if this commodity is from a shopping scan, handle it there
    if shopQueryActive and itemID and shopQueryPending[itemID] then
        local livePrice, _, partial = MarketCommodityPrice(itemID)
        if not partial then OnShoppingSearchResult(itemID, livePrice) end   -- partial: wait for the rest
        return
    end

    -- Buy listing routing: populate commodity listings view
    if browseView == BROWSE_VIEW_LISTINGS and buyItemKey and itemID
    and itemID == buyItemKey.itemID then
        buyListings = {}
        buyIsCommodity = true
        local numBuyResults = C_AuctionHouse.GetNumCommoditySearchResults(itemID)
        for idx = 1, (numBuyResults or 0) do
            local r = C_AuctionHouse.GetCommoditySearchResultInfo(itemID, idx)
            if r then
                buyListings[#buyListings + 1] = {
                    unitPrice = VoidUI.AH.SafeNum(r.unitPrice),
                    quantity = VoidUI.AH.SafeNum(r.quantity) or 1,
                    owners = r.owners or {},
                    numOwnerItems = r.numOwnerItems or 0,
                    containsAccountItem = r.containsAccountItem,
                    containsOwnerItem = r.containsOwnerItem,
                    order = idx,
                }
            end
        end
        -- cheapest first, whatever order the server sent (items come sorted by the starting bid on WoW Forever)
        table.sort(buyListings, function(a, b)
            local pa, pb = a.unitPrice, b.unitPrice
            if pa and pb and pa ~= pb then return pa < pb end
            if (pa == nil) ~= (pb == nil) then return pa ~= nil end
            return a.order < b.order
        end)
        if AH.Watch and #buyListings > 0 then   -- a watched commodity (Watch.lua), as for items above
            local lo, units = nil, 0
            for _, l in ipairs(buyListings) do
                local u = l.unitPrice
                if u and u > 0 and (not lo or u < lo) then lo = u end
                units = units + (l.quantity or 1)
            end
            local full = C_AuctionHouse.HasFullCommoditySearchResults and C_AuctionHouse.HasFullCommoditySearchResults(itemID)
            if lo then pcall(AH.Watch.Seen, itemID, lo, full and units or nil) end
        end
        browseOffset = 0
        RefreshBrowseRows()
    end

    if not tabFrames or not tabFrames[2] then return end
    if not sellPending.itemID or sellPending.itemID ~= itemID then return end

    local unitPrice, mk = MarketCommodityPrice(itemID)
    if unitPrice then
        AH:SetPrice(itemID, unitPrice)
        ApplySellLivePrice(tabFrames[2], unitPrice, mk)
    end
end

function AH:OnOwnedAuctionsUpdated()
    UpdateMyAuctions()
end

function AH:OnAuctionCreated(auctionID)
    print("|cff00ff00VoidAH|r: Auction posted successfully!")

    -- Update Recent Posts (server-confirmed)
    if tabFrames and tabFrames[2] and sellPending._lastPostName then
        local parent = tabFrames[2]
        local entry = sellPending._lastPostQty .. "x " .. sellPending._lastPostName
            .. " @ " .. VoidUI:FormatMoney(sellPending._lastPostPrice) .. " each"
        for i = 3, 2, -1 do
            parent._recentPosts[i]:SetText(parent._recentPosts[i - 1]:GetText())
        end
        parent._recentPosts[1]:SetText("|cff00ff00" .. entry .. "|r")
        if VoidAH_Money then
            local info = sellPending._lastPostInfo or {}
            info.aid = auctionID
            VoidAH_Money.RecordPost(sellPending._lastPostName, sellPending._lastPostQty, sellPending._lastPostDeposit, info)
        end
        sellPending._lastPostName = nil
        sellPending._lastPostDeposit = nil
        sellPending._lastPostInfo = nil
    end

    -- Refresh owned auctions + bag grid, then auto-select the next item
    -- in whichever section the user was just selling from.
    local advanceSection = sellPending._section or "ah"
    sellPending._section = nil

    C_Timer.After(0.5, function()
        AH:QueryOwnedAuctions()
        BuildSellableBagItems()
        RefreshSellItemList()

        -- Find first non-divider item in the target section
        local nextItem
        for _, it in ipairs(sellBagItems) do
            if it and not it.isDivider and it.section == advanceSection then
                nextItem = it
                break
            end
        end
        -- Fallback: any AH item
        if not nextItem then
            for _, it in ipairs(sellBagItems) do
                if it and not it.isDivider and it.section == "ah" then
                    nextItem = it
                    break
                end
            end
        end

        if nextItem and nextItem.bag and nextItem.slot then
            local loc = ItemLocation:CreateFromBagAndSlot(nextItem.bag, nextItem.slot)
            if loc and C_Item.DoesItemExist(loc) and tabFrames and tabFrames[2] then
                SellTab_SetItem(tabFrames[2], loc)
            end
        end
    end)
end

----------------------------------------------------------------------
-- Commodity Purchase Callbacks
----------------------------------------------------------------------
-- The server's real quote for the started purchase. Never auto-confirm: the
-- player only saw the cheapest unit price, and a large quantity climbs into
-- pricier listings. Show the total and let "Buy Now" pay (Blizzard's buy dialog
-- does the same two-step).
function AH:OnCommodityPriceUpdated(unitPrice, totalPrice)
    local p = pendingCommodityPurchase
    if not p then return end
    local bar = tabFrames and tabFrames[1] and tabFrames[1]._confirmBar
    if not bar then return end
    local total, unit = VoidUI.AH.SafeNum(totalPrice), VoidUI.AH.SafeNum(unitPrice)
    local avg = unit or (total and p.quantity > 0 and math.floor(total / p.quantity + 0.5)) or nil
    -- a big order climbs into the pricey listings: say so before "Buy Now" (AH trap audit, 2026-11-24)
    local cheapest
    if buyIsCommodity and buyItemKey and buyItemKey.itemID == p.itemID then
        for _, l in ipairs(buyListings or {}) do
            local u = l.unitPrice
            if u and u > 0 and (not cheapest or u < cheapest) then cheapest = u end
        end
    end
    local market = VoidUI.AH.SafeNum(AH:GetPrice(p.itemID))
    local warn = VoidAH_Money and VoidAH_Money.CommodityAvgWarning(avg, cheapest, market)
    bar._info:SetText((warn and ("|cffff4040" .. warn .. "|r  ") or "") .. ("|cff00c7ff%d x %s|r  —  |cffffffff%s|r%s"):format(
        p.quantity, p.name or "item",
        total and VoidUI:FormatMoney(total) or "?",
        avg and ("  (avg " .. VoidUI:FormatMoney(avg) .. ")") or ""))
    bar._confirmBtn._text:SetText(warn and "|cffff4040Buy anyway|r" or "|cff00ff00Buy Now|r")
    bar._confirmBtn:SetScript("OnClick", function()
        if pendingCommodityPurchase ~= p then return end
        C_AuctionHouse.ConfirmCommoditiesPurchase(p.itemID, p.quantity)
        bar._info:SetText("|cffffd700Purchasing...|r")
        bar._confirmBtn:Disable()
    end)
    bar._confirmBtn:Enable()
end

function AH:OnCommodityPriceUnavailable()
    if not pendingCommodityPurchase then return end
    pendingCommodityPurchase = nil
    HideConfirmBar()
    print("|cffff4444[VoidAH]|r Not enough listed at that price any more -- try a smaller quantity.")
end

function AH:OnCommodityPurchaseSucceeded()
    pendingCommodityPurchase = nil
    HideConfirmBar()
    print("|cff00ff00[VoidAH]|r Purchase successful!")
    -- Refresh listings (re-checked when the timer fires: Back clears buyItemKey)
    if buyItemKey and browseView == BROWSE_VIEW_LISTINGS then
        C_Timer.After(0.5, function()
            local key = buyItemKey
            if not key or browseView ~= BROWSE_VIEW_LISTINGS then return end
            AH:_Enqueue(function()
                C_AuctionHouse.SendSearchQuery(key,
                    {{ sortOrder = Enum.AuctionHouseSortOrder.Price, reverseSort = false }}, false)
            end)
        end)
    end
end

function AH:OnCommodityPurchaseFailed()
    pendingCommodityPurchase = nil
    HideConfirmBar()
    print("|cffff4444[VoidAH]|r Purchase failed! Price may have changed.")
end

-- A bag addon hands a right-clicked item to the Sell tab, as Blizzard's bags do with the AH open (2026-11-25, a
-- CurseForge comment on VoidBags: "not being able to right-click items into auction is frustrating"; reproduced on
-- Forever: the right-click ATE the food instead). VoidBags calls this; true = the Sell tab took it.
function VoidAH_SetSellItem(itemLocation)
    if not (AH and AH.ahOpen and panel and panel:IsShown() and tabFrames and tabFrames[2]) then return false end
    if not (itemLocation and C_Item.DoesItemExist(itemLocation)) then return false end
    if activeTab ~= 2 then SetActiveTab(2) end
    SellTab_SetItem(tabFrames[2], itemLocation)
    return true
end

----------------------------------------------------------------------
-- Bag item click hook for Sell tab
----------------------------------------------------------------------
local function HookBagClicks()
    -- Hook ContainerFrameItemButton_OnModifiedClick if it exists (removed in TWW)
    if ContainerFrameItemButton_OnModifiedClick then
        pcall(function()
            hooksecurefunc("ContainerFrameItemButton_OnModifiedClick", function(self, button)
                if not AH.ahOpen or not panel or not panel:IsShown() or activeTab ~= 2 then return end
                if button == "LeftButton" then
                    local bag = self:GetParent():GetID()
                    local slot = self:GetID()
                    local itemLocation = ItemLocation:CreateFromBagAndSlot(bag, slot)
                    if itemLocation and C_Item.DoesItemExist(itemLocation) then
                        SellTab_SetItem(tabFrames[2], itemLocation)
                    end
                end
            end)
        end)
    end

    -- Hook HandleModifiedItemClick for both Blizzard and VoidUI bag clicks
    pcall(function()
        hooksecurefunc("HandleModifiedItemClick", function(itemLink)
            if not AH.ahOpen or not panel or not panel:IsShown() or activeTab ~= 2 then return end
            if not itemLink then return end
            local itemID = C_Item.GetItemInfoInstant(itemLink)
            if not itemID then return end
            -- 0-4 = backpack + bags, then the reagent bag (5)
            for bag = 0, (Enum.BagIndex and Enum.BagIndex.ReagentBag) or 5 do
                for slot = 1, C_Container.GetContainerNumSlots(bag) do
                    local info = C_Container.GetContainerItemInfo(bag, slot)
                    if info and info.itemID == itemID then
                        local itemLocation = ItemLocation:CreateFromBagAndSlot(bag, slot)
                        if itemLocation and C_Item.DoesItemExist(itemLocation) then
                            SellTab_SetItem(tabFrames[2], itemLocation)
                            return
                        end
                    end
                end
            end
        end)
    end)
end

----------------------------------------------------------------------
-- Status bar update ticker
----------------------------------------------------------------------
local function StartStatusTicker()
    C_Timer.NewTicker(1, function()
        if panel and panel:IsShown() then
            UpdateStatusBar()
            if AH.scanning then
                UpdateScanProgress()
            end
        end
    end)
end

----------------------------------------------------------------------
-- Browse results event hook (for non-scan browsing)
----------------------------------------------------------------------
local browseEventFrame = CreateFrame("Frame")
if AH.supported then   -- event doesn't exist on the classic auction house
    browseEventFrame:RegisterEvent("AUCTION_HOUSE_BROWSE_RESULTS_UPDATED")
end
browseEventFrame:RegisterEvent("ITEM_DATA_LOAD_RESULT")
browseEventFrame:RegisterEvent("BAG_UPDATE")
browseEventFrame:SetScript("OnEvent", function(self, event, ...)
    if event == "AUCTION_HOUSE_BROWSE_RESULTS_UPDATED" then
        -- Only a BROWSE scan owns these results. A full price scan (ReplicateItems, which
        -- 1.2.11 starts in the background when prices are stale) must not hide what the
        -- player searches for -- it did, so Browse showed nothing until the scan ended.
        local browseScanRunning = AH.scanning and AH.scanType == "browse"
        if not browseScanRunning and panel and panel:IsShown() and activeTab == 1 and browseView == BROWSE_VIEW_RESULTS then
            UpdateBrowseResults()
        end
    elseif event == "ITEM_DATA_LOAD_RESULT" then
        local itemID, success = ...
        -- Expansion now known for an item the filter had to keep: re-filter once
        -- (coalesced), so old-expansion items drop out of the list.
        if success and expansionPending[itemID] then
            expansionPending[itemID] = nil
            if not pendingRefilter then
                pendingRefilter = true
                C_Timer.After(0.3, function()
                    pendingRefilter = false
                    if browseView == BROWSE_VIEW_RESULTS and panel and panel:IsShown() and activeTab == 1 then
                        UpdateBrowseResults()
                    end
                end)
            end
        end
        if success and pendingItems[itemID] then
            pendingItems[itemID] = nil
            -- Cache base ilvl (fallback for commodities with no itemKey.itemLevel)
            local _, _, _, itemLevel = C_Item.GetItemInfo(itemID)
            if itemLevel then
                ilvlCache[itemID] = itemLevel
            end
            -- Fill in ilvl on results that don't have one yet (itemKey.itemLevel was 0)
            for _, r in ipairs(browseResults) do
                if r.itemID == itemID and not r.ilvl and ilvlCache[itemID] then
                    r.ilvl = ilvlCache[itemID]
                end
            end
            -- Coalesce refreshes
            if not pendingRefresh then
                pendingRefresh = true
                C_Timer.After(0.1, function()
                    pendingRefresh = false
                    if browseView == BROWSE_VIEW_RESULTS and panel and panel:IsShown() then
                        if ilvlSortOrder then
                            SortBrowseResults()
                        end
                        RefreshBrowseRows()
                    end
                end)
            end
        end
    elseif event == "BAG_UPDATE" then
        -- fires once per bag per change (several in a row): one rebuild per burst
        if panel and panel:IsShown() and activeTab == 2 then QueueSellRebuild() end
    end
end)

----------------------------------------------------------------------
-- Professions Tab — leveling shopping lists
----------------------------------------------------------------------
function BuildProfessionsTab(parent)
    -- The plans come from VoidProf (the profession brain since 2026-11-03);
    -- this tab shows what to buy and the prices. Without VoidProf: a pointer.
    local planner = VoidProf and VoidProf.Planner
    local plans = planner and planner:List() or {}

    -- Map profession name → { rank = N, maxRank = M } so we can show
    -- live skill levels in the plan title and color-code each step.
    local function GetActiveProfessionInfo()
        local info = {}
        if not GetProfessions then return info end
        -- prof1, prof2, archaeology, fishing, cooking, and on WoW Forever First Aid after them
        -- (the user's First Aid was missing from this tab, 2026-11-09)
        local list = { GetProfessions() }
        for i = 1, 8 do   -- not ipairs: missing professions are nil holes
            local idx = list[i]
            if idx then
                local name, _, rank, maxRank = GetProfessionInfo(idx)
                if name then info[name] = { rank = rank or 0, maxRank = maxRank or 100 } end
            end
        end
        return info
    end

    -- Recipe-known check. Three paths in order of reliability:
    --   1. Explicit spellID via IsPlayerSpell (works always once spell is in book)
    --   2. Cached learned-recipe name from C_TradeSkillUI snapshot (most reliable
    --      for profession recipes since they don't all behave like normal spells)
    --   3. Name lookup via C_Spell.GetSpellInfo (only works if spell is cached)
    local function IsRecipeKnown(recipeName, spellID, profSkill)
        if spellID and IsPlayerSpell(spellID) then return true end
        if recipeName and profSkill and VoidUIAuctionDB and VoidUIAuctionDB.profCache then
            local cache = VoidUIAuctionDB.profCache[profSkill]
            if cache and cache.recipes then
                for _, r in pairs(cache.recipes) do
                    if r.name == recipeName then return true end
                end
            end
        end
        if recipeName and C_Spell and C_Spell.GetSpellInfo then
            local info = C_Spell.GetSpellInfo(recipeName)
            if info and info.spellID and IsPlayerSpell(info.spellID) then
                return true
            end
        end
        return false
    end

    local activeProfs = GetActiveProfessionInfo()
    local function activeSet()
        local s = {}
        for k in pairs(activeProfs) do s[k] = true end
        return s
    end
    local activeProfSet = activeSet()

    local title = parent:CreateFontString(nil, "OVERLAY")
    VoidUI:SetFont(title, 13, "OUTLINE")
    title:SetPoint("TOPLEFT", 16, -14)
    title:SetText("|cff00c7ffProfession Leveling|r — |A:auctionhouse-icon-favorite:12:12|a = your active profession")

    local subtitle = parent:CreateFontString(nil, "OVERLAY")
    VoidUI:SetFont(subtitle, 9, "")
    subtitle:SetPoint("TOPLEFT", 16, -32)
    subtitle:SetTextColor(0.55, 0.55, 0.6)
    subtitle:SetText("VoidProf's cheapest path from your skill and what you have; what's left to buy, priced from your Auction House data.")

    local leftPane = CreateFrame("Frame", nil, parent, "BackdropTemplate")
    leftPane:SetPoint("TOPLEFT", 16, -56)
    leftPane:SetPoint("BOTTOMLEFT", 16, 16)
    leftPane:SetWidth(220)
    VoidUI:CreateBackdrop(leftPane, 0.04, 0.04, 0.05, 0.95)

    local leftScroll = CreateFrame("ScrollFrame", nil, leftPane, "UIPanelScrollFrameTemplate")
    leftScroll:SetPoint("TOPLEFT", 4, -4)
    leftScroll:SetPoint("BOTTOMRIGHT", -22, 4)
    local leftChild = CreateFrame("Frame", nil, leftScroll)
    leftChild:SetSize(190, 1)
    leftScroll:SetScrollChild(leftChild)

    local rightPane = CreateFrame("Frame", nil, parent, "BackdropTemplate")
    rightPane:SetPoint("TOPLEFT", leftPane, "TOPRIGHT", 8, 0)
    rightPane:SetPoint("BOTTOMRIGHT", -16, 16)
    VoidUI:CreateBackdrop(rightPane, 0.04, 0.04, 0.05, 0.95)

    local planTitle = rightPane:CreateFontString(nil, "OVERLAY")
    VoidUI:SetFont(planTitle, 12, "OUTLINE")
    planTitle:SetPoint("TOPLEFT", 12, -10)
    planTitle:SetText("|cffaaaaaaSelect a profession on the left|r")

    -- planNotes (summary + recipe path) scrolls in its own box, sized at render time: a long recipe path
    -- pushed the materials list down to ONE row (Engineering 93/150, seen in game 2026-11-29), so the list
    -- always keeps room for a few rows and the path scrolls instead.
    local notesScroll = CreateFrame("ScrollFrame", nil, rightPane, "UIPanelScrollFrameTemplate")
    notesScroll:SetPoint("TOPLEFT", 12, -30)
    notesScroll:SetPoint("RIGHT", rightPane, "RIGHT", -28, 0)
    notesScroll:SetHeight(20)  -- adjusted at render time
    parent._notesScroll = notesScroll
    local notesHolder = CreateFrame("Frame", nil, notesScroll)
    notesHolder:SetSize(400, 20)
    notesScroll:SetScrollChild(notesHolder)
    parent._notesHolder = notesHolder

    local planNotes = notesHolder:CreateFontString(nil, "OVERLAY")
    VoidUI:SetFont(planNotes, 10, "")
    planNotes:SetPoint("TOPLEFT")
    planNotes:SetWidth(400)
    planNotes:SetJustifyH("LEFT")
    planNotes:SetJustifyV("TOP")
    planNotes:SetWordWrap(true)
    planNotes:SetSpacing(2)
    planNotes:SetTextColor(0.75, 0.75, 0.78)

    -- Header for the materials list
    local matsHeader = rightPane:CreateFontString(nil, "OVERLAY")
    VoidUI:SetFont(matsHeader, 11, "OUTLINE")
    matsHeader:SetTextColor(1, 0.82, 0)
    parent._matsHeader = matsHeader

    local matScroll = CreateFrame("ScrollFrame", nil, rightPane, "UIPanelScrollFrameTemplate")
    matScroll:SetPoint("BOTTOMRIGHT", -28, 44)
    parent._matScroll = matScroll
    local matChild = CreateFrame("Frame", nil, matScroll)
    matChild:SetSize(400, 1)
    matScroll:SetScrollChild(matChild)
    parent._matRows = {}

    -- "more below": a box that holds more than it shows says so (the user, 2026-11-29: "neither boxes are scrollable
    -- ... i cant tell if there is more data below it"). Shown while there's something left to scroll to.
    local function MoreHint(scroll)
        local t = rightPane:CreateFontString(nil, "OVERLAY")
        VoidUI:SetFont(t, 10, "OUTLINE")
        t:SetTextColor(1, 0.82, 0)
        t:SetText("more below - scroll")
        t:SetPoint("BOTTOMRIGHT", scroll, "BOTTOMRIGHT", -4, 2)
        t:Hide()
        local function update()
            local range, at = scroll:GetVerticalScrollRange() or 0, scroll:GetVerticalScroll() or 0
            t:SetShown(range > 2 and at < range - 2)
        end
        scroll:HookScript("OnVerticalScroll", update)
        scroll:HookScript("OnScrollRangeChanged", update)
        scroll:HookScript("OnShow", update)
        return update
    end
    local notesMore, matsMore = MoreHint(notesScroll), MoreHint(matScroll)

    local addAllBtn = CreateButton(rightPane, 220, 26, "|cff00ff00+ Add All to Shopping List|r", nil)
    addAllBtn:SetPoint("BOTTOMLEFT", 12, 10)
    addAllBtn:Disable()
    addAllBtn:SetAlpha(0.5)

    local searchAllBtn = CreateButton(rightPane, 200, 26, "|cffffd200Search AH for First Item|r", nil)
    searchAllBtn:SetPoint("LEFT", addAllBtn, "RIGHT", 8, 0)
    searchAllBtn:Disable()
    searchAllBtn:SetAlpha(0.5)

    -- vendor goods go on VoidGPS's errands list (a box out in the world, a "Buy here" button at
    -- the vendor), so you needn't come back to the AH to remember them (the user, 2026-11-09)
    local errandsBtn = CreateButton(rightPane, 170, 26, "|cff66ccffVendor stops to errands|r", nil)
    errandsBtn:SetPoint("LEFT", searchAllBtn, "RIGHT", 8, 0)
    errandsBtn:Hide()

    local function RenderMatRows(plan)
        for _, row in ipairs(parent._matRows) do row:Hide() end
        if not plan then
            planTitle:SetText("|cffaaaaaaSelect a profession on the left|r")
            planNotes:SetText("")
            addAllBtn:Disable(); addAllBtn:SetAlpha(0.5)
            searchAllBtn:Disable(); searchAllBtn:SetAlpha(0.5)
            errandsBtn:Hide()
            return
        end

        local profInfo = activeProfs[plan.skill]
        local rank = profInfo and profInfo.rank or 0
        local maxRank = profInfo and profInfo.maxRank or 100

        -- Use cached skill rank if it's higher (more accurate post-trade-skill-open)
        local cache = VoidUIAuctionDB and VoidUIAuctionDB.profCache and VoidUIAuctionDB.profCache[plan.skill]
        if cache and cache.skillRank and cache.skillRank > rank then
            rank = cache.skillRank
            maxRank = cache.skillMaxRank or maxRank
        end

        -- The plan itself is worked out now by VoidProf, from your skill, the
        -- recipes you know, what your characters have and your prices.
        if planner then plan = planner:Build(plan, rank) or plan end
        if plan.skillLevel then rank, maxRank = plan.skillLevel, plan.maxSkillLevel or maxRank end
        -- this expansion's skill unknown: the plan starts at 1, so the base
        -- profession's rank (maybe an old expansion's 100) mustn't tick steps off
        if plan.skillUnknown then rank = 0 end

        local skillSuffix = profInfo and string.format("  |cffffffffYour skill: %d / %d|r", rank, maxRank) or "  |cff888888(not learned)|r"
        if profInfo and plan.skillUnknown then
            skillSuffix = "  |cffff8800Your skill: open your " .. plan.skill .. " window once|r"
        end
        local star = profInfo and "|A:auctionhouse-icon-favorite:12:12|a " or ""
        local cacheNote = ""
        if cache then
            local sec = math.max(60, time() - (cache.lastSync or 0))
            local ago = sec < 3600 and (math.floor(sec / 60) .. "m")
                or sec < 86400 and (math.floor(sec / 3600) .. "h")
                or (math.floor(sec / 86400) .. "d")
            cacheNote = string.format("  |cff00ff00[%d recipes synced %s ago]|r", cache.learnedCount or 0, ago)
        else
            cacheNote = "  |cffff8800[open profession window to sync]|r"
        end
        planTitle:SetText(star .. "|cff00c7ff" .. plan.name .. "|r" .. skillSuffix .. cacheNote)

        -- Build notes block: trainer + general notes + per-step recipe path
        -- with live status for each step (done / current / future) and learned-or-not.
        local notesTxt = ""
        if plan.trainer then
            notesTxt = "|cffffd200Trainer:|r " .. plan.trainer .. "\n"
        end
        -- Short here: this tab is the shopping view, VoidProf (/vp) has the
        -- milling, crafting and per-character details. The long notes left room
        -- for one material row in the first in-game test (2026-11-03).
        if plan.summary then
            notesTxt = notesTxt .. plan.summary .. "\n"
            if plan.deNote then notesTxt = notesTxt .. plan.deNote .. "\n" end
            local made, own = plan.made and #plan.made or 0, plan.fromOwn and #plan.fromOwn or 0
            if made > 0 or own > 0 then
                notesTxt = notesTxt .. ("|cffaaaaaaAlready off the list: %d of your own materials%s. What to mill, craft and take from which character: |cff00c7ff/vp|r|r\n"):format(
                    own, made > 0 and (", " .. made .. " things to make first") or "")
            end
            if plan.openWindow then notesTxt = notesTxt .. plan.openWindow .. "\n" end
        elseif plan.notes then
            notesTxt = notesTxt .. plan.notes .. "\n"
        end
        if plan.steps then
            notesTxt = notesTxt .. "\n|cffffd200Recipe Path:|r"
            local ruShown = false
            for _, step in ipairs(plan.steps) do
                -- VoidProf plans on past your cap (WoW Forever): raise it here first
                if plan.rankUp and step.afterRank and not ruShown then
                    ruShown = true
                    notesTxt = notesTxt .. ("\n|cffffd200At %d: %s|r%s"):format(plan.rankUp.at, plan.rankUp.text,
                        plan.rankUp.where and ("|cffaaaaaa  " .. plan.rankUp.where .. "|r") or "")
                end
                local stepSrc = step.source or plan.trainer or "trainer"
                local rangeStr = step.startSkill .. "-" .. step.endSkill

                -- Step status vs player skill
                local statusIcon, statusColor
                if rank >= step.endSkill then
                    statusIcon = "|A:common-icon-checkmark:12:12|a"
                    statusColor = "|cff666666"  -- dim past steps
                elseif rank >= step.startSkill then
                    -- Plain ASCII: the UI font has no ▶/○ glyphs (drew as boxes).
                    statusIcon = "|cffffd200>|r"
                    statusColor = "|cffffffff"  -- bright current step
                else
                    statusIcon = "|cff888888-|r"
                    statusColor = "|cffaaaaaa"  -- normal future step
                end

                -- Recipe known/unknown
                local known = IsRecipeKnown(step.recipe, step.spellID, plan.skill)
                local recipeStatus = known
                    and "|cff00ff00[learned]|r"
                    or  ("|cffff5050[NOT LEARNED — go to: " .. stepSrc .. "]|r")

                notesTxt = notesTxt .. string.format(
                    "\n  %s |cff00c7ff%s|r  %sCraft %dx %s|r%s %s",
                    statusIcon, rangeStr, statusColor, step.count, step.recipe,
                    step.with and ("|cffaaaaaa (in turns with " .. step.with .. ")|r") or "", recipeStatus)
            end
        end
        -- the text's width = the scroll box's (from the pane: the box may not be laid out yet)
        local textW = math.max(200, (rightPane:GetWidth() or 0) - 40)
        parent._notesHolder:SetWidth(textW)
        planNotes:SetWidth(textW)
        planNotes:SetText(notesTxt)

        parent._matsHeader:ClearAllPoints()
        parent._matsHeader:SetPoint("TOPLEFT", parent._notesScroll, "BOTTOMLEFT", 0, -8)
        -- wraps inside the pane (the one-line gate text ran off the box, seen in game 2026-11-28)
        parent._matsHeader:SetPoint("RIGHT", rightPane, "RIGHT", -28, 0)
        parent._matsHeader:SetJustifyH("LEFT")
        parent._matsHeader:SetWordWrap(true)
        -- VoidProf splits the list at your first gate (a recipe you can't learn yet / a rank-up): buy only
        -- what gets you there; the rest is priced again when you arrive (the user, 2026-11-28)
        parent._matsHeader:SetText(plan.gateAt
            and ("Buy now: to skill %d, then %s. Greyed = later. (Your own stock is taken off.)"):format(plan.gateAt, plan.gateWhy or "a new recipe")
            or "Materials to buy (what you own is already taken off):")

        -- the notes box: as tall as its text, but the materials list keeps room for up to 6 rows (24 each)
        -- under the header; past that the recipe path scrolls
        local notesH = math.max(30, planNotes:GetStringHeight() + 10)
        parent._notesHolder:SetHeight(notesH)
        local paneH = rightPane:GetHeight() or 0
        local matsRoom = math.min(math.max(#plan.mats, 1), 6) * 24 + 8
        local headerH = (parent._matsHeader:GetStringHeight() or 14) + 12
        local maxNotes = paneH - 30 - 44 - headerH - matsRoom
        if paneH > 0 and maxNotes >= 60 then notesH = math.min(notesH, maxNotes) end
        parent._notesScroll:SetHeight(notesH)
        parent._notesScroll:SetVerticalScroll(0)

        parent._matScroll:ClearAllPoints()
        parent._matScroll:SetPoint("TOPLEFT", parent._matsHeader, "BOTTOMLEFT", 0, -4)
        parent._matScroll:SetPoint("RIGHT", rightPane, "RIGHT", -28, 0)
        parent._matScroll:SetPoint("BOTTOM", rightPane, "BOTTOM", 0, 44)

        local rowH = 24
        for i, mat in ipairs(plan.mats) do
            local row = parent._matRows[i]
            if not row then
                row = CreateFrame("Frame", nil, matChild, "BackdropTemplate")
                row:SetHeight(rowH)
                local bg = row:CreateTexture(nil, "BACKGROUND")
                bg:SetAllPoints()
                row._bg = bg

                local qtyLbl = row:CreateFontString(nil, "OVERLAY")
                VoidUI:SetFont(qtyLbl, 11, "OUTLINE")
                qtyLbl:SetPoint("LEFT", 8, 0)
                qtyLbl:SetWidth(50)
                qtyLbl:SetJustifyH("RIGHT")
                qtyLbl:SetTextColor(1, 0.82, 0)
                row._qtyLbl = qtyLbl

                local nameLbl = row:CreateFontString(nil, "OVERLAY")
                VoidUI:SetFont(nameLbl, 10, "")
                nameLbl:SetPoint("LEFT", qtyLbl, "RIGHT", 8, 0)
                nameLbl:SetPoint("RIGHT", -160, 0)
                nameLbl:SetJustifyH("LEFT")
                nameLbl:SetWordWrap(false)
                nameLbl:SetTextColor(0.92, 0.92, 0.95)
                row._nameLbl = nameLbl

                local searchBtn = CreateButton(row, 70, 18, "|cff00ff00Buy|r", nil)
                searchBtn:SetPoint("RIGHT", -82, 0)
                row._searchBtn = searchBtn

                local addBtn = CreateButton(row, 70, 18, "+ List", nil)
                addBtn:SetPoint("RIGHT", -8, 0)
                row._addBtn = addBtn

                -- vendor goods: the name is a link that shows the way (VoidGPS)
                local nameBtn = CreateFrame("Button", nil, row)
                nameBtn:SetPoint("TOPLEFT", nameLbl, "TOPLEFT", 0, 2)
                nameBtn:SetPoint("BOTTOMRIGHT", nameLbl, "BOTTOMRIGHT", 0, -2)
                local nhl = nameBtn:CreateTexture(nil, "HIGHLIGHT")
                nhl:SetAllPoints()
                nhl:SetColorTexture(0, 0.78, 1, 0.12)
                nameBtn:SetScript("OnEnter", function(self)
                    if not self.vendor then return end
                    GameTooltip:SetOwner(self, "ANCHOR_TOP")
                    GameTooltip:AddLine(self.vendor.name, 1, 0.82, 0)
                    if self.vendor.zone then GameTooltip:AddLine(self.vendor.zone, 1, 1, 1) end
                    GameTooltip:AddLine("Sold by a vendor: cheaper than the Auction House. Click to show the way.", 0.6, 0.6, 0.6, true)
                    GameTooltip:Show()
                end)
                nameBtn:SetScript("OnLeave", function() GameTooltip:Hide() end)
                row._nameBtn = nameBtn

                parent._matRows[i] = row
            end

            row:ClearAllPoints()
            row:SetPoint("TOPLEFT", 0, -(i - 1) * (rowH + 2))
            row:SetPoint("RIGHT", matChild, "RIGHT", 0, 0)
            local c = (i % 2 == 0) and 0.07 or 0.04
            row._bg:SetColorTexture(c, c, c, 0.7)
            local nowN = mat[6] or mat[1]   -- [6]: how many to buy now (up to plan.gateAt)
            local later = nowN <= 0
            row._qtyLbl:SetText(later and ("|cff888888" .. mat[1] .. "x|r") or (nowN .. "x"))
            local vendor = mat[5]   -- VoidProf: a vendor sells it for gold, cheaper than the AH
            -- vendor rows have no "+ List": Go moves to the far right and the name gets the room
            -- (names were cut to "Xe...", 2026-11-09)
            row._searchBtn:ClearAllPoints()
            row._searchBtn:SetPoint("RIGHT", vendor and -8 or -82, 0)
            row._nameLbl:SetPoint("RIGHT", vendor and -86 or -160, 0)
            local priceText = mat[4] and vendor and mat[4]:gsub(" vendor each", " each") or mat[4]
            -- "+N later" right after the name, before the price, so a long row cuts the vendor zone, not it
            -- (it ran off the end as "+270..." in game, 2026-11-28)
            row._nameLbl:SetText((later and "|cff888888" or "") .. mat[2] .. (later and "|r" or "")
                .. ((not later and nowN < mat[1]) and (" |cff888888(+" .. (mat[1] - nowN) .. " later)|r") or "")
                .. (priceText and ("  |cff888888" .. priceText:gsub(" each", "") .. "|r") or "")
                .. (vendor and ("  |cff66ccff" .. vendor.name .. (vendor.walks and " (walks)" or "") .. "|r") or ""))

            local itemName = mat[2]
            local itemID   = mat[3]  -- optional — preferred for shopping list resolution
            local qtyNeeded = nowN
            local function showWay()
                local G = VoidGPS and VoidGPS.Goods
                if not (G and itemID and G:Go(itemID)) then
                    print("|cff00c7ffVoidAH|r: " .. itemName .. " is sold by " .. vendor.name
                        .. (vendor.zone and (" in " .. vendor.zone) or "") .. ".")
                end
            end
            row._nameBtn.vendor = vendor
            row._nameBtn:SetShown(vendor ~= nil)
            row._nameBtn:SetScript("OnClick", vendor and showWay or nil)
            row._addBtn:SetShown(vendor == nil and not later)   -- nothing to list on the AH for a vendor good
            row._searchBtn._text:SetText(later and "|cff888888Later|r" or vendor and "|cff66ccffGo|r" or "|cff00ff00Buy|r")
            row._searchBtn:SetScript("OnClick", function()
                if later then
                    print(("|cff00c7ffVoidAH|r: %s is for after skill %d (%s): buy it when you get there."):format(itemName, plan.gateAt or 0, plan.gateWhy or "a new recipe"))
                    return
                end
                if vendor then showWay() return end
                if not AH or not AH.ahOpen then
                    print("|cff00c7ffVoidAH|r: Open the Auction House first.")
                    return
                end
                -- Set buy target so Browse tab shows a quota banner
                currentBuyTarget = { itemName = itemName, itemID = itemID, qtyNeeded = qtyNeeded }
                if SetActiveTab then SetActiveTab(1) end
                if tabFrames and tabFrames[1] and tabFrames[1]._searchBox then
                    tabFrames[1]._searchBox:SetText(itemName)
                end
                if BrowseSearch then BrowseSearch(itemName) end
                if VoidAH_UpdateBuyTargetBanner then VoidAH_UpdateBuyTargetBanner() end
            end)

            row._addBtn:SetScript("OnClick", function()
                if ResolveAndAddItem then
                    -- Pass itemID as text if available (more reliable than name lookup
                    -- pre-cache); ResolveAndAddItem handles numeric strings as itemIDs.
                    local resolveKey = itemID and tostring(itemID) or itemName
                    ResolveAndAddItem(resolveKey, 0, tabFrames and tabFrames[5])
                    print("|cff00c7ffVoidAH|r: Added " .. itemName .. " to Shopping List.")
                end
            end)

            row:Show()
        end
        for i = #plan.mats + 1, #parent._matRows do
            parent._matRows[i]:Hide()
        end
        matChild:SetHeight(math.max(1, #plan.mats * (rowH + 2)))
        matChild:SetWidth(textW)
        parent._matScroll:SetVerticalScroll(0)
        notesMore(); matsMore()

        addAllBtn:Enable(); addAllBtn:SetAlpha(1)
        searchAllBtn:Enable(); searchAllBtn:SetAlpha(1)
        local errands = VoidGPS and VoidGPS.Errands
        local nVendor = 0
        for _, mat in ipairs(plan.mats) do if mat[5] then nVendor = nVendor + 1 end end
        errandsBtn:SetShown(errands ~= nil and nVendor > 0)
        errandsBtn:SetScript("OnClick", function()
            if not errands then return end
            local n = 0
            for _, mat in ipairs(plan.mats) do
                local nowN = mat[6] or mat[1]
                if mat[5] and mat[3] and nowN > 0 and errands:Add(mat[3], nowN, plan.skill) then n = n + 1 end
            end
            print(("|cff00c7ffVoidAH|r: %d vendor item(s) for %s are on your errands list (VoidGPS)."):format(n, plan.skill or "the plan"))
        end)
        addAllBtn:SetScript("OnClick", function()
            if not ResolveAndAddItem then return end
            local count = 0
            for _, mat in ipairs(plan.mats) do
                if not mat[5] and (mat[6] or mat[1]) > 0 then   -- vendor goods are bought at the vendor; later ones later
                    local resolveKey = mat[3] and tostring(mat[3]) or mat[2]
                    ResolveAndAddItem(resolveKey, 0, tabFrames and tabFrames[5])
                    count = count + 1
                end
            end
            print(string.format("|cff00c7ffVoidAH|r: Added %d items from %s to your Shopping List.", count, plan.name))
        end)
        searchAllBtn:SetScript("OnClick", function()
            if not AH or not AH.ahOpen then
                print("|cff00c7ffVoidAH|r: Open the Auction House first.")
                return
            end
            local first
            for _, mat in ipairs(plan.mats) do
                if not mat[5] and (mat[6] or mat[1]) > 0 then first = mat; break end   -- skip vendor goods and later ones
            end
            if not first then return end
            if SetActiveTab then SetActiveTab(1) end
            if tabFrames and tabFrames[1] and tabFrames[1]._searchBox then
                tabFrames[1]._searchBox:SetText(first[2])
            end
            if BrowseSearch then BrowseSearch(first[2]) end
        end)
    end

    local rowH = 26
    local profRows = {}
    for i, plan in ipairs(plans) do
        local row = CreateFrame("Button", nil, leftChild, "BackdropTemplate")
        row:SetHeight(rowH)
        row:SetPoint("TOPLEFT", 0, -(i - 1) * (rowH + 2))
        row:SetPoint("RIGHT", leftChild, "RIGHT", 0, 0)
        local bg = row:CreateTexture(nil, "BACKGROUND")
        bg:SetAllPoints()
        local isActive = activeProfs[plan.skill]
        bg:SetColorTexture(isActive and 0.10 or 0.05, isActive and 0.10 or 0.05, isActive and 0.13 or 0.05, 1)

        local lbl = row:CreateFontString(nil, "OVERLAY")
        VoidUI:SetFont(lbl, 11, isActive and "OUTLINE" or "")
        lbl:SetPoint("LEFT", 8, 0)
        lbl:SetPoint("RIGHT", -8, 0)
        lbl:SetJustifyH("LEFT")
        lbl:SetWordWrap(false)
        local star = isActive and "|A:auctionhouse-icon-favorite:12:12|a " or "      "
        lbl:SetText(star .. plan.name)
        lbl:SetTextColor(isActive and 1 or 0.7, isActive and 1 or 0.7, isActive and 1 or 0.75)

        local hl = row:CreateTexture(nil, "HIGHLIGHT")
        hl:SetAllPoints()
        hl:SetColorTexture(0, 0.78, 1, 0.15)

        row:SetScript("OnClick", function()
            for _, other in ipairs(profRows) do
                local oa = activeProfs[plans[other._idx].skill]
                other._bg:SetColorTexture(oa and 0.10 or 0.05, oa and 0.10 or 0.05, oa and 0.13 or 0.05, 1)
            end
            bg:SetColorTexture(0, 0.4, 0.6, 0.45)
            RenderMatRows(plan)
        end)

        row._bg = bg
        row._idx = i
        profRows[i] = row
    end
    leftChild:SetHeight(math.max(1, #plans * (rowH + 2)))
    if #plans == 0 then
        planTitle:SetText("|cff00c7ffLeveling plans come from VoidProf|r")
        planNotes:SetText("Install |cff00c7ffVoidProf|r (CurseForge) to get the cheapest leveling path for every crafting profession, "
            .. "worked out from what your characters already have. This tab then shows what's left to buy, with your prices.")
        notesHolder:SetHeight(math.max(30, planNotes:GetStringHeight() + 10))   -- the holder starts 20px tall
    end

    local autoSelect = 1
    for i, plan in ipairs(plans) do
        if activeProfs[plan.skill] then autoSelect = i; break end
    end
    if profRows[autoSelect] then profRows[autoSelect]:Click() end

    -- Hook for live re-render when CaptureTradeSkillSnapshot fires
    VoidUI._onProfCacheUpdate = function(profName)
        -- Refresh active profession data (in case skill rank changed)
        activeProfs = GetActiveProfessionInfo()
        for _, row in ipairs(profRows) do
            local p = plans[row._idx]
            -- only when the tab is on screen: with the AH closed this re-built the plan on every craft
            if p and p.skill == profName then
                if row:IsVisible() then row:Click() end
                return
            end
        end
    end
end

----------------------------------------------------------------------
-- Init on load
----------------------------------------------------------------------
C_Timer.After(0, function()
    HookBagClicks()
    StartStatusTicker()
end)
