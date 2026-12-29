-- A small stand-in for the game client, enough to run the addon in plain
-- Lua 5.1. Widgets accept any method call; the ones the tests care about
-- record what they were told. Time is virtual and advanced by the test.

STUB = { now = 1000, frames = {}, timers = {}, events = {}, chat = {}, screenshots = 0, loaded = {}, reloads = 0 }

-- Stands in for a secret value: like the real thing, arithmetic,
-- ordering and concatenation on it raise an error.
SECRET = setmetatable({}, { __tostring = function() error("tostring on secret") end })
function issecretvalue(v) return v == SECRET end

----------------------------------------------------------------------
-- Widgets
----------------------------------------------------------------------

local Methods = {}

local function fire(w, script, ...)
	local fn = w.scripts[script]
	if fn then fn(w, ...) end
end

local function widget(kind, name, parent)
	local w = { kind = kind, name = name, parent = parent, scripts = {}, shown = true, points = {}, attrs = {}, regions = {}, text = "" }
	return setmetatable(w, { __index = function(_, key)
		return Methods[key] or function() end
	end })
end

function Methods:SetScript(script, fn) self.scripts[script] = fn end
function Methods:GetScript(script) return self.scripts[script] end
function Methods:Show() if not self.shown then self.shown = true; fire(self, "OnShow") end end
function Methods:Hide() if self.shown then self.shown = false; fire(self, "OnHide") end end
function Methods:IsShown() return self.shown end
function Methods:SetPoint(...) self.points[#self.points + 1] = { ... } end
function Methods:ClearAllPoints() self.points = {} end
function Methods:SetSize(w, h) self.width, self.height = w, h end
function Methods:SetScale(s) self.scale = s end
function Methods:SetColorTexture(r, g, b, a) self.color = { r, g, b, a } end
function Methods:SetText(t) self.text = t or ""; fire(self, "OnTextChanged", false) end
function Methods:GetText() return self.text end
function Methods:GetStringWidth() return 48 end
function Methods:GetStringHeight() return self.text == "" and 0 or 14 end
function Methods:SetShown(on) if on then self:Show() else self:Hide() end end
function Methods:SetEnabled(on) self.disabled = not on end
function Methods:SetAttribute(k, v) self.attrs[k] = v end
function Methods:GetAttribute(k) return self.attrs[k] end
function Methods:RegisterEvent(event)
	STUB.events[event] = STUB.events[event] or {}
	table.insert(STUB.events[event], self)
end
function Methods:AddMessage(text, r, g, b)
	STUB.chat[#STUB.chat + 1] = text
	local messages = rawget(self, "messages") or {}
	rawset(self, "messages", messages)
	messages[#messages + 1] = text
end
function Methods:GetID() return self.id end
function Methods:UnregisterEvent(event)
	for i, frame in ipairs(STUB.events[event] or {}) do
		if frame == self then table.remove(STUB.events[event], i) break end
	end
end
function Methods:CreateTexture(_, layer)
	local t = widget("Texture", nil, self)
	t.layer = layer
	self.regions[#self.regions + 1] = t
	return t
end
function Methods:CreateFontString()
	local t = widget("FontString", nil, self)
	self.regions[#self.regions + 1] = t
	return t
end
function Methods:SetFocus()
	local old = STUB.focus
	if old == self then return end
	STUB.focus = self
	if old then fire(old, "OnEditFocusLost") end
	fire(self, "OnEditFocusGained")
end
function Methods:ClearFocus()
	if STUB.focus == self then
		STUB.focus = nil
		fire(self, "OnEditFocusLost")
	end
end
function Methods:HasFocus() return STUB.focus == self end

function CreateFrame(kind, name, parent)
	local f = widget(kind, name, parent)
	if kind == "EditBox" then f.shown = true end
	STUB.frames[#STUB.frames + 1] = f
	if name then _G[name] = f end
	return f
end

function STUB.Fire(event, ...)
	-- A copy, since a frame may stop listening while it handles the event.
	for _, frame in ipairs({ unpack(STUB.events[event] or {}) }) do
		fire(frame, "OnEvent", event, ...)
	end
end

-- Test helpers for typing into an edit box.
function STUB.Type(box, text)
	box.text = text
	fire(box, "OnTextChanged", true)
end
function STUB.Click(button) if not button.disabled then fire(button, "OnClick", "LeftButton") end end
function STUB.Enter(box) fire(box, "OnEnterPressed") end

----------------------------------------------------------------------
-- Time
----------------------------------------------------------------------

function GetTime() return STUB.now end
function time() return math.floor((STUB.epoch or 1798000000) + STUB.now) end
function date() return "2026-12-24 12:30" end

C_Timer = {}
function C_Timer.After(delay, fn) STUB.timers[#STUB.timers + 1] = { at = STUB.now + delay, fn = fn } end
function C_Timer.NewTicker(period, fn) STUB.timers[#STUB.timers + 1] = { at = STUB.now + period, fn = fn, period = period } end

-- Advances virtual time one rendered frame at a time.
function STUB.Advance(seconds)
	local frames = math.floor(seconds * 60 + 0.5)
	for _ = 1, frames do
		STUB.now = STUB.now + 1 / 60
		local due = {}
		for i = #STUB.timers, 1, -1 do
			local t = STUB.timers[i]
			if t.at <= STUB.now then
				due[#due + 1] = t
				if t.period then t.at = t.at + t.period else table.remove(STUB.timers, i) end
			end
		end
		for _, t in ipairs(due) do t.fn() end
		for _, f in ipairs(STUB.frames) do
			if f.shown and f.scripts.OnUpdate then f.scripts.OnUpdate(f, 1 / 60) end
		end
	end
end

----------------------------------------------------------------------
-- Client functions
----------------------------------------------------------------------

UIParent = CreateFrame("Frame", "UIParent")
DEFAULT_CHAT_FRAME = CreateFrame("ScrollingMessageFrame", "ChatFrame1")
ChatFontNormal = {}
SlashCmdList = {}
NUM_BAG_SLOTS = 4
FACTION_STANDING_LABEL5, FACTION_STANDING_LABEL6 = "Friendly", "Honored"
Enum = { SpellBookSpellBank = { Player = 0, Pet = 1 }, SpellBookItemType = { None = 0, Spell = 1 } }

function tostringall(...)
	local out = { ... }
	for i = 1, select("#", ...) do out[i] = tostring(out[i]) end
	return unpack(out, 1, select("#", ...))
end
function strjoin(sep, ...) return table.concat({ ... }, sep) end
function strtrim(s) return (s:gsub("^%s+", ""):gsub("%s+$", "")) end
function hooksecurefunc(tbl, name, hook)
	local original = tbl[name]
	tbl[name] = function(...)
		local results = { original(...) }
		hook(...)
		return unpack(results)
	end
end

function GetPhysicalScreenSize() return STUB.screenW or 1920, STUB.screenH or 1080 end
function Screenshot() STUB.screenshots = STUB.screenshots + 1 end
function ReloadUI() STUB.reloads = STUB.reloads + 1 end
STUB.cvars = { screenshotQuality = "3", screenshotFormat = "jpeg" }
C_CVar = {
	GetCVar = function(name) return STUB.cvars[name] end,
	SetCVar = function(name, value) STUB.cvars[name] = tostring(value) end,
}

-- Addon list: the main addon plus its slots. LoadAddOn is supplied by the
-- test, which reads the slot's file from disk the way the game does.
STUB.addons = { "ClaudeChat", "Questie" }
C_AddOns = {
	GetNumAddOns = function() return #STUB.addons end,
	GetAddOnInfo = function(i) return STUB.addons[i] end,
	IsAddOnLoaded = function(i)
		local name = type(i) == "number" and STUB.addons[i] or i
		return name == "ClaudeChat" or name == "Questie" or STUB.loaded[name] == true
	end,
	LoadAddOn = function(name) return STUB.LoadSlot(name) end,
}

-- The player: a level 23 dwarf hunter out questing.
function UnitName(unit)
	if unit == "player" then return "Thorgrim", nil end
	if unit == "pet" then return "Fang" end
	if unit == "target" then return STUB.inCombat and SECRET or "Mottled Boar" end
	if unit == "party1" then return "Elra" end
end
function GetRealmName() return "Dreamscythe" end
function GetNormalizedRealmName() return "Dreamscythe" end
function UnitClass(unit) return unit == "party1" and "Priest" or "Hunter", "HUNTER", 3 end
function UnitRace() return "Dwarf", "Dwarf", 3 end
function UnitLevel(unit) return unit == "target" and 22 or 23 end
function UnitFactionGroup() return "Alliance", "Alliance" end
function GetGuildInfo() return "Ironforge Rangers", "Member", 3 end
function UnitXP() return 8120 end
function UnitXPMax() return 21300 end
function GetXPExhaustion() return 1500 end
function GetMoney() return 123456 end
function GetBindLocation() return "Thelsamar" end
function GetBuildInfo() return "1.60.1", "71619", "Dec 22 2026", 16001 end
function GetRealZoneText() return "Loch Modan" end
function GetSubZoneText() return "Stonewrought Dam" end
function IsInInstance() return false, "none" end
function IsResting() return false end
function GetGameTime() return 12, 30 end
function UnitHealth(unit) return STUB.inCombat and SECRET or (unit == "target" and 300 or 812) end
function UnitHealthMax(unit) return unit == "target" and 600 or 900 end
function UnitPowerType() return 0, "MANA" end
function UnitPower() return 400 end
function UnitPowerMax() return 650 end
function UnitAffectingCombat() return STUB.inCombat or false end
function UnitIsDeadOrGhost() return false end
function UnitIsDead() return false end
function IsMounted() return false end
function UnitExists(unit) return unit == "pet" or unit == "target" or unit == "party1" end
function UnitCreatureFamily() return "Wolf" end
function UnitStat(_, i) return 40 + i, STUB.inCombat and SECRET or 45 + i, 0, 0 end
function UnitArmor() return 800, 912, 912, 0 end
function UnitAttackPower() return 210, 14, 0 end
function UnitRangedAttackPower() return 260, 0, 0 end
function GetSpellBonusDamage() return 0 end
function GetCritChance() return 7.4321 end
function GetDodgeChance() return 6.1 end
function GetParryChance() return 0 end
function GetBlockChance() return 0 end
function UnitClassification() return "normal" end
function UnitIsPlayer() return false end
function UnitCreatureType() return "Beast" end
function UnitReaction() return 2 end
function UnitGroupRolesAssigned() return "NONE" end
function IsInGroup() return true end
function IsInRaid() return false end
function GetNumGroupMembers() return 2 end
function GetInventoryItemLink(_, slot)
	if slot == 16 then return "|cff1eff00|Hitem:2077::::::::23:::::|h[Magician's \"Staff\"]|h|r" end
	if slot == 5 then return "|cffffffff|Hitem:2300::::::::23:::::|h[Embossed Leather Vest]|h|r" end
end
function GetInventoryItemDurability(slot) if slot == 16 then return 4, 60 end return 50, 55 end

C_Map = {
	GetBestMapForUnit = function() return 1432 end,
	GetMapInfo = function(id)
		if id == 1432 then return { name = "Loch Modan", parentMapID = 1415 } end
		return { name = "Eastern Kingdoms", parentMapID = 0 }
	end,
	GetPlayerMapPosition = function() return { GetXY = function() return 0.4612, 0.1377 end } end,
}
C_Item = {
	GetItemInfo = function() return "x", "x", 2, 20 end,
	GetDetailedItemLevelInfo = function() return 24 end,
}
C_Container = {
	GetContainerNumSlots = function(bag) return bag == 0 and 16 or 0 end,
	GetContainerNumFreeSlots = function(bag) return bag == 0 and 9 or 0 end,
	GetContainerItemInfo = function(_, slot)
		if slot == 1 then return { itemName = "Light Feather", stackCount = 7 } end
		if slot == 2 then return { hyperlink = "|cffffffff|Hitem:2512|h[Rough Arrow]|h|r", stackCount = 200 } end
		if slot == 3 then return { itemName = "Light Feather", stackCount = 3 } end
	end,
}
C_QuestLog = {
	GetNumQuestLogEntries = function() return 3, 2 end,
	GetInfo = function(i)
		if i == 1 then return { isHeader = true, title = "Loch Modan" } end
		if i == 2 then return { title = "In Defense of the King's Lands", level = 15, questID = 224, suggestedGroup = 0 } end
		if i == 3 then return { title = "Rat Catching", level = 15, questID = 416, suggestedGroup = 0 } end
	end,
	IsComplete = function(id) return id == 416 end,
	GetQuestObjectives = function(id)
		if id == 224 then return { { text = "Stonesplinter Trogg slain: 4/10", finished = false }, { text = "Stonesplinter Scout slain: 10/10", finished = true } } end
		return { { text = "Tunnel Rat Ear: 12/12", finished = true } }
	end,
}
C_SkillInfo = {
	GetNumSkillLines = function() return 3 end,
	GetSkillLineInfo = function(i)
		return ({ { name = "Professions", isHeader = true }, { name = "Skinning", rank = 96, maxRank = 150 }, { name = "Leatherworking", rank = 80, maxRank = 150 } })[i]
	end,
}
function GetNumTalentTabs() return 2 end
function GetTalentTabInfo(tab) return tab == 1 and "Beast Mastery" or "Marksmanship" end
function GetNumTalents(tab) return tab == 1 and 2 or 1 end
function GetTalentInfo(tab, i) return "Talent " .. tab .. "." .. i, nil, 1, i, tab == 1 and 3 or 0, 5 end
C_SpellBook = {
	GetNumSpellBookSkillLines = function() return 1 end,
	GetSpellBookSkillLineInfo = function() return { name = "Marksmanship", itemIndexOffset = 0, numSpellBookItems = 3 } end,
	GetSpellBookItemType = function() return 1 end,
	GetSpellBookItemName = function(slot) return slot == 3 and "Serpent Sting" or "Arcane Shot", "Rank " .. slot end,
}
C_Reputation = {
	GetNumFactions = function() return 2 end,
	GetFactionDataByIndex = function(i)
		if i == 1 then return { name = "Alliance", isHeader = true } end
		return { name = "Ironforge", reaction = 6 }
	end,
}
C_UnitAuras = {
	GetBuffDataByIndex = function(_, i)
		if i == 1 then return { name = "Aspect of the Hawk" } end
		if i == 2 then return { name = SECRET } end
	end,
}
C_PetInfo = { GetPetHappiness = function() return 3, 125, 1 end }

----------------------------------------------------------------------
-- The game's chat box, as far as the addon looks at it
----------------------------------------------------------------------

local gameBox = CreateFrame("EditBox", "ChatFrame1EditBox", UIParent)
gameBox.shown = false
gameBox:SetAttribute("chatType", "SAY")
gameBox:SetAttribute("stickyType", "SAY")
DEFAULT_CHAT_FRAME.editBox = gameBox

-- Extra chat windows, as far as the addon uses them. A docked window is
-- shown only while its tab is the selected one.
STUB.windows = {}
GENERAL_CHAT_DOCK = { selected = DEFAULT_CHAT_FRAME }
function STUB.MakeWindow(id, name)
	local frame = CreateFrame("ScrollingMessageFrame", "ChatFrame" .. id)
	frame.id, frame.windowName, frame.isDocked, frame.shown = id, name, true, false
	frame.editBox = CreateFrame("EditBox", "ChatFrame" .. id .. "EditBox", frame)
	STUB.windows[id] = frame
	return frame
end
function FCF_OpenNewWindow(name)
	if STUB.noFreeWindows then return nil end
	local frame = STUB.MakeWindow(4, name)
	FCF_SelectDockFrame(frame)
	return frame, 4
end
function FCF_IsChatWindowIndexActive(id) return STUB.windows[id] ~= nil end
function FCF_GetChatWindowInfo(id) return STUB.windows[id] and STUB.windows[id].windowName end
function FCF_SelectDockFrame(frame)
	for _, other in pairs(STUB.windows) do
		if other.isDocked then other.shown = other == frame end
	end
	GENERAL_CHAT_DOCK.selected = frame
end
function FCF_Close(frame) STUB.windows[frame.id] = nil; frame.shown = false end
function FCF_CanOpenNewWindow() return not STUB.noFreeWindows end
MOVE_TO_NEW_WINDOW = "Move to New Window"

-- Chat links. The game passes a click on an "addon" link to the
-- SetItemRef event, with the link, its text, the mouse button and the frame.
EventRegistry = { callbacks = {} }
function EventRegistry:RegisterCallback(event, fn, owner)
	self.callbacks[event] = self.callbacks[event] or {}
	table.insert(self.callbacks[event], { fn = fn, owner = owner })
end
function EventRegistry:TriggerEvent(event, ...)
	for _, cb in ipairs(self.callbacks[event] or {}) do cb.fn(cb.owner, ...) end
end
LinkUtil = {}
function LinkUtil.IsLinkHandlerRegistered(linkType) return linkType == "addon" end
function STUB.ClickLink(frame, text, button)
	local link = text:match("|H(.-)|h")
	if link and link:match("^addon:") then
		EventRegistry:TriggerEvent("SetItemRef", link, text, button, frame)
		return true
	end
	return false
end

-- Context menus: the last one opened is kept for the tests to click.
MenuUtil = {}
function MenuUtil.CreateContextMenu(owner, generator)
	local menu = { owner = owner, items = {} }
	local root = {}
	function root:CreateTitle(text) menu.title = text end
	function root:CreateButton(text, fn)
		local item = { text = text, enabled = true }
		function item:SetEnabled(on) self.enabled = on end
		function item.Click() if item.enabled then fn() end end
		menu.items[#menu.items + 1] = item
		return item
	end
	generator(owner, root)
	STUB.menu = menu
	return menu
end
function FCF_StartAlertFlash(frame) frame.flashing = true end

ChatFrameUtil = {}
function ChatFrameUtil.ChooseBoxForSend() return gameBox end
function ChatFrameUtil.GetActiveWindow() return STUB.activeBox end
function ChatFrameUtil.OpenChat(text)
	STUB.activeBox = gameBox
	gameBox.openedWith = text
	gameBox:Show()
	gameBox:SetFocus()
	return gameBox
end
gameBox:SetScript("OnEditFocusLost", function(self)
	STUB.activeBox = nil
	self:Hide()
end)
