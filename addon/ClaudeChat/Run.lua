local _, ns = ...

-- Scripts in Claude's replies. A line that starts with /run or /script gets
-- a [Review script] link, which opens a box showing the exact code with a
-- Run button. Nothing runs without that click.
--
-- Replies can be influenced by text other people wrote (player names, web
-- pages), so the box must show everything that would run. Code that could
-- be displayed differently from what it is, or is too long to show whole,
-- is not offered.

local MAX_CODE = 1000
local MAX_SCRIPTS = 20
local LINK = "addon:ClaudeChat:run:"

-- Names worth a second look. Only a prompt to read carefully: code can be
-- written to avoid this list, so a script without a warning is not "safe".
local RISKY = {
	"SendMail", "SetSendMailMoney", "AcceptTrade", "SetTradeMoney", "DeleteCursorItem",
	"SendChatMessage", "GuildDisband", "GuildUninvite", "GuildBank", "PlaceAuctionBid",
	"PostItem", "PostCommodity", "BuyMerchantItem", "UseContainerItem", "loadstring",
	"RunScript", "getfenv", "_G",
}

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
				ns.Print("   " .. ns.COLOR .. "|H" .. LINK .. id .. "|h[Review script]|h|r", nil, nil, nil, true)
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
	frame.warning:SetText(#found > 0 and ("Read carefully, this uses: " .. table.concat(found, ", ")) or "")
	frame:SetSize(520, 36 + frame.code:GetStringHeight() + 12 + frame.warning:GetStringHeight() + 50)
	frame:Show()
end

if EventRegistry and EventRegistry.RegisterCallback then
	EventRegistry:RegisterCallback("SetItemRef", function(_, link)
		if type(link) == "string" and link:sub(1, #LINK) == LINK then
			ns.ReviewScript(link:sub(#LINK + 1))
		end
	end, {})
end
