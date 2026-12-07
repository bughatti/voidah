----------------------------------------------------------------------
-- VoidUI Auction Module — Engine
-- Price database, scan logic, throttle queue, public API
----------------------------------------------------------------------
local mod = VoidUI:NewModule("Auction")

-- Public API namespace
VoidUI.AH = {}
local AH = VoidUI.AH

-- VoidAH is built on the modern auction house (C_AuctionHouse). A client
-- with the classic auction house (no C_AuctionHouse) would error on its
-- events and lose Blizzard's window under ours — so there we stand down.
AH.supported = C_AuctionHouse ~= nil and C_AuctionHouse.SendBrowseQuery ~= nil

-- WoW Forever's client drops the old global item functions (retail still
-- aliases them) — use the C_Item versions where they exist.
local GetItemClassInfo = (C_Item and C_Item.GetItemClassInfo) or GetItemClassInfo

----------------------------------------------------------------------
-- 12.0.5 secret-value safety (delegates to VoidLib.Secrets)
--
-- AH price/quantity fields (minPrice, unitPrice, bidAmount, buyoutAmount,
-- quantity, totalQuantity) can come back as opaque "secret values" in
-- tainted contexts (combat, M+ run, encounter, arena). Any arithmetic,
-- comparison, or tostring() on a secret value throws a hard Lua error.
--
-- Helpers are sourced from VoidLib (## Dependencies: VoidLib). The
-- AH.<name> aliases are preserved for backwards compat with the 39
-- existing call sites in Auction.lua / AuctionUI.lua. New code should
-- call VoidLib.Secrets.<name> directly.
----------------------------------------------------------------------
local VLSecrets = VoidLib and VoidLib.Secrets
if not VLSecrets then
    error("VoidAH: VoidLib not loaded. Check '## Dependencies: VoidLib' in VoidAH.toc and that the VoidLib addon is installed.")
end

AH.AreSecretsDisabled = VLSecrets.AreSecretsDisabled
AH.SafeNum            = VLSecrets.SafeNum
AH.SafeMoney          = VLSecrets.SafeMoney
AH.SafeMul            = VLSecrets.SafeMul

----------------------------------------------------------------------
-- Constants
----------------------------------------------------------------------
local FULL_SCAN_COOLDOWN   = 900          -- 15 min
local BATCH_SIZE           = 500          -- items per tick in full scan
local BATCH_INTERVAL       = 0.01         -- seconds between batches
local SCAN_FRAME_MS        = 8            -- full scan: milliseconds of reading per frame (keeps the game smooth)
local HISTORY_DAYS         = 14
local DAY_SECONDS          = 86400
local CATEGORY_DELAY       = 3            -- seconds between category scans
local PAGE_DELAY           = 0.8          -- extra delay between page requests

----------------------------------------------------------------------
-- State
----------------------------------------------------------------------
AH.scanning       = false
AH.scanType       = nil        -- "full" | "browse"
AH.scanProgress   = 0          -- 0-1
AH.scanTotal      = 0
AH.scanProcessed  = 0
AH.ahOpen         = false
AH.sessionProfit  = 0
AH.sessionStartGold = 0
AH._processingBatch = false    -- guard against overlapping batch chains

-- Throttle queue
local throttleQueue = {}
local throttleReady = true
-- The game's "ready" signal can stop coming (WoW Forever laptop, 2026-11-23: IsThrottledMessageSystemReady stayed false
-- for minutes with nothing of ours in flight, every search and the full scan waited forever, through a /reload).
-- Waited this long for it: send anyway (Blizzard's own AH window never waits; the server queues or drops the message,
-- and a drop is retried, _OnThrottleDropped).
local STUCK_SECS = 5

-- TEMP diagnosis (2026-12-04, the user: "its the whole ah locking up waiting for a scan then i have to close and open
-- it back up" / "its the full ah scan"): a timeline of each AH visit (full scan asked, data in, processing time, every
-- search sent and answered) in VoidUIAuctionDB.aTrace, last 3 visits, 300 lines each. Remove once the cause is known.
local traceVisit
function AH.Trace(fmt, ...)
    if not traceVisit then return end
    local ok, msg = pcall(string.format, fmt, ...)
    local lines = traceVisit.lines
    if #lines < 300 then lines[#lines + 1] = ("+%.1f %s"):format(GetTime() - traceVisit.t0, ok and msg or fmt) end
end
local function traceStart()
    if type(VoidUIAuctionDB) ~= "table" then return end
    VoidUIAuctionDB.aTrace = VoidUIAuctionDB.aTrace or {}
    traceVisit = { at = date("%m-%d %H:%M:%S"), t0 = GetTime(), lines = {} }
    table.insert(VoidUIAuctionDB.aTrace, 1, traceVisit)
    for i = #VoidUIAuctionDB.aTrace, 4, -1 do VoidUIAuctionDB.aTrace[i] = nil end
end

----------------------------------------------------------------------
-- Safe callback helper (prints errors instead of swallowing them)
----------------------------------------------------------------------
local function SafeCall(func, ...)
    local ok, err = pcall(func, ...)
    if not ok then
        print("|cffff0000VoidAH callback error:|r " .. tostring(err))
    end
end

----------------------------------------------------------------------
-- Database helpers
----------------------------------------------------------------------
-- WoW Forever has THREE auction houses per realm, each its own market: your faction's, the other faction's, and the
-- neutral one (Booty Bay, Gadgetzan and Everlook share one, both factions trade there, and its cut is ~15%). The
-- user, 2026-11-20: "the bootybay ah is a shared one and prices are different so really we should have 3 pricings".
-- So prices are kept per house: the one you have open, else your faction's (tooltips, VoidProf plans, deals away
-- from an auction house). Retail keeps one pool per realm.
local IS_FOREVER = (select(4, GetBuildInfo()) or 0) < 100000
local NEUTRAL_ZONES = { [1434] = true, [1446] = true, [1452] = true }   -- Stranglethorn Vale, Tanaris, Winterspring
AH.openHouse = nil   -- "Neutral" / "Horde" / "Alliance" while an auction house is open (Forever)

-- the zone you're in (a city or sub-map walks up to its zone)
local function ZoneMap()
    local m = C_Map and C_Map.GetBestMapForUnit and C_Map.GetBestMapForUnit("player")
    for _ = 1, 6 do
        if not m or NEUTRAL_ZONES[m] then return m end
        local info = C_Map.GetMapInfo(m)
        if not info or (info.mapType or 9) <= 3 then return m end   -- 3 = Zone
        m = info.parentMapID
    end
    return m
end

-- the auction house in front of you: the neutral one in those three zones (none of them has a faction house)
function AH:HouseHere()
    local faction = UnitFactionGroup("player") or "Horde"
    if IS_FOREVER and NEUTRAL_ZONES[ZoneMap() or 0] then return "Neutral" end
    return faction
end

-- the house prices are read and written for: the open one, else your faction's
function AH:House()
    return self.openHouse or (UnitFactionGroup("player") or "Horde")
end
function AH:HouseName(house)
    house = house or self:House()
    return house == "Neutral" and "Booty Bay / Gadgetzan / Everlook" or (house .. " auction house")
end

-- The realm the prices are saved under. WoW Forever, 2026-11-21: GetRealmName() turned blank on the PC client
-- overnight (the laptop's already was), and every bag tooltip lost its AH line: 7,281 prices sat under the old
-- name. So the name the game gave before stays the key: remembered per realm (UnitFullName still names it).
-- The first blank day falls back to the one named realm the house table (_base) knows. A client never seen
-- with a name (the laptop) keeps "" as before.
local function plain(v)
    if (issecretvalue and issecretvalue(v)) or type(v) ~= "string" then return nil end
    return v
end
-- A client the game NEVER gave a realm name (2026-11-23, the user: "fix the blank house name on death bobb"; the
-- laptop too) kept everything under "" and " [Alliance]". It now takes the realm UnitFullName names ("Tinkerline"),
-- and moves what it saved under the blank key there ONCE (MoveBlank). Every table keyed by house or realm moves.
local function MoveBlank(db, to)
    local function rk(k)
        if k == "" then return to end
        if type(k) == "string" and k:sub(1, 2) == " [" then return to .. k end   -- " [Alliance]" -> "Tinkerline [Alliance]"
    end
    local function moveKeys(t, rename)
        if type(t) ~= "table" then return end
        local mv = {}
        for k in pairs(t) do
            local n = rename(k)
            if n then mv[k] = n end
        end
        for k, n in pairs(mv) do
            if t[n] == nil then t[n], t[k] = t[k], nil end   -- never over data already under the new key
        end
    end
    moveKeys(db, rk)   -- the price pools
    for _, name in ipairs({ "_lastScanBy", "_snap", "_sold", "_obs", "_watchLog", "_timeAgg", "_base" }) do
        moveKeys(db[name], rk)
    end
    moveKeys(db._watchNow, function(k)   -- "house|itemID"
        local h, id = tostring(k):match("^(.-)|(%d+)$")
        local n = h and rk(h)
        return n and (n .. "|" .. id)
    end)
    local m = db.money
    if type(m) == "table" then
        moveKeys(m.mine, rk)
        local short = to:gsub("%s+", "")
        moveKeys(m.chars, function(k)   -- "Name-" (blank realm) -> "Name-Tinkerline"
            return type(k) == "string" and k:sub(-1) == "-" and (k .. short) or nil
        end)
        moveKeys(m.senderHouse, function(k)   -- "|sender" -> "Tinkerline|sender"
            return type(k) == "string" and k:sub(1, 1) == "|" and (to .. k) or nil
        end)
        for k, v in pairs(type(m.senderHouse) == "table" and m.senderHouse or {}) do
            local n = rk(v)
            if n then m.senderHouse[k] = n end
        end
        for _, c in pairs(type(m.chars) == "table" and m.chars or {}) do
            for _, p in ipairs(type(c) == "table" and type(c.pending) == "table" and c.pending or {}) do
                local n = type(p) == "table" and rk(p.house)
                if n then p.house = n end
            end
        end
    end
end
AH._MoveBlank = MoveBlank   -- for the test

local function remember(db, full, name)
    db._realmName = db._realmName or {}
    db._realmName[full] = name
end

function AH.Realm()
    local r = plain(GetRealmName and GetRealmName()) or ""
    local db = VoidUIAuctionDB
    if type(db) ~= "table" then return r end
    local full = plain(UnitFullName and select(2, UnitFullName("player")))
    if full == "" then full = nil end
    -- the first name a realm got stays its key, also if the game names it again later (or differently): the data
    -- never strands a second time (11-23)
    local known = full and db._realmName and db._realmName[full]
    if known then return known end
    -- WoW Forever: the "realm" UnitFullName gives is a per-character surname (Vede-Tinkerline, Death-Bobb,
    -- Sideous-Slytalker), while every character on the server shares ONE auction house. So with no realm name from the
    -- game, an alt takes the one name this client already uses, instead of starting an empty pool (11-23, Death Bobb).
    if full and r == "" and type(db._realmName) == "table" then
        local one, cnt, seen = nil, 0, {}
        for _, v in pairs(db._realmName) do
            if type(v) == "string" and v ~= "" and not seen[v] then seen[v] = true; one = v; cnt = cnt + 1 end
        end
        if cnt == 1 then
            remember(db, full, one)
            return one
        end
        if cnt > 1 then   -- two names already: no pick, no move; its own pool under its own surname (Sol 11-23)
            remember(db, full, full)
            return full
        end
    end
    if r ~= "" then
        if full then remember(db, full, r) end
        return r
    end
    local only, n = nil, 0
    for k in pairs(type(db._base) == "table" and db._base or {}) do
        if type(k) == "string" and k ~= "" and k:sub(1, 2) ~= " [" then only, n = k, n + 1 end
    end
    if n == 1 then
        if full then remember(db, full, only) end
        return only
    end
    -- never named (Death Bobb, the laptop): the realm UnitFullName names, the blank-key data moved there once
    if full and n == 0 then
        remember(db, full, full)
        MoveBlank(db, full)
        return full
    end
    return r   -- two named realms and no memory, or no UnitFullName realm yet (early load): no guess
end

-- The one-pool data from before stays where it was: it belongs to the faction that has been using it (a Forever
-- PvP realm allows one faction per account), so the first faction house used here keeps the plain realm key.
local function HouseKey(house)
    local realm = AH.Realm()
    if not IS_FOREVER then return realm end
    house = house or AH:House()
    VoidUIAuctionDB._base = VoidUIAuctionDB._base or {}
    local base = VoidUIAuctionDB._base[realm]
    -- only YOUR faction claims the old pool: a lookup by name for the other faction must not take it (Sol)
    if not base and house ~= "Neutral" and house == UnitFactionGroup("player") then
        base = house
        VoidUIAuctionDB._base[realm] = base
    end
    if house == base then return realm end
    return realm .. " [" .. house .. "]"
end
AH.HouseKey = function(_, house)
    if not VoidUIAuctionDB then VoidUIAuctionDB = {} end
    return HouseKey(house)
end

local function GetRealmDB(house)
    if not VoidUIAuctionDB then VoidUIAuctionDB = {} end
    local key = HouseKey(house)
    if not VoidUIAuctionDB[key] then VoidUIAuctionDB[key] = {} end
    return VoidUIAuctionDB[key]
end

local function DayIndex()
    return tostring(math.floor(time() / DAY_SECONDS))
end

local function PruneHistory(entry)
    if not entry.h then return end
    local cutoff = math.floor(time() / DAY_SECONDS) - HISTORY_DAYS
    for k in pairs(entry.h) do
        if tonumber(k) and tonumber(k) < cutoff then
            entry.h[k] = nil
        end
    end
end

----------------------------------------------------------------------
-- Price DB API
----------------------------------------------------------------------
-- house (optional): another house's price ("Neutral" / "Horde" / "Alliance"); default = the current house
function AH:GetPrice(itemID, house)
    local db = GetRealmDB(house)
    local entry = db[tostring(itemID)]
    if entry then return entry.m end
    return nil
end

-- qty / auctions / name (optional): how many were listed, in how many auctions, and the item's
-- name, for the "Auction House anywhere" window; a call without them keeps the last values.
-- rawLow (optional): the cheapest listing when the price left dumps out; the daily history keeps the plain
-- cheapest (GetMarketMean judges dumps by it, so it must not learn from its own calls).
function AH:SetPrice(itemID, minBuyout, qty, auctions, name, rawLow)
    if not itemID or not minBuyout or minBuyout <= 0 then return end
    local db = GetRealmDB()
    local key = tostring(itemID)
    if not db[key] then
        db[key] = { m = 0, t = 0, h = {} }
    end
    local entry = db[key]
    entry.m = minBuyout
    entry.t = time()
    -- a quantity without an auction count (a browse search) clears the old count: "2 in 50"
    -- would mix two different scans (Sol review)
    -- qt: the scan the count is from; a price-only update drops it (two updates can share a second, Sol)
    if qty then entry.q, entry.n, entry.qt = qty, auctions, entry.t else entry.qt = nil end
    if type(name) == "string" and name ~= "" then entry.nm = name end

    -- Update history
    if not entry.h then entry.h = {} end
    local day = DayIndex()
    local hist = entry.h[day]
    if not rawLow and AH._pendingLow and AH._pendingLow[itemID] then   -- AH:NoteLow before the entry existed
        rawLow = AH._pendingLow[itemID]
        AH._pendingLow[itemID] = nil
    end
    local low = (rawLow and rawLow > 0 and rawLow < minBuyout) and rawLow or minBuyout
    if hist then
        hist[1] = math.min(hist[1], low)
        hist[2] = math.max(hist[2], minBuyout)
    else
        entry.h[day] = { low, minBuyout }
    end
    PruneHistory(entry)
end

-- Every item this realm's scans have seen: { ["itemID"] = { m, t, h, q, n, nm }, ... } (read-only use)
function AH:AllPrices()
    return GetRealmDB()
end

-- how many were listed at the scan that set the price (nil after a browse search, which has no count)
function AH:GetListed(itemID)
    local entry = GetRealmDB()[tostring(itemID)]
    -- only when the count is from the same scan as the price (a later price-only update keeps an old count)
    if entry and entry.q and entry.qt and entry.qt == entry.t then return entry.q end
    return nil
end

-- The plain cheapest listing seen for an item (a search that left dumps out of its price): today's history low
-- keeps it (see SetPrice's rawLow). An item not in the database yet is left to SetPrice.
function AH:NoteLow(itemID, low)
    if not (itemID and type(low) == "number" and low > 0) then return end
    local entry = GetRealmDB()[tostring(itemID)]
    if not entry then   -- not in the database yet: SetPrice puts it in today's history (Sol 11-21)
        AH._pendingLow = AH._pendingLow or {}
        AH._pendingLow[itemID] = low
        return
    end
    entry.h = entry.h or {}
    local day = DayIndex()
    local hist = entry.h[day]
    if hist then hist[1] = math.min(hist[1], low) else entry.h[day] = { low, low } end
end

function AH:GetPriceAge(itemID)
    local db = GetRealmDB()
    local entry = db[tostring(itemID)]
    if entry and entry.t and entry.t > 0 then
        return time() - entry.t
    end
    return nil
end

-- The price of an item from what's listed right now: list = { { per-unit buyout, how many }, ... }.
-- Not the first row (Forever doesn't sort them: Scroll: UPDOG read 30g from a troll listing on top), and not a
-- few listings dumped far UNDER the rest (the user, 2026-11-21: "if we have say 17 listings that range from 11g
-- to 15g and 3 listings at 30s to 1 gold someone could lose a lot of money on an item").
-- Only the cheap end decides. The real market sits at the bottom: overpriced listings pile up because nobody buys
-- them (a first try took the middle of everything listed and raised 1,130 of 6,784 prices 2x or more, e.g. Red
-- Fireworks Rocket 29c -> 14s with 332 listed). So: walking up from the cheapest, a jump to DUMP_JUMP x the price
-- below it, with at most DUMP_MAX_UNITS units and DUMP_SHARE of everything listed under the jump, marks what's under it as
-- dumps; the price is
-- the listing at the jump. No such jump: the cheapest listing, as always. Under MARKET_MIN_UNITS: the cheapest.
-- usual (optional): the item's usual daily low (GetMarketMean, 3+ days). Cheap listings that have sat there for days
-- are the market, not a dump (nobody buys them: Red Fireworks Rocket at 29c for 6 days), so with a history they
-- count as dumps only when they're also under half of it.
-- Returns price, info { lowN = units left out as dumps, low = the cheapest dump, min = the cheapest listing }, rows.
-- A dump is a HANDFUL (the user's example: 3 listings). Measured on the laptop's scan 11-21: with only "a quarter of
-- what's listed" the rule cut real supply (173 units at 25c, 26 at 1s, 13 at 27s-28s) because the long tail of hopeful
-- prices makes the total huge; at most 5 units kept 108 of its 147 calls, all small groups (3 at 2g vs 13 at 10g 60s).
local DUMP_SHARE, DUMP_JUMP, DUMP_MAX_UNITS, MARKET_MIN_UNITS = 0.2, 2, 5, 3
AH.MARKET_RULE = { share = DUMP_SHARE, jump = DUMP_JUMP, maxUnits = DUMP_MAX_UNITS, min = MARKET_MIN_UNITS }   -- for the scan log
function AH.MarketPrice(list, usual)
    local rows, total = {}, 0
    for _, l in ipairs(list or {}) do
        local u, q = l[1], math.max(1, tonumber(l[2]) or 1)
        if type(u) == "number" and u > 0 then
            rows[#rows + 1] = { u, q }
            total = total + q
        end
    end
    if #rows == 0 then return nil end
    table.sort(rows, function(a, b) return a[1] < b[1] end)
    local info = { lowN = 0, min = rows[1][1] }
    if total < MARKET_MIN_UNITS then return rows[1][1], info, rows end
    local under, cut = 0, nil
    for k = 2, #rows do
        under = under + rows[k - 1][2]
        if under > total * DUMP_SHARE or under > DUMP_MAX_UNITS then break end
        if rows[k][1] >= rows[k - 1][1] * DUMP_JUMP and not (usual and usual > 0 and rows[k - 1][1] >= usual * 0.5) then
            cut = k   -- the highest jump that qualifies (Sol 11-21: a later one that fails mustn't erase it)
        end
    end
    if not cut then return rows[1][1], info, rows end
    for i = 1, cut - 1 do info.lowN = info.lowN + rows[i][2] end
    info.low = rows[1][1]
    return rows[cut][1], info, rows
end

function AH:GetMarketMean(itemID, days)
    days = days or 7
    local db = GetRealmDB()
    local entry = db[tostring(itemID)]
    if not entry or not entry.h then return nil end

    -- MEDIAN of the daily lows, not the average: one day with a troll/sole
    -- listing (seen live: Skinning Knife 765g one day, 1g the next) dragged the
    -- average up 100x and turned 1,245 items into fake "0%" deals. With only two
    -- days there's no middle, so take the lower one (never invents a deal).
    -- Second return = how many days of data back it; callers that flag deals
    -- should want >= 3.
    local today = math.floor(time() / DAY_SECONDS)
    local lows = {}
    for i = 0, days - 1 do
        local hist = entry.h[tostring(today - i)]
        if hist then lows[#lows + 1] = hist[1] end  -- use low price
    end
    local n = #lows
    if n == 0 then return entry.m, 0 end  -- fallback to last known
    table.sort(lows)
    if n == 2 then return lows[1], 2 end
    if n % 2 == 1 then return lows[(n + 1) / 2], n end
    return math.floor((lows[n / 2] + lows[n / 2 + 1]) / 2), n
end

-- Days of history required before an item can be called a deal.
AH.MIN_DEAL_DAYS = 3

function AH:GetHistory(itemID)
    local db = GetRealmDB()
    local entry = db[tostring(itemID)]
    if entry and entry.h then return entry.h end
    return nil
end

function AH:GetDBStats()
    local db = GetRealmDB()
    local count = 0
    for _ in pairs(db) do count = count + 1 end
    return count
end

-- when THIS house's prices were last fully scanned (Forever: per house; before houses there was one time, which
-- belongs to the plain realm key)
function AH:GetLastFullScan()
    if not VoidUIAuctionDB then return 0 end
    local key = HouseKey()
    local by = VoidUIAuctionDB._lastScanBy
    -- once per-house times exist, a house without one was never fully scanned (Sol: falling back to the one
    -- global time let another realm's or house's scan make it look fresh)
    if by then return by[key] or 0 end
    if key == AH.Realm() then return VoidUIAuctionDB._lastFullScan or 0 end
    return 0
end
-- the server's limit on full scans is one timer for the whole client, whatever house
local function LastFullScanAny()
    return VoidUIAuctionDB and VoidUIAuctionDB._lastFullScan or 0
end

function AH:GetLastBrowseScan()
    if not VoidUIAuctionDB then return 0 end
    return VoidUIAuctionDB._lastBrowseScan or 0
end

-- Blizzard serves ReplicateItems (the full AH list) once per 15 min. A request
-- made inside that window is silently ignored, so the cooldown has to run from
-- the last REQUEST -- including scans that were aborted (AH closed / reload) --
-- not just the last finished scan. Otherwise a re-open asks again, nothing ever
-- arrives, and the scan hangs at 0% (0/0) forever.
local function LastReplicateRequest()
    return (VoidUIAuctionDB and VoidUIAuctionDB._lastReplicateCall) or 0
end

function AH:CanFullScan()
    local since = time() - math.max(LastFullScanAny(), LastReplicateRequest())
    return since >= FULL_SCAN_COOLDOWN
end

function AH:FullScanCooldownLeft()
    local elapsed = time() - math.max(LastFullScanAny(), LastReplicateRequest())
    return math.max(0, FULL_SCAN_COOLDOWN - elapsed)
end

----------------------------------------------------------------------
-- Throttle Queue
----------------------------------------------------------------------
function AH:_Enqueue(func)
    throttleQueue[#throttleQueue + 1] = func
    self:_TryDequeue()
end

function AH:_TryDequeue()
    -- Loop, not recursive — many queued items recursing depth-first can blow
    -- the C-stack. Each successful dequeue sets throttleReady=false and
    -- breaks out; the throttle event flips it back to true.
    while throttleReady and #throttleQueue > 0 do
        -- Our flag is only a guess: our own Post/Bid calls and Blizzard's hidden
        -- AH frame share the server throttle. Ask the real one first; if it's
        -- busy, AUCTION_HOUSE_THROTTLED_SYSTEM_READY will call us back.
        if C_AuctionHouse.IsThrottledMessageSystemReady
           and not C_AuctionHouse.IsThrottledMessageSystemReady() then
            local now = GetTime()
            self._notReadySince = self._notReadySince or now
            if now - self._notReadySince < STUCK_SECS then
                if not self._notReadyTimer and C_Timer then   -- look again once the wait is over
                    self._notReadyTimer = true
                    C_Timer.After(STUCK_SECS + 0.1, function()
                        self._notReadyTimer = nil
                        if self.ahOpen then self:_TryDequeue() end
                    end)
                end
                break
            end
            -- waited STUCK_SECS: the signal isn't coming, send anyway (see STUCK_SECS)
        end
        self._notReadySince = nil
        throttleReady = false
        local func = table.remove(throttleQueue, 1)
        self._inFlight = func
        AH.Trace("sent a queued search (%d more waiting, full scan %s)", #throttleQueue, self.scanning and tostring(self.scanType) or "off")
        self._sendNo = (self._sendNo or 0) + 1
        self:_WatchInFlight(func, self._sendNo)
        -- (A drop event names no message, so a late drop of a request the watchdog gave up on retries the NEXT one.
        -- Every queued job is a search (posts and purchases are sent directly on a click), so at worst a search
        -- is sent twice. Sol 11-23 / 12-04.)
        local ok, err = pcall(func)
        if not ok then
            print("|cffff0000VoidAH|r: Throttle error: " .. tostring(err))
            throttleReady = true
            -- continue loop to try the next item
        elseif not throttleReady then
            break  -- wait for throttle event before next dequeue
        end
        -- (A func that uses no throttle slot -- ReplicateItems -- sets throttleReady
        -- back itself; no event will follow, so keep draining.)
    end
end

function AH:_OnThrottleReady()
    AH.Trace("game: ready for the next search (%d waiting)", #throttleQueue)
    throttleReady = true
    self:_TryDequeue()
end

-- The answer to a sent request can fail to come too (the user, 2026-12-04: "its the whole ah locking up waiting for a
-- scan then i have to close and open it back up"): no AUCTION_HOUSE_THROTTLED_SYSTEM_READY after a search, so every
-- later search waited until the AH was closed. Everything in this queue is a search or a list request (browse, item
-- search, owned auctions; posts and purchases are sent directly on a click, never queued), so moving on can at worst
-- repeat a search, never a purchase. After STUCK_SECS: move on when the game says it's ready; after 3x, move on anyway
-- (like the not-ready wait above). The abandoned request is forgotten (_inFlight = nil), so a late drop of it retries
-- nothing. Each time it steps in is kept in VoidUIAuctionDB.queueStalls (last 10) to see how often it happens.
function AH:_WatchInFlight(func, sendNo)
    if not C_Timer then return end
    local sentAt = GetTime()
    local session = self.openedAt
    local function check()
        -- answered (ready came, or the next request is already out), or the AH was closed / reopened. sendNo: a
        -- dropped search is sent again as the SAME function, and this send's timer must not judge that retry (Sol 12-04).
        if throttleReady or self._inFlight ~= func or self._sendNo ~= sendNo or not self.ahOpen or self.openedAt ~= session then return end
        local waited = GetTime() - sentAt
        local ready = not C_AuctionHouse.IsThrottledMessageSystemReady or C_AuctionHouse.IsThrottledMessageSystemReady()
        if ready or waited >= STUCK_SECS * 3 then
            local db = VoidUIAuctionDB
            if type(db) == "table" then
                db.queueStalls = db.queueStalls or {}
                table.insert(db.queueStalls, 1, { t = date("%m-%d %H:%M:%S"), waited = math.floor(waited * 10) / 10,
                    ready = ready and true or false, queued = #throttleQueue })
                for i = #db.queueStalls, 11, -1 do db.queueStalls[i] = nil end
            end
            AH.Trace("no answer after %.1fs (game ready: %s): moving on", waited, tostring(ready))
            self._inFlight = nil
            throttleReady = true
            self:_TryDequeue()
            return
        end
        C_Timer.After(STUCK_SECS, check)
    end
    C_Timer.After(STUCK_SECS, check)
end

-- Throttle-drop event handlers. Without these, queries silently disappear
-- when the AH throttle buffer fills (e.g., full scan + shopping scan overlap).
function AH:_OnThrottleDropped()
    AH.Trace("game: dropped the last search")
    -- The previously-dispatched query was dropped server-side. Put it back at
    -- the front (up to 3 tries) -- moving on lost it for good, leaving buy
    -- listings stuck on "Loading..." and sell prices that never arrived.
    local func = self._inFlight
    self._inFlight = nil
    if func then
        self._dropRetries = self._dropRetries or setmetatable({}, { __mode = "k" })
        local n = (self._dropRetries[func] or 0) + 1
        self._dropRetries[func] = n
        if n <= 3 then table.insert(throttleQueue, 1, func) end
    end
    throttleReady = true
    self:_TryDequeue()
end

function AH:_OnThrottleQueued()
    -- Query was queued by the server (will succeed eventually). No action.
end

function AH:GetThrottleQueueSize()
    return #throttleQueue
end

function AH:ClearThrottleQueue()
    wipe(throttleQueue)
    throttleReady = true
end

----------------------------------------------------------------------
-- Full Scan (ReplicateItems)
----------------------------------------------------------------------
function AH:StartFullScan()
    if not self.ahOpen then
        print("|cff00ffffVoidAH|r: Auction house not open.")
        return false
    end
    if not self:CanFullScan() then
        local left = self:FullScanCooldownLeft()
        print("|cff00ffffVoidAH|r: Full scan on cooldown (" .. VoidUI:FormatTime(left) .. " left).")
        return false
    end
    if self.scanning then
        print("|cff00ffffVoidAH|r: Scan already in progress.")
        return false
    end

    self.scanning = true
    self.scanType = "full"
    self.scanProgress = 0
    self.scanTotal = 0
    self.scanProcessed = 0
    self._scanMin = {}   -- this scan's listings per item: { {per-unit buyout, count}, ... } (priced at finish)
    self._scanDataAt = nil   -- set when this scan's data arrives (Sales.lua times the sales by it)
    -- and its listing counts / names: fresh every scan, so a cancelled one can't add to the
    -- next one's totals (Sol review)
    self._scanQty, self._scanN, self._scanName = {}, {}, {}
    self._scanGen = (self._scanGen or 0) + 1   -- delayed callbacks of an older scan check this

    -- Sent at once, not through the throttle queue: ReplicateItems uses no throttle slot, and in the queue it waited
    -- behind searches the game never let through (WoW Forever laptop, 2026-11-23: "scanning" with nothing asked for).
    do
        VoidUIAuctionDB._lastReplicateCall = time()
        AH.Trace("full scan asked for")
        local ok, err = pcall(C_AuctionHouse.ReplicateItems)
        if not ok then print("|cffff0000VoidAH|r: Full scan request failed: " .. tostring(err)) end
        -- Watchdog: if Blizzard never answers (request inside its 15-min window,
        -- or the AH hiccuped), give up cleanly instead of hanging at 0% forever
        -- with AH.scanning blocking everything that waits on it.
        C_Timer.After(60, function()
            if self.scanning and self.scanType == "full" and (self.scanTotal or 0) == 0
               and not self._processingBatch then
                self.scanning = false
                self.scanType = nil
                self._scanMin, self._scanQty, self._scanN, self._scanName = nil, nil, nil, nil
                print("|cff00ffffVoidAH|r: Full scan got no data from Blizzard (it allows one every 15 min). Try again later.")
                if AH.OnScanComplete then SafeCall(AH.OnScanComplete, AH, "full") end
            end
        end)
    end

    if AH.OnScanStart then SafeCall(AH.OnScanStart, AH, "full") end
    return true
end

function AH:_ProcessReplicateBatch(startIndex, totalCount)
    -- Abort if scan was cancelled
    if not self.scanning then
        self._processingBatch = false
        return
    end

    -- Read by time, not a fixed count: up to SCAN_FRAME_MS a frame (2026-12-04, the user: "the whole ah locking up
    -- waiting for a scan"; a Forever full scan is ~208,000 listings). The old loop built a closure and a table per
    -- listing and redrew the Scan tab after every 500.
    local getInfo, getBand = C_AuctionHouse.GetReplicateItemInfo, C_AuctionHouse.GetReplicateItemTimeLeft
    local qtyT, nT, nameT = self._scanQty or {}, self._scanN or {}, self._scanName or {}
    self._scanQty, self._scanN, self._scanName = qtyT, nT, nameT
    local minT = self._scanMin or {}
    self._scanMin = minT
    local unitPrice = VoidAH_Money and VoidAH_Money.ReplicateUnitPrice
    local safeNum = VoidLib.Secrets.SafeNum
    local clock = debugprofilestop
    local started = clock and clock()
    local endIndex = startIndex - 1
    local i = startIndex
    while i <= totalCount - 1 do
        -- GetReplicateItemInfo (0-indexed): name, texture, count, quality, usable, level, levelType, minBid,
        -- minIncrement, buyout, bidAmount, highBidder, bidderFullName, owner, ownerFullName, saleStatus, itemID, ...
        local ok, name, _, count, _, _, _, _, _, _, buyout, _, _, _, _, _, _, itemID = pcall(getInfo, i)
        -- every listing, also bid-only ones: how many are up and in how many auctions, and
        -- the name, for VoidAH's "Auction House anywhere" window (2026-11-09)
        if ok and itemID then
            count = count or 1
            qtyT[itemID] = (qtyT[itemID] or 0) + count
            nT[itemID] = (nT[itemID] or 0) + 1
            if type(name) == "string" and name ~= "" then nameT[itemID] = name end
            if buyout and buyout > 0 then
                -- Every listing seen THIS scan (never the stored price: a price could only ever go DOWN).
                -- Priced at the finish by AH.MarketPrice: not simply the lowest one (2026-11-21).
                local perUnit = unitPrice and unitPrice(buyout, count) or math.floor(buyout / math.max(1, count))
                -- time-left band (0-3): tells a sale from an expiry between two scans (Sales.lua)
                local band
                if getBand then
                    local okB, b = pcall(getBand, i)
                    if okB then band = b end
                end
                local list = minT[itemID]
                if not list then list = {}; minT[itemID] = list end
                list[#list + 1] = { perUnit, count, safeNum(band), buyout }
            end
        end
        endIndex = i
        i = i + 1
        if (i - startIndex) % 100 == 0 and (not started or clock() - started >= SCAN_FRAME_MS) then break end
        if not started and i - startIndex >= BATCH_SIZE then break end
    end

    self.scanProcessed = endIndex + 1
    self.scanProgress = self.scanProcessed / totalCount

    -- The Scan tab / status bar at most 4 times a second (and at the end). SafeCall so a UI error can't break the chain.
    local now = GetTime()
    if AH.OnScanProgress and (endIndex >= totalCount - 1 or now - (self._progressAt or 0) >= 0.25) then
        self._progressAt = now
        SafeCall(AH.OnScanProgress, AH, self.scanProgress)
    end

    if endIndex < totalCount - 1 then
        local gen = self._scanGen
        C_Timer.After(BATCH_INTERVAL, function()
            if self._scanGen ~= gen then return end   -- that scan was aborted/replaced
            self:_ProcessReplicateBatch(endIndex + 1, totalCount)
        end)
    else
        self:_FinishFullScan()
    end
end

-- Pricing the scan, also by time (2026-12-04: ~7,500 items in one go froze the game for 1.2 s at the end of every
-- scan, measured). SCAN_FRAME_MS a frame; the scan stays "running" (AH.scanning, _processingBatch) until it's done,
-- so nothing starts a second one. Closing the AH mid-way finishes the rest at once (AbortScan): the prices belong
-- to the house that's still open then.
function AH:_FinishFullScan()
    AH.Trace("full scan: all %d listings read, pricing them", self.scanTotal or 0)
    local ids = {}
    for itemID in pairs(self._scanMin or {}) do ids[#ids + 1] = itemID end
    self._pricing = { ids = ids, i = 1, log = {}, logged = 0, usuals = {}, frames = 0, ms = 0,
        qty = self._scanQty or {}, n = self._scanN or {}, names = self._scanName or {} }
    self:_PriceStep()
end

-- One item: today's market price (up OR down), dumps left out (AH.MarketPrice).
local function priceOne(self, p, itemID, list)
    local usual, nDays = self:GetMarketMean(itemID, 7)
    -- each item's usual price BEFORE this scan changed today's low (Times.lua: cheapest by time)
    if usual and (nDays or 0) >= 3 then p.usuals[itemID] = usual end
    local price, info, rows = AH.MarketPrice(list, (nDays or 0) >= 3 and usual or nil)
    if not price then return end
    self:SetPrice(itemID, price, p.qty[itemID], p.n[itemID], p.names[itemID], info and info.min)
    -- the last scan's dump calls, to check the rule against real listings (2026-11-21): itemID -> "price|levels"
    -- with the cheapest 12 price levels as "unit:qty"; replaced every full scan, at most 400 items
    if info and info.lowN > 0 and p.logged < 400 and rows then
        local levels, last = {}, nil
        for _, r in ipairs(rows) do
            if r[1] == last then
                levels[#levels] = r[1] .. ":" .. (tonumber(levels[#levels]:match(":(%d+)$")) + r[2])
            elseif #levels < 12 then
                levels[#levels + 1] = r[1] .. ":" .. r[2]
                last = r[1]
            else
                break
            end
        end
        p.log[itemID] = price .. "|" .. table.concat(levels, ",")
        p.logged = p.logged + 1
    end
end

-- allAtOnce: closing the AH (AbortScan) or no frame clock (tests).
function AH:_PriceStep(allAtOnce)
    local p = self._pricing
    if not p then return end
    local clock = debugprofilestop
    local started = clock and clock()
    local scanMin = self._scanMin or {}
    local ids = p.ids
    while p.i <= #ids do
        local id = ids[p.i]
        p.i = p.i + 1
        if scanMin[id] then priceOne(self, p, id, scanMin[id]) end
        if not allAtOnce and started and p.i % 25 == 0 and clock() - started >= SCAN_FRAME_MS then break end
    end
    p.frames = p.frames + 1
    if started then p.ms = p.ms + (clock() - started) end
    if p.i <= #ids then
        C_Timer.After(0, function()
            if self._pricing == p then self:_PriceStep() end
        end)
        return
    end
    self._pricing = nil
    AH.Trace("full scan: priced %d items in %d frames (%d ms of work)", #ids, p.frames, math.floor(p.ms))
    self:_FinishFullScanWork(p, allAtOnce)
end

-- The steps after pricing run as coroutines that pause when the frame's time is used up (AH.MaybeYield, called in
-- their loops). Measured 2026-12-04 on WoW Forever: time-of-day prices 197 ms + sales 536 ms in ONE frame, a 0.7 s
-- freeze as every scan ended. No pcall inside a step (Lua 5.1 can't yield across one): coroutine.resume catches an
-- error and the next step runs. Outside a step, or finishing at once (closing the AH), MaybeYield does nothing.
local yieldOn, yieldStart, yieldCalls = false, 0, 0
function AH.MaybeYield()
    if not yieldOn then return end
    yieldCalls = yieldCalls + 1
    if yieldCalls % 20 ~= 0 then return end
    if debugprofilestop() - yieldStart >= SCAN_FRAME_MS and coroutine.running() then coroutine.yield() end
end

-- After pricing: logs, then watched items, time of day and sales (in slices), then scan time and the UI.
function AH:_FinishFullScanWork(p, allAtOnce)
    p = p or { log = {}, usuals = {} }
    local usuals = p.usuals
    if type(VoidUIAuctionDB) == "table" and self._scanMin then
        VoidUIAuctionDB._marketLog = { t = time(), rule = AH.MARKET_RULE, items = p.log }
    end
    local scanMin, dataAt, house = self._scanMin, self._scanDataAt or time(), HouseKey()
    self._salesFound = nil
    self._finishing = { i = 1, frames = 0, steps = {
        -- watched items (the shopping list, Watch.lua): log each one's cheapest price and count, none-up included,
        -- and alert at or under your max
        { "watched items", function() if scanMin and AH.Watch then AH.Watch.FullScan(scanMin) end end },
        -- every item: this scan's cheapest vs its usual price, by server time of day (Times.lua)
        { "time-of-day prices", function()
            if scanMin and AH.Times then AH.Times.FullScan(scanMin, function(id) return usuals[id] end, dataAt) end
        end },
        -- what sold since this house's last scan (Sales.lua: listings gone while they still had time left); timed
        -- when the data ARRIVED (the bands were read then), not when processing finished (Sol)
        { "sales", function()
            if scanMin and AH.SalesFromScan then self._salesFound = AH.SalesFromScan(house, scanMin, dataAt) end
        end },
    } }
    self:_FinishStep(allAtOnce)
end

function AH:_FinishStep(allAtOnce)
    local f = self._finishing
    if not f then return end
    local clock = debugprofilestop
    yieldOn = (not allAtOnce) and clock ~= nil
    yieldStart, yieldCalls = clock and clock() or 0, 0
    f.frames = f.frames + 1
    while f.i <= #f.steps do
        local step = f.steps[f.i]
        if not f.co then f.co, f.ms = coroutine.create(step[2]), 0 end
        local t0 = clock and clock()
        local ok, err = coroutine.resume(f.co)
        if t0 then f.ms = f.ms + (clock() - t0) end
        if not ok then
            AH.Trace("full scan: %s failed: %s", step[1], tostring(err))
        end
        if ok and coroutine.status(f.co) ~= "dead" then
            -- paused: the frame's time is used up, carry on next frame
            yieldOn = false
            C_Timer.After(0, function() if self._finishing == f then self:_FinishStep() end end)
            return
        end
        AH.Trace("full scan: %s took %d ms of work", step[1], math.floor(f.ms or 0))
        f.co, f.i = nil, f.i + 1
    end
    yieldOn = false
    self._finishing = nil
    AH.Trace("full scan: after-pricing steps done in %d frames", f.frames)
    self:_FinishFullScanEnd()
end

function AH:_FinishFullScanEnd()
    self._scanMin, self._scanQty, self._scanN, self._scanName = nil, nil, nil, nil
    self.scanning = false
    self.scanType = nil
    self.scanProgress = 1
    self._processingBatch = false
    -- (No throttleReady reset here any more: the full scan's request no longer goes through the throttle queue, so it
    -- holds nothing to free, and a reset could let the queue move on while a search or purchase is still waiting for
    -- its answer. Sol 11-23.)
    if not VoidUIAuctionDB then VoidUIAuctionDB = {} end
    if not VoidUIAuctionDB._lastScanBy then
        -- first per-house scan: the one old time belongs to the plain pool, before it's overwritten below
        -- (else a Booty Bay scan made the faction house look freshly scanned; voidah-house-test)
        -- (0 = never: nil would fall back to the global time set just below, Sol)
        VoidUIAuctionDB._lastScanBy = { [AH.Realm()] = VoidUIAuctionDB._lastFullScan or 0 }
    end
    VoidUIAuctionDB._lastFullScan = time()
    VoidUIAuctionDB._lastScanBy[HouseKey()] = time()
    print("|cff00ffffVoidAH|r: Full scan complete. " .. self.scanProcessed .. " listings processed, " .. self:GetDBStats() .. " items in DB"
        .. (IS_FOREVER and (" (" .. self:HouseName() .. ")") or "") .. ".")
    if self._salesFound then
        print(("|cff00ffffVoidAH|r: %d units sold since this auction house's last scan."):format(self._salesFound))
    end
    if AH.OnScanComplete then SafeCall(AH.OnScanComplete, AH, "full") end
    self:_TryDequeue()   -- anything queued meanwhile would otherwise wait for an event that may not come
end

----------------------------------------------------------------------
-- Browse Scan — per-category chunked scan with delays
----------------------------------------------------------------------
local BROWSE_SCAN_CATEGORIES = { 2, 4, 0, 7, 3, 8, 9, 1, 15, 5, 16, 17 }

function AH:StartBrowseScan()
    if not self.ahOpen then
        print("|cff00ffffVoidAH|r: Auction house not open.")
        return false
    end
    if self.scanning then
        print("|cff00ffffVoidAH|r: Scan already in progress.")
        return false
    end

    self.scanning = true
    self.scanType = "browse"
    self.scanProgress = 0
    self.scanTotal = #BROWSE_SCAN_CATEGORIES
    self.scanProcessed = 0
    self._browseCatIndex = 0
    self._browseCatItems = 0
    self._browsePageCount = 0
    self._scanGen = (self._scanGen or 0) + 1   -- delayed callbacks of an older scan check this

    if AH.OnScanStart then SafeCall(AH.OnScanStart, AH, "browse") end
    self:_ScanNextCategory()
    return true
end

function AH:_ScanNextCategory()
    if not self.scanning then return end

    self._browseCatIndex = self._browseCatIndex + 1
    if self._browseCatIndex > #BROWSE_SCAN_CATEGORIES then
        self:_FinishBrowseScan()
        return
    end

    local classID = BROWSE_SCAN_CATEGORIES[self._browseCatIndex]
    local catName = GetItemClassInfo(classID) or ("Class " .. classID)
    self._browseCatClassID = classID

    self.scanProgress = (self._browseCatIndex - 1) / self.scanTotal
    if AH.OnScanProgress then SafeCall(AH.OnScanProgress, AH, self.scanProgress) end

    print("|cff00ffffVoidAH|r: Scanning " .. self._browseCatIndex .. "/" .. self.scanTotal .. ": " .. catName)

    self:_Enqueue(function()
        C_AuctionHouse.SendBrowseQuery({
            searchString = "",
            sorts = {{ sortOrder = Enum.AuctionHouseSortOrder.Price, reverseSort = false }},
            filters = {},
            itemClassFilters = {{ classID = classID }},
        })
    end)
end

function AH:_ProcessBrowseResults()
    local results = C_AuctionHouse.GetBrowseResults()
    if not results then return end

    -- One itemID can have several result rows (item levels, variants); the price
    -- is the cheapest of them, not whichever row came last.
    local cheapest, qty = {}, {}
    for _, result in ipairs(results) do
        if result.itemKey and result.minPrice then
            local itemID = AH.SafeNum(result.itemKey.itemID)
            local price = AH.SafeNum(result.minPrice)
            if itemID and price and price > 0 and (not cheapest[itemID] or price < cheapest[itemID]) then
                cheapest[itemID] = price
            end
            local q = AH.SafeNum(result.totalQuantity)
            if itemID and q then qty[itemID] = (qty[itemID] or 0) + q end
        end
    end
    for itemID, price in pairs(cheapest) do
        -- a browse result only has the lowest listing, no spread to judge it by (AH.MarketPrice): one far
        -- under the item's 7-day price (3+ days of data) is a dump; keep the price we had (2026-11-21)
        local mean, nDays = self:GetMarketMean(itemID, 7)
        if mean and nDays and nDays >= 3 and price < mean * 0.5 then
            self:NoteLow(itemID, price)   -- the price stays; the history still sees it (Sol 11-21)
        else
            self:SetPrice(itemID, price, qty[itemID], nil, C_Item.GetItemNameByID(itemID))
        end
    end

    self._browseCatItems = #results
    self._browsePageCount = (self._browsePageCount or 0) + 1

    local gen = self._scanGen
    if not C_AuctionHouse.HasFullBrowseResults() then
        -- Extra delay between pages to avoid rate limiting
        C_Timer.After(PAGE_DELAY, function()
            if not self.scanning or self._scanGen ~= gen then return end
            self:_Enqueue(function()
                C_AuctionHouse.RequestMoreBrowseResults()
            end)
        end)
    else
        -- This category is done — update totals
        self.scanProcessed = self.scanProcessed + self._browseCatItems
        self.scanProgress = self._browseCatIndex / self.scanTotal

        if AH.OnScanProgress then SafeCall(AH.OnScanProgress, AH, self.scanProgress) end

        if self._browseCatIndex < #BROWSE_SCAN_CATEGORIES then
            -- Delay before next category
            C_Timer.After(CATEGORY_DELAY, function()
                if not self.scanning or self._scanGen ~= gen then return end
                self:_ScanNextCategory()
            end)
        else
            self:_FinishBrowseScan()
        end
    end
end

-- A failed category query delivers no results, so nothing would advance the scan
-- and AH.scanning would block every later scan. Move on to the next category.
function AH:_OnBrowseScanFailure()
    local gen = self._scanGen
    C_Timer.After(CATEGORY_DELAY, function()
        if not self.scanning or self.scanType ~= "browse" or self._scanGen ~= gen then return end
        self:_ScanNextCategory()
    end)
end

function AH:_FinishBrowseScan()
    local totalItems = self.scanProcessed
    self.scanning = false
    self.scanType = nil
    self.scanProgress = 1
    throttleReady = true
    if not VoidUIAuctionDB then VoidUIAuctionDB = {} end
    VoidUIAuctionDB._lastBrowseScan = time()
    print("|cff00ffffVoidAH|r: Browse scan complete. " .. totalItems .. " items across " .. #BROWSE_SCAN_CATEGORIES .. " categories, " .. self:GetDBStats() .. " items in DB.")
    if AH.OnScanComplete then SafeCall(AH.OnScanComplete, AH, "browse") end
end

----------------------------------------------------------------------
-- Targeted item price query (for sell tab)
----------------------------------------------------------------------
function AH:QueryItemPrice(itemID)
    if not self.ahOpen or not itemID then return end
    local itemKey = C_AuctionHouse.MakeItemKey(itemID)
    if not itemKey then return end

    -- Use plain SendSearchQuery — the audit-commit "optimization" to
    -- SendSellSearchQuery silently broke price scanning on click in 12.0.5
    -- (function exists but doesn't deliver to our sell-tab handler).
    -- SendSearchQuery is the proven-working call for this flow.
    self:_Enqueue(function()
        -- Price sort: item (non-commodity) results aren't price-ordered by default,
        -- and the reader takes result #1 as the lowest.
        C_AuctionHouse.SendSearchQuery(itemKey,
            {{ sortOrder = Enum.AuctionHouseSortOrder.Price, reverseSort = false }}, false)
    end)
end

----------------------------------------------------------------------
-- Owned Auctions query
----------------------------------------------------------------------
function AH:QueryOwnedAuctions()
    if not self.ahOpen then return end
    self:_Enqueue(function()
        C_AuctionHouse.QueryOwnedAuctions({
            { sortOrder = Enum.AuctionHouseSortOrder.Name, reverseSort = false },
        })
    end)
end

----------------------------------------------------------------------
-- Abort scan
----------------------------------------------------------------------
function AH:AbortScan()
    -- every listing is read and only the pricing is left: finish it now (one short pause) rather than lose the scan
    if self._pricing or self._finishing then
        self:ClearThrottleQueue()   -- before finishing: its end sends what's queued, and the AH is closing (Sol 12-04)
        if self._pricing then self:_PriceStep(true) else self:_FinishStep(true) end
        return
    end
    if self.scanning then
        self.scanning = false
        self.scanType = nil
        self._processingBatch = false
        self._scanGen = (self._scanGen or 0) + 1   -- orphan this scan's pending timers
        self._scanQty, self._scanN, self._scanName = nil, nil, nil
        self:ClearThrottleQueue()
        print("|cff00ffffVoidAH|r: Scan aborted.")
        if AH.OnScanComplete then SafeCall(AH.OnScanComplete, AH, "aborted") end
    end
end

----------------------------------------------------------------------
-- Deal detection
----------------------------------------------------------------------
function AH:GetDealPercent(itemID)
    local price = self:GetPrice(itemID)
    local mean, nDays = self:GetMarketMean(itemID, 7)
    if not price or not mean or mean == 0 or nDays < self.MIN_DEAL_DAYS then return nil end
    return math.floor((price / mean) * 100)
end

function AH:IsDeal(itemID)
    local cfg = VoidUI:GetModuleConfig("Auction")
    local pct = self:GetDealPercent(itemID)
    if not pct then return false end
    return pct <= (cfg.dealThreshold or 80)
end

----------------------------------------------------------------------
-- Event Frame
----------------------------------------------------------------------
local eventFrame = CreateFrame("Frame")

function mod:Init()
    -- Initialize saved variables
    if not VoidUIAuctionDB then VoidUIAuctionDB = {} end

    if not AH.supported then
        -- classic auction house: leave Blizzard's window alone, say why once
        eventFrame:RegisterEvent("AUCTION_HOUSE_SHOW")
        eventFrame:SetScript("OnEvent", function()
            if AH.warned then return end
            AH.warned = true
            print("|cff00c7ffVoidAH|r: this game uses the classic auction house, which VoidAH doesn't support yet — using Blizzard's.")
        end)
        return
    end

    -- Register events
    eventFrame:RegisterEvent("AUCTION_HOUSE_SHOW")
    eventFrame:RegisterEvent("AUCTION_HOUSE_CLOSED")
    eventFrame:RegisterEvent("REPLICATE_ITEM_LIST_UPDATE")
    eventFrame:RegisterEvent("AUCTION_HOUSE_BROWSE_RESULTS_UPDATED")
    eventFrame:RegisterEvent("AUCTION_HOUSE_BROWSE_RESULTS_ADDED")
    eventFrame:RegisterEvent("AUCTION_HOUSE_BROWSE_FAILURE")
    eventFrame:RegisterEvent("AUCTION_HOUSE_THROTTLED_SYSTEM_READY")
    eventFrame:RegisterEvent("ITEM_SEARCH_RESULTS_UPDATED")
    eventFrame:RegisterEvent("COMMODITY_SEARCH_RESULTS_UPDATED")
    eventFrame:RegisterEvent("OWNED_AUCTIONS_UPDATED")
    eventFrame:RegisterEvent("AUCTION_HOUSE_AUCTION_CREATED")
    eventFrame:RegisterEvent("COMMODITY_PRICE_UPDATED")
    eventFrame:RegisterEvent("COMMODITY_PRICE_UNAVAILABLE")
    -- The server's reasons a post/buy/cancel failed. Blizzard's (hidden) AH frame
    -- shows these as mid-screen red text that's easy to miss; echo them to chat.
    eventFrame:RegisterEvent("AUCTION_HOUSE_SHOW_ERROR")
    eventFrame:RegisterEvent("AUCTION_HOUSE_POST_ERROR")
    eventFrame:RegisterEvent("COMMODITY_PURCHASE_SUCCEEDED")
    eventFrame:RegisterEvent("COMMODITY_PURCHASE_FAILED")
    -- Throttle backpressure events — without these, dropped queries
    -- silently disappear when the AH buffer fills.
    eventFrame:RegisterEvent("AUCTION_HOUSE_THROTTLED_MESSAGE_DROPPED")
    eventFrame:RegisterEvent("AUCTION_HOUSE_THROTTLED_MESSAGE_QUEUED")
    eventFrame:RegisterEvent("AUCTION_HOUSE_THROTTLED_MESSAGE_RESPONSE_RECEIVED")

    eventFrame:SetScript("OnEvent", function(self, event, ...)
        mod:OnEvent(event, ...)
    end)
end

function mod:Enable()
    -- Module is active
end

----------------------------------------------------------------------
-- Event Handler
----------------------------------------------------------------------
function mod:OnEvent(event, ...)
    if event == "AUCTION_HOUSE_SHOW" then
        AH.ahOpen = true
        AH.openedAt = GetTime()   -- TEMP diagnosis 12-04 (AuctionUI sellDiag): seconds since the AH opened
        traceStart()   -- TEMP diagnosis 12-04: this visit's timeline
        AH.openHouse = IS_FOREVER and AH:HouseHere() or nil   -- prices read and written for THIS house until it closes
        AH.sessionStartGold = GetMoney()
        AH:ClearThrottleQueue()
        throttleReady = true

        local cfg = VoidUI:GetModuleConfig("Auction")
        local stale = cfg.autoScanWhenStale ~= false
            and (time() - (AH:GetLastFullScan() or 0)) > 12 * 3600
        -- watched items (the shopping list, Watch.lua): a full scan on every visit (Blizzard allows one per 15 min)
        -- logs their price and count at that time of day and alerts at or under your max. The full scan uses no
        -- search-throttle slot; per-item searches hung the AH's searches on WoW Forever (11-23, see Core.lua).
        local watching = cfg.watchScan ~= false and type(cfg.shoppingList) == "table" and #cfg.shoppingList > 0
        if (cfg.autoScanOnOpen or stale or watching) and AH:CanFullScan() then
            C_Timer.After(0.5, function()
                AH:StartFullScan()
            end)
        end
        if AH.OnAHShow then SafeCall(AH.OnAHShow, AH) end

    elseif event == "AUCTION_HOUSE_CLOSED" then
        AH.Trace("AH closed (full scan %s)", AH.scanning and tostring(AH.scanType) or "off")
        AH.ahOpen = false
        AH:AbortScan()
        AH.openHouse = nil   -- after the scan stopped: nothing more is written for that house
        -- Calculate session profit
        local currentGold = GetMoney()
        AH.sessionProfit = currentGold - AH.sessionStartGold
        if AH.OnAHClose then SafeCall(AH.OnAHClose, AH) end

    elseif event == "REPLICATE_ITEM_LIST_UPDATE" then
        -- (the game sends this event ~300 times in a row: one line for the first repeat only, 12-04 trace filled up)
        -- (and after the scan the game sends it ~300 more times, ignored below: not logged either)
        if AH.scanning and (not AH._processingBatch or not AH._traceRepeat) then
            AH._traceRepeat = AH._processingBatch and true or nil
            AH.Trace("game: full scan data (%s listings, %s)", tostring(C_AuctionHouse.GetNumReplicateItems and C_AuctionHouse.GetNumReplicateItems()),
                AH._processingBatch and "already reading; more repeats not logged" or "new")
        end
        if AH.scanning and AH.scanType == "full" and not AH._processingBatch then
            AH._processingBatch = true
            AH._scanDataAt = time()   -- the moment the listings (and their time-left bands) were read
            local count = C_AuctionHouse.GetNumReplicateItems()
            if count and count > 0 then
                AH.scanTotal = count
                AH:_ProcessReplicateBatch(0, count)
            else
                AH:_FinishFullScan()
            end
        end

    elseif event == "AUCTION_HOUSE_BROWSE_RESULTS_UPDATED"
        or event == "AUCTION_HOUSE_BROWSE_RESULTS_ADDED" then
        AH.Trace("game: browse results (%s)", event)
        if AH.scanning and AH.scanType == "browse" then
            AH:_ProcessBrowseResults()
        end

    elseif event == "AUCTION_HOUSE_BROWSE_FAILURE" then
        if AH.scanning and AH.scanType == "browse" then
            AH:_OnBrowseScanFailure()
        end

    elseif event == "AUCTION_HOUSE_THROTTLED_SYSTEM_READY" then
        AH:_OnThrottleReady()

    elseif event == "ITEM_SEARCH_RESULTS_UPDATED" then
        AH.Trace("game: item search results")
        if AH.OnItemSearchResults then AH:OnItemSearchResults(...) end

    elseif event == "COMMODITY_SEARCH_RESULTS_UPDATED" then
        AH.Trace("game: commodity search results")
        if AH.OnCommoditySearchResults then AH:OnCommoditySearchResults(...) end

    elseif event == "OWNED_AUCTIONS_UPDATED" then
        if AH.OnOwnedAuctionsUpdated then AH:OnOwnedAuctionsUpdated() end

    elseif event == "AUCTION_HOUSE_AUCTION_CREATED" then
        if AH.OnAuctionCreated then AH:OnAuctionCreated(...) end   -- the new auction's ID (VoidAH_Money: your own sales)

    elseif event == "COMMODITY_PRICE_UPDATED" then
        if AH.OnCommodityPriceUpdated then AH:OnCommodityPriceUpdated(...) end

    elseif event == "AUCTION_HOUSE_SHOW_ERROR" then
        local err = ...
        local text = AuctionHouseUtil and AuctionHouseUtil.GetErrorText
            and AuctionHouseUtil.GetErrorText(err) or ("error " .. tostring(err))
        print("|cffff4444VoidAH|r: The auction house said: " .. tostring(text))

    elseif event == "AUCTION_HOUSE_POST_ERROR" then
        print("|cffff4444VoidAH|r: The auction house rejected that post" ..
            (AUCTION_POSTING_ERROR_TEXT and (": " .. AUCTION_POSTING_ERROR_TEXT) or "."))

    elseif event == "COMMODITY_PRICE_UNAVAILABLE" then
        if AH.OnCommodityPriceUnavailable then AH:OnCommodityPriceUnavailable() end

    elseif event == "COMMODITY_PURCHASE_SUCCEEDED" then
        -- The one success event Blizzard's buy frames use. COMMODITY_PURCHASED also
        -- fires on the same buy, so handling both printed/refreshed twice.
        if AH.OnCommodityPurchaseSucceeded then AH:OnCommodityPurchaseSucceeded() end

    elseif event == "COMMODITY_PURCHASE_FAILED" then
        if AH.OnCommodityPurchaseFailed then AH:OnCommodityPurchaseFailed() end

    elseif event == "AUCTION_HOUSE_THROTTLED_MESSAGE_DROPPED" then
        AH:_OnThrottleDropped()

    elseif event == "AUCTION_HOUSE_THROTTLED_MESSAGE_QUEUED" then
        AH:_OnThrottleQueued()

    elseif event == "AUCTION_HOUSE_THROTTLED_MESSAGE_RESPONSE_RECEIVED" then
        -- Server processed a queued message — equivalent to SYSTEM_READY for queue draining.
        AH:_OnThrottleReady()
    end
end
