-- ForeverDash settings window: the delivery fee (per minute or flat), fee offers, paying ahead,
-- orders, the map and the ad text. Opened with the Settings button in the Dash window or
-- /dash settings. It reads and writes ForeverDash.db and uses ForeverDash.lib from ForeverDash.lua.

local Dash = ForeverDash
if not Dash then return end
local Settings = {}
Dash.Settings = Settings

local WIDTH, HEIGHT = 420, 590
local frame
local widgets = {}   -- everything that shows a saved value; each has :Load()

local function Lib() return Dash.lib end
local function DB() return Dash.db end

-- Something changed: the route, quotes and the Dash window follow.
local function Applied()
    if Dash.Changed then Dash.Changed() end
    if Dash.Refresh then Dash.Refresh() end
end

-- Money as typed in a box: 0 shows as "0" rather than "0c".
local function MoneyBoxText(copper)
    if (copper or 0) == 0 then return "0" end
    return Lib().MoneyText(copper)
end

local function Tooltip(region, title, text)
    region:SetScript("OnEnter", function(self)
        GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
        GameTooltip:SetText(title)
        if text then GameTooltip:AddLine(text, 1, 1, 1, true) end
        GameTooltip:Show()
    end)
    region:SetScript("OnLeave", function() GameTooltip:Hide() end)
end

local function Heading(text, y)
    local fs = frame:CreateFontString(nil, "OVERLAY", "GameFontNormal")
    fs:SetPoint("TOPLEFT", 16, y)
    fs:SetText(text)
    return fs
end

local function Label(text, x, y, font, width)
    local fs = frame:CreateFontString(nil, "OVERLAY", font or "GameFontHighlightSmall")
    fs:SetPoint("TOPLEFT", x, y)
    fs:SetJustifyH("LEFT")
    if width then fs:SetWidth(width) end
    fs:SetText(text)
    return fs
end

-- A one-line text box. commit(text) saves it; load() gives the text to show.
local function Box(x, y, width, maxLetters, load, commit)
    local box = CreateFrame("EditBox", nil, frame, "InputBoxTemplate")
    box:SetPoint("TOPLEFT", x + 6, y + 4)   -- the template's left edge art sits left of the box
    box:SetSize(width, 20)
    box:SetAutoFocus(false)
    box:SetMaxLetters(maxLetters or 24)
    function box:Load()
        self.shown = load()
        self:SetText(self.shown)
        self:SetCursorPosition(0)
    end
    local function Commit(self)
        local text = self:GetText()
        if text ~= self.shown then
            commit(text)
            Settings.Load()   -- the ad preview and the other boxes show the result
        else
            self:Load()
        end
    end
    box:SetScript("OnEnterPressed", function(self)
        Commit(self)
        self:ClearFocus()
    end)
    box:SetScript("OnEditFocusLost", Commit)
    box:SetScript("OnEscapePressed", function(self)
        self:Load()
        self:ClearFocus()
    end)
    widgets[#widgets + 1] = box
    return box
end

-- A box for an amount of money. get() and set(copper) read and write the setting.
local function MoneyBox(x, y, width, get, set, title, text)
    local box = Box(x, y, width, 24, function() return MoneyBoxText(get()) end, function(typed)
        local value = Lib().ParseMoney(typed)
        if not value then
            Lib().Print("that isn't an amount. Type it like 1g 50s, 75s or 20c.")
            return
        end
        set(value)
        Applied()
    end)
    Tooltip(box, title, (text and (text .. "\n") or "") .. "Type it like 1g 50s, 75s or 20c. A plain number is gold.")
    return box
end

local function Check(x, y, label, get, set, tip)
    local cb = CreateFrame("CheckButton", nil, frame, "UICheckButtonTemplate")
    cb:SetPoint("TOPLEFT", x, y)
    cb:SetSize(24, 24)
    local fs = frame:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
    fs:SetPoint("LEFT", cb, "RIGHT", 2, 1)
    fs:SetText(label)
    cb:SetScript("OnClick", function(self)
        set(self:GetChecked() and true or false)
        Applied()
    end)
    if tip then Tooltip(cb, label, tip) end
    function cb:Load() self:SetChecked(get() and true or false) end
    widgets[#widgets + 1] = cb
    return cb
end

-- One of a set of choices; picking it calls set() and every choice shows the new state.
local function Radio(x, y, label, isOn, set)
    local ok, rb = pcall(CreateFrame, "CheckButton", nil, frame, "UIRadioButtonTemplate")
    if not ok or not rb then rb = CreateFrame("CheckButton", nil, frame, "UICheckButtonTemplate") end
    rb:SetPoint("TOPLEFT", x, y)
    local fs = frame:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
    fs:SetPoint("LEFT", rb, "RIGHT", 4, 0)
    fs:SetText(label)
    rb:SetScript("OnClick", function()
        set()
        Applied()
        Settings.Load()
    end)
    function rb:Load() self:SetChecked(isOn() and true or false) end
    widgets[#widgets + 1] = rb
    return rb
end

local function Build()
    if frame then return end
    local db = DB()
    frame = CreateFrame("Frame", "ForeverDashSettings", UIParent, BackdropTemplateMixin and "BackdropTemplate" or nil)
    frame:SetSize(WIDTH, HEIGHT)
    if db.settingsPos then
        frame:SetPoint(db.settingsPos[1], UIParent, db.settingsPos[2], db.settingsPos[3], db.settingsPos[4])
    else
        frame:SetPoint("CENTER", -260, 40)
    end
    frame:SetFrameStrata("DIALOG")
    frame:SetClampedToScreen(true)
    frame:SetMovable(true)
    frame:EnableMouse(true)
    frame:RegisterForDrag("LeftButton")
    frame:SetScript("OnDragStart", frame.StartMoving)
    frame:SetScript("OnDragStop", function(self)
        self:StopMovingOrSizing()
        local p, _, rp, x, y = self:GetPoint()
        DB().settingsPos = { p, rp, x, y }
    end)
    if frame.SetBackdrop then
        frame:SetBackdrop({ bgFile = "Interface\\Tooltips\\UI-Tooltip-Background",
            edgeFile = "Interface\\Tooltips\\UI-Tooltip-Border", tile = true, tileSize = 16, edgeSize = 16,
            insets = { left = 4, right = 4, top = 4, bottom = 4 } })
        frame:SetBackdropColor(0.05, 0.05, 0.08, 0.96)
    end
    frame:Hide()
    tinsert(UISpecialFrames, "ForeverDashSettings")
    frame:SetScript("OnShow", function() Settings.Load() end)

    local title = frame:CreateFontString(nil, "OVERLAY", "GameFontNormalLarge")
    title:SetPoint("TOPLEFT", 14, -12)
    title:SetText("|cffff6a00Forever|rDash settings")
    local close = CreateFrame("Button", nil, frame, "UIPanelCloseButton")
    close:SetPoint("TOPRIGHT", -2, -2)

    -- the delivery fee
    Heading("Delivery fee", -44)
    Radio(20, -64, "Per minute of travel", function() return DB().fee.mode ~= "flat" end,
        function() DB().fee.mode = "time" end)
    Label("Per minute", 44, -92)
    MoneyBox(110, -88, 58, function() return DB().fee.perMin end, function(v) DB().fee.perMin = v end,
        "Fee per minute", "Charged for each minute of the trip: to the pickup, shopping, and on to the customer.")
    Label("Start fee", 184, -92)
    MoneyBox(240, -88, 50, function() return DB().fee.base end, function(v) DB().fee.base = v end,
        "Start fee", "Added to every order. 0 = none.")
    Label("Max", 306, -92)
    MoneyBox(336, -88, 58, function() return DB().fee.cap end, function(v) DB().fee.cap = v end,
        "Most you charge", "The fee never goes over this. 0 = no limit.")
    Label("Flight paths count when they're quicker. A max of 0 means no limit.", 44, -114, "GameFontDisableSmall", 350)
    Radio(20, -132, "Flat fee, whatever the distance:", function() return DB().fee.mode == "flat" end,
        function() DB().fee.mode = "flat" end)
    MoneyBox(250, -134, 70, function() return DB().fee.flat end, function(v) DB().fee.flat = v end,
        "Flat fee", "Every order costs this much to deliver, near or far.")

    -- fee offers
    Heading("Fee offers", -170)
    Check(16, -188, "Customers can offer a different fee", function() return DB().haggle.allow end,
        function(v) DB().haggle.allow = v end,
        "Customers type /dash offer 50s (or whisper offer 50s). You take it, refuse it, or counter with your own amount.")
    Label("Take offers of at least", 44, -220)
    MoneyBox(180, -216, 58, function() return DB().haggle.autoAccept end, function(v) DB().haggle.autoAccept = v end,
        "Take offers on their own", "Offers of this much or more are taken without asking you. 0 = always ask.")
    Label("on their own", 252, -220)
    Label("0 = always ask you. An offer of your full fee or more is always taken.", 44, -240, "GameFontDisableSmall", 350)

    -- paying ahead
    Heading("Paying ahead", -270)
    Label("Customers pay first for items costing", 20, -294)
    MoneyBox(226, -290, 64, function() return DB().payAhead end, function(v) DB().payAhead = v end,
        "Paying ahead", "When the items cost this much or more, the customer pays for them before you buy them. 0 = never.")
    Label("or more", 304, -294)
    Label("The customer mails you the money (subject \"Dash\" and their order number) or trades it to you. "
        .. "ForeverDash sees it in your mailbox or the trade. 0 = never.", 20, -312, "GameFontDisableSmall", 380)

    -- orders
    Heading("Orders", -350)
    Label("Whisper keyword", 20, -374)
    Box(120, -370, 80, 20, function() return DB().keyword end, function(text)
        local kw = text:lower()
        if #kw < 3 or kw:find("%s") then
            Lib().Print("the keyword needs 3 or more characters and no spaces, like !dash")
            return
        end
        DB().keyword = kw
        Applied()
    end)
    Check(220, -368, "Whisper replies", function() return DB().replies end, function(v) DB().replies = v end,
        "Whisper customers who don't have ForeverDash: order received, accepted, prices, on the way.")

    -- the map
    Heading("Map", -402)
    Check(16, -420, "Map arrow", function() return DB().nav end, function(v) DB().nav = v end,
        "Point Waypoint UI's arrow (or the game's map pin) at your next stop.")
    Check(140, -420, "Dotted lines", function() return DB().lines end, function(v)
        DB().lines = v
        Lib().Redraw()
    end, "A dotted line on the map and minimap to your next stop.")
    Check(270, -420, "Flight paths", function() return DB().flights end, function(v) DB().flights = v end,
        "Count flight paths when they're quicker, and send you to the flight master first.")
    Check(16, -446, "GPS pops up when you accept an order", function() return DB().gps.auto end,
        function(v) DB().gps.auto = v end)

    -- the ad
    Heading("Ad text", -482)
    local reset = CreateFrame("Button", nil, frame, "UIPanelButtonTemplate")
    reset:SetSize(110, 20)
    reset:SetPoint("TOPRIGHT", -16, -478)
    reset:SetText("Default text")
    reset:SetScript("OnClick", function()
        DB().adText = nil
        Settings.Load()
        Applied()
    end)
    Box(20, -504, 372, 255, function() return DB().adText or Lib().DEFAULT_AD end, function(text)
        text = text:gsub("^%s+", ""):gsub("%s+$", "")
        DB().adText = (text ~= "" and text ~= Lib().DEFAULT_AD) and text or nil
        Applied()
    end)
    Label("{fee}, {keyword} and {name} are filled in. Press Enter to save. The ad says:", 20, -528, "GameFontDisableSmall", 380)
    local preview = Label("", 20, -544, "GameFontHighlightSmall", 380)
    preview:SetTextColor(0.75, 0.75, 0.75)
    widgets[#widgets + 1] = { Load = function() preview:SetText(Lib().AdText()) end }
end

function Settings.Load()
    if not frame then return end
    for _, w in ipairs(widgets) do w:Load() end
end

function Settings.Show()
    if not DB() then return end
    Build()
    frame:Show()
    Settings.Load()
end

function Settings.Toggle()
    if not DB() then return end
    Build()
    if frame:IsShown() then frame:Hide() else Settings.Show() end
end
