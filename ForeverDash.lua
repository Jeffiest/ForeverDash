-- ForeverDash: a delivery service for WoW Forever.
--
-- Customers order an item and say where they are. The dasher gets one route that takes them to
-- wherever each item can be had, then to each customer:
--   * a vendor that sells it (every merchant you open is remembered; Blackthornes Tradeskills'
--     vendor list is read when it is installed),
--   * your bank, when the bank holds what your bags are missing,
--   * otherwise the nearest auction house (Auctionator can search it for you).
-- Travel is estimated in time, flight paths included, and the delivery fee is charged per minute.
-- When the items are in your bags the stop turns into the customer's spot. Trade them, and the order
-- is marked delivered on its own.
--
-- Ordering:
--   * with ForeverDash:    /dash order Name [item] x5 tip 50s  (sends your live position along)
--   * without ForeverDash: whisper the dasher "!dash [item] x5" and share a map pin, or be in their group
--
-- Pins and dotted lines are drawn with HereBeDragons (embedded in Libs/), and the next stop is handed
-- to Waypoint UI (or the game's map pin) for the arrow.
--
-- MIT licensed (see LICENSE). The libraries in Libs/ keep their own licenses.

local ADDON = ...
local Dash = {}
_G.ForeverDash = Dash

local PREFIX = "FDASH"
local SEP = "~"
local REF = "ForeverDash"
local CALLER = "ForeverDash"

local GetMeta = (C_AddOns and C_AddOns.GetAddOnMetadata) or GetAddOnMetadata
local VERSION = (GetMeta and GetMeta(ADDON, "Version")) or "1.0.0"
Dash.VERSION = VERSION
local PROTOCOL = 1          -- message format; bump when older versions could no longer read the messages
local SCHEMA = 1            -- layout of ForeverDashDB; migrations key off db.schema

-- Tuning, in one table: WoW's Lua allows at most 200 locals in a file's main chunk.
local K = {
    TICK = 0.5,               -- seconds between looks at the route
    ROUTE_EVERY = 2,          -- seconds between route rebuilds (sooner when something changes)
    COMM_EVERY = 10,          -- seconds between position updates sent to the other side
    PLAN_EVERY = 10,          -- seconds between new looks for the nearest place that has an item
    NEAR_YARDS = 30,          -- "your dasher is here"
    MOVE_REDRAW = 6,          -- yards moved before the pins are drawn again
    DOT_SPACING = 14,
    MAX_DOTS = 45,
    MINIMAP_DOT_RANGE = 350,
    FAR = 1e9,
    NEW_TIMEOUT = 600,        -- an order nobody accepted is turned down after this many seconds
    ANSWER_TIMEOUT = 15,      -- a sent order nobody answers gets a hint after this many seconds
    UNANSWERED_DROP = 300,    -- ...and is dropped after this many
    SILENT_TIMEOUT = 1800,    -- an accepted order whose dasher went quiet this long is dropped
    MAX_ROWS = 6,
    MAX_PENDING = 10,         -- orders waiting for Accept, at most
    ALERT_SOUND_GAP = 5,      -- seconds between order sounds
    AD_COOLDOWN = 60,         -- seconds between ads
    MARKET_FRESH = 900,       -- seconds auction listings you looked at count as the current price
    PRICE_SLACK = 200,        -- copper: a price this much (or 5%) over the quote asks the customer again
    PRICE_NAG = 300,          -- seconds before reminding you that a customer hasn't answered a new price
    OFFER_WAIT = 120,         -- seconds before telling a customer their fee offer hasn't been answered
    -- Travel estimates.
    WALK_FACTOR = 1.3,        -- roads and hills: the way is longer than the straight line
    FLIGHT_SPEED = 30,        -- yards per second on a flight path
    FLIGHT_FACTOR = 1.25,     -- flight paths curve
    FLIGHT_OVERHEAD = 20,     -- seconds: talking to the flight master, take-off, landing
    OTHER_CONTINENT = 600,    -- seconds for a boat or zeppelin trip, docks included (a guess)
    SHOP_SECONDS = 30,        -- buying at a vendor or the auction house
    BASE_SPEED = 7,           -- yards per second on foot
    MAX_SPEED = 20,           -- faster readings (a speed buff, a glitch) are not learned
    PLAN_SWITCH_YARDS = 60,   -- a pickup place must be this much closer to replace the planned one
}

local COLORS = {
    pick = { 0.75, 0.40, 1.00 },     -- purple: where to get the item
    drop = { 1.00, 0.55, 0.10 },     -- orange: the customer
    courier = { 0.20, 0.95, 0.95 },  -- cyan: your dasher (when you are the customer)
    flight = { 0.95, 0.95, 0.95 },   -- white: the flight master to fly from
}

local DEFAULTS = {
    open = false, nav = true, replies = true, lines = true, flights = true, keyword = "!dash",
    -- copper. mode "time": 1s per minute of travel, at most 1g (a cap of 0 = none); "flat": the same fee for every order
    fee = { mode = "time", perMin = 100, base = 0, cap = 10000, flat = 10000 },
    haggle = { allow = true, autoAccept = 0 },   -- customers may offer a different fee; offers this high are taken on their own (0 = always ask)
    payAhead = 50000,      -- copper: items costing this much or more are paid for before you buy them (0 = never)
    mailSeen = {},         -- mailed payments already counted: { sender, money, sent }
    vendors = {}, places = { ah = {}, bank = {} }, orders = {}, history = {},
    knownFlights = {},     -- [character] = { [continent map ID] = { [taxi node ID] = true } }, read at flight masters
    speeds = {},           -- [character] = fastest ground speed seen (yards per second)
    gps = { auto = true, autoZoom = true, ppy = 0.4, w = 300, h = 360 },   -- the GPS window
    minimap = { hide = false },
}

-- Auction houses (map ID, x, y in percent, auctioneer, side: "" neutral, "A", "H"). Any auction house
-- you open is learned on top of these.
local SEED_AH = {
    { 1413, 49.9, 29.4, "Auctioneer Quickcoin", "" },
    { 1434, 27.8, 77.0, "Auctioneer Kresky", "" },
    { 1446, 52.0, 29.6, "Auctioneer Beardo", "" },
    { 1452, 61.5, 37.2, "Auctioneer Grizzlin", "" },
    { 1453, 61.1, 71.2, "Auctioneer Fitch", "A" },
    { 1454, 55.9, 62.7, "Auctioneer Thathung", "H" },
    { 1455, 24.2, 74.7, "Auctioneer Redmuse", "A" },
    { 1456, 40.4, 51.8, "Auctioneer Stampi", "H" },
    { 1457, 56.4, 51.8, "Auctioneer Tolon", "A" },
    { 1458, 67.5, 52.4, "Auctioneer Leeka", "H" },
}

local db
local HBD, Pins
local stops, nextStop, marks = {}, nil, {}
local needRoute, dirty = true, true
local merchantOpen, ahOpen = false, false
local merchantOffers        -- what the open vendor sells (read when it opens)
local market = {}           -- [itemID] = { at, rough, rows = { { unit, qty } } }: auction listings you looked at
local trade = { open = false, orders = {}, before = {}, money = 0 }
local UI = {}

-- ---- small helpers ------------------------------------------------------------------------------

local function Print(msg)
    DEFAULT_CHAT_FRAME:AddMessage("|cffff6a00Dash|r: " .. tostring(msg))
end

local function CopyDefaults(src, dst)
    for k, v in pairs(src) do
        if type(v) == "table" then
            if type(dst[k]) ~= "table" then dst[k] = {} end
            CopyDefaults(v, dst[k])
        elseif dst[k] == nil then
            dst[k] = v
        end
    end
end

local function Short(name)
    if type(name) ~= "string" then return "?" end
    return name:match("^([^%-]+)") or name
end

local function SameName(a, b)
    return type(a) == "string" and type(b) == "string" and Short(a):lower() == Short(b):lower()
end

local function Me()
    return UnitName("player") or "?"
end

local function Trim(s)
    return (tostring(s or ""):gsub("^%s+", ""):gsub("%s+$", ""))
end

-- Numbers from other players' messages: integers in a range, or nil.
local function Int(v, lo, hi)
    v = tonumber(v)
    if not v or v ~= v or v < lo or v > hi or v ~= math.floor(v) then return nil end
    return v
end

-- A map coordinate sent as 0-10000 -> 0-1, or nil.
local function Coord(v)
    v = Int(v, 0, 10000)
    return v and v / 10000 or nil
end

-- Text from other players, made safe to print or whisper back: no links or escapes, bounded length.
local function SafeText(s, most)
    s = tostring(s or ""):gsub("|", "")
    s = s:gsub("%c", " ")
    most = most or 120
    if #s > most then s = s:sub(1, most - 3) .. "..." end
    return s
end

-- Text going into a gsub replacement: % is special there.
local function Literal(s)
    return (tostring(s or ""):gsub("%%", "%%%%"))
end

-- Runs fn; a failure is reported once per session (every time with /dash debug) instead of
-- popping an error frame twice a second.
local reportedError = false
local function Safely(fn, ...)
    local ok, err = pcall(fn, ...)
    if not ok and (not reportedError or (db and db.debug)) then
        reportedError = true
        Print("|cffff4040ForeverDash hit an error|r (please report it): " .. tostring(err))
    end
    return ok
end

-- Players the game said are offline (a whisper to them failed). Cleared when they message us.
local offline = {}
local function IsOffline(name)
    return type(name) == "string" and offline[Short(name):lower()] == true
end

local function MoneyText(copper)
    copper = math.max(0, math.floor((tonumber(copper) or 0) + 0.5))
    local g, s, c = math.floor(copper / 10000), math.floor(copper / 100) % 100, copper % 100
    local parts = {}
    if g > 0 then parts[#parts + 1] = g .. "g" end
    if s > 0 then parts[#parts + 1] = s .. "s" end
    if c > 0 or #parts == 0 then parts[#parts + 1] = c .. "c" end
    return table.concat(parts, " ")
end

-- "1g 20s", "50s", "3" (gold) -> copper
local function ParseMoney(text)
    text = tostring(text or ""):lower()
    local g, s, c = text:match("(%d+)%s*g"), text:match("(%d+)%s*s"), text:match("(%d+)%s*c")
    if not (g or s or c) then
        local n = tonumber(text)
        return n and n >= 0 and n < 1e6 and math.floor(n * 10000 + 0.5) or nil
    end
    return (tonumber(g) or 0) * 10000 + (tonumber(s) or 0) * 100 + (tonumber(c) or 0)
end

local function YardsText(y)
    if not y then return "far away" end
    if y >= 1000 then return ("%.1fk yd"):format(y / 1000) end
    return ("%d yd"):format(y)
end

local function TimeText(sec)
    if not sec then return "?" end
    sec = math.max(0, math.floor(sec + 0.5))
    if sec < 60 then return sec .. "s" end
    if sec >= 3600 then return ("%d:%02d:%02d"):format(math.floor(sec / 3600), math.floor(sec / 60) % 60, sec % 60) end
    return ("%d:%02d"):format(math.floor(sec / 60), sec % 60)
end

local function Enc(v)
    return math.floor((tonumber(v) or 0) * 10000 + 0.5)
end

-- ---- items --------------------------------------------------------------------------------------

local GetInfo = (C_Item and C_Item.GetItemInfo) or GetItemInfo
local GetInstant = (C_Item and C_Item.GetItemInfoInstant) or GetItemInfoInstant
local GetCount = (C_Item and C_Item.GetItemCount) or GetItemCount
local LAST_BAG = NUM_TOTAL_EQUIPPED_BAG_SLOTS or NUM_BAG_SLOTS or 4

local function ItemName(id, fallback)
    if id and id > 0 then
        local ok, name = pcall(GetInfo, id)
        if ok and name then return name end
        if C_Item and C_Item.RequestLoadItemDataByID then pcall(C_Item.RequestLoadItemDataByID, id) end
    end
    if fallback and fallback ~= "" then return fallback end
    return (id and id > 0) and ("item #" .. id) or "?"
end

local function BagCount(id)
    if not id or id <= 0 then return 0 end
    local ok, n = pcall(GetCount, id)
    return ok and tonumber(n) or 0
end

local function BagAndBankCount(id)
    if not id or id <= 0 then return 0 end
    local ok, n = pcall(GetCount, id, true)
    return ok and tonumber(n) or 0
end

-- An item link, an item ID, or a (cached) item name -> item ID
local function ItemIDFrom(text)
    if type(text) ~= "string" or text == "" then return nil end
    local id = Int(text:match("|Hitem:(%d+)"), 1, 9999999) or Int(text:match("^%s*(%d+)%s*$"), 1, 9999999)
    if id then return id end
    if GetInstant then
        local ok, found = pcall(GetInstant, Trim(text))
        if ok and type(found) == "number" then return found end
    end
end

-- Item/map links -> their plain [names]; color codes (old |cAARRGGBB and new |cnNAME: styles) dropped.
local function StripLinks(text)
    local plain = tostring(text or ""):gsub("|H.-|h%[(.-)%]|h", "%1")
    plain = plain:gsub("|c%x%x%x%x%x%x%x%x", "")
    plain = plain:gsub("|cn[^:|]*:", "")
    plain = plain:gsub("|r", "")
    return plain
end

-- ---- positions ----------------------------------------------------------------------------------

local function UnitSpot(unit)
    local ok, mapID, x, y = pcall(function()
        local m = C_Map.GetBestMapForUnit(unit)
        if not m then return end
        local pos = C_Map.GetPlayerMapPosition(m, unit)
        if not pos then return end
        local px, py = pos:GetXY()
        return m, px, py
    end)
    if ok and mapID and x and y and (x > 0 or y > 0) then return { mapID = mapID, x = x, y = y } end
end

local function MySpot()
    return UnitSpot("player")
end

local function World(mapID, x, y)
    if not (HBD and mapID and x and y) then return end
    local ok, wx, wy, inst = pcall(HBD.GetWorldCoordinatesFromZone, HBD, x, y, mapID)
    if ok and wx and wy then return wx, wy, inst end
end

-- Yards between two spots ({ mapID, x, y } with x, y 0-1), or nil (other continent / unknown).
local function Between(a, b)
    if not (a and b and a.mapID and b.mapID) then return nil end
    local ax, ay, ai = World(a.mapID, a.x, a.y)
    local bx, by, bi = World(b.mapID, b.x, b.y)
    if not (ax and bx) or ai ~= bi then return nil end
    return math.sqrt((ax - bx) ^ 2 + (ay - by) ^ 2)
end

local function FromMe(s)
    if not (HBD and s and s.mapID) then return nil end
    local ok, px, py, pInst = pcall(HBD.GetPlayerWorldPosition, HBD)
    if not (ok and px) then return nil end
    local wx, wy, wInst = World(s.mapID, s.x, s.y)
    if not wx or wInst ~= pInst then return nil end
    return math.sqrt((wx - px) ^ 2 + (wy - py) ^ 2)
end

local function MapName(mapID)
    local ok, info = pcall(C_Map.GetMapInfo, mapID)
    return (ok and type(info) == "table" and info.name) or ("map " .. tostring(mapID))
end

local function SideOf(faction)
    return faction == "Alliance" and "A" or faction == "Horde" and "H" or ""
end

local function MySide()
    local side = SideOf(UnitFactionGroup("player"))
    return side ~= "" and side or nil
end

local function Allowed(side)
    local mine = MySide()
    return side == nil or side == "" or side == "AH" or mine == nil or side == mine
end

local function GroupUnit(name)
    if not IsInGroup() then return nil end
    local raid = IsInRaid()
    for i = 1, GetNumGroupMembers() do
        local unit = raid and ("raid" .. i) or ("party" .. i)
        if UnitExists(unit) and SameName(GetUnitName(unit, true) or UnitName(unit), name) then return unit end
    end
end

-- The map pin the player placed (not the one ForeverDash set for its route), or nil.
local ownPin
local function UserPinSpot()
    local ok, point = pcall(C_Map.GetUserWaypoint)
    if not (ok and point and point.uiMapID and point.position) then return nil end
    local okXY, x, y = pcall(point.position.GetXY, point.position)
    if not (okXY and x and y) then return nil end
    local spot = { mapID = point.uiMapID, x = x, y = y }
    if ownPin and ownPin.mapID == spot.mapID and math.abs(ownPin.x - x) < 0.002 and math.abs(ownPin.y - y) < 0.002 then
        return nil
    end
    return spot
end

-- ---- travel time --------------------------------------------------------------------------------

local function CharKey()
    return (UnitName("player") or "?") .. "-" .. (GetRealmName and GetRealmName() or "?")
end

-- Your speed when riding: the fastest normal ground speed seen on this character.
local function GroundSpeed()
    return math.max(K.BASE_SPEED, math.min(K.MAX_SPEED, tonumber(db.speeds[CharKey()]) or K.BASE_SPEED))
end

local function SampleSpeed()
    if UnitOnTaxi and UnitOnTaxi("player") then return end
    local ok, _, run = pcall(GetUnitSpeed, "player")
    run = ok and tonumber(run)
    if run and run > GroundSpeed() and run <= K.MAX_SPEED then db.speeds[CharKey()] = run end
end

local function Walk(yards)
    return yards * K.WALK_FACTOR / GroundSpeed()
end

local continentOf = {}
local function ContinentOf(mapID)
    if not mapID then return nil end
    if continentOf[mapID] ~= nil then return continentOf[mapID] or nil end
    local continentType = (Enum and Enum.UIMapType and Enum.UIMapType.Continent) or 2
    local id, hops, found = mapID, 0, false
    while id and hops < 10 do
        local ok, info = pcall(C_Map.GetMapInfo, id)
        if not ok or type(info) ~= "table" then break end
        if info.mapType == continentType then found = id break end
        id = info.parentMapID
        hops = hops + 1
    end
    continentOf[mapID] = found
    return found or nil
end

-- Flight masters on a continent, from the game's flight map data. On WoW Forever that data lists
-- every node as discovered, so which ones a character really knows is read at flight masters
-- (LearnFlights); until then every node of your side counts.
local FACTION_SIDE = { [0] = "", [1] = "H", [2] = "A" }   -- Enum.FlightPathFaction
local flightCache = {}
local function FlightNodes(continent)
    local cached = flightCache[continent]
    if cached and GetTime() - cached.at < 300 then return cached.nodes end
    local nodes = {}
    if C_TaxiMap and C_TaxiMap.GetTaxiNodesForMap then
        local ok, list = pcall(C_TaxiMap.GetTaxiNodesForMap, continent)
        if ok and type(list) == "table" then
            for _, info in ipairs(list) do
                local pos = type(info) == "table" and info.position
                if pos and info.nodeID then
                    local okXY, x, y = pcall(pos.GetXY, pos)
                    local wx, wy, inst
                    if okXY and x and y then wx, wy, inst = World(continent, x, y) end
                    if wx then
                        nodes[#nodes + 1] = { id = info.nodeID, name = type(info.name) == "string" and info.name or "Flight master",
                            mapID = continent, x = x, y = y, wx = wx, wy = wy, inst = inst,
                            side = FACTION_SIDE[info.faction] or "" }
                    end
                end
            end
        end
    end
    flightCache[continent] = { at = GetTime(), nodes = nodes }
    return nodes
end

-- The flight paths this character knows on a continent, or nil when no flight master was opened there yet.
local function KnownFlights(continent)
    local char = db.knownFlights[CharKey()]
    local known = type(char) == "table" and char[continent]
    return (type(known) == "table" and next(known) ~= nil) and known or nil
end

-- At a flight master: the paths its map shows are the ones this character knows on that continent.
local function LearnFlights()
    if not (C_TaxiMap and C_TaxiMap.GetAllTaxiNodes and GetTaxiMapID) then return end
    local okMap, taxiMap = pcall(GetTaxiMapID)
    if not (okMap and taxiMap) then return end
    local ok, list = pcall(C_TaxiMap.GetAllTaxiNodes, taxiMap)
    if not ok or type(list) ~= "table" then return end
    local unreachable = (Enum and Enum.FlightPathState and Enum.FlightPathState.Unreachable) or 2
    local known, count = {}, 0
    for _, info in ipairs(list) do
        if type(info) == "table" and info.nodeID and info.state ~= unreachable then
            known[info.nodeID] = true
            count = count + 1
        end
    end
    if count == 0 then return end
    local key = CharKey()
    if type(db.knownFlights[key]) ~= "table" then db.knownFlights[key] = {} end
    db.knownFlights[key][ContinentOf(taxiMap) or taxiMap] = known
end

local function NearestFlight(spot)
    if not (db.flights and spot) then return nil end
    local continent = ContinentOf(spot.mapID)
    if not continent then return nil end
    local wx, wy, inst = World(spot.mapID, spot.x, spot.y)
    if not wx then return nil end
    local known = KnownFlights(continent)
    local best, bestYards
    for _, n in ipairs(FlightNodes(continent)) do
        if n.inst == inst and Allowed(n.side) and (not known or known[n.id]) then
            local d = math.sqrt((n.wx - wx) ^ 2 + (n.wy - wy) ^ 2)
            if not best or d < bestYards then best, bestYards = n, d end
        end
    end
    return best, bestYards
end

-- Seconds from spot a to spot b, riding or by flight path when that is quicker.
-- Returns the seconds (nil when unknown) and the flight { from, to } it counts on, if any.
local function TravelTime(a, b)
    if not (a and b) then return nil end
    local direct = Between(a, b)
    if not direct then
        if World(a.mapID, a.x, a.y) and World(b.mapID, b.x, b.y) then return K.OTHER_CONTINENT end
        return nil
    end
    local best, via = Walk(direct), nil
    local fa, da = NearestFlight(a)
    local fb, dbb = NearestFlight(b)
    if fa and fb and fa ~= fb then
        local fly = math.sqrt((fa.wx - fb.wx) ^ 2 + (fa.wy - fb.wy) ^ 2) * K.FLIGHT_FACTOR / K.FLIGHT_SPEED
        local t = Walk(da) + K.FLIGHT_OVERHEAD + fly + Walk(dbb)
        if t < best then best, via = t, { from = fa, to = fb } end
    end
    return best, via
end

-- A flight node as a spot on its zone's map (for the map pin and Waypoint UI).
local function ZoneSpot(node)
    if node.zone then return node.zone end
    node.zone = { mapID = node.mapID, x = node.x, y = node.y }
    local ok, info = pcall(C_Map.GetMapInfoAtPosition, node.mapID, node.x, node.y)
    if ok and type(info) == "table" and info.mapID and HBD and HBD.TranslateZoneCoordinates then
        local okT, zx, zy = pcall(HBD.TranslateZoneCoordinates, HBD, node.x, node.y, node.mapID, info.mapID)
        if okT and zx and zy then node.zone = { mapID = info.mapID, x = zx, y = zy } end
    end
    return node.zone
end

-- ---- where an item can be had -------------------------------------------------------------------

-- Vendors that sell an item: the ones you opened, then Blackthornes' (learned and shipped).
local function VendorSpots(id)
    local list, seen = {}, {}
    local function Add(npcID, name, mapID, x, y, side)
        if seen[npcID] or not (mapID and type(x) == "number" and type(y) == "number") or not Allowed(side) then return end
        seen[npcID] = true
        list[#list + 1] = { kind = "vendor", name = name or "Vendor", mapID = mapID, x = x, y = y }
    end
    for npcID, v in pairs(db.vendors) do
        if type(v) == "table" and type(v.items) == "table" and v.items[id] then
            Add(npcID, v.name, v.mapID, v.x, v.y, v.side)
        end
    end
    local bts = _G.BlackthornesTS
    if type(bts) ~= "table" then return list end
    local pins = bts.VendorPins
    local ok, known = pcall(function() return pins:Known() end)
    if ok and type(known) == "table" then
        for npcID, r in pairs(known) do
            if type(r) == "table" and type(r.items) == "table" and r.items[id] ~= nil
                and type(r.x) == "number" and type(r.y) == "number" then
                Add(npcID, r.name, r.mapID, r.x / 100, r.y / 100, r.side)
            end
        end
    end
    local spots = bts.VENDOR_SPOTS
    if type(spots) == "table" and type(spots.ITEMS) == "table" and type(spots.NPCS) == "table"
        and type(spots.ITEMS[id]) == "table" then
        for _, npcID in ipairs(spots.ITEMS[id]) do
            local npc = spots.NPCS[npcID]
            if type(npc) == "table" and not seen[npcID] and type(npc[3]) == "number" and type(npc[4]) == "number" then
                local okMap, mapID = pcall(function() return pins:MapOf(npc[2]) end)
                if okMap and mapID then Add(npcID, npc[1], mapID, npc[3] / 100, npc[4] / 100, npc[5]) end
            end
        end
    end
    return list
end

local function Places(kind)
    local list = {}
    if kind == "ah" then
        for _, s in ipairs(SEED_AH) do
            if Allowed(s[5]) then
                list[#list + 1] = { kind = "ah", name = s[4], mapID = s[1], x = s[2] / 100, y = s[3] / 100 }
            end
        end
    elseif kind == "bank" then
        local nf = _G.NaowhForever
        local towns = type(nf) == "table" and nf.TownNPCs
        if type(towns) == "table" then
            for mapID, npcs in pairs(towns) do
                if type(npcs) == "table" then
                    for _, n in ipairs(npcs) do
                        if type(n) == "table" and n[3] == "bank" and type(n[1]) == "number" and type(n[2]) == "number"
                            and Allowed(n[7]) then
                            list[#list + 1] = { kind = "bank", name = n[4] or "Banker", mapID = mapID, x = n[1] / 100, y = n[2] / 100 }
                        end
                    end
                end
            end
        end
    end
    for _, s in ipairs(db.places[kind] or {}) do
        if type(s) == "table" and Allowed(s.side) then
            list[#list + 1] = { kind = kind, name = s.name, mapID = s.mapID, x = s.x, y = s.y }
        end
    end
    return list
end

-- The closest place from the list: near you if you can tell, else near the customer.
local function Nearest(list, customer)
    local best, bestScore
    for _, s in ipairs(list) do
        local score = FromMe(s)
        if not score then
            local d = customer and Between(s, customer)
            score = d and (K.FAR / 2 + d) or K.FAR
        end
        if not best or score < bestScore then best, bestScore = s, score end
    end
    return best
end

local function PlanPickup(o)
    if o.manual then return o.manual end
    if not o.itemID or o.itemID <= 0 then return Nearest(Places("ah"), o) end
    local missing = o.qty - (o.inBags or 0)
    if missing > 0 and BagAndBankCount(o.itemID) - BagCount(o.itemID) >= missing then
        local bank = Nearest(Places("bank"), o)
        if bank then return bank end
    end
    return Nearest(VendorSpots(o.itemID), o) or Nearest(Places("ah"), o)
end

-- A new look for where to get the item; a place of the same kind only replaces the planned one
-- when it is clearly closer, so the pin doesn't hop between two shops.
local function Replan(o)
    local new, old = PlanPickup(o), o.plan
    if old and new and old.kind == new.kind and not o.manual then
        local dOld, dNew = FromMe(old), FromMe(new)
        if dOld and dNew and dNew + K.PLAN_SWITCH_YARDS > dOld then new = old end
    end
    o.plan, o.planAt = new, GetTime()
end

-- ---- prices -------------------------------------------------------------------------------------

local function UnitPrice(id)
    if not id or id <= 0 then return nil end
    local best
    for _, v in pairs(db.vendors) do
        local p = type(v) == "table" and type(v.items) == "table" and v.items[id]
        if type(p) == "number" and p > 0 and (not best or p < best) then best = p end
    end
    if best then return best end
    local bts = _G.BlackthornesTS
    if type(bts) == "table" and type(bts.Vendor) == "table" and bts.Vendor.GetUnitPrice then
        local ok, p = pcall(bts.Vendor.GetUnitPrice, bts.Vendor, id)
        if ok and type(p) == "number" and p > 0 then return p end
    end
    local api = Auctionator and Auctionator.API and Auctionator.API.v1
    if api and api.GetAuctionPriceByItemID then
        local ok, p = pcall(api.GetAuctionPriceByItemID, CALLER, id)
        if ok and type(p) == "number" and p > 0 then return p end
    end
    local bapi = _G.BlackthornesTS_API
    if type(bapi) == "table" and bapi.GetPrice then
        local ok, p = pcall(bapi.GetPrice, id)
        if ok and type(p) == "number" and p > 0 then return p end
    end
end

-- ---- live prices: the auction listings you look at and the vendor you have open ------------------

-- Does an order that is waiting or in progress need this item?
local function Needed(itemID)
    if not itemID then return false end
    for _, o in pairs(db.orders) do
        if type(o) == "table" and o.itemID == itemID and (o.status == "NEW" or o.status == "ACC") then return true end
    end
    return false
end

local function StoreMarket(itemID, rows, rough)
    if #rows == 0 then return end
    local old = market[itemID]
    -- a browse result (cheapest price only) doesn't replace a fresh full list of listings
    if rough and old and not old.rough and GetTime() - old.at < 60 then return end
    table.sort(rows, function(a, b) return a.unit < b.unit end)
    market[itemID] = { at = GetTime(), rough = rough, rows = rows }
    Dash.Changed()
end

-- All listings of a commodity (ore, herbs, cloth...): how many sell at each unit price.
local function ReadCommodityResults(itemID)
    local ah = C_AuctionHouse
    if not (Needed(itemID) and ah and ah.GetNumCommoditySearchResults and ah.GetCommoditySearchResultInfo) then return end
    local okN, n = pcall(ah.GetNumCommoditySearchResults, itemID)
    if not (okN and tonumber(n)) then return end
    local rows = {}
    for i = 1, n do
        local ok, r = pcall(ah.GetCommoditySearchResultInfo, itemID, i)
        if ok and type(r) == "table" and tonumber(r.unitPrice) and tonumber(r.quantity) then
            local qty = r.quantity - (tonumber(r.numOwnerItems) or 0)   -- you can't buy your own
            if qty > 0 then rows[#rows + 1] = { unit = r.unitPrice, qty = qty } end
        end
    end
    StoreMarket(itemID, rows, false)
end

-- Listings of a normal item (one per auction).
local function ReadItemResults(itemKey)
    local ah = C_AuctionHouse
    local itemID = type(itemKey) == "table" and itemKey.itemID
    if not (Needed(itemID) and ah and ah.GetNumItemSearchResults and ah.GetItemSearchResultInfo) then return end
    local okN, n = pcall(ah.GetNumItemSearchResults, itemKey)
    if not (okN and tonumber(n)) then return end
    local rows = {}
    for i = 1, n do
        local ok, r = pcall(ah.GetItemSearchResultInfo, itemKey, i)
        if ok and type(r) == "table" and tonumber(r.buyoutAmount) and r.quantity == 1 and not r.containsOwnerItem then
            rows[#rows + 1] = { unit = r.buyoutAmount, qty = 1 }
        end
    end
    StoreMarket(itemID, rows, false)
end

-- The auction house's item list (a search like Auctionator's): the cheapest price of each item.
local function ReadBrowseResults()
    local ah = C_AuctionHouse
    if not (ah and ah.GetBrowseResults) then return end
    local ok, list = pcall(ah.GetBrowseResults)
    if not ok or type(list) ~= "table" then return end
    for _, r in ipairs(list) do
        local itemID = type(r) == "table" and type(r.itemKey) == "table" and r.itemKey.itemID
        if itemID and Needed(itemID) and tonumber(r.minPrice) and tonumber(r.totalQuantity) then
            StoreMarket(itemID, { { unit = r.minPrice, qty = r.totalQuantity } }, true)
        end
    end
end

-- What qty of an item costs on the auction house you looked at, buying the cheapest listings first.
-- Returns the cost and whether enough is for sale, or nil when you haven't looked lately.
local function MarketCost(itemID, qty)
    local m = market[itemID]
    if not m or GetTime() - m.at > K.MARKET_FRESH then return nil end
    local left, cost, last = qty, 0, nil
    for _, r in ipairs(m.rows) do
        local take = math.min(left, r.qty)
        cost = cost + take * r.unit
        left = left - take
        last = r.unit
        if left <= 0 then return cost, true end
    end
    if not last then return nil end
    -- a browse result only knows the cheapest price, so the rest is counted at that price too
    return cost + left * last, m.rough == true
end

-- What the order's items cost right where you are: the open vendor, or the auction listings you looked at.
local function CurrentCost(o)
    if not o.itemID or o.itemID <= 0 then return nil end
    local off = merchantOpen and merchantOffers and merchantOffers[o.itemID]
    if off then return math.ceil(off.price / off.stack * o.qty), "this vendor", true end
    local cost, enough = MarketCost(o.itemID, o.qty)
    if cost then return cost, "the auction house", enough end
end

-- Seconds the whole delivery takes from where you are now: to the pickup, shopping, to the customer.
local function Trip(o)
    local me = MySpot()
    if not me then return nil end
    if o.ready then return (TravelTime(me, o)) end
    if not o.plan then return nil end
    local a, b = TravelTime(me, o.plan), TravelTime(o.plan, o)
    if a and b then return a + K.SHOP_SECONDS + b end
end

-- The fee: a fee the customer and you agreed on, your flat fee, or start fee + per minute of the trip
-- (at least one minute), capped (a max of 0 = no cap). An unknown trip counts as 10 minutes.
local function Fee(o)
    local f = db.fee
    local secs = Trip(o)
    local minutes = secs and math.max(1, math.ceil(secs / 60)) or 10
    if o.agreedFee then return o.agreedFee, minutes end
    if f.mode == "flat" then return f.flat, minutes end
    local fee = f.base + minutes * f.perMin
    if f.cap > 0 then fee = math.min(fee, f.cap) end
    return fee, minutes
end

-- What you charge, in words: "1s per minute of travel (5s to start, 1g at most)" or "a flat 1g".
-- short leaves out the start fee and the maximum (for the ad).
function Dash.FeeText(short)
    local f = db.fee
    if f.mode == "flat" then return "a flat " .. MoneyText(f.flat) end
    local text = MoneyText(f.perMin) .. " per minute of travel"
    if short then return text end
    local extra = {}
    if f.base > 0 then extra[#extra + 1] = MoneyText(f.base) .. " to start" end
    if f.cap > 0 then extra[#extra + 1] = MoneyText(f.cap) .. " at most" end
    if #extra > 0 then text = text .. " (" .. table.concat(extra, ", ") .. ")" end
    return text
end

-- What the customer still pays at the trade: the quote less what they paid ahead.
function Dash.Owed(o)
    return math.max(0, (o.quote or 0) - (o.prepaid or 0))
end

-- The price for a new order: live prices when you're at the vendor or auction house, otherwise the
-- last known price (an estimate).
local function Quote(o)
    local live = CurrentCost(o)
    local unit = not live and UnitPrice(o.itemID)
    o.itemCost = live or (unit and unit * o.qty) or nil
    o.costLive = live ~= nil
    o.fee, o.minutes = Fee(o)
    o.quote = (o.itemCost or 0) + o.fee
end

-- ---- comms --------------------------------------------------------------------------------------

if C_ChatInfo and C_ChatInfo.RegisterAddonMessagePrefix then
    C_ChatInfo.RegisterAddonMessagePrefix(PREFIX)
end

local function Clean(v)
    return (tostring(v == nil and "" or v):gsub("[~|\r\n]", " "))
end

local function SendTo(target, ...)
    local channel = "WHISPER"
    if target == "GUILD" or target == "PARTY" or target == "RAID" then channel, target = target, nil end
    local parts = {}
    for i = 1, select("#", ...) do parts[i] = Clean((select(i, ...))) end
    local msg = table.concat(parts, SEP)
    if #msg > 250 then msg = msg:sub(1, 250) end
    if not (C_ChatInfo and C_ChatInfo.SendAddonMessage) then return false end
    return (pcall(C_ChatInfo.SendAddonMessage, PREFIX, msg, channel, target))
end

local function Split(msg)
    local f = {}
    for field in (msg .. SEP):gmatch("(.-)" .. SEP) do f[#f + 1] = field end
    return f
end

-- "1.2.10" -> numbers; tells the player once when someone runs a newer ForeverDash.
local function VersionParts(v)
    local parts = {}
    for n in tostring(v or ""):gmatch("%d+") do parts[#parts + 1] = tonumber(n) end
    return parts
end

local toldNewer = false
local function NoteVersion(sender, theirs)
    if toldNewer or type(theirs) ~= "string" or theirs == "" or #theirs > 20 then return end
    local a, b = VersionParts(theirs), VersionParts(VERSION)
    for i = 1, math.max(#a, #b) do
        local x, y = a[i] or 0, b[i] or 0
        if x ~= y then
            if x > y then
                toldNewer = true
                Print(("%s runs ForeverDash %s - you have %s. Update it on CurseForge to stay compatible."):format(
                    Short(sender), SafeText(theirs, 20), VERSION))
            end
            return
        end
    end
end

local SendChat = (C_ChatInfo and C_ChatInfo.SendChatMessage) or SendChatMessage

local function Whisper(name, text)
    if not db.replies then return end
    text = "[Dash] " .. text
    if #text > 255 then text = text:sub(1, 252) .. "..." end
    pcall(SendChat, text, "WHISPER", nil, name)
end

local lastSound = 0
local function Alert(text)
    Print(text)
    if RaidNotice_AddMessage and RaidWarningFrame then
        pcall(RaidNotice_AddMessage, RaidWarningFrame, "|cffff6a00Dash|r: " .. text,
            (ChatTypeInfo and ChatTypeInfo.RAID_WARNING) or { r = 1, g = 0.5, b = 0 })
    end
    if PlaySound and SOUNDKIT and SOUNDKIT.READY_CHECK and GetTime() - lastSound > K.ALERT_SOUND_GAP then
        lastSound = GetTime()
        pcall(PlaySound, SOUNDKIT.READY_CHECK)
    end
end

-- A message to an order's customer: their ForeverDash shows it, or it is whispered.
-- quote overrides the price sent along (a new price that still needs their OK). extra is "TAG:amount"
-- for newer versions (FEE, DEAL, NO, CT: the delivery fee and offers; PAY, PAID: paying ahead); older
-- versions ignore it and just show the text.
local function Tell(o, code, text, quote, extra)
    if o.test then
        Print("|cff888888(test) to the customer:|r " .. text)
    elseif o.hasAddon then
        if not IsOffline(o.customer) then
            -- a message is cut at 250 characters: shorten the text, so the tag after it arrives whole
            local room = 250 - (26 + #tostring(o.oid) + #code + #(extra or ""))
            if #text > room then text = text:sub(1, room - 3) .. "..." end
            SendTo(o.customer, "ST", o.oid, code, quote or o.quote or 0, o.eta and math.floor(o.eta) or "", text, extra)
        end
    else
        Whisper(o.customer, text)
    end
end

-- ---- orders (dasher side) -----------------------------------------------------------------------

local function OrderList(filter)
    local list = {}
    for _, o in pairs(db.orders) do
        if type(o) == "table" and (not filter or filter(o)) then list[#list + 1] = o end
    end
    table.sort(list, function(a, b)
        return (a.accepted or a.created or 0) < (b.accepted or b.created or 0)
    end)
    return list
end

local function IsActive(o) return o.status == "ACC" end
local function IsPending(o) return o.status == "NEW" or o.status == "NEEDLOC" end

local function What(o)
    return ("%dx %s"):format(o.qty, ItemName(o.itemID, o.name))
end

function Dash.Changed()
    needRoute = true
end

-- The order waiting for Accept from this customer (if any), and how many orders wait in all.
local function PendingFrom(name)
    local theirs, total = nil, 0
    for _, o in pairs(db.orders) do
        if type(o) == "table" and IsPending(o) then
            total = total + 1
            if SameName(o.customer, name) then theirs = o end
        end
    end
    return theirs, total
end

-- fields: customer, oid, itemID, name, qty, tip, mapID, x, y, hasAddon, test
-- A customer has one order waiting for Accept at most: a new one replaces it.
local function NewOrder(fields)
    local key = Short(fields.customer):lower() .. "#" .. tostring(fields.oid)
    local o = db.orders[key]
    if o then
        if fields.mapID then o.mapID, o.x, o.y = fields.mapID, fields.x, fields.y end
        return o, false
    end
    local waiting, total = PendingFrom(fields.customer)
    if waiting then
        db.orders[waiting.key] = nil
    elseif total >= K.MAX_PENDING and not fields.test then
        return nil, false
    end
    o = fields
    o.key = key
    o.created = time()
    o.status = o.mapID and "NEW" or "NEEDLOC"
    db.orders[key] = o
    return o, true
end

-- Which orders the items in your bags already cover: accepted ones first, oldest first.
local function Allocate()
    local left = {}
    local list = OrderList(IsActive)
    for _, o in ipairs(OrderList(function(o) return o.status == "NEW" end)) do list[#list + 1] = o end
    for _, o in ipairs(list) do
        if o.itemID and o.itemID > 0 then
            if left[o.itemID] == nil then left[o.itemID] = BagCount(o.itemID) end
            local take = math.min(left[o.itemID], o.qty)
            left[o.itemID] = left[o.itemID] - take
            o.inBags = take
            o.ready = take >= o.qty
        else
            o.inBags = o.gotIt and o.qty or 0
            o.ready = o.gotIt == true
        end
    end
end

local function PickLabel(o)
    local missing = math.max(1, o.qty - (o.inBags or 0))
    local item = ("%dx %s"):format(missing, ItemName(o.itemID, o.name))
    if (o.bought or 0) >= missing then return ("Get %s from your mailbox"):format(item) end
    local p = o.plan
    if not p then return "Get " .. item end
    if p.kind == "vendor" then return ("Buy %s from %s"):format(item, p.name) end
    if p.kind == "bank" then return ("Take %s out of the bank"):format(item) end
    if p.kind == "ah" then return ("Buy %s at the auction house"):format(item) end
    return ("Pick up %s"):format(item)
end

local function Finish(o, code, text, paid)
    local prepaid = o.prepaid or 0
    if text and code ~= "DONE" and prepaid > 0 then
        text = text .. (" I'll mail back the %s you paid ahead."):format(MoneyText(prepaid))
    end
    if text then Tell(o, code, text) end
    db.orders[o.key] = nil
    if code == "DONE" or prepaid > 0 then
        paid = code == "DONE" and ((paid or 0) + prepaid) or 0
        table.insert(db.history, 1, { customer = Short(o.customer), item = ItemName(o.itemID, o.name),
            qty = o.qty, paid = paid, refund = code ~= "DONE" and prepaid or nil, at = time(), test = o.test })
        while #db.history > 25 do table.remove(db.history) end
    end
    if code == "DONE" then
        Print(("delivered %s to %s%s."):format(What(o), Short(o.customer),
            paid > 0 and (" - collected " .. MoneyText(paid)) or ""))
    elseif prepaid > 0 then
        Alert(("%s's order (%s) ended, and they paid you %s ahead - mail it back to them."):format(Short(o.customer),
            What(o), MoneyText(prepaid)))
    end
    Dash.Changed()
    if Dash.Refresh then Dash.Refresh() end
end

function Dash.Accept(o)
    if not o or o.status ~= "NEW" then return end
    o.status = "ACC"
    o.accepted = time()
    Allocate()
    if not o.ready then Replan(o) end
    Quote(o)
    o.eta = Trip(o)
    -- a flat or agreed fee doesn't depend on the trip, so the minutes aren't shown
    local fee = MoneyText(o.fee) .. " delivery"
    if not (o.agreedFee or db.fee.mode == "flat") then fee = fee .. (" (~%d min)"):format(o.minutes) end
    local price
    if o.itemCost then
        price = ("%s%s for the items + %s = %s"):format(o.costLive and "" or "about ", MoneyText(o.itemCost), fee,
            MoneyText(o.quote))
    else
        price = "the item's price + " .. fee
    end
    local limit = db.payAhead or 0
    local ahead = limit > 0 and (o.itemCost or 0) >= limit and not o.ready
    Tell(o, "ACC", ("Accepted: %s. Cost: %s. If the items cost more, I'll ask you first. ETA %s.%s")
        :format(What(o), price, o.eta and ("about " .. TimeText(o.eta)) or "unknown",
        ahead and "" or " You pay when we trade."), nil, "FEE:" .. o.fee)
    Print(("accepted %s for %s. Your next stop is on the map."):format(What(o), Short(o.customer)))
    Dash.CheckPayAhead(o)
    Dash.Changed()
    if Dash.GPS and db.gps.auto then Dash.GPS.Show(true) end
end

function Dash.Decline(o)
    if o then Finish(o, "DEC", "Sorry, I can't take this order right now.") end
end

function Dash.CancelOrder(o)
    if o then Finish(o, "CAN", "Sorry, I had to cancel your order.") end
end

function Dash.Delivered(o)
    if o then Finish(o, "DONE", "Delivered! Thanks for ordering with ForeverDash.", 0) end
end

function Dash.GotIt(o)
    if o then o.gotIt = true; Dash.Changed() end
end

-- ---- price changes ------------------------------------------------------------------------------

-- Is this item cost clearly more than the order's quote?
local function OverQuote(o, cost)
    if not o.itemCost then return true end
    return cost - o.itemCost > math.max(K.PRICE_SLACK, o.itemCost * 0.05)
end

-- At a vendor or the auction house: compare what the items cost here with what the customer was quoted.
local function CheckPrice(o)
    if o.status ~= "ACC" or o.ready or (o.bought or 0) > 0 then return end
    local cost, where, enough = CurrentCost(o)
    o.nowCost, o.nowEnough = cost, enough
    if not cost or o.awaitingOK or not OverQuote(o, cost) then return end
    if o.alertedCost and cost - o.alertedCost <= K.PRICE_SLACK then return end
    o.alertedCost = cost
    Alert(("%s costs %s at %s%s, but %s was quoted %s. Click |cffffd200Price|r in the Dash window to send the new price."):format(
        What(o), MoneyText(cost), where, enough == false and " (not enough for sale)" or "", Short(o.customer),
        o.itemCost and MoneyText(o.itemCost) or "no item price"))
    Dash.Show()
end

-- Send the customer a new item cost. Less than quoted: they're told. More: they have to OK it first.
function Dash.SetPrice(o, itemCost)
    if not (o and db.orders[o.key] and o.status == "ACC") then return end
    itemCost = math.max(0, math.floor(itemCost + 0.5))
    local oldQuote, was = o.quote or 0, o.itemCost
    local newQuote = itemCost + (o.fee or 0)
    o.alertedCost = itemCost
    if newQuote <= oldQuote then
        o.itemCost, o.quote, o.awaitingOK = itemCost, newQuote, nil
        Tell(o, "PRICE", ("Good news: %s cost %s, so you pay %s instead of %s."):format(What(o), MoneyText(itemCost),
            MoneyText(newQuote), MoneyText(oldQuote)))
        Print(("told %s the lower price: %s."):format(Short(o.customer), MoneyText(newQuote)))
        Dash.CheckPayAhead(o)
    else
        o.awaitingOK = { itemCost = itemCost, quote = newQuote, at = time() }
        local text = ("Price update: %s costs %s%s. New total %s (was %s), with %s delivery."):format(What(o),
            MoneyText(itemCost), was and (" instead of " .. MoneyText(was)) or "", MoneyText(newQuote),
            MoneyText(oldQuote), MoneyText(o.fee or 0))
        if not o.hasAddon then text = text .. " Whisper me ok to keep the order, or cancel to cancel it." end
        Tell(o, "PRICE", text, newQuote)
        Print(("asked %s to OK the new price of %s. Wait for their answer before you buy."):format(Short(o.customer),
            MoneyText(newQuote)))
        if o.test then
            Print("|cff888888(test) the practice customer will OK it in 3 seconds.|r")
            C_Timer.After(3, function() Safely(Dash.PriceOK, o) end)
        end
    end
    Dash.Changed()
    if Dash.Refresh then Dash.Refresh() end
end

-- The customer kept the order at the new price.
function Dash.PriceOK(o)
    local p = o and o.awaitingOK
    if not (p and db.orders[o.key]) then return end
    o.itemCost, o.quote, o.awaitingOK = p.itemCost, p.quote, nil
    Tell(o, "ACC", ("Thanks! New price confirmed: %s in all."):format(MoneyText(o.quote)))
    Dash.CheckPayAhead(o)
    if o.payAhead then
        Print(("%s OK'd the new price (%s). Wait for them to pay %s ahead before you buy."):format(Short(o.customer),
            MoneyText(o.quote), MoneyText(o.payAhead)))
    else
        Alert(("%s OK'd the new price (%s) - go ahead and buy %s."):format(Short(o.customer), MoneyText(o.quote), What(o)))
    end
    Dash.Changed()
    if Dash.Refresh then Dash.Refresh() end
end

-- ---- paying ahead -------------------------------------------------------------------------------

-- Items that cost your pay-ahead limit or more are paid for before you buy them: the customer mails
-- you the money (the subject "Dash <order number>" helps) or trades it to you. Asks for what is still
-- missing whenever the item cost changes, and tells the customer when it isn't needed after all.
function Dash.CheckPayAhead(o)
    if not (o and o.status == "ACC" and db.orders[o.key]) then return end
    local limit = tonumber(db.payAhead) or 0
    local due = 0
    if limit > 0 and (o.itemCost or 0) >= limit and not o.ready and (o.bought or 0) == 0 and (o.spent or 0) == 0 then
        due = math.max(0, o.itemCost - (o.prepaid or 0))
    end
    if due == (o.payAhead or 0) then return end
    local was = o.payAhead
    o.payAhead = due > 0 and due or nil
    if due > 0 then
        local got = (o.prepaid or 0) > 0 and ("Got %s, thanks. "):format(MoneyText(o.prepaid)) or ""
        Tell(o, "ACC", ("%s%s costs %s, so I need the money for it before I buy it. Please mail me %s (subject: Dash %s) or trade it to me. The %s delivery is paid when we trade.")
            :format(got, What(o), MoneyText(o.itemCost), MoneyText(due), o.oid, MoneyText(o.fee or 0)), nil, "PAY:" .. due)
        Print(("%s costs %s: %s pays %s ahead (by mail or trade) before you buy it."):format(What(o),
            MoneyText(o.itemCost), Short(o.customer), MoneyText(due)))
        if o.test then
            Print("|cff888888(test) the practice customer will pay in 3 seconds.|r")
            C_Timer.After(3, function() Safely(Dash.GotPayment, o, due, "(test)") end)
        end
    elseif was then
        Tell(o, "ACC", ("No need to pay ahead anymore - you pay %s when we trade."):format(MoneyText(Dash.Owed(o))),
            nil, "PAID:" .. (o.prepaid or 0))
    end
    Dash.Changed()
end

-- Money a customer paid ahead (by mail, in a trade, or typed in with /dash paid).
function Dash.GotPayment(o, amount, how)
    if not (o and db.orders[o.key] and amount and amount > 0) then return end
    o.prepaid = (o.prepaid or 0) + math.floor(amount)
    o.payAhead = nil
    Dash.CheckPayAhead(o)   -- asks for the rest when it isn't enough
    if o.payAhead then
        Alert(("%s sent %s %s - %s still to come."):format(Short(o.customer), MoneyText(amount), how or "",
            MoneyText(o.payAhead)))
    else
        Tell(o, "ACC", ("Got your %s - thanks! I'm getting your %s now. You pay the other %s when we trade."):format(
            MoneyText(amount), What(o), MoneyText(Dash.Owed(o))), nil, "PAID:" .. o.prepaid)
        Alert(("%s paid %s ahead %s - go get %s."):format(Short(o.customer), MoneyText(o.prepaid), how or "", What(o)))
    end
    Dash.Changed()
    if Dash.Refresh then Dash.Refresh() end
end

-- Money in your mailbox from customers who owe you a payment ahead. A mail counts when its subject has
-- the order number, or when it was sent after you accepted the order. Each mail is counted once.
function Dash.ScanMail()
    if not (GetInboxNumItems and GetInboxHeaderInfo) then return end
    local waiting = OrderList(function(o) return o.status == "ACC" and o.payAhead ~= nil end)
    if #waiting == 0 then return end
    local now = time()
    local seen = db.mailSeen
    for i = #seen, 1, -1 do
        if type(seen[i]) ~= "table" or now - (seen[i].sent or 0) > 31 * 86400 then table.remove(seen, i) end
    end
    local okN, n = pcall(GetInboxNumItems)
    for i = 1, (okN and tonumber(n)) or 0 do
        local ok, _, _, sender, subject, money, cod, daysLeft = pcall(GetInboxHeaderInfo, i)
        money = ok and tonumber(money) or 0
        if money > 0 and (tonumber(cod) or 0) == 0 and type(sender) == "string" then
            local sent = now - (30 - (tonumber(daysLeft) or 30)) * 86400
            local counted = false
            for _, m in ipairs(seen) do
                if m.money == money and SameName(m.sender, sender) and math.abs(m.sent - sent) < 300 then counted = true break end
            end
            if not counted then
                for _, o in ipairs(waiting) do
                    local tagged = type(subject) == "string" and subject:find(o.oid, 1, true) ~= nil
                    if o.payAhead and SameName(o.customer, sender) and (tagged or sent >= (o.accepted or now) - 600) then
                        seen[#seen + 1] = { sender = Short(sender), money = money, sent = sent }
                        Dash.GotPayment(o, money, "by mail")
                        break
                    end
                end
            end
        end
    end
end

-- ---- fee offers ---------------------------------------------------------------------------------

-- A customer offered a different delivery fee. Offers of your fee or more, of a fee you asked for,
-- or of your take-on-their-own amount are taken; the rest wait for Take, Refuse or Counter.
-- quiet: no alert (the new-order alert already says it).
function Dash.OnOffer(o, amount, quiet)
    if not (o and db.orders[o.key] and (IsPending(o) or IsActive(o)) and amount) then return end
    amount = math.max(0, math.floor(amount))
    if not o.fee and o.mapID then
        if not o.plan then Replan(o) end
        Quote(o)
    end
    local fee = o.fee or (Fee(o))
    if not db.haggle.allow then
        Tell(o, "INFO", ("Sorry, my delivery fee is fixed: %s."):format(Dash.FeeText()), nil, "NO:" .. fee)
        return
    end
    -- never charge more than they offered, nor more than your own fee
    local auto = db.haggle.autoAccept or 0
    if amount >= fee then
        o.offer = fee
    elseif o.counter and amount >= o.counter then
        o.offer = o.counter
    elseif auto > 0 and amount >= auto then
        o.offer = amount
    else
        o.offer = nil
    end
    if o.offer then
        Dash.TakeOffer(o)
        return
    end
    o.offer = amount
    if not quiet then
        Alert(("%s offers %s delivery for %s (your fee: %s). Click |cffffd200Offer!|r in the Dash window."):format(
            Short(o.customer), MoneyText(amount), What(o), MoneyText(fee)))
    end
    Dash.Show()
    Dash.Changed()
end

-- Use the offered fee for this order.
function Dash.TakeOffer(o)
    local fee = o and o.offer
    if not (fee and db.orders[o.key]) then return end
    o.offer, o.counter, o.agreedFee = nil, nil, fee
    if o.status == "ACC" then
        o.fee = fee
        o.quote = (o.itemCost or 0) + fee
        if o.awaitingOK then o.awaitingOK.quote = o.awaitingOK.itemCost + fee end
    else
        Quote(o)
    end
    local total = o.itemCost and (" That makes %s%s in all."):format(o.costLive and "" or "about ", MoneyText(o.quote)) or ""
    Tell(o, "INFO", ("Deal: %s delivery for %s.%s"):format(MoneyText(fee), What(o), total), o.quote, "DEAL:" .. fee)
    Print(("you took %s's offer: %s delivery for %s."):format(Short(o.customer), MoneyText(fee), What(o)))
    Dash.Changed()
    if Dash.Refresh then Dash.Refresh() end
end

function Dash.RefuseOffer(o)
    if not (o and o.offer and db.orders[o.key]) then return end
    o.offer = nil
    local fee = o.fee or (Fee(o))
    Tell(o, "INFO", ("Sorry, I can't go lower. The delivery fee for %s stays %s."):format(What(o), MoneyText(fee)),
        nil, "NO:" .. fee)
    Dash.Changed()
    if Dash.Refresh then Dash.Refresh() end
end

-- Ask for a fee between their offer and yours. An offer of this much or more is then taken on its own.
function Dash.CounterOffer(o, amount)
    if not (o and db.orders[o.key] and amount) then return end
    amount = math.max(0, math.floor(amount + 0.5))
    o.offer, o.counter = nil, amount
    Tell(o, "INFO", ("I can do %s delivery for %s.%s"):format(MoneyText(amount), What(o),
        o.hasAddon and "" or " Whisper me ok to take it."), nil, "CT:" .. amount)
    Print(("asked %s for %s delivery."):format(Short(o.customer), MoneyText(amount)))
    if o.test then
        Print("|cff888888(test) the practice customer will take it in 3 seconds.|r")
        C_Timer.After(3, function() Safely(Dash.OnOffer, o, amount) end)
    end
    Dash.Changed()
    if Dash.Refresh then Dash.Refresh() end
end

-- Auction purchases go to the mailbox, so the route can't see them in your bags: count them here.
function Dash.RecordPurchase(itemID, qty, spent)
    if not itemID or qty <= 0 then return end
    local left = qty
    for _, o in ipairs(OrderList(IsActive)) do
        if left <= 0 then break end
        if o.itemID == itemID and not o.ready then
            local missing = o.qty - (o.inBags or 0) - (o.bought or 0)
            local take = math.min(left, math.max(0, missing))
            if take > 0 then
                o.bought = (o.bought or 0) + take
                o.spent = (o.spent or 0) + math.floor(spent * take / qty + 0.5)
                left = left - take
            end
        end
    end
    if left < qty then
        Print(("bought %dx %s for %s. Collect it from your mailbox if it isn't in your bags."):format(qty, ItemName(itemID),
            MoneyText(spent)))
        Dash.Changed()
    end
end

local function ExpireOrders()
    local now = time()
    for _, o in pairs(db.orders) do
        if type(o) == "table" and IsPending(o) and now - (o.created or now) > K.NEW_TIMEOUT then
            Finish(o, "DEC", "Sorry, your order timed out.")
        elseif type(o) == "table" and o.awaitingOK and not o.awaitingOK.nagged and now - (o.awaitingOK.at or now) > K.PRICE_NAG then
            o.awaitingOK.nagged = true
            Print(("%s hasn't answered the new price yet. Wait, send another price, or cancel the order."):format(Short(o.customer)))
        end
    end
end

-- Customers without ForeverDash who are in your group: follow them.
local function TrackGroupCustomers()
    for _, o in pairs(db.orders) do
        if type(o) == "table" and not o.hasAddon and not o.test then
            local unit = GroupUnit(o.customer)
            local spot = unit and UnitSpot(unit)
            if spot then
                o.mapID, o.x, o.y = spot.mapID, spot.x, spot.y
                if o.status == "NEEDLOC" then
                    o.status = "NEW"
                    Alert(("order from %s: %s"):format(Short(o.customer), What(o)))
                end
            end
        end
    end
end

-- ---- route --------------------------------------------------------------------------------------

local function Route()
    Allocate()
    local now = GetTime()
    local me = MySpot()
    stops = {}
    for _, o in ipairs(OrderList()) do
        if (o.status == "NEW" or o.status == "ACC") and not o.ready
            and (not o.plan or now - (o.planAt or 0) > K.PLAN_EVERY) then
            Replan(o)
        end
        if o.status == "NEW" then
            Quote(o)
        elseif o.status == "ACC" then
            o.eta = Trip(o)
            CheckPrice(o)
            Dash.CheckPayAhead(o)
            if o.ready and not o.toldGot then
                o.toldGot = true
                Tell(o, "GOT", ("Got your %s - on my way! ETA %s."):format(What(o), o.eta and TimeText(o.eta) or "unknown"))
            end
            if o.ready then
                stops[#stops + 1] = { kind = "drop", order = o, mapID = o.mapID, x = o.x, y = o.y,
                    name = ("Deliver %s to %s"):format(What(o), Short(o.customer)) }
            elseif o.plan then
                stops[#stops + 1] = { kind = "pick", order = o, mapID = o.plan.mapID, x = o.plan.x, y = o.plan.y,
                    name = PickLabel(o) .. (o.awaitingOK and " (wait for their OK on the price)"
                        or o.payAhead and " (wait for their payment)" or "") }
            end
        end
    end
    nextStop = nil
    local best
    for _, s in ipairs(stops) do
        s.yards = FromMe(s)
        s.secs, s.via = TravelTime(me, s)
        local score = s.secs or (s.yards and Walk(s.yards)) or K.FAR
        if not nextStop or score < best then nextStop, best = s, score end
        if s.kind == "drop" and s.yards and s.yards <= K.NEAR_YARDS and not s.order.toldNear then
            s.order.toldNear = true
            Tell(s.order, "NEAR", ("Your dasher %s is here! Open a trade to pay and get your %s.")
                :format(Me(), What(s.order)))
        end
    end

    -- The whole route for the GPS: the next stop, then always the quickest stop after that. A
    -- customer's spot joins the route once their item is picked up.
    local route = {}
    Dash.route = route
    if not nextStop then return end
    local pool = {}
    for _, s in ipairs(stops) do
        if s ~= nextStop then pool[#pool + 1] = s end
    end
    local function Then(s)
        route[#route + 1] = s
        if s.kind == "pick" and s.order.mapID then
            pool[#pool + 1] = { kind = "drop", order = s.order, mapID = s.order.mapID, x = s.order.x, y = s.order.y,
                future = true, name = ("Deliver %s to %s"):format(What(s.order), Short(s.order.customer)) }
        end
    end
    nextStop.legSecs, nextStop.legVia = nextStop.secs, nextStop.via
    Then(nextStop)
    while #pool > 0 and #route < 10 do
        local from, bestI, bestT, bestVia = route[#route], nil, nil, nil
        for i, s in ipairs(pool) do
            local t, via = TravelTime(from, s)
            t = t or K.FAR
            if not bestI or t < bestT then bestI, bestT, bestVia = i, t, via end
        end
        local s = table.remove(pool, bestI)
        s.legSecs = bestT < K.FAR and bestT or nil
        s.legVia = bestVia
        Then(s)
    end
end

local navKey, navAt = nil, 0
local function Navigate(s, force)
    if not s or not s.mapID then return end
    if UnitOnTaxi and UnitOnTaxi("player") then return end
    local target, label = s, s.name
    if s.via then
        target = ZoneSpot(s.via.from)
        label = ("Flight master: fly to %s"):format(s.via.to.name)
    end
    local key = ("%d:%.2f:%.2f"):format(target.mapID, target.x, target.y)
    if not force and (key == navKey or GetTime() - navAt < 5) then return end
    navKey, navAt = key, GetTime()
    ownPin = { mapID = target.mapID, x = target.x, y = target.y }
    local nav = _G.WaypointUIAPI and _G.WaypointUIAPI.Navigation
    if nav and type(nav.NewUserNavigation) == "function" then
        local ok = pcall(nav.NewUserNavigation, { name = label, mapID = target.mapID, x = target.x * 100,
            y = target.y * 100, suppressAudio = true })
        if ok then return end
    end
    pcall(function()
        if C_Map.CanSetUserWaypointOnMap and not C_Map.CanSetUserWaypointOnMap(target.mapID) then return end
        C_Map.SetUserWaypoint(UiMapPoint.CreateFromCoordinates(target.mapID, target.x, target.y))
        if C_SuperTrack and C_SuperTrack.SetSuperTrackedUserWaypoint then C_SuperTrack.SetSuperTrackedUserWaypoint(true) end
    end)
end

-- ---- pins ---------------------------------------------------------------------------------------

local MASK = "Interface\\CHARACTERFRAME\\TempPortraitAlphaMask"
local worldPins, miniPins, worldDots, miniDots = {}, {}, {}, {}

local function Round(tex, frame)
    if not frame.CreateMaskTexture then return end
    local mask = frame:CreateMaskTexture()
    mask:SetTexture(MASK, "CLAMPTOBLACKADDITIONAL", "CLAMPTOBLACKADDITIONAL")
    mask:SetAllPoints(tex)
    tex:AddMaskTexture(mask)
end

local function NewPin(ring, tooltip)
    local f = CreateFrame("Frame", nil, UIParent)
    f:SetSize(14, 14)
    local back = f:CreateTexture(nil, "BACKGROUND")
    back:SetAllPoints()
    back:SetColorTexture(0, 0, 0, 0.85)
    Round(back, f)
    local front = f:CreateTexture(nil, "ARTWORK")
    front:SetPoint("TOPLEFT", ring, -ring)
    front:SetPoint("BOTTOMRIGHT", -ring, ring)
    Round(front, f)
    f.front = front
    if tooltip then
        f:EnableMouse(true)
        f:SetScript("OnEnter", function(self)
            local m = self.mark
            if not m then return end
            GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
            GameTooltip:SetText("ForeverDash", m.color[1], m.color[2], m.color[3])
            GameTooltip:AddLine(m.label or "", 1, 1, 1, true)
            if m.sub then GameTooltip:AddLine(m.sub, 0.8, 0.8, 0.8, true) end
            local yards = FromMe(m)
            if yards then GameTooltip:AddLine(YardsText(math.floor(yards)), 0.7, 0.7, 0.7) end
            GameTooltip:Show()
        end)
        f:SetScript("OnLeave", function() GameTooltip:Hide() end)
    else
        f:EnableMouse(false)
    end
    f:Hide()
    return f
end

local function Paint(pin, size, color)
    pin:SetSize(size, size)
    pin.front:SetColorTexture(color[1], color[2], color[3], 1)
end

local function BuildMarks()
    local list = {}
    for _, s in ipairs(stops) do
        local isNext = s == nextStop
        list[#list + 1] = { mapID = s.mapID, x = s.x, y = s.y, color = COLORS[s.kind], label = s.name,
            sub = s.kind == "drop" and "Customer" or "Pickup", line = isNext and not s.via, size = isNext and 18 or 13 }
    end
    if nextStop and nextStop.via then
        local from = nextStop.via.from
        list[#list + 1] = { mapID = from.mapID, x = from.x, y = from.y, color = COLORS.flight,
            label = ("Flight master: fly to %s"):format(nextStop.via.to.name), sub = "Then: " .. nextStop.name,
            line = true, size = 16 }
    end
    local mine = db.mine
    if mine and mine.courierSpot then
        list[#list + 1] = { mapID = mine.courierSpot.mapID, x = mine.courierSpot.x, y = mine.courierSpot.y,
            color = COLORS.courier, label = "Your dasher " .. Short(mine.courier), sub = "On the way to you",
            line = true, size = 16 }
    end
    return list
end

local lastX, lastY, lastInst

local function Layout()
    if not (HBD and Pins) then return end
    Pins:RemoveAllWorldMapIcons(REF)
    Pins:RemoveAllMinimapIcons(REF)
    local ok, px, py, pInst = pcall(HBD.GetPlayerWorldPosition, HBD)
    if not ok then px = nil end
    lastX, lastY, lastInst = px, py, pInst
    local showWorld = HBD_PINS_WORLDMAP_SHOW_WORLD or 3
    local dots = 0
    for i, m in ipairs(marks) do
        local wx, wy, wInst = World(m.mapID, m.x, m.y)
        if wx then
            worldPins[i] = worldPins[i] or NewPin(2, true)
            miniPins[i] = miniPins[i] or NewPin(2, true)
            local wp, mp = worldPins[i], miniPins[i]
            wp.mark, mp.mark = m, m
            Paint(wp, m.size, m.color)
            Paint(mp, m.size - 4, m.color)
            if m.line and db.lines and px and pInst == wInst then
                local dx, dy = wx - px, wy - py
                local yards = math.sqrt(dx * dx + dy * dy)
                if yards > K.DOT_SPACING * 2 then
                    local step = math.max(K.DOT_SPACING, yards / K.MAX_DOTS)
                    for k = 1, math.floor(yards / step) - 1 do
                        local f = k * step / yards
                        local x, y = px + dx * f, py + dy * f
                        dots = dots + 1
                        worldDots[dots] = worldDots[dots] or NewPin(1, false)
                        Paint(worldDots[dots], 7, m.color)
                        Pins:AddWorldMapIconWorld(REF, worldDots[dots], wInst, x, y, showWorld)
                        if k * step <= K.MINIMAP_DOT_RANGE then
                            miniDots[dots] = miniDots[dots] or NewPin(1, false)
                            Paint(miniDots[dots], 5, m.color)
                            Pins:AddMinimapIconWorld(REF, miniDots[dots], wInst, x, y, false)
                        end
                    end
                end
            end
            Pins:AddWorldMapIconWorld(REF, wp, wInst, wx, wy, showWorld)
            Pins:AddMinimapIconWorld(REF, mp, wInst, wx, wy, m.line == true)
        end
    end
end

-- ---- vendors, auction house, bank ---------------------------------------------------------------

-- Price, stack size and stock of a merchant slot; extended = costs something other than gold.
local function MerchantInfo(i)
    local price, stack, avail, extended
    if C_MerchantFrame and C_MerchantFrame.GetItemInfo then
        local ok, info = pcall(C_MerchantFrame.GetItemInfo, i)
        if ok and type(info) == "table" then
            price, stack, avail, extended = info.price, info.stackCount, info.numAvailable, info.hasExtendedCost
        end
    end
    if price == nil and GetMerchantItemInfo then
        local ok, _, _, p, s, a = pcall(GetMerchantItemInfo, i)
        if ok then price, stack, avail = p, s, a end
    end
    if GetMerchantItemCostInfo then
        local ok, costs = pcall(GetMerchantItemCostInfo, i)
        if ok and (tonumber(costs) or 0) > 0 then extended = true end
    end
    return price, stack or 1, avail, extended
end

-- What the open merchant sells for gold: item ID -> { index, price, stack, avail }
local function MerchantOffers()
    local offers = {}
    local okCount, n = pcall(GetMerchantNumItems)
    if not okCount or not n then return offers end
    for i = 1, n do
        local okLink, link = pcall(GetMerchantItemLink, i)
        local id = okLink and type(link) == "string" and tonumber(link:match("item:(%d+)")) or nil
        local price, stack, avail, extended = MerchantInfo(i)
        if id and price and price > 0 and not extended and avail ~= 0 and not offers[id] then
            offers[id] = { index = i, price = price, stack = math.max(1, stack or 1), avail = avail }
        end
    end
    return offers
end

local function LearnMerchant()
    local guid = UnitGUID("npc")
    local npcID = type(guid) == "string" and tonumber((select(6, strsplit("-", guid)))) or nil
    local spot = MySpot()
    if not (npcID and spot) then return end
    local items, n = {}, 0
    for id, off in pairs(MerchantOffers()) do
        items[id] = math.max(1, math.floor(off.price / off.stack))
        n = n + 1
    end
    if n == 0 then return end
    db.vendors[npcID] = { name = UnitName("npc") or "Vendor", mapID = spot.mapID, x = spot.x, y = spot.y,
        side = SideOf(UnitFactionGroup("npc")), items = items, at = time() }
end

local function LearnPlace(kind)
    local spot = MySpot()
    if not spot then return end
    local list = db.places[kind]
    for _, s in ipairs(list) do
        if s.mapID == spot.mapID and math.abs(s.x - spot.x) < 0.02 and math.abs(s.y - spot.y) < 0.02 then return end
    end
    if kind == "ah" then
        for _, s in ipairs(SEED_AH) do
            if s[1] == spot.mapID and math.abs(s[2] / 100 - spot.x) < 0.03 and math.abs(s[3] / 100 - spot.y) < 0.03 then return end
        end
    end
    list[#list + 1] = { name = UnitName("npc") or (kind == "ah" and "Auction House" or "Bank"),
        mapID = spot.mapID, x = spot.x, y = spot.y, side = SideOf(UnitFactionGroup("npc")) }
end

-- What your orders still need that the open merchant sells. Orders whose items cost more here than
-- quoted wait until the customer OKs the new price, and orders paid ahead wait for the money
-- (list.held counts them).
function Dash.BuyList()
    local list = { held = 0 }
    if not merchantOpen then return list end
    Allocate()
    local need = {}
    for _, o in ipairs(OrderList(IsActive)) do
        if o.itemID and o.itemID > 0 and not o.ready then
            local cost = CurrentCost(o)
            if o.awaitingOK or o.payAhead or (cost and OverQuote(o, cost)) then
                list.held = list.held + 1
            else
                need[o.itemID] = (need[o.itemID] or 0) + (o.qty - (o.inBags or 0))
            end
        end
    end
    if next(need) == nil then return list end
    local offers = MerchantOffers()
    for id, count in pairs(need) do
        if offers[id] and count > 0 then list[#list + 1] = { id = id, count = count, offer = offers[id] } end
    end
    return list
end

function Dash.BuyHere()
    local list = Dash.BuyList()
    if list.held > 0 then
        Print(("%d order(s) wait for the customer: an OK on a new price (click Price) or money paid ahead."):format(list.held))
    end
    if #list == 0 then
        if list.held == 0 then Print("this vendor doesn't sell anything your orders still need.") end
        return
    end
    for _, e in ipairs(list) do
        local off = e.offer
        if off.stack > 1 then
            Print(("%s is sold in stacks of %d here - buy %d yourself."):format(ItemName(e.id), off.stack, e.count))
        else
            local count = e.count
            if off.avail and off.avail > 0 then count = math.min(count, off.avail) end
            local cost = count * off.price
            if GetMoney() < cost then
                Print(("not enough gold for %dx %s (%s)."):format(count, ItemName(e.id), MoneyText(cost)))
            else
                local most = math.max(1, (GetMerchantItemMaxStack and GetMerchantItemMaxStack(off.index)) or 1)
                local left = count
                while left > 0 do
                    local n = math.min(left, most)
                    BuyMerchantItem(off.index, n)
                    left = left - n
                end
                Print(("bought %dx %s for %s."):format(count, ItemName(e.id), MoneyText(cost)))
            end
        end
    end
    Dash.Changed()
end

function Dash.SearchAH()
    local api = Auctionator and Auctionator.API and Auctionator.API.v1
    if not (api and api.MultiSearchExact) then Print("Auctionator isn't loaded.") return end
    Allocate()
    local names, seen = {}, {}
    for _, o in ipairs(OrderList(IsActive)) do
        if not o.ready then
            local name = ItemName(o.itemID, o.name)
            if name ~= "?" and not name:find("^item #") and not name:find("[;%^\"]") and not seen[name] then
                seen[name] = true
                names[#names + 1] = name
            end
        end
    end
    if #names == 0 then Print("nothing left to buy.") return end
    local ok, err = pcall(api.MultiSearchExact, CALLER, names)
    if not ok then Print("the Auctionator search didn't start: " .. tostring(err)) end
end

-- ---- trade --------------------------------------------------------------------------------------

local function TradePartner()
    local ok, name = pcall(GetUnitName, "NPC", true)
    if ok and type(name) == "string" then return name end
    ok, name = pcall(UnitName, "NPC")
    return ok and name or nil
end

-- What a customer owes in this trade: the money ahead for an order that waits for it, otherwise the rest.
function Dash.TradeOwed(o)
    return o.payAhead or Dash.Owed(o)
end

local function OnTradeShow()
    trade.open, trade.orders, trade.before, trade.money = true, {}, {}, 0
    trade.partner = TradePartner()
    trade.myMoney = GetMoney()
    Allocate()
    for _, o in ipairs(OrderList(IsActive)) do
        if SameName(o.customer, trade.partner) then
            trade.orders[#trade.orders + 1] = o
            if o.itemID and o.itemID > 0 then trade.before[o.itemID] = BagCount(o.itemID) end
            o.loaded = false
        end
    end
    if #trade.orders > 0 then
        local total, ahead = 0, 0
        for _, o in ipairs(trade.orders) do
            if o.payAhead then ahead = ahead + o.payAhead else total = total + Dash.Owed(o) end
        end
        if ahead > 0 and total == 0 then
            Print(("trading with your customer %s. They pay %s ahead for their items in this trade."):format(
                Short(trade.partner), MoneyText(ahead)))
        else
            Print(("trading with your customer %s - click |cffffd200Load trade|r to put the items in. They owe %s."):format(
                Short(trade.partner), MoneyText(total + ahead)))
        end
        Dash.Show()
    end
end

local function OnTradeClosed()
    if not trade.open then return end
    trade.open = false
    local orders, before, money, myMoney = trade.orders, trade.before, trade.money, trade.myMoney
    trade.orders = {}
    if #orders == 0 then return end
    C_Timer.After(2, function()
        Safely(function()
            local gone, delivered = {}, false
            for id, count in pairs(before) do gone[id] = count - BagCount(id) end
            for _, o in ipairs(orders) do
                if db.orders[o.key] and o.itemID and (gone[o.itemID] or 0) >= o.qty then
                    gone[o.itemID] = gone[o.itemID] - o.qty
                    Finish(o, "DONE", "Delivered! Thanks for ordering with ForeverDash.", money)
                    money = 0
                    delivered = true
                end
            end
            -- no items changed hands: money they traded you counts as paid ahead
            local gain = GetMoney() - (myMoney or GetMoney())
            if not delivered and gain > 0 then
                if money > 0 then gain = math.min(gain, money) end
                for _, o in ipairs(orders) do
                    if db.orders[o.key] and o.payAhead then
                        Dash.GotPayment(o, gain, "in a trade")
                        break
                    end
                end
            end
        end)
        Dash.Changed()
    end)
    if Dash.Refresh then Dash.Refresh() end
end

function Dash.LoadTrade()
    if not trade.open or #trade.orders == 0 then Print("open a trade with your customer first.") return end
    if not (C_Container and C_Container.GetContainerItemInfo) then return end
    local free = {}
    for i = 1, 6 do
        if not GetTradePlayerItemLink(i) then free[#free + 1] = i end
    end
    local nextFree = 1
    for _, o in ipairs(trade.orders) do
        if o.itemID and o.itemID > 0 and not o.loaded then
            local need, placed = o.qty, false
            for bag = 0, LAST_BAG do
                for slot = 1, (C_Container.GetContainerNumSlots(bag) or 0) do
                    if need <= 0 then break end
                    local info = C_Container.GetContainerItemInfo(bag, slot)
                    if info and info.itemID == o.itemID and not info.isLocked and not info.isBound then
                        local tradeSlot = free[nextFree]
                        if not tradeSlot then Print("the trade window is full.") return end
                        nextFree = nextFree + 1
                        ClearCursor()
                        local count = info.stackCount or 1
                        if count <= need then
                            C_Container.PickupContainerItem(bag, slot)
                            need = need - count
                        else
                            C_Container.SplitContainerItem(bag, slot, need)
                            need = 0
                        end
                        ClickTradeButton(tradeSlot)
                        placed = true
                    end
                end
            end
            o.loaded = placed
            if need > 0 then Print(("%d short of %s (soulbound items can't be traded)."):format(need, What(o))) end
        end
    end
end

-- ---- customer side ------------------------------------------------------------------------------

local CODE_TEXT = {
    SENT = "sent, waiting for an answer", RCV = "waiting for the dasher to accept",
    ACC = "accepted - your dasher is shopping", GOT = "picked up - on the way", NEAR = "your dasher is here!",
}

-- offer: a delivery fee you'd like to pay instead of the dasher's own (optional)
function Dash.PlaceOrder(courier, itemText, qty, tip, offer)
    if db.mine then Print("you already have an order going (/dash cancel to drop it).") return end
    if type(courier) ~= "string" or courier:find("[%s%d%p]") and not courier:find("%-") then
        Print("that isn't a character name: /dash order Name [item] x5")
        return
    end
    local spot = MySpot()
    if not spot then Print("can't read where you are (the game hides it in instances).") return end
    itemText = Trim(itemText)
    if itemText == "" then Print("what do you want? /dash order Name [item] x5") return end
    local id = ItemIDFrom(itemText)
    local name = id and ItemName(id) or SafeText(Trim(StripLinks(itemText)), 60)
    local oid = tostring(math.random(100000, 999999))
    db.mine = { oid = oid, courier = courier, itemID = id or 0, name = name, qty = qty, tip = tip or 0,
        status = "SENT", sent = time(), lastSent = spot, lastSentAt = time(),
        offer = offer and { amount = offer, at = time() } or nil }
    offline[Short(courier):lower()] = nil
    SendTo(courier, "ORD", oid, id or 0, qty, tip or 0, spot.mapID, Enc(spot.x), Enc(spot.y), id and "" or name,
        PROTOCOL, VERSION, offer or "")
    Print(("order sent to %s: %dx %s%s%s. Waiting for an answer..."):format(Short(courier), qty, name,
        (tip or 0) > 0 and (", tip " .. MoneyText(tip)) or "", offer and (", you offer " .. MoneyText(offer) .. " delivery") or ""))
    Dash.Changed()
end

-- Closes the popups that ask you about your order.
function Dash.HideMyPopups()
    if not StaticPopup_Hide then return end
    StaticPopup_Hide("FOREVERDASH_NEWPRICE")
    StaticPopup_Hide("FOREVERDASH_COUNTER")
    StaticPopup_Hide("FOREVERDASH_MYOFFER")
end

function Dash.CancelMine()
    local mine = db.mine
    if not mine then Print("you have no order going.") return end
    SendTo(mine.courier, "CAN", mine.oid)
    db.mine = nil
    Dash.HideMyPopups()
    Print("order cancelled." .. ((mine.prepaid or 0) > 0 and (" You paid %s ahead - %s should mail it back."):format(
        MoneyText(mine.prepaid), Short(mine.courier)) or ""))
    Dash.Changed()
end

-- Offer your dasher a different delivery fee. They take it, refuse it, or ask for another amount.
function Dash.MakeOffer(amount)
    local mine = db.mine
    if not mine then Print("you have no order going.") return end
    if not amount then Print("type an amount, like 50s or 1g.") return end
    amount = math.min(math.floor(amount), 100000000)
    SendTo(mine.courier, "OFF", mine.oid, amount)
    mine.offer, mine.counter = { amount = amount, at = time() }, nil
    if StaticPopup_Hide then StaticPopup_Hide("FOREVERDASH_COUNTER") end
    Print(("you offered %s %s as the delivery fee. Waiting for their answer..."):format(Short(mine.courier), MoneyText(amount)))
    Dash.Changed()
end

-- Fills in the send-mail form with the money your dasher asked for ahead. You check it and click Send.
function Dash.FillMail()
    local mine = db.mine
    if not (mine and mine.payAhead) then Print("your dasher hasn't asked you to pay ahead.") return end
    if not (MailFrame and MailFrame:IsShown()) then Print("open a mailbox first, then click Fill in mail (or /dash mail).") return end
    local to = mine.courier
    local realm = to:match("%-(.+)$")
    if realm and GetNormalizedRealmName and realm == GetNormalizedRealmName() then to = Short(to) end
    if MailFrameTab_OnClick then pcall(MailFrameTab_OnClick, nil, 2) end
    if SendMailNameEditBox then SendMailNameEditBox:SetText(to) end
    if SendMailSubjectEditBox then SendMailSubjectEditBox:SetText("Dash " .. mine.oid) end
    if SendMailRadioButton_OnClick then pcall(SendMailRadioButton_OnClick, 1) end   -- send money, not C.O.D.
    if MoneyInputFrame_SetCopper and SendMailMoney then pcall(MoneyInputFrame_SetCopper, SendMailMoney, mine.payAhead) end
    if SendMailFrame_Update then pcall(SendMailFrame_Update) end
    Print(("the mail to %s with %s is filled in - check it and click Send."):format(Short(mine.courier), MoneyText(mine.payAhead)))
end

-- Keep your order at the new price your dasher sent.
function Dash.KeepPrice()
    local mine = db.mine
    if not (mine and mine.pendingQuote) then Print("there's no new price to OK.") return end
    SendTo(mine.courier, "QOK", mine.oid)
    mine.quote, mine.pendingQuote = mine.pendingQuote, nil
    if StaticPopup_Hide then StaticPopup_Hide("FOREVERDASH_NEWPRICE") end
    Print(("you kept the order. You'll pay %s when you trade."):format(MoneyText(mine.quote)))
    Dash.Changed()
end

-- The edit box of a popup, on old and new versions of the popup code.
local function PopupEditBox(dialog)
    if not dialog then return nil end
    if dialog.GetEditBox then
        local ok, box = pcall(dialog.GetEditBox, dialog)
        if ok and box then return box end
    end
    return dialog.editBox or dialog.EditBox
end

local function SendPriceFrom(box, data)
    local o = type(data) == "table" and db.orders[data.key]
    local value = box and ParseMoney(box:GetText())
    if not o then return end
    if not value then Print("that isn't an amount. Type it like 2g 89s.") return end
    Dash.SetPrice(o, value)
end

-- The dasher's counter-offer typed into the offer popup.
function Dash.CounterFrom(box, data)
    local o = type(data) == "table" and db.orders[data.key]
    local value = box and ParseMoney(box:GetText())
    if not o then return end
    if not value then Print("type the fee you want, like 75s.") return end
    Dash.CounterOffer(o, value)
end

-- Fills a popup's edit box and puts the cursor in it.
function Dash.FillPopupBox(dialog, text)
    local box = PopupEditBox(dialog)
    if box then
        box:SetText(text or "")
        box:HighlightText()
        box:SetFocus()
    end
end

if StaticPopupDialogs then
    -- the dasher: type what the items really cost
    StaticPopupDialogs.FOREVERDASH_PRICE = {
        text = "What do the items cost?\n%s\n(quoted: %s)",
        button1 = "Send", button2 = CANCEL or "Cancel",
        hasEditBox = true, maxLetters = 24,
        OnShow = function(self, data)
            local box = PopupEditBox(self)
            if box then
                box:SetText(type(data) == "table" and data.suggest or "")
                box:HighlightText()
                box:SetFocus()
            end
        end,
        OnAccept = function(self, data) SendPriceFrom(PopupEditBox(self), data) end,
        EditBoxOnEnterPressed = function(box, data)
            SendPriceFrom(box, data)
            box:GetParent():Hide()
        end,
        EditBoxOnEscapePressed = function(box) box:GetParent():Hide() end,
        timeout = 0, whileDead = true, hideOnEscape = true,
    }
    -- the customer: keep the order at the new price, or cancel it
    StaticPopupDialogs.FOREVERDASH_NEWPRICE = {
        text = "%s",
        button1 = "Keep order", button2 = "Cancel order",
        OnAccept = function() Dash.KeepPrice() end,
        OnCancel = function(_, _, reason) if reason == "clicked" then Dash.CancelMine() end end,
        timeout = 0, whileDead = true, hideOnEscape = false, showAlert = true,
    }
    -- the dasher: a customer offered a different fee (Escape leaves the offer waiting)
    StaticPopupDialogs.FOREVERDASH_OFFER = {
        text = "%s",
        button1 = "Take offer", button2 = "Refuse", button3 = "Counter",
        hasEditBox = true, maxLetters = 24,
        OnShow = function(self, data) Dash.FillPopupBox(self, type(data) == "table" and data.suggest) end,
        OnAccept = function(_, data)
            local o = type(data) == "table" and db.orders[data.key]
            if o then Dash.TakeOffer(o) end
        end,
        OnCancel = function(_, data, reason)
            local o = reason == "clicked" and type(data) == "table" and db.orders[data.key]
            if o then Dash.RefuseOffer(o) end
        end,
        OnAlt = function(self, data) Dash.CounterFrom(PopupEditBox(self), data) end,
        EditBoxOnEnterPressed = function(box, data)
            Dash.CounterFrom(box, data)
            box:GetParent():Hide()
        end,
        EditBoxOnEscapePressed = function(box) box:GetParent():Hide() end,
        timeout = 0, whileDead = true, hideOnEscape = true, noCancelOnEscape = true,
    }
    -- the customer: offer a delivery fee
    StaticPopupDialogs.FOREVERDASH_MYOFFER = {
        text = "%s",
        button1 = "Offer", button2 = CANCEL or "Cancel",
        hasEditBox = true, maxLetters = 24,
        OnShow = function(self) Dash.FillPopupBox(self, "") end,
        OnAccept = function(self)
            local box = PopupEditBox(self)
            Dash.MakeOffer(box and ParseMoney(box:GetText()))
        end,
        EditBoxOnEnterPressed = function(box)
            Dash.MakeOffer(ParseMoney(box:GetText()))
            box:GetParent():Hide()
        end,
        EditBoxOnEscapePressed = function(box) box:GetParent():Hide() end,
        timeout = 0, whileDead = true, hideOnEscape = true,
    }
    -- the customer: the dasher asked for a different fee
    StaticPopupDialogs.FOREVERDASH_COUNTER = {
        text = "%s",
        button1 = "Take it", button2 = "No thanks",
        OnAccept = function()
            local mine = db.mine
            if mine and mine.counter then Dash.MakeOffer(mine.counter) end
        end,
        OnCancel = function(_, _, reason)
            local mine = db.mine
            if reason == "clicked" and mine and mine.counter then
                mine.counter = nil
                Print("you kept the regular fee. You can still make another offer, or cancel the order.")
                Dash.Changed()
            end
        end,
        timeout = 0, whileDead = true, hideOnEscape = false, showAlert = true,
    }
end

-- The dasher: opens the popup for a customer's fee offer.
function Dash.AskOffer(o)
    if not (o and o.offer) then return end
    local fee = o.fee or o.offer
    local mid = math.floor((o.offer + fee) / 200 + 0.5) * 100   -- halfway, in whole silver
    StaticPopup_Show("FOREVERDASH_OFFER", ("%s offers %s delivery for %s.\nYour fee: %s\n\nTake it, refuse it, or type the fee you want and click Counter:")
        :format(Short(o.customer), MoneyText(o.offer), What(o), MoneyText(fee)), nil, { key = o.key, suggest = MoneyText(mid) })
end

-- The customer: opens the popup to offer a delivery fee.
function Dash.AskMyOffer()
    local mine = db.mine
    if not mine then Print("you have no order going.") return end
    StaticPopup_Show("FOREVERDASH_MYOFFER", ("What delivery fee do you offer %s?%s\n(like 50s or 1g)"):format(
        Short(mine.courier), mine.fee and ("\nTheir fee: " .. MoneyText(mine.fee)) or ""))
end

-- Opens the price box for an order, filled in with what the items cost here (if known).
function Dash.AskPrice(o)
    if not (o and o.status == "ACC") then return end
    local suggest = o.nowCost or o.itemCost
    StaticPopup_Show("FOREVERDASH_PRICE", ("%s for %s"):format(What(o), Short(o.customer)),
        o.itemCost and MoneyText(o.itemCost) or "no item price", { key = o.key, suggest = suggest and MoneyText(suggest) or "" })
end

local function CheckAnswer()
    local mine = db.mine
    if not mine then return end
    local now = time()
    if mine.status == "SENT" then
        if now - (mine.sent or 0) > K.UNANSWERED_DROP then
            Print(("%s never answered, so your order was dropped."):format(Short(mine.courier)))
            db.mine = nil
            Dash.Changed()
        elseif not mine.warned and now - (mine.sent or 0) > K.ANSWER_TIMEOUT then
            mine.warned = true
            Print(("no answer from %s yet. They need ForeverDash, must be online and on your faction. Or whisper them: %s [item] x%d with a map pin."):format(
                Short(mine.courier), db.keyword, mine.qty))
        end
    elseif now - (mine.heard or mine.sent or now) > K.SILENT_TIMEOUT then
        Print(("no word from %s in 30 minutes, so your order was dropped."):format(Short(mine.courier)))
        db.mine = nil
        Dash.Changed()
        return
    end
    -- a fee offer nobody answered (an older ForeverDash doesn't know offers)
    if mine.offer and not mine.offer.warned and now - (mine.offer.at or now) > K.OFFER_WAIT then
        mine.offer.warned = true
        Print(("%s hasn't answered your fee offer yet. They may be busy, or their ForeverDash is too old for offers."):format(
            Short(mine.courier)))
    end
end

local findAt = 0
function Dash.Find()
    local sent = false
    if IsInGuild() then sent = SendTo("GUILD", "ASK", VERSION) or sent end
    if IsInRaid() then
        sent = SendTo("RAID", "ASK", VERSION) or sent
    elseif IsInGroup() then
        sent = SendTo("PARTY", "ASK", VERSION) or sent
    end
    if sent then
        findAt = GetTime()
        Print("asking your guild and group who is taking orders...")
    else
        Print("join a guild or a group to look for dashers, or order from someone directly: /dash order Name [item] x5")
    end
end

-- ---- message handling ---------------------------------------------------------------------------

local function ValidOid(v)
    return type(v) == "string" and #v >= 1 and #v <= 16 and v:match("^%w+$") ~= nil
end

local function OnOrderMessage(sender, f)
    if not ValidOid(f[2]) then return end
    NoteVersion(sender, f[11])
    if not db.open then
        SendTo(sender, "ST", f[2], "BUSY", 0, "", Me() .. " isn't taking orders right now.")
        return
    end
    local mapID, x, y = Int(f[6], 1, 100000), Coord(f[7]), Coord(f[8])
    if not (mapID and x and y) then return end
    local itemID = Int(f[3], 0, 9999999) or 0
    local qty = math.min(1000, Int(f[4], 1, 1000000) or 1)
    local tip = Int(f[5], 0, 100000000) or 0
    local name = f[9] ~= nil and f[9] ~= "" and SafeText(f[9], 60) or nil
    if itemID == 0 and not name then return end
    local o, isNew = NewOrder({ customer = sender, oid = f[2], itemID = itemID, name = name,
        qty = qty, tip = tip, mapID = mapID, x = x, y = y, hasAddon = true })
    if not o then
        SendTo(sender, "ST", f[2], "BUSY", 0, "", Me() .. " has too many orders waiting right now. Try again soon.")
        return
    end
    if isNew then
        local offer = Int(f[12], 0, 100000000)
        SendTo(sender, "ST", o.oid, "RCV", 0, "", ("Order received. Waiting for %s to accept."):format(Me()))
        Alert(("new order from %s: %s%s"):format(Short(sender), What(o),
            offer and (", offers " .. MoneyText(offer) .. " delivery") or ""))
        if offer then Dash.OnOffer(o, offer, true) end
        Dash.Show()
    end
    Dash.Changed()
end

local function OnStatus(sender, f)
    local mine = db.mine
    if not mine or mine.oid ~= f[2] or not SameName(sender, mine.courier) then return end
    mine.courier = sender
    mine.heard = time()
    local code, text = f[3], SafeText(f[6], 200)
    local quote, eta = Int(f[4], 0, 10000000000), Int(f[5], 0, 86400)
    if eta then mine.eta, mine.etaAt = eta, GetTime() end
    if code == "PRICE" then
        if quote and quote > (mine.quote or 0) then
            -- more than before: ask
            mine.pendingQuote = quote
            Alert(Short(sender) .. ": " .. text)
            if StaticPopup_Show then
                StaticPopup_Show("FOREVERDASH_NEWPRICE", ("%s: %s\n\nKeep your order at the new price?"):format(Short(sender), text))
            end
            Print("keep it: /dash ok   -   cancel it: /dash cancel")
        else
            if quote then mine.quote = quote end
            Print(Short(sender) .. ": " .. text)
        end
        Dash.Changed()
        return
    end
    -- the delivery fee, fee offers and paying ahead ride along as "TAG:amount"
    local tag, amount = tostring(f[7] or ""):match("^(%u+):(%d+)$")
    amount = Int(amount, 0, 10000000000)
    if amount then
        if tag == "FEE" then
            mine.fee = amount
        elseif tag == "DEAL" or tag == "NO" then
            if tag == "DEAL" and mine.pendingQuote and mine.fee then mine.pendingQuote = mine.pendingQuote - mine.fee + amount end
            mine.fee, mine.offer, mine.counter = amount, nil, nil
        elseif tag == "CT" then
            mine.counter, mine.offer = amount, nil
            if StaticPopup_Show then
                StaticPopup_Show("FOREVERDASH_COUNTER", ("%s: %s\n\nTake %s as the delivery fee?"):format(Short(sender), text,
                    MoneyText(amount)))
            end
        elseif tag == "PAY" then
            mine.payAhead = amount > 0 and amount or nil
        elseif tag == "PAID" then
            mine.payAhead, mine.prepaid = nil, amount
        end
    end
    if code == "INFO" then
        if quote and quote > 0 then mine.quote = quote end
        if tag == "CT" then Alert(Short(sender) .. ": " .. text) else Print(Short(sender) .. ": " .. text) end
        Dash.Changed()
        return
    end
    if quote and quote > 0 then mine.quote = quote end
    if code == "DONE" or code == "DEC" or code == "CAN" or code == "BUSY" then
        Alert(Short(sender) .. ": " .. text)
        db.mine = nil
        Dash.HideMyPopups()
    elseif CODE_TEXT[code] then
        -- a message about paying ahead doesn't move the order back a step
        if not (tag == "PAY" or tag == "PAID") or mine.status == "SENT" or mine.status == "RCV" then mine.status = code end
        if code == "NEAR" or tag == "PAY" then Alert(Short(sender) .. ": " .. text) else Print(Short(sender) .. ": " .. text) end
        if tag == "PAY" and mine.payAhead then
            Print("at a mailbox, click |cffffd200Fill in mail|r in the Dash window (or /dash mail) - or trade the money to your dasher.")
            Dash.Show()
        end
        if code == "GOT" and Dash.GPS and db.gps.auto then Dash.GPS.Show(true) end
    end
    Dash.Changed()
end

local function OnPosition(sender, f)
    local mapID, x, y = Int(f[3], 1, 100000), Coord(f[4]), Coord(f[5])
    if not (mapID and x and y) or not ValidOid(f[2]) then return end
    local mine = db.mine
    if mine and mine.oid == f[2] and SameName(sender, mine.courier) then
        mine.courierSpot = { mapID = mapID, x = x, y = y }
        mine.heard = time()
        local eta = Int(f[6], 0, 86400)
        if eta then mine.eta, mine.etaAt = eta, GetTime() end
        Dash.Changed()
        return
    end
    local o = db.orders[Short(sender):lower() .. "#" .. f[2]]
    if o then
        o.mapID, o.x, o.y = mapID, x, y
        Dash.Changed()
    end
end

local askReplied = {}
local function OnAddonMessage(prefix, msg, channel, sender)
    if prefix ~= PREFIX or type(msg) ~= "string" or type(sender) ~= "string" then return end
    if SameName(sender, Me()) and channel ~= "WHISPER" then return end
    offline[Short(sender):lower()] = nil
    local f = Split(msg)
    local cmd = f[1]
    if cmd == "ORD" then
        OnOrderMessage(sender, f)
    elseif cmd == "POS" then
        OnPosition(sender, f)
    elseif cmd == "ST" then
        OnStatus(sender, f)
    elseif cmd == "CAN" then
        local o = ValidOid(f[2]) and db.orders[Short(sender):lower() .. "#" .. f[2]]
        if o then
            Print(("%s cancelled their order (%s)."):format(Short(sender), What(o)))
            Finish(o, "CAN", nil)
        end
    elseif cmd == "QOK" then
        local o = ValidOid(f[2]) and db.orders[Short(sender):lower() .. "#" .. f[2]]
        if o then Dash.PriceOK(o) end
    elseif cmd == "OFF" then
        local o = ValidOid(f[2]) and db.orders[Short(sender):lower() .. "#" .. f[2]]
        local amount = Int(f[3], 0, 100000000)
        if o and amount then Dash.OnOffer(o, amount) end
    elseif cmd == "ASK" then
        NoteVersion(sender, f[2])
        local key = Short(sender):lower()
        if db.open and GetTime() - (askReplied[key] or -999) > 30 then
            askReplied[key] = GetTime()
            local spot = MySpot()
            local fee = db.fee
            local flat = fee.mode == "flat"
            -- the zone only: where exactly you are is for the customers you deliver to. (An older
            -- ForeverDash reads the first two numbers as per minute + start fee.)
            SendTo(sender, "OPEN", flat and 0 or fee.perMin, flat and fee.flat or fee.base, spot and spot.mapID or "",
                VERSION, fee.mode, fee.flat, db.haggle.allow and 1 or 0)
        end
    elseif cmd == "OPEN" then
        NoteVersion(sender, f[5])
        if GetTime() - findAt > 60 then return end   -- only answers to your own /dash find
        local mapID = Int(f[4], 1, 100000)
        local perMin, base = Int(f[2], 0, 10000000) or 0, Int(f[3], 0, 10000000) or 0
        local flat = f[6] == "flat" and Int(f[7], 0, 100000000)
        local feeText = flat and ("a flat " .. MoneyText(flat))
            or (MoneyText(perMin) .. " per minute of travel" .. (base > 0 and (" + " .. MoneyText(base)) or ""))
        Print(("|cffffd200%s|r is taking orders%s: %s%s. Order: /dash order %s [item] x5"):format(
            Short(sender), mapID and (" in " .. MapName(mapID)) or "", feeText,
            f[8] == "1" and ", open to fee offers" or "", Short(sender)))
    end
end

-- Customers without ForeverDash: "!dash [item] x5 tip 50s" plus a map pin (or be in your group).
local lastWhisperOrder = {}

-- Whispered answers from customers without ForeverDash: "ok" / "cancel" to a new price, and
-- "!dash cancel" at any time. Returns true when the whisper was one of these.
local OK_WORDS = { ok = true, okay = true, yes = true, y = true, sure = true, fine = true, keep = true }
local NO_WORDS = { cancel = true, no = true, n = true, nope = true }
local function OnWhisperAnswer(text, sender)
    local kw = db.keyword:lower()
    local lower = text:lower()
    local keyed = lower:sub(1, #kw) == kw
    if keyed then lower = lower:sub(#kw + 1) end
    -- "offer 50s": a different delivery fee for their order
    local offerText = lower:match("^%s*offer%s+(%d[%w%.%s]*)$")
    if offerText then
        local amount = ParseMoney(offerText)
        for _, o in pairs(db.orders) do
            if type(o) == "table" and SameName(o.customer, sender) and (IsPending(o) or IsActive(o)) and amount then
                Dash.OnOffer(o, math.min(amount, 100000000))
                return true
            end
        end
        if keyed then
            Whisper(sender, ("To offer a fee, order first: %s [item] x5 offer 50s"):format(db.keyword))
            return true
        end
        return false
    end
    local word = lower:match("^%s*(%a+)%s*[%p]*%s*$")
    if not word then return false end
    for _, o in pairs(db.orders) do
        if type(o) == "table" and not o.hasAddon and SameName(o.customer, sender) then
            if o.awaitingOK and OK_WORDS[word] then
                Dash.PriceOK(o)
                return true
            elseif o.counter and OK_WORDS[word] then
                Dash.OnOffer(o, o.counter)
                return true
            elseif NO_WORDS[word] and (o.awaitingOK or (keyed and word == "cancel")) then
                Print(("%s cancelled their order (%s)."):format(Short(sender), What(o)))
                Finish(o, "CAN", "Okay, your order is cancelled.")
                return true
            end
        end
    end
    return false
end

-- A map pin whispered by a customer without ForeverDash: where to bring an order that waits for one,
-- or a new spot for orders that wait for Accept or are under way (they moved). Customers in your group
-- are followed on their own, so their pins are left alone. Returns true when an order took the pin.
function Dash.NewSpot(sender, mapID, x, y)
    local unit = GroupUnit(sender)
    if unit and UnitSpot(unit) then return false end
    local took, moved = false, nil
    for _, o in pairs(db.orders) do
        if type(o) == "table" and not o.hasAddon and not o.test and SameName(o.customer, sender) then
            local waiting = o.status == "NEEDLOC"
            took = true
            o.mapID, o.x, o.y = mapID, x, y
            if waiting then
                o.status = "NEW"
                Alert(("order from %s: %s"):format(Short(sender), What(o)))
            else
                o.toldNear = nil
                moved = moved or o
            end
        end
    end
    if moved then
        local text = ("%s moved: their order (%s) now goes to %s."):format(Short(sender), What(moved), MapName(mapID))
        if moved.status == "ACC" then Alert(text) else Print(text) end
        Tell(moved, "INFO", "Got your new spot. I'll bring your order there.")
    end
    if took then
        Dash.Show()
        Dash.Changed()
    end
    return took
end

local function OnWhisper(text, sender)
    if type(text) ~= "string" or type(sender) ~= "string" then return end
    if OnWhisperAnswer(text, sender) then return end
    local kw = db.keyword:lower()
    local lower = text:lower()
    local pinMap, pinX, pinY = text:match("|Hworldmap:(%d+):(%d+):(%d+)")
    pinMap, pinX, pinY = Int(pinMap, 1, 100000), Coord(pinX), Coord(pinY)
    local after = lower:sub(#kw + 1, #kw + 1)
    local starts = lower:sub(1, #kw) == kw and (after == "" or after:match("[%s|]") ~= nil)
    -- "!dash" with only a map pin is a pin, not a new order
    if starts and pinMap and not text:find("|Hitem:") then
        local rest = text:sub(#kw + 1):gsub("|H.-|h.-|h", ""):gsub("|c%x%x%x%x%x%x%x%x", "")
            :gsub("|cn[^:|]*:", ""):gsub("|r", "")
        if not rest:find("%S") then starts = false end
    end

    -- a map pin: where to bring their order, even after you've stopped taking new ones
    if not starts then
        if pinMap and pinX and pinY then Dash.NewSpot(sender, pinMap, pinX, pinY) end
        return
    end
    if not db.open then return end
    local key = Short(sender):lower()
    if GetTime() - (lastWhisperOrder[key] or -999) < 3 then return end
    lastWhisperOrder[key] = GetTime()

    local rest = text:sub(#kw + 1)
    local itemID = Int(rest:match("|Hitem:(%d+)"), 1, 9999999)
    local plain = rest:gsub("|H.-|h.-|h", " ")
    plain = plain:gsub("|c%x%x%x%x%x%x%x%x", "")
    plain = plain:gsub("|cn[^:|]*:", "")
    plain = plain:gsub("|r", "")
    plain = plain:gsub("|", "")
    local tip = 0
    local tipText = plain:match("%f[%a][Tt][Ii][Pp]%s+(%d[%w%.]*)")
    if tipText then
        tip = math.min(ParseMoney(tipText) or 0, 100000000)
        plain = plain:gsub("%f[%a][Tt][Ii][Pp]%s+%d[%w%.]*", " ")
    end
    -- "offer 50s" (or "fee 50s"): the delivery fee they'd like to pay
    local offer
    for _, word in ipairs({ "[Oo][Ff][Ff][Ee][Rr]", "[Ff][Ee][Ee]" }) do
        local offerText = plain:match("%f[%a]" .. word .. "%s+(%d[%w%.]*)")
        if offerText then
            offer = ParseMoney(offerText)
            offer = offer and math.min(offer, 100000000)
            plain = plain:gsub("%f[%a]" .. word .. "%s+%d[%w%.]*", " ")
        end
    end
    local qty = Int(plain:match("%f[%w][xX](%d+)"), 1, 1000000) or Int(plain:match("(%d+)[xX]%f[%W]"), 1, 1000000)
    plain = plain:gsub("%f[%w][xX]%d+", " ")
    plain = plain:gsub("%d+[xX]%f[%W]", " ")
    local name = SafeText(Trim(plain:gsub("%s+", " ")), 60)
    if not itemID and name ~= "" then itemID = ItemIDFrom(name) end
    if not itemID and name == "" then
        Whisper(sender, ("To order, whisper: %s [item link] x5 (tip 50s) and share a map pin of where you are."):format(db.keyword))
        return
    end
    qty = math.min(1000, qty or 1)

    local spot
    if pinMap and pinX and pinY then
        spot = { mapID = pinMap, x = pinX, y = pinY }
    else
        local unit = GroupUnit(sender)
        spot = unit and UnitSpot(unit)
    end
    local o = NewOrder({ customer = sender, oid = tostring(time()) .. math.random(10, 99), itemID = itemID or 0,
        name = name ~= "" and name or nil, qty = qty, tip = tip, mapID = spot and spot.mapID, x = spot and spot.x,
        y = spot and spot.y, hasAddon = false })
    if not o then
        Whisper(sender, "Sorry, I have too many orders waiting right now. Try again in a few minutes.")
        return
    end
    if o.status == "NEEDLOC" then
        Whisper(sender, ("Got it: %s. Where should I bring it? Ctrl-click your map to drop a pin, then shift-click the pin to whisper it to me (or invite me to your group)."):format(What(o)))
        Print(("order from %s (%s) is waiting for their location."):format(Short(sender), What(o)))
    else
        Whisper(sender, ("Got it: %s. I'll confirm in a moment."):format(What(o)))
        Alert(("new order from %s: %s%s"):format(Short(sender), What(o),
            offer and (", offers " .. MoneyText(offer) .. " delivery") or ""))
    end
    if offer then Dash.OnOffer(o, offer, true) end
    Dash.Show()
    Dash.Changed()
end

local function SendPositions()
    local spot = MySpot()
    if not spot then return end
    local mine = db.mine
    -- the customer's position goes out once the dasher has answered, and not to anyone offline
    if mine and mine.status ~= "SENT" and not IsOffline(mine.courier) then
        local moved = (Between(spot, mine.lastSent) or 999) > 10 or time() - (mine.lastSentAt or 0) > 30
        if moved then
            SendTo(mine.courier, "POS", mine.oid, spot.mapID, Enc(spot.x), Enc(spot.y), "")
            mine.lastSent, mine.lastSentAt = spot, time()
        end
    end
    for _, o in ipairs(OrderList(IsActive)) do
        if o.hasAddon and not o.test and not IsOffline(o.customer) then
            SendTo(o.customer, "POS", o.oid, spot.mapID, Enc(spot.x), Enc(spot.y), o.eta and math.floor(o.eta) or "")
        end
    end
end

-- "No player named X is currently playing": stop sending to X until they message us again.
local notFoundPattern
local function OnSystemMessage(text)
    if type(text) ~= "string" then return end
    if not notFoundPattern then
        local fmt = ERR_CHAT_PLAYER_NOT_FOUND_S or "No player named '%s' is currently playing."
        -- escape every magic character (the % of %s too), then turn the escaped %%s into a capture
        local escaped = fmt:gsub("([%%%(%)%.%+%-%*%?%[%]%^%$])", "%%%1")
        notFoundPattern = "^" .. escaped:gsub("%%%%s", "(.+)") .. "$"
    end
    local name = text:match(notFoundPattern)
    if not name then return end
    local key = Short(name):lower()
    if offline[key] then return end
    offline[key] = true
    local mine = db.mine
    if mine and SameName(mine.courier, name) then
        Print(("%s isn't online, so your order was dropped."):format(Short(name)))
        db.mine = nil
        Dash.Changed()
    end
    for _, o in ipairs(OrderList(IsActive)) do
        if SameName(o.customer, name) then
            Print(("your customer %s is offline. Their order stays until you cancel it."):format(Short(name)))
            break
        end
    end
end

-- ---- advertising --------------------------------------------------------------------------------

local DEFAULT_AD = "[ForeverDash] Delivery service open! I bring items from vendors or the AH to you for "
    .. "{fee} + the item's cost. Whisper me: {keyword} [item] x5 with a map pin. "
    .. "Have ForeverDash? /dash order {name} [item]"

local function AdText()
    local text = db.adText or DEFAULT_AD
    -- {fee} is "1s per minute of travel" or "a flat 1g" (ad texts from 1.0.0 said "{fee} per minute of travel")
    text = text:gsub("{fee} per minute of travel", "{fee}")
    text = text:gsub("{fee}", Literal(Dash.FeeText(true)))
    text = text:gsub("{keyword}", Literal(db.keyword))
    text = text:gsub("{name}", Literal(Me()))
    if #text > 255 then text = text:sub(1, 255) end
    return text
end

-- Where an ad can go: the chat channels you are in, then Say, Yell and Guild.
local function AdTargets()
    local list = {}
    local ok, values = pcall(function() return { GetChannelList() } end)
    if ok and type(values) == "table" then
        local i = 1
        while values[i] ~= nil do
            local id, name, disabled = values[i], values[i + 1], values[i + 2]
            local step = type(disabled) == "boolean" and 3 or 2
            if type(id) == "number" and type(name) == "string" and disabled ~= true then
                list[#list + 1] = { kind = "CHANNEL", name = name, id = id, label = id .. ". " .. name }
            end
            i = i + step
        end
    end
    list[#list + 1] = { kind = "SAY", name = "SAY", label = "Say" }
    list[#list + 1] = { kind = "YELL", name = "YELL", label = "Yell" }
    if IsInGuild() then list[#list + 1] = { kind = "GUILD", name = "GUILD", label = "Guild" } end
    return list
end

local AD_PREFERRED = { "services", "lookingforgroup", "trade", "general", "world" }

local function CurrentAdTarget()
    local list = AdTargets()
    for _, t in ipairs(list) do
        if t.name == db.adTarget then return t, list end
    end
    for _, want in ipairs(AD_PREFERRED) do
        for _, t in ipairs(list) do
            if t.kind == "CHANNEL" and t.name:lower():find(want, 1, true) then return t, list end
        end
    end
    for _, t in ipairs(list) do
        if t.kind == "SAY" then return t, list end
    end
end

function Dash.NextAdTarget()
    local current, list = CurrentAdTarget()
    local index = 1
    for i, t in ipairs(list) do
        if t == current then index = i end
    end
    db.adTarget = list[index % #list + 1].name
    Dash.Refresh()
end

-- Posts the ad. Only ever called from a button click or a typed /dash ad (the game requires a key
-- or mouse press for channel messages anyway), and at most once a minute.
local lastAd = 0
function Dash.Advertise()
    if not db.open then Print("start taking orders first (/dash on), so people who answer the ad get a reply.") return end
    local wait = K.AD_COOLDOWN - (GetTime() - lastAd)
    if lastAd > 0 and wait > 0 then
        Print(("wait %d more seconds before advertising again."):format(math.ceil(wait)))
        return
    end
    local target = CurrentAdTarget()
    local ok, err
    if target.kind == "CHANNEL" then
        ok, err = pcall(SendChat, AdText(), "CHANNEL", nil, target.id)
    else
        ok, err = pcall(SendChat, AdText(), target.kind)
    end
    if ok then
        lastAd = GetTime()
    else
        Print("the ad couldn't be sent: " .. tostring(err))
    end
    Dash.Refresh()
end

-- ---- window -------------------------------------------------------------------------------------

local function Button(parent, text, w, onClick)
    local b = CreateFrame("Button", nil, parent, "UIPanelButtonTemplate")
    b:SetSize(w, 20)
    b:SetText(text)
    b:SetScript("OnClick", onClick)
    return b
end

local function BuildUI()
    if UI.frame then return end
    local f = CreateFrame("Frame", "ForeverDashFrame", UIParent, BackdropTemplateMixin and "BackdropTemplate" or nil)
    f:SetSize(560, 450)
    if db.pos then
        f:SetPoint(db.pos[1], UIParent, db.pos[2], db.pos[3], db.pos[4])
    else
        f:SetPoint("CENTER", 300, 60)
    end
    f:SetFrameStrata("MEDIUM")
    f:SetClampedToScreen(true)
    f:SetMovable(true)
    f:EnableMouse(true)
    f:RegisterForDrag("LeftButton")
    f:SetScript("OnDragStart", f.StartMoving)
    f:SetScript("OnDragStop", function(self)
        self:StopMovingOrSizing()
        local p, _, rp, x, y = self:GetPoint()
        db.pos = { p, rp, x, y }
    end)
    if f.SetBackdrop then
        f:SetBackdrop({ bgFile = "Interface\\Tooltips\\UI-Tooltip-Background",
            edgeFile = "Interface\\Tooltips\\UI-Tooltip-Border", tile = true, tileSize = 16, edgeSize = 16,
            insets = { left = 4, right = 4, top = 4, bottom = 4 } })
        f:SetBackdropColor(0.05, 0.05, 0.08, 0.94)
    end
    f:Hide()
    tinsert(UISpecialFrames, "ForeverDashFrame")
    f:SetScript("OnShow", function() Dash.Refresh() end)

    local title = f:CreateFontString(nil, "OVERLAY", "GameFontNormalLarge")
    title:SetPoint("TOPLEFT", 14, -12)
    title:SetText("|cffff6a00Forever|rDash |cff888888" .. VERSION .. "|r")

    local close = CreateFrame("Button", nil, f, "UIPanelCloseButton")
    close:SetPoint("TOPRIGHT", -2, -2)

    UI.open = Button(f, "", 170, function() Dash.SetOpen(not db.open) end)
    UI.open:SetPoint("TOPRIGHT", -34, -10)
    UI.settings = Button(f, "Settings", 80, function() if Dash.Settings then Dash.Settings.Toggle() end end)
    UI.settings:SetPoint("RIGHT", UI.open, "LEFT", -6, 0)

    UI.fee = f:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
    UI.fee:SetPoint("TOPLEFT", 14, -40)
    UI.fee:SetWidth(262)
    UI.fee:SetJustifyH("LEFT")
    UI.fee:SetWordWrap(false)

    UI.ad = Button(f, "Advertise", 96, function() Dash.Advertise() end)
    UI.ad:SetPoint("TOPRIGHT", -14, -34)
    UI.ad:SetScript("OnEnter", function(self)
        GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
        GameTooltip:SetText("Advertise your delivery service")
        GameTooltip:AddLine(AdText(), 1, 1, 1, true)
        GameTooltip:AddLine("Change it in Settings, or with /dash adtext <text> ({fee}, {keyword}, {name} are filled in)", 0.7, 0.7, 0.7, true)
        GameTooltip:Show()
    end)
    UI.ad:SetScript("OnLeave", function() GameTooltip:Hide() end)
    UI.adTarget = Button(f, "", 160, function() Dash.NextAdTarget() end)
    UI.adTarget:SetPoint("RIGHT", UI.ad, "LEFT", -6, 0)

    UI.next = f:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
    UI.next:SetPoint("TOPLEFT", 14, -62)
    UI.next:SetWidth(532)
    UI.next:SetJustifyH("LEFT")

    UI.go = Button(f, "Go there", 80, function() if nextStop then Navigate(nextStop, true) end end)
    UI.go:SetPoint("TOPLEFT", 14, -104)
    UI.buy = Button(f, "Buy for orders", 110, function() Dash.BuyHere() end)
    UI.buy:SetPoint("LEFT", UI.go, "RIGHT", 6, 0)
    UI.ah = Button(f, "Search AH", 90, function() Dash.SearchAH() end)
    UI.ah:SetPoint("LEFT", UI.buy, "RIGHT", 6, 0)
    UI.trade = Button(f, "Load trade", 90, function() Dash.LoadTrade() end)
    UI.trade:SetPoint("LEFT", UI.ah, "RIGHT", 6, 0)
    UI.gps = Button(f, "GPS", 70, function() if Dash.GPS then Dash.GPS.Toggle() end end)
    UI.gps:SetPoint("LEFT", UI.trade, "RIGHT", 6, 0)

    UI.tradeText = f:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    UI.tradeText:SetPoint("TOPLEFT", 14, -130)
    UI.tradeText:SetWidth(532)
    UI.tradeText:SetJustifyH("LEFT")

    UI.header = f:CreateFontString(nil, "OVERLAY", "GameFontNormal")
    UI.header:SetPoint("TOPLEFT", 14, -148)
    UI.header:SetText("Orders")

    UI.rows = {}
    for i = 1, K.MAX_ROWS do
        local r = CreateFrame("Frame", nil, f)
        r:SetSize(532, 36)
        r:SetPoint("TOPLEFT", 14, -166 - (i - 1) * 38)
        r.text = r:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
        r.text:SetPoint("LEFT")
        r.text:SetWidth(318)
        r.text:SetJustifyH("LEFT")
        r.b3 = Button(r, "Price", 64, nil)
        r.b3:SetPoint("RIGHT", -140, 0)
        r.b3:SetScript("OnEnter", function(self)
            GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
            GameTooltip:SetText(self.tipTitle or "")
            GameTooltip:AddLine(self.tipText or "", 1, 1, 1, true)
            GameTooltip:Show()
        end)
        r.b3:SetScript("OnLeave", function() GameTooltip:Hide() end)
        r.b1 = Button(r, "", 66, nil)
        r.b1:SetPoint("RIGHT", -70, 0)
        r.b2 = Button(r, "", 66, nil)
        r.b2:SetPoint("RIGHT", 0, 0)
        r:Hide()
        UI.rows[i] = r
    end

    UI.mine = f:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    UI.mine:SetPoint("BOTTOMLEFT", 14, 14)
    UI.mine:SetWidth(326)
    UI.mine:SetJustifyH("LEFT")
    -- your own order's buttons, laid out from the right edge in Refresh (only the ones that apply show)
    UI.cancelMine = Button(f, "Cancel order", 96, function() Dash.CancelMine() end)
    UI.keepMine = Button(f, "Keep order", 90, function() Dash.KeepPrice() end)
    UI.offerMine = Button(f, "Offer fee", 80, function() Dash.AskMyOffer() end)
    UI.mailMine = Button(f, "Fill in mail", 90, function() Dash.FillMail() end)
    UI.myButtons = { UI.cancelMine, UI.keepMine, UI.offerMine, UI.mailMine }

    UI.frame = f
end

local function OrderLine(o)
    local who = "|cffffd200" .. Short(o.customer) .. "|r" .. (o.test and " |cff888888(test)|r" or "")
    local state
    if o.status == "NEW" then
        state = "|cff00ff00new|r"
    elseif o.status == "NEEDLOC" then
        state = "|cffaaaaaawaiting for their map pin|r"
    elseif o.ready then
        state = "|cffff9a1aready to deliver|r"
    else
        state = ("|cffc080ffto get|r %d/%d"):format(o.inBags or 0, o.qty)
    end
    local yards = FromMe(o)
    local where = o.mapID and (MapName(o.mapID) .. ", " .. YardsText(yards and math.floor(yards))) or ""
    local money = ""
    if o.quote then
        money = ("quote %s"):format(MoneyText(o.quote))
        if o.status == "NEW" and o.minutes then money = money .. (" (~%d min)"):format(o.minutes) end
    end
    if o.status == "ACC" and o.eta then money = money .. "  ETA " .. TimeText(o.eta) end
    if (o.tip or 0) > 0 then money = money .. " + tip " .. MoneyText(o.tip) end
    local text = ("%s  %s  - %s\n|cffaaaaaa%s   %s|r"):format(who, What(o), state, where, money)
    -- the third line: a fee offer, a price waiting for an OK, money to be paid ahead, money paid and
    -- spent, or what the items cost here
    if o.offer then
        text = text .. ("\n|cffffd200offers %s delivery (your fee %s) - click Offer!|r"):format(MoneyText(o.offer),
            MoneyText(o.fee or 0))
    elseif o.awaitingOK then
        text = text .. ("\n|cffffd200new price %s sent - waiting for their OK|r"):format(MoneyText(o.awaitingOK.quote))
    elseif o.payAhead then
        text = text .. ("\n|cffffd200waiting for %s paid ahead (mail or trade) - don't buy yet|r"):format(MoneyText(o.payAhead))
    elseif (o.spent or 0) > 0 or (o.prepaid or 0) > 0 then
        local parts = {}
        if (o.prepaid or 0) > 0 then parts[#parts + 1] = "paid " .. MoneyText(o.prepaid) .. " ahead" end
        if (o.spent or 0) > 0 then parts[#parts + 1] = "spent " .. MoneyText(o.spent) .. " on the items" end
        text = text .. "\n|cff66dd66" .. table.concat(parts, ", ") .. "|r"
    elseif o.status == "ACC" and o.nowCost and not o.ready then
        local over = OverQuote(o, o.nowCost)
        text = text .. ("\n%sitems cost %s here (quoted %s)%s|r"):format(over and "|cffff4040" or "|cff66dd66",
            MoneyText(o.nowCost), o.itemCost and MoneyText(o.itemCost) or "nothing",
            o.nowEnough == false and ", not enough for sale" or "")
    end
    return text
end

function Dash.Refresh()
    if not (UI.frame and UI.frame:IsShown()) then return end
    UI.open:SetText(db.open and "|cff00ff00Taking orders|r" or "|cffff4040Not taking orders|r")
    local fee = db.fee
    local feeText
    if fee.mode == "flat" then
        feeText = "Fee " .. MoneyText(fee.flat) .. " flat"
    else
        feeText = ("Fee %s%s/min%s"):format(fee.base > 0 and (MoneyText(fee.base) .. " + ") or "", MoneyText(fee.perMin),
            fee.cap > 0 and (" (max " .. MoneyText(fee.cap) .. ")") or "")
    end
    if db.haggle.allow then feeText = feeText .. ", offers OK" end
    if (db.payAhead or 0) > 0 then feeText = feeText .. ", prepay " .. MoneyText(db.payAhead) .. "+" end
    UI.fee:SetText(feeText)

    local target = CurrentAdTarget()
    UI.adTarget:SetText("Post in: " .. (target and target.label or "?"))
    local wait = lastAd > 0 and math.ceil(K.AD_COOLDOWN - (GetTime() - lastAd)) or 0
    UI.ad:SetText(wait > 0 and ("Advertise (%d)"):format(wait) or "Advertise")
    UI.ad:SetEnabled(db.open and wait <= 0)

    if nextStop then
        local zone = ""
        local here = MySpot()
        if not here or here.mapID ~= nextStop.mapID then zone = " (" .. MapName(nextStop.mapID) .. ")" end
        local color = nextStop.kind == "drop" and "|cffff9a1a" or "|cffc080ff"
        local text = ("Next stop: %s%s|r%s - %s, ~%s"):format(color, nextStop.name, zone,
            YardsText(nextStop.yards and math.floor(nextStop.yards)), TimeText(nextStop.secs))
        if nextStop.via then
            text = text .. ("\n|cffffffffTake the flight path: %s to %s|r"):format(nextStop.via.from.name, nextStop.via.to.name)
        end
        UI.next:SetText(text)
    else
        UI.next:SetText(#OrderList(IsActive) > 0 and "Next stop: unknown - place a map pin and type /dash pickup"
            or "|cffaaaaaaNo deliveries in progress.|r")
    end
    local api = Auctionator and Auctionator.API and Auctionator.API.v1
    UI.go:SetEnabled(nextStop ~= nil)
    UI.buy:SetEnabled(merchantOpen and #Dash.BuyList() > 0)
    UI.ah:SetEnabled(ahOpen and api ~= nil and #OrderList(function(o) return IsActive(o) and not o.ready end) > 0)
    UI.trade:SetEnabled(trade.open and #trade.orders > 0)

    if trade.open and #trade.orders > 0 then
        local owed = 0
        for _, o in ipairs(trade.orders) do owed = owed + Dash.TradeOwed(o) end
        local ok, offered = pcall(GetTargetTradeMoney)
        offered = ok and tonumber(offered) or 0
        local mark = offered >= owed and "|cff00ff00paid|r" or "|cffff4040not yet|r"
        UI.tradeText:SetText(("Trade with %s: they put in %s of %s - %s"):format(Short(trade.partner),
            MoneyText(offered), MoneyText(owed), mark))
    else
        UI.tradeText:SetText("")
    end

    local list = OrderList()
    table.sort(list, function(a, b)
        local an, bn = a.status ~= "ACC", b.status ~= "ACC"
        if an ~= bn then return an end
        return (a.created or 0) < (b.created or 0)
    end)
    UI.header:SetText(#list > K.MAX_ROWS and ("Orders (%d, showing %d)"):format(#list, K.MAX_ROWS) or "Orders")
    for i, r in ipairs(UI.rows) do
        local o = list[i]
        if o then
            r.text:SetText(OrderLine(o))
            r.b1:Show()
            r.b2:Show()
            if o.offer then
                r.b3:SetText("|cffffd200Offer!|r")
                r.b3:SetScript("OnClick", function() Dash.AskOffer(o) end)
                r.b3.tipTitle = "Fee offer"
                r.b3.tipText = ("%s offers %s delivery instead of %s. Take it, refuse it, or ask for another amount."):format(
                    Short(o.customer), MoneyText(o.offer), MoneyText(o.fee or 0))
                r.b3:Show()
            elseif o.status == "ACC" and not o.ready then
                local over = o.nowCost and not o.awaitingOK and OverQuote(o, o.nowCost)
                r.b3:SetText(over and "|cffff4040Price!|r" or "Price")
                r.b3:SetScript("OnClick", function() Dash.AskPrice(o) end)
                r.b3.tipTitle = "Change the price"
                r.b3.tipText = "Type what the items really cost. A higher price asks the customer to OK it first; a lower one just tells them."
                r.b3:Show()
            else
                r.b3:Hide()
            end
            if o.status == "NEW" then
                r.b1:SetText("Accept")
                r.b1:SetScript("OnClick", function() Dash.Accept(o); Dash.Refresh() end)
                r.b2:SetText("Decline")
                r.b2:SetScript("OnClick", function() Dash.Decline(o) end)
            elseif o.status == "NEEDLOC" then
                r.b1:Hide()
                r.b2:SetText("Decline")
                r.b2:SetScript("OnClick", function() Dash.Decline(o) end)
            else
                if (not o.itemID or o.itemID <= 0) and not o.gotIt then
                    r.b1:SetText("Got it")
                    r.b1:SetScript("OnClick", function() Dash.GotIt(o); Dash.Refresh() end)
                else
                    r.b1:SetText("Delivered")
                    r.b1:SetScript("OnClick", function() Dash.Delivered(o) end)
                end
                r.b2:SetText("Cancel")
                r.b2:SetScript("OnClick", function() Dash.CancelOrder(o) end)
            end
            r:Show()
        else
            r:Hide()
        end
    end

    local mine = db.mine
    if mine then
        local parts = { ("Your order: %dx %s from %s - %s"):format(mine.qty, ItemName(mine.itemID, mine.name),
            Short(mine.courier), CODE_TEXT[mine.status] or mine.status) }
        if mine.pendingQuote then
            parts[#parts + 1] = ("|cffffd200new price %s (was %s) - keep the order?|r"):format(MoneyText(mine.pendingQuote),
                MoneyText(mine.quote or 0))
        elseif mine.quote then
            parts[#parts + 1] = "cost " .. MoneyText(mine.quote)
                .. (mine.fee and (" (" .. MoneyText(mine.fee) .. " delivery)") or "")
        end
        if mine.payAhead then
            parts[#parts + 1] = ("|cffffd200pay %s ahead: mail it to %s or trade it|r"):format(MoneyText(mine.payAhead),
                Short(mine.courier))
        elseif (mine.prepaid or 0) > 0 then
            parts[#parts + 1] = "paid " .. MoneyText(mine.prepaid) .. " ahead"
        end
        if mine.offer then
            parts[#parts + 1] = "you offered " .. MoneyText(mine.offer.amount) .. " delivery"
        elseif mine.counter then
            parts[#parts + 1] = ("|cffffd200they ask %s delivery|r"):format(MoneyText(mine.counter))
        end
        if mine.eta and mine.etaAt then parts[#parts + 1] = "ETA " .. TimeText(mine.eta - (GetTime() - mine.etaAt)) end
        local d = mine.courierSpot and FromMe(mine.courierSpot)
        if d then parts[#parts + 1] = "dasher " .. YardsText(math.floor(d)) .. " away" end
        UI.mine:SetText(table.concat(parts, "  -  "))
        UI.cancelMine:Show()
        UI.keepMine:SetShown(mine.pendingQuote ~= nil)
        UI.offerMine:SetShown(mine.status ~= "SENT" and not mine.pendingQuote)
        UI.mailMine:SetShown(mine.payAhead ~= nil)
    else
        UI.mine:SetText("|cffaaaaaaWant something brought to you? /dash order Name [item] x5  -  /dash find|r")
        for _, b in ipairs(UI.myButtons) do b:Hide() end
    end
    -- the shown buttons line up from the right edge; your order's text gets the room left of them
    local right = -14
    for _, b in ipairs(UI.myButtons) do
        if b:IsShown() then
            b:ClearAllPoints()
            b:SetPoint("BOTTOMRIGHT", right, 12)
            right = right - b:GetWidth() - 6
        end
    end
    UI.mine:SetWidth(560 - 14 + right - 8)
end

function Dash.Show()
    if not db then return end
    BuildUI()
    UI.frame:Show()
    Dash.Refresh()
end

function Dash.Toggle()
    if not db then return end
    BuildUI()
    if UI.frame:IsShown() then UI.frame:Hide() else Dash.Show() end
end

function Dash.SetOpen(on)
    db.open = on and true or false
    Print(db.open and ("you are |cff00ff00taking orders|r. People can /dash order %s, or whisper you %s [item] x5. Click Advertise to tell a channel."):format(Me(), db.keyword)
        or "you are |cffff4040not taking orders|r (orders you accepted stay).")
    Dash.Refresh()
end

-- ---- test order and manual pickup ---------------------------------------------------------------

function Dash.Test(rest)
    local spot = UserPinSpot() or MySpot()
    if not spot then Print("can't read your position here.") return end
    rest = rest or ""
    -- "offer 50s": the practice customer offers that delivery fee
    local offerText = rest:match("[Oo][Ff][Ff][Ee][Rr]%s+(%d[%w%.%s]*)$")
    local offer = offerText and ParseMoney(offerText)
    rest = rest:gsub("[Oo][Ff][Ff][Ee][Rr]%s+%d[%w%.%s]*$", "")
    local qty = Int(rest:match("[xX](%d+)"), 1, 1000) or 2
    local what = Trim((rest:gsub("[xX]%d+", "")))
    local id = ItemIDFrom(what) or 159
    local o = NewOrder({ customer = "Test Customer", oid = tostring(time()), itemID = id, qty = qty, tip = 0,
        mapID = spot.mapID, x = spot.x, y = spot.y, hasAddon = false, test = true })
    Print("test order added. Its delivery spot is your map pin (or where you stand). Accept it in the window to see the route.")
    if o and offer then Dash.OnOffer(o, offer) end
    Dash.Show()
    Dash.Changed()
end

-- Use your map pin as the place to get the next item (for things no known vendor sells).
function Dash.ManualPickup()
    local spot = UserPinSpot()
    if not spot then
        Print("place your own map pin where the item can be had first (Ctrl-click the map).")
        return
    end
    local target = nextStop and nextStop.kind == "pick" and nextStop.order or nil
    if not target then
        for _, o in ipairs(OrderList(IsActive)) do
            if not o.ready then target = o break end
        end
    end
    if not target then Print("no order is waiting for its item.") return end
    target.manual = { kind = "manual", name = "your pin", mapID = spot.mapID, x = spot.x, y = spot.y }
    target.plan = target.manual
    Print(("the pickup for %s is now your map pin."):format(What(target)))
    Dash.Changed()
end

-- ---- for GPS.lua --------------------------------------------------------------------------------

-- What the GPS window needs from this file (it has its own file, so this one stays under Lua's limits).
Dash.lib = {
    World = World, FromMe = FromMe, MySpot = MySpot, MapName = MapName, YardsText = YardsText,
    TimeText = TimeText, NewPin = NewPin, Paint = Paint, COLORS = COLORS, K = K, Print = Print, Short = Short,
    NextStop = function() return nextStop end, HBD = function() return HBD end,
    -- for Settings.lua
    MoneyText = MoneyText, ParseMoney = ParseMoney, AdText = AdText, DEFAULT_AD = DEFAULT_AD,
    Redraw = function() dirty = true end,
}

-- ---- driver -------------------------------------------------------------------------------------

local driver = CreateFrame("Frame")
local acc, routeAcc, commAcc = 0, 0, 0
local marksKey

-- A text fingerprint of the pins, so they are only redrawn when something on them changed.
local function MarksKey(list)
    local parts = {}
    for i, m in ipairs(list) do
        parts[i] = ("%s:%.3f:%.3f:%s:%s:%s"):format(tostring(m.mapID), m.x or 0, m.y or 0,
            tostring(m.line), tostring(m.size), tostring(m.label))
    end
    return table.concat(parts, "|")
end

local function RouteTick()
    SampleSpeed()
    TrackGroupCustomers()
    ExpireOrders()
    Route()
    if db.nav and nextStop then Navigate(nextStop) end
    marks = BuildMarks()
    local key = MarksKey(marks)
    if key ~= marksKey then
        marksKey = key
        dirty = true
    end
    CheckAnswer()
    Dash.Refresh()
end

local function OnUpdate(_, delta)
    acc = acc + delta
    if acc < K.TICK then return end
    local step = acc
    acc = 0
    routeAcc, commAcc = routeAcc + step, commAcc + step
    if HBD then
        local ok, px, py, inst = pcall(HBD.GetPlayerWorldPosition, HBD)
        if ok and px and lastX and inst == lastInst then
            if math.sqrt((px - lastX) ^ 2 + (py - lastY) ^ 2) >= K.MOVE_REDRAW then dirty = true end
        elseif ok and (px ~= lastX or inst ~= lastInst) then
            dirty = true
        end
    end
    if needRoute or routeAcc >= K.ROUTE_EVERY then
        needRoute, routeAcc = false, 0
        Safely(RouteTick)
    end
    if commAcc >= K.COMM_EVERY then
        commAcc = 0
        Safely(SendPositions)
    end
    if dirty then
        dirty = false
        Safely(Layout)
    end
end

local function MinimapButton()
    if not LibStub then return end
    local ldb = LibStub("LibDataBroker-1.1", true)
    local icon = LibStub("LibDBIcon-1.0", true)
    if not (ldb and icon) then return end
    local obj = ldb:NewDataObject("ForeverDash", {
        type = "launcher", text = "ForeverDash", icon = "Interface\\Icons\\Ability_Rogue_Sprint",
        OnClick = function(_, button)
            if button == "RightButton" then Dash.SetOpen(not db.open) else Dash.Toggle() end
        end,
        OnTooltipShow = function(tt)
            tt:AddLine("|cffff6a00Forever|rDash")
            tt:AddLine(db.open and "Taking orders" or "Not taking orders", 1, 1, 1)
            tt:AddLine("Left-click: window   Right-click: start/stop taking orders", 0.7, 0.7, 0.7)
        end,
    })
    if obj then icon:Register("ForeverDash", obj, db.minimap) end
end

-- Auction purchases of commodities (ore, herbs...): which item, how many, and what it cost.
local pendingBuy
local function HookAuctionHouse()
    local ah = C_AuctionHouse
    if not (ah and ah.ConfirmCommodityPurchase and hooksecurefunc) then return end
    hooksecurefunc(ah, "ConfirmCommodityPurchase", function(itemID, quantity)
        pendingBuy = { itemID = tonumber(itemID), qty = tonumber(quantity) or 0, money = GetMoney() }
    end)
end

local function OnCommodityBought()
    local p = pendingBuy
    pendingBuy = nil
    if not (p and p.itemID) then return end
    C_Timer.After(1, function()
        Safely(function() Dash.RecordPurchase(p.itemID, p.qty, math.max(0, p.money - GetMoney())) end)
    end)
end

driver:RegisterEvent("ADDON_LOADED")
driver:RegisterEvent("PLAYER_LOGIN")
driver:RegisterEvent("CHAT_MSG_ADDON")
driver:RegisterEvent("CHAT_MSG_WHISPER")
driver:RegisterEvent("CHAT_MSG_SYSTEM")
driver:RegisterEvent("MERCHANT_SHOW")
driver:RegisterEvent("MERCHANT_CLOSED")
driver:RegisterEvent("AUCTION_HOUSE_SHOW")
driver:RegisterEvent("AUCTION_HOUSE_CLOSED")
driver:RegisterEvent("BANKFRAME_OPENED")
driver:RegisterEvent("TAXIMAP_OPENED")
driver:RegisterEvent("BAG_UPDATE_DELAYED")
driver:RegisterEvent("TRADE_SHOW")
driver:RegisterEvent("TRADE_CLOSED")
driver:RegisterEvent("TRADE_MONEY_CHANGED")
driver:RegisterEvent("TRADE_ACCEPT_UPDATE")
driver:RegisterEvent("GET_ITEM_INFO_RECEIVED")
driver:RegisterEvent("MAIL_SHOW")
driver:RegisterEvent("MAIL_INBOX_UPDATE")
-- auction house events of the modern auction house (pcall: an unknown event name is an error)
for _, name in ipairs({ "COMMODITY_SEARCH_RESULTS_UPDATED", "ITEM_SEARCH_RESULTS_UPDATED",
    "AUCTION_HOUSE_BROWSE_RESULTS_UPDATED", "AUCTION_HOUSE_BROWSE_RESULTS_ADDED",
    "COMMODITY_PURCHASE_SUCCEEDED", "COMMODITY_PURCHASE_FAILED" }) do
    pcall(driver.RegisterEvent, driver, name)
end
driver:SetScript("OnEvent", function(_, event, ...)
    local a1, a2, a3, a4 = ...
    if event == "ADDON_LOADED" then
        if a1 == ADDON then
            ForeverDashDB = ForeverDashDB or {}
            db = ForeverDashDB
            -- (a pre-release copy charged by distance: its fee settings are replaced)
            if type(db.fee) == "table" and db.fee.per100 ~= nil then db.fee = nil end
            CopyDefaults(DEFAULTS, db)
            db.schema = db.schema or SCHEMA
            Dash.db = db
        end
        return
    end
    if not db then return end
    if event == "PLAYER_LOGIN" then
        if LibStub then
            HBD = LibStub("HereBeDragons-2.0", true)
            Pins = LibStub("HereBeDragons-Pins-2.0", true)
        end
        if not (HBD and Pins) then
            Print("the HereBeDragons map library didn't load, so there are no pins or distances. Try reinstalling ForeverDash.")
        end
        pcall(MinimapButton)
        pcall(HookAuctionHouse)
        driver:SetScript("OnUpdate", OnUpdate)
    elseif event == "CHAT_MSG_ADDON" then
        Safely(OnAddonMessage, a1, a2, a3, a4)
    elseif event == "CHAT_MSG_WHISPER" then
        Safely(OnWhisper, a1, a2)
    elseif event == "CHAT_MSG_SYSTEM" then
        Safely(OnSystemMessage, a1)
    elseif event == "MERCHANT_SHOW" then
        merchantOpen = true
        C_Timer.After(0.3, function()
            Safely(function()
                merchantOffers = merchantOpen and MerchantOffers() or nil
                LearnMerchant()
                if merchantOpen and #Dash.BuyList() > 0 then
                    Print("this vendor sells what your orders need - click |cffffd200Buy for orders|r.")
                    Dash.Show()
                end
            end)
            Dash.Changed()
        end)
    elseif event == "MERCHANT_CLOSED" then
        merchantOpen, merchantOffers = false, nil
        Dash.Changed()
    elseif event == "COMMODITY_SEARCH_RESULTS_UPDATED" then
        Safely(ReadCommodityResults, a1)
    elseif event == "ITEM_SEARCH_RESULTS_UPDATED" then
        Safely(ReadItemResults, a1)
    elseif event == "AUCTION_HOUSE_BROWSE_RESULTS_UPDATED" or event == "AUCTION_HOUSE_BROWSE_RESULTS_ADDED" then
        Safely(ReadBrowseResults)
    elseif event == "COMMODITY_PURCHASE_SUCCEEDED" then
        Safely(OnCommodityBought)
    elseif event == "COMMODITY_PURCHASE_FAILED" then
        pendingBuy = nil
    elseif event == "AUCTION_HOUSE_SHOW" then
        ahOpen = true
        Safely(LearnPlace, "ah")
        if #OrderList(function(o) return IsActive(o) and not o.ready end) > 0 then
            Print("click |cffffd200Search AH|r to look up what your orders need.")
            Dash.Show()
        end
        Dash.Changed()
    elseif event == "AUCTION_HOUSE_CLOSED" then
        ahOpen = false
        Dash.Changed()
    elseif event == "BANKFRAME_OPENED" then
        Safely(LearnPlace, "bank")
    elseif event == "TAXIMAP_OPENED" then
        C_Timer.After(0.2, function() Safely(LearnFlights) end)
    elseif event == "BAG_UPDATE_DELAYED" or event == "GET_ITEM_INFO_RECEIVED" then
        Dash.Changed()
    elseif event == "MAIL_SHOW" then
        local mine = db.mine
        if mine and mine.payAhead then
            Print(("%s is waiting for %s ahead - click |cffffd200Fill in mail|r in the Dash window (or /dash mail)."):format(
                Short(mine.courier), MoneyText(mine.payAhead)))
            Dash.Show()
        end
    elseif event == "MAIL_INBOX_UPDATE" then
        Safely(Dash.ScanMail)
    elseif event == "TRADE_SHOW" then
        Safely(OnTradeShow)
    elseif event == "TRADE_CLOSED" then
        Safely(OnTradeClosed)
    elseif event == "TRADE_MONEY_CHANGED" or event == "TRADE_ACCEPT_UPDATE" then
        if trade.open then
            local ok, money = pcall(GetTargetTradeMoney)
            trade.money = ok and tonumber(money) or trade.money
            Safely(Dash.Refresh)
        end
    end
end)

-- ---- /dash --------------------------------------------------------------------------------------

local function OnOff(v) return v and "|cff00ff00on|r" or "|cffff4040off|r" end

local function Help()
    Print(("ForeverDash %s - /dash settings opens the settings window"):format(VERSION))
    Print("|cffffd200Dasher|r: /dash (window), /dash on or off (take orders), /dash ad (advertise in the channel picked in the window),")
    Print("   /dash fee 1s [start fee] [max] (per minute of travel), /dash fee flat 1g (the same fee for every order),")
    Print("   /dash offers on or off (customers may offer a fee), /dash payahead 5g (items this dear are paid first; 0 = never),")
    Print("   /dash paid Name [amount] (mark money paid ahead), /dash pickup (your map pin is where to get the next item),")
    Print("   /dash price Name 2g 89s (send a customer the real item cost), /dash history, /dash test [item] x3 offer 50s (practice order),")
    Print("   /dash adtext <text> or reset, /dash gps (route map), /dash gps auto on or off (pop up on its own), /dash gps reset")
    Print("|cffffd200Customer|r: /dash order Name [item] x5 tip 50s offer 50s, /dash offer 50s (offer a delivery fee),")
    Print("   /dash ok (keep your order at a new price), /dash mail (fill in the mail to pay ahead), /dash cancel, /dash find")
    Print(("Settings: /dash nav %s (steer the map arrow), /dash flights %s (count flight paths), /dash lines %s, /dash replies %s (whisper customers without the addon), /dash keyword %s")
        :format(OnOff(db.nav), OnOff(db.flights), OnOff(db.lines), OnOff(db.replies), db.keyword))
end

SLASH_FOREVERDASH1 = "/dash"
SLASH_FOREVERDASH2 = "/foreverdash"
SlashCmdList.FOREVERDASH = function(msg)
    if not db then return end
    local cmd, rest = (msg or ""):match("^%s*(%S*)%s*(.-)%s*$")
    cmd = (cmd or ""):lower()
    rest = rest or ""
    local function Toggle(current)
        local v = rest:lower()
        if v == "on" then return true elseif v == "off" then return false end
        return not current
    end
    if cmd == "" then
        Dash.Toggle()
    elseif cmd == "on" or cmd == "open" then
        Dash.SetOpen(true)
    elseif cmd == "off" or cmd == "close" then
        Dash.SetOpen(false)
    elseif cmd == "order" then
        local courier, what = rest:match("^(%S+)%s+(.+)$")
        if not courier then Print("/dash order Name [item] x5 tip 50s offer 50s") return end
        -- "tip 50s" and "offer 50s" at the end, in either order
        local tip, offer = 0, nil
        for _ = 1, 2 do
            local tipText = what:match("%s[Tt][Ii][Pp]%s+(%d[%w%.%s]*)$")
            if tipText then
                tip = math.min(ParseMoney(tipText) or 0, 100000000)
                what = what:gsub("%s[Tt][Ii][Pp]%s+%d[%w%.%s]*$", "")
            end
            local offerText = what:match("%s[Oo][Ff][Ff][Ee][Rr]%s+(%d[%w%.%s]*)$")
            if offerText then
                offer = ParseMoney(offerText)
                offer = offer and math.min(offer, 100000000)
                what = what:gsub("%s[Oo][Ff][Ff][Ee][Rr]%s+%d[%w%.%s]*$", "")
            end
        end
        local qty = Int(what:match("%s[xX](%d+)%s*$"), 1, 1000000) or Int(what:match("%s(%d+)[xX]?%s*$"), 1, 1000000)
        if qty then what = what:gsub("%s[xX]?%d+[xX]?%s*$", "") end
        Dash.PlaceOrder(courier, what, math.min(1000, qty or 1), tip, offer)
    elseif cmd == "cancel" then
        Dash.CancelMine()
    elseif cmd == "ok" or cmd == "keep" then
        Dash.KeepPrice()
    elseif cmd == "offer" then
        if rest == "" then Dash.AskMyOffer() else Dash.MakeOffer(ParseMoney(rest)) end
    elseif cmd == "mail" then
        Dash.FillMail()
    elseif cmd == "settings" or cmd == "options" or cmd == "config" then
        if Dash.Settings then Dash.Settings.Toggle() end
    elseif cmd == "paid" then
        local who, amount = rest:match("^(%S+)%s*(.*)$")
        local target
        for _, o in ipairs(OrderList(IsActive)) do
            if who and SameName(o.customer, who) and not target then target = o end
        end
        local value = amount ~= "" and ParseMoney(amount) or (target and target.payAhead)
        if not target then
            Print("/dash paid Name [amount] - Name must have an order you accepted.")
        elseif not value or value <= 0 then
            Print("how much did they pay? /dash paid Name 5g")
        else
            Dash.GotPayment(target, value, "(marked by hand)")
        end
    elseif cmd == "offers" or cmd == "haggle" then
        db.haggle.allow = Toggle(db.haggle.allow)
        Print("customers may offer a different fee: " .. OnOff(db.haggle.allow))
        Dash.Refresh()
    elseif cmd == "payahead" or cmd == "prepay" then
        local value = ParseMoney(rest)
        if rest ~= "" and value then db.payAhead = value end
        Print((db.payAhead or 0) > 0 and ("items costing %s or more are paid for ahead, by mail or trade."):format(MoneyText(db.payAhead))
            or "customers never pay ahead (/dash payahead 5g turns it on).")
        Dash.Changed()
        Dash.Refresh()
    elseif cmd == "price" then
        local who, amount = rest:match("^(%S+)%s*(.*)$")
        local target
        for _, o in ipairs(OrderList(IsActive)) do
            if who and SameName(o.customer, who) and not target then target = o end
        end
        if not target then
            Print("/dash price Name 2g 89s - Name must have an order you accepted.")
        elseif amount == "" then
            Dash.AskPrice(target)
        elseif not ParseMoney(amount) then
            Print("that isn't an amount. Type it like 2g 89s.")
        else
            Dash.SetPrice(target, ParseMoney(amount))
        end
    elseif cmd == "find" then
        Dash.Find()
    elseif cmd == "ad" or cmd == "advertise" then
        Dash.Advertise()
    elseif cmd == "adtext" then
        if rest == "" or rest:lower() == "reset" then
            db.adText = nil
            Print("ad text reset: " .. AdText())
        else
            db.adText = rest
            Print("ad text: " .. AdText())
        end
    elseif cmd == "fee" then
        local flatText = rest:lower():match("^flat%s*(.*)$")
        if flatText then
            -- /dash fee flat 1g: the same fee for every order
            local flat = ParseMoney(flatText)
            if flat then db.fee.flat = flat end
            db.fee.mode = "flat"
        elseif rest ~= "" then
            -- /dash fee 1s [start fee] [max]: per minute of travel
            local a, b, c = rest:match("^(%S*)%s*(%S*)%s*(%S*)")
            local perMin, base, cap = ParseMoney(a), ParseMoney(b), ParseMoney(c)
            if perMin then db.fee.perMin = perMin end
            if base then db.fee.base = base end
            if cap then db.fee.cap = cap end
            db.fee.mode = "time"
        end
        Print("delivery fee: " .. Dash.FeeText() .. ".")
        Dash.Changed()
        Dash.Refresh()
    elseif cmd == "gps" then
        local v = rest:lower()
        if v == "auto on" or v == "auto off" or v == "auto" then
            db.gps.auto = (v == "auto on") or (v == "auto" and not db.gps.auto)
            Print("the GPS pops up on its own " .. OnOff(db.gps.auto))
        elseif v == "reset" then
            db.gps.pos, db.gps.w, db.gps.h = nil, 300, 360
            if Dash.GPS then Dash.GPS.ResetLayout() end
            Print("the GPS window is back in its first place and size.")
        elseif Dash.GPS then
            Dash.GPS.Toggle()
        end
    elseif cmd == "pickup" then
        Dash.ManualPickup()
    elseif cmd == "nav" then
        db.nav = Toggle(db.nav)
        Print("steering the map arrow " .. OnOff(db.nav))
    elseif cmd == "flights" then
        db.flights = Toggle(db.flights)
        Print("counting flight paths " .. OnOff(db.flights))
        Dash.Changed()
    elseif cmd == "lines" then
        db.lines = Toggle(db.lines)
        dirty = true
        Print("dotted lines " .. OnOff(db.lines))
    elseif cmd == "replies" then
        db.replies = Toggle(db.replies)
        Print("whisper replies " .. OnOff(db.replies))
    elseif cmd == "keyword" then
        local kw = rest:lower()
        if #kw < 3 or kw:find("%s") then
            Print("the keyword needs 3 or more characters and no spaces, like !dash")
        else
            db.keyword = kw
            Print("whispered orders start with " .. db.keyword)
        end
    elseif cmd == "test" then
        Dash.Test(rest)
    elseif cmd == "history" then
        local total = 0
        for _, h in ipairs(db.history) do total = total + (h.paid or 0) end
        Print(("%d recent deliveries, %s collected in trades."):format(#db.history, MoneyText(total)))
        for i = 1, math.min(10, #db.history) do
            local h = db.history[i]
            local note = (h.paid or 0) > 0 and (" - " .. MoneyText(h.paid)) or ""
            if (h.refund or 0) > 0 then note = (" - |cffffd200cancelled: mail back the %s they paid ahead|r"):format(MoneyText(h.refund)) end
            Print(("  %s  %dx %s for %s%s"):format(date("%m/%d %H:%M", h.at), h.qty, h.item, h.customer, note))
        end
    elseif cmd == "debug" then
        db.debug = not db.debug
        Print("debug " .. OnOff(db.debug))
    else
        Help()
    end
end
