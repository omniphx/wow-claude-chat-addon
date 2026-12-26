local _, ns = ...

-- Claude's own chat window: an ordinary game chat window named "Claude",
-- so it docks as a tab, undocks, moves and resizes like any other, and the
-- game remembers its place. /claude window creates it.
--
-- The game does not keep chat text across a UI load, so the last lines of
-- the conversation are kept in the saved variables and written back into
-- the window after a /reload.

local NAME = "Claude"
local LOG_MAX = 80

local function store()
	local db = ClaudeChatDB
	if type(db) ~= "table" then
		return nil
	end
	db.windows = db.windows or {}
	db.log = db.log or {}
	return db
end

-- The Claude chat window, or nil when there is none. The window is
-- remembered by its number; the name check guards against the player
-- having closed it and the game reusing that number for another window.
function ns.Window()
	local db = store()
	local id = db and db.windows[ns.Char()]
	if not id or not FCF_IsChatWindowIndexActive then
		return nil
	end
	local ok, active = pcall(FCF_IsChatWindowIndexActive, id)
	if not ok or not active or FCF_GetChatWindowInfo(id) ~= NAME then
		return nil
	end
	return _G["ChatFrame" .. id]
end

-- True when Enter should talk to Claude because Claude's tab is the one
-- selected in the main chat dock. An undocked window does not claim the
-- Enter key; /claude does that, as it does without a window.
function ns.WindowIsCurrent()
	local frame = ns.Window()
	return frame ~= nil and frame.isDocked and frame:IsShown()
end

----------------------------------------------------------------------
-- Conversation log
----------------------------------------------------------------------

function ns.Remember(text, r, g, b)
	local db = store()
	if not db then
		return
	end
	local log = db.log[ns.Char()] or {}
	db.log[ns.Char()] = log
	log[#log + 1] = { text, r, g, b }
	while #log > LOG_MAX do
		table.remove(log, 1)
	end
end

function ns.ForgetLog()
	local db = store()
	if db then
		db.log[ns.Char()] = nil
	end
end

local function replay(frame)
	local db = store()
	for _, line in ipairs(db and db.log[ns.Char()] or {}) do
		frame:AddMessage(line[1], line[2], line[3], line[4])
	end
end

----------------------------------------------------------------------
-- Opening and closing
----------------------------------------------------------------------

-- Creates the window if needed and brings its tab to the front.
function ns.OpenWindow()
	local frame = ns.Window()
	if frame then
		if frame.isDocked and FCF_SelectDockFrame then
			FCF_SelectDockFrame(frame)
		end
		return frame
	end
	local db = store()
	if not (db and FCF_OpenNewWindow) then
		ns.Note("This game client has no chat windows to open.")
		return nil
	end
	-- true: start with no chat channels, so only Claude appears in it.
	local id
	frame, id = FCF_OpenNewWindow(NAME, true)
	if not frame then
		ns.Note("All chat windows are in use. Close one and try again.")
		return nil
	end
	db.windows[ns.Char()] = id or frame:GetID()
	replay(frame)
	ns.Note("Claude has its own chat window. While its tab is selected, Enter talks to Claude. Drag the tab to undock it; /claude window off closes it.")
	return frame
end

function ns.CloseWindow()
	local frame = ns.Window()
	if not frame then
		ns.Note("Claude has no chat window of its own.")
		return
	end
	store().windows[ns.Char()] = nil
	FCF_Close(frame)
	ns.Note("Claude is back in the main chat window.")
end

-- Flashes the tab when a reply lands while another tab is in front, the
-- way whisper tabs do. The game stops the flash when the tab is opened.
function ns.AlertWindow()
	local frame = ns.Window()
	if frame and not frame:IsShown() and FCF_StartAlertFlash then
		pcall(FCF_StartAlertFlash, frame)
	end
end

local loader = CreateFrame("Frame")
loader:RegisterEvent("PLAYER_ENTERING_WORLD")
loader:SetScript("OnEvent", function(self)
	self:UnregisterEvent("PLAYER_ENTERING_WORLD")
	-- A moment after the UI load, once the game has restored its chat windows.
	C_Timer.After(1, function()
		local frame = ns.Window()
		if frame then
			replay(frame)
		end
	end)
end)
