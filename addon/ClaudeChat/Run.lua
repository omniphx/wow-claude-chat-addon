local _, ns = ...

-- Scripts in Claude's replies. A line that starts with /run or /script gets
-- a link under it. Nothing happens without a click.
--
-- Replies can be influenced by text other people wrote (player names, web
-- pages), so one click is enough only for two exact forms: the actions in
-- Actions.lua, unless one asks to be looked at, and printing one thing the
-- game knows. Every other script opens a box that shows the whole code
-- first. There is no attempt to tell harmless Lua from harmful Lua.

local MAX_CODE = 1000
local MAX_OFFERS = 20
local MAX_ROWS = 8 -- scripts in one box
local MAX_BOX = 1500 -- characters of code in one box
local LINK = "addon:ClaudeChat:run:"

-- Names the box points out. Only a prompt to read carefully: code can be
-- written to avoid this list.
local RISKY = {
	"SendMail", "AcceptTrade", "SetTradeMoney", "DeleteCursorItem", "AbandonQuest", "SendChatMessage",
	"GuildDisband", "GuildUninvite", "GuildBank", "PlaceAuctionBid", "PlaceBid", "ConfirmCommoditiesPurchase",
	"PostItem", "PostCommodity", "BuyMerchantItem", "UseContainerItem", "EquipItemByName", "loadstring",
	"RunScript", "getfenv", "setfenv", "_G",
}

-- What print(...) may call without the box. These only read.
local READS = {}
for name in ([[
	GetMoney GetZoneText GetRealZoneText GetSubZoneText GetBindLocation GetRealmName GetFramerate
	GetXPExhaustion GetCritChance GetDodgeChance GetNumGroupMembers IsInGroup IsInRaid IsResting
	UnitName UnitLevel UnitClass UnitRace UnitHealth UnitHealthMax UnitPower UnitPowerMax UnitXP UnitXPMax
	UnitExists UnitIsPlayer UnitCreatureType UnitClassification UnitArmor GetInventoryItemLink
	C_Map.GetBestMapForUnit C_QuestLog.IsQuestFlaggedCompleted C_QuestLog.IsComplete
	C_QuestLog.GetTitleForQuestID C_Item.GetItemCount C_Item.GetItemInfo C_AddOns.IsAddOnLoaded
]]):gmatch("%S+") do
	READS[name] = true
end

-- Offers by id: codes, and per code whether it is done and must not repeat
-- (done), when it ran (ran), what it was said to do (labels), and the visit
-- in which the auction house warned about the price (confirm). `direct`
-- means that the link itself runs it.
local offers, order, count = {}, {}, 0
local frame

----------------------------------------------------------------------
-- What a script is
----------------------------------------------------------------------

-- True for print(Name(plain values)), with at most one sum after the call,
-- as in print(GetMoney()/10000).
local function onlyPrints(code)
	local name, args, rest = code:match("^print%(%s*([%a_][%w_%.]*)(%b())(.*)%)%s*;?$")
	if not name or not READS[name] then
		return false
	end
	rest = strtrim(rest)
	if rest ~= "" and not rest:match("^[%*/%+%-]%s*%d+%.?%d*$") then
		return false
	end
	args = args:sub(2, -2)
	for part in (args:find("%S") and args .. "," or ""):gmatch("(.-),") do
		part = strtrim(part)
		if not (part:match("^%-?%d+%.?%d*$") or part:match('^"[%w _%-\']*"$') or part:match("^'[%w _%-]*'$")
			or part == "true" or part == "false" or part == "nil") then
			return false
		end
	end
	return true
end

-- Why the player should look at a script before it runs, or nil.
local function reasonToAsk(offer, n)
	local code = offer.codes[n]
	local action, args = ns.ParseAction(code)
	if action then
		return action.ask and action.ask(offer, n, unpack(args))
	elseif onlyPrints(code) then
		return nil
	end
	local found = {}
	for _, name in ipairs(RISKY) do
		if code:find(name, 1, true) then
			found[#found + 1] = name
		end
	end
	return #found > 0 and ("Read carefully, this uses: " .. table.concat(found, ", ") .. ".")
		or "The addon cannot tell what this does. If you cannot read it, ask Claude to explain it, or press Cancel."
end

local function describe(code)
	local action, args = ns.ParseAction(code)
	if action then
		return action.label(unpack(args))
	end
	return onlyPrints(code) and "Show this in chat" or "Run a script"
end

----------------------------------------------------------------------
-- Running
----------------------------------------------------------------------

local last -- what ran most recently, for when the game reports it blocked
local CHANGED = "This has changed. Read it again, then press Run."
local render

local function runCode(code)
	-- /run asks for consent the first time it is used. Leave that to the game.
	if AreDangerousScriptsAllowed and not AreDangerousScriptsAllowed() then
		error("the game has scripts turned off. Type /run print(1) once, accept its warning, then try again", 0)
	end
	local chunk, err = loadstring(code, "ClaudeChat script")
	if not chunk then
		error(err, 0)
	end
	-- Printed text goes where the conversation is; the rest is as with /run.
	local printed = false
	setfenv(chunk, setmetatable({
		print = function(...)
			printed = true
			ns.Print("   " .. strjoin(" ", tostringall(...)))
		end,
	}, { __index = _G, __newindex = _G }))
	chunk()
	return not printed and "Script finished. If nothing changed, tell Claude." or nil
end

-- Runs one script of an offer. Returns the reason if it could not start.
local function perform(offer, n)
	if offer.done[n] then
		return "That is already done. Ask Claude for a new one to do it again."
	end
	local code = offer.codes[n]
	local action, args = ns.ParseAction(code)
	local blocked = action and action.blocked(unpack(args))
	if blocked then
		return blocked
	end
	last = { offer = offer, n = n, at = GetTime(), calls = action and action.calls or {}, running = true }
	local ok, text, once
	if action then
		ok, text, once = pcall(action.act, offer, n, unpack(args))
	else
		ok, text = pcall(runCode, code)
	end
	last.running = false
	if last.blocked then
		return -- already said so
	elseif ok then
		offer.ran[n] = GetTime()
		offer.done[n] = once or nil
		if text then
			ns.Note(ns.Plain(text))
		end
	else
		ns.Note("That did not work: " .. ns.Plain(text) .. ". Tell Claude what it says and ask for a fix.")
	end
end

-- The game reports a refused call by event, not as an error: during the
-- call, or just after it. Other parts of the addon can be refused things
-- too, so afterwards only a function that was just used counts.
local function isAboutLast(what)
	if not last or GetTime() - last.at > 2 then
		return false
	elseif last.running then
		return true
	end
	for _, name in ipairs(last.calls) do
		if what:find(name, 1, true) then
			return true
		end
	end
	return false
end

local watch = CreateFrame("Frame")
watch:RegisterEvent("ADDON_ACTION_BLOCKED")
watch:RegisterEvent("ADDON_ACTION_FORBIDDEN")
watch:SetScript("OnEvent", function(_, _, addon, what)
	what = tostring(ns.Clean(what) or "?")
	if addon ~= ns.ADDON or not isAboutLast(what) then
		return
	end
	last.blocked = true
	last.offer.done[last.n], last.offer.ran[last.n] = nil, nil
	ns.ForgetPost()
	ns.Note("The game did not let the addon do that (" .. ns.Plain(what) .. ").")
	if frame and frame.offer and frame:IsShown() then
		render()
	end
end)

----------------------------------------------------------------------
-- The box: every script of an offer, each with its own Run button
----------------------------------------------------------------------

local function createButton(parent, label, onClick)
	local b = CreateFrame("Button", nil, parent, "UIPanelButtonTemplate")
	b:SetSize(90, 24)
	b:SetText(label)
	b:SetScript("OnClick", onClick)
	return b
end

local function createText(parent, font)
	local t = parent:CreateFontString(nil, "ARTWORK", font)
	t:SetWidth(390)
	t:SetJustifyH("LEFT")
	t:SetWordWrap(true)
	t:SetNonSpaceWrap(true)
	return t
end

local function createFrame()
	local f = CreateFrame("Frame", "ClaudeChatRunFrame", UIParent)
	f:SetFrameStrata("DIALOG")
	f:SetPoint("CENTER")
	f:SetClampedToScreen(true)
	f:SetMovable(true)
	f:EnableMouse(true)
	f:RegisterForDrag("LeftButton")
	f:SetScript("OnDragStart", f.StartMoving)
	f:SetScript("OnDragStop", f.StopMovingOrSizing)
	f:Hide()
	local fill = f:CreateTexture(nil, "BACKGROUND")
	fill:SetAllPoints()
	fill:SetColorTexture(0.05, 0.04, 0.04, 0.97)

	f.title = f:CreateFontString(nil, "ARTWORK", "GameFontNormal")
	f.title:SetPoint("TOP", 0, -12)
	f.rows = {}
	f.close = createButton(f, "Cancel", function()
		f:Hide()
	end)
	f.close:SetPoint("BOTTOMRIGHT", -16, 12)
	-- Escape closes it.
	if UISpecialFrames then
		table.insert(UISpecialFrames, "ClaudeChatRunFrame")
	end
	return f
end

local function onRun(n)
	local offer, row = frame.offer, frame.rows[n]
	if not (offer and offer.codes[n]) then
		return
	end
	if offer.ran[n] and GetTime() - offer.ran[n] < 1 then
		return -- a double click
	end
	-- What the player read must still be true, or they read it again.
	if reasonToAsk(offer, n) ~= row.shown or describe(offer.codes[n]) ~= row.label then
		row.status = CHANGED
		return render()
	end
	row.status = perform(offer, n)
	if #offer.codes == 1 and not row.status then
		frame.offer = false
		frame:Hide()
	else
		render()
	end
end

local function createRow(n)
	local row = {
		what = createText(frame, "GameFontNormal"), -- what it does
		code = createText(frame, "ChatFontNormal"), -- all of the code
		note = createText(frame, "GameFontNormal"), -- what to look out for
	}
	row.run = createButton(frame, "Run", function()
		onRun(n)
	end)
	frame.rows[n] = row
	return row
end

-- Draws the box for frame.offer.
function render()
	local offer = frame.offer
	local many = #offer.codes > 1
	frame.title:SetText(many and "From Claude: run them one at a time" or "Run this from Claude?")
	frame.close:SetText(many and "Close" or "Cancel")

	local y = 36
	for n = 1, math.max(#offer.codes, #frame.rows) do
		local row, code = frame.rows[n] or createRow(n), offer.codes[n]
		for _, part in ipairs({ row.what, row.code, row.note, row.run }) do
			part:ClearAllPoints()
			part:SetShown(code ~= nil)
		end
		if code then
			row.shown, row.label = reasonToAsk(offer, n), describe(code)
			local note = row.status and row.shown and row.status .. "\n" .. row.shown or row.status or row.shown or ""
			row.what:SetText(ns.Plain(row.label))
			row.code:SetText(ns.Plain(code)) -- "|" codes could hide or recolour text
			row.note:SetText(ns.Plain(note))
			row.note:SetTextColor(1, 0.3, 0.3)
			row.run:SetText(offer.done[n] and "Done" or offer.ran[n] and "Run again" or "Run")
			row.run:SetEnabled(not offer.done[n])
			row.run:SetPoint("TOPRIGHT", -16, -y)
			local top = y
			for _, text in ipairs({ row.what, row.code, row.note }) do
				text:SetPoint("TOPLEFT", 16, -y)
				y = y + text:GetStringHeight() + 4
			end
			y = math.max(y, top + 28) + 10
		end
	end
	frame:SetSize(520, y + 40)
	frame:Show()
end

-- Opens the box for one offer, or for the newest when no id is given.
function ns.ReviewScript(id, changed)
	local offer = offers[id or order[#order]]
	if not offer then
		ns.Note(id and "That script is no longer available. Ask Claude for it again."
			or "Claude has not sent a script since the game last loaded. Ask for it again.")
		return
	end
	frame = frame or createFrame()
	frame.offer = offer
	for _, row in ipairs(frame.rows) do
		row.status = nil
	end
	render()
	if changed then
		frame.rows[1].status = CHANGED
		render()
	end
end

----------------------------------------------------------------------
-- Links under a reply
----------------------------------------------------------------------

local function linksWork()
	return type(LinkUtil) == "table" and LinkUtil.IsLinkHandlerRegistered and EventRegistry
		and LinkUtil.IsLinkHandlerRegistered("addon")
end

-- True for a line that holds a script, whatever the script is.
function ns.IsScriptLine(line)
	local name = line:match("^%s*/(%a+)%s")
	name = name and name:lower()
	return name == "run" or name == "script"
end

-- Returns the code of a /run line, or nil and, for a /run line that cannot
-- be offered, the reason.
local function parse(line)
	if not ns.IsScriptLine(line) then
		return nil
	end
	if #line > MAX_CODE then
		return nil, "it is too long to show in full"
	end
	local code = strtrim(line:match("^%s*/%a+(.*)$"))
	if code == "" then
		return nil
	elseif code:find("[^\32-\126]") then
		return nil, "it contains characters that may not display"
	elseif code:find("    ", 1, true) then
		return nil, "it contains long gaps that could hide part of it"
	end
	return code
end

local function offerCodes(codes)
	count = count + 1
	-- The time keeps links from before a /reload from pointing at a newer
	-- script.
	local id = string.format("%x-%d", ns.Now(), count)
	local offer = { codes = codes, done = {}, ran = {}, confirm = {}, labels = {} }
	for n, code in ipairs(codes) do
		offer.labels[n] = describe(code)
	end
	offer.direct = #codes == 1 and not reasonToAsk(offer, 1)
	offers[id] = offer
	order[#order + 1] = id
	if #order > MAX_OFFERS then
		offers[table.remove(order, 1)] = nil
	end
	if not linksWork() then
		ns.Note("Type /claude run to review that.")
		return
	end
	local label = #codes > 1 and "Review " .. #codes .. " scripts"
		or (offer.direct and "Run: " or "Review: ") .. offer.labels[1]
	label = ns.Plain(label:gsub("[%[%]]", ""))
	ns.Print("   " .. ns.COLOR .. "|H" .. LINK .. id .. "|h[" .. label .. "]|h|r", nil, nil, nil, true)
end

function ns.OfferScripts(text)
	local codes, size = {}, 0
	for line in (tostring(text) .. "\n"):gmatch("(.-)\r?\n") do
		local code, problem = parse(line)
		if code then
			-- A long set is split over several boxes, so that each one fits
			-- on the screen.
			if #codes == MAX_ROWS or #codes > 0 and size + #code > MAX_BOX then
				offerCodes(codes)
				codes, size = {}, 0
			end
			codes[#codes + 1] = code
			size = size + #code
		elseif problem then
			ns.Note("No link for one script: " .. problem .. ".")
		end
	end
	if #codes > 0 then
		offerCodes(codes)
	end
end

local function onLink(id, button)
	local offer = offers[id]
	-- Straight from the link only if it was offered that way and still is.
	-- Right-click always shows the box.
	if not (offer and offer.direct) or button == "RightButton" then
		return ns.ReviewScript(id)
	end
	local action, args = ns.ParseAction(offer.codes[1])
	local blocked = action and not offer.done[1] and action.blocked(unpack(args))
	if blocked then
		return ns.Note(ns.Plain(blocked))
	elseif not offer.done[1] and (reasonToAsk(offer, 1) or describe(offer.codes[1]) ~= offer.labels[1]) then
		return ns.ReviewScript(id, true)
	end
	local problem = perform(offer, 1)
	if problem then
		ns.Note(ns.Plain(problem))
	end
end

if EventRegistry and EventRegistry.RegisterCallback then
	EventRegistry:RegisterCallback("SetItemRef", function(_, link, _, button)
		if type(link) == "string" and link:sub(1, #LINK) == LINK then
			local ok, err = pcall(onLink, link:sub(#LINK + 1), button)
			if not ok then
				ns.Note("Could not open that: " .. ns.Plain(tostring(err)))
			end
		end
	end, {})
end
