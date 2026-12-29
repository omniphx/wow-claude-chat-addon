local _, ns = ...

-- Builds the snapshot of the game that travels with every message, split
-- into sections so that only the ones that changed need to be sent again.
--
-- Every section runs under pcall and every value read from the game goes
-- through S(): the client can hand back secret values in combat, and a
-- section that fails is simply left out of that snapshot.

local S = ns.Clean
local Array = ns.Array

local sections = {}
local ORDER = {
	"character", "location", "status", "stats", "equipment", "bags", "gear", "quests",
	"skills", "talents", "spells", "reputation", "group", "target", "addons",
}

local function round(v, places)
	local m = 10 ^ (places or 0)
	return math.floor(v * m + 0.5) / m
end

local function linkName(link)
	if type(link) ~= "string" then
		return nil
	end
	return link:match("%[(.-)%]") or link
end

local function money(copper)
	copper = S(copper)
	if type(copper) ~= "number" then
		return nil
	end
	return string.format("%dg %ds %dc", math.floor(copper / 10000), math.floor(copper / 100) % 100, copper % 100)
end

local QUALITY = { [0] = "poor", "common", "uncommon", "rare", "epic", "legendary", "artifact", "heirloom" }

----------------------------------------------------------------------
-- Who the player is
----------------------------------------------------------------------

function sections.character()
	local c = {}
	c.name = S(UnitName("player"))
	c.realm = S(GetRealmName())
	c.class = S(UnitClass("player"))
	c.race = S(UnitRace("player"))
	c.level = S(UnitLevel("player"))
	local _, faction = UnitFactionGroup("player")
	c.faction = S(faction)
	if GetGuildInfo then
		local guild, rank = GetGuildInfo("player")
		c.guild = S(guild)
		c.guildRank = S(rank)
	end
	local xp, xpMax = S(UnitXP("player")), S(UnitXPMax("player"))
	if xp and xpMax and xpMax > 0 then
		c.xp = xp
		c.xpToLevel = xpMax
		c.restedXp = S(GetXPExhaustion()) or 0
	end
	c.money = money(GetMoney())
	c.hearthstone = S(GetBindLocation())
	if C_SpecializationInfo and C_SpecializationInfo.GetSpecialization and C_SpecializationInfo.GetSpecializationInfo then
		pcall(function()
			local index = S(C_SpecializationInfo.GetSpecialization())
			if index and index > 0 then
				local _, name = C_SpecializationInfo.GetSpecializationInfo(index, false, false)
				c.spec = S(name)
			end
		end)
	end
	local version, build, _, toc = GetBuildInfo()
	c.client = { version = version, build = build, interface = toc }
	return c
end

----------------------------------------------------------------------
-- Where they are
----------------------------------------------------------------------

function sections.location()
	local l = {}
	l.zone = S(GetRealZoneText())
	local sub = S(GetSubZoneText())
	if sub and sub ~= "" and sub ~= l.zone then
		l.subzone = sub
	end
	local mapID = S(C_Map.GetBestMapForUnit("player"))
	if mapID then
		local info = C_Map.GetMapInfo(mapID)
		if info then
			l.map = S(info.name)
			l.mapID = mapID
			local parent = info.parentMapID and info.parentMapID > 0 and C_Map.GetMapInfo(info.parentMapID)
			if parent then
				l.region = S(parent.name)
			end
		end
		local pos = C_Map.GetPlayerMapPosition(mapID, "player")
		if pos then
			local x, y = pos:GetXY()
			x, y = S(x), S(y)
			if x and y then
				l.coords = string.format("%.1f, %.1f", x * 100, y * 100)
			end
		end
	end
	local inInstance, instanceType = IsInInstance()
	if S(inInstance) then
		local name, _, _, difficulty = GetInstanceInfo()
		l.instance = { name = S(name), type = S(instanceType), difficulty = S(difficulty) }
	end
	l.resting = S(IsResting()) and true or nil
	local hour, minute = GetGameTime()
	l.realmTime = string.format("%02d:%02d", hour, minute)
	l.localTime = date("%Y-%m-%d %H:%M")
	return l
end

----------------------------------------------------------------------
-- How they are doing right now
----------------------------------------------------------------------

function sections.status()
	local s = {}
	s.health = S(UnitHealth("player"))
	s.healthMax = S(UnitHealthMax("player"))
	local _, powerToken = UnitPowerType("player")
	powerToken = S(powerToken)
	if powerToken then
		s.powerType = powerToken:lower()
		s.power = S(UnitPower("player"))
		s.powerMax = S(UnitPowerMax("player"))
	end
	s.inCombat = S(UnitAffectingCombat("player")) and true or nil
	s.dead = S(UnitIsDeadOrGhost("player")) and true or nil
	s.mounted = IsMounted and S(IsMounted()) and true or nil

	if C_UnitAuras and C_UnitAuras.GetBuffDataByIndex then
		local buffs = Array()
		for i = 1, 30 do
			local ok, aura = pcall(C_UnitAuras.GetBuffDataByIndex, "player", i)
			if not ok or not aura then
				break
			end
			local name = S(aura.name)
			if name then
				buffs[#buffs + 1] = name
			end
		end
		if #buffs > 0 then
			s.buffs = buffs
		end
	end

	if UnitExists("pet") then
		local pet = { name = S(UnitName("pet")), level = S(UnitLevel("pet")), family = S(UnitCreatureFamily("pet")) }
		if C_PetInfo and C_PetInfo.GetPetHappiness then
			local ok, happiness = pcall(C_PetInfo.GetPetHappiness)
			happiness = ok and S(happiness)
			pet.happiness = happiness and ({ "unhappy", "content", "happy" })[happiness] or nil
		end
		s.pet = pet
	end
	return s
end

function sections.stats()
	local t = {}
	for i, name in ipairs({ "strength", "agility", "stamina", "intellect", "spirit" }) do
		local _, effective = UnitStat("player", i)
		t[name] = S(effective)
	end
	local _, armor = UnitArmor("player")
	t.armor = S(armor)
	local base, pos, neg = UnitAttackPower("player")
	base, pos, neg = S(base), S(pos), S(neg)
	if base then
		t.attackPower = base + (pos or 0) + (neg or 0)
	end
	base, pos, neg = UnitRangedAttackPower("player")
	base, pos, neg = S(base), S(pos), S(neg)
	if base then
		t.rangedAttackPower = base + (pos or 0) + (neg or 0)
	end
	local spell = 0
	for school = 2, 7 do
		local bonus = S(GetSpellBonusDamage(school))
		if bonus and bonus > spell then
			spell = bonus
		end
	end
	t.spellPower = spell
	local function percent(fn)
		local v = fn and S(fn())
		return v and round(v, 1) or nil
	end
	t.critPercent = percent(GetCritChance)
	t.dodgePercent = percent(GetDodgeChance)
	t.parryPercent = percent(GetParryChance)
	t.blockPercent = percent(GetBlockChance)
	return t
end

----------------------------------------------------------------------
-- What they carry
----------------------------------------------------------------------

local SLOTS = {
	"head", "neck", "shoulder", "shirt", "chest", "waist", "legs", "feet", "wrist", "hands",
	"finger1", "finger2", "trinket1", "trinket2", "back", "mainHand", "offHand", "ranged", "tabard",
}

-- What an item gives, as in "+5 Stamina", or nil.
local function itemStats(link)
	if not (C_Item.GetItemStats and link) then
		return nil
	end
	local ok, stats = pcall(C_Item.GetItemStats, link)
	if not ok or type(stats) ~= "table" then
		return nil
	end
	local out = {}
	for key, value in pairs(stats) do
		key, value = S(key), S(value)
		if type(value) == "number" and value ~= 0 then
			out[#out + 1] = string.format("%+g %s", round(value, 1), _G[key] or key)
		end
	end
	table.sort(out)
	return #out > 0 and table.concat(out, ", ") or nil
end

-- Gear in the bags, with what is needed to compare it with what is worn and
-- to equip it by id. Nil for anything that cannot be worn.
local function bagGear(info)
	local link, id = S(info.hyperlink), S(info.itemID)
	if not (link and id) then
		return nil
	end
	local name, _, quality, itemLevel, minLevel, _, subType, _, equipLoc, _, _, _, _, bindType = C_Item.GetItemInfo(link)
	equipLoc = S(equipLoc)
	if type(equipLoc) ~= "string" or equipLoc == "" or equipLoc == "INVTYPE_NON_EQUIP_IGNORE"
		or equipLoc == "INVTYPE_BAG" or equipLoc == "INVTYPE_AMMO" or equipLoc == "INVTYPE_QUIVER" then
		return nil
	end
	return {
		id = id, name = S(name), slot = _G[equipLoc] or equipLoc, type = S(subType),
		quality = QUALITY[S(quality) or -1], ilvl = S(itemLevel), requiresLevel = S(minLevel),
		stats = itemStats(link),
		bindsWhenEquipped = S(bindType) == 2 and not S(info.isBound) or nil,
	}
end

function sections.equipment()
	local e = {}
	local worn, broken = 0, 0
	for id, slot in ipairs(SLOTS) do
		local link = S(GetInventoryItemLink("player", id))
		if link then
			local itemID = link:match("|Hitem:(%d+)")
			local text = linkName(link) .. (itemID and " #" .. itemID or "")
			local detail = {}
			local _, _, quality = C_Item.GetItemInfo(link)
			quality = S(quality)
			if quality and QUALITY[quality] then
				detail[#detail + 1] = QUALITY[quality]
			end
			local itemLevel = S(C_Item.GetDetailedItemLevelInfo(link))
			if itemLevel and itemLevel > 0 then
				detail[#detail + 1] = "ilvl " .. itemLevel
			end
			if GetInventoryItemDurability then
				local cur, max = GetInventoryItemDurability(id)
				cur, max = S(cur), S(max)
				if cur and max and max > 0 then
					worn = worn + 1
					if cur == 0 then
						broken = broken + 1
						detail[#detail + 1] = "BROKEN"
					elseif cur / max < 0.25 then
						detail[#detail + 1] = "durability " .. round(cur / max * 100) .. "%"
					end
				end
			end
			detail[#detail + 1] = itemStats(link)
			if #detail > 0 then
				text = text .. " (" .. table.concat(detail, ", ") .. ")"
			end
			e[slot] = text
		end
	end
	if broken > 0 then
		e.brokenItems = broken
	end
	return e
end

function sections.bags()
	local b = {}
	local free, total = 0, 0
	local counts, order, ids = {}, {}, {}
	for bag = 0, NUM_BAG_SLOTS or 4 do
		local slots = S(C_Container.GetContainerNumSlots(bag)) or 0
		total = total + slots
		free = free + (S(C_Container.GetContainerNumFreeSlots(bag)) or 0)
		for slot = 1, slots do
			local info = C_Container.GetContainerItemInfo(bag, slot)
			if info then
				local name = S(info.itemName) or linkName(S(info.hyperlink))
				if name then
					if not counts[name] then
						counts[name] = 0
						order[#order + 1] = name
					end
					ids[name] = ids[name] or S(info.itemID)
					counts[name] = counts[name] + (S(info.stackCount) or 1)
				end
			end
		end
	end
	b.freeSlots = free
	b.totalSlots = total
	table.sort(order)
	local items = Array()
	for i, name in ipairs(order) do
		if i > 150 then
			b.moreItems = #order - 150
			break
		end
		items[#items + 1] = (counts[name] > 1 and (name .. " x" .. counts[name]) or name)
			.. (ids[name] and " #" .. ids[name] or "")
	end
	b.items = items
	return b
end

local MAX_GEAR = 24

-- Wearable items in the bags. Its own section, so that picking up a feather
-- does not send it all again.
function sections.gear()
	local items, more = Array(), 0
	for bag = 0, NUM_BAG_SLOTS or 4 do
		for slot = 1, S(C_Container.GetContainerNumSlots(bag)) or 0 do
			local info = C_Container.GetContainerItemInfo(bag, slot)
			local item = info and bagGear(info)
			if item and #items < MAX_GEAR then
				items[#items + 1] = item
			elseif item then
				more = more + 1
			end
		end
	end
	if #items == 0 then
		return nil
	end
	return { items = items, moreItems = more > 0 and more or nil }
end

----------------------------------------------------------------------
-- What they are working on
----------------------------------------------------------------------

function sections.quests()
	local quests = Array()
	local zone
	for i = 1, S(C_QuestLog.GetNumQuestLogEntries()) or 0 do
		local info = C_QuestLog.GetInfo(i)
		if info then
			if info.isHeader then
				zone = S(info.title)
			elseif not info.isHidden then
				local q = { id = S(info.questID), title = S(info.title), level = S(info.level), zone = zone }
				if S(C_QuestLog.IsComplete(info.questID)) then
					q.readyToTurnIn = true
				end
				local objectives = Array()
				for _, o in ipairs(C_QuestLog.GetQuestObjectives(info.questID) or {}) do
					local text = S(o.text)
					if text and text ~= "" then
						objectives[#objectives + 1] = S(o.finished) and (text .. " (done)") or text
					end
				end
				if #objectives > 0 then
					q.objectives = objectives
				end
				if info.suggestedGroup and info.suggestedGroup > 1 then
					q.suggestedGroup = info.suggestedGroup
				end
				quests[#quests + 1] = q
			end
		end
	end
	return quests
end

function sections.skills()
	local skills = {}
	local header = "Other"
	local function add(name, isHeader, rank, max)
		name = S(name)
		if not name then
			return
		end
		if isHeader then
			header = name
		else
			skills[header] = skills[header] or Array()
			table.insert(skills[header], string.format("%s %d/%d", name, S(rank) or 0, S(max) or 0))
		end
	end
	if C_SkillInfo and C_SkillInfo.GetNumSkillLines then
		for i = 1, S(C_SkillInfo.GetNumSkillLines()) or 0 do
			local info = C_SkillInfo.GetSkillLineInfo(i)
			if info then
				add(info.name, info.isHeader, info.rank, info.maxRank)
			end
		end
	elseif GetNumSkillLines and GetSkillLineInfo then
		for i = 1, GetNumSkillLines() do
			local name, isHeader, _, rank, _, _, max = GetSkillLineInfo(i)
			add(name, isHeader, rank, max)
		end
	end
	return next(skills) and skills or nil
end

local function traitTalents()
	if not (C_ClassTalents and C_ClassTalents.GetActiveConfigID and C_Traits and C_Traits.GetConfigInfo) then
		return nil
	end
	local configID = S(C_ClassTalents.GetActiveConfigID())
	local config = configID and C_Traits.GetConfigInfo(configID)
	if not config or type(config.treeIDs) ~= "table" then
		return nil
	end
	local talents = Array()
	for _, treeID in ipairs(config.treeIDs) do
		for _, nodeID in ipairs(C_Traits.GetTreeNodes(treeID) or {}) do
			local node = C_Traits.GetNodeInfo(configID, nodeID)
			local rank = node and S(node.activeRank)
			if rank and rank > 0 and node.activeEntry then
				local entry = C_Traits.GetEntryInfo(configID, node.activeEntry.entryID)
				local def = entry and entry.definitionID and C_Traits.GetDefinitionInfo(entry.definitionID)
				local name = def and (S(def.overrideName) or (def.spellID and C_Spell.GetSpellName(def.spellID)))
				name = S(name)
				if name then
					talents[#talents + 1] = string.format("%s %d/%d", name, rank, S(node.maxRanks) or rank)
				end
			end
		end
	end
	table.sort(talents)
	return #talents > 0 and { chosen = talents } or nil
end

local function legacyTalents()
	if not (GetNumTalentTabs and GetTalentTabInfo and GetNumTalents and GetTalentInfo) then
		return nil
	end
	local trees = {}
	for tab = 1, S(GetNumTalentTabs()) or 0 do
		-- Older clients return the tree name first, newer ones an id first.
		local a, b = GetTalentTabInfo(tab)
		local tree = type(S(a)) == "string" and a or S(b)
		local chosen, points = Array(), 0
		for i = 1, S(GetNumTalents(tab)) or 0 do
			local name, _, _, _, rank, maxRank = GetTalentInfo(tab, i)
			name, rank = S(name), S(rank)
			if name and rank and rank > 0 then
				chosen[#chosen + 1] = string.format("%s %d/%d", name, rank, S(maxRank) or rank)
				points = points + rank
			end
		end
		if type(tree) == "string" and points > 0 then
			trees[tree] = { points = points, chosen = chosen }
		end
	end
	return next(trees) and trees or nil
end

function sections.talents()
	local ok, result = pcall(traitTalents)
	if ok and result then
		return result
	end
	return legacyTalents()
end

function sections.spells()
	if not (C_SpellBook and C_SpellBook.GetNumSpellBookSkillLines and Enum and Enum.SpellBookSpellBank) then
		return nil
	end
	local bank = Enum.SpellBookSpellBank.Player
	local spells, total = {}, 0
	for line = 1, S(C_SpellBook.GetNumSpellBookSkillLines()) or 0 do
		local info = C_SpellBook.GetSpellBookSkillLineInfo(line)
		if info and not info.shouldHide then
			local names, seen = Array(), {}
			for slot = info.itemIndexOffset + 1, info.itemIndexOffset + info.numSpellBookItems do
				if total >= 200 then
					break
				end
				local itemType = C_SpellBook.GetSpellBookItemType(slot, bank)
				if itemType == Enum.SpellBookItemType.Spell then
					local name = S(C_SpellBook.GetSpellBookItemName(slot, bank))
					-- Ranked spells appear once per rank; the name is enough.
					if name and not seen[name] then
						seen[name] = true
						names[#names + 1] = name
						total = total + 1
					end
				end
			end
			local tab = S(info.name)
			if tab and #names > 0 then
				spells[tab] = names
			end
		end
	end
	return next(spells) and spells or nil
end

function sections.reputation()
	if not (C_Reputation and C_Reputation.GetNumFactions and C_Reputation.GetFactionDataByIndex) then
		return nil
	end
	local reps = Array()
	for i = 1, S(C_Reputation.GetNumFactions()) or 0 do
		local f = C_Reputation.GetFactionDataByIndex(i)
		if f and (not f.isHeader or f.isHeaderWithRep) then
			local name, reaction = S(f.name), S(f.reaction)
			if name and reaction then
				local standing = _G["FACTION_STANDING_LABEL" .. reaction] or tostring(reaction)
				reps[#reps + 1] = name .. ": " .. standing
				if #reps >= 60 then
					break
				end
			end
		end
	end
	return #reps > 0 and reps or nil
end

----------------------------------------------------------------------
-- Who is around
----------------------------------------------------------------------

local function describeUnit(unit)
	local name = S(UnitName(unit))
	if not name then
		return nil
	end
	local u = { name = name, level = S(UnitLevel(unit)) }
	u.class = S(UnitClass(unit))
	if UnitGroupRolesAssigned then
		local role = S(UnitGroupRolesAssigned(unit))
		if role and role ~= "NONE" then
			u.role = role:lower()
		end
	end
	return u
end

function sections.group()
	if not (IsInGroup and IsInGroup()) then
		return nil
	end
	local raid = IsInRaid and IsInRaid()
	local members = Array()
	local count = S(GetNumGroupMembers()) or 0
	for i = 1, math.min(count, 40) do
		local unit = raid and ("raid" .. i) or ("party" .. i)
		if UnitExists(unit) then
			local ok, member = pcall(describeUnit, unit)
			if ok and member then
				members[#members + 1] = member
			end
		end
	end
	return { type = raid and "raid" or "party", size = count, others = members }
end

function sections.target()
	if not UnitExists("target") then
		return nil
	end
	local t = {}
	t.name = S(UnitName("target"))
	local level = S(UnitLevel("target"))
	if level then
		t.level = level > 0 and level or "?? (much higher than the player)"
	end
	local classification = S(UnitClassification("target"))
	if classification and classification ~= "normal" then
		t.classification = classification
	end
	if S(UnitIsPlayer("target")) then
		t.player = true
		t.class = S(UnitClass("target"))
		t.race = S(UnitRace("target"))
	else
		t.creatureType = S(UnitCreatureType("target"))
	end
	local reaction = S(UnitReaction("target", "player"))
	if reaction then
		t.attitude = reaction >= 5 and "friendly" or reaction == 4 and "neutral" or "hostile"
	end
	local hp, hpMax = S(UnitHealth("target")), S(UnitHealthMax("target"))
	if hp and hpMax and hpMax > 0 then
		t.healthPercent = round(hp / hpMax * 100)
	end
	if UnitIsDead and S(UnitIsDead("target")) then
		t.dead = true
	end
	return t
end

function sections.addons()
	local list = Array()
	for i = 1, C_AddOns.GetNumAddOns() do
		local name = C_AddOns.GetAddOnInfo(i)
		if name and C_AddOns.IsAddOnLoaded(i) and not name:find("^ClaudeChat") and not name:find("^Blizzard_") then
			list[#list + 1] = name
			if #list >= 80 then
				break
			end
		end
	end
	return list
end

----------------------------------------------------------------------
-- Snapshot
----------------------------------------------------------------------

-- Returns tables keyed by section name: the encoded JSON text of each
-- section that could be read, a checksum of that text, and the error for
-- each section that failed. `names` limits the work to those sections.
function ns.Snapshot(names)
	local text, hashes, errors = {}, {}, {}
	for _, name in ipairs(names or ORDER) do
		local ok, data = pcall(sections[name])
		if ok and data ~= nil then
			local okJSON, json = pcall(ns.JSON, data)
			if okJSON then
				text[name] = json
				hashes[name] = tostring(ns.Adler32(json))
			else
				errors[name] = json
			end
		elseif not ok then
			errors[name] = data
		end
	end
	return text, hashes, errors
end

ns.SECTION_ORDER = ORDER
