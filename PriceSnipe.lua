-- PriceSnipe: buy auction house items at or below a configured price.
-- Blizzard requires a hardware event (key press / click) to confirm a purchase,
-- so everything else runs on its own and the hotkey is only needed to buy:
--   search (automatic, and repeated every few seconds while nothing qualifies)
--   start purchase / price quote (press; the game only answers quotes sent from a press)
--   press -> confirm purchase (commodities) or buy the auction (other items)

local ADDON_NAME = ...
-- Version is MAJOR.MINOR.BUILD from the .toc; BUILD goes up by one for every change.
local GetMeta = (C_AddOns and C_AddOns.GetAddOnMetadata) or GetAddOnMetadata
local VERSION = (GetMeta and GetMeta(ADDON_NAME, "Version")) or "?"

BINDING_HEADER_PRICESNIPE = "PriceSnipe"
BINDING_NAME_PRICESNIPE_STEP = "Buy / Confirm / Chum"

local TIMEOUT = 10
-- Searches normally answer in ~0.1s; re-send one the server silently ignored.
local SEARCH_RETRY = 0.3      -- answered searches take at most ~0.25s; re-send after this
local DEFAULT_RESCAN = 0.55  -- default seconds between automatic re-searches (Auto-refresh setting)
local QUOTE_RESEND = 0.8     -- a press re-sends an unanswered quote request after this (sooner if dropped)
local QUOTE_WAIT = 0.8       -- seconds without a quote before prompting for another press
local CONFIRM_WAIT = 1.5     -- seconds without a purchase result before allowing another confirm press
local pricingSince = 0
local searchSentAt = 0

local db
local ahOpen = false
local state = "IDLE"

-- Debug log: the activity feed plus state changes, key presses and auction house
-- events, saved to PriceSnipeDB.debugLog (written to disk on /reload or logout).
local DEBUG_MAX = 60000
local function DebugArg(v)
	if type(v) == "table" then
		if v.itemID then return "itemKey:" .. tostring(v.itemID) end
		return "table"
	end
	return tostring(v)
end
-- Buying logic: "current" (default) or "2.2.1" (/snipe logic, or the Settings checkbox).
-- 2.2.1 uses its longer timings (search retry 0.5s, quote re-send 0.6s, quote prompt 1s,
-- confirm timeout 2s), no auto-confirm, a plain Auto-refresh timer, no re-send of dropped
-- searches, always cancels a quote over max, and searches right after a failed purchase.
PriceSnipe_AUTO_DELAY = 0.05 -- seconds between a quote within max and auto-confirm
PriceSnipe_OLD_TIMES = { SEARCH_RETRY = 0.5, QUOTE_RESEND = 0.6, QUOTE_WAIT = 1, CONFIRM_WAIT = 2 }
function PriceSnipe_Old()
	return db ~= nil and db.buyLogic == "2.2.1"
end
-- Network latency (ms) for the debug log.
function PriceSnipe_NetInfo()
	local _, _, home, world = GetNetStats()
	return ("lat %d/%dms"):format(home or 0, world or 0)
end
local function DebugLog(kind, text)
	if not db or not db.debug then return end
	local log = db.debugLog
	log[#log + 1] = ("%s %10.3f {%s} [%s] %s"):format(date("%Y-%m-%d %H:%M:%S"), GetTime(),
		db.buyLogic == "2.2.1" and "2.2.1" or "cur", kind, text)
	if #log > DEBUG_MAX + 500 then
		local keep = {}
		for i = #log - DEBUG_MAX + 1, #log do keep[#keep + 1] = log[i] end
		db.debugLog = keep
	end
end
PriceSnipe_DebugLog = DebugLog
local stateToken = 0
local watchIndex = 1
local current   -- { itemID, price, qty }
local ParseQty, QtyText -- Max Qty parsing and display
local pending   -- purchase details for the current step
local refreshing      -- itemID of a background re-search while a match is offered
local bidQueue = {}    -- further auctions at or below max, bought one per press
local NextBid
local searchesLeft = 0 -- automatic searches left before waiting for another press

local pendingBids = {} -- auctionID -> pending, awaiting AUCTION_HOUSE_PURCHASE_COMPLETED
local confirmedCommodity -- commodity purchase sent to the server, awaiting its result
local MAX_HISTORY = 1000
local sessionID, sessionStart -- a trade session lasts from opening the AH until closing it

-- Chumming: list an item at a set price every so often to pull the going price down.
local CHUM_DURATION = 1          -- 12 hour auctions
local CHUM_DEFAULTS = { qty = 1, limit = 10, interval = 30 }
local chumCount = 0              -- items listed by Chumming this auction house visit
local chumLastPost               -- GetTime() of the last listing this visit
local chumPending                -- listing sent, awaiting AUCTION_HOUSE_AUCTION_CREATED
-- warned: last chat warning; lowSeen: last time another seller's listing at or below the list
-- price was seen; delayUntil: listing held until. A low listing seen within LOW_WINDOW seconds
-- of a listing coming due delays it by LOW_DELAY seconds.
local chumTimes = { warned = 0, lowSeen = 0, delayUntil = 0, LOW_WINDOW = 5, LOW_DELAY = 10 }

local frame = CreateFrame("Frame")
local FeedLog        -- adds a line to the live activity feed on the main window
local matches = {}   -- itemID -> auctions meeting that item's criteria, from its last search
local aboveMax = {}  -- itemID -> cheapest listing above that item's max price, from its last search
local RefreshMatches

-- Utilities -----------------------------------------------------------------

-- Messages go to the Activity feed only, never the chat window.
local function Print(...)
	if FeedLog then
		local parts = {}
		for i = 1, select("#", ...) do parts[i] = tostring((select(i, ...))) end
		FeedLog(table.concat(parts, " "))
	end
end

local function Money(copper)
	return GetMoneyString(copper, true)
end

local function ItemName(itemID)
	local name = C_Item.GetItemNameByID(itemID)
	if not name then
		C_Item.RequestLoadItemDataByID(itemID)
	end
	return name or ("item:" .. itemID)
end

local function ParsePrice(s)
	if not s or s == "" then return nil end
	s = s:lower():gsub("%s", "")
	if s:match("^%d+$") then return tonumber(s) end
	if s:gsub("%d+[gsc]", "") ~= "" then return nil end
	local total = 0
	for num, unit in s:gmatch("(%d+)([gsc])") do
		num = tonumber(num)
		if unit == "g" then
			total = total + num * 10000
		elseif unit == "s" then
			total = total + num * 100
		else
			total = total + num
		end
	end
	return total
end

-- Accepts an item link, an item ID, or a "quoted item name"; returns itemID, rest of input.
local function ParseItem(input)
	local s, e, linkID = input:find("|Hitem:(%d+).-|h.-|h|r")
	if s then
		return tonumber(linkID), strtrim(input:sub(e + 1))
	end
	local id, rest = input:match("^(%d+)%s*(.*)$")
	if id then
		return tonumber(id), strtrim(rest)
	end
	local name, rest2 = input:match('^"(.-)"%s*(.*)$')
	if name then
		local itemID = C_Item.GetItemInfoInstant(name)
		return itemID, strtrim(rest2)
	end
	return nil, input
end

-- Items being searched for (checked in Settings); includeIgnored adds unchecked ones too.
local function WatchList(includeIgnored)
	local list = {}
	for itemID, entry in pairs(db.items) do
		if includeIgnored or not entry.disabled then
			list[#list + 1] = itemID
		end
	end
	table.sort(list)
	return list
end

-- Status display --------------------------------------------------------------

local status = CreateFrame("Frame", "PriceSnipeStatus", UIParent, "BackdropTemplate")
status:SetSize(560, 400)
status:SetPoint("TOP", UIParent, "TOP", 0, -120)
-- Left panels take 65% of the width, right panels 35%; their shared edge is split's right side.
status.split = CreateFrame("Frame", nil, status)
status.split:SetPoint("TOPLEFT")
status.split:SetPoint("BOTTOMLEFT")
status.split:SetWidth(560 * 0.65)
status:HookScript("OnSizeChanged", function(_, width) status.split:SetWidth(width * 0.65) end)
status:SetMovable(true)
status:EnableMouse(true)
status:RegisterForDrag("LeftButton")
status:SetScript("OnDragStart", status.StartMoving)
status:SetScript("OnDragStop", status.StopMovingOrSizing)
status:SetBackdrop({
	bgFile = "Interface\\Tooltips\\UI-Tooltip-Background",
	edgeFile = "Interface\\Tooltips\\UI-Tooltip-Border",
	tile = true, tileSize = 16, edgeSize = 12,
	insets = { left = 3, right = 3, top = 3, bottom = 3 },
})
status:SetBackdropColor(0, 0, 0, 0.8)
status.text = status:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
status.text:SetPoint("TOPLEFT", 8, -6)
status.text:SetPoint("BOTTOMRIGHT", status, "TOPRIGHT", -8, -46)
status.text:SetJustifyH("LEFT")
status:Hide()

-- Header lists the tracked items and max prices; it only changes when the watch list does.
-- Search progress and prompts go to the Activity feed.
local function UpdateHeader()
	local parts = {}
	for _, itemID in ipairs(db and WatchList() or {}) do
		parts[#parts + 1] = ("%s |cff808080(max|r %s|cff808080)|r"):format(ItemName(itemID), Money(db.items[itemID].price))
	end
	local watching = #parts > 0 and ("Searching for: " .. table.concat(parts, ", "))
		or (db and next(db.items) and "All items are unchecked. Check one in Settings to search for it.")
		or "No items tracked. Add one with /snipe add <item> <price>."
	local chum = db and db.chum
	if chum and chum.enabled and chum.itemID and chum.price then
		watching = watching .. ("   |cff808080Chumming:|r %s at %s |cff808080(%d/%d)|r"):format(
			ItemName(chum.itemID), Money(chum.price), chumCount, chum.limit)
	end
	status.text:SetText("|cff33ff99PriceSnipe|r  " .. watching)
end
status:HookScript("OnShow", UpdateHeader)

local function SetStatus(text)
	if FeedLog then
		-- Log the action itself, not the "Press hotkey..." prompt.
		local line = strtrim((text:gsub("%s*Press [^\n]*", ""):gsub("\n", " ")))
		if line ~= "" then FeedLog(line) end
	end
end

local function CancelPurchase()
	if C_AuctionHouse.CancelCommoditiesPurchase then
		pcall(C_AuctionHouse.CancelCommoditiesPurchase)
	end
end

local AutoSearch
-- Automatic searching only runs after Start is pressed (stopped on every AH visit).
local running = false
local startButton
local STOPPED_TEXT = "Stopped. Press Start on the PriceSnipe tab to search."

local function RescanDelay()
	return db and db.rescanDelay or DEFAULT_RESCAN
end

local lastReadyAt = 0      -- last AUCTION_HOUSE_THROTTLED_SYSTEM_READY
local idleRescanToken      -- IDLE state waiting for the auction house to be ready to re-search

local function SetState(newState, text)
	DebugLog("STATE", state .. " -> " .. newState .. (text and (": " .. text) or ""))
	state = newState
	stateToken = stateToken + 1
	if text then SetStatus(text) end
	-- Idle always searches again on its own; the hotkey never refreshes.
	-- RescanDelay counts from the last search sent. Once it has passed, search
	-- the moment the auction house reports ready (searches sent before that are
	-- dropped and need a 0.5s retry).
	if newState == "IDLE" then
		local token = stateToken
		local function Rescan(fallback)
			if not ahOpen or not running or stateToken ~= token then return end
			if #WatchList() == 0 then C_Timer.After(RescanDelay(), Rescan) return end
			if PriceSnipe_Old() then AutoSearch() return end
			local ready = C_AuctionHouse.IsThrottledMessageSystemReady()
			if ready and (lastReadyAt >= searchSentAt or fallback) then
				AutoSearch()
				return
			end
			idleRescanToken = token
			C_Timer.After(0.5, function() Rescan(true) end)
		end
		C_Timer.After(PriceSnipe_Old() and RescanDelay() or math.max(0.05, searchSentAt + RescanDelay() - GetTime()), Rescan)
	end
	-- Waiting states fall back to IDLE if the server never answers.
	if newState == "SEARCHING" or newState == "PRICING" or newState == "BUYING" or newState == "THROTTLED" then
		local token = stateToken
		C_Timer.After(TIMEOUT, function()
			if stateToken == token then
				if newState == "PRICING" then CancelPurchase() end
				Print("No response from the server, resetting.")
				SetState("IDLE", "Timed out. Searching again shortly.")
			end
		end)
	end
end

local function AdvanceWatch()
	local count = #WatchList()
	if count > 0 then
		watchIndex = watchIndex % count + 1
	end
end

-- Order history -------------------------------------------------------------------

local ROW_HEIGHT = 14
local COLUMN_GAP = 14

-- A scrollable list whose rows are split into fixed-width columns. WoW fonts are
-- proportional, so padding with spaces can't line the "|" separators up.
-- With wrap, the last column fills the row and wraps long text onto more lines.
local function CreateColumnList(parent, columns, wrap)
	local list = { rows = {}, count = 0, y = 0 }
	local scroll = CreateFrame("ScrollFrame", nil, parent, "UIPanelScrollFrameTemplate")
	local content = CreateFrame("Frame", nil, scroll)
	content:SetSize(1, 1)
	scroll:SetScrollChild(content)
	scroll:SetScript("OnSizeChanged", function(_, width)
		content:SetWidth(width)
		if list.onResize then list.onResize() end
	end)
	list.scroll = scroll

	function list:Row()
		self.count = self.count + 1
		local row = self.rows[self.count]
		if not row then
			row = CreateFrame("Button", nil, content)
			row:SetHighlightTexture("Interface\\QuestFrame\\UI-QuestTitleHighlight", "ADD")
			row:SetScript("OnClick", function(self) if self.onClick then self.onClick() end end)
			row.header = row:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
			row.header:SetAllPoints()
			row.header:SetJustifyH("LEFT")
			row.cells, row.seps = {}, {}
			local x = 0
			for i, width in ipairs(columns) do
				if i > 1 then
					local sep = row:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
					if wrap then
						sep:SetPoint("TOPLEFT", x + COLUMN_GAP / 2 - 2, -1)
					else
						sep:SetPoint("LEFT", x + COLUMN_GAP / 2 - 2, 0)
					end
					sep:SetText("||")
					table.insert(row.seps, sep)
					x = x + COLUMN_GAP
				end
				local cell = row:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
				cell:SetWidth(width)
				cell:SetJustifyH("LEFT")
				if wrap then
					cell:SetPoint("TOPLEFT", x, -1)
					cell:SetJustifyV("TOP")
					cell:SetWordWrap(i == #columns)
					cell.x = x
				else
					cell:SetPoint("LEFT", x, 0)
					cell:SetWordWrap(false)
				end
				row.cells[i] = cell
				x = x + width
			end
			self.rows[self.count] = row
		end
		row:ClearAllPoints()
		row:SetPoint("TOPLEFT", 0, -self.y)
		row:SetPoint("RIGHT")
		row:SetHeight(ROW_HEIGHT)
		self.y = self.y + ROW_HEIGHT
		row.onClick = nil
		row:EnableMouse(false)
		row:Show()
		return row
	end

	function list:AddHeader(text)
		local row = self:Row()
		row.header:SetText(text)
		row.header:Show()
		for _, cell in ipairs(row.cells) do cell:Hide() end
		for _, sep in ipairs(row.seps) do sep:Hide() end
	end

	function list:AddCells(...)
		local row = self:Row()
		row.header:Hide()
		for i, cell in ipairs(row.cells) do
			cell:SetText((select(i, ...)) or "")
			cell:Show()
		end
		for _, sep in ipairs(row.seps) do sep:Show() end
		if wrap then
			local last = row.cells[#row.cells]
			local width = content:GetWidth() - last.x
			if width > 50 then last:SetWidth(width) end
			local height = math.max(ROW_HEIGHT, math.ceil(last:GetStringHeight()) + 2)
			row:SetHeight(height)
			self.y = self.y + height - ROW_HEIGHT
		end
		return row
	end

	function list:AddClickableCells(onClick, ...)
		local row = self:AddCells(...)
		row.onClick = onClick
		row:EnableMouse(true)
	end

	function list:Clear()
		for _, row in ipairs(self.rows) do row:Hide() end
		self.count = 0
		self.y = 0
	end

	-- Size the content and scroll to the newest entries (the top when newest is first).
	function list:Finish(newestFirst)
		content:SetHeight(math.max(self.y, 1))
		C_Timer.After(0, function()
			scroll:SetVerticalScroll(newestFirst and 0 or scroll:GetVerticalScrollRange())
		end)
	end

	return list
end

-- Main window lists: auctions meeting your criteria, and a live activity feed.

-- Matching auctions fill the left 65%; the price graph the right 35%.
local MATCH_COLUMNS = { 110, 80, 35, 90 }
local matchLabel = status:CreateFontString(nil, "OVERLAY", "GameFontNormal")
matchLabel:SetPoint("TOPLEFT", 8, -50)
matchLabel:SetText("Matching auctions")
local matchList = CreateColumnList(status, MATCH_COLUMNS)
matchList.scroll:SetPoint("TOPLEFT", 8, -68)
matchList.scroll:SetPoint("TOPRIGHT", status.split, "TOPRIGHT", -28, -68)
matchList.scroll:SetHeight(160)

local function Grey(text) return "|cff808080" .. text .. "|r" end

-- Lowest listing price over time (one tracked item at a time; click to switch).
local GRAPH_WINDOW = 600 -- seconds shown
local priceHistory = {}  -- itemID -> { { t = GetTime(), price = copper }, ... } (a point per price change)
local graphItem

local graphLabel = status:CreateFontString(nil, "OVERLAY", "GameFontNormal")
graphLabel:SetPoint("TOPLEFT", status.split, "TOPRIGHT", 8, -50)
graphLabel:SetPoint("TOPRIGHT", -10, -50)
graphLabel:SetJustifyH("LEFT")
graphLabel:SetWordWrap(false)
graphLabel:SetText("Lowest price")

local plot = CreateFrame("Button", nil, status)
plot:SetPoint("TOPLEFT", status.split, "TOPRIGHT", 8, -68)
plot:SetPoint("BOTTOMRIGHT", status, "TOPRIGHT", -10, -228)
plot.bg = plot:CreateTexture(nil, "BACKGROUND")
plot.bg:SetAllPoints()
plot.bg:SetColorTexture(1, 1, 1, 0.05)
plot.lines = {}
local function PlotText(point, x, y)
	local fs = plot:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
	fs:SetPoint(point, x, y)
	return fs
end
plot.high = PlotText("TOPLEFT", 3, -2)
plot.low = PlotText("BOTTOMLEFT", 3, 2)
plot.span = PlotText("BOTTOMRIGHT", -3, 2)
plot.empty = PlotText("CENTER", 0, 0)
plot.maxText = plot:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
plot.maxText:SetTextColor(1, 0.5, 0.2)

local function PlotLine(n, x1, y1, x2, y2, r, g, b, a, thickness)
	local line = plot.lines[n] or plot:CreateLine(nil, "ARTWORK")
	plot.lines[n] = line
	line:SetThickness(thickness)
	line:SetColorTexture(r, g, b, a)
	line:SetStartPoint("BOTTOMLEFT", plot, x1, y1)
	line:SetEndPoint("BOTTOMLEFT", plot, x2, y2)
	line:Show()
end

local function RedrawGraph()
	for _, line in ipairs(plot.lines) do line:Hide() end
	plot.high:SetText("")
	plot.low:SetText("")
	plot.span:SetText("")
	plot.maxText:Hide()
	local watched = db and WatchList() or {}
	if not (graphItem and tContains(watched, graphItem)) then graphItem = watched[1] end
	if not graphItem then
		graphLabel:SetText("Lowest price")
		plot.empty:SetText(Grey("No items tracked."))
		return
	end
	graphLabel:SetText("Lowest price: " .. ItemName(graphItem) .. (#watched > 1 and Grey("  (click graph to switch)") or ""))
	local hist = priceHistory[graphItem] or {}
	local w, h = plot:GetWidth(), plot:GetHeight()
	if #hist == 0 or w < 20 or h < 40 then
		plot.empty:SetText(Grey("No searches yet. Press Start to search."))
		return
	end
	plot.empty:SetText("")

	local now = GetTime()
	local start = math.max(hist[1].t, now - GRAPH_WINDOW)
	local first = 1
	for i = #hist, 1, -1 do
		if hist[i].t <= start then first = i break end
	end
	local maxPrice = db.items[graphItem].price
	local low, high = math.huge, 0
	for i = first, #hist do
		low, high = math.min(low, hist[i].price), math.max(high, hist[i].price)
	end
	-- The max price line is always in range so the two can be compared.
	local lo, hi = math.min(low, maxPrice), math.max(high, maxPrice)
	if hi == lo then hi, lo = hi + math.max(1, math.ceil(hi * 0.05)), math.max(0, lo - math.max(1, math.ceil(lo * 0.05))) end
	local pad = (hi - lo) * 0.1
	hi, lo = hi + pad, math.max(0, lo - pad)

	local bottom, top = 14, h - 14
	local span = math.max(now - start, 1)
	local function X(t) return (math.max(t, start) - start) / span * w end
	local function Y(price) return bottom + (price - lo) / (hi - lo) * (top - bottom) end

	local n = 1
	local maxY = Y(maxPrice)
	PlotLine(n, 0, maxY, w, maxY, 1, 0.5, 0.2, 0.6, 1)
	plot.maxText:ClearAllPoints()
	plot.maxText:SetPoint("BOTTOMRIGHT", plot, "BOTTOMLEFT", w - 3, maxY + 1)
	plot.maxText:SetText("max " .. Money(maxPrice))
	plot.maxText:Show()
	for i = first, #hist do
		local y = Y(hist[i].price)
		local nextPoint = hist[i + 1]
		local x1, x2 = X(hist[i].t), nextPoint and X(nextPoint.t) or w
		n = n + 1
		PlotLine(n, x1, y, x2, y, 0.2, 1, 0.6, 1, 1.5)
		if nextPoint then
			n = n + 1
			PlotLine(n, x2, y, x2, Y(nextPoint.price), 0.2, 1, 0.6, 1, 1.5)
		end
	end
	plot.high:SetText("high " .. Money(high))
	plot.low:SetText("low " .. Money(low))
	plot.span:SetText(Grey(span < 60 and ("last %ds"):format(span) or ("last %d min"):format(math.floor(span / 60 + 0.5))))
end

-- Records the cheapest listing (not yours) from a search; a point is only added when it changes.
local function RecordPrice(itemID, price)
	if not price then return end
	local hist = priceHistory[itemID] or {}
	priceHistory[itemID] = hist
	local now = GetTime()
	local last = hist[#hist]
	if not last or last.price ~= price then
		table.insert(hist, { t = now, price = price })
	end
	-- Keep one point from before the window so the line starts at its left edge.
	while hist[2] and hist[2].t < now - GRAPH_WINDOW do table.remove(hist, 1) end
end

plot:SetScript("OnSizeChanged", RedrawGraph)
plot:SetScript("OnClick", function()
	local watched = WatchList()
	for i, itemID in ipairs(watched) do
		if itemID == graphItem then
			graphItem = watched[i % #watched + 1]
			break
		end
	end
	RedrawGraph()
end)
plot:SetScript("OnEnter", function(self)
	GameTooltip:SetOwner(self, "ANCHOR_TOP")
	GameTooltip:SetText("Lowest price")
	GameTooltip:AddLine("The cheapest listing (not yours) from each search over the last 10 minutes. The orange line is your max price. Click to show another tracked item.", 1, 1, 1, true)
	GameTooltip:Show()
end)
plot:SetScript("OnLeave", GameTooltip_Hide)

function RefreshMatches()
	matchList:Clear()
	local auctions, units = 0, 0
	local watched = db and WatchList() or {}
	for _, itemID in ipairs(watched) do
		for _, m in ipairs(matches[itemID] or {}) do
			auctions, units = auctions + 1, units + m.qty
		end
	end
	if auctions == 0 then
		matchList:AddHeader(Grey("No auctions at or below your max prices found yet."))
	end
	for _, itemID in ipairs(watched) do
		for i, m in ipairs(matches[itemID] or {}) do
			-- The cheapest listing is the one the next purchase takes from.
			local each = i == 1 and ("|cff33ff99%s|r"):format(Money(m.price)) or Money(m.price)
			matchList:AddCells(ItemName(itemID), each, tostring(m.qty), Money(m.price * m.qty))
		end
		-- The cheapest listing above the max price, for reference (not bought).
		local a = aboveMax[itemID]
		if a then
			matchList:AddCells(Grey(ItemName(itemID)), Grey(Money(a.price)), Grey(tostring(a.qty)), Grey(Money(a.price * a.qty)))
		end
	end
	matchLabel:SetText(("Matching auctions  |cffffffff(%d listings, %d items)|r"):format(auctions, units))
	matchList:Finish(true)
	RedrawGraph()
end

local FEED_MAX = 200
local feed = {}
local feedLabel = status:CreateFontString(nil, "OVERLAY", "GameFontNormal")
feedLabel:SetPoint("TOPLEFT", 8, -234)
feedLabel:SetText("Activity")
local feedList = CreateColumnList(status, { 50, 400 }, true)
feedList.scroll:SetPoint("TOPLEFT", 8, -252)
feedList.scroll:SetPoint("BOTTOMRIGHT", status.split, "BOTTOMRIGHT", -28, 8)

-- Activity colors, checked in order; the first matching pattern wins.
local FEED_COLORS = {
	{ "ff4040", { "fail", "cancel", "could not", "timed out", "not enough", "no unlocked", "above your max" } }, -- failed
	{ "40ff40", { "^bought " } },                                                                        -- purchase made
	{ "cc80ff", { "^chumming: listed " } },                                                              -- chumming listing made
	{ "ff9933", { "dropped", "no answer", "no price quote", "busy", "price rose", "price changed", "no longer available" } }, -- retry/warning
	{ "ffd100", { "^chumming" } },                                                                       -- chumming
	{ "66ccff", { "^found ", "confirm", "purchase sent", "quote" } },                                   -- buying in progress
	{ "a0a0a0", { "^searching", "^stopped", "^reset", "searching again" } },                           -- searching
}

local function FeedColor(text)
	local lower = text:lower()
	for _, group in ipairs(FEED_COLORS) do
		for _, pattern in ipairs(group[2]) do
			if lower:find(pattern) then return group[1] end
		end
	end
end

function FeedLog(text)
	text = tostring(text or ""):gsub("|r", ""):gsub("|c%x%x%x%x%x%x%x%x", "")
	local last = feed[#feed]
	if last and last.text == text then return end
	table.insert(feed, { time = date("%H:%M:%S"), text = text, color = FeedColor(text) })
	DebugLog("FEED", text)
	while #feed > FEED_MAX do table.remove(feed, 1) end
	feedList.onResize()
end

function feedList.onResize()
	feedList:Clear()
	for _, e in ipairs(feed) do
		feedList:AddCells("|cff808080" .. e.time .. "|r", e.color and ("|cff" .. e.color .. e.text .. "|r") or e.text)
	end
	feedList:Finish(false)
end

-- Current trade session stats fill the bottom right, next to Activity.
local sessionStats = { aboveMax = 0, failed = 0 }
local statsLabel = status:CreateFontString(nil, "OVERLAY", "GameFontNormal")
statsLabel:SetPoint("TOPLEFT", status.split, "TOPRIGHT", 8, -234)
statsLabel:SetText("Trade session")
local statsScroll = CreateFrame("ScrollFrame", nil, status, "UIPanelScrollFrameTemplate")
statsScroll:SetPoint("TOPLEFT", status.split, "TOPRIGHT", 8, -252)
statsScroll:SetPoint("BOTTOMRIGHT", -28, 8)
local statsContent = CreateFrame("Frame", nil, statsScroll)
statsContent:SetSize(1, 1)
statsScroll:SetScrollChild(statsContent)
local statsText = statsContent:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
statsText:SetPoint("TOPLEFT", 0, -1)
statsText:SetJustifyH("LEFT")
statsText:SetJustifyV("TOP")
statsText:SetSpacing(3)

local function RefreshStats()
	local width = statsScroll:GetWidth()
	if width and width > 50 then
		statsContent:SetWidth(width)
		statsText:SetWidth(width)
	end
	if not db or not sessionID then
		statsLabel:SetText("Trade session")
		statsText:SetText(Grey("Open the auction house to start a trade session."))
		statsContent:SetHeight(math.max(statsText:GetStringHeight() + 2, 1))
		return
	end
	local orders, units, spent = 0, 0, 0
	local byItem, itemOrder = {}, {}
	for _, o in ipairs(db.history) do
		if o.session == sessionID then
			orders, units, spent = orders + 1, units + o.qty, spent + o.total
			local it = byItem[o.itemID]
			if not it then
				it = { name = o.name, qty = 0, total = 0 }
				byItem[o.itemID] = it
				table.insert(itemOrder, o.itemID)
			end
			it.qty, it.total = it.qty + o.qty, it.total + o.total
		end
	end
	local elapsed = time() - (sessionStart or time())
	local lost = sessionStats.aboveMax + sessionStats.failed
	local Y = function(text) return "|cffffd100" .. text .. "|r " end
	local lines = {
		Y("Started:") .. date("%H:%M:%S", sessionStart) .. Grey(("  (%d:%02d:%02d ago)"):format(
			math.floor(elapsed / 3600), math.floor(elapsed / 60) % 60, elapsed % 60)),
		Y("Purchases:") .. ("|cff40ff40%d orders, %d items|r"):format(orders, units),
		Y("Spent:") .. Money(spent) .. (units > 0 and Grey("  (avg " .. Money(math.floor(spent / units)) .. " each)") or ""),
		Y("Missed:") .. ("|cffff4040%d|r"):format(lost) .. Grey(("  (%d above max, %d failed confirms)"):format(sessionStats.aboveMax, sessionStats.failed)),
		Y("Win rate:") .. (orders + lost > 0 and ("%d%%"):format(math.floor(orders * 100 / (orders + lost) + 0.5)) or Grey("-")),
		Y("Chumming:") .. ("|cffcc80ff%d listed|r"):format(chumCount),
	}
	for _, itemID in ipairs(itemOrder) do
		local it = byItem[itemID]
		table.insert(lines, ("  %s: %d x avg %s"):format(it.name or ItemName(itemID), it.qty, Money(math.floor(it.total / math.max(it.qty, 1)))))
	end
	statsLabel:SetText("Trade session  |cffffffff#" .. sessionID .. "|r")
	statsText:SetText(table.concat(lines, "\n"))
	statsContent:SetHeight(math.max(statsText:GetStringHeight() + 2, 1))
end
statsScroll:SetScript("OnSizeChanged", RefreshStats)
C_Timer.NewTicker(1, function()
	if ahOpen and status:IsVisible() then RefreshStats() end
end)

local history = CreateFrame("Frame", "PriceSnipeHistory", UIParent, "BasicFrameTemplateWithInset")
history:SetSize(580, 240)
history:SetPoint("CENTER", 0, 60)
history:SetFrameStrata("DIALOG")
history:SetMovable(true)
history:EnableMouse(true)
history:RegisterForDrag("LeftButton")
history:SetScript("OnDragStart", history.StartMoving)
history:SetScript("OnDragStop", history.StopMovingOrSizing)
history:Hide()
tinsert(UISpecialFrames, "PriceSnipeHistory") -- close with Escape
history.title = history:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
history.title:SetPoint("TOP", 0, -5)
history.title:SetText("PriceSnipe - Order History")

history.summary = history:CreateFontString(nil, "OVERLAY", "GameFontNormal")
history.summary:SetPoint("TOPLEFT", 14, -32)
history.summary:SetJustifyH("LEFT")
history.hint = history:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
history.hint:SetPoint("TOPRIGHT", -14, -34)
history.hint:SetText("Click a session to view its orders")

-- Fixed column titles above a list, lined up with its columns.
local function AddColumnTitles(frame, columns, titles, left, top, right)
	local x = left
	for i, width in ipairs(columns) do
		if i > 1 then
			local sep = frame:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
			sep:SetPoint("TOPLEFT", x + COLUMN_GAP / 2 - 2, top)
			sep:SetText("||")
			x = x + COLUMN_GAP
		end
		local title = frame:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
		title:SetPoint("TOPLEFT", x, top)
		title:SetWidth(width)
		title:SetJustifyH("LEFT")
		title:SetWordWrap(false)
		title:SetText(titles[i])
		x = x + width
	end
	local line = frame:CreateTexture(nil, "ARTWORK")
	line:SetColorTexture(1, 0.82, 0, 0.4)
	line:SetHeight(1)
	line:SetPoint("TOPLEFT", left, top - 14)
	line:SetPoint("TOPRIGHT", -right, top - 14)
end

-- Columns: session start, orders, items bought, total spent.
local SESSION_COLUMNS = { 110, 50, 187, 135 }
AddColumnTitles(history, SESSION_COLUMNS, { "Session Start", "Orders", "Items Bought", "Total Spent" }, 14, -52, 32)
history.list = CreateColumnList(history, SESSION_COLUMNS)
history.list.scroll:SetPoint("TOPLEFT", 14, -70)
history.list.scroll:SetPoint("BOTTOMRIGHT", -32, 12)

-- Window listing every order in one trade session; opens over the history window.
local sessionView = CreateFrame("Frame", "PriceSnipeSession", history, "BasicFrameTemplateWithInset")
sessionView:SetSize(580, 240)
sessionView:SetPoint("TOPLEFT", history, "TOPLEFT", 30, -30)
sessionView:SetMovable(true)
sessionView:EnableMouse(true)
sessionView:RegisterForDrag("LeftButton")
sessionView:SetScript("OnDragStart", sessionView.StartMoving)
sessionView:SetScript("OnDragStop", sessionView.StopMovingOrSizing)
sessionView:SetScript("OnShow", function(self) self:SetFrameLevel(history:GetFrameLevel() + 20) end)
sessionView:Hide()
tinsert(UISpecialFrames, "PriceSnipeSession")
sessionView.title = sessionView:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
sessionView.title:SetPoint("TOP", 0, -5)

sessionView.summary = sessionView:CreateFontString(nil, "OVERLAY", "GameFontNormal")
sessionView.summary:SetPoint("TOPLEFT", 14, -32)
sessionView.summary:SetPoint("TOPRIGHT", -14, -32)
sessionView.summary:SetJustifyH("LEFT")

-- Average price per item for the session; wraps onto more lines when needed.
sessionView.averages = sessionView:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
sessionView.averages:SetPoint("TOPLEFT", sessionView.summary, "BOTTOMLEFT", 0, -4)
sessionView.averages:SetPoint("TOPRIGHT", sessionView.summary, "BOTTOMRIGHT", 0, -4)
sessionView.averages:SetJustifyH("LEFT")
sessionView.averages:SetWordWrap(true)

-- Columns: time, item, count, price each, total. The titles and list sit
-- below the averages text, so they move down when it wraps.
local ORDER_COLUMNS = { 60, 178, 40, 100, 100 }
local orderTitles = CreateFrame("Frame", nil, sessionView)
orderTitles:SetHeight(16)
orderTitles:SetPoint("TOPLEFT", sessionView.averages, "BOTTOMLEFT", 0, -8)
orderTitles:SetPoint("RIGHT", sessionView, "RIGHT", -32, 0)
AddColumnTitles(orderTitles, ORDER_COLUMNS, { "Time", "Item", "Count", "Price Each", "Total Paid" }, 0, 0, 0)
sessionView.list = CreateColumnList(sessionView, ORDER_COLUMNS)
sessionView.list.scroll:SetPoint("TOPLEFT", orderTitles, "BOTTOMLEFT", 0, -2)
sessionView.list.scroll:SetPoint("BOTTOMRIGHT", -32, 12)

-- Orders grouped into trade sessions, oldest first. Orders saved before sessions
-- were tracked form one group with no session number.
local function SessionGroups()
	local groups, group = {}, nil
	for _, o in ipairs(db.history) do
		if not group or group.session ~= o.session then
			group = { session = o.session, start = o.sessionStart or o.time, orders = {} }
			table.insert(groups, group)
		end
		table.insert(group.orders, o)
	end
	return groups
end

local function RefreshSession()
	if not sessionView:IsShown() then return end
	local group
	for _, g in ipairs(SessionGroups()) do
		if (g.session or false) == sessionView.session then group = g end
	end
	sessionView.list:Clear()
	if not group then
		sessionView:Hide()
		return
	end
	sessionView.title:SetText(group.session and ("Trade Session - " .. date("%Y-%m-%d %H:%M", group.start))
		or "Earlier Orders (no session data)")
	local byItem, itemOrder = {}, {}
	local spent, units = 0, 0
	for _, o in ipairs(group.orders) do
		sessionView.list:AddCells(date("%H:%M:%S", o.time),
			o.name or ItemName(o.itemID),
			tostring(o.qty),
			Money(math.floor(o.total / math.max(o.qty, 1))),
			Money(o.total))
		local s = byItem[o.itemID]
		if not s then
			s = { name = o.name, qty = 0, total = 0 }
			byItem[o.itemID] = s
			table.insert(itemOrder, o.itemID)
		end
		s.qty = s.qty + o.qty
		s.total = s.total + o.total
		spent = spent + o.total
		units = units + o.qty
	end
	local avgs = {}
	for _, itemID in ipairs(itemOrder) do
		local s = byItem[itemID]
		table.insert(avgs, ("%s: %s"):format(s.name or ItemName(itemID), Money(math.floor(s.total / math.max(s.qty, 1)))))
	end
	sessionView.list:Finish()
	sessionView.summary:SetText(("%d orders, %d items, %s spent"):format(#group.orders, units, Money(spent)))
	sessionView.averages:SetText("|cffffd100Average each:|r  " .. table.concat(avgs, "   ||   "))
end

local function ShowSession(group)
	sessionView.session = group.session or false
	sessionView:Show()
	sessionView:Raise()
	RefreshSession()
end

local function RefreshHistory()
	if not history:IsShown() then return end
	history.list:Clear()
	local spent, units = 0, 0
	local groups = SessionGroups()
	for i = #groups, 1, -1 do -- newest session first
		local g = groups[i]
		local qty, total, kinds, seen, name = 0, 0, 0, {}, nil
		for _, o in ipairs(g.orders) do
			qty = qty + o.qty
			total = total + o.total
			if not seen[o.itemID] then
				seen[o.itemID] = true
				kinds = kinds + 1
				name = o.name or ItemName(o.itemID)
			end
		end
		spent = spent + total
		units = units + qty
		local items = kinds == 1 and ("%dx %s"):format(qty, name) or ("%d items (%d kinds)"):format(qty, kinds)
		history.list:AddClickableCells(function() ShowSession(g) end,
			g.session and date("%y-%m-%d %H:%M", g.start) or "Earlier",
			tostring(#g.orders), items, Money(total))
	end
	history.list:Finish(true)
	history.summary:SetText(("%d sessions, %d items, %s spent"):format(#groups, units, Money(spent)))
	RefreshSession()
end
history:SetScript("OnShow", RefreshHistory)

local function RecordPurchase(itemID, qty, total)
	table.insert(db.history, { time = time(), itemID = itemID, name = C_Item.GetItemNameByID(itemID), qty = qty, total = total,
		session = sessionID, sessionStart = sessionStart })
	while #db.history > MAX_HISTORY do
		table.remove(db.history, 1)
	end
	RefreshHistory()
	RefreshStats()
end

local historyButton = CreateFrame("Button", nil, status, "UIPanelButtonTemplate")
historyButton:SetSize(60, 18)
historyButton:SetPoint("TOPRIGHT", -6, -4)
historyButton:SetText("History")
historyButton:SetScript("OnClick", function() history:SetShown(not history:IsShown()) end)
status.text:SetPoint("BOTTOMRIGHT", status, "TOPRIGHT", -70, -46)

-- Steps -------------------------------------------------------------------------

-- Max Qty: the most bought in one purchase.
function ParseQty(text)
	local n = tonumber((tostring(text or ""):gsub("%s", "")))
	if n and n >= 1 then return math.floor(n) end
	return nil
end

function QtyText(entry)
	return entry.qty and tostring(entry.qty) or ""
end

local PRICE_SORT = { { sortOrder = Enum.AuctionHouseSortOrder.Price, reverseSort = false } }

-- Every search goes through here. The server allows 100 searches a minute, so
-- this holds back at 95 and returns false (callers retry later).
PriceSnipe_search = { times = {} }
function PriceSnipe_Search(itemID)
	local S, now = PriceSnipe_search, GetTime()
	while S.times[1] and now - S.times[1] >= 60 do table.remove(S.times, 1) end
	if #S.times >= 95 then
		if now - (S.warnedAt or 0) > 5 then
			S.warnedAt = now
			DebugLog("LIMIT", ("95 searches in the last 60s, holding %.1fs."):format(60 - (now - S.times[1])))
		end
		return false
	end
	S.times[#S.times + 1] = now
	searchSentAt = now
	C_AuctionHouse.SendSearchQuery(C_AuctionHouse.MakeItemKey(itemID), PRICE_SORT, true)
	return true
end

-- Seconds until the search limit allows another search.
function PriceSnipe_SearchWait()
	local t = PriceSnipe_search.times
	if #t < 95 then return 0 end
	return math.max(0.05, 60 - (GetTime() - t[1]))
end

-- While a match waits for your press, keep re-searching it every RescanDelay()
-- so the offer stays current. The state stays READY_* so a press still buys.
local function ScheduleRefresh()
	local token = stateToken
	C_Timer.After(RescanDelay(), function()
		if not ahOpen or not running or stateToken ~= token or not current or not pending then return end
		if state ~= "READY_BID" and (state ~= "READY_START" or pending.quoteRequested) then return end
		if C_AuctionHouse.IsThrottledMessageSystemReady() and PriceSnipe_Search(current.itemID) then
			refreshing = current.itemID
		end
		-- Superseded as soon as the results change the state.
		ScheduleRefresh()
	end)
end

local function DoSearch()
	refreshing = nil
	bidQueue = {}
	local list = WatchList()
	if #list == 0 then
		if next(db.items) then
			Print("All items are unchecked. Check one in Settings to search for it.")
		else
			Print("No items configured. Use /snipe add <item> <price>")
		end
		return
	end
	if watchIndex > #list then watchIndex = 1 end
	local itemID = list[watchIndex]
	local entry = db.items[itemID]
	current = { itemID = itemID, price = entry.price, qty = entry.qty }

	if not C_AuctionHouse.IsThrottledMessageSystemReady() then
		-- Search as soon as the server is ready instead of needing another press.
		SetState("THROTTLED", "Auction house busy, searching as soon as it's ready...")
		return
	end

	if not PriceSnipe_Search(itemID) then
		SetState("THROTTLED", "Search limit (100 a minute) reached, waiting...")
		local token = stateToken
		C_Timer.After(PriceSnipe_SearchWait(), function()
			if ahOpen and running and stateToken == token and state == "THROTTLED" then DoSearch() end
		end)
		return
	end
	SetState("SEARCHING", ("Searching %s (max %s)..."):format(ItemName(itemID), Money(current.price)))

	local token = stateToken
	local function Retry()
		local wait = PriceSnipe_Old() and PriceSnipe_OLD_TIMES.SEARCH_RETRY or SEARCH_RETRY
		C_Timer.After(wait, function()
			if not ahOpen or not running or stateToken ~= token or state ~= "SEARCHING" then return end
			if C_AuctionHouse.IsThrottledMessageSystemReady() and PriceSnipe_Search(itemID) then
				DebugLog("RETRY", "No search results after " .. wait .. "s, re-sending.")
			end
			Retry()
		end)
	end
	Retry()
end

-- Search automatically, checking each tracked item at most once before
-- waiting for another press or the next automatic re-search.
function AutoSearch(reason)
	if not ahOpen then return end
	if not running then
		SetState("IDLE", STOPPED_TEXT)
		return
	end
	if reason then Print(reason) end
	searchesLeft = #WatchList()
	DoSearch()
end

-- After a failed purchase the auction house reports ready ~0.1s later; a search
-- sent before then is dropped (costing a 0.5s retry), so wait for it.
local function SearchWhenReady(reason)
	if not ahOpen or not running then return AutoSearch(reason) end
	if reason then Print(reason) end
	searchesLeft = #WatchList()
	SetState("THROTTLED")
	local token = stateToken
	C_Timer.After(0.3, function()
		if ahOpen and running and stateToken == token and state == "THROTTLED" then DoSearch() end
	end)
end

local function NothingToBuy(reason)
	local name = ItemName(current.itemID)
	AdvanceWatch()
	searchesLeft = searchesLeft - 1
	if searchesLeft > 0 then
		DoSearch()
		return
	end
	-- Not shown in Activity: auto-refresh repeats this every few tenths of a second.
	DebugLog("NOTHING", ("%s: %s"):format(name, reason))
	SetState("IDLE")
end

-- Quote requests only get an answer when sent from a key press (requests sent
-- from timers or events were never answered), so this is only called from
-- PriceSnipe_Step.
local function StartPurchase()
	C_AuctionHouse.StartCommoditiesPurchase(pending.itemID, pending.qty)
	pending.quoteRequested = true
	pending.quoteSentAt = pending.quoteSentAt or GetTime()
	pricingSince = GetTime()
	SetState("PRICING", "Requesting price quote...")
	local buy, token = pending, stateToken
	C_Timer.After(PriceSnipe_Old() and PriceSnipe_OLD_TIMES.QUOTE_WAIT or QUOTE_WAIT, function()
		if stateToken == token and state == "PRICING" and pending == buy and not buy.quotedAt then
			SetStatus("No price quote yet, press hotkey to re-send.")
		end
	end)
end

local function OfferPurchase(found)
	SetState("READY_START", found .. "\nPress hotkey to BUY.")
	ScheduleRefresh()
end

local function EvaluateCommodities(itemID)
	local num = C_AuctionHouse.GetNumCommoditySearchResults(itemID)
	local money = GetMoney()
	local qty, total = 0, 0
	local tiers, byPrice = {}, {} -- one entry per price point, cheapest first
	local found = {}
	for i = 1, num do
		local r = C_AuctionHouse.GetCommoditySearchResultInfo(itemID, i)
		if not r or r.unitPrice > current.price then break end
		local avail = r.quantity - (r.numOwnerItems or 0)
		if avail > 0 then table.insert(found, { price = r.unitPrice, qty = avail }) end
	end
	aboveMax[itemID] = nil
	for i = 1, num do
		local r = C_AuctionHouse.GetCommoditySearchResultInfo(itemID, i)
		local avail = r and r.quantity - (r.numOwnerItems or 0) or 0
		if r and r.unitPrice > current.price and avail > 0 then
			aboveMax[itemID] = { price = r.unitPrice, qty = avail }
			break
		end
	end
	RecordPrice(itemID, found[1] and found[1].price or aboveMax[itemID] and aboveMax[itemID].price)
	matches[itemID] = found
	RefreshMatches()
	-- Min count: skip the cheapest price point when it has too few for sale. The
	-- auction house always sells cheapest first, so it can't be bought around.
	if db.minCount and found[1] then
		local cheapest = 0
		for _, f in ipairs(found) do
			if f.price == found[1].price then cheapest = cheapest + f.qty end
		end
		if cheapest < db.minCount then
			NothingToBuy(("only %d at %s, under min count %d."):format(cheapest, Money(found[1].price), db.minCount))
			return
		end
	end
	local limit = current.qty
	for i = 1, num do
		local r = C_AuctionHouse.GetCommoditySearchResultInfo(itemID, i)
		-- Only the cheapest price point is bought; never mix prices in one purchase.
		if not r or r.unitPrice > current.price or (tiers[1] and r.unitPrice ~= tiers[1].unitPrice) then break end
		local avail = r.quantity - (r.numOwnerItems or 0)
		if limit then
			avail = math.min(avail, limit - qty)
		end
		avail = math.min(avail, math.floor((money - total) / r.unitPrice))
		if avail > 0 then
			qty = qty + avail
			total = total + avail * r.unitPrice
			local tier = byPrice[r.unitPrice]
			if not tier then
				tier = { unitPrice = r.unitPrice, qty = 0 }
				byPrice[r.unitPrice] = tier
				table.insert(tiers, tier)
			end
			tier.qty = tier.qty + avail
		end
		if (limit and qty >= limit) or (money - total) < r.unitPrice then break end
	end

	if qty == 0 then
		NothingToBuy("nothing at or below " .. Money(current.price) .. " (or not enough gold).")
		return
	end
	pending = { kind = "commodity", itemID = itemID, qty = qty, total = total, expected = total, tiers = tiers }
	OfferPurchase(("Found %d x %s at %s each (%s)."):format(
		qty, ItemName(itemID), Money(tiers[1].unitPrice), Money(total)))
end

function NextBid()
	pending = table.remove(bidQueue, 1)
	SetState("READY_BID", ("Found %d x %s for %s%s.\nPress hotkey to BUY."):format(pending.qty, ItemName(pending.itemID),
		Money(pending.buyout), #bidQueue > 0 and (" (%d more queued)"):format(#bidQueue) or ""))
	ScheduleRefresh()
end

local function EvaluateItems(itemKey)
	local num = C_AuctionHouse.GetNumItemSearchResults(itemKey)
	local found, above = {}, nil
	for i = 1, num do
		local r = C_AuctionHouse.GetItemSearchResultInfo(itemKey, i)
		-- buyoutAmount is already the per-item price for item search results.
		if r and r.buyoutAmount and not r.containsOwnerItem then
			if r.buyoutAmount <= current.price then
				table.insert(found, { kind = "item", auctionID = r.auctionID, buyout = r.buyoutAmount, qty = r.quantity or 1, itemID = current.itemID })
			elseif not above or r.buyoutAmount < above.price then
				above = { price = r.buyoutAmount, qty = r.quantity or 1 }
			end
		end
	end
	aboveMax[current.itemID] = above
	table.sort(found, function(a, b) return a.buyout < b.buyout end)
	local listed = {}
	for i, bid in ipairs(found) do listed[i] = { price = bid.buyout, qty = bid.qty } end
	RecordPrice(current.itemID, found[1] and found[1].buyout or above and above.price)
	matches[current.itemID] = listed
	RefreshMatches()

	-- Only the single cheapest auction is bought (within Max Qty and gold).
	local queue, money, count = {}, GetMoney(), 0
	local limit = found[1] and current.qty
	for _, bid in ipairs(found) do
		if not db.minCount or bid.qty >= db.minCount then -- Min count: skip smaller auctions
			if limit and count + bid.qty > limit then break end
			if bid.buyout > money then break end
			money = money - bid.buyout
			count = count + bid.qty
			table.insert(queue, bid)
			break
		end
	end

	if #queue == 0 then
		NothingToBuy("nothing at or below " .. Money(current.price) .. (db.minCount and (" with " .. db.minCount .. "+") or "") .. " (or not enough gold).")
		return
	end
	bidQueue = queue
	NextBid()
end

-- Chumming ------------------------------------------------------------------------
-- Posting needs a key press like buying, so a due listing is posted by the next
-- hotkey press that has no purchase to make (purchases always come first).

local function ChumWaitLeft()
	local hold = chumTimes.delayUntil - GetTime()
	if not chumLastPost then return math.max(0, hold) end
	return math.max(0, hold, db.chum.interval - (GetTime() - chumLastPost))
end

-- Why Chumming can't list right now; nil when a listing is due.
local function ChumBlocked()
	local c = db.chum
	if not c.enabled then return "off" end
	if not c.itemID or not c.price then return "set an item and a list price" end
	if chumCount >= c.limit then return "session limit reached" end
	if chumPending then return "waiting for the last listing" end
	local wait = ChumWaitLeft()
	if wait <= 0 and GetTime() - chumTimes.lowSeen <= chumTimes.LOW_WINDOW then
		-- Someone else listed at or below our price recently; hold off.
		chumTimes.delayUntil = GetTime() + chumTimes.LOW_DELAY
		wait = chumTimes.LOW_DELAY
		DebugLog("CHUM", ("Listing at or below %s seen in the last %ds, delaying %ds."):format(Money(c.price), chumTimes.LOW_WINDOW, chumTimes.LOW_DELAY))
	end
	if wait > 0 then
		if chumTimes.delayUntil > GetTime() then
			return ("delayed %ds, someone listed at or below your price"):format(math.ceil(wait))
		end
		return ("next listing in %ds"):format(math.ceil(wait))
	end
end

-- Notes when search results show another seller's listing at or below the Chumming price.
function chumTimes.CheckResults(itemID, itemKey)
	local c = db and db.chum
	if not c or not c.enabled or not c.price or c.itemID ~= itemID then return end
	if itemKey then
		for i = 1, C_AuctionHouse.GetNumItemSearchResults(itemKey) do
			local r = C_AuctionHouse.GetItemSearchResultInfo(itemKey, i)
			local each = r and r.buyoutAmount and r.buyoutAmount / math.max(1, r.quantity or 1)
			if each and not r.containsOwnerItem and each <= c.price then chumTimes.lowSeen = GetTime() return end
		end
	else
		for i = 1, C_AuctionHouse.GetNumCommoditySearchResults(itemID) do
			local r = C_AuctionHouse.GetCommoditySearchResultInfo(itemID, i)
			if not r or r.unitPrice > c.price then return end
			if r.quantity - (r.numOwnerItems or 0) > 0 then chumTimes.lowSeen = GetTime() return end
		end
	end
end

local function FindInBags(itemID)
	for bag = 0, NUM_TOTAL_EQUIPPED_BAG_SLOTS or NUM_BAG_SLOTS do
		for slot = 1, C_Container.GetContainerNumSlots(bag) do
			if C_Container.GetContainerItemID(bag, slot) == itemID then
				local info = C_Container.GetContainerItemInfo(bag, slot)
				if not (info and info.isLocked) then
					return ItemLocation:CreateFromBagAndSlot(bag, slot)
				end
			end
		end
	end
end

-- Announces in the feed when the next listing becomes due.
local chumNoticeToken = 0
local function ChumDueNotice()
	chumNoticeToken = chumNoticeToken + 1
	local token = chumNoticeToken
	UpdateHeader()
	if not ahOpen or not db.chum.enabled then return end
	C_Timer.After(ChumWaitLeft() + 0.05, function()
		if token ~= chumNoticeToken or not ahOpen then return end
		if ChumBlocked() then
			if chumTimes.delayUntil > GetTime() then ChumDueNotice() end
			return
		end
		SetStatus(("Chumming: listing due, press hotkey to list %s at %s."):format(ItemName(db.chum.itemID), Money(db.chum.price)))
	end)
end

local function ChumWarn(text)
	DebugLog("CHUM", text)
	if GetTime() - chumTimes.warned >= 10 then
		chumTimes.warned = GetTime()
		Print("Chumming: " .. text)
	end
end

-- Posts the due listing; returns true if it was sent.
local function PostChum()
	local c = db.chum
	local qty = math.min(c.qty, c.limit - chumCount)
	local name = ItemName(c.itemID)
	local count = (C_Item.GetItemCount or GetItemCount)(c.itemID)
	if count < qty then return ChumWarn(("not enough %s in your bags to list %d."):format(name, qty)) end
	local loc = FindInBags(c.itemID)
	if not loc then return ChumWarn("no unlocked " .. name .. " in your bags.") end
	local COMMODITY = Enum.ItemCommodityStatus and Enum.ItemCommodityStatus.Commodity or 2
	local commodity = C_AuctionHouse.GetItemCommodityStatus(loc) == COMMODITY
	local okDeposit, deposit = pcall(function()
		if commodity then return C_AuctionHouse.CalculateCommodityDeposit(c.itemID, CHUM_DURATION, qty) end
		return C_AuctionHouse.CalculateItemDeposit(loc, CHUM_DURATION, qty)
	end)
	if okDeposit and deposit and deposit > GetMoney() then
		return ChumWarn("not enough gold for the " .. Money(deposit) .. " deposit.")
	end
	local ok, err
	if commodity then
		ok, err = pcall(C_AuctionHouse.PostCommodity, loc, CHUM_DURATION, qty, c.price)
	else
		ok, err = pcall(C_AuctionHouse.PostItem, loc, CHUM_DURATION, qty, nil, c.price)
	end
	if not ok then return ChumWarn("could not list " .. name .. " (" .. tostring(err) .. ").") end
	chumCount = chumCount + qty
	RefreshStats()
	chumLastPost = GetTime()
	local post = { itemID = c.itemID, qty = qty, price = c.price, at = GetTime() }
	chumPending = post
	SetStatus(("Chumming: listing %d x %s at %s each (%d/%d this visit%s)."):format(qty, name, Money(c.price),
		chumCount, c.limit, okDeposit and deposit and (", deposit " .. Money(deposit)) or ""))
	C_Timer.After(5, function()
		if chumPending == post then
			chumPending = nil
			DebugLog("CHUM", "No confirmation for the listing.")
			ChumDueNotice()
		end
	end)
	ChumDueNotice()
	return true
end

-- Sends the commodity confirm. Only called with a quote that passed the max-price check.
local function DoConfirm()
	if not C_AuctionHouse.IsThrottledMessageSystemReady() then
		DebugLog("BUSY", "Confirm sent while the auction house is busy.")
	end
	C_AuctionHouse.ConfirmCommoditiesPurchase(pending.itemID, pending.qty)
	confirmedCommodity = pending
	pending.confirmSentAt = GetTime()
	DebugLog("CONFIRM", ("item %s qty %s total %s expected %s since-quote %s since-quote-request %s %s fps %.0f"):format(
		tostring(pending.itemID), tostring(pending.qty), tostring(pending.total), tostring(pending.expected),
		pending.quotedAt and ("%.3fs"):format(GetTime() - pending.quotedAt) or "-",
		pending.quoteSentAt and ("%.3fs"):format(GetTime() - pending.quoteSentAt) or "-", PriceSnipe_NetInfo(), GetFramerate()))
	SetState("BUYING", "Confirming purchase...")
	local buy, token = pending, stateToken
	C_Timer.After(PriceSnipe_Old() and PriceSnipe_OLD_TIMES.CONFIRM_WAIT or CONFIRM_WAIT, function()
		if stateToken == token and state == "BUYING" and confirmedCommodity == buy then
			SetState("READY_CONFIRM", "No answer to the confirm, press hotkey to send it again.")
		end
	end)
end

function PriceSnipe_Step()	if not db then return end
	DebugLog("PRESS", "state=" .. state)
	if not ahOpen then
		Print("Open the auction house first.")
		return
	end

	-- A due Chumming listing uses a press that has nothing to buy.
	if (state == "IDLE" or state == "SEARCHING" or state == "THROTTLED") and not ChumBlocked() and PostChum() then
		return
	end

	-- Quote requests and confirms are sent even while the auction house is busy:
	-- the client sends them as soon as it is ready (a dropped one is re-sent by
	-- the next press). Auction bids still wait for the auction house.
	if state == "READY_BID" and not C_AuctionHouse.IsThrottledMessageSystemReady() then
		SetStatus("Auction house is busy, press hotkey again.")
		return
	end

	-- Presses only buy; refreshing is left to the automatic searches.
	if state == "IDLE" and not running then
		SetStatus(STOPPED_TEXT)
	elseif state == "READY_START" then
		pending.autoConfirm = db.autoConfirm ~= false and not PriceSnipe_Old()
		StartPurchase()
	elseif state == "PRICING" then
		-- Quotes normally arrive in ~0.2s; a later press re-sends the request
		-- (keeping the purchase) instead of starting over.
		if not pending.quotedAt and GetTime() - pricingSince >= (PriceSnipe_Old() and PriceSnipe_OLD_TIMES.QUOTE_RESEND or QUOTE_RESEND) then StartPurchase() end
	elseif state == "READY_CONFIRM" then
		DoConfirm()
	elseif state == "READY_BID" then
		C_AuctionHouse.PlaceBid(pending.auctionID, pending.buyout)
		pendingBids[pending.auctionID] = pending
		SetState("BUYING", "Purchase sent...")
	end
end

-- Auction House tab -------------------------------------------------------------
-- The main window lives in a PriceSnipe tab on the Auction House (via LibAHTab,
-- shared with Auctionator & co). Falls back to a separate window if that fails.

local function AttachToAuctionHouse()
	if status.attached then return true end
	local LibAHTab = LibStub and LibStub("LibAHTab-1-0", true)
	if not LibAHTab or not AuctionHouseFrame or not AuctionHouseFrame.Tabs then return false end
	status:SetParent(AuctionHouseFrame)
	status:ClearAllPoints()
	status:SetPoint("TOPLEFT", AuctionHouseFrame, "TOPLEFT", 8, -28)
	status:SetPoint("BOTTOMRIGHT", AuctionHouseFrame, "BOTTOMRIGHT", -6, 28)
	local ok, err = pcall(LibAHTab.CreateTab, LibAHTab, "PriceSnipe", status, "PriceSnipe")
	if not ok then
		DebugLog("TAB", tostring(err))
		status:SetParent(UIParent)
		status:ClearAllPoints()
		status:SetSize(560, 400)
		status:SetPoint("TOP", UIParent, "TOP", 0, -120)
		return false
	end
	status:SetMovable(false)
	status:SetScript("OnDragStart", nil)
	status:SetScript("OnDragStop", nil)
	status.attached = true
	return true
end

-- Events --------------------------------------------------------------------------

local events = {}

function events.ADDON_LOADED(name)
	if name ~= ADDON_NAME then return end
	PriceSnipeDB = PriceSnipeDB or {}
	db = PriceSnipeDB
	db.items = db.items or {}
	db.history = db.history or {}
	db.debugLog = db.debugLog or {}
	-- 2.2.5: the debug log is off by default; turn off any earlier saved setting once.
	if not db.debugDefaultOff then
		db.debug, db.debugDefaultOff = nil, true
	end
	db.chum = db.chum or {}
	for key, value in pairs(CHUM_DEFAULTS) do
		if not db.chum[key] then db.chum[key] = value end
	end
	DebugLog("LOAD", "PriceSnipe v" .. VERSION .. ", debug " .. (not db.debug and "off" or "on"))
	for _, entry in pairs(db.items) do
		-- Percentage limits were removed; drop saved ones.
		if type(entry.qty) == "string" then entry.qty = nil end
		entry.pct = nil
	end
	frame:UnregisterEvent("ADDON_LOADED")
end

function events.AUCTION_HOUSE_SHOW()
	ahOpen = true
	db.sessionCount = (db.sessionCount or 0) + 1
	sessionID, sessionStart = db.sessionCount, time()
	wipe(matches)
	wipe(aboveMax)
	RefreshMatches()
	running = false
	if startButton then startButton:SetText("Start") end
	chumCount, chumLastPost, chumPending = 0, nil, nil
	chumTimes.lowSeen, chumTimes.delayUntil = 0, 0
	sessionStats.aboveMax, sessionStats.failed = 0, 0
	RefreshStats()
	SetState("IDLE", STOPPED_TEXT)
	if not AttachToAuctionHouse() then status:Show() end
	ChumDueNotice()
end

function events.AUCTION_HOUSE_THROTTLED_SYSTEM_READY()
	lastReadyAt = GetTime()
	if not ahOpen or not running then return end
	if PriceSnipe_Old() then
		if state == "THROTTLED" then DoSearch() end
		return
	end
	local settle = (PriceSnipe_settleUntil or 0) - GetTime()
	if state == "THROTTLED" and settle > 0 then
		-- A search right after a cancelled/failed purchase gets "Internal Auction Error".
		local token = stateToken
		C_Timer.After(settle, function()
			if ahOpen and running and stateToken == token and state == "THROTTLED" then DoSearch() end
		end)
	elseif state == "THROTTLED" then
		DoSearch()
	elseif state == "SEARCHING" and current and lastReadyAt - searchSentAt > 0.02 and GetTime() - (PriceSnipe_lastErrAt or 0) > 0.3 then
		-- Ready before the results came back means the search was dropped
		-- (answered searches always return before the next ready); re-send now.
		if PriceSnipe_Search(current.itemID) then
			DebugLog("RETRY", "Auction house ready before search results, re-sending.")
		end
	elseif state == "IDLE" and idleRescanToken == stateToken then
		AutoSearch()
	end
end

function events.AUCTION_HOUSE_THROTTLED_MESSAGE_DROPPED()
	if state == "PRICING" and pending and not pending.quotedAt then
		pricingSince = 0
		SetStatus("Quote request was dropped by the server, press hotkey to re-send.")
	elseif state == "BUYING" and confirmedCommodity and confirmedCommodity == pending then
		SetState("READY_CONFIRM", "Confirm was dropped by the server, press hotkey to send it again.")
	end
end

function events.AUCTION_HOUSE_CLOSED()
	if state == "PRICING" or state == "READY_CONFIRM" or (state == "READY_START" and pending and pending.quoteRequested) then
		CancelPurchase()
	end
	ahOpen = false
	chumPending = nil
	ChumDueNotice()
	SetState("IDLE")
	status:Hide()
end

function events.AUCTION_HOUSE_AUCTION_CREATED()
	local post = chumPending
	if not post then return end
	chumPending = nil
	SetStatus(("Chumming: listed %d x %s at %s each."):format(post.qty, ItemName(post.itemID), Money(post.price)))
	ChumDueNotice()
end

local function AcceptResults(itemID)
	if not current or itemID ~= current.itemID then return false end
	if state == "SEARCHING" then return true end
	-- Background refresh of an offered match (ignored once you've pressed Buy).
	if refreshing == itemID and (state == "READY_BID" or (state == "READY_START" and pending and not pending.quoteRequested)) then
		refreshing = nil
		return true
	end
	return false
end

function events.COMMODITY_SEARCH_RESULTS_UPDATED(itemID)
	chumTimes.CheckResults(itemID)
	if not AcceptResults(itemID) then return end
	EvaluateCommodities(itemID)
end

function events.ITEM_SEARCH_RESULTS_UPDATED(itemKey)
	if itemKey then chumTimes.CheckResults(itemKey.itemID, itemKey) end
	if not itemKey or not AcceptResults(itemKey.itemID) then return end
	EvaluateItems(itemKey)
end

local function CancelForPriceIncrease(detail)
	-- Cancelling while the server is busy right after a quote gets an Internal Auction Error;
	-- the next quote request replaces the open one anyway.
	if PriceSnipe_Old() or C_AuctionHouse.IsThrottledMessageSystemReady() then
		CancelPurchase()
	else
		DebugLog("CANCEL", "Skipped cancel, auction house busy.")
	end
	if not PriceSnipe_Old() then PriceSnipe_settleUntil = GetTime() + 0.3 end
	sessionStats.aboveMax = sessionStats.aboveMax + 1
	RefreshStats()
	Print("Price went above your max" .. (detail and (" (" .. detail .. ")") or "") .. ", purchase cancelled.")
	AutoSearch()
end

local function InPurchase()
	return state == "PRICING" or state == "READY_CONFIRM" or state == "BUYING"
		or (state == "READY_START" and pending and pending.quoteRequested)
end

local function IsPriceIncreaseText(text)
	if type(text) ~= "string" then return false end
	text = text:lower()
	return text:find("price") and (text:find("increas") or text:find("changed") or text:find("higher"))
end

function events.COMMODITY_PRICE_UPDATED(unitPrice, totalPrice)
	-- The server can re-quote at any point before the purchase completes.
	-- A higher quote is fine as long as it is still within your max price.
	if not InPurchase() or not pending or pending.kind ~= "commodity" then return end
	if not pending.quotedAt and pending.quoteSentAt then
		FeedLog(("Price quote received after %.1fs."):format(GetTime() - pending.quoteSentAt))
	end
	pending.quotedAt = GetTime()
	DebugLog("QUOTE", ("unit %s total %s expected(search) %s qty %s max-unit %s %s"):format(
		tostring(unitPrice), tostring(totalPrice), tostring(pending.expected), tostring(pending.qty), tostring(current.price), PriceSnipe_NetInfo()))
	local limit = pending.qty * current.price
	if unitPrice > current.price or totalPrice > limit or totalPrice > GetMoney() then
		CancelForPriceIncrease(("%s each, max is %s"):format(Money(unitPrice), Money(current.price)))
		return
	end
	-- Listings changed since the search but the quote is still within your max:
	-- go ahead, and log what the server actually quoted.
	if totalPrice ~= pending.expected then
		pending.tiers = { { unitPrice = math.floor(totalPrice / pending.qty), qty = pending.qty, cost = totalPrice } }
	end
	local raised = pending.total and totalPrice > pending.total
	if raised then
		Print(("Price rose to %s (%s each), still within your max of %s."):format(Money(totalPrice), Money(unitPrice), Money(current.price)))
	end
	pending.total = totalPrice
	SetState("READY_CONFIRM", ("%s%d x %s for %s.\nPress hotkey to CONFIRM."):format(
		raised and "Price rose but still OK.\n" or "", pending.qty, ItemName(pending.itemID), Money(totalPrice)))
	-- The quote passed the max check above: confirm after a short wait (confirming
	-- the instant the quote lands failed more often). A hotkey press during the wait
	-- confirms straight away. If the game ignores a confirm that isn't from a key
	-- press, the timeout in DoConfirm puts it back to READY_CONFIRM for a manual press.
	if pending.autoConfirm then
		pending.autoConfirm = nil
		local buy, token = pending, stateToken
		C_Timer.After(PriceSnipe_AUTO_DELAY, function()
			if stateToken ~= token or state ~= "READY_CONFIRM" or pending ~= buy then return end
			DebugLog("AUTO", ("Auto-confirming a quote within max after %.2fs."):format(GetTime() - buy.quotedAt))
			DoConfirm()
		end)
	end
end

-- A "price increased" message without a new quote: drop the old quote and get
-- a fresh one, which is then checked against your max price.
local function RequoteAfterPriceChange()
	if pending and pending.quotedAt and GetTime() - pending.quotedAt < 2 then
		return -- COMMODITY_PRICE_UPDATED already handled this change
	end
	CancelPurchase()
	if pending and pending.kind == "commodity" then
		pending.total = nil
		pending.quotedAt = nil
		pending.quoteRequested = nil
		pending.quoteSentAt = nil
		OfferPurchase("Price changed, re-checking (buys only if still at or below your max).")
	else
		AutoSearch("Price changed, refreshing.")
	end
end

-- Catch "price has increased" messages shown as errors or system chat.
function events.UI_ERROR_MESSAGE(_, text)
	if state == "BUYING" and pending and pending.kind == "item" then
		pendingBids[pending.auctionID] = nil
		Print("Could not buy that auction" .. (text and (" (" .. tostring(text) .. ")") or "") .. ".")
		if #bidQueue > 0 then NextBid() else AutoSearch() end
		return
	end
	if InPurchase() and IsPriceIncreaseText(text) then
		RequoteAfterPriceChange()
		return
	end
	-- An error right after a Chumming post means the listing failed.
	if chumPending and GetTime() - chumPending.at < 3 then
		local post = chumPending
		chumPending = nil
		chumCount = math.max(0, chumCount - post.qty)
		Print("Chumming: listing failed" .. (text and (" (" .. tostring(text) .. ")") or "") .. ".")
		ChumDueNotice()
	end
end

function events.CHAT_MSG_SYSTEM(text)
	if InPurchase() and IsPriceIncreaseText(text) then RequoteAfterPriceChange() end
end

-- Catch Blizzard's "price increased, accept?" popup: hide it and re-check the price ourselves.
if StaticPopup_Show then
	hooksecurefunc("StaticPopup_Show", function(which, text1)
		if not InPurchase() then return end
		local dialog = StaticPopupDialogs[which]
		local text = dialog and dialog.text
		if (which and which:find("PRICE")) or IsPriceIncreaseText(text) or IsPriceIncreaseText(text1) then
			StaticPopup_Hide(which)
			RequoteAfterPriceChange()
		end
	end)
end

function events.COMMODITY_PRICE_UNAVAILABLE()
	if state ~= "PRICING" then return end
	AutoSearch("Listings no longer available, refreshing.")
end

function events.COMMODITY_PURCHASE_SUCCEEDED()
	local bought = confirmedCommodity
	if not bought then return end
	DebugLog("RESULT", ("SUCCEEDED after %.3fs confirm, %s"):format(GetTime() - (bought.confirmSentAt or GetTime()), PriceSnipe_NetInfo()))
	confirmedCommodity = nil
	for _, tier in ipairs(bought.tiers) do
		local cost = tier.cost or tier.qty * tier.unitPrice
		Print(("Bought %d x %s at %s each, %s total."):format(tier.qty, ItemName(bought.itemID), Money(tier.unitPrice), Money(cost)))
		RecordPurchase(bought.itemID, tier.qty, cost)
	end
	-- A late success can arrive after a dropped/unanswered confirm reopened READY_CONFIRM.
	if state == "BUYING" or (state == "READY_CONFIRM" and pending == bought) then AutoSearch() end
end

function events.AUCTION_HOUSE_PURCHASE_COMPLETED(auctionID)
	local bid = pendingBids[auctionID]
	if not bid then return end
	pendingBids[auctionID] = nil
	Print(("Bought %d x %s at %s each, %s total."):format(bid.qty, ItemName(bid.itemID), Money(math.floor(bid.buyout / math.max(bid.qty, 1))), Money(bid.buyout)))
	RecordPurchase(bid.itemID, bid.qty, bid.buyout)
	if state == "BUYING" and pending == bid then
		if #bidQueue > 0 then NextBid() else AutoSearch() end
	end
end

-- Logged by the generic event hook; these carry the server's error text.
function events.AUCTION_HOUSE_SHOW_ERROR()
	PriceSnipe_lastErrAt = GetTime()
end
function events.UI_INFO_MESSAGE() end
function events.AUCTION_HOUSE_SHOW_FORMATTED_NOTIFICATION() end
function events.COMMODITY_PURCHASE_FAILED()
	local reopened = state == "READY_CONFIRM" and confirmedCommodity and confirmedCommodity == pending
	if confirmedCommodity then
		DebugLog("RESULT", ("FAILED after %.3fs confirm, state %s, %s"):format(
			GetTime() - (confirmedCommodity.confirmSentAt or GetTime()), state, PriceSnipe_NetInfo()))
	end
	confirmedCommodity = nil
	if state ~= "BUYING" and not reopened then return end
	sessionStats.failed = sessionStats.failed + 1
	RefreshStats()
	if PriceSnipe_Old() then return AutoSearch("Purchase failed, refreshing.") end
	PriceSnipe_settleUntil = GetTime() + 0.3
	SearchWhenReady("Purchase failed, refreshing.")
end

frame:SetScript("OnEvent", function(_, event, ...)
	if db and db.debug then
		local args = {}
		for i = 1, select("#", ...) do args[i] = DebugArg((select(i, ...))) end
		DebugLog("EVENT", event .. (#args > 0 and (" " .. table.concat(args, ", ")) or ""))
	end
	events[event](...)
end)
for event in pairs(events) do
	pcall(frame.RegisterEvent, frame, event) -- skip events this client doesn't have
end

-- Settings window -----------------------------------------------------------------

local function ResetStep()
	if state == "PRICING" or state == "READY_CONFIRM" then
		CancelPurchase()
	end
	SetState("IDLE", running and "Reset. Searching again shortly." or STOPPED_TEXT)
end

-- Copper as text that ParsePrice reads back, e.g. 1g2s50c.
local function PriceText(copper)
	local g, s, c = math.floor(copper / 10000), math.floor(copper / 100) % 100, copper % 100
	local text = (g > 0 and g .. "g" or "") .. (s > 0 and s .. "s" or "") .. (c > 0 and c .. "c" or "")
	return text ~= "" and text or "0c"
end

local function CreateInput(parent, width, numeric)
	local box = CreateFrame("EditBox", nil, parent, "InputBoxTemplate")
	box:SetSize(width, 20)
	box:SetAutoFocus(false)
	box:SetNumeric(numeric or false)
	box:SetScript("OnEscapePressed", function(self)
		self.cancelled = true
		self:ClearFocus()
	end)
	box:SetScript("OnEnterPressed", box.ClearFocus)
	box:SetScript("OnEditFocusLost", function(self)
		if self.cancelled then
			self.cancelled = nil
			if self.revert then self.revert(self) end
		elseif self.commit then
			self.commit(self)
		end
	end)
	return box
end

local settings = CreateFrame("Frame", "PriceSnipeSettings", UIParent, "BasicFrameTemplateWithInset")
settings:SetSize(530, 496)
settings:SetPoint("CENTER")
settings:SetFrameStrata("DIALOG")
settings:SetMovable(true)
settings:EnableMouse(true)
settings:RegisterForDrag("LeftButton")
settings:SetScript("OnDragStart", settings.StartMoving)
settings:SetScript("OnDragStop", settings.StopMovingOrSizing)
settings:Hide()
tinsert(UISpecialFrames, "PriceSnipeSettings")
settings.title = settings:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
settings.title:SetPoint("TOP", 0, -5)
settings.title:SetText("PriceSnipe v" .. VERSION .. " - Settings")

-- Help window ---------------------------------------------------------------------

local H = "|cffffd100"
local HELP_TEXT = table.concat({
	H .. "What PriceSnipe does|r",
	"PriceSnipe buys items on the auction house at or below a max price you set (for example Linen Cloth at 25c each). Each press of your hotkey (or the Buy button on the PriceSnipe tab, or /snipe buy) buys: searching happens automatically, then one press requests the price quote (Buy Now) and one more confirms it. Every purchase is saved to the order history, grouped into trade sessions (one per auction house visit).",
	"",
	H .. "Buying logic|r",
	"1. Searching is automatic once you press Start on the PriceSnipe tab (it is stopped each time the auction house opens and when you switch to another Auction House tab; Stop pauses it and cancels an unconfirmed purchase): right after Start, after every purchase or cancel, and every 0.55 seconds by default (also while a match waits for your press, so it stays current). The hotkey never refreshes; it only buys. Tracked items are checked in item ID order; if one has nothing to buy, the next is searched straight away. If the auction house is busy, the search waits and runs as soon as it is ready.",
	"2. Only the cheapest listing is bought, and only if it is at or below your max price. Listings at a different price are never mixed into the same purchase; they are picked up by the next search.",
	"3. The quantity is limited by the item's Max Qty (if set) and your gold. Max Qty is the most bought in one purchase (e.g. 200). Your own auctions are skipped.",
	"4. Press to request the price quote (Buy Now); it normally arrives in about 0.2s. If it does not, press again to re-send it.",
	"5. Press: confirm. If the price changed since the search but is still at or below your max price (and affordable), the purchase goes ahead at the new price. If it is above your max or more than you can afford, the purchase is cancelled and the item is searched again.",
	"6. If a \"price has increased\" message or popup appears, the new quote is checked against your max price: within it, the purchase continues; otherwise it is cancelled.",
	"7. Non-stackable items (gear etc.): the single cheapest auction at or below your max is bought per purchase.",
	"8. After a purchase the same item is searched again right away, so the next press confirms the next purchase.",
	"",
	H .. "PriceSnipe tab|r",
	"A PriceSnipe tab at the bottom of the Auction House window, next to Buy/Sell/Auctions. Start/Stop turns automatic searching on and off; Buy is the same as the hotkey. Switching to another tab stops searching. Matching auctions lists every listing at or below your max price for each tracked item (from its latest search; the green price is the one the next purchase takes from), plus the cheapest listing above your max price in grey for reference (never bought). Next to it, a line graph plots the lowest listed price of a tracked item over the last 10 minutes, with your max price as an orange line (click the graph to switch items). Activity (bottom left) is a live feed of searches, quotes, purchases and messages, color coded: |cff40ff40green|r purchases made, |cffcc80ffpurple|r Chumming listings made, |cffff4040red|r failed or cancelled, |cffff9933orange|r retries and price changes, |cff66ccffblue|r buying in progress, |cffffd100gold|r Chumming, |cffa0a0a0grey|r searching. Trade session (bottom right) shows stats for this auction house visit: purchases, gold spent and average price, missed trades (quotes above your max and failed confirms), win rate, Chumming listings, and the average price paid per item.",
	"",
	H .. "Settings window|r",
	"Tracked items: the checkbox turns searching for an item on or off (unchecked items stay in the list but are ignored). Edit Max Price and Max Qty (purchase limit, blank = no limit) or remove items. Add item: click the item box while holding an item on your cursor, shift-click an item, or type an ID or exact name, plus a price and optional Max Qty. Also: open/clear history, reset the current step, show/hide the minimap button, set the auto-refresh delay (Refresh, in seconds; blank = default 0.55) and set the hotkey (click, press a key; Esc cancels, right-click clears).",
	"",
	H .. "Chumming|r",
	"Lists an item at a price you choose every so often, to drive the average listing price down. In Settings > Chumming set the Item, the List Price (per item), the Amount per listing (default 1), the Session Max (most items listed per auction house visit, default 10) and Every (seconds between listings, default 30), then check Enabled. The game only allows posting from a key press, so when a listing is due (shown in Activity) the next hotkey press that has nothing to buy posts it; purchases always come first. If a search shows someone else's listing at or below your List Price within 5 seconds of a listing coming due, the listing is held for 10 seconds (searches only cover tracked items, so track the Chumming item for this to work). Listings last 12 hours and need the items in your bags and gold for the deposit. The count starts over each time you open the auction house.",
	"",
	H .. "Commands (/snipe or /pricesnipe)|r",
	"/snipe add <item> <price> [maxQty]  - track an item (item = link, ID or \"Exact Name\"; price = 25, 25c, 1s50c, 2g; e.g. 200)",
	"/snipe remove <item>  - stop tracking an item",
	"/snipe list  - list tracked items",
	"/snipe buy  - same as the hotkey (usable in a macro)",
	"/snipe reset  - cancel the current step",
	"/snipe start | stop  - start/stop automatic searching (same as the Start/Stop button)",
	"/snipe history  - open the order history",
	"/snipe history clear  - erase the order history",
	"/snipe settings  - open the settings window",
	"/snipe chum [on | off]  - turn Chumming on or off, or show its status",
	"/snipe minimap  - show/hide the minimap button",
	"/snipe mincount [<n> | off]  - skip listings with fewer than n for sale",
	"/snipe logic [current | 2.2.1]  - switch buying logic between the current version and 2.2.1",
	"/snipe debug [on | off | clear]  - debug log (off by default). /reload saves it; run Export-DebugLog.ps1 in the PriceSnipe folder to write it to a text file",
	"",
	H .. "Minimap button|r",
	"Left-click: settings. Right-click: order history. Drag to move.",
}, "\n")

local helpFrame = CreateFrame("Frame", "PriceSnipeHelp", UIParent, "BasicFrameTemplateWithInset")
helpFrame:SetSize(440, 460)
helpFrame:SetPoint("TOPLEFT", settings, "TOPRIGHT", 4, 0)
helpFrame:SetFrameStrata("DIALOG")
helpFrame:SetMovable(true)
helpFrame:EnableMouse(true)
helpFrame:RegisterForDrag("LeftButton")
helpFrame:SetScript("OnDragStart", helpFrame.StartMoving)
helpFrame:SetScript("OnDragStop", helpFrame.StopMovingOrSizing)
helpFrame:Hide()
tinsert(UISpecialFrames, "PriceSnipeHelp")
helpFrame.title = helpFrame:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
helpFrame.title:SetPoint("TOP", 0, -5)
helpFrame.title:SetText("PriceSnipe v" .. VERSION .. " - Help")

local helpScroll = CreateFrame("ScrollFrame", nil, helpFrame, "UIPanelScrollFrameTemplate")
helpScroll:SetPoint("TOPLEFT", 14, -32)
helpScroll:SetPoint("BOTTOMRIGHT", -32, 12)
local helpContent = CreateFrame("Frame", nil, helpScroll)
helpContent:SetSize(390, 1)
helpScroll:SetScrollChild(helpContent)
local helpText = helpContent:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
helpText:SetPoint("TOPLEFT")
helpText:SetWidth(390)
helpText:SetJustifyH("LEFT")
helpText:SetSpacing(2)
helpText:SetText(HELP_TEXT)
helpScroll:SetScript("OnSizeChanged", function(_, width)
	helpContent:SetWidth(width)
	helpText:SetWidth(width)
	helpContent:SetHeight(helpText:GetStringHeight() + 8)
end)
helpFrame:SetScript("OnShow", function() helpContent:SetHeight(helpText:GetStringHeight() + 8) end)

local helpButton = CreateFrame("Button", nil, settings, "UIPanelButtonTemplate")
helpButton:SetSize(60, 20)
helpButton:SetPoint("TOPRIGHT", -14, -28)
helpButton:SetText("Help")
helpButton:SetScript("OnClick", function() helpFrame:SetShown(not helpFrame:IsShown()) end)
settings:HookScript("OnHide", function() helpFrame:Hide() end)

local trackedLabel = settings:CreateFontString(nil, "OVERLAY", "GameFontNormal")
trackedLabel:SetPoint("TOPLEFT", 14, -32)
trackedLabel:SetText("Tracked items")

-- Columns: item, max price, max quantity per purchase, remove button.
local SETTINGS_COLUMNS = { 150, 86, 60 }
AddColumnTitles(settings, SETTINGS_COLUMNS, { "Item", "Max Price", "Max Qty" }, 14, -52, 32)

local ITEM_ROW_HEIGHT = 24
local itemScroll = CreateFrame("ScrollFrame", nil, settings, "UIPanelScrollFrameTemplate")
itemScroll:SetPoint("TOPLEFT", 14, -70)
itemScroll:SetPoint("BOTTOMRIGHT", -32, 266)
local itemContent = CreateFrame("Frame", nil, itemScroll)
itemContent:SetSize(1, 1)
itemScroll:SetScrollChild(itemContent)
itemScroll:SetScript("OnSizeChanged", function(_, width) itemContent:SetWidth(width) end)

local emptyText = itemContent:CreateFontString(nil, "OVERLAY", "GameFontDisable")
emptyText:SetPoint("TOPLEFT", 4, -6)
emptyText:SetText("No items tracked yet. Add one below.")

local itemRows = {}
local RefreshSettings

local function ItemRow(index)
	local row = itemRows[index]
	if row then return row end
	row = CreateFrame("Frame", nil, itemContent)
	row:SetHeight(ITEM_ROW_HEIGHT)
	row:SetPoint("TOPLEFT", 0, -(index - 1) * ITEM_ROW_HEIGHT)
	row:SetPoint("RIGHT")

	-- Checked = searched for; unchecked = kept in the list but ignored.
	row.check = CreateFrame("CheckButton", nil, row, "UICheckButtonTemplate")
	row.check:SetSize(22, 22)
	row.check:SetPoint("LEFT", -2, 0)
	row.check:SetScript("OnClick", function(box)
		local entry = db.items[row.itemID]
		if not entry then return end
		entry.disabled = not box:GetChecked() or nil
		Print(("%s %s."):format(ItemName(row.itemID), entry.disabled and "ignored" or "tracked"))
		RefreshMatches()
		RefreshSettings()
	end)
	row.check:SetScript("OnEnter", function(box)
		GameTooltip:SetOwner(box, "ANCHOR_RIGHT")
		GameTooltip:SetText("Track this item")
		GameTooltip:AddLine("Checked: searched for and bought. Unchecked: ignored but kept in the list.", 1, 1, 1, true)
		GameTooltip:Show()
	end)
	row.check:SetScript("OnLeave", GameTooltip_Hide)

	row.name = row:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
	row.name:SetPoint("LEFT", 22, 0)
	row.name:SetWidth(SETTINGS_COLUMNS[1] - 22)
	row.name:SetJustifyH("LEFT")
	row.name:SetWordWrap(false)

	local x = SETTINGS_COLUMNS[1] + COLUMN_GAP
	row.price = CreateInput(row, SETTINGS_COLUMNS[2] - 8)
	row.price:SetPoint("LEFT", x + 6, 0)
	row.price.revert = function(box) box:SetText(PriceText(db.items[row.itemID].price)) end
	row.price.commit = function(box)
		local entry = db.items[row.itemID]
		if not entry then return end
		local price = ParsePrice(box:GetText())
		if price and price > 0 then
			if price ~= entry.price then
				entry.price = price
				Print(("%s max price set to %s."):format(ItemName(row.itemID), Money(price)))
				UpdateHeader()
			end
		else
			Print("Invalid price. Examples: 25, 25c, 1s50c, 2g")
		end
		box:SetText(PriceText(entry.price))
	end

	x = x + SETTINGS_COLUMNS[2] + COLUMN_GAP
	row.qty = CreateInput(row, SETTINGS_COLUMNS[3] - 8)
	row.qty:SetPoint("LEFT", x + 6, 0)
	row.qty.revert = function(box) box:SetText(db.items[row.itemID].qty or "") end
	row.qty.commit = function(box)
		local entry = db.items[row.itemID]
		if not entry then return end
		local qty = ParseQty(box:GetText())
		if qty ~= entry.qty then
			entry.qty = qty
			Print(("%s max quantity per purchase: %s."):format(ItemName(row.itemID), qty or "no limit"))
		end
		box:SetText(entry.qty or "")
	end

	x = x + SETTINGS_COLUMNS[3] + COLUMN_GAP
	row.remove = CreateFrame("Button", nil, row, "UIPanelButtonTemplate")
	row.remove:SetSize(64, 20)
	row.remove:SetPoint("LEFT", x, 0)
	row.remove:SetText("Remove")
	row.remove:SetScript("OnClick", function()
		db.items[row.itemID] = nil
		Print("Removed " .. ItemName(row.itemID) .. ".")
		RefreshSettings()
	end)

	itemRows[index] = row
	return row
end

-- Add item ---------------------------------------------------------------------

local addLabel = settings:CreateFontString(nil, "OVERLAY", "GameFontNormal")
addLabel:SetPoint("BOTTOMLEFT", 14, 242)
addLabel:SetText("Add item")

local addItem = CreateInput(settings, SETTINGS_COLUMNS[1] - 8)
addItem:SetPoint("BOTTOMLEFT", 20, 216)
local addPrice = CreateInput(settings, SETTINGS_COLUMNS[2] - 8)
addPrice:SetPoint("LEFT", addItem, "RIGHT", COLUMN_GAP + 8, 0)
local addQty = CreateInput(settings, SETTINGS_COLUMNS[3] - 8)
addQty:SetPoint("LEFT", addPrice, "RIGHT", COLUMN_GAP + 8, 0)
local addButton = CreateFrame("Button", nil, settings, "UIPanelButtonTemplate")
addButton:SetSize(64, 20)
addButton:SetPoint("LEFT", addQty, "RIGHT", COLUMN_GAP, 0)
addButton:SetText("Add")

local addHint = settings:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
addHint:SetPoint("TOPLEFT", addItem, "BOTTOMLEFT", -6, -4)
addHint:SetPoint("RIGHT", settings, "RIGHT", -14, 0)
addHint:SetJustifyH("LEFT")
addHint:SetText("Item: click here holding an item, shift-click an item, or type an ID or exact name.\n"
	.. "Price examples: 25, 25c, 1s50c, 2g.  Max Qty (e.g. 200) is the most bought per purchase. Blank = no limit.")

-- Shift-clicking an item while an item box has focus puts its link there.
local itemBoxes = { addItem }
local function InsertItemLink(link)
	if type(link) ~= "string" or not link:find("|Hitem:") then return end
	for _, box in ipairs(itemBoxes) do
		if box:HasFocus() then
			box:SetText(link)
			box:SetCursorPosition(#link)
			return true
		end
	end
end
if ChatEdit_InsertLink then hooksecurefunc("ChatEdit_InsertLink", InsertItemLink) end

-- Clicking (or dropping onto) the item box while holding an item on the cursor
-- writes the item's name there and puts the item back.
local function DropCursorItem(box)
	local kind, itemID, link = GetCursorInfo()
	if kind ~= "item" or not itemID then return end
	local name = C_Item.GetItemInfo(itemID) or (link and link:match("%[(.-)%]"))
	ClearCursor()
	if not name then return end
	box:SetText(name)
	box:SetCursorPosition(#name)
	box.droppedName, box.droppedID = name, itemID
end

-- Item from an item box: link, ID, exact name, or a dropped item.
local function BoxItemID(box)
	local text = strtrim(box:GetText())
	local itemID = ParseItem(text)
	if not itemID and box.droppedID and text == box.droppedName then
		itemID = box.droppedID
	end
	if not itemID and text ~= "" then
		itemID = C_Item.GetItemInfoInstant(text)
	end
	return itemID, text
end
addItem:HookScript("OnMouseDown", DropCursorItem)
addItem:HookScript("OnReceiveDrag", DropCursorItem)

local function AddFromInputs()
	local itemID = BoxItemID(addItem)
	if not itemID then
		Print("Unknown item. Shift-click an item, use an itemID, or the exact item name.")
		return
	end
	local price = ParsePrice(addPrice:GetText())
	if not price or price <= 0 then
		Print("Invalid price. Examples: 25, 25c, 1s50c, 2g")
		return
	end
	local entry = { price = price, qty = ParseQty(addQty:GetText()) }
	db.items[itemID] = entry
	local limit = QtyText(entry)
	Print(("Watching %s at %s or less%s."):format(ItemName(itemID), Money(price),
		limit ~= "" and (", max " .. limit .. " per purchase") or ""))
	addItem:SetText("")
	addPrice:SetText("")
	addQty:SetText("")
	addItem:ClearFocus()
	addPrice:ClearFocus()
	addQty:ClearFocus()
	RefreshSettings()
end
addButton:SetScript("OnClick", AddFromInputs)
addQty:SetScript("OnEnterPressed", AddFromInputs)
addItem:SetScript("OnTabPressed", function() addPrice:SetFocus() end)
addPrice:SetScript("OnTabPressed", function() addQty:SetFocus() end)
addQty:SetScript("OnTabPressed", function() addItem:SetFocus() end)

-- Chumming settings -----------------------------------------------------------------

local chumLabel = settings:CreateFontString(nil, "OVERLAY", "GameFontNormal")
chumLabel:SetPoint("BOTTOMLEFT", 14, 160)
chumLabel:SetText("Chumming")

local chumEnable = CreateFrame("CheckButton", nil, settings, "UICheckButtonTemplate")
chumEnable:SetSize(22, 22)
chumEnable:SetPoint("LEFT", chumLabel, "RIGHT", 8, 0)
chumEnable.label = chumEnable:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
chumEnable.label:SetPoint("LEFT", chumEnable, "RIGHT", 2, 0)
chumEnable.label:SetText("Enabled")
chumEnable:SetScript("OnEnter", function(self)
	GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
	GameTooltip:SetText("Chumming")
	GameTooltip:AddLine("Lists the item at your list price every interval to drive the average listing price down. A due listing is posted by the next hotkey press that has nothing to buy (purchases come first).", 1, 1, 1, true)
	GameTooltip:Show()
end)
chumEnable:SetScript("OnLeave", GameTooltip_Hide)

local function ChumInput(width, title, numeric, x)
	local box = CreateInput(settings, width, numeric)
	box:SetPoint("BOTTOMLEFT", x, 112)
	box.title = settings:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
	box.title:SetPoint("BOTTOMLEFT", box, "TOPLEFT", -4, 2)
	box.title:SetText(title)
	return box
end
local chumItem = ChumInput(140, "Item", false, 20)
local chumPrice = ChumInput(70, "List Price", false, 182)
local chumQty = ChumInput(40, "Amount", true, 274)
local chumLimit = ChumInput(50, "Session Max", true, 336)
local chumInterval = ChumInput(50, "Every (sec)", false, 408)
tinsert(itemBoxes, chumItem)
chumItem:HookScript("OnMouseDown", DropCursorItem)
chumItem:HookScript("OnReceiveDrag", DropCursorItem)

local chumStatus = settings:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
chumStatus:SetPoint("BOTTOMLEFT", 14, 88)
chumStatus:SetPoint("RIGHT", settings, "RIGHT", -14, 0)
chumStatus:SetJustifyH("LEFT")

local function UpdateChumStatus()
	local c = db.chum
	local text
	if not c.enabled then
		text = "Off. Check Enabled to list the item every interval."
	elseif not ahOpen then
		text = "Lists while the auction house is open."
	else
		text = ("Listed %d/%d this visit. %s."):format(chumCount, c.limit,
			(ChumBlocked() or "Listing due, press hotkey"):gsub("^%l", string.upper))
	end
	chumStatus:SetText(text)
end

local function RefreshChum()
	local c = db.chum
	chumEnable:SetChecked(c.enabled or false)
	if not chumItem:HasFocus() then
		chumItem:SetText(c.itemID and ItemName(c.itemID) or "")
		chumItem:SetCursorPosition(0)
	end
	if not chumPrice:HasFocus() then chumPrice:SetText(c.price and PriceText(c.price) or "") end
	if not chumQty:HasFocus() then chumQty:SetText(c.qty) end
	if not chumLimit:HasFocus() then chumLimit:SetText(c.limit) end
	if not chumInterval:HasFocus() then chumInterval:SetText(("%g"):format(c.interval)) end
	UpdateChumStatus()
end

local function ChumChanged()
	RefreshChum()
	ChumDueNotice()
end

chumEnable:SetScript("OnClick", function(self)
	db.chum.enabled = self:GetChecked() or nil
	Print("Chumming " .. (db.chum.enabled and "on." or "off."))
	ChumChanged()
end)
chumItem.revert = RefreshChum
chumItem.commit = function(box)
	local itemID, text = BoxItemID(box)
	if text == "" then
		db.chum.itemID = nil
	elseif itemID then
		if itemID ~= db.chum.itemID then
			db.chum.itemID = itemID
			Print("Chumming item set to " .. ItemName(itemID) .. ".")
		end
	elseif not (db.chum.itemID and text == ItemName(db.chum.itemID)) then
		Print("Unknown item. Shift-click an item, use an itemID, or the exact item name.")
	end
	ChumChanged()
end
chumPrice.revert = RefreshChum
chumPrice.commit = function(box)
	local price = ParsePrice(box:GetText())
	if price and price > 0 then
		if price ~= db.chum.price then
			db.chum.price = price
			Print("Chumming list price set to " .. Money(price) .. " each.")
		end
	else
		Print("Invalid price. Examples: 25, 25c, 1s50c, 2g")
	end
	ChumChanged()
end
local function ChumNumber(key, min, max, what)
	return function(box)
		local text = strtrim(box:GetText())
		local value = tonumber(text)
		if text == "" then
			db.chum[key] = CHUM_DEFAULTS[key]
		elseif value and value >= min and value <= max then
			db.chum[key] = value
		else
			Print(("%s must be between %g and %g."):format(what, min, max))
		end
		ChumChanged()
	end
end
chumQty.revert, chumQty.commit = RefreshChum, ChumNumber("qty", 1, 10000, "Amount per listing")
chumLimit.revert, chumLimit.commit = RefreshChum, ChumNumber("limit", 1, 100000, "Session max")
chumInterval.revert, chumInterval.commit = RefreshChum, ChumNumber("interval", 1, 3600, "Interval")

local chumTabOrder = { chumItem, chumPrice, chumQty, chumLimit, chumInterval }
for i, box in ipairs(chumTabOrder) do
	box:SetScript("OnTabPressed", function() chumTabOrder[i % #chumTabOrder + 1]:SetFocus() end)
end

local CHUM_TIPS = {
	[chumItem] = { "Item", "The item to list. Click here holding an item, shift-click an item, or type an ID or exact name." },
	[chumPrice] = { "List Price", "Price per item, e.g. 25, 25c, 1s50c, 2g." },
	[chumQty] = { "Amount", "Items per listing (default 1)." },
	[chumLimit] = { "Session Max", "Most items listed per auction house visit (default 10)." },
	[chumInterval] = { "Every (sec)", "Seconds between listings (default 30). Listings are 12 hours." },
}
for box, tip in pairs(CHUM_TIPS) do
	box:SetScript("OnEnter", function(self)
		GameTooltip:SetOwner(self, "ANCHOR_TOP")
		GameTooltip:SetText(tip[1])
		GameTooltip:AddLine(tip[2], 1, 1, 1, true)
		GameTooltip:Show()
	end)
	box:SetScript("OnLeave", GameTooltip_Hide)
end

settings:HookScript("OnShow", RefreshChum)
local chumElapsed = 0
chumStatus.ticker = CreateFrame("Frame", nil, settings)
chumStatus.ticker:SetScript("OnUpdate", function(_, elapsed)
	chumElapsed = chumElapsed + elapsed
	if chumElapsed < 0.5 then return end
	chumElapsed = 0
	UpdateChumStatus()
end)

-- Actions ----------------------------------------------------------------------

local actionsLabel = settings:CreateFontString(nil, "OVERLAY", "GameFontNormal")
actionsLabel:SetPoint("BOTTOMLEFT", 14, 60)
actionsLabel:SetText("Actions")

local function ActionButton(text, width, onClick)
	local button = CreateFrame("Button", nil, settings, "UIPanelButtonTemplate")
	button:SetSize(width, 22)
	button:SetText(text)
	button:SetScript("OnClick", onClick)
	return button
end

local openHistory = ActionButton("Order History", 110, function() history:SetShown(not history:IsShown()) end)
openHistory:SetPoint("BOTTOMLEFT", 14, 34)

StaticPopupDialogs.PRICESNIPE_CLEAR_HISTORY = {
	text = "Erase the PriceSnipe order history?",
	button1 = YES,
	button2 = NO,
	OnAccept = function()
		wipe(db.history)
		RefreshHistory()
		Print("Order history cleared.")
	end,
	timeout = 0,
	whileDead = true,
	hideOnEscape = true,
}
local clearHistory = ActionButton("Clear History", 110, function() StaticPopup_Show("PRICESNIPE_CLEAR_HISTORY") end)
clearHistory:SetPoint("LEFT", openHistory, "RIGHT", 8, 0)

local resetButton = ActionButton("Reset Step", 110, function()
	ResetStep()
	Print("Current step reset.")
end)
resetButton:SetPoint("LEFT", clearHistory, "RIGHT", 8, 0)

-- Hotkey: click the button, then press the key (with Shift/Ctrl/Alt if wanted).
-- Escape cancels, right-click clears. Saved like a normal key binding.
local BINDING = "PRICESNIPE_STEP"
local IGNORED_KEYS = {
	LSHIFT = true, RSHIFT = true, LCTRL = true, RCTRL = true, LALT = true, RALT = true,
	LMETA = true, RMETA = true, UNKNOWN = true,
}

local hotkeyLabel = settings:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
hotkeyLabel:SetPoint("BOTTOMLEFT", 14, 12)
hotkeyLabel:SetText("Hotkey:")

local hotkeyButton = CreateFrame("Button", nil, settings, "UIPanelButtonTemplate")
hotkeyButton:SetSize(140, 20)
hotkeyButton:SetPoint("LEFT", hotkeyLabel, "RIGHT", 6, 0)
hotkeyButton:RegisterForClicks("LeftButtonUp", "RightButtonUp")

local bindingText = settings:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
bindingText:SetPoint("LEFT", hotkeyButton, "RIGHT", 8, 0)
bindingText:SetPoint("RIGHT", settings, "RIGHT", -14, 0)
bindingText:SetJustifyH("LEFT")

local function UpdateHotkeyButton()
	local key = GetBindingKey(BINDING)
	if hotkeyButton.capturing then
		hotkeyButton:SetText("|cffffd100Press a key...|r")
		bindingText:SetText("Esc to cancel")
	else
		hotkeyButton:SetText(key and GetBindingText(key) or "|cffff6060Not set|r")
		bindingText:SetText("Click to change, right-click to clear")
	end
end

-- Setting an OnKeyDown script makes WoW enable keyboard input on the frame, so the
-- handler is only attached while waiting for a key and removed again afterwards.
local function StopCapture()
	hotkeyButton.capturing = nil
	hotkeyButton:SetScript("OnKeyDown", nil)
	hotkeyButton:EnableKeyboard(false)
	UpdateHotkeyButton()
end

local function SetHotkey(key)
	if InCombatLockdown() then
		Print("Can't change key bindings in combat.")
		return
	end
	for _, old in ipairs({ GetBindingKey(BINDING) }) do
		SetBinding(old)
	end
	if key then
		local previous = GetBindingAction(key)
		SetBinding(key, BINDING)
		if previous and previous ~= "" and previous ~= BINDING then
			Print(("%s was bound to %s; it now runs PriceSnipe."):format(GetBindingText(key), GetBindingName(previous) or previous))
		else
			Print("Hotkey set to " .. GetBindingText(key) .. ".")
		end
	else
		Print("Hotkey cleared.")
	end
	SaveBindings(GetCurrentBindingSet())
end

local function CaptureKey(self, key)
	if IGNORED_KEYS[key] then return end
	if key == "ESCAPE" then
		StopCapture()
		return
	end
	local combo = (IsAltKeyDown() and "ALT-" or "") .. (IsControlKeyDown() and "CTRL-" or "")
		.. (IsShiftKeyDown() and "SHIFT-" or "") .. key
	StopCapture()
	SetHotkey(combo)
	UpdateHotkeyButton()
end

hotkeyButton:SetScript("OnClick", function(self, mouseButton)
	if mouseButton == "RightButton" then
		StopCapture()
		SetHotkey(nil)
		UpdateHotkeyButton()
		return
	end
	if self.capturing then
		StopCapture()
		return
	end
	if InCombatLockdown() then
		Print("Can't change key bindings in combat.")
		return
	end
	self.capturing = true
	self:SetScript("OnKeyDown", CaptureKey)
	self:EnableKeyboard(true)
	self:SetPropagateKeyboardInput(false)
	UpdateHotkeyButton()
end)
StopCapture()

settings:HookScript("OnHide", StopCapture)

function RefreshSettings()
	UpdateHeader()
	if not settings:IsShown() or not db then return end
	local list = WatchList(true)
	for _, row in ipairs(itemRows) do row:Hide() end
	for i, itemID in ipairs(list) do
		local row = ItemRow(i)
		local entry = db.items[itemID]
		row.itemID = itemID
		row.check:SetChecked(not entry.disabled)
		row.name:SetText(entry.disabled and Grey(ItemName(itemID)) or ItemName(itemID))
		if not row.price:HasFocus() then row.price:SetText(PriceText(entry.price)) end
		if not row.qty:HasFocus() then row.qty:SetText(entry.qty or "") end
		row:Show()
	end
	emptyText:SetShown(#list == 0)
	itemContent:SetHeight(math.max(#list * ITEM_ROW_HEIGHT, 1))
	UpdateHotkeyButton()
end
settings:HookScript("OnShow", RefreshSettings)

-- Item names load asynchronously; show them once they arrive.
settings:RegisterEvent("GET_ITEM_INFO_RECEIVED")
settings:RegisterEvent("UPDATE_BINDINGS")
settings:SetScript("OnEvent", function(self, event)
	if event == "GET_ITEM_INFO_RECEIVED" and status:IsShown() then UpdateHeader() end
	if self:IsShown() then
		RefreshSettings()
		RefreshChum()
	end
end)

local settingsButton = CreateFrame("Button", nil, status, "UIPanelButtonTemplate")
settingsButton:SetSize(60, 18)
settingsButton:SetPoint("TOPRIGHT", -6, -22)
settingsButton:SetText("Settings")
settingsButton:SetScript("OnClick", function() settings:SetShown(not settings:IsShown()) end)

-- Start/Stop automatic searching. Stopping cancels a purchase that hasn't been confirmed yet.
local function SetRunning(on)
	if on and not ahOpen then
		Print("Open the auction house first.")
		return
	end
	if on and status.attached and not status:IsVisible() then
		Print("Open the PriceSnipe tab first.")
		return
	end
	running = on
	startButton:SetText(on and "Stop" or "Start")
	if on then
		Print("Started searching.")
		AutoSearch()
	else
		if state == "PRICING" or state == "READY_CONFIRM" or (state == "READY_START" and pending and pending.quoteRequested) then
			CancelPurchase()
		end
		refreshing = nil
		if ahOpen then
			Print("Stopped searching.")
			SetState("IDLE", STOPPED_TEXT)
		end
	end
end

startButton = CreateFrame("Button", nil, status, "UIPanelButtonTemplate")
startButton:SetSize(50, 36) -- the height of the status line at the top
startButton:SetPoint("TOPLEFT", 4, -4)
startButton:SetText("Start")
startButton:SetScript("OnClick", function() SetRunning(not running) end)

-- Leaving the PriceSnipe tab (for another Auction House tab) stops searching.
status:HookScript("OnHide", function()
	if running and status.attached and ahOpen and AuctionHouseFrame:IsShown() then
		SetRunning(false)
	end
end)

-- Same as pressing the hotkey or typing /snipe buy.
local buyButton = CreateFrame("Button", nil, status, "UIPanelButtonTemplate")
buyButton:SetSize(50, 36)
buyButton:SetPoint("TOPLEFT", 58, -4)
buyButton:SetText("Buy")
buyButton:SetScript("OnClick", function() PriceSnipe_Step() end)
status.text:SetPoint("TOPLEFT", 114, -6)

-- Minimap button ------------------------------------------------------------------
-- Same approach as Disenchantry: a LibDataBroker launcher shown on the minimap by
-- LibDBIcon, which minimap skins (EllesmereUI Minimap etc.) know how to collect.

local LDB = LibStub and LibStub:GetLibrary("LibDataBroker-1.1", true)
local LDBIcon = LibStub and LibStub:GetLibrary("LibDBIcon-1.0", true)

local launcher = LDB and LDB:NewDataObject("PriceSnipe", {
	type = "launcher",
	text = "PriceSnipe",
	icon = 133785, -- Interface\Icons\INV_Misc_Coin_02
	OnClick = function(_, mouseButton)
		if mouseButton == "RightButton" then
			history:SetShown(not history:IsShown())
		else
			settings:SetShown(not settings:IsShown())
		end
	end,
	OnTooltipShow = function(tip)
		tip:AddLine("PriceSnipe")
		tip:AddLine("|cffffffffLeft-click:|r Settings")
		tip:AddLine("|cffffffffRight-click:|r Order History")
		tip:AddLine("|cffffffffDrag:|r Move button")
	end,
})

local function UpdateMinimapButton()
	if not LDBIcon then return end
	if db.minimap.hide then
		LDBIcon:Hide("PriceSnipe")
	else
		LDBIcon:Show("PriceSnipe")
	end
end

local minimapLoader = CreateFrame("Frame")
-- Registered at ADDON_LOADED like Disenchantry, so the button exists before minimap
-- skins scan for buttons and it keeps its gold ring and dark disc.
minimapLoader:RegisterEvent("ADDON_LOADED")
minimapLoader:SetScript("OnEvent", function(self, _, name)
	if name ~= ADDON_NAME or not db then return end
	self:UnregisterEvent("ADDON_LOADED")
	db.minimap = db.minimap or {}
	if LDBIcon and launcher and not LDBIcon:IsRegistered("PriceSnipe") then
		LDBIcon:Register("PriceSnipe", launcher, db.minimap)
	end
end)
local minimapCheck = CreateFrame("CheckButton", nil, settings, "UICheckButtonTemplate")
minimapCheck:SetSize(24, 24)
minimapCheck:SetPoint("BOTTOMLEFT", 250, 54)
minimapCheck.label = minimapCheck:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
minimapCheck.label:SetPoint("LEFT", minimapCheck, "RIGHT", 2, 0)
minimapCheck.label:SetText("Show minimap button")
minimapCheck:SetScript("OnClick", function(self)
	db.minimap.hide = not self:GetChecked()
	UpdateMinimapButton()
end)
settings:HookScript("OnShow", function()
	minimapCheck:SetChecked(not (db.minimap and db.minimap.hide))
end)

settings.oldLogic = CreateFrame("CheckButton", nil, settings, "UICheckButtonTemplate")
settings.oldLogic:SetSize(24, 24)
settings.oldLogic:SetPoint("BOTTOMLEFT", 368, 33)
settings.oldLogic.label = settings.oldLogic:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
settings.oldLogic.label:SetPoint("LEFT", settings.oldLogic, "RIGHT", 2, 0)
settings.oldLogic.label:SetText("2.2.1 buying logic")
function PriceSnipe_SetLogic(old)
	db.buyLogic = old and "2.2.1" or nil
	PriceSnipe_DebugLog("LOGIC", "Buying logic set to " .. (old and "2.2.1" or "current") .. ".")
	settings.oldLogic:SetChecked(old)
	Print("Buying logic: " .. (old and "2.2.1" or "current") .. ".")
end
settings.oldLogic:SetScript("OnClick", function(self) PriceSnipe_SetLogic(self:GetChecked()) end)
settings.oldLogic:SetScript("OnEnter", function(self)
	GameTooltip:SetOwner(self, "ANCHOR_TOP")
	GameTooltip:SetText("2.2.1 buying logic")
	GameTooltip:AddLine("Buy the way 2.2.1 did: two presses (no auto-confirm), longer retry and confirm timeouts, a plain Auto-refresh timer, and no waiting for the auction house after a failed purchase. Unchecked uses the current logic.", 1, 1, 1, true)
	GameTooltip:Show()
end)
settings.oldLogic:SetScript("OnLeave", GameTooltip_Hide)
settings:HookScript("OnShow", function() settings.oldLogic:SetChecked(PriceSnipe_Old()) end)

-- Auto-refresh delay in seconds (blank resets to the default).
local refreshLabel = settings:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
refreshLabel:SetPoint("BOTTOMLEFT", 395, 60)
refreshLabel:SetText("Refresh (sec):")
local refreshBox = CreateInput(settings, 40)
refreshBox:SetPoint("LEFT", refreshLabel, "RIGHT", 8, 0)
refreshBox.revert = function(self) self:SetText(("%g"):format(RescanDelay())) end
refreshBox.commit = function(self)
	local text = strtrim(self:GetText())
	local value = tonumber(text)
	if text == "" then
		db.rescanDelay = nil
	elseif value and value >= 0.1 and value <= 60 then
		db.rescanDelay = value ~= DEFAULT_RESCAN and value or nil
	else
		Print("Auto-refresh must be between 0.1 and 60 seconds.")
	end
	self.revert(self)
end
refreshBox:SetScript("OnEnter", function(self)
	GameTooltip:SetOwner(self, "ANCHOR_TOP")
	GameTooltip:SetText("Auto-refresh")
	GameTooltip:AddLine(("Seconds between automatic auction house searches (0.1-60, default %g). Blank resets to the default."):format(DEFAULT_RESCAN), 1, 1, 1, true)
	GameTooltip:Show()
end)
refreshBox:SetScript("OnLeave", GameTooltip_Hide)
settings:HookScript("OnShow", function() refreshBox.revert(refreshBox) end)

-- Min count: listings with fewer than this many for sale are skipped (blank = off).
settings.minLabel = settings:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
settings.minLabel:SetPoint("BOTTOMLEFT", 110, 60)
settings.minLabel:SetText("Min count:")
settings.minBox = CreateInput(settings, 40)
settings.minBox:SetPoint("LEFT", settings.minLabel, "RIGHT", 8, 0)
settings.minBox.revert = function(self) self:SetText(db.minCount and tostring(db.minCount) or "") end
settings.minBox.commit = function(self)
	local text = strtrim(self:GetText())
	local value = ParseQty(text)
	if text == "" or value == 1 then
		db.minCount = nil
	elseif value then
		db.minCount = value
	else
		Print("Min count must be a whole number of 1 or more (blank for off).")
	end
	self.revert(self)
end
settings.minBox:SetScript("OnEnter", function(self)
	GameTooltip:SetOwner(self, "ANCHOR_TOP")
	GameTooltip:SetText("Min count")
	GameTooltip:AddLine("Skip listings with fewer than this many for sale. Blank turns it off. The auction house sells the cheapest commodity first, so a small cheapest listing is skipped until it's gone.", 1, 1, 1, true)
	GameTooltip:Show()
end)
settings.minBox:SetScript("OnLeave", GameTooltip_Hide)
settings:HookScript("OnShow", function() settings.minBox.revert(settings.minBox) end)

local function ToggleMinimapButton()
	db.minimap.hide = not db.minimap.hide
	UpdateMinimapButton()
	minimapCheck:SetChecked(not db.minimap.hide)
	Print("Minimap button " .. (db.minimap.hide and "hidden." or "shown."))
end

-- Slash commands ------------------------------------------------------------------

local function Help()
	Print("Commands:")
	print("  /snipe add <item link | itemID | \"Item Name\"> <price> [maxQty]")
	print("      price examples: 25  |  25c  |  1s50c  |  2g  (e.g. 200 50% = buy 200 if listed, else 50%)")
	print("  /snipe remove <item>")
	print("  /snipe list")
	print("  /snipe buy   (same as the hotkey; usable in a macro)")
	print("  /snipe reset (cancel the current step)")
	print("  /snipe start | stop  (start/stop automatic searching)")
	print("  /snipe history        (open the order history window)")
	print("  /snipe history clear  (erase the order history)")
	print("  /snipe settings  (open the settings window)")
	print("  /snipe chum [on | off]  (Chumming: list an item every interval)")
	print("  /snipe minimap   (show/hide the minimap button)")
	print("  /snipe mincount [<n> | off]  (skip listings with fewer than n for sale)")
	print("  /snipe logic [current | 2.2.1]  (buying logic: current or 2.2.1)")
	print("  /snipe debug [on | off | clear]  (debug log, saved to a file on /reload)")
	print("PriceSnipe v" .. VERSION .. ". Full help: click Help in /snipe settings.")
	print("Set the hotkey in /snipe settings or Options > Keybindings > AddOns > PriceSnipe.")
end

SLASH_PRICESNIPE1 = "/snipe"
SLASH_PRICESNIPE2 = "/pricesnipe"
SlashCmdList.PRICESNIPE = function(input)
	input = strtrim(input or "")
	local cmd, rest = input:match("^(%S*)%s*(.*)$")
	cmd = cmd:lower()

	if cmd == "add" or cmd == "set" then
		local itemID, args = ParseItem(rest)
		if not itemID then
			Print("Unknown item. Shift-click an item link, use an itemID, or a \"quoted name\".")
			return
		end
		local priceStr, limits = args:match("^(%S+)%s*(.-)%s*$")
		local price = ParsePrice(priceStr)
		if not price or price <= 0 then
			Print("Invalid price. Examples: 25, 25c, 1s50c, 2g")
			return
		end
		local entry = { price = price }
		for token in (limits or ""):gmatch("%S+") do
			entry.qty = ParseQty(token) or entry.qty
		end
		db.items[itemID] = entry
		local limit = QtyText(entry)
		Print(("Watching %s at %s or less%s."):format(ItemName(itemID), Money(price),
			limit ~= "" and (", max " .. limit .. " per purchase") or ""))
		RefreshSettings()
	elseif cmd == "remove" or cmd == "del" then
		local itemID = ParseItem(rest)
		if itemID and db.items[itemID] then
			db.items[itemID] = nil
			Print("Removed " .. ItemName(itemID) .. ".")
			RefreshSettings()
		else
			Print("That item isn't on the list.")
		end
	elseif cmd == "list" then
		local list = WatchList(true)
		if #list == 0 then Print("No items configured.") return end
		for _, itemID in ipairs(list) do
			local e = db.items[itemID]
			print(("  %s (%d): %s%s%s"):format(ItemName(itemID), itemID, Money(e.price),
				QtyText(e) ~= "" and ("  max " .. QtyText(e)) or "", e.disabled and "  (unchecked, ignored)" or ""))
		end
	elseif cmd == "history" or cmd == "log" then
		if rest:lower() == "clear" then
			wipe(db.history)
			RefreshHistory()
			Print("Order history cleared.")
		else
			history:SetShown(not history:IsShown())
		end
	elseif cmd == "buy" then
		PriceSnipe_Step()
	elseif cmd == "reset" then
		ResetStep()
	elseif cmd == "start" then
		SetRunning(true)
	elseif cmd == "stop" then
		SetRunning(false)
	elseif cmd == "settings" or cmd == "config" or cmd == "options" then
		settings:SetShown(not settings:IsShown())
	elseif cmd == "minimap" then
		ToggleMinimapButton()
	elseif cmd == "chum" then
		local arg = rest:lower()
		if arg == "on" or arg == "off" then
			db.chum.enabled = (arg == "on") or nil
			Print("Chumming " .. arg .. ".")
			ChumChanged()
		else
			local c = db.chum
			Print(("Chumming is %s: %s at %s, %d per listing every %gs, %d/%d listed this visit."):format(
				c.enabled and "on" or "off", c.itemID and ItemName(c.itemID) or "no item", c.price and Money(c.price) or "no price",
				c.qty, c.interval, chumCount, c.limit))
		end
	elseif cmd == "mincount" then
		local value = ParseQty(rest)
		if rest:lower() == "off" or value == 1 then db.minCount = nil
		elseif value then db.minCount = value end
		Print("Min count is " .. (db.minCount and tostring(db.minCount) or "off") .. " (/snipe mincount <n>|off).")
	elseif cmd == "logic" then
		local arg = rest:lower()
		if arg == "2.2.1" or arg == "old" then PriceSnipe_SetLogic(true)
		elseif arg == "current" or arg == "new" then PriceSnipe_SetLogic(false)
		else Print("Buying logic is " .. (PriceSnipe_Old() and "2.2.1" or "current") .. " (/snipe logic current|2.2.1).") end
	elseif cmd == "autoconfirm" then
		local arg = rest:lower()
		if arg == "on" or arg == "off" then db.autoConfirm = (arg == "on") end
		Print("Auto-confirm after the first press is " .. (db.autoConfirm ~= false and "on" or "off") .. " (/snipe autoconfirm on|off).")
	elseif cmd == "debug" then		local arg = rest:lower()
		if arg == "clear" then
			db.debugLog = {}
			Print("Debug log cleared.")
		elseif arg == "on" or arg == "off" then
			db.debug = (arg == "on")
			Print("Debug log " .. arg .. ".")
		else
			Print(("Debug log is %s with %d lines. Type /reload to write it to WTF\\Account\\<account>\\SavedVariables\\PriceSnipe.lua."):format(not db.debug and "off" or "on", #db.debugLog))
		end
	else
		Help()
	end
end
