local _, ns = ...

-- Scripts in Claude's replies. A line that starts with /run or /script gets
-- a link under it. If the script only reads and prints game information, the
-- link is [Run] and runs it at once. Anything else gets [Review script],
-- which opens a box showing the exact code with a Run button. Nothing runs
-- without a click.
--
-- Replies can be influenced by text other people wrote (player names, web
-- pages), so the box must show everything that would run. Code that could
-- be displayed differently from what it is, or is too long to show whole,
-- is not offered.

local MAX_CODE = 1000
local MAX_SCRIPTS = 20
local LINK = "addon:ClaudeChat:run:"

-- Names the box points out. Only a prompt to read carefully: code can be
-- written to avoid this list, so it does not decide what skips the box.
local RISKY = {
	"SendMail", "SetSendMailMoney", "AcceptTrade", "SetTradeMoney", "DeleteCursorItem",
	"SendChatMessage", "GuildDisband", "GuildUninvite", "GuildBank", "PlaceAuctionBid",
	"PostItem", "PostCommodity", "BuyMerchantItem", "UseContainerItem", "loadstring",
	"RunScript", "getfenv", "_G",
}

----------------------------------------------------------------------
-- Which scripts may skip the box
----------------------------------------------------------------------

-- A list of what is harmless, not of what is harmful: a name that is missing
-- here only costs the player one more click. Everything listed must do no
-- more than read or print. Never add a bare namespace such as C_Map, since
-- that would let a script reach everything in it.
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
]])

local SAFE_METHODS = set("GetXY format lower upper sub len find match")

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

-- True when every name in the code is on the lists above, or is a variable
-- of the script's own.
local function onlyReads(code)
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

	for i = 1, #tokens do
		if tokens[i].kind == "name" and not KEYWORDS[text(i)] then
			local name, before, after = text(i), text(i - 1), text(i + 1)
			if before == ":" then
				if not SAFE_METHODS[name] then
					return false
				end
			elseif before == "." then
				return false -- a field of something other than a plain name
			elseif SAFE[name] then
				if after == "=" or after == "," and before ~= "(" and before ~= "," then
					return false -- may be replacing the game's own function
				end
			elseif not own[name:match("^[^.]+")] then
				return false
			end
		end
	end
	-- Assigning to several names at once could still hide a listed one.
	for i = 1, #tokens - 1 do
		if text(i) == "," and SAFE[text(i + 1)] and text(i + 2) == "=" then
			return false
		end
	end
	return true
end

----------------------------------------------------------------------
-- Offering, reviewing and running
----------------------------------------------------------------------

local scripts, order, count = {}, {}, 0
local frame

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

function ns.OfferScripts(text)
	for line in (tostring(text) .. "\n"):gmatch("(.-)\r?\n") do
		local code, problem = parse(line)
		if code then
			count = count + 1
			-- The time keeps links from before a /reload from pointing at
			-- a newer script.
			local id = string.format("%x-%d", ns.Now(), count)
			scripts[id] = code
			order[#order + 1] = id
			if #order > MAX_SCRIPTS then
				scripts[table.remove(order, 1)] = nil
			end
			if linksWork() then
				ns.Print("   " .. ns.COLOR .. "|H" .. LINK .. id .. "|h"
					.. (onlyReads(code) and "[Run]" or "[Review script]") .. "|h|r", nil, nil, nil, true)
			else
				ns.Note("Type /claude run to review that script.")
			end
		elseif problem then
			ns.Note("No Run button for that script: " .. problem .. ".")
		end
	end
end

local function run(code)
	-- /run asks for consent the first time it is used. Leave that to the game.
	if AreDangerousScriptsAllowed and not AreDangerousScriptsAllowed() then
		ns.Note("The game has scripts turned off. Type /run print(1) once, accept its warning, then try again.")
		return
	end
	if not loadstring then
		if RunScript then
			RunScript(code)
		else
			ns.Note("This game client does not let addons run scripts.")
		end
		return
	end
	local chunk, err = loadstring(code, "ClaudeChat script")
	if not chunk then
		ns.Note("That script has a mistake in it: " .. ns.Plain(err))
		return
	end
	local ok, problem = pcall(chunk)
	if ok then
		ns.Note("Script ran.")
	else
		ns.Note("The script stopped with an error: " .. ns.Plain(problem))
	end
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

	local title = f:CreateFontString(nil, "ARTWORK", "GameFontNormal")
	title:SetPoint("TOP", 0, -12)
	title:SetText("Run this script from Claude?")

	f.code = f:CreateFontString(nil, "ARTWORK", "ChatFontNormal")
	f.code:SetPoint("TOPLEFT", 16, -36)
	f.code:SetWidth(488)
	f.code:SetJustifyH("LEFT")
	f.code:SetWordWrap(true)
	f.code:SetNonSpaceWrap(true)

	f.warning = f:CreateFontString(nil, "ARTWORK", "GameFontNormal")
	f.warning:SetPoint("BOTTOMLEFT", 16, 46)
	f.warning:SetWidth(488)
	f.warning:SetJustifyH("LEFT")
	f.warning:SetTextColor(1, 0.3, 0.3)

	local function button(label, point, x, onClick)
		local b = CreateFrame("Button", nil, f, "UIPanelButtonTemplate")
		b:SetSize(110, 24)
		b:SetPoint(point, x, 12)
		b:SetText(label)
		b:SetScript("OnClick", onClick)
		return b
	end
	f.run = button("Run", "BOTTOMLEFT", 16, function()
		local code = f.script
		f.script = nil
		f:Hide()
		if code then
			run(code)
		end
	end)
	f.cancel = button("Cancel", "BOTTOMRIGHT", -16, function()
		f.script = nil
		f:Hide()
	end)
	-- Escape closes it.
	if UISpecialFrames then
		table.insert(UISpecialFrames, "ClaudeChatRunFrame")
	end
	return f
end

-- Opens the box for one script, or for the newest when no id is given.
function ns.ReviewScript(id)
	local code = scripts[id or order[#order]]
	if not code then
		ns.Note(id and "That script is no longer available. Ask Claude for it again." or "Claude has not sent a script yet.")
		return
	end
	frame = frame or createFrame()
	local found = {}
	for _, name in ipairs(RISKY) do
		if code:find(name, 1, true) then
			found[#found + 1] = name
		end
	end
	frame.script = code
	frame.code:SetText(ns.Plain(code)) -- "|" codes could hide or recolour text
	frame.warning:SetText(#found > 0 and ("Read carefully, this uses: " .. table.concat(found, ", "))
		or not onlyReads(code) and "Read it first: this may do more than show information." or "")
	frame:SetSize(520, 36 + frame.code:GetStringHeight() + 12 + frame.warning:GetStringHeight() + 50)
	frame:Show()
end

if EventRegistry and EventRegistry.RegisterCallback then
	EventRegistry:RegisterCallback("SetItemRef", function(_, link)
		if type(link) == "string" and link:sub(1, #LINK) == LINK then
			local id = link:sub(#LINK + 1)
			-- Checked again now, not remembered from when the link was made.
			if scripts[id] and onlyReads(scripts[id]) then
				run(scripts[id])
			else
				ns.ReviewScript(id)
			end
		end
	end, {})
end
