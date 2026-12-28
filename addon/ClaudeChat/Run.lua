local _, ns = ...

-- Scripts in Claude's replies. A line that starts with /run or /script gets
-- a link under it. For everyday things (showing game information, selling
-- grey items, posting an auction, setting a waypoint, equipping an item that
-- is already bound) the link is [Run] and runs it at once.
-- Anything else gets [Review script], which opens a box showing the exact
-- code with a Run button. Several scripts in one reply share one box, with a
-- Run button each. Nothing runs without a click.
--
-- Replies can be influenced by text other people wrote (player names, web
-- pages), so the box must show everything that would run. Code that could
-- be displayed differently from what it is, or is too long to show whole,
-- is not offered.

local MAX_CODE = 1000
local MAX_OFFERS = 20
local MAX_ROWS = 8 -- scripts in one box
local MAX_BOX = 1500 -- characters of code in one box
local LINK = "addon:ClaudeChat:run:"

-- Names the box points out. Only a prompt to read carefully: code can be
-- written to avoid this list, so it does not decide what skips the box.
local RISKY = {
	"SendMail", "SetSendMailMoney", "AcceptTrade", "SetTradeMoney", "DeleteCursorItem",
	"SendChatMessage", "GuildDisband", "GuildUninvite", "GuildBank", "PlaceAuctionBid",
	"PostItem", "PostCommodity", "PostAuction", "BuyMerchantItem", "UseContainerItem", "loadstring",
	"RunScript", "getfenv", "_G", "AbandonQuest", "EquipItemByName",
}

----------------------------------------------------------------------
-- Posting auctions
----------------------------------------------------------------------

-- Scripts post through ClaudeChat.PostAuction(name, count, copperEach), so
-- that the addon, not the script, finds the item and checks the price.
local LOW = 0.7 -- share of the cheapest listing below which the player is asked

local function coins(copper)
	local text = ""
	local gold, silver = math.floor(copper / 10000), math.floor(copper / 100) % 100
	if gold > 0 then
		text = gold .. "g "
	end
	if silver > 0 then
		text = text .. silver .. "s "
	end
	if copper % 100 > 0 or text == "" then
		text = text .. copper % 100 .. "c"
	end
	return strtrim(text)
end

-- The first stack with this name that can be sold, or nil.
local function findInBags(name)
	for bag = 0, NUM_BAG_SLOTS or 4 do
		for slot = 1, ns.Clean(C_Container.GetContainerNumSlots(bag)) or 0 do
			local info = C_Container.GetContainerItemInfo(bag, slot)
			local link = info and ns.Clean(info.hyperlink)
			local itemName = info and (ns.Clean(info.itemName) or link and link:match("%[(.-)%]"))
			if itemName == name and not ns.Clean(info.isBound) then
				return { bag = bag, slot = slot, id = ns.Clean(info.itemID), link = link, stack = ns.Clean(info.stackCount) or 1 }
			end
		end
	end
end

-- The lowest price each in the auction house search now on screen, or nil.
local function cheapestSeen(id)
	local best
	local function consider(price)
		price = ns.Clean(price)
		if type(price) == "number" and price > 0 and (not best or price < best) then
			best = price
		end
	end
	pcall(function()
		if C_AuctionHouse and C_AuctionHouse.GetBrowseResults then
			for _, result in ipairs(C_AuctionHouse.GetBrowseResults()) do
				if result.itemKey and result.itemKey.itemID == id then
					consider(result.minPrice)
				end
			end
			if C_AuctionHouse.GetCommoditySearchResultInfo then
				local first = C_AuctionHouse.GetCommoditySearchResultInfo(id, 1)
				consider(first and first.unitPrice)
			end
		elseif GetNumAuctionItems and GetAuctionItemInfo then
			for i = 1, GetNumAuctionItems("list") do
				local info = { GetAuctionItemInfo("list", i) }
				if info[17] == id and (info[3] or 0) > 0 then
					consider(info[10] and info[10] / info[3])
				end
			end
		end
	end)
	return best and math.floor(best)
end

-- Reads a script that is one PostAuction call and nothing else.
local function auctionTarget(code)
	local name, count, price = code:match('^ClaudeChat%.PostAuction%(%s*"([^"\\]+)"%s*,%s*(%d+)%s*,%s*(%d+)%s*%);?$')
	if not name then
		name, count, price = code:match("^ClaudeChat%.PostAuction%(%s*'([^'\\]+)'%s*,%s*(%d+)%s*,%s*(%d+)%s*%);?$")
	end
	return name and { name = name, count = tonumber(count), price = tonumber(price) }
end

-- Describes an auction, and says whether the player should be asked first.
local function checkAuction(post)
	local text = string.format("Posts %d %s at %s each.", post.count, ns.Plain(post.name), coins(post.price))
	local item = findInBags(post.name)
	if not item then
		return text .. " It is not in your bags, or is bound to you.", true
	end
	local vendor = ns.Clean((select(11, C_Item.GetItemInfo(item.link or item.id))))
	if vendor and post.price < vendor then
		return text .. " A merchant pays more: " .. coins(vendor) .. " each.", true
	end
	local cheapest = cheapestSeen(item.id)
	if not cheapest then
		return text .. " No price to compare with; search for it at the auction house first to get one.", false
	end
	text = text .. " Cheapest listed: " .. coins(cheapest) .. "."
	if post.price < cheapest * LOW then
		return text .. " This is far below that.", true
	end
	return text, false
end

ClaudeChat = ClaudeChat or {}

-- Errors are shown in chat by whatever ran the script.
function ClaudeChat.PostAuction(name, count, price)
	if type(name) ~= "string" or type(count) ~= "number" or type(price) ~= "number" or count < 1 or price < 1 then
		error("it needs an item name, a count and a price each in copper", 0)
	end
	local window = AuctionHouseFrame or AuctionFrame
	if not (window and window:IsShown()) then
		error("open the auction house first", 0)
	end
	local item = findInBags(name)
	if not item then
		error(name .. " is not in your bags, or is bound to you", 0)
	end
	local DURATION = 2 -- the middle of the three lengths
	local confirm
	if C_AuctionHouse and C_AuctionHouse.PostItem then
		local place = ItemLocation:CreateFromBagAndSlot(item.bag, item.slot)
		local commodity = Enum.ItemCommodityStatus and Enum.ItemCommodityStatus.Commodity
		if commodity and C_AuctionHouse.GetItemCommodityStatus(place) == commodity then
			confirm = C_AuctionHouse.PostCommodity(place, DURATION, count, price)
		else
			confirm = C_AuctionHouse.PostItem(place, DURATION, count, nil, price)
		end
	elseif PostAuction and ClickAuctionSellItemButton then
		if count > item.stack then
			error("the stack in your bags holds only " .. item.stack, 0)
		end
		ClearCursor();
		(C_Container.PickupContainerItem or PickupContainerItem)(item.bag, item.slot)
		ClickAuctionSellItemButton()
		ClearCursor()
		PostAuction(count * price, count * price, DURATION, count, 1)
	else
		error("this game client has no way to post auctions", 0)
	end
	if confirm then
		error("the game wants this one confirmed; post it in the auction house window", 0)
	end
	ns.Note((checkAuction({ name = name, count = count, price = price })))
end

----------------------------------------------------------------------
-- Which scripts may skip the box
----------------------------------------------------------------------

-- A list of what is allowed, not of what is harmful: a name that is missing
-- here only costs the player one more click. Leave out anything that
-- destroys items, buys, trades, mails, or speaks to other players. Never add
-- a bare namespace such as C_Map, since that would let a script reach
-- everything in it.
local function set(names)
	local t = {}
	for name in names:gmatch("%S+") do
		t[name] = true
	end
	return t
end

local KEYWORDS = set("and break do else elseif end false for function if in local nil not or return then true")

local SAFE = set([[
	print pairs ipairs tostring tonumber type select floor ceil max min format date time
	math.floor math.ceil math.max math.min math.abs string.format string.lower string.upper
	string.sub string.len string.find string.match table.concat
	GetMoney GetCoinTextureString GetTime GetGameTime GetZoneText GetRealZoneText GetSubZoneText
	GetMinimapZoneText GetBindLocation GetRealmName GetBuildInfo GetFramerate GetNetStats
	UnitName UnitLevel UnitClass UnitRace UnitHealth UnitHealthMax UnitPower UnitPowerMax UnitXP
	UnitXPMax UnitExists UnitIsPlayer UnitIsDead UnitCreatureType UnitClassification UnitStat
	UnitArmor UnitAttackPower UnitAffectingCombat GetXPExhaustion GetCritChance GetDodgeChance
	GetInventoryItemLink GetInventoryItemDurability GetNumGroupMembers IsInGroup IsInRaid
	C_Map.GetBestMapForUnit C_Map.GetPlayerMapPosition C_Map.GetMapInfo
	C_QuestLog.IsQuestFlaggedCompleted C_QuestLog.GetNumQuestLogEntries C_QuestLog.GetInfo
	C_QuestLog.IsComplete C_QuestLog.GetQuestObjectives C_QuestLog.GetTitleForQuestID
	C_Container.GetContainerNumSlots C_Container.GetContainerNumFreeSlots
	C_Container.GetContainerItemInfo C_Container.GetContainerItemLink C_Item.GetItemInfo
	C_Item.GetItemCount C_UnitAuras.GetBuffDataByIndex C_UnitAuras.GetDebuffDataByIndex
	C_AddOns.GetNumAddOns C_AddOns.GetAddOnInfo C_AddOns.IsAddOnLoaded
	GetItemInfo GetContainerNumSlots GetContainerItemInfo GetContainerItemLink

	C_Container.UseContainerItem UseContainerItem C_MerchantFrame.SellAllJunkItems
	C_Container.SortBags SetRaidTarget C_QuestLog.AddQuestWatch C_QuestLog.RemoveQuestWatch
	UiMapPoint.CreateFromCoordinates C_Map.SetUserWaypoint C_Map.ClearUserWaypoint
	C_Map.CanSetUserWaypointOnMap C_SuperTrack.SetSuperTrackedUserWaypoint
]])

local SAFE_METHODS = set("GetXY format lower upper sub len find match IsShown CreateFromBagAndSlot AddWaypoint")

-- The game's own tables, allowed only as the left side of a method call.
local SAFE_OBJECTS = set("ItemLocation MerchantFrame AuctionHouseFrame AuctionFrame TomTom")

-- Using a bag item at a merchant sells it, whatever it is. Such a script
-- skips the box only if it checks for grey quality. This catches a careless
-- script, not a devious one; the merchant's buyback tab is the way back.
local SELLS = set("C_Container.UseContainerItem UseContainerItem")

-- Splits code into tokens: names (with their dots, as in C_Map.GetMapInfo),
-- numbers, strings and single symbols. Returns nil for anything it does not
-- follow with certainty, comments and [[long strings]] among them.
local function tokenize(code)
	local tokens, at = {}, 1
	while true do
		at = code:find("%S", at)
		if not at then
			return tokens
		end
		local c, two = code:sub(at, at), code:sub(at, at + 1)
		local stop
		local kind = "symbol"
		if two == "--" or two == "[[" or two == "[=" then
			return nil
		elseif c == '"' or c == "'" then
			kind, stop = "string", at + 1
			while code:sub(stop, stop) ~= c do
				if stop > #code then
					return nil
				end
				stop = stop + (code:sub(stop, stop) == "\\" and 2 or 1)
			end
		elseif c:find("[%a_]") then
			kind = "name"
			_, stop = code:find("^[%w_]+", at)
			while true do
				local _, more = code:find("^%s*%.%s*[%a_][%w_]*", stop + 1)
				if not more then
					break
				end
				stop = more
			end
		elseif c:find("%d") then
			kind = "number"
			_, stop = code:find("^%d+", at)
			local _, fraction = code:find("^%.%d+", stop + 1)
			stop = fraction or stop
			-- No 0x10 or 1e9, and nothing big enough to hang the game in a loop.
			if stop - at > 6 or code:find("^[%w_]", stop + 1) then
				return nil
			end
		elseif two == ".." or two == "==" or two == "~=" or two == "<=" or two == ">=" then
			stop = at + 1
		else
			stop = at
		end
		local text = code:sub(at, stop)
		if kind == "name" then
			text = text:gsub("%s", "")
		end
		tokens[#tokens + 1] = { kind = kind, text = text }
		at = stop + 1
	end
end

-- Scripts that act on one quest or item by its number, and nothing else.
-- Only these exact forms are recognised, so what the box says about them can
-- be relied on.
local function bare(code)
	return (code:gsub("[%s;]", ""))
end

local function equipTarget(code)
	local id = bare(code):match("^C_Item%.EquipItemByName%((%d+),?%d*%)$")
		or bare(code):match("^EquipItemByName%((%d+),?%d*%)$")
	return tonumber(id)
end

local function abandonTarget(code)
	return tonumber(bare(code):match(
		"^C_QuestLog%.SetSelectedQuest%((%d+)%)C_QuestLog%.SetAbandonQuest%(%)C_QuestLog%.AbandonQuest%(%)$"))
end

-- True when the item is in the bags and equipping it changes nothing for
-- good: every copy is already bound, or it is of a kind that never binds.
local function alreadyBound(id)
	local found = false
	for bag = 0, NUM_BAG_SLOTS or 4 do
		for slot = 1, ns.Clean(C_Container.GetContainerNumSlots(bag)) or 0 do
			local info = C_Container.GetContainerItemInfo(bag, slot)
			if info and ns.Clean(info.itemID) == id then
				found = true
				local bindType = ns.Clean((select(14, C_Item.GetItemInfo(id))))
				if not ns.Clean(info.isBound) and bindType ~= 0 then
					return false
				end
			end
		end
	end
	return found
end

-- True when every name in the code is on the lists above, or is a variable
-- of the script's own, and anything it sells is checked to be grey.
local function runsDirectly(code)
	local item = equipTarget(code)
	if item then
		return alreadyBound(item)
	end
	local post = auctionTarget(code)
	if post then
		local _, ask = checkAuction(post)
		return not ask
	end
	local tokens = tokenize(code)
	if not tokens then
		return false
	end
	local function text(i)
		return tokens[i] and tokens[i].text
	end

	-- Names the script declares: local a, b / local function f / for k, v /
	-- function parameters. Outside its block such a name means the global of
	-- the same name, so one that is a function or a table there is refused.
	-- Plain values are fine: addons often leave behind an "x" or a "_".
	local HARMLESS = { ["nil"] = true, number = true, string = true, boolean = true }
	local own = {}
	local function declare(i)
		while tokens[i] and tokens[i].kind == "name" do
			local name = text(i)
			if name:find(".", 1, true) or KEYWORDS[name] or not HARMLESS[type(_G[name])] then
				return false
			end
			own[name] = true
			if text(i + 1) ~= "," then
				break
			end
			i = i + 2
		end
		return true
	end
	for i = 1, #tokens do
		local word, ok = text(i), true
		if tokens[i].kind == "name" then
			if word == "local" and text(i + 1) == "function" then
				ok = declare(i + 2)
			elseif word == "local" or word == "for" then
				ok = declare(i + 1)
			elseif word == "function" then
				if text(i + 1) == "(" then
					ok = text(i + 2) == ")" or declare(i + 2)
				elseif text(i - 1) == "local" and text(i + 2) == "(" then
					ok = text(i + 3) == ")" or declare(i + 3)
				else
					ok = false -- defines a global
				end
			end
		end
		if not ok then
			return false
		end
	end

	local sells, checksGrey, functions = false, false, false
	for i = 1, #tokens do
		if tokens[i].kind == "name" then
			functions = functions or text(i) == "function"
		end
	end
	local brackets = {} -- the brackets open at this point
	for i = 1, #tokens do
		if tokens[i].kind == "symbol" then
			if text(i) == "(" or text(i) == "{" or text(i) == "[" then
				brackets[#brackets + 1] = text(i)
			elseif text(i) == ")" or text(i) == "}" or text(i) == "]" then
				brackets[#brackets] = nil
			end
		end
		sells = sells or tokens[i].kind == "name" and SELLS[text(i)]
		checksGrey = checksGrey or tokens[i].kind == "name" and text(i):find("%.quality$")
			and text(i + 1) == "==" and text(i + 2) == "0"
		if tokens[i].kind == "name" and not KEYWORDS[text(i)] then
			local name, before, after = text(i), text(i - 1), text(i + 1)
			if before == ":" then
				if not SAFE_METHODS[name] then
					return false
				end
			elseif after == "=" and (before == "{" or before == ",") and brackets[#brackets] == "{"
				and not functions and not name:find(".", 1, true) then
				-- A key in a table, as in { title = "Here" }; not a variable.
			elseif before == "." then
				return false -- a field of something other than a plain name
			elseif SAFE[name] then
				if after == "=" or after == "," and before ~= "(" and before ~= "," then
					return false -- may be replacing the game's own function
				end
			elseif SAFE_OBJECTS[name] then
				if after ~= ":" then
					return false
				end
			elseif not own[name:match("^[^.]+")] then
				return false
			end
		end
	end
	-- Assigning to several names at once could still hide a listed one.
	for i = 1, #tokens - 1 do
		if text(i) == "," and tokens[i + 1].kind == "name" and SAFE[text(i + 1)] and text(i + 2) == "=" then
			return false
		end
	end
	return not sells or checksGrey and true or false
end

----------------------------------------------------------------------
-- Running
----------------------------------------------------------------------

-- Returns true if the script ran to the end.
local function run(code)
	-- /run asks for consent the first time it is used. Leave that to the game.
	if AreDangerousScriptsAllowed and not AreDangerousScriptsAllowed() then
		ns.Note("The game has scripts turned off. Type /run print(1) once, accept its warning, then try again.")
		return false
	end
	if not loadstring then
		if RunScript then
			RunScript(code)
			return true
		end
		ns.Note("This game client does not let addons run scripts.")
		return false
	end
	local chunk, err = loadstring(code, "ClaudeChat script")
	if not chunk then
		ns.Note("That script has a mistake in it: " .. ns.Plain(err))
		return false
	end
	local ok, problem = pcall(chunk)
	if ok then
		ns.Note("Script ran.")
	else
		ns.Note("The script stopped with an error: " .. ns.Plain(problem))
	end
	return ok
end

----------------------------------------------------------------------
-- The box: every script of an offer, each with its own Run button
----------------------------------------------------------------------

-- Offers by id: { codes = { ... }, done = { [n] = true } }
local offers, order, count = {}, {}, 0
local frame

-- Returns what to say about a script, and whether it is a warning. Quest and
-- item names come from the game, not from Claude.
local function noteFor(code)
	local item, quest = equipTarget(code), abandonTarget(code)
	if item then
		local name = ns.Plain(ns.Clean((C_Item.GetItemInfo(item))) or "item " .. item)
		if alreadyBound(item) then
			return "Equips " .. name .. ".", false
		end
		return "Equips " .. name .. ". It may bind to you, and then it cannot be sold to other players.", true
	elseif quest then
		local name = C_QuestLog.GetTitleForQuestID and ns.Clean(C_QuestLog.GetTitleForQuestID(quest))
		return "Abandons the quest " .. ns.Plain(name or "number " .. quest) .. ". Its progress is lost.", true
	end
	local post = auctionTarget(code)
	if post then
		return checkAuction(post)
	end
	local found = {}
	for _, name in ipairs(RISKY) do
		if code:find(name, 1, true) then
			found[#found + 1] = name
		end
	end
	if runsDirectly(code) then
		return "", false
	end
	return #found > 0 and ("Read carefully, this uses: " .. table.concat(found, ", "))
		or "Read it first: this is not on the list of everyday scripts.", true
end

local function createButton(parent, label, onClick)
	local b = CreateFrame("Button", nil, parent, "UIPanelButtonTemplate")
	b:SetSize(90, 24)
	b:SetText(label)
	b:SetScript("OnClick", onClick)
	return b
end

local function createFrame()
	local f = CreateFrame("Frame", "ClaudeChatRunFrame", UIParent)
	f:SetFrameStrata("DIALOG")
	f:SetPoint("CENTER")
	f:EnableMouse(true)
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

local function createRow(f, n)
	local row = {}
	row.code = f:CreateFontString(nil, "ARTWORK", "ChatFontNormal")
	row.code:SetWidth(390)
	row.code:SetJustifyH("LEFT")
	row.code:SetWordWrap(true)
	row.code:SetNonSpaceWrap(true)
	row.warning = f:CreateFontString(nil, "ARTWORK", "GameFontNormal")
	row.warning:SetWidth(390)
	row.warning:SetJustifyH("LEFT")
	row.run = createButton(f, "Run", function()
		local offer = f.offer
		local code = offer and offer.codes[n]
		if not code or offer.done[n] then
			return
		end
		if #offer.codes == 1 then
			f.offer = nil
			f:Hide()
			run(code)
		elseif run(code) then
			-- Once each, so a second click cannot post an item twice.
			offer.done[n] = true
			row.run:SetText("Done")
			row.run:Disable()
		end
	end)
	f.rows[n] = row
	return row
end

-- Opens the box for one offer, or for the newest when no id is given.
function ns.ReviewScript(id)
	local offer = offers[id or order[#order]]
	if not offer then
		ns.Note(id and "That script is no longer available. Ask Claude for it again." or "Claude has not sent a script yet.")
		return
	end
	frame = frame or createFrame()
	frame.offer = offer
	local many = #offer.codes > 1
	frame.title:SetText(many and "Scripts from Claude: run them one at a time" or "Run this script from Claude?")
	frame.close:SetText(many and "Close" or "Cancel")

	local y = 36
	for n = 1, math.max(#offer.codes, #frame.rows) do
		local row, code = frame.rows[n] or createRow(frame, n), offer.codes[n]
		row.code:ClearAllPoints()
		row.warning:ClearAllPoints()
		row.run:ClearAllPoints()
		if code then
			row.code:SetText(ns.Plain(code)) -- "|" codes could hide or recolour text
			local note, warn = noteFor(code)
			row.warning:SetText(note)
			row.warning:SetTextColor(warn and 1 or 0.7, warn and 0.3 or 0.7, warn and 0.3 or 0.7)
			row.run:SetText(offer.done[n] and "Done" or "Run")
			if offer.done[n] then
				row.run:Disable()
			else
				row.run:Enable()
			end
			row.code:SetPoint("TOPLEFT", 16, -y)
			row.run:SetPoint("TOPRIGHT", -16, -y)
			local height = row.code:GetStringHeight()
			row.warning:SetPoint("TOPLEFT", 16, -(y + height + 4))
			y = y + math.max(24, height + 4 + row.warning:GetStringHeight()) + 12
			row.code:Show()
			row.warning:Show()
			row.run:Show()
		else
			row.code:Hide()
			row.warning:Hide()
			row.run:Hide()
		end
	end
	frame:SetSize(520, y + 40)
	frame:Show()
end

----------------------------------------------------------------------
-- Links under a reply
----------------------------------------------------------------------

local function linksWork()
	return type(LinkUtil) == "table" and LinkUtil.IsLinkHandlerRegistered and EventRegistry
		and LinkUtil.IsLinkHandlerRegistered("addon")
end

-- Returns the code of a /run line, or nil and, for a /run line that cannot
-- be offered, the reason.
local function parse(line)
	local name, code = line:match("^%s*/(%a+)%s+(.-)%s*$")
	name = name and name:lower()
	if (name ~= "run" and name ~= "script") or code == "" then
		return nil
	end
	if #code > MAX_CODE then
		return nil, "it is too long to show in full"
	end
	if code:find("[^\32-\126]") then
		return nil, "it contains characters that may not display"
	end
	return code
end

local function offer(codes)
	count = count + 1
	-- The time keeps links from before a /reload from pointing at a newer
	-- script.
	local id = string.format("%x-%d", ns.Now(), count)
	offers[id] = { codes = codes, done = {} }
	order[#order + 1] = id
	if #order > MAX_OFFERS then
		offers[table.remove(order, 1)] = nil
	end
	if not linksWork() then
		ns.Note("Type /claude run to review that.")
		return
	end
	local label = #codes > 1 and ("Review " .. #codes .. " scripts")
		or runsDirectly(codes[1]) and "Run" or "Review script"
	ns.Print("   " .. ns.COLOR .. "|H" .. LINK .. id .. "|h[" .. label .. "]|h|r", nil, nil, nil, true)
end

function ns.OfferScripts(text)
	local codes, size = {}, 0
	for line in (tostring(text) .. "\n"):gmatch("(.-)\r?\n") do
		local code, problem = parse(line)
		if code then
			-- A long set is split over several boxes, so that each one fits
			-- on the screen.
			if #codes > 0 and (#codes == MAX_ROWS or size + #code > MAX_BOX) then
				offer(codes)
				codes, size = {}, 0
			end
			codes[#codes + 1] = code
			size = size + #code
		elseif problem then
			ns.Note("No link for one script: " .. problem .. ".")
		end
	end
	if #codes > 0 then
		offer(codes)
	end
end

if EventRegistry and EventRegistry.RegisterCallback then
	EventRegistry:RegisterCallback("SetItemRef", function(_, link)
		if type(link) == "string" and link:sub(1, #LINK) == LINK then
			local id = link:sub(#LINK + 1)
			local codes = offers[id] and offers[id].codes
			-- Checked again now, not remembered from when the link was made.
			if codes and #codes == 1 and runsDirectly(codes[1]) then
				run(codes[1])
			else
				ns.ReviewScript(id)
			end
		end
	end, {})
end
