-- ForeverDash GPS: a map window that follows you and draws your whole delivery route, with a turn
-- arrow, the distance to the next stop and the time left, like a car's GPS.
--
-- It draws the route ForeverDash.lua plans (ForeverDash.route), using the helpers in ForeverDash.lib.
-- Customers waiting for a delivery see their dasher coming instead.

local Dash = _G.ForeverDash
if not (Dash and Dash.lib) then return end
local L = Dash.lib

local GPS = {}
Dash.GPS = GPS

local TICK = 0.05                    -- seconds between redraws while the window is open
local SLOW_TICK = 0.5                -- seconds between looks at the route and the zoom
local MIN_PPY, MAX_PPY = 0.03, 2.0   -- zoom, in pixels per yard
local ZOOM_STEP = 1.25
local ARRIVE_YARDS = 15
local AUTO_HIDE = 8                  -- seconds an automatically opened GPS stays with nothing to show
local HEADER, FOOTER = 104, 26

local ROUTE = { 0.25, 0.65, 1.00, 1 }      -- the leg you are on
local LATER = { 0.55, 0.70, 0.90, 0.75 }   -- legs after it
local FLY = { 1.00, 1.00, 1.00, 0.95 }     -- flight paths (dashed)
local OUTLINE = { 0, 0, 0, 0.75 }

local f, view, canvas, arrowFrame, playerArrow, autoButton
local tiles, linePool, markerPool, arrowLines = {}, {}, {}, {}
local usedLines = 0
local state = { segs = {}, marks = {}, live = {} }
local acc, slowAcc = 0, 0
local reported = false

local function DB() return Dash.db and Dash.db.gps end
local function HBD() return L.HBD() end

local function Safely(fn, ...)
    local ok, err = pcall(fn, ...)
    if not ok and not reported then
        reported = true
        L.Print("|cffff4040the GPS hit an error|r (please report it): " .. tostring(err))
    end
end

local function Clamp(ppy)
    return math.max(MIN_PPY, math.min(MAX_PPY, ppy))
end

-- Zoom levels snap to steps, so small changes don't redraw the map.
local function Snap(ppy)
    local n = math.floor(math.log(Clamp(ppy)) / math.log(ZOOM_STEP) + 0.5)
    return Clamp(ZOOM_STEP ^ n)
end

-- ---- the map ------------------------------------------------------------------------------------

-- The map to draw: the one you're on, or its parent when that one has no art or size.
local lastBest, lastDisplay
local function DisplayMap()
    local hbd = HBD()
    local ok, mapID = pcall(C_Map.GetBestMapForUnit, "player")
    if not (ok and mapID and hbd) then return nil end
    if mapID == lastBest then return lastDisplay end
    lastBest, lastDisplay = mapID, nil
    for _ = 1, 4 do
        local w = hbd:GetZoneSize(mapID)
        local okL, layers = pcall(C_Map.GetMapArtLayers, mapID)
        if w and w > 0 and okL and type(layers) == "table" and layers[1] then
            lastDisplay = mapID
            return mapID
        end
        local okI, info = pcall(C_Map.GetMapInfo, mapID)
        mapID = okI and type(info) == "table" and info.parentMapID
        if not mapID or mapID == 0 then return nil end
    end
end

-- Lay the map's art tiles out at this zoom.
local function BuildMap(mapID, ppy)
    local w, h = HBD():GetZoneSize(mapID)
    state.mapID, state.ppy = mapID, ppy
    state.cw, state.ch = w * ppy, h * ppy
    local _, _, inst = L.World(mapID, 0.5, 0.5)
    state.inst = inst
    state.dirty = true
    canvas:SetSize(math.max(1, state.cw), math.max(1, state.ch))
    for _, t in ipairs(tiles) do t:Hide() end
    local okL, layers = pcall(C_Map.GetMapArtLayers, mapID)
    local layer = okL and type(layers) == "table" and layers[1]
    local okT, textures = pcall(C_Map.GetMapArtLayerTextures, mapID, 1)
    if not (layer and okT and type(textures) == "table") then return end
    local cols = math.ceil(layer.layerWidth / layer.tileWidth)
    local rows = math.ceil(layer.layerHeight / layer.tileHeight)
    local k = state.cw / layer.layerWidth
    local i = 0
    for row = 1, rows do
        for col = 1, cols do
            local file = textures[(row - 1) * cols + col]
            if file then
                i = i + 1
                local t = tiles[i] or canvas:CreateTexture(nil, "BACKGROUND", nil, 1)
                tiles[i] = t
                t:SetTexture(file, nil, nil, "TRILINEAR")
                t:SetSize(layer.tileWidth * k, layer.tileHeight * k)
                t:ClearAllPoints()
                t:SetPoint("TOPLEFT", canvas, "TOPLEFT", (col - 1) * layer.tileWidth * k, -(row - 1) * layer.tileHeight * k)
                t:Show()
            end
        end
    end
end

-- A world point -> pixels on the map canvas (nil when it's on another continent).
local function ToCanvas(wx, wy, inst)
    if not wx or inst ~= state.inst then return nil end
    local hbd = HBD()
    local ok, zx, zy = pcall(hbd.GetZoneCoordinatesFromWorld, hbd, wx, wy, state.mapID, true)
    if not (ok and zx and zy) then return nil end
    return zx * state.cw, zy * state.ch
end

-- A route stop, a flight master or a spot -> { world x, world y, instance }
local function PointOf(s)
    if not s then return nil end
    if s.wx then return { s.wx, s.wy, s.inst } end
    local wx, wy, inst = L.World(s.mapID, s.x, s.y)
    if wx then return { wx, wy, inst } end
end

-- ---- the route ----------------------------------------------------------------------------------

local function Courier()
    local mine = Dash.db and Dash.db.mine
    return mine and mine.courierSpot and mine
end

-- A text fingerprint of the route, so it's only redrawn when it changes.
local function RouteKey()
    local parts = { tostring(state.mapID), tostring(state.ppy) }
    for _, s in ipairs(Dash.route or {}) do
        local via = s.legVia
        parts[#parts + 1] = ("%s:%s:%.3f:%.3f:%s"):format(s.kind, tostring(s.mapID), s.x or 0, s.y or 0,
            via and (tostring(via.from.id) .. ">" .. tostring(via.to.id)) or "")
    end
    local mine = Courier()
    if mine and #(Dash.route or {}) == 0 then
        parts[#parts + 1] = ("c%s:%.3f:%.3f"):format(tostring(mine.courierSpot.mapID), mine.courierSpot.x, mine.courierSpot.y)
    end
    return table.concat(parts, ";")
end

-- The route as line segments ({ from, to, style }, "player" = you) and numbered stop markers.
local function BuildRoute()
    local segs, marks = {}, {}
    local prev = "player"
    for i, s in ipairs(Dash.route or {}) do
        local style = i == 1 and "now" or "later"
        local via = s.legVia
        if via then
            local a, b = PointOf(via.from), PointOf(via.to)
            if a and b then
                segs[#segs + 1] = { prev, a, style }
                segs[#segs + 1] = { a, b, "fly" }
                marks[#marks + 1] = { point = a, spot = via.from, kind = "flight",
                    label = "Flight master: fly to " .. tostring(via.to.name), sub = "Take the flight path" }
                prev = b
            end
        end
        local target = PointOf(s)
        if target then
            segs[#segs + 1] = { prev, target, style }
            marks[#marks + 1] = { point = target, spot = s, kind = s.kind, n = i, label = s.name, future = s.future,
                sub = ("Stop %d%s"):format(i, s.future and " (once you have the item)" or "") }
            prev = target
        end
    end
    local mine = Courier()
    if #segs == 0 and mine then
        local c = PointOf(mine.courierSpot)
        if c then
            segs[#segs + 1] = { c, "player", "now" }
            marks[#marks + 1] = { point = c, spot = mine.courierSpot, kind = "courier",
                label = "Your dasher " .. L.Short(mine.courier), sub = "On the way to you" }
        end
    end
    state.segs, state.marks = segs, marks
    state.dirty = true
end

local function NewLine(color, thickness, sub)
    usedLines = usedLines + 1
    local l = linePool[usedLines]
    if not l then
        l = canvas:CreateLine()
        linePool[usedLines] = l
    end
    l:SetDrawLayer("ARTWORK", sub)
    l:SetColorTexture(color[1], color[2], color[3], color[4] or 1)
    l:SetThickness(thickness)
    l:Show()
    return l
end

local function Place(l, ax, ay, bx, by)
    l:SetStartPoint("TOPLEFT", canvas, ax, -ay)
    l:SetEndPoint("TOPLEFT", canvas, bx, -by)
end

local function DrawRoute(px, py)
    for i = 1, usedLines do linePool[i]:Hide() end
    usedLines = 0
    state.live = {}
    for _, seg in ipairs(state.segs) do
        local a, b, style = seg[1], seg[2], seg[3]
        local ax, ay, bx, by
        if a == "player" then ax, ay = px, py elseif a then ax, ay = ToCanvas(a[1], a[2], a[3]) end
        if b == "player" then bx, by = px, py elseif b then bx, by = ToCanvas(b[1], b[2], b[3]) end
        if ax and bx then
            if style == "fly" then
                local dx, dy = bx - ax, by - ay
                local len = math.sqrt(dx * dx + dy * dy)
                if len >= 1 then
                    local step = math.max(16, len / 60)
                    for k = 0, math.floor(len / step) - 1 do
                        local t1, t2 = k * step / len, math.min(1, (k + 0.6) * step / len)
                        Place(NewLine(FLY, 3, 4), ax + dx * t1, ay + dy * t1, ax + dx * t2, ay + dy * t2)
                    end
                end
            else
                local now = style == "now"
                local width = now and 6 or 4
                local o = NewLine(OUTLINE, width + 4, 1)
                local c = NewLine(now and ROUTE or LATER, width, now and 3 or 2)
                Place(o, ax, ay, bx, by)
                Place(c, ax, ay, bx, by)
                if a == "player" or b == "player" then
                    state.live[#state.live + 1] = { o, c, start = (a == "player") }
                end
            end
        end
    end
end

local function DrawMarkers()
    for _, m in ipairs(markerPool) do m:Hide() end
    for i, mk in ipairs(state.marks) do
        local x, y = ToCanvas(mk.point[1], mk.point[2], mk.point[3])
        if x then
            local m = markerPool[i]
            if not m then
                m = L.NewPin(2, true)
                m:SetParent(canvas)
                m.num = m:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
                m.num:SetPoint("CENTER", 0, 0)
                markerPool[i] = m
            end
            m:SetFrameLevel(canvas:GetFrameLevel() + 5)
            local color = L.COLORS[mk.kind] or L.COLORS.drop
            L.Paint(m, mk.n == 1 and 22 or 18, color)
            m:SetAlpha(mk.future and 0.6 or 1)
            m.num:SetText(mk.n and tostring(mk.n) or "")
            m.mark = { color = color, label = mk.label, sub = mk.sub,
                mapID = mk.spot and mk.spot.mapID, x = mk.spot and mk.spot.x, y = mk.spot and mk.spot.y }
            m:ClearAllPoints()
            m:SetPoint("CENTER", canvas, "TOPLEFT", x, -y)
            m:Show()
        end
    end
end

-- Lines that start or end at you follow you every frame.
local function MoveLive(px, py)
    for _, live in ipairs(state.live) do
        for i = 1, 2 do
            if live.start then
                live[i]:SetStartPoint("TOPLEFT", canvas, px, -py)
            else
                live[i]:SetEndPoint("TOPLEFT", canvas, px, -py)
            end
        end
    end
end

-- ---- directions ---------------------------------------------------------------------------------

-- The arrow, drawn with lines pointing up: tail to tip, then the two sides of the head.
local ARROW = { { 0, -22, 0, 24 }, { 0, 24, -15, 8 }, { 0, 24, 15, 8 } }

local function PointArrow(angle, color)
    local c, s = math.cos(angle), math.sin(angle)
    for i, seg in ipairs(ARROW) do
        local x1, y1 = seg[1] * c - seg[2] * s, seg[1] * s + seg[2] * c
        local x2, y2 = seg[3] * c - seg[4] * s, seg[3] * s + seg[4] * c
        for _, l in ipairs(arrowLines[i]) do
            l:SetStartPoint("CENTER", arrowFrame, x1, y1)
            l:SetEndPoint("CENTER", arrowFrame, x2, y2)
        end
        arrowLines[i][2]:SetColorTexture(color[1], color[2], color[3], 1)
    end
    arrowFrame:Show()
end

-- Angle to turn, counterclockwise (left) positive -> words and a color.
local function TurnText(rel)
    local deg = math.deg(rel)
    local side = deg > 0 and "left" or "right"
    deg = math.abs(deg)
    if deg < 20 then return "Straight ahead", { 0.3, 1, 0.4 } end
    if deg < 55 then return "Bear " .. side, { 0.7, 1, 0.3 } end
    if deg < 125 then return "Turn " .. side, { 1, 0.85, 0.2 } end
    return "Turn around", { 1, 0.45, 0.2 }
end

local function Say(dist, turn, what, after)
    f.dist:SetText(dist or "")
    f.turn:SetText(turn or "")
    f.what:SetText(what or "")
    f.after:SetText(after or "")
end

-- The first place to walk to: the next stop, or the flight master when you fly there.
local function FirstTarget()
    local first = (Dash.route or {})[1]
    if first then
        if first.legVia and not (UnitOnTaxi and UnitOnTaxi("player")) then
            return PointOf(first.legVia.from), ("Go to the flight master and fly to %s"):format(tostring(first.legVia.to.name)),
                first
        end
        return PointOf(first), first.name, first
    end
    local mine = Courier()
    if mine then
        return PointOf(mine.courierSpot), ("Your dasher %s is on the way"):format(L.Short(mine.courier)), nil
    end
end

local function UpdateHeader(px, py, facing, wx, wy, inst)
    local target, label, first = FirstTarget()
    local second = (Dash.route or {})[2]
    local after = second and ("Then: " .. second.name) or ""
    if first and first.legVia and UnitOnTaxi and UnitOnTaxi("player") then
        after = ("Flying to %s"):format(tostring(first.legVia.to.name))
    end
    if not target then
        arrowFrame:Hide()
        Say("", "No route", "Accept an order and its route shows up here.", "")
        return
    end
    if target[3] ~= inst then
        arrowFrame:Hide()
        Say("Far", "On another continent", label, after)
        return
    end
    local yards = math.sqrt((target[1] - wx) ^ 2 + (target[2] - wy) ^ 2)
    if UnitOnTaxi and UnitOnTaxi("player") then
        arrowFrame:Hide()
        Say(L.YardsText(math.floor(yards)), "Flying", label, after)
        return
    end
    if yards <= ARRIVE_YARDS then
        arrowFrame:Hide()
        Say(L.YardsText(math.floor(yards)), "|cff33ff55You've arrived|r", label, after)
        return
    end
    local tx, ty = ToCanvas(target[1], target[2], target[3])
    if not tx then
        arrowFrame:Hide()
        Say(L.YardsText(math.floor(yards)), "", label, after)
        return
    end
    -- bearing on the north-up map, counterclockwise from north, like the game's facing
    local bearing = math.atan2(-(tx - px), -(ty - py))
    if facing then
        local rel = (bearing - facing) % (2 * math.pi)
        if rel > math.pi then rel = rel - 2 * math.pi end
        local turn, color = TurnText(rel)
        PointArrow(rel, color)
        Say(L.YardsText(math.floor(yards)), turn, label, after)
    else
        PointArrow(bearing, ROUTE)
        Say(L.YardsText(math.floor(yards)), "", label, after)
    end
end

local function UpdateFooter()
    local route = Dash.route or {}
    local K = L.K
    if #route == 0 then
        local mine = Courier()
        local eta = mine and mine.eta and mine.etaAt and (mine.eta - (GetTime() - mine.etaAt))
        f.summary:SetText(eta and ("Arrives in about " .. L.TimeText(math.max(0, eta))) or "")
        return
    end
    local total, known = 0, true
    for _, s in ipairs(route) do
        if s.legSecs then total = total + s.legSecs else known = false end
        if s.kind == "pick" then total = total + K.SHOP_SECONDS end
    end
    f.summary:SetText(("%d stop%s%s"):format(#route, #route == 1 and "" or "s",
        known and (", about " .. L.TimeText(total)) or ""))
end

local function NoPosition()
    arrowFrame:Hide()
    playerArrow:Hide()
    Say("", "No position here", "The game hides where you are in instances.", "")
end

-- ---- zoom ---------------------------------------------------------------------------------------

-- Zoomed so the place you walk to next fits in the window.
local function AutoZoom(wx, wy, inst)
    local target = FirstTarget()
    if not target or target[3] ~= inst then return nil end
    local yards = math.sqrt((target[1] - wx) ^ 2 + (target[2] - wy) ^ 2)
    local radius = math.min(view:GetWidth(), view:GetHeight()) * 0.42
    local wanted = radius / math.max(60, yards)
    -- keep the zoom until it's clearly off, so it doesn't flick between two steps
    if state.ppy and wanted > state.ppy / 1.35 and wanted < state.ppy * 1.35 then return state.ppy end
    return Snap(wanted)
end

local function UpdateAutoButton()
    autoButton:SetText(DB().autoZoom and "Auto zoom: on" or "Auto zoom: off")
end

local function Zoom(delta)
    local db = DB()
    db.autoZoom = false
    db.ppy = Snap((state.ppy or db.ppy or 0.4) * (delta > 0 and ZOOM_STEP or 1 / ZOOM_STEP))
    slowAcc = SLOW_TICK
    UpdateAutoButton()
end

-- ---- the window ---------------------------------------------------------------------------------

local function AutoHide()
    if not state.autoShown then return end
    if #(Dash.route or {}) > 0 or Courier() then
        state.emptySince = nil
    elseif not state.emptySince then
        state.emptySince = GetTime()
    elseif GetTime() - state.emptySince > AUTO_HIDE then
        f:Hide()
    end
end

local function Tick()
    local hbd = HBD()
    if not hbd then
        Say("", "No map", "The HereBeDragons map library didn't load.", "")
        return
    end
    local ok, wx, wy, inst = pcall(hbd.GetPlayerWorldPosition, hbd)
    local mapID = ok and wx and DisplayMap()
    if not mapID then NoPosition() return end
    local db = DB()
    if slowAcc >= SLOW_TICK or mapID ~= state.mapID then
        slowAcc = 0
        local ppy = db.autoZoom and AutoZoom(wx, wy, inst) or state.ppy or Snap(db.ppy or 0.4)
        if not db.autoZoom then ppy = Snap(db.ppy or ppy) end
        if mapID ~= state.mapID or ppy ~= state.ppy then BuildMap(mapID, ppy) end
        local key = RouteKey()
        if key ~= state.key then
            state.key = key
            BuildRoute()
        end
        UpdateFooter()
        AutoHide()
    end
    local px, py = ToCanvas(wx, wy, inst)
    if not px then NoPosition() return end
    if state.dirty then
        state.dirty = false
        DrawRoute(px, py)
        DrawMarkers()
    end
    canvas:ClearAllPoints()
    canvas:SetPoint("TOPLEFT", view, "TOPLEFT", view:GetWidth() / 2 - px, -(view:GetHeight() / 2 - py))
    MoveLive(px, py)
    local facing = GetPlayerFacing and GetPlayerFacing()
    if facing then
        playerArrow:SetRotation(facing)
        playerArrow:Show()
    else
        playerArrow:Hide()
    end
    UpdateHeader(px, py, facing, wx, wy, inst)
end

local function SmallButton(parent, text, w, onClick)
    local b = CreateFrame("Button", nil, parent, "UIPanelButtonTemplate")
    b:SetSize(w, 20)
    b:SetText(text)
    b:SetScript("OnClick", onClick)
    return b
end

local function Build()
    if f then return end
    local db = DB()
    f = CreateFrame("Frame", "ForeverDashGPS", UIParent, BackdropTemplateMixin and "BackdropTemplate" or nil)
    f:SetSize(db.w or 300, db.h or 360)
    if db.pos then
        f:SetPoint(db.pos[1], UIParent, db.pos[2], db.pos[3], db.pos[4])
    else
        f:SetPoint("RIGHT", UIParent, "RIGHT", -60, 40)
    end
    f:SetFrameStrata("MEDIUM")
    f:SetClampedToScreen(true)
    f:SetMovable(true)
    f:SetResizable(true)
    if f.SetResizeBounds then
        f:SetResizeBounds(240, 300, 900, 1000)
    elseif f.SetMinResize then
        f:SetMinResize(240, 300)
    end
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
        f:SetBackdropColor(0.04, 0.05, 0.08, 0.96)
    end
    f:Hide()

    local close = CreateFrame("Button", nil, f, "UIPanelCloseButton")
    close:SetPoint("TOPRIGHT", -2, -2)
    local title = f:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
    title:SetPoint("RIGHT", close, "LEFT", -2, 0)
    title:SetText("|cffff6a00Dash|r GPS")

    -- the turn arrow: an outline under each colored line
    arrowFrame = CreateFrame("Frame", nil, f)
    arrowFrame:SetSize(70, 70)
    arrowFrame:SetPoint("TOPLEFT", 8, -8)
    for i = 1, #ARROW do
        local outline = arrowFrame:CreateLine(nil, "ARTWORK", nil, 1)
        outline:SetThickness(12)
        outline:SetColorTexture(0, 0, 0, 0.85)
        local line = arrowFrame:CreateLine(nil, "ARTWORK", nil, 2)
        line:SetThickness(7)
        arrowLines[i] = { outline, line }
    end
    arrowFrame:Hide()

    f.dist = f:CreateFontString(nil, "OVERLAY", "GameFontNormalHuge")
    f.dist:SetPoint("TOPLEFT", 84, -14)
    f.dist:SetPoint("TOPRIGHT", -96, -14)
    f.dist:SetJustifyH("LEFT")
    f.turn = f:CreateFontString(nil, "OVERLAY", "GameFontHighlightLarge")
    f.turn:SetPoint("TOPLEFT", 84, -44)
    f.turn:SetPoint("TOPRIGHT", -10, -44)
    f.turn:SetJustifyH("LEFT")
    f.what = f:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
    f.what:SetPoint("TOPLEFT", 10, -70)
    f.what:SetPoint("TOPRIGHT", -10, -70)
    f.what:SetJustifyH("LEFT")
    f.what:SetMaxLines(1)
    f.after = f:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
    f.after:SetPoint("TOPLEFT", 10, -88)
    f.after:SetPoint("TOPRIGHT", -10, -88)
    f.after:SetJustifyH("LEFT")
    f.after:SetMaxLines(1)

    -- the map: a clipped window onto a canvas that moves so you stay in the middle
    view = CreateFrame("Frame", nil, f)
    view:SetPoint("TOPLEFT", 8, -HEADER)
    view:SetPoint("BOTTOMRIGHT", -8, FOOTER)
    if view.SetClipsChildren then view:SetClipsChildren(true) end
    local bg = view:CreateTexture(nil, "BACKGROUND")
    bg:SetAllPoints()
    bg:SetColorTexture(0.06, 0.07, 0.10, 1)
    canvas = CreateFrame("Frame", nil, view)
    canvas:SetSize(1, 1)
    canvas:SetPoint("TOPLEFT")
    view:EnableMouseWheel(true)
    view:SetScript("OnMouseWheel", function(_, delta) Zoom(delta) end)
    local overlay = CreateFrame("Frame", nil, view)
    overlay:SetAllPoints()
    overlay:SetFrameLevel(canvas:GetFrameLevel() + 20)
    playerArrow = overlay:CreateTexture(nil, "OVERLAY")
    playerArrow:SetTexture("Interface\\Minimap\\MinimapArrow")
    playerArrow:SetSize(30, 30)
    playerArrow:SetPoint("CENTER", view, "CENTER")

    -- zoom buttons and the route summary
    local out = SmallButton(f, "-", 24, function() Zoom(-1) end)
    out:SetPoint("BOTTOMLEFT", 8, 4)
    local inn = SmallButton(f, "+", 24, function() Zoom(1) end)
    inn:SetPoint("LEFT", out, "RIGHT", 2, 0)
    autoButton = SmallButton(f, "", 100, function()
        DB().autoZoom = not DB().autoZoom
        slowAcc = SLOW_TICK
        UpdateAutoButton()
    end)
    autoButton:SetPoint("LEFT", inn, "RIGHT", 4, 0)
    UpdateAutoButton()
    f.summary = f:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    f.summary:SetPoint("LEFT", autoButton, "RIGHT", 6, 0)
    f.summary:SetPoint("RIGHT", -24, 0)
    f.summary:SetJustifyH("RIGHT")

    -- resize from the bottom right corner
    local grip = CreateFrame("Button", nil, f)
    grip:SetSize(16, 16)
    grip:SetPoint("BOTTOMRIGHT", -4, 4)
    grip:SetNormalTexture("Interface\\ChatFrame\\UI-ChatIM-SizeGrabber-Up")
    grip:SetHighlightTexture("Interface\\ChatFrame\\UI-ChatIM-SizeGrabber-Highlight")
    grip:SetPushedTexture("Interface\\ChatFrame\\UI-ChatIM-SizeGrabber-Down")
    grip:SetScript("OnMouseDown", function() f:StartSizing("BOTTOMRIGHT") end)
    grip:SetScript("OnMouseUp", function()
        f:StopMovingOrSizing()
        db.w, db.h = f:GetWidth(), f:GetHeight()
        local p, _, rp, x, y = f:GetPoint()
        db.pos = { p, rp, x, y }
        slowAcc = SLOW_TICK
    end)

    f:SetScript("OnUpdate", function(_, elapsed)
        acc, slowAcc = acc + elapsed, slowAcc + elapsed
        if acc < TICK then return end
        acc = 0
        Safely(Tick)
    end)
    f:SetScript("OnShow", function()
        state.key, state.emptySince = nil, nil
        slowAcc = SLOW_TICK
    end)
end

-- ---- open and close -----------------------------------------------------------------------------

-- auto: opened by ForeverDash (an accepted order) rather than by you; it closes again on its own
-- when the route is done.
function GPS.Show(auto)
    if not DB() then return end
    Build()
    if f:IsShown() then return end
    state.autoShown = auto == true
    f:Show()
end

function GPS.Hide()
    if f then f:Hide() end
end

function GPS.Toggle()
    if not DB() then return end
    Build()
    if f:IsShown() then f:Hide() else GPS.Show(false) end
end

function GPS.ResetLayout()
    if not f then return end
    f:ClearAllPoints()
    f:SetPoint("RIGHT", UIParent, "RIGHT", -60, 40)
    f:SetSize(300, 360)
    slowAcc = SLOW_TICK
end
