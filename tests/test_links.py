"""Tests for item and quest links in Claude's replies: the real addon code
running in Lua 5.1 against the stand-in game client.

    uv run --with lupa python tests/test_links.py
"""

from __future__ import annotations

import json
import sys
import traceback

from test_scripts import Game, brain

# What the client knows: items and quests it has loaded, and ones it has to
# ask the server for. REQUESTS counts how often it was asked.
WORLD = r"""
local function link(id, name) return "|cffffffff|Hitem:" .. id .. "::::|h[" .. name .. "]|h|r" end
LINK = link
LOADED = { [2512] = "Rough Arrow", [6] = "Ring", [70] = "Rabe’s Hood" }
SERVER = { [900] = "Far Sword" }
REQUESTS = 0
C_Item.DoesItemExistByID = function(id) return LOADED[id] ~= nil or SERVER[id] ~= nil end
C_Item.GetItemInfo = function(id)
	if LOADED[id] then return LOADED[id], link(id, LOADED[id]) end
end
C_Item.RequestLoadItemDataByID = function(id) REQUESTS = REQUESTS + 1 end
QUESTS = { [224] = "In Defense", [999] = "Not In Log" }
C_QuestLog.RequestLoadQuestByID = function(id) REQUESTS = REQUESTS + 1 end
BAG = {
	{ itemID = 6, hyperlink = link(6, "Ring of the Bear"), stackCount = 1 },
	{ itemID = 6, hyperlink = link(6, "Ring of the Eagle"), stackCount = 1 },
}
GetInventoryItemLink = function(_, slot) if slot == 1 then return "|cff1eff00|Hitem:50:77:::|h[Enchanted Helm]|h|r" end end
"""


def new_game() -> Game:
    game = Game()
    game.set(WORLD)
    return game


def reply(game: Game, text: str, **fields) -> list[str]:
    """Hands the addon a reply; returns the chat lines that appear at once."""
    before = len(game.chat())
    game.ns.ShowReply(game.lua.table_from({"text": text, **fields}))
    return game.chat()[before:]


def item(game: Game, number: int, name: str) -> str:
    return game.g.LINK(number, name)


def test_items_become_the_games_own_links():
    game = new_game()
    [line] = reply(game, "Buy [item:2512 Rough Arrow], then sell it.")
    assert line.endswith("Buy " + item(game, 2512, "Rough Arrow") + ", then sell it.")
    assert item(game, 2512, "Rough Arrow") in reply(game, "[Item:2512 rough arrow ]")[0]
    assert item(game, 70, "Rabe’s Hood") in reply(game, "[item:70 Rabe's Hood]")[0]


def test_owned_items_keep_their_suffix_and_enchant():
    game = new_game()
    [line] = reply(game, "[item:6 Ring of the Eagle] or [item:6 Ring of the Bear] or [item:6 Ring]")
    assert line.endswith(" or ".join(item(game, 6, n) for n in ("Ring of the Eagle", "Ring of the Bear", "Ring")))
    assert "|Hitem:50:77:::|h[Enchanted Helm]" in reply(game, "[item:50 Enchanted Helm]")[0]


def test_quests_link_whether_or_not_they_are_in_the_log():
    game = new_game()
    [line] = reply(game, "[quest:224 In Defense] before [quest:999 Not In Log]")
    assert line.endswith("|cffffff00|Hquest:224:0|h[In Defense]|h|r before |cffffff00|Hquest:999:0|h[Not In Log]|h|r")


def test_a_wrong_id_shows_only_the_name():
    game = new_game()
    for marker in ("[item:2512 Epic Sword]", "[item:12345 Epic Sword]", "[item:99999999999 Epic Sword]", "[quest:224 Epic Sword]"):
        assert reply(game, f"Get {marker}!")[0].endswith("Get Epic Sword!"), marker
    assert game.g.REQUESTS == 0  # nothing to wait for


def test_replies_cannot_make_any_other_link():
    game = new_game()
    for text in ("|Hitem:2512|h[Rough Arrow]|h", "[item:2512 |Hquest:1|h]", "[spell:133 Fireball]", "[item: Rough Arrow]", "[Rough Arrow]"):
        [line] = reply(game, text)
        assert "|H" not in line.split("|h|r", 1)[1].replace("||", ""), text
    assert reply(game, "[spell:133 Fireball]")[0].endswith("[spell:133 Fireball]")
    game.set("QUESTS[5] = 'Odd |cffff0000Name'")
    assert "[Odd ||cffff0000Name]" in reply(game, "[quest:5 Odd |cffff0000Name]")[0]


def test_script_lines_are_shown_exactly():
    game = new_game()
    lines = reply(game, "Here:\n/run print('[item:2512 Rough Arrow]')")
    assert lines[1].endswith("/run print('[item:2512 Rough Arrow]')")
    lines = reply(game, "Sell [item:2512 Rough Arrow]:\n/run ClaudeChat.SellGreys()")
    assert item(game, 2512, "Rough Arrow") in lines[0] and "[Run: " in lines[-1]


def test_a_reply_waits_for_names_to_load():
    game = new_game()
    assert reply(game, "Seek [item:900 Far Sword].\n/run ClaudeChat.SellGreys()") == []
    game.g.STUB.Advance(0.5)
    before = len(game.chat())
    game.set("LOADED[900] = SERVER[900]")
    game.g.STUB.Advance(0.2)
    shown = game.chat()[before:]
    assert item(game, 900, "Far Sword") in shown[0] and "[Run: " in shown[-1]
    assert game.g.REQUESTS == 1
    game.g.STUB.Advance(5)
    assert len(game.chat()) == before + len(shown)  # once only


def test_the_wait_is_short():
    game = new_game()
    before = len(game.chat())
    reply(game, "[quest:4321 Lost Quest] and [item:900 Far Sword]")
    game.g.STUB.Advance(1.3)
    assert len(game.chat()) == before
    game.g.STUB.Advance(0.4)
    assert game.chat()[before].endswith("Lost Quest and Far Sword")


def test_later_replies_wait_their_turn():
    game = new_game()
    before = len(game.chat())
    reply(game, "one [item:900 Far Sword]")
    assert reply(game, "two") == [] and reply(game, "three", err=True) == []
    game.set("LOADED[900] = SERVER[900]")
    game.g.STUB.Advance(0.2)
    shown = game.chat()[before:]
    assert [word in line for word, line in zip(("one", "two", "three"), shown)] == [True] * 3
    assert reply(game, "four")  # and nothing is held any more


def test_one_bad_reply_does_not_hold_up_the_rest():
    game = new_game()
    game.set("C_Item.GetItemInfo = function() error('broken') end")
    assert reply(game, "[item:2512 Rough Arrow]")[0].endswith("Rough Arrow")
    game = new_game()
    reply(game, "one [item:900 Far Sword]")
    reply(game, "two")
    game.ns.AlertWindow = game.lua.eval("function() COUNT = (COUNT or 0) + 1; if COUNT == 1 then error('boom') end end")
    game.g.STUB.Advance(2)
    assert "Could not show a reply" in game.chat()[-2] and game.chat()[-1].endswith("two")


def test_held_replies_are_shown_before_leaving_or_starting_over():
    for leave in ("STUB.Fire('PLAYER_LOGOUT')", "SlashCmdList.CLAUDECHAT('reset')"):
        game = new_game()
        before = len(game.chat())
        reply(game, "one [item:900 Far Sword]")
        game.set(leave)
        assert game.chat()[before].endswith("one Far Sword"), leave


def test_what_the_player_types_is_never_linked():
    game = new_game()
    game.g.SlashCmdList["CLAUDECHAT"]("what is [item:2512 Rough Arrow]")
    assert any(line.endswith("what is [item:2512 Rough Arrow]") for line in game.chat())


def test_worn_items_carry_their_id():
    game = new_game()
    text, _, _ = game.ns.Snapshot()
    assert json.loads(text["equipment"])["head"].startswith("Enchanted Helm #50")


def test_markers_survive_tidying():
    marker = "[item:2512 Rough Arrow]"
    for written in (marker, f"**{marker}**", f"`{marker}`", marker + "(https://x.test/item=2512)"):
        assert brain.chat_text("Buy " + written) == "Buy " + marker, written
    for cut in range(1, len(marker)):
        assert brain.chat_text("a" * (6000 - cut) + marker) == "a" * (6000 - cut) + "\n..."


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
