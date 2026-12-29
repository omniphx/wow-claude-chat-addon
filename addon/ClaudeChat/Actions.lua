local _, ns = ...

-- The everyday things a reply can offer with one click. Claude writes them
-- as /run ClaudeChat.Name(numbers); the text is matched here and never run
-- as code, so the addon decides what happens, checks that it can, and says
-- what it did. Arguments are numbers only: names shown to the player come
-- from the game, not from Claude.
--
-- Each action has:
--   args     how many numbers it takes, fewest and most
--   calls    the game functions it uses, to recognise a report of one blocked
--   label    what it does, for the link and the box
--   blocked  why it cannot be done right now, or nil
--   ask      why the player should look at it first, or nil
--   act      does it; returns what to say, and true if it must not be repeated

local S = ns.Clean
local Actions = {}

----------------------------------------------------------------------
-- Items
----------------------------------------------------------------------

local function coins(copper)
	local parts = {}
	local gold, silver = math.floor(copper / 10000), math.floor(copper / 100) % 100
	if gold > 0 then
		parts[#parts + 1] = gold .. "g"
	end
	if silver > 0 then
		parts[#parts + 1] = silver .. "s"
	end
	if copper % 100 > 0 or #parts == 0 then
		parts[#parts + 1] = copper % 100 .. "c"
	end
	return table.concat(parts, " ")
end

local function linkName(link)
	return link and link:match("%[(.-)%]")
end

local function itemName(id)
	return S((C_Item.GetItemInfo(id))) or "item " .. id
end

-- Calls fn(bag, slot, info) for every filled bag slot.
function ns.EachItem(fn)
	if not C_Container then
		return
	end
	for bag = 0, NUM_BAG_SLOTS or 4 do
		for slot = 1, S(C_Container.GetContainerNumSlots(bag)) or 0 do
			local info = C_Container.GetContainerItemInfo(bag, slot)
			if info then
				fn(bag, slot, info)
			end
		end
	end
end

-- What the bags hold of one item. `mixed` means that the same id covers
-- different items, as with "of the Bear" and "of the Eagle".
local function inBags(id, unboundOnly)
	local found
	ns.EachItem(function(bag, slot, info)
		if S(info.itemID) ~= id or unboundOnly and S(info.isBound) then
			return
		end
		local name = linkName(S(info.hyperlink)) or S(info.itemName)
		found = found or { bag = bag, slot = slot, name = name, count = 0, allBound = true }
		found.count = found.count + (S(info.stackCount) or 1)
		found.allBound = found.allBound and S(info.isBound) == true
		found.mixed = found.mixed or found.name ~= name
	end)
	return found
end

----------------------------------------------------------------------
-- Selling greys
----------------------------------------------------------------------

local BUYBACK = 12 -- a merchant keeps this many; more in one go could not all be bought back

local function greys()
	local list = {}
	ns.EachItem(function(bag, slot, info)
		if S(info.quality) ~= 0 or S(info.hasNoValue) or S(info.isLocked) then
			return
		end
		local quest = C_Container.GetContainerItemQuestInfo and C_Container.GetContainerItemQuestInfo(bag, slot)
		if type(quest) == "table" and S(quest.isQuestItem) then
			return
		end
		local id = S(info.itemID)
		local price = id and S((select(11, C_Item.GetItemInfo(id)))) or 0
		list[#list + 1] = { bag = bag, slot = slot, worth = price * (S(info.stackCount) or 1) }
	end)
	return list
end

Actions.SellGreys = {
	args = { 0, 0 },
	calls = { "UseContainerItem" },
	label = function()
		return "Sell your grey items"
	end,
	blocked = function()
		if InCombatLockdown and InCombatLockdown() then
			return "You are in combat. Click again when it ends."
		elseif not (MerchantFrame and MerchantFrame:IsShown()) then
			return "Open a merchant first, then click again."
		elseif #greys() == 0 then
			return "You have no grey items to sell."
		end
	end,
	act = function()
		local list = greys()
		local count, worth = math.min(#list, BUYBACK), 0
		for i = 1, count do
			C_Container.UseContainerItem(list[i].bag, list[i].slot)
			worth = worth + list[i].worth
		end
		local text = string.format("Selling %d grey %s for %s. The merchant's buyback tab has them if you change your mind.",
			count, count == 1 and "stack" or "stacks", coins(worth))
		if #list > count then
			text = text .. " Click again for the other " .. #list - count .. "."
		end
		return text
	end,
}

----------------------------------------------------------------------
-- Posting an auction
----------------------------------------------------------------------

local LOW = 0.7 -- share of the cheapest listing below which the player is asked
local DURATION = 2 -- the middle of the game's three lengths

-- Some auction houses take whole silver only, and drop other prices silently.
local function validPrice(copper)
	if C_AuctionHouse and C_AuctionHouse.SupportsCopperValues and not C_AuctionHouse.SupportsCopperValues() then
		return math.ceil(copper / 100) * 100
	end
	return copper
end

-- The lowest price each in the search now on screen, or nil.
local function cheapestSeen(id)
	local best
	local function consider(price)
		price = S(price)
		if type(price) == "number" and price > 0 and (not best or price < best) then
			best = price
		end
	end
	pcall(function()
		for _, result in ipairs(C_AuctionHouse.GetBrowseResults()) do
			if result.itemKey and S(result.itemKey.itemID) == id then
				consider(result.minPrice)
			end
		end
	end)
	pcall(function()
		local first = C_AuctionHouse.GetCommoditySearchResultInfo(id, 1)
		consider(first and first.unitPrice)
	end)
	pcall(function()
		local first = C_AuctionHouse.GetItemSearchResultInfo(C_AuctionHouse.MakeItemKey(id), 1)
		consider(first and first.buyoutAmount)
	end)
	return best
end

local function describePost(id, count, price)
	local item = inBags(id, true)
	return string.format("%d %s at %s each", count, item and item.name or itemName(id), coins(validPrice(price)))
end

local posted -- the auction the game has not answered for yet
local visit = 0 -- counts visits to the auction house; a price warning is good for one
local ANSWER = 5 -- seconds to wait for that answer

function ns.ForgetPost()
	posted = nil
end

Actions.PostAuction = {
	args = { 3, 3 },
	calls = { "PostItem", "PostCommodity" }, -- and their Confirm forms
	label = function(id, count, price)
		return "Post " .. describePost(id, count, price)
	end,
	blocked = function(id, count, price)
		if count < 1 or price < 1 then
			return "That auction needs a count and a price above zero."
		elseif not (C_AuctionHouse and C_AuctionHouse.PostItem) then
			return "This game client has no way for an addon to post auctions."
		elseif not (AuctionHouseFrame and AuctionHouseFrame:IsShown()) then
			return "Open the auction house first, then click again."
		end
		local item = inBags(id, true)
		if not item then
			return itemName(id) .. " is not in your bags, or is bound to you."
		elseif item.mixed then
			return "You have different versions of that item. Post it in the auction house window."
		elseif item.count < count then
			return "You only have " .. item.count .. " of " .. item.name .. "."
		elseif C_AuctionHouse.IsThrottledMessageSystemReady and not C_AuctionHouse.IsThrottledMessageSystemReady()
			or posted and GetTime() - posted.at < ANSWER then
			return "The auction house is busy. Click again in a moment."
		end
	end,
	ask = function(offer, n, id, _, price)
		price = validPrice(price)
		if offer.confirm[n] == visit then
			return "The auction house warns about this price. Run posts it anyway."
		end
		local vendor = S((select(11, C_Item.GetItemInfo(id))))
		if vendor and price < vendor then
			return "A merchant pays more: " .. coins(vendor) .. " each."
		end
		-- "of the Bear" and "of the Eagle" are listed under one id.
		local item = inBags(id, true)
		if item and item.name ~= itemName(id) then
			return "Prices differ between versions of this item, so the addon cannot check this one."
		end
		local cheapest = cheapestSeen(id)
		if not cheapest then
			return "No price to compare with. Search for it in the auction house first, or press Run to post anyway."
		elseif price < cheapest * LOW then
			return "This is far below the cheapest one listed, at " .. coins(cheapest) .. "."
		end
	end,
	act = function(offer, n, id, count, price)
		local text = describePost(id, count, price)
		local item = inBags(id, true)
		local place = ItemLocation:CreateFromBagAndSlot(item.bag, item.slot)
		price = validPrice(price)
		local kind = Enum.ItemCommodityStatus and Enum.ItemCommodityStatus.Commodity
		local commodity = kind ~= nil and C_AuctionHouse.GetItemCommodityStatus(place) == kind
		if offer.confirm[n] == visit then
			if commodity then
				C_AuctionHouse.ConfirmPostCommodity(place, DURATION, count, price)
			else
				C_AuctionHouse.ConfirmPostItem(place, DURATION, count, nil, price)
			end
		else
			local warns
			if commodity then
				warns = C_AuctionHouse.PostCommodity(place, DURATION, count, price)
			else
				warns = C_AuctionHouse.PostItem(place, DURATION, count, nil, price)
			end
			if warns then
				offer.confirm[n] = visit
				-- The game's own question only works for its own sell form.
				C_Timer.After(0, function()
					if StaticPopup_Hide then
						StaticPopup_Hide("AUCTION_HOUSE_POST_WARNING")
					end
				end)
				return "Not posted yet: the auction house warns about this price. Click again to decide."
			end
		end
		posted = { text = text, at = GetTime() }
		return "Sent to the auction house: " .. text .. ".", true
	end,
}

local results = CreateFrame("Frame")
for _, event in ipairs({ "AUCTION_HOUSE_AUCTION_CREATED", "AUCTION_HOUSE_POST_ERROR", "AUCTION_HOUSE_SHOW_ERROR", "AUCTION_HOUSE_CLOSED" }) do
	pcall(results.RegisterEvent, results, event)
end
results:SetScript("OnEvent", function(_, event)
	if event == "AUCTION_HOUSE_CLOSED" then
		visit = visit + 1
	end
	local post = posted
	posted = nil
	if not post or GetTime() - post.at > ANSWER then
		return
	end
	if event == "AUCTION_HOUSE_AUCTION_CREATED" then
		ns.Note("Posted: " .. ns.Plain(post.text) .. ".")
	elseif event ~= "AUCTION_HOUSE_CLOSED" then
		-- The error does not say what it was about, so do not offer to post
		-- again: it may have worked.
		ns.Note("The auction house reported a problem, so " .. ns.Plain(post.text)
			.. " may not be posted. Check your Auctions tab, and ask Claude for a new link if it is missing.")
	end
end)

----------------------------------------------------------------------
-- Equipping an item
----------------------------------------------------------------------

Actions.Equip = {
	args = { 1, 1 },
	calls = { "EquipItemByName" },
	label = function(id)
		local item = inBags(id)
		return "Equip " .. (item and item.name or itemName(id))
	end,
	blocked = function(id)
		if InCombatLockdown and InCombatLockdown() then
			return "You are in combat. Click again when it ends."
		end
		local item = inBags(id)
		if not item then
			if C_Item.IsEquippedItem and C_Item.IsEquippedItem(id) then
				return "You are already wearing " .. itemName(id) .. "."
			end
			return itemName(id) .. " is not in your bags."
		elseif item.mixed then
			return "You have different versions of that item. Equip the one you want from your bags."
		end
	end,
	ask = function(_, _, id)
		local item = inBags(id)
		-- Kind 0 is an item that never binds.
		if item and not item.allBound and S((select(14, C_Item.GetItemInfo(id)))) ~= 0 then
			return "It may bind to you, and then you cannot sell it to other players."
		end
	end,
	act = function(_, _, id)
		local name = itemName(id)
		C_Item.EquipItemByName(id)
		return "Equipping " .. name .. ". If nothing changes, the game did not allow it."
	end,
}

----------------------------------------------------------------------
-- Abandoning a quest
----------------------------------------------------------------------

local function questName(id)
	return S(C_QuestLog.GetTitleForQuestID and C_QuestLog.GetTitleForQuestID(id)) or "quest " .. id
end

Actions.AbandonQuest = {
	args = { 1, 1 },
	calls = { "AbandonQuest" },
	label = function(id)
		return "Abandon " .. questName(id)
	end,
	blocked = function(id)
		if not C_QuestLog.GetLogIndexForQuestID(id) then
			return "That quest is not in your log."
		elseif C_QuestLog.CanAbandonQuest and not C_QuestLog.CanAbandonQuest(id) then
			return "The game does not let you abandon " .. questName(id) .. "."
		end
	end,
	ask = function(_, _, id)
		if S(C_QuestLog.IsComplete(id)) then
			return "This quest is finished and ready to turn in. Abandoning it loses that."
		end
		return "Its progress is lost."
	end,
	act = function(_, _, id)
		local name = questName(id)
		local selected = C_QuestLog.GetSelectedQuest()
		C_QuestLog.SetSelectedQuest(id)
		C_QuestLog.SetAbandonQuest()
		-- The game abandons whichever quest it has marked, so make sure.
		local right = C_QuestLog.GetAbandonQuest() == id
		if right then
			C_QuestLog.AbandonQuest()
		end
		if selected and selected ~= id then
			C_QuestLog.SetSelectedQuest(selected)
		end
		if not right then
			error("the game selected a different quest, so nothing was abandoned", 0)
		end
		return "Abandoned " .. name .. ".", true
	end,
}

----------------------------------------------------------------------
-- Setting a waypoint
----------------------------------------------------------------------

local function mapFor(map)
	return map or S(C_Map.GetBestMapForUnit("player"))
end

Actions.Waypoint = {
	args = { 2, 3 },
	decimals = 2, -- how many of the numbers may have decimals
	calls = { "SetUserWaypoint" },
	label = function(x, y, map)
		map = mapFor(map)
		local info = map and C_Map.GetMapInfo(map)
		return string.format("Set a waypoint at %.1f, %.1f%s", x, y, info and " in " .. (S(info.name) or "?") or "")
	end,
	blocked = function(x, y, map)
		map = mapFor(map)
		if x > 100 or y > 100 then
			return "Those are not map coordinates."
		elseif not map or not C_Map.GetMapInfo(map) then
			return "There is no map for that place."
		elseif not (C_Map.CanSetUserWaypointOnMap and C_Map.CanSetUserWaypointOnMap(map)) and not TomTom then
			return "The game does not allow waypoints on that map."
		end
	end,
	act = function(_, _, x, y, map)
		map = mapFor(map)
		if C_Map.CanSetUserWaypointOnMap and C_Map.CanSetUserWaypointOnMap(map) then
			C_Map.SetUserWaypoint(UiMapPoint.CreateFromCoordinates(map, x / 100, y / 100))
			if C_SuperTrack and C_SuperTrack.SetSuperTrackedUserWaypoint then
				C_SuperTrack.SetSuperTrackedUserWaypoint(true)
			end
		else
			TomTom:AddWaypoint(map, x / 100, y / 100, { title = "Claude" })
		end
		return string.format("Waypoint set at %.1f, %.1f.", x, y)
	end,
}

----------------------------------------------------------------------
-- Reading actions from text
----------------------------------------------------------------------

-- Returns an action and its list of numbers if the code is exactly one
-- call of one, and nothing else.
function ns.ParseAction(code)
	local name, list = code:match("^ClaudeChat%.(%a+)%(([%d%s,%.]*)%);?$")
	local action = name and Actions[name]
	if not action then
		return nil
	end
	local args = {}
	for part in (list:find("%S") and list .. "," or ""):gmatch("(.-),") do
		part = strtrim(part)
		if not (part:match("^%d+$") or #args < (action.decimals or 0) and part:match("^%d+%.%d+$")) or #part > 9 then
			return nil
		end
		args[#args + 1] = tonumber(part)
	end
	if #args < action.args[1] or #args > action.args[2] then
		return nil
	end
	return action, args
end

-- Lets the same line be typed by hand, or used in a longer script. It only
-- offers the link; the click still decides.
ClaudeChat = {}
for name in pairs(Actions) do
	ClaudeChat[name] = function(...)
		ns.OfferScripts("/run ClaudeChat." .. name .. "(" .. strjoin(", ", tostringall(...)) .. ")")
	end
end
