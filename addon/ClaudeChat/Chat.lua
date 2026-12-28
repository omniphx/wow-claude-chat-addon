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

local function printLines(prefix, text, r, g, b)
	local first = true
	for line in (ns.Plain(text) .. "\n"):gmatch("(.-)\r?\n") do
		if line:find("%S") then
			ns.Print((first and prefix or "   ") .. line, r, g, b, true)
			first = false
		end
	end
end

function ns.ShowReply(reply)
	if reply.err then
		ns.Note(ns.Plain(reply.text or "Something went wrong."))
	else
		printLines(ns.Tag() .. " ", reply.text or "", 1, 0.86, 0.76)
		-- A problem with a script must not cost the player other replies.
		local ok, err = pcall(ns.OfferScripts, reply.text or "")
		if not ok then
			ns.Note("Could not offer that script: " .. ns.Plain(tostring(err)))
		end
	end
	ns.AlertWindow()
end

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
