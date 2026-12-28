local _, ns = ...

-- Addons have no network or file access, so messages travel through side
-- channels to a bridge program running on the same computer:
--
--   out  The game's log: C_Log.LogMessage appends a line to
--        Logs/General.log, which the bridge follows. A request goes out
--        as numbered lines of base64.
--        Second choice, a "beacon": the request is drawn as a grid of
--        grey cells in the top-left corner for a few frames while the
--        game takes a screenshot, which the bridge decodes and deletes.
--        Used only until the bridge confirms the log reaches it, and
--        never where screenshots leave out the interface.
--        Last resort: every unanswered request is also kept in the saved
--        variables, which the game writes to disk on /reload and logout.
--
--   in   The bridge writes its state into the Lua file of many tiny
--        load-on-demand addons ("slots"). The game reads such a file
--        from disk at the moment the addon is loaded, so loading the
--        next unused slot is a poll. Each slot works once per UI load;
--        /reload makes them all usable again.

local DB

local DEFAULTS = { cell = 4, mode = "instant", lossless = false, share = true, shareEvery = 10 }
local PENDING_MAX_AGE = 900 -- seconds before an unanswered request is dropped
local ACK_TIMEOUT = 6 -- seconds to wait for the bridge to confirm receipt
local REPLY_TIMEOUT = 180 -- seconds of polling before giving up on a reply

ns.bridgeHashes = {}

-- Set when a request written to the game's log drew no answer; cleared when
-- one does. While set, the log is not relied on alone.
local logSuspect = false

-- What the bridge has received so far, by channel: log and instant count
-- requests, shotFail counts screenshots that came out without the beacon.
local function bridgeChannels()
	local chan = type(ns.bridge) == "table" and ns.bridge.chan
	return type(chan) == "table" and chan or {}
end

function ns.Char()
	if not ns.char then
		local name = UnitName("player")
		local realm = (GetNormalizedRealmName and GetNormalizedRealmName()) or GetRealmName()
		if not name or not realm then
			return name or "Unknown"
		end
		ns.char = name .. "-" .. realm
	end
	return ns.char
end

function ns.Config()
	return DB.config
end

----------------------------------------------------------------------
-- Pending requests
----------------------------------------------------------------------

local function saveOutbox()
	local parts = {}
	for _, p in ipairs(DB.pending) do
		parts[#parts + 1] = p.full
	end
	-- Hex keeps the saved-variables entry to one plain token that the
	-- bridge can pick out without parsing Lua.
	DB.outbox = ns.Hex("[" .. table.concat(parts, ",") .. "]")
end

local function expirePending()
	local now = ns.Now()
	for i = #DB.pending, 1, -1 do
		if now - (DB.pending[i].t or 0) > PENDING_MAX_AGE then
			table.remove(DB.pending, i)
		end
	end
	saveOutbox()
end

local function myPending()
	local me, list = ns.Char(), {}
	for _, p in ipairs(DB.pending) do
		if p.char == me then
			list[#list + 1] = p
		end
	end
	return list
end

function ns.PendingCount()
	return #myPending()
end

----------------------------------------------------------------------
-- Inbound: slot addons
----------------------------------------------------------------------

local slots, slotIndex = nil, 0
local warnedNoSlots = false

local function findSlots()
	slots = {}
	for i = 1, C_AddOns.GetNumAddOns() do
		local name = C_AddOns.GetAddOnInfo(i)
		if name and name:match("^ClaudeChat_Slot%d+$") and not C_AddOns.IsAddOnLoaded(i) then
			slots[#slots + 1] = name
		end
	end
	table.sort(slots)
end

function ns.SlotsLeft()
	if not slots then
		findSlots()
	end
	return math.max(0, #slots - slotIndex), #slots
end

local function processInbox(inbox)
	if type(inbox) ~= "table" then
		return
	end
	ns.bridge = inbox
	local me = ns.Char()
	ns.bridgeHashes = (type(inbox.ctx) == "table" and inbox.ctx[me]) or {}

	local replies = {}
	for _, r in ipairs(inbox.replies or {}) do
		replies[r.id] = r
	end
	local acks = inbox.acks or {}
	local unacked = false
	for i = #DB.pending, 1, -1 do
		local p = DB.pending[i]
		if p.char == me then
			local reply = replies[p.id]
			if (reply or acks[p.id]) and p.logged and not p.drawn then
				logSuspect = false -- it can only have arrived through the log
			end
			if reply then
				table.remove(DB.pending, i)
				ns.ShowReply(reply)
			elseif acks[p.id] then
				p.acked = true
			else
				unacked = true
			end
		end
	end
	saveOutbox()

	-- The bridge reports a screenshot it recognised but could not decode.
	if inbox.errAt and inbox.errAt ~= ns.lastErrAt then
		local first = ns.lastErrAt == nil
		ns.lastErrAt = inbox.errAt
		if not first and unacked then
			ns.Note("The bridge could not read that message (" .. ns.Plain(inbox.err or "unknown error") .. "). /reload will deliver it.")
		end
	elseif ns.lastErrAt == nil then
		ns.lastErrAt = 0
	end
end

-- Loads the next unused slot and applies whatever the bridge wrote there.
function ns.PollInbox()
	if not slots then
		findSlots()
	end
	for _ = 1, 3 do
		slotIndex = slotIndex + 1
		local name = slots[slotIndex]
		if not name then
			slotIndex = #slots
			if not warnedNoSlots then
				warnedNoSlots = true
				if #slots == 0 then
					ns.Note("No inbox slots found. Run the ClaudeChat installer, then restart the game.")
				else
					ns.Note("Out of inbox slots for this session. Type /reload to refill them; waiting replies arrive after it.")
				end
			end
			return false
		end
		ClaudeChat_Inbox = nil
		local ok, loaded, reason = pcall(C_AddOns.LoadAddOn, name)
		if ok and not loaded and reason == "DISABLED" and C_AddOns.EnableAddOn then
			pcall(C_AddOns.EnableAddOn, name)
			ok, loaded = pcall(C_AddOns.LoadAddOn, name)
		end
		if ok and loaded then
			local inbox = ClaudeChat_Inbox
			ClaudeChat_Inbox = nil
			local okProcess, err = pcall(processInbox, inbox)
			if not okProcess then
				ns.Note("Could not read the bridge's reply: " .. ns.Plain(err))
			end
			return true
		end
	end
	return false
end

----------------------------------------------------------------------
-- Poll schedule
----------------------------------------------------------------------

local nextPollAt

local function schedulePoll(delay)
	local at = GetTime() + delay
	if not nextPollAt or at < nextPollAt then
		nextPollAt = at
	end
end
ns.SchedulePoll = schedulePoll

-- The first look for a reply waits about as long as the bridge's recent
-- replies took, so that it usually finds one and costs a single slot.
local function firstPollDelay()
	local eta = type(ns.bridge) == "table" and tonumber(ns.bridge.eta)
	if not eta then
		return 2.5
	end
	return math.max(2, math.min(eta + 0.5, 10))
end

-- Polls are spent only while something is waiting, and thin out the
-- longer the wait, since every poll uses up a slot.
local function afterPoll()
	local waiting = myPending()
	if #waiting == 0 then
		return
	end
	local now = GetTime()
	local newest, anyAcked = nil, false
	for _, p in ipairs(waiting) do
		p.tryAt = p.tryAt or now
		if not newest or p.tryAt > newest.tryAt then
			newest = p
		end
		anyAcked = anyAcked or p.acked
	end
	local age = now - newest.tryAt

	-- A log already under suspicion gets one look, not a string of them.
	local patience = (logSuspect and not newest.drawn) and 0 or ACK_TIMEOUT
	if not anyAcked and age > patience then
		if not newest.warned then
			newest.warned = true
			if newest.logged then
				logSuspect = true
				ns.Note("No answer from the bridge. Is it running? Start it, then type /claude check (or /reload).")
			else
				ns.Note("No answer from the bridge. Is it running? Once it is, /reload delivers your message.")
			end
		end
		return
	end
	if age > REPLY_TIMEOUT then
		if not newest.warned then
			newest.warned = true
			ns.Note("Still no reply. Type /claude check to look again.")
		end
		return
	end
	schedulePoll(age < 12 and 2 or age < 30 and 3.5 or age < 60 and 6 or 12)
end

local function onTick()
	if nextPollAt and GetTime() >= nextPollAt then
		nextPollAt = nil
		if ns.PollInbox() then
			afterPoll()
		end
	end
end

function ns.CheckNow()
	for _, p in ipairs(myPending()) do
		p.tryAt, p.warned = GetTime(), nil
	end
	schedulePoll(0)
end

----------------------------------------------------------------------
-- Outbound: the game's log
----------------------------------------------------------------------

-- Each line: ClaudeChat1 part <id> <n> <of> <adler32 of payload> <base64>
local LOG_TAG = "ClaudeChat1"
local LOG_CHUNK = 120 -- base64 characters per line; log lines stay short

local function canLog()
	return type(C_Log) == "table" and type(C_Log.LogMessage) == "function"
end

-- The game does not write a log line to the file when it is logged. It
-- keeps lines in memory and writes them out once 48 KB have gathered
-- (seen on WoW Forever 1.60.1: a log that stayed empty for minutes, then
-- appeared at 49,180 bytes). Whatever must reach the file now is therefore
-- followed by enough filler lines to push it out.
local LOG_BUFFER = 49152
local PAD_LINE = LOG_TAG .. " pad " .. string.rep("=", 480)
local PAD_LINES = math.ceil((LOG_BUFFER + 4096) / #PAD_LINE)

local function flushLog()
	if not canLog() then
		return false
	end
	for _ = 1, PAD_LINES do
		if not pcall(C_Log.LogMessage, PAD_LINE) then
			return false
		end
	end
	return true
end

local function logRequest(id, payload)
	if not canLog() then
		return false
	end
	local data = ns.Base64(payload)
	local total = math.ceil(#data / LOG_CHUNK)
	local head = string.format("%s part %s %%d %d %.0f ", LOG_TAG, id, total, ns.Adler32(payload))
	for i = 1, total do
		local line = string.format(head, i) .. data:sub((i - 1) * LOG_CHUNK + 1, i * LOG_CHUNK)
		if not pcall(C_Log.LogMessage, line) then
			return false
		end
	end
	return flushLog()
end

-- Written once per UI load. If it reaches the bridge straight away, the
-- bridge says so in the inbox and no screenshot is ever needed.
local function logHello()
	if canLog() then
		pcall(C_Log.LogMessage, string.format("%s hello %d", LOG_TAG, ns.Now()))
		flushLog()
	end
end

-- How messages are leaving right now, for /claude status.
function ns.SendPath()
	local chan = bridgeChannels()
	local shots = not ((chan.shotFail or 0) > 0 and (chan.instant or 0) == 0)
	if DB.config.mode == "reload" then
		return "by reloading the UI"
	elseif canLog() and (chan.log or 0) > 0 and not logSuspect then
		return "instantly, through the game log"
	elseif canLog() then
		return shots and "by game log and screenshot (neither confirmed yet)" or "through the game log (not confirmed yet)"
	end
	return shots and "instantly, by screenshot" or "on /reload only (screenshots here leave out the interface)"
end

----------------------------------------------------------------------
-- Outbound: beacon
----------------------------------------------------------------------

-- Layout, in cells, row by row from the top-left corner. Each cell is one
-- of four grey levels (two bits).
--   1-8    finder      3 0 3 0 3 3 0 0
--   9-12   calibration 0 1 2 3
--   13-14  protocol version
--   15-20  grid width in cells
--   21-30  payload length in bytes
--   31-46  Adler-32 of the payload
--   47-48  unused
--   49-    payload, four cells per byte, high bits first
local HEADER = 48
local FINDER = { 3, 0, 3, 0, 3, 3, 0, 0 }

local beacon = { queue = {}, cells = {} }

local function digits(out, value, width)
	local start = #out
	for i = width, 1, -1 do
		out[start + i] = value % 4
		value = math.floor(value / 4)
	end
end

local function beaconGrid(payload)
	local n = #payload
	local total = HEADER + n * 4
	local cols = math.max(HEADER, math.ceil(math.sqrt(total)))
	local rows = math.ceil(total / cols)
	return cols, rows
end

local function beaconLevels(payload, cols, rows)
	local n = #payload
	local levels = {}
	for i = 1, 8 do
		levels[i] = FINDER[i]
	end
	for i = 0, 3 do
		levels[9 + i] = i
	end
	digits(levels, ns.PROTO, 2)
	digits(levels, cols, 6)
	digits(levels, n, 10)
	digits(levels, ns.Adler32(payload), 16)
	levels[47], levels[48] = 0, 0

	local byte, floor = string.byte, math.floor
	local k = HEADER
	for i = 1, n do
		local v = byte(payload, i)
		levels[k + 1] = floor(v / 64)
		levels[k + 2] = floor(v / 16) % 4
		levels[k + 3] = floor(v / 4) % 4
		levels[k + 4] = v % 4
		k = k + 4
	end
	for i = k + 1, cols * rows do
		levels[i] = 0
	end
	return levels
end

-- Largest cell size, in screen pixels, that fits the grid on screen. Even
-- sizes only: they line up with the 8-pixel blocks of JPEG screenshots and
-- survive compression far better than odd ones.
local function cellSize(cols, rows)
	local width, height = GetPhysicalScreenSize()
	local size = math.min(DB.config.cell, math.floor(width / cols), math.floor(height / rows))
	return size - size % 2
end

local function setCVar(name, value)
	pcall(C_CVar and C_CVar.SetCVar or SetCVar, name, value)
end

local function getCVar(name)
	local ok, value = pcall(C_CVar and C_CVar.GetCVar or GetCVar, name)
	return ok and value or nil
end

local startNext

local function finishBeacon()
	if not beacon.busy then
		return
	end
	beacon.busy = false
	beacon.frame:Hide()
	for name, value in pairs(beacon.restore or {}) do
		setCVar(name, value)
	end
	beacon.restore = nil
	-- The game announces every screenshot on screen; these are not ones
	-- the player took.
	C_Timer.After(0, function()
		if ActionStatus and ActionStatus.Hide then
			pcall(ActionStatus.Hide, ActionStatus)
		end
	end)
	startNext()
end

local function createBeaconFrame()
	local f = CreateFrame("Frame")
	f:SetFrameStrata("TOOLTIP")
	f:SetFrameLevel(9000)
	f:SetPoint("TOPLEFT", 0, 0)
	f:Hide()
	f.background = f:CreateTexture(nil, "BACKGROUND")
	f.background:SetAllPoints()
	f.background:SetColorTexture(0, 0, 0, 1)

	-- The screenshot is requested a few frames after the grid is shown, so
	-- that it has certainly been drawn.
	f:SetScript("OnUpdate", function()
		beacon.frames = beacon.frames + 1
		if beacon.frames >= 3 and not beacon.shot then
			beacon.shot = true
			Screenshot()
		end
	end)
	f:RegisterEvent("SCREENSHOT_SUCCEEDED")
	f:RegisterEvent("SCREENSHOT_FAILED")
	f:SetScript("OnEvent", function()
		if beacon.shot then
			finishBeacon()
		end
	end)
	beacon.frame = f
	return f
end

local function drawBeacon(payload)
	local cols, rows = beaconGrid(payload)
	local size = cellSize(cols, rows)
	local levels = beaconLevels(payload, cols, rows)
	local f = beacon.frame or createBeaconFrame()

	-- One unit of this frame is one screen pixel, whatever the UI scale.
	local _, screenHeight = GetPhysicalScreenSize()
	f:SetScale(768 / screenHeight)
	f:SetSize(cols * size, rows * size)

	local used = 0
	for row = 0, rows - 1 do
		local base = row * cols
		local col = 0
		while col < cols do
			local level = levels[base + col + 1]
			local run = 1
			while col + run < cols and levels[base + col + run + 1] == level do
				run = run + 1
			end
			-- Black cells are the background; neighbours of equal level
			-- share one texture.
			if level > 0 then
				used = used + 1
				local t = beacon.cells[used]
				if not t then
					t = f:CreateTexture(nil, "ARTWORK")
					beacon.cells[used] = t
				end
				local v = level / 3
				t:ClearAllPoints()
				t:SetPoint("TOPLEFT", f, "TOPLEFT", col * size, -row * size)
				t:SetSize(run * size, size)
				t:SetColorTexture(v, v, v, 1)
				t:Show()
			end
			col = col + run
		end
	end
	for i = used + 1, #beacon.cells do
		beacon.cells[i]:Hide()
	end

	beacon.busy, beacon.shot, beacon.frames = true, false, 0
	beacon.restore = { screenshotQuality = getCVar("screenshotQuality") }
	setCVar("screenshotQuality", "10")
	if DB.config.lossless then
		beacon.restore.screenshotFormat = getCVar("screenshotFormat")
		setCVar("screenshotFormat", "tga")
	end
	f:Show()

	-- If the screenshot never reports back, do not leave the grid up.
	local token = {}
	beacon.token = token
	C_Timer.After(3, function()
		if beacon.busy and beacon.token == token then
			finishBeacon()
		end
	end)
end

startNext = function()
	if beacon.busy then
		return
	end
	local payload = table.remove(beacon.queue, 1)
	if payload then
		drawBeacon(payload)
	end
end

local function beaconFits(payload)
	local cols, rows = beaconGrid(payload)
	return cellSize(cols, rows) >= 2
end

----------------------------------------------------------------------
-- Sending
----------------------------------------------------------------------

local counter = 0

-- `include` limits the context to the named sections; nil sends them all.
local function encodeRequest(req, sections, hashes, include)
	local parts = {}
	for _, name in ipairs(ns.SECTION_ORDER) do
		if sections[name] and (not include or include[name]) then
			parts[#parts + 1] = ns.JSON(name) .. ":" .. sections[name]
		end
	end
	local head = ns.JSON({
		v = ns.PROTO, id = req.id, t = req.t, char = req.char, kind = req.kind, text = req.text, hashes = hashes,
	})
	return head:sub(1, -2) .. ',"ctx":{' .. table.concat(parts, ",") .. "}}"
end

-- kind is "msg" (text for Claude) or "reset" (forget the conversation).
function ns.Send(kind, text)
	local sections, hashes = ns.Snapshot()
	counter = counter + 1
	local req = {
		id = string.format("%x-%04x-%d", ns.Now(), math.random(0, 0xffff), counter),
		t = ns.Now(),
		char = ns.Char(),
		kind = kind,
		text = text or "",
	}
	local entry = {
		id = req.id, t = req.t, char = req.char,
		full = encodeRequest(req, sections, hashes),
		tryAt = GetTime(),
	}
	DB.pending[#DB.pending + 1] = entry
	saveOutbox()

	if DB.config.mode == "reload" then
		ReloadUI()
		return
	end

	-- Sent now with only the sections the bridge does not have yet.
	local include = {}
	for name, hash in pairs(hashes) do
		if ns.bridgeHashes[name] ~= hash then
			include[name] = true
		end
	end
	local payload = encodeRequest(req, sections, hashes, include)
	entry.logged = logRequest(req.id, payload)

	-- A screenshot only while the log is unproven, and not where the game
	-- has already shown that its screenshots leave the interface out.
	local chan = bridgeChannels()
	local logProven = entry.logged and not logSuspect and (chan.log or 0) > 0
	local shotsWork = not ((chan.shotFail or 0) > 0 and (chan.instant or 0) == 0)
	if not logProven and shotsWork and beaconFits(payload) then
		entry.drawn = true
		beacon.queue[#beacon.queue + 1] = payload
		startNext()
	end

	if not entry.logged and not entry.drawn then
		ns.Note(shotsWork and "That message is too large to send instantly. Type /reload to deliver it."
			or "This game cannot send instantly. Type /reload to deliver your message.")
	elseif ns.SlotsLeft() == 0 then
		ns.Note("Out of inbox slots for this session. Type /reload to see the reply.")
	else
		schedulePoll(firstPollDelay())
	end
end

----------------------------------------------------------------------
-- Outbound: sharing the snapshot with programs on this computer
----------------------------------------------------------------------

-- Shares the game snapshot with programs on this computer by writing it to
-- the game's log, where the ClaudeChat MCP server reads it. That is how
-- Claude apps outside the game can see the character while the game runs.
-- Nothing here needs the bridge. It lives in this file, not one of its
-- own, because the game only notices new addon files when it starts.
--
-- Lines written, each starting with "ClaudeChat1":
--   snap <session> <time> <section> <n> <of> <adler32 of the text> <base64>
--        one section's JSON text, split over lines
--   gone <session> <time> <section>    a section that no longer applies
--   beat <session> <time> <seconds> <quiet>
--                                      every section is current as of now;
--                                      passes come every <seconds>, and at
--                                      most <quiet> seconds go by without
--                                      a line when nothing changes
--   bye  <session> <time> <reason>     logout (or /reload), or off
--   pad  ...                           filler, see flushLog
-- A session is one UI load. A section is written again only when it changes.
-- Getting lines into the file costs about 50 KB of filler each time, so a
-- pass that finds nothing changed writes nothing, up to QUIET seconds.

local FULL_EVERY = 30 -- seconds between looks at the slower sections
local QUIET = 60 -- longest silence while nothing changes
local DEFAULT_EVERY, MIN_EVERY, MAX_EVERY = 10, 2, 300

-- Sections that change from moment to moment are read on every pass. The
-- others are read when the game reports a change, and every FULL_EVERY
-- seconds in any case.
local VOLATILE = { "location", "status", "group", "target" }

local CHANGES = {
	"BAG_UPDATE_DELAYED", "PLAYER_EQUIPMENT_CHANGED", "UPDATE_INVENTORY_DURABILITY", "QUEST_LOG_UPDATE",
	"PLAYER_LEVEL_UP", "PLAYER_MONEY", "SKILL_LINES_CHANGED", "SPELLS_CHANGED", "UPDATE_FACTION",
	"CHARACTER_POINTS_CHANGED", "PLAYER_REGEN_ENABLED", "ZONE_CHANGED_NEW_AREA",
}

local session -- one per UI load
local written = {} -- section -> checksum of the text last written
local changed = true -- something outside the volatile sections may have changed
local lastFull
local lastBeat -- GetTime() of the last beat written
local sharing = false -- whether the last pass reached the log

local function shareEvery()
	local seconds = tonumber(DB.config.shareEvery) or DEFAULT_EVERY
	return math.max(MIN_EVERY, math.min(MAX_EVERY, seconds))
end

local function shareLine(kind, rest)
	return canLog() and pcall(C_Log.LogMessage, string.format("%s %s %s %d %s", LOG_TAG, kind, session, ns.Now(), rest)) or false
end

local function writeSection(name, text, hash)
	local data = ns.Base64(text)
	local total = math.ceil(#data / LOG_CHUNK)
	for i = 1, total do
		local chunk = data:sub((i - 1) * LOG_CHUNK + 1, i * LOG_CHUNK)
		if not shareLine("snap", string.format("%s %d %d %s %s", name, i, total, hash, chunk)) then
			return false
		end
	end
	return true
end

local function sharePass()
	if not session or DB.config.share == false or not canLog() then
		return
	end
	-- The game hides many values in combat. The slower sections wait until
	-- it is over instead of being written with holes in them.
	local inCombat = ns.Clean(UnitAffectingCombat("player")) and true or false
	local now = GetTime()
	local full = not inCombat and (changed or not lastFull or now - lastFull >= FULL_EVERY)
	local names = full and ns.SECTION_ORDER or VOLATILE
	if full then
		changed, lastFull = false, now
	end

	local text, hashes, errors = ns.Snapshot(names)
	local wrote = false
	for _, name in ipairs(names) do
		local hash = hashes[name]
		if hash ~= written[name] and not errors[name] then
			local ok
			if hash then
				ok = writeSection(name, text[name], hash)
			else
				ok = shareLine("gone", name)
			end
			if not ok then
				sharing = false
				return
			end
			written[name] = hash
			wrote = true
		end
	end
	local every = shareEvery()
	if wrote or not lastBeat or now - lastBeat >= math.max(QUIET, every) - 0.5 then
		lastBeat = now
		sharing = shareLine("beat", string.format("%d %d", every, math.max(QUIET, every))) and flushLog()
	end
end

local function shareTick()
	C_Timer.After(shareEvery(), shareTick)
	pcall(sharePass)
end

-- For /claude share: "on", "off", or the number of seconds between passes.
function ns.SetShare(arg)
	local cfg = DB.config
	local seconds = tonumber(arg)
	if arg == "off" then
		if cfg.share ~= false and session then
			shareLine("bye", "off")
			flushLog()
		end
		cfg.share = false
		sharing = false
	elseif arg == "on" or seconds then
		if seconds then
			cfg.shareEvery = math.max(MIN_EVERY, math.min(MAX_EVERY, math.floor(seconds)))
		end
		if cfg.share == false then
			written, changed = {}, true -- start again from a full snapshot
		end
		lastBeat = nil
		cfg.share = true
		pcall(sharePass)
	else
		return false
	end
	return true
end

-- For /claude status.
function ns.ShareStatus()
	if not canLog() then
		return "not possible here (this game has no log for addons to write to)"
	elseif DB.config.share == false then
		return "off (/claude share on starts it)"
	elseif sharing then
		return "on, refreshed every " .. shareEvery() .. "s (/claude share off stops it)"
	end
	return "on, nothing written yet"
end

local sharer = CreateFrame("Frame")
sharer:RegisterEvent("PLAYER_ENTERING_WORLD")
sharer:RegisterEvent("PLAYER_LOGOUT")
for _, event in ipairs(CHANGES) do
	pcall(sharer.RegisterEvent, sharer, event) -- an event this client lacks is an error
end
sharer:SetScript("OnEvent", function(_, event)
	if event == "PLAYER_LOGOUT" then
		if session and DB and DB.config.share ~= false then
			shareLine("bye", "logout")
			flushLog()
		end
		return
	end
	changed = true
	if event == "PLAYER_ENTERING_WORLD" and not session then
		session = string.format("%x%04x", ns.Now(), math.random(0, 0xffff))
		-- A few seconds in, once the game has filled in bags and quests.
		C_Timer.After(3, shareTick)
	end
end)

----------------------------------------------------------------------
-- Startup
----------------------------------------------------------------------

-- The inbox addons sit in their own category of the game's addon list (the
-- installer writes the same name into their TOC files). Fold that category
-- once so the list stays short; after that the choice is the player's.
local INBOX_CATEGORY = "ClaudeChat inboxes"

local function foldInboxCategory()
	if not DB or DB.folded or type(g_addonCategoriesCollapsed) ~= "table" then
		return
	end
	g_addonCategoriesCollapsed[INBOX_CATEGORY] = true
	DB.folded = true
end

local driver = CreateFrame("Frame")
driver:RegisterEvent("ADDON_LOADED")
driver:RegisterEvent("PLAYER_ENTERING_WORLD")
driver:SetScript("OnEvent", function(_, event, arg1)
	if event == "ADDON_LOADED" then
		if arg1 == "Blizzard_AddOnList" then
			foldInboxCategory() -- its saved fold states have just been read
		end
		if arg1 ~= ns.ADDON then
			return
		end
		ClaudeChatDB = type(ClaudeChatDB) == "table" and ClaudeChatDB or {}
		DB = ClaudeChatDB
		DB.pending = type(DB.pending) == "table" and DB.pending or {}
		DB.config = type(DB.config) == "table" and DB.config or {}
		for key, value in pairs(DEFAULTS) do
			if DB.config[key] == nil then
				DB.config[key] = value
			end
		end
		for _, p in ipairs(DB.pending) do
			p.tryAt, p.warned, p.acked, p.logged, p.drawn = nil, nil, nil, nil, nil
		end
	elseif event == "PLAYER_ENTERING_WORLD" and not ns.started then
		ns.started = true
		logHello()
		foldInboxCategory()
		expirePending()
		C_Timer.NewTicker(0.25, onTick)
		-- One poll after every UI load: it collects replies to requests
		-- delivered by the reload, and tells us what the bridge knows.
		schedulePoll(ns.PendingCount() > 0 and 2 or 4)
	end
end)
