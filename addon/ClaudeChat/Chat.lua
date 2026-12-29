local _, ns = ...

-- The chat side: /claude, the input line, and printing the conversation.
--
-- Claude gets its own input line, placed exactly over the game's, instead
-- of borrowing the game's edit box. Nothing typed for Claude can then end
-- up in /say by accident, and the game's own box stays untouched for
-- slash commands and macros.

local sticky = false -- Enter opens the Claude line instead of normal chat
local baseline -- the normal chat channel at the time Claude mode began
local box
local history, historyAt = {}, 0

----------------------------------------------------------------------
-- Printing
----------------------------------------------------------------------

-- `render` turns a line into chat text; without it the line is shown
-- literally. `links` is passed on to it.
local function printLines(prefix, text, r, g, b, render, links)
	render = render or ns.Plain
	local first = true
	for line in (text .. "\n"):gmatch("(.-)\r?\n") do
		if line:find("%S") then
			ns.Print((first and prefix or "   ") .. render(line, links), r, g, b, true)
			first = false
		end
	end
end

----------------------------------------------------------------------
-- Item and quest links
----------------------------------------------------------------------

-- Claude writes [item:2512 Rough Arrow] and [quest:224 In Defense of the
-- King's Lands]. The addon turns them into the game's own links, so a
-- click shows the tooltip and shift-click shares it. The link, name and
-- colour come from the game. If the game's name for that id is not the one
-- Claude wrote, the id is wrong, and only the name is shown.
local MARKER = "%[(%a+):(%d+)%s([^%[%]\n]+)%]"
local MAX_LINKS = 20 -- per reply; the rest are shown as plain names
local LOAD_WAIT = 1.5 -- seconds to wait for names the game has to look up

local function sameName(a, b)
	local function plain(name)
		return (strtrim(name):gsub("\226\128\153", "'"):lower()) -- a curly apostrophe
	end
	return a ~= nil and plain(a) == plain(b)
end

-- The link of an item the player has, which shows its suffix and enchants.
local function ownedLink(id, name)
	local function matches(link)
		link = ns.Clean(link)
		return type(link) == "string" and tonumber(link:match("|Hitem:(%d+)")) == id
			and sameName(link:match("%[(.-)%]"), name) and link
	end
	for slot = 1, 19 do
		local link = matches(GetInventoryItemLink("player", slot))
		if link then
			return link
		end
	end
	local found
	ns.EachItem(function(_, _, info)
		found = found or matches(info.hyperlink)
	end)
	return found
end

-- Each returns the link, false if the id does not belong to that name, or
-- nil if the game does not have the name yet. `load` asks the game for it.
local LINKS = {
	item = function(id, name, load)
		local link = ownedLink(id, name)
		if link then
			return link
		elseif C_Item.DoesItemExistByID and not C_Item.DoesItemExistByID(id) then
			return false
		end
		local known, itemLink = C_Item.GetItemInfo(id)
		known, itemLink = ns.Clean(known), ns.Clean(itemLink)
		if known and itemLink then
			return sameName(known, name) and itemLink
		elseif load then
			C_Item.RequestLoadItemDataByID(id)
		end
	end,
	quest = function(id, name, load)
		local title = ns.Clean(C_QuestLog.GetTitleForQuestID(id))
		if title and title ~= "" then
			-- Level 0 is what Forever expects in a quest link. It works for
			-- quests that are not in the log, unlike GetQuestLink.
			return sameName(title, name) and "|cffffff00|Hquest:" .. id .. ":0|h[" .. ns.Plain(title) .. "]|h|r"
		elseif load then
			C_QuestLog.RequestLoadQuestByID(id)
		end
	end,
}

local function findLink(kind, id, name, load)
	local find = LINKS[kind:lower()]
	if not find or #id > 9 then
		return false
	end
	local ok, link = pcall(find, tonumber(id), name, load)
	return ok and link -- false after an error, nil while loading
end

-- Looks up what a reply names. `links` holds the answers by marker, and
-- `missing` the names the game still has to load.
local function lookUp(reply)
	local links, missing, count = {}, {}, 0
	for line in ((not reply.err and reply.text or "") .. "\n"):gmatch("(.-)\n") do
		for kind, id, name in (ns.IsScriptLine(line) and "" or line):gmatch(MARKER) do
			local key = kind .. ":" .. id .. " " .. name
			if links[key] == nil and not missing[key] then
				count = count + 1
				local link = count <= MAX_LINKS and findLink(kind, id, name, true)
				links[key] = link
				if link == nil then
					missing[key] = { kind, id, name }
				end
			end
		end
	end
	return links, missing
end

-- One line of a reply as chat text. Everything but the links is literal.
local function withLinks(line, links)
	if ns.IsScriptLine(line) then
		return ns.Plain(line)
	end
	local out, at = {}, 1
	while true do
		local from, to, kind, id, name = line:find(MARKER, at)
		if not from then
			break
		end
		out[#out + 1] = ns.Plain(line:sub(at, from - 1))
		out[#out + 1] = links[kind .. ":" .. id .. " " .. name]
			or ns.Plain(LINKS[kind:lower()] and strtrim(name) or line:sub(from, to))
		at = to + 1
	end
	out[#out + 1] = ns.Plain(line:sub(at))
	return table.concat(out)
end

----------------------------------------------------------------------
-- Replies
----------------------------------------------------------------------

local function show(reply, links)
	if reply.err then
		ns.Note(ns.Plain(reply.text or "Something went wrong."))
	else
		printLines(ns.Tag() .. " ", reply.text or "", 1, 0.86, 0.76, withLinks, links)
		-- A problem with a script must not cost the player other replies.
		local ok, err = pcall(ns.OfferScripts, reply.text or "")
		if not ok then
			ns.Note("Could not offer that script: " .. ns.Plain(tostring(err)))
		end
	end
	ns.AlertWindow()
end

-- Replies held back until their names are loaded, oldest first.
local held = {}
local polling = false

local function isReady(entry)
	for key, marker in pairs(entry.missing) do
		local link = findLink(marker[1], marker[2], marker[3])
		if link ~= nil then
			entry.links[key], entry.missing[key] = link, nil
		end
	end
	return not next(entry.missing) or GetTime() >= entry.deadline
end

-- Shows the held replies that are ready, or all of them.
local function release(all)
	while held[1] and (all or isReady(held[1])) do
		local entry = table.remove(held, 1)
		local ok, err = pcall(show, entry.reply, entry.links)
		if not ok then
			ns.Note("Could not show a reply: " .. ns.Plain(tostring(err)))
		end
	end
end

local function poll()
	polling = held[1] ~= nil
	if polling then
		C_Timer.After(0.1, poll) -- first, so that an error cannot stop the queue
		release()
	end
end

function ns.ShowReply(reply)
	local links, missing = lookUp(reply)
	if not next(missing) and not held[1] then
		return show(reply, links)
	end
	held[#held + 1] = { reply = reply, links = links, missing = missing, deadline = GetTime() + LOAD_WAIT }
	if not polling then
		polling = true
		C_Timer.After(0.1, poll)
	end
end

-- A reply still held at logout or /reload is kept for the next session: the
-- bridge has already delivered it and will not do so again.
local function restoreKept()
	local kept, others = ClaudeChatDB.held, {}
	if type(kept) ~= "table" then
		kept = {}
	end
	for _, reply in ipairs(kept) do
		if type(reply) == "table" and reply.char ~= ns.Char() then
			others[#others + 1] = reply
		end
	end
	ClaudeChatDB.held = #others > 0 and others or nil
	for _, reply in ipairs(kept) do
		if type(reply) == "table" and reply.char == ns.Char() then
			ns.ShowReply(reply)
		end
	end
end

local keeper = CreateFrame("Frame")
keeper:RegisterEvent("PLAYER_LOGOUT")
keeper:RegisterEvent("PLAYER_ENTERING_WORLD")
keeper:SetScript("OnEvent", function(self, event)
	if type(ClaudeChatDB) ~= "table" then
		return
	end
	if event == "PLAYER_LOGOUT" then
		if #held > 0 and type(ClaudeChatDB.held) ~= "table" then
			ClaudeChatDB.held = {}
		end
		for _, entry in ipairs(held) do
			table.insert(ClaudeChatDB.held, { char = ns.Char(), text = entry.reply.text, err = entry.reply.err })
		end
		held = {}
	else
		self:UnregisterEvent("PLAYER_ENTERING_WORLD")
		-- After Window.lua has put the old lines back, or this would come twice.
		C_Timer.After(2, restoreKept)
	end
end)

local function say(text)
	printLines(ns.Tag() .. " |cffbbbbbbYou:|r ", text, 0.8, 0.8, 0.8)
	ns.Send("msg", text)
end

----------------------------------------------------------------------
-- The game's own chat box
----------------------------------------------------------------------

local function gameEditBox()
	if ChatFrameUtil and ChatFrameUtil.ChooseBoxForSend then
		local ok, editBox = pcall(ChatFrameUtil.ChooseBoxForSend)
		if ok and editBox then
			return editBox
		end
	end
	return DEFAULT_CHAT_FRAME and DEFAULT_CHAT_FRAME.editBox or ChatFrame1EditBox
end

local function channelOf(editBox)
	if not (editBox and editBox.GetAttribute) then
		return {}
	end
	return {
		sticky = editBox:GetAttribute("stickyType"),
		type = editBox:GetAttribute("chatType"),
		tell = editBox:GetAttribute("tellTarget"),
		channel = editBox:GetAttribute("channelTarget"),
	}
end

-- True while the game's box still points at the channel it pointed at
-- when Claude mode began. Sending to another channel, or replying to a
-- whisper, changes it; that is the player's way out of Claude mode.
local function onBaseline(editBox)
	local now = channelOf(editBox)
	if now.sticky ~= baseline.sticky or now.tell ~= baseline.tell or now.channel ~= baseline.channel then
		return false
	end
	-- The game falls back to Say when the sticky channel is unavailable
	-- (party chat without a party, for instance).
	return now.type == now.sticky or now.type == "SAY"
end

----------------------------------------------------------------------
-- Claude's input line
----------------------------------------------------------------------

local function closeBox()
	if box and box:IsShown() then
		box:Hide()
	end
end

local function createBox()
	box = CreateFrame("EditBox", "ClaudeChatEditBox", UIParent)
	box:SetFrameStrata("DIALOG")
	box:SetAutoFocus(false)
	box:SetFontObject(ChatFontNormal)
	box:SetMaxLetters(2000)
	box:SetAltArrowKeyMode(false)
	box:Hide()

	local r, g, b = unpack(ns.RGB)
	local fill = box:CreateTexture(nil, "BACKGROUND")
	fill:SetPoint("TOPLEFT", 3, -5)
	fill:SetPoint("BOTTOMRIGHT", -3, 5)
	fill:SetColorTexture(0.05, 0.04, 0.04, 0.9)
	-- A one-unit outline around the fill: top, bottom, left, right.
	for _, edge in ipairs({
		{ "TOPLEFT", -1, 1, "TOPRIGHT", 1, 0 },
		{ "BOTTOMLEFT", -1, 0, "BOTTOMRIGHT", 1, -1 },
		{ "TOPLEFT", -1, 0, "BOTTOMLEFT", 0, 0 },
		{ "TOPRIGHT", 0, 0, "BOTTOMRIGHT", 1, 0 },
	}) do
		local line = box:CreateTexture(nil, "BORDER")
		line:SetColorTexture(r, g, b, 0.9)
		line:SetPoint("TOPLEFT", fill, edge[1], edge[2], edge[3])
		line:SetPoint("BOTTOMRIGHT", fill, edge[4], edge[5], edge[6])
	end

	local label = box:CreateFontString(nil, "ARTWORK", "ChatFontNormal")
	label:SetPoint("LEFT", 12, 0)
	label:SetText("Claude: ")
	label:SetTextColor(r, g, b)
	box.label = label
	box:SetTextColor(1, 0.86, 0.76)

	box:SetScript("OnShow", function(self)
		self:SetTextInsets(14 + (self.label:GetStringWidth() or 50), 12, 0, 0)
	end)
	box:SetScript("OnEnterPressed", function(self)
		local text = strtrim(self:GetText() or "")
		self:SetText("")
		closeBox()
		if text ~= "" then
			history[#history + 1] = text
			if #history > 30 then
				table.remove(history, 1)
			end
			say(text)
		end
	end)
	box:SetScript("OnEscapePressed", function(self)
		self:SetText("")
		closeBox()
	end)
	box:SetScript("OnEditFocusLost", closeBox)
	box:SetScript("OnHide", function(self)
		historyAt = 0
		self:ClearFocus()
	end)
	-- A slash command belongs to the game's box, which can run the
	-- protected ones (/cast, /target). Hand the line over as it is typed.
	box:SetScript("OnTextChanged", function(self, userInput)
		local text = self:GetText() or ""
		if userInput and text:sub(1, 1) == "/" and ChatFrameUtil and ChatFrameUtil.OpenChat then
			self:SetText("")
			closeBox()
			ChatFrameUtil.OpenChat(text)
		end
	end)
	box:SetScript("OnArrowPressed", function(self, key)
		if #history == 0 then
			return
		end
		if key == "UP" then
			historyAt = historyAt == 0 and #history or math.max(1, historyAt - 1)
		elseif key == "DOWN" and historyAt > 0 then
			historyAt = historyAt < #history and historyAt + 1 or 0
		else
			return
		end
		self:SetText(history[historyAt] or "")
		self:SetCursorPosition(#self:GetText())
	end)
	return box
end

local function openBox()
	if not box then
		createBox()
	end
	-- Under Claude's own chat window when it is on screen, otherwise where
	-- the game's chat line appears.
	local window = ns.Window()
	local anchor = (window and window:IsShown() and window.editBox) or gameEditBox()
	box:ClearAllPoints()
	if anchor then
		box:SetPoint("TOPLEFT", anchor, "TOPLEFT", 0, 0)
		box:SetPoint("BOTTOMRIGHT", anchor, "BOTTOMRIGHT", 0, 0)
	else
		box:SetPoint("BOTTOMLEFT", UIParent, "BOTTOMLEFT", 30, 60)
		box:SetSize(430, 32)
	end
	box:Show()
	box:SetFocus()
end

----------------------------------------------------------------------
-- Claude mode
----------------------------------------------------------------------

local function enterClaudeMode()
	local editBox = gameEditBox()
	baseline = channelOf(editBox)
	-- /claude is typed into the game's box, which returns to its sticky
	-- channel once the command has run.
	baseline.type = baseline.sticky
	sticky = true
end

local function leaveClaudeMode()
	sticky = false
	closeBox()
end

-- Runs after the game opens its chat box. A plain Enter (no text handed
-- in) becomes the Claude line instead while Claude's tab is selected, or
-- in Claude mode for as long as the channel is unchanged.
local function afterOpenChat(text)
	if type(text) == "string" and text ~= "" then
		return
	end
	local editBox = ChatFrameUtil.GetActiveWindow and ChatFrameUtil.GetActiveWindow()
	if not editBox then
		return
	end
	if ns.WindowIsCurrent() then
		-- Replying to a whisper opens the box already aimed at someone;
		-- leave that alone.
		local now = channelOf(editBox)
		if now.type == now.sticky or now.type == "SAY" then
			openBox()
		end
		return
	end
	if not sticky then
		return
	end
	if onBaseline(editBox) then
		openBox()
	else
		sticky = false
	end
end

if ChatFrameUtil and ChatFrameUtil.OpenChat then
	hooksecurefunc(ChatFrameUtil, "OpenChat", function(text)
		local ok, err = pcall(afterOpenChat, text)
		if not ok then
			sticky = false
			ns.Note("Claude mode turned off after an error: " .. ns.Plain(err))
		end
	end)
end

----------------------------------------------------------------------
-- Slash command
----------------------------------------------------------------------

local function status()
	local left, total = ns.SlotsLeft()
	local cfg = ns.Config()
	ns.Note(string.format(
		"Sending %s. Inbox slots left this session: %d of %d. Waiting for replies: %d. Bridge %s. (mode %s, cell %dpx%s)",
		ns.SendPath(), left, total, ns.PendingCount(), ns.bridge and "seen" or "not seen yet",
		cfg.mode, cfg.cell, cfg.lossless and ", lossless screenshots" or ""
	))
	ns.Note("Sharing game info with Claude apps on this computer: " .. ns.ShareStatus() .. ".")
end

-- Shows what Claude is being told about the game, section by section.
local function context()
	local sections, _, errors = ns.Snapshot()
	local sizes, total = {}, 0
	for _, name in ipairs(ns.SECTION_ORDER) do
		if sections[name] then
			sizes[#sizes + 1] = name .. " " .. #sections[name]
			total = total + #sections[name]
		end
	end
	ns.Note("Game info sent with each message (bytes): " .. table.concat(sizes, ", ") .. ". Total " .. total .. ".")
	for name, err in pairs(errors) do
		ns.Note("Could not read " .. name .. ": " .. ns.Plain(tostring(err)))
	end
end

----------------------------------------------------------------------
-- Talking, the chat window, and the [Claude] tag
----------------------------------------------------------------------

local function startTalking()
	local window = ns.Window()
	if window and window.isDocked then
		-- With a docked Claude tab, selecting the tab is the mode.
		ns.OpenWindow()
	else
		enterClaudeMode()
	end
	-- The game's box is still closing; open ours once it has.
	C_Timer.After(0, openBox)
end

local function moveToWindow()
	if ns.OpenWindow() then
		sticky = false
	end
end

-- Right-click on the [Claude] tag: the menu the game shows for its own
-- chat channels, with the same Move to New Window entry.
local function tagMenu(frame)
	if not (MenuUtil and MenuUtil.CreateContextMenu) then
		return
	end
	MenuUtil.CreateContextMenu(frame or UIParent, function(_, root)
		root:CreateTitle("Claude")
		if ns.Window() then
			root:CreateButton("Move Back to Main Chat", function()
				ns.CloseWindow()
			end)
		else
			local button = root:CreateButton(MOVE_TO_NEW_WINDOW or "Move to New Window", function()
				moveToWindow()
			end)
			if FCF_CanOpenNewWindow and not FCF_CanOpenNewWindow() then
				button:SetEnabled(false)
			end
		end
	end)
end

-- The game hands clicks on addon chat links to this event.
if EventRegistry and EventRegistry.RegisterCallback then
	EventRegistry:RegisterCallback("SetItemRef", function(_, link, _, button, frame)
		if link ~= ns.LINK then
			return
		end
		local ok, err = pcall(function()
			if button == "RightButton" then
				tagMenu(frame)
			else
				startTalking()
			end
		end)
		if not ok then
			ns.Note("Could not open that: " .. ns.Plain(tostring(err)))
		end
	end, ns)
end

local function help()
	ns.Note("/claude  -  talk to Claude; Enter keeps opening the Claude line until you use another channel")
	ns.Note("/claude <message>  -  send one message")
	ns.Note("/claude window  -  give Claude its own chat window (tab); /claude window off closes it. Right-clicking a [Claude] tag offers the same.")
	ns.Note("/claude run  -  review the last script Claude sent, with a button to run it")
	ns.Note("/claude off | reset | check | status | context")
	ns.Note("/claude share on|off|<seconds>  -  let Claude apps on this computer read your game info (through the ClaudeChat MCP server), and how often it is refreshed")
	ns.Note("/claude mode instant|reload  -  reload sends by reloading the UI (slower, always works)")
	ns.Note("/claude cell <2|4|6|8>, /claude lossless on|off  -  for games that send by screenshot: grid size, uncompressed files")
end

local function command(msg)
	msg = strtrim(msg or "")
	local lower = msg:lower()
	local cfg = ns.Config()

	if msg == "" then
		startTalking()
	elseif lower == "window" then
		moveToWindow()
	elseif lower == "window off" or lower == "window close" then
		ns.CloseWindow()
	elseif lower == "off" or lower == "exit" then
		leaveClaudeMode()
		if ns.WindowIsCurrent() then
			ns.Note("Select another chat tab to talk elsewhere; Enter talks to Claude while this tab is in front.")
		else
			ns.Note("Claude mode off.")
		end
	elseif lower == "help" or lower == "?" then
		help()
	elseif lower == "run" then
		ns.ReviewScript()
	elseif lower == "status" then
		status()
	elseif lower == "context" then
		context()
	elseif lower == "check" then
		ns.CheckNow()
	elseif lower == "reset" or lower == "clear" then
		restoreKept()
		release(true) -- or they would turn up in the new conversation
		ns.ForgetLog()
		ns.Send("reset")
	elseif lower == "share" then
		ns.Note("Sharing game info with Claude apps on this computer: " .. ns.ShareStatus() .. ".")
	elseif lower:match("^share%s+%w+$") then
		if ns.SetShare(lower:match("^share%s+(%w+)$")) then
			ns.Note("Sharing game info with Claude apps on this computer: " .. ns.ShareStatus() .. ".")
		else
			ns.Note("Use /claude share on, /claude share off, or /claude share <seconds between updates>.")
		end
	elseif lower:match("^mode%s+%a+$") then
		local mode = lower:match("^mode%s+(%a+)$")
		if mode == "instant" or mode == "reload" then
			cfg.mode = mode
			ns.Note("Send mode: " .. mode .. ".")
		else
			ns.Note("Modes: instant, reload.")
		end
	elseif lower:match("^cell%s+%d+$") then
		local size = math.max(2, math.min(12, tonumber(lower:match("%d+"))))
		cfg.cell = size - size % 2
		ns.Note("Cell size: " .. cfg.cell .. "px.")
	elseif lower:match("^lossless%s+%a+$") then
		cfg.lossless = lower:match("^lossless%s+(%a+)$") == "on"
		ns.Note("Lossless screenshots: " .. (cfg.lossless and "on" or "off") .. ".")
	else
		say(msg)
	end
end

SLASH_CLAUDECHAT1 = "/claude"
SLASH_CLAUDECHAT2 = "/cl"
SlashCmdList["CLAUDECHAT"] = command
