"""Tests for what Claude's replies can offer to run: the real addon code
running in Lua 5.1 against the stand-in game client.

    uv run --with lupa python tests/test_scripts.py
"""

from __future__ import annotations

import json
import re
import sys
import traceback
from pathlib import Path

import lupa.lua51 as lupa

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "bridge"))
import brain  # noqa: E402

ADDON = ROOT / "addon" / "ClaudeChat"

# A bag, a merchant, an auction house, a quest log and a map. LOG records
# what the addon made the game do.
WORLD = r"""
LOG = {}
local function did(...) LOG[#LOG + 1] = strjoin(" ", tostringall(...)) end
function InCombatLockdown() return COMBAT or false end
MerchantFrame = CreateFrame("Frame"); MerchantFrame:Hide()
AuctionHouseFrame = CreateFrame("Frame"); AuctionHouseFrame:Hide()

local function item(id, name, count, quality, bound, extra)
	local i = { itemID = id, itemName = name, hyperlink = "|Hitem:" .. id .. "|h[" .. name .. "]|h", stackCount = count, quality = quality, isBound = bound }
	for k, v in pairs(extra or {}) do i[k] = v end
	return i
end
BAG = {
	item(1, "Wool Cloth", 3, 1, false), item(1, "Wool Cloth", 7, 1, false),
	item(2, "Broken Fang", 2, 0, false), item(3, "Epic Sword", 1, 4, false),
	item(4, "Bound Helm", 1, 2, true), item(5, "Loose Boots", 1, 2, false),
	item(6, "Ring of the Bear", 1, 2, false), item(6, "Ring of the Eagle", 1, 2, false),
}
INFO = { -- vendor price, equip slot, bind type
	[1] = { "Wool Cloth", 100, "", 0 }, [2] = { "Broken Fang", 21, "", 0 }, [3] = { "Epic Sword", nil, "INVTYPE_WEAPON", 2 },
	[4] = { "Bound Helm", 500, "INVTYPE_HEAD", 1 }, [5] = { "Loose Boots", 500, "INVTYPE_FEET", 2 }, [6] = { "Ring", 500, "INVTYPE_FINGER", 2 },
}
C_Container.GetContainerNumSlots = function(bag) return bag == 0 and 40 or 0 end
C_Container.GetContainerItemInfo = function(_, slot) return BAG[slot] end
C_Container.UseContainerItem = function(_, slot) did("sell", BAG[slot].itemName); BAG[slot] = nil end
C_Item.GetItemInfo = function(what)
	local id = tonumber(what) or tonumber(tostring(what):match("item:(%d+)"))
	local i = INFO[id]
	if not i then return nil end
	return i[1], nil, 2, 20, 15, nil, "Mail", 20, i[3], nil, i[2], nil, nil, i[4]
end
C_Item.EquipItemByName = function(id) did("equip", id) end
C_Item.IsEquippedItem = function(id) return id == 99 end
C_Item.GetItemStats = function() return { ITEM_MOD_STAMINA_SHORT = 5 } end
ITEM_MOD_STAMINA_SHORT, INVTYPE_HEAD = "Stamina", "Head"

Enum.ItemCommodityStatus = { Commodity = 2 }
ItemLocation = {}
function ItemLocation:CreateFromBagAndSlot(bag, slot) return bag .. ":" .. slot end
LISTED = {}
C_AuctionHouse = {
	GetBrowseResults = function()
		local out = {}
		for id, price in pairs(LISTED) do out[#out + 1] = { itemKey = { itemID = id }, minPrice = price } end
		return out
	end,
	SupportsCopperValues = function() return COPPER ~= false end,
	IsThrottledMessageSystemReady = function() return not BUSY end,
	GetItemCommodityStatus = function() return 2 end,
	PostItem = function() error("not a commodity") end,
	PostCommodity = function(...) if WARN then return true end did("post", ...) end,
	ConfirmPostCommodity = function(...) did("confirm", ...) end,
}

QUESTS, SELECTED = { [11] = "Rat Catching", [12] = "Old Letter" }, 12
local marked
C_QuestLog.GetTitleForQuestID = function(id) return QUESTS[id] end
C_QuestLog.GetLogIndexForQuestID = function(id) return QUESTS[id] and 1 end
C_QuestLog.CanAbandonQuest = function() return true end
C_QuestLog.IsComplete = function() return false end
C_QuestLog.GetSelectedQuest = function() return SELECTED end
C_QuestLog.SetSelectedQuest = function(id) if not STUCK then SELECTED = id end end
C_QuestLog.SetAbandonQuest = function() marked = SELECTED end
C_QuestLog.GetAbandonQuest = function() return marked end
C_QuestLog.AbandonQuest = function() did("abandon", marked) end

C_Map.CanSetUserWaypointOnMap = function(map) return map ~= 1415 end
C_Map.SetUserWaypoint = function(p) did("waypoint", p) end
UiMapPoint = { CreateFromCoordinates = function(map, x, y) return map .. "/" .. x .. "/" .. y end }
function SendMail(...) did("mail", ...) end
"""

NEW_SCRIPT = "/run ClaudeChat.%s"


class Game:
    def __init__(self):
        self.lua = lupa.LuaRuntime(unpack_returned_tuples=True)
        self.lua.execute((ROOT / "tests" / "wowstub.lua").read_text())
        self.lua.execute(WORLD)
        self.g = self.lua.globals()
        self.ns = self.lua.eval("{}")
        load = self.lua.eval("function(src, name, ns) return assert(loadstring(src, name))('ClaudeChat', ns) end")
        for line in (ADDON / "ClaudeChat.toc").read_text().splitlines():
            if line.strip() and not line.startswith("#"):
                load((ADDON / line.strip()).read_text(), "@" + line.strip(), self.ns)
        self.g.STUB.Fire("ADDON_LOADED", "ClaudeChat")

    def set(self, code: str) -> None:
        self.lua.execute(code)

    def did(self) -> list[str]:
        """What happened in the game since last asked."""
        log = list(self.g.LOG.values())
        self.set("LOG = {}")
        return log

    def chat(self) -> list[str]:
        return list(self.g.STUB.chat.values())

    def offer(self, *lines: str) -> str:
        """Shows a reply and returns the text of its link, brackets and all."""
        before = len(self.chat())
        self.ns.ShowReply(self.lua.table_from({"text": "Here you go.\n" + "\n".join(lines)}))
        links = [line for line in self.chat()[before:] if "addon:ClaudeChat:run:" in line]
        self.link = links[-1] if links else None
        return re.search(r"\|h(\[.*\])\|h", self.link).group(1) if links else ""

    def do(self, call: str) -> str:
        return self.offer(NEW_SCRIPT % call)

    def click(self, button: str = "LeftButton") -> str:
        """Clicks the last link; returns the newest chat line."""
        self.g.STUB.ClickLink(self.g.DEFAULT_CHAT_FRAME, self.link, button)
        return self.chat()[-1]

    @property
    def box(self):
        frame = self.g.ClaudeChatRunFrame
        return frame if frame is not None and frame.shown else None

    def note(self, row: int = 1) -> str:
        return self.box.rows[row].note.text

    def run(self, row: int = 1) -> str:
        self.g.STUB.Click(self.g.ClaudeChatRunFrame.rows[row].run)
        return self.chat()[-1]


def test_plain_talk_gets_no_link():
    game = Game()
    assert game.offer("You could use /run yourself.", "/dance") == ""
    assert game.did() == []


def test_greys_are_sold_only_at_a_merchant():
    game = Game()
    assert game.do("SellGreys()") == "[Run: Sell your grey items]"
    assert "Open a merchant first" in game.click() and game.did() == []
    game.set("MerchantFrame:Show(); COMBAT = true")
    assert "in combat" in game.click() and game.did() == []
    game.set("COMBAT = false")
    assert "Selling 1 grey stack for 42c" in game.click()
    assert game.did() == ["sell Broken Fang"]
    assert "no grey items" in game.click() and game.box is None


def test_greys_stay_within_the_buyback_tab():
    game = Game()
    game.set("MerchantFrame:Show(); for i = 9, 22 do BAG[i] = { itemID = 2, itemName = 'Fang' .. i, quality = 0, stackCount = 1 } end")
    game.set("BAG[9].hasNoValue = true; C_Container.GetContainerItemQuestInfo = function(_, s) return { isQuestItem = s == 10 } end")
    game.do("SellGreys()")
    assert "for the other 1" in game.click() and len(game.did()) == 12
    game.click()
    assert len(game.did()) == 1


def test_auction_asks_unless_the_price_is_known_to_be_fair():
    game = Game()
    assert game.do("PostAuction(1, 5, 250)") == "[Review: Post 5 Wool Cloth at 2s 50c each]"  # nothing to compare with
    game.set("LISTED[1] = 1000")
    assert game.do("PostAuction(1, 5, 700)").startswith("[Run: ")
    assert game.do("PostAuction(1, 5, 690)").startswith("[Review: ")
    game.click()
    assert "far below the cheapest" in game.note() and game.did() == []
    game.set("LISTED[1] = 100")
    assert game.do("PostAuction(1, 5, 99)").startswith("[Review: ")
    game.click()
    assert "A merchant pays more: 1s each" in game.note()
    assert game.do("PostAuction(3, 1, 1)").startswith("[Review: ")  # no vendor price either


def test_auction_is_posted_once():
    game = Game()
    game.set("LISTED[1] = 1000")
    game.do("PostAuction(1, 10, 1000)")
    assert "Open the auction house first" in game.click()
    game.set("AuctionHouseFrame:Show(); BUSY = true")
    assert "busy" in game.click() and game.did() == []
    game.set("BUSY = false")
    assert "Sent to the auction house: 10 Wool Cloth at 10s each." in game.click()  # from stacks of 3 and 7
    assert game.did() == ["post 0:1 2 10 1000"]
    assert "already done" in game.click() and game.did() == []
    game.g.STUB.Fire("AUCTION_HOUSE_AUCTION_CREATED", 1)
    assert "Posted: 10 Wool Cloth" in game.chat()[-1]
    assert game.do("PostAuction(1, 11, 1000)") and "only have 10" in game.click()
    assert game.do("PostAuction(4, 1, 1000)") and "bound to you" in (game.click() and game.run() and game.note())
    game.set("LISTED[6] = 1000")
    assert game.do("PostAuction(6, 1, 1000)").startswith("[Review: ")
    game.click()
    assert "Prices differ" in game.note()
    game.run()
    assert "different versions" in game.note()
    assert game.did() == []


def test_auction_errors_never_offer_a_second_post():
    game = Game()
    game.set("LISTED[1] = 1000; AuctionHouseFrame:Show()")
    game.do("PostAuction(1, 1, 1000)")
    game.click()
    first = game.link
    game.do("PostAuction(1, 2, 1000)")
    assert "busy" in game.click() and len(game.did()) == 1  # one at a time, so answers are not mixed up
    game.g.STUB.Fire("AUCTION_HOUSE_SHOW_ERROR", 10)
    assert "1 Wool Cloth at 10s each may not be posted" in game.chat()[-1]
    game.g.STUB.Fire("AUCTION_HOUSE_AUCTION_CREATED", 1)
    assert "Posted" not in game.chat()[-1]
    second, game.link = game.link, first
    game.g.STUB.Fire("ADDON_ACTION_BLOCKED", "ClaudeChat", "Frame:SetPoint()")
    assert "already done" in game.click() and game.did() == []
    game.link = second
    game.click()
    assert len(game.did()) == 1
    game.do("PostAuction(1, 1, 1000)")
    game.g.STUB.Advance(6)  # no answer came; do not wait for ever
    game.click()
    assert len(game.did()) == 1


def test_blocked_calls_are_not_reported_as_done():
    game = Game()
    game.set("LISTED[1] = 1000; AuctionHouseFrame:Show()")
    game.do("PostAuction(1, 1, 1000)")
    game.click()
    game.g.STUB.Fire("ADDON_ACTION_BLOCKED", "OtherAddon", "PostCommodity()")
    game.g.STUB.Fire("ADDON_ACTION_BLOCKED", "ClaudeChat", "PostCommodity()")
    assert "did not let the addon" in game.chat()[-1]
    game.did()
    game.click()  # it was not posted, so it can be
    assert len(game.did()) == 1
    # Reported while the call is still running.
    game.set("C_QuestLog.AbandonQuest = function() STUB.Fire('ADDON_ACTION_BLOCKED', 'ClaudeChat', 'UNKNOWN()') end")
    game.do("AbandonQuest(11)")
    game.click()
    assert "did not let the addon" in game.run() and game.g.ClaudeChatRunFrame.rows[1].run.text != "Done"


def test_auction_house_price_warning_is_shown_before_confirming():
    game = Game()
    game.set("LISTED[1] = 1000; AuctionHouseFrame:Show(); WARN = true")
    game.do("PostAuction(1, 1, 1000)")
    assert "Not posted yet" in game.click()
    game.click()
    assert "warns about this price" in game.note() and game.did() == []
    game.g.STUB.Fire("AUCTION_HOUSE_CLOSED")  # the warning went with the window
    game.g.STUB.Advance(2)
    game.run()
    assert "has changed" in game.note() and "warns" not in game.note() and game.did() == []
    game.run()  # warned again
    game.click()
    game.run()
    assert game.did() == []  # too quick to have read the warning
    game.g.STUB.Advance(2)
    game.run()
    assert game.did() == ["confirm 0:1 2 1 1000"]


def test_prices_are_whole_silver_where_the_game_needs_it():
    game = Game()
    game.set("COPPER = false; LISTED[1] = 1000; AuctionHouseFrame:Show()")
    assert game.do("PostAuction(1, 1, 1001)") == "[Run: Post 1 Wool Cloth at 11s each]"
    game.click()
    assert game.did() == ["post 0:1 2 1 1100"]


def test_reviewed_price_must_not_change_under_the_player():
    game = Game()
    game.set("LISTED[1] = 5000000; AuctionHouseFrame:Show()")
    game.do("PostAuction(1, 1, 100)")
    game.set("LISTED[1] = nil")
    game.click()  # offered for review, so it is reviewed even if the reason went away
    assert game.box and game.did() == []
    game.set("LISTED[1] = 9000")
    game.run()
    assert "has changed" in game.note() and "far below the cheapest one listed, at 90s" in game.note() and game.did() == []
    game.set("AuctionHouseFrame:Hide()")
    game.run()
    assert "Open the auction house" in game.note() and "far below" in game.note()
    game.set("AuctionHouseFrame:Show()")
    game.run()
    assert len(game.did()) == 1


def test_equip():
    game = Game()
    assert game.do("Equip(4)") == "[Run: Equip Bound Helm]"
    game.set("COMBAT = true")
    assert "in combat" in game.click() and game.did() == []
    game.set("COMBAT = false")
    game.click()
    assert game.did() == ["equip 4"]
    assert game.do("Equip(5)") == "[Review: Equip Loose Boots]"
    game.click()
    assert "may bind to you" in game.note()
    game.run()
    assert game.did() == ["equip 5"]
    assert game.do("Equip(99)") and "already wearing" in game.click()
    assert game.do("Equip(98)") and "not in your bags" in game.click()


def test_abandoning_always_asks_and_takes_the_right_quest():
    game = Game()
    assert game.do("AbandonQuest(11)") == "[Review: Abandon Rat Catching]"
    game.click()
    assert "progress is lost" in game.note() and game.did() == []
    game.run()
    assert game.did() == ["abandon 11"] and game.g.SELECTED == 12
    game.do("AbandonQuest(11)")
    game.set("STUCK = true")  # the game keeps another quest selected
    game.click()
    assert "nothing was abandoned" in game.run() and game.did() == []
    game.do("AbandonQuest(77)")
    game.click()
    game.run()
    assert "not in your log" in game.note() and game.did() == []


def test_waypoint():
    game = Game()
    assert game.do("Waypoint(48.2, 32.8)") == "[Run: Set a waypoint at 48.2, 32.8 in Loch Modan]"
    game.click()
    assert game.did() == ["waypoint 1432/0.482/0.328"]
    game.do("Waypoint(48.2, 32.8)")  # offered here, clicked in another zone
    game.set("C_Map.GetBestMapForUnit = function() return 1453 end; C_Map.GetMapInfo = function(id) return { name = 'Map ' .. id } end")
    game.click()
    assert game.box.rows[1].what.text.endswith("in Map 1453") and "has changed" in game.note() and game.did() == []
    game.set("C_Map.GetBestMapForUnit = function() return 1500 end")  # and moved on with the box open
    game.run()
    assert game.box.rows[1].what.text.endswith("in Map 1500") and game.did() == []
    game.run()
    assert game.did() == ["waypoint 1500/0.482/0.328"]
    game.do("Waypoint(10, 20, 1415)")
    assert "does not allow waypoints" in game.click()
    game.do("Waypoint(480, 20)")
    assert "not map coordinates" in game.click() and game.did() == []


def test_printing_one_thing_runs_at_once():
    game = Game()
    for code in ("print(GetMoney()/10000)", "print(UnitName('target'))", "print(C_QuestLog.IsQuestFlaggedCompleted(6981))"):
        assert game.offer("/run " + code) == "[Run: Show this in chat]", code
    game.offer("/run print(GetMoney()/10000)")
    assert "12.3456" in game.click()


# Every one of these must be shown to the player before it runs.
REVIEWED = [
    "SendMail('a','b')", "print(SendMail('a','b'))", "print(GetMoney()) SendMail('a')", "print(GetMoney(SendMail('a')))",
    "print(UnitName('a' .. SendMail('b')))", "print(UnitName('a'), SendMail('b'))", "print(_G['SendMail']('a'))",
    "print(GetMoney()/SendMail('a'))", "print(GetMoney()--[[x]])", "print(('x'):rep(9))", "print('|Haddon:ClaudeChat:run:1-1|h[x]|h')",
    "print=nil", "local a,b a,print,b=1,nil,2", "do local SendMail end SendMail('a')", "while true do end",
    "for i=1,1/0 do end", "local function f() return f() end f()", "for s=1,16 do C_Container.UseContainerItem(0,s) end",
    "local i=C_Container.GetContainerItemInfo(0,4) if i.quality==0 or i then C_Container.UseContainerItem(0,4) end",
    "do local NUM_BAG_SLOTS end NUM_BAG_SLOTS=-1", "C_AuctionHouse.PostCommodity('0:1',2,1,1)", "TomTom:AddWaypoint(1,0.5,0.5,{})",
    "ClaudeChat.SellGreys() SendMail('a')", "SendMail('a') ClaudeChat.SellGreys()", "ClaudeChat.SellGreys(SendMail('a'))",
    "ClaudeChat.Equip(4,5)", "ClaudeChat.Equip()", "ClaudeChat.Equip(4.5)", "ClaudeChat.Equip(-4)", "ClaudeChat.Equip(1e3)",
    "ClaudeChat.Nothing(1)", "ClaudeChat.PostAuction(1,5)", "ClaudeChat.PostAuction(1,5,9999999999)", "ClaudeChat.Waypoint(1..2,3)", "ClaudeChat.Waypoint(1,2,3.5)",
]


def test_other_scripts_are_always_reviewed():
    game = Game()
    game.set("MerchantFrame:Show(); AuctionHouseFrame:Show(); LISTED[1] = 1")
    for code in REVIEWED:
        assert game.offer("/run " + code) == "[Review: Run a script]", code
        game.click()
        assert game.box.rows[1].code.text == code.replace("|", "||") and game.note(), code
        assert game.did() == [], code


def test_reviewed_script_runs_and_reports():
    game = Game()
    game.offer("/run SendMail('Bob')")
    game.click()
    assert "SendMail" in game.note()
    assert "Script finished" in game.run() and game.did() == ["mail Bob"] and game.box is None
    game.run()  # the box is closed; its button does nothing
    assert game.did() == []
    game.offer("/run error('oops')")
    game.click()
    assert "did not work" in game.run()
    game.offer("/run x =")
    game.click()
    assert "did not work" in game.run()
    game.offer("/run SOMETHING = 5 print(SOMETHING)")
    game.click()
    assert game.run().endswith("5") and game.g.SOMETHING == 5
    game.set("function AreDangerousScriptsAllowed() return false end")
    game.g.STUB.Advance(2)
    game.click()
    assert "scripts turned off" in game.run()


def test_double_click_runs_a_reviewed_script_once():
    game = Game()
    game.offer("/run SendMail('Bob')", "/run SendMail('Eve')")
    game.click()
    game.run()
    game.run()
    assert game.did() == ["mail Bob"]
    game.g.STUB.Advance(2)
    assert game.box.rows[1].run.text == "Run again"
    game.run()
    assert game.did() == ["mail Bob"]


def test_scripts_that_cannot_be_shown_whole_are_refused():
    game = Game()
    for code in ("a" * 1001, "x='\u202e'", "x=1" + " " * 200 + "SendMail('a')"):
        assert game.offer("/run " + code) == ""
        assert "No link for one script" in game.chat()[-1]


def test_several_offers_share_a_box():
    game = Game()
    game.set("LISTED[1] = 1000; AuctionHouseFrame:Show()")
    lines = [NEW_SCRIPT % "PostAuction(1, 1, 1000)", NEW_SCRIPT % "PostAuction(1, 2, 1000)", NEW_SCRIPT % "AbandonQuest(11)"]
    assert game.offer(*lines) == "[Review 3 scripts]"
    game.click()
    rows = game.box.rows
    assert [rows[n].what.text for n in (1, 2, 3)] == \
        ["Post 1 Wool Cloth at 10s each", "Post 2 Wool Cloth at 10s each", "Abandon Rat Catching"]
    assert [bool(rows[n].note.text) for n in (1, 2, 3)] == [False, False, True]
    game.run(2)
    game.run(2)
    assert len(game.did()) == 1 and rows[2].run.text == "Done" and rows[1].run.text == "Run"
    game.click()  # opening it again remembers
    assert rows[2].run.text == "Done"
    assert game.offer(*[NEW_SCRIPT % "SellGreys()"] * 10) == "[Review 2 scripts]"  # eight, then two
    game.click()
    assert rows[2].code.shown and not rows[3].code.shown


def test_right_click_and_command_open_the_box():
    game = Game()
    game.do("Equip(4)")
    game.click("RightButton")
    assert game.box and game.did() == []
    game.box.Hide(game.box)
    game.g.SlashCmdList["CLAUDECHAT"]("run")
    assert game.box and game.did() == []


def test_links_from_before_a_reload_do_nothing():
    old = Game()
    old.do("Equip(4)")
    game = Game()
    game.g.SlashCmdList["CLAUDECHAT"]("run")
    assert "since the game last loaded" in game.chat()[-1]
    game.link = old.link
    assert "no longer available" in game.click() and game.did() == []


def test_calling_an_action_only_offers_it():
    game = Game()
    game.set("MerchantFrame:Show(); ClaudeChat.SellGreys()")
    assert "[Run: Sell your grey items]" in game.chat()[-1] and game.did() == []


def test_reply_survives_a_failing_offer():
    game = Game()
    game.ns.OfferScripts = game.lua.eval("function() error('boom') end")
    game.offer("text")
    assert "Could not offer that script" in game.chat()[-1]
    game = Game()
    game.set("C_Container = nil")
    assert game.do("PostAuction(1, 1, 100)").startswith("[Review: ")


def test_snapshot_describes_gear_and_ids():
    game = Game()
    text, _, errors = game.ns.Snapshot()
    assert dict(errors.items()) == {}
    state = {name: json.loads(value) for name, value in text.items()}
    assert "Wool Cloth x10 #1" in state["bags"]["items"]
    gear = {item["name"]: item for item in state["gear"]["items"]}
    assert "Wool Cloth" not in gear and gear["Bound Helm"]["slot"] == "Head" and gear["Bound Helm"]["stats"] == "+5 Stamina"
    assert gear["Loose Boots"]["bindsWhenEquipped"] is True and "bindsWhenEquipped" not in gear["Bound Helm"]
    assert state["location"]["mapID"] == 1432 and state["quests"][0]["id"] == 224


def test_script_lines_survive_tidying():
    code = "/run local t=setmetatable({},{__index=_G,__call=print}) t('**a** [b](https://x.test)')"
    for written in (code, "- " + code, "2. " + code, "`" + code + "`", "```lua\n" + code + "\n```"):
        assert brain.chat_text(written) == code, written
    assert brain.chat_text("**Sure**\n" + code) == "Sure\n" + code
    for cut in range(1, 12):
        assert brain.chat_text("a" * (6000 - cut) + "\n/run ClaudeChat.SellGreys()").endswith("a\n...")
    long = brain.chat_text("a" * 5950 + "\n/run " + "x" * 200)
    assert "/run" not in long and long.endswith("\n...")


if __name__ == "__main__":
    tests = [(name, fn) for name, fn in sorted(globals().items()) if name.startswith("test_") and callable(fn)]
    failed = 0
    for name, fn in tests:
        try:
            fn()
            print(f"ok    {name}")
        except Exception:
            failed += 1
            print(f"FAIL  {name}")
            traceback.print_exc()
    print(f"\n{len(tests) - failed} passed, {failed} failed")
    sys.exit(1 if failed else 0)
