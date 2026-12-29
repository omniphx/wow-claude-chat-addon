"""End-to-end tests: the real addon code running in Lua 5.1 against a
stand-in game client, talking to the real bridge code through real files.

    uv run --with lupa --with pillow --with mcp python tests/test_all.py
"""

from __future__ import annotations

import json
import os
import random
import shutil
import sys
import tempfile
import time
import traceback
from pathlib import Path

import lupa.lua51 as lupa
from PIL import Image

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "bridge"))
sys.path.insert(0, str(ROOT / "mcp-server"))
sys.path.insert(0, str(ROOT))

import beacon  # noqa: E402
import brain  # noqa: E402
import bridge  # noqa: E402
import gamestate  # noqa: E402
import install  # noqa: E402
import register  # noqa: E402

ADDON = ROOT / "addon" / "ClaudeChat"
bridge.log = lambda text: None


# The tag that starts every line the addon prints: a chat link, like "[Party]".
TAG = "|cffd97757|Haddon:ClaudeChat:tag|h[Claude]|h|r"


def toc_files() -> list[str]:
    lines = (ADDON / "ClaudeChat.toc").read_text().splitlines()
    return [line.strip() for line in lines if line.strip() and not line.startswith("#")]


class Game:
    """One UI session of the game with the addon loaded."""

    def __init__(self, wow_dir: Path, saved: dict | None = None, screen=(1920, 1080), windows: dict | None = None,
                 game_log=False):
        self.wow_dir = wow_dir
        self.lua = lupa.LuaRuntime(unpack_returned_tuples=True)
        self.lua.execute((ROOT / "tests" / "wowstub.lua").read_text())
        self.lua.execute(f"math.randomseed({random.randrange(1 << 30)})")  # the game seeds it; ids must differ
        self.g = self.lua.globals()
        self.stub = self.g.STUB
        self.stub.screenW, self.stub.screenH = screen
        self.stub.epoch = time.time() - 1000  # the stub's clock starts at 1000
        # Stub widgets answer every unknown field with a function; rawget
        # reads what was actually stored.
        self.raw = self.lua.eval("rawget")
        addons = self.wow_dir / "Interface" / "AddOns"
        for slot in sorted(p.name for p in addons.glob("ClaudeChat_Slot*")):
            self.lua.eval("function(name) table.insert(STUB.addons, name) end")(slot)

        def load_slot(name):
            # Like the game: the file is read from disk when the addon loads,
            # and an addon loads only once per session.
            if self.stub.loaded[name]:
                return True
            self.lua.execute((addons / name / "inbox.lua").read_text())
            self.stub.loaded[name] = True
            return True

        self.stub.LoadSlot = load_slot
        if game_log:
            # Like the game: C_Log.LogMessage adds a line to Logs/General.log.
            logs = self.wow_dir / "Logs"
            logs.mkdir(exist_ok=True)

            def write_log(text):
                with (logs / "General.log").open("a") as handle:
                    handle.write(f"12/26 17:20:27.191  [N][Lua] {text}\n")

            self.stub.WriteLog = write_log
            self.lua.execute("C_Log = { LogMessage = function(text) STUB.WriteLog(text) end }")
        for number, name in (windows or {}).items():  # chat windows the game restored
            self.stub.MakeWindow(number, name)
        if saved is not None:
            self.lua.execute("ClaudeChatDB = " + bridge.lua_value(saved))
        self.ns = self.lua.eval("{}")
        load = self.lua.eval("function(src, name, ns) return assert(loadstring(src, name))('ClaudeChat', ns) end")
        for name in toc_files():
            load((ADDON / name).read_text(), "@" + name, self.ns)
        self.stub.Fire("ADDON_LOADED", "ClaudeChat")
        self.stub.Fire("PLAYER_ENTERING_WORLD")

    def advance(self, seconds: float) -> None:
        self.stub.Advance(seconds)

    def slash(self, text: str) -> None:
        self.g.SlashCmdList["CLAUDECHAT"](text)

    def chat(self) -> list[str]:
        return list(self.stub.chat.values())

    def slots_used(self) -> int:
        return len(list(self.stub.loaded.keys()))

    def saved_variables(self) -> dict:
        """What the game would write to disk at /reload or logout."""
        db = self.g.ClaudeChatDB
        pending = [{"id": p.id, "t": p.t, "char": p.char, "full": p.full} for p in db.pending.values()]
        saved = {"outbox": db.outbox, "pending": pending, "config": dict(db.config.items())}
        if db.windows is not None:
            saved["windows"] = dict(db.windows.items())
            saved["log"] = {char: [list(line.values()) for line in lines.values()] for char, lines in db.log.items()}
        return saved

    def messages(self, frame) -> list[str]:
        stored = self.raw(frame, "messages")
        return list(stored.values()) if stored is not None else []

    def write_saved_variables(self) -> None:
        folder = self.wow_dir / "WTF" / "Account" / "TEST" / "SavedVariables"
        folder.mkdir(parents=True, exist_ok=True)
        (folder / "ClaudeChat.lua").write_text(
            '\nClaudeChatDB = {\n["outbox"] = "%s",\n["pending"] = {\n},\n}\n' % self.saved_variables()["outbox"]
        )

    def beacon_frame(self):
        for frame in self.stub.frames.values():
            if self.raw(frame, "background") is not None:
                return frame
        return None

    def take_screenshot(self, name="WoWScrnShot_122426_123000.jpg", offset=(0, 0), stretch=1.0, interface=True, **save):
        """Draw what the screen shows and save it the way the game would.
        Some games leave the interface, and so the beacon, out."""
        width, height = self.stub.screenW, self.stub.screenH
        rng = random.Random(7)
        scene = Image.frombytes("L", (64, 64), bytes(rng.randrange(256) for _ in range(64 * 64)))
        image = scene.resize((width, height), Image.BICUBIC).convert("RGB")
        frame = self.beacon_frame()
        raw = self.raw
        if interface and frame is not None and frame.shown:
            pixel = raw(frame, "scale") * height / 768 * stretch  # screen pixels per frame unit
            ox, oy = offset

            def box(x, y, w, h):
                return [round(ox + x * pixel), round(oy + y * pixel), round(ox + (x + w) * pixel) - 1, round(oy + (y + h) * pixel) - 1]

            from PIL import ImageDraw

            draw = ImageDraw.Draw(image)
            draw.rectangle(box(0, 0, frame.width, frame.height), fill=(0, 0, 0))
            for region in frame.regions.values():
                if region.shown and raw(region, "width") and raw(region, "color") is not None:
                    point = region.points[1]
                    level = round(region.color[1] * 255)
                    draw.rectangle(box(point[4], -point[5], region.width, region.height), fill=(level,) * 3)
        shots = self.wow_dir / "Screenshots"
        shots.mkdir(exist_ok=True)
        path = shots / name
        image.save(path, **save)
        saved = self.lua.eval("time()")  # the game's clock, which tests move forward
        os.utime(path, (saved, saved))
        return path

    def send_frames(self, **screenshot) -> Path | None:
        """Run the frames in which a beacon is shown and captured."""
        before = self.stub.screenshots
        self.advance(0.1)
        if self.stub.screenshots == before:
            return None
        path = self.take_screenshot(**screenshot)
        self.stub.Fire("SCREENSHOT_SUCCEEDED")
        return path


class FakeClaude:
    name, model, effort = "fake", "test-model", "low"

    def __init__(self, reply="Head north to the dam."):
        self.reply, self.calls = reply, []

    def ask(self, history, content):
        self.calls.append((list(history), content))
        return self.reply


class World:
    """A temporary game folder with the addon installed, plus a bridge."""

    def __init__(self, slots=40, reply="Head north to the dam."):
        self.dir = Path(tempfile.mkdtemp(prefix="claudechat-test-"))
        self.wow = self.dir / "_forever_"
        (self.wow / "Interface").mkdir(parents=True)
        install.install(self.wow / "Interface" / "AddOns", slots)
        self.claude = FakeClaude(reply)
        self.bridge = bridge.Bridge(self.wow, self.dir / "state", self.claude)
        (self.dir / "state").mkdir()
        self.bridge.write_inbox()

    def pump(self) -> None:
        """One pass of the bridge's main loop, answering whatever arrived."""
        self.bridge.scan_logs()
        self.bridge.scan_screenshots()
        self.bridge.scan_screenshots()  # a file is read once its size has settled
        self.bridge.scan_saved_variables()
        while not self.bridge.jobs.empty():
            self.bridge.work(*self.bridge.jobs.get())

    def close(self) -> None:
        shutil.rmtree(self.dir, ignore_errors=True)


def game_state(content: str) -> dict:
    return json.loads(content.split("<game_state>\n")[1].split("\n</game_state>")[0])


# ---------------------------------------------------------------------------


def test_snapshot_reads_the_game():
    world = World()
    game = Game(world.wow)
    sections, hashes, errors = game.ns.Snapshot()
    assert dict(errors.items()) == {}
    state = {name: json.loads(text) for name, text in sections.items()}
    assert state["character"]["name"] == "Thorgrim" and state["character"]["level"] == 23
    assert state["character"]["money"] == "12g 34s 56c"
    assert state["location"]["zone"] == "Loch Modan" and state["location"]["coords"] == "46.1, 13.8"
    assert state["equipment"]["mainHand"] == 'Magician\'s "Staff" #2077 (uncommon, ilvl 24, durability 7%)'
    assert state["bags"]["items"] == ["Light Feather x10", "Rough Arrow x200"] and state["bags"]["freeSlots"] == 9
    assert state["quests"][1] == {"id": 416, "title": "Rat Catching", "level": 15, "zone": "Loch Modan",
                                  "readyToTurnIn": True, "objectives": ["Tunnel Rat Ear: 12/12 (done)"]}
    assert state["skills"] == {"Professions": ["Skinning 96/150", "Leatherworking 80/150"]}
    assert state["talents"] == {"Beast Mastery": {"points": 6, "chosen": ["Talent 1.1 3/5", "Talent 1.2 3/5"]}}
    assert state["spells"] == {"Marksmanship": ["Arcane Shot", "Serpent Sting"]}
    assert state["reputation"] == ["Ironforge: Honored"]
    assert state["status"]["buffs"] == ["Aspect of the Hawk"] and state["status"]["pet"]["happiness"] == "happy"
    assert state["target"] == {"name": "Mottled Boar", "level": 22, "creatureType": "Beast", "attitude": "hostile", "healthPercent": 50}
    assert state["group"]["others"] == [{"name": "Elra", "level": 23, "class": "Priest"}]
    assert state["addons"] == ["Questie"]
    assert set(hashes.keys()) == set(sections.keys())
    game.slash("context")
    assert "character" in game.chat()[-1] and "Total" in game.chat()[-1]
    world.close()


def test_snapshot_survives_secret_values():
    world = World()
    game = Game(world.wow)
    game.stub.inCombat = True
    sections, _, errors = game.ns.Snapshot()
    assert dict(errors.items()) == {}
    state = {name: json.loads(text) for name, text in sections.items()}
    assert "health" not in state["status"] and state["status"]["inCombat"] is True
    assert "name" not in state["target"] and "healthPercent" not in state["target"]
    assert "strength" not in state["stats"] and state["stats"]["armor"] == 912
    world.close()


def test_beacon_survives_screenshot_formats():
    world = World()
    game = Game(world.wow)
    cases = [
        dict(format="JPEG", quality=95),
        dict(format="JPEG", quality=75),
        dict(format="JPEG", quality=50),
        dict(format="TGA"),
        dict(format="PNG"),
        dict(format="JPEG", quality=90, offset=(0, 37)),  # a strip above the UI
        dict(format="JPEG", quality=90, offset=(12, 5)),
        dict(format="PNG", stretch=1.5),  # screenshot larger than the UI's pixels
        dict(format="JPEG", quality=90, stretch=2.0),
    ]
    for index, case in enumerate(cases):
        game.slash(f"message number {index}: wie komme ich nach Eisenschmiede? \u2603")
        save = {k: v for k, v in case.items() if k not in ("offset", "stretch")}
        suffix = {"JPEG": "jpg", "TGA": "tga", "PNG": "png"}[case["format"]]
        path = game.send_frames(name=f"shot{index}.{suffix}", offset=case.get("offset", (0, 0)),
                                stretch=case.get("stretch", 1.0), **save)
        assert path is not None, "no screenshot was requested"
        payload = beacon.decode(path)
        assert payload is not None, f"beacon not found: {case}"
        request = json.loads(payload)
        assert request["text"].startswith(f"message number {index}") and request["text"].endswith("\u2603"), case
        assert request["char"] == "Thorgrim-Dreamscythe" and "character" in request["ctx"]
        assert game.beacon_frame().shown is False, "beacon left on screen"
    assert dict(game.stub.cvars.items())["screenshotQuality"] == "3", "screenshot quality not restored"
    world.close()


def test_small_cells_and_large_payloads():
    world = World()
    game = Game(world.wow, screen=(1280, 720))
    game.slash("cell 2")
    game.slash("x" * 1900)
    path = game.send_frames(name="big.jpg", format="JPEG", quality=95)
    assert json.loads(beacon.decode(path))["text"] == "x" * 1900
    world.close()


def test_ordinary_screenshots_are_left_alone():
    world = World()
    game = Game(world.wow)
    path = game.take_screenshot(name="mine.jpg", format="JPEG", quality=90)
    assert beacon.decode(path) is None
    world.pump()
    assert path.exists(), "the bridge deleted a screenshot that was not a beacon"
    world.close()


def test_damaged_beacon_is_reported():
    world = World()
    game = Game(world.wow)
    game.advance(5)  # the poll after login
    game.slash("hello")
    path = game.send_frames(name="damaged.png", format="PNG")
    image = Image.open(path).convert("RGB")
    frame = game.beacon_frame()
    # Something drawn over part of the grid.
    image.paste((255, 255, 255), (40, 40, int(frame.width) - 10, int(frame.height) - 10))
    image.save(path)
    try:
        beacon.decode(path)
        raise AssertionError("expected BeaconError")
    except beacon.BeaconError:
        pass
    world.pump()
    assert not path.exists() and world.claude.calls == []
    game.advance(3)
    assert any("could not read that message" in line for line in game.chat()), game.chat()
    world.close()


def test_conversation_end_to_end():
    reply = 'Take the **north** road.\nWatch for `troggs` | and "quotes" \\ too.\n\n\n- \u00e9l\u00e9gant'
    world = World(reply=reply)
    game = Game(world.wow)
    game.advance(5)  # the poll after login
    assert game.slots_used() == 1

    game.slash("how do I get to Ironforge?")
    assert game.chat()[-1].endswith("You:|r how do I get to Ironforge?")
    first = game.send_frames()
    first_size = (game.beacon_frame().width, game.beacon_frame().height)
    world.pump()
    assert not first.exists(), "beacon screenshot was not cleaned up"
    game.advance(3)

    lines = game.chat()[-3:]
    assert lines[0] == TAG + " Take the north road.", lines
    assert lines[1] == '   Watch for troggs || and "quotes" \\ too.', lines
    assert lines[2] == "   - \u00e9l\u00e9gant", lines
    history, content = world.claude.calls[0]
    assert history == [] and content.endswith("<player_message>\nhow do I get to Ironforge?\n</player_message>")
    assert game_state(content)["character"]["name"] == "Thorgrim"
    assert game.ns.PendingCount() == 0

    # The second message sends only what changed, and Claude still sees it all.
    game.slash("and after that?")
    game.send_frames(name="second.jpg")
    second_size = (game.beacon_frame().width, game.beacon_frame().height)
    assert second_size[0] * second_size[1] < first_size[0] * first_size[1] / 4, (first_size, second_size)
    world.pump()
    game.advance(3)
    history, content = world.claude.calls[1]
    assert [m["role"] for m in history] == ["user", "assistant"] and history[0]["content"] == "how do I get to Ironforge?"
    state = game_state(content)
    assert state["quests"][0]["title"] == "In Defense of the King's Lands" and "stale_sections" not in state
    assert game.chat()[-3] == TAG + " Take the north road."
    assert game.slots_used() <= 5, game.slots_used()

    # Forgetting the conversation.
    game.slash("reset")
    game.send_frames(name="third.jpg")
    world.pump()
    game.advance(3)
    assert game.chat()[-1] == TAG + " Conversation cleared. Starting fresh."
    assert world.bridge.character("Thorgrim-Dreamscythe")["history"] == []
    world.close()


def test_reload_delivers_when_the_beacon_cannot():
    world = World()
    game = Game(world.wow)
    game.slash("mode reload")
    game.slash("is anyone there?")
    assert game.stub.reloads == 1 and game.stub.screenshots == 0
    game.write_saved_variables()
    saved = game.saved_variables()

    world.pump()
    reloaded = Game(world.wow, saved=saved)
    assert reloaded.ns.PendingCount() == 1
    reloaded.advance(4)
    assert reloaded.chat()[-1] == TAG + " Head north to the dam.", reloaded.chat()
    assert reloaded.ns.PendingCount() == 0

    # The same request arriving again (say, by beacon too) is answered once.
    world.pump()
    reloaded.write_saved_variables()
    world.pump()
    assert len(world.claude.calls) == 1
    world.close()


def test_silent_bridge_is_noticed_without_wasting_slots():
    world = World()
    game = Game(world.wow)
    game.advance(5)
    game.slash("hello?")
    game.send_frames()
    game.advance(60)  # nobody answers
    assert any("No answer from the bridge" in line for line in game.chat()), game.chat()
    assert game.slots_used() <= 7, game.slots_used()
    assert game.ns.PendingCount() == 1  # still queued for a reload
    world.close()


def test_claude_mode_follows_the_enter_key():
    world = World()
    game = Game(world.wow)
    util, stub = game.g.ChatFrameUtil, game.stub
    game_box = game.g.ChatFrame1EditBox
    focused = game.lua.eval("function(w) return STUB.focus == w end")

    game.slash("")  # /claude on its own
    game.advance(0.05)
    box = game.g.ClaudeChatEditBox
    assert box.shown and focused(box)

    stub.Type(box, "where is the trainer?")
    stub.Enter(box)
    assert not box.shown and game.chat()[-1].endswith("where is the trainer?")

    util.OpenChat(None)  # Enter again: the Claude line, not Say
    assert box.shown and focused(box) and not game_box.shown

    stub.Type(box, "/")  # a slash command goes to the game's own box
    assert not box.shown and game_box.shown and game_box.openedWith == "/"

    game_box.ClearFocus(game_box)
    util.OpenChat(None)
    assert box.shown, "still in Claude mode after a slash command"
    stub.Enter(box)  # empty line closes it

    game_box.SetAttribute(game_box, "stickyType", "PARTY")  # the player talked in party chat
    game_box.SetAttribute(game_box, "chatType", "PARTY")
    util.OpenChat(None)
    assert not box.shown and game_box.shown, "Claude mode should end once another channel is used"
    game_box.ClearFocus(game_box)
    util.OpenChat(None)
    assert not box.shown
    world.close()


def test_claude_gets_its_own_chat_window():
    world = World()
    game = Game(world.wow)
    game.advance(5)
    util, main = game.g.ChatFrameUtil, game.g.ChatFrame1

    game.slash("how do I get to Ironforge?")  # before the window exists: main chat
    game.send_frames()
    world.pump()
    game.advance(3)
    assert game.messages(main)[-1].endswith("Head north to the dam.")
    before = len(game.messages(main))

    game.slash("window")
    window = game.g.ChatFrame4
    assert window.shown and window.windowName == "Claude"
    # The conversation so far moves with it.
    assert game.messages(window)[0].endswith("You:|r how do I get to Ironforge?")
    assert game.messages(window)[1].endswith("Head north to the dam.")

    # With Claude's tab in front, Enter is the Claude line, under that window.
    util.OpenChat(None)
    box = game.g.ClaudeChatEditBox
    same = game.lua.eval("function(a, b) return a == b end")
    assert box.shown and same(box.points[1][2], window.editBox)
    game.stub.Type(box, "and then?")
    game.stub.Enter(box)
    assert game.messages(window)[-1].endswith("You:|r and then?")
    assert len(game.messages(main)) == before, "conversation leaked into the main chat window"

    # Another tab in front: Enter is normal chat, and the reply flashes Claude's tab.
    game.g.FCF_SelectDockFrame(main)
    util.OpenChat(None)
    assert not box.shown and game.g.ChatFrame1EditBox.shown
    game.g.ChatFrame1EditBox.ClearFocus(game.g.ChatFrame1EditBox)
    game.send_frames(name="w2.jpg")
    world.pump()
    game.advance(3)
    assert game.messages(window)[-1].endswith("Head north to the dam.") and game.raw(window, "flashing") is True
    assert len(game.messages(main)) == before

    # /claude brings the tab forward.
    game.slash("")
    game.advance(0.05)
    assert window.shown and box.shown

    # After a /reload the game restores the window, empty; the addon refills it.
    reloaded = Game(world.wow, saved=game.saved_variables(), windows={4: "Claude"})
    reloaded.advance(2)
    restored = reloaded.messages(reloaded.g.ChatFrame4)
    assert len(restored) == 4 and restored[0].endswith("You:|r how do I get to Ironforge?"), restored

    # A window the player closed, whose number the game reused, is not ours.
    other = Game(world.wow, saved=game.saved_variables(), windows={4: "Loot"})
    other.advance(2)
    other.slash("status")
    assert other.messages(other.g.ChatFrame4) == [] and "mode instant" in other.messages(other.g.ChatFrame1)[-2]

    game.slash("window off")
    assert "Claude is back in the main chat window." in game.messages(main)[-1]
    game.slash("status")  # two lines: the connection, and sharing
    assert len(game.messages(main)) == before + 3
    world.close()


def test_claude_tag_moves_the_conversation_to_a_new_window():
    world = World()
    game = Game(world.wow)
    game.advance(5)
    main = game.g.ChatFrame1
    game.slash("how do I get to Ironforge?")
    line = game.messages(main)[-1]
    assert line.startswith(TAG + " "), line

    # Right-click, as on the game's own "[Party]": Move to New Window.
    assert game.stub.ClickLink(main, line, "RightButton")
    menu = game.stub.menu
    assert menu.title == "Claude" and len(menu["items"]) == 1
    assert menu["items"][1].text == "Move to New Window" and menu["items"][1].enabled
    menu["items"][1].Click()
    window = game.g.ChatFrame4
    assert window.shown and window.windowName == "Claude"
    assert game.messages(window)[0].endswith("You:|r how do I get to Ironforge?")

    # With the window open the same menu offers the way back.
    game.stub.ClickLink(window, game.messages(window)[0], "RightButton")
    menu = game.stub.menu
    assert menu["items"][1].text == "Move Back to Main Chat"
    menu["items"][1].Click()
    assert game.raw(game.stub.windows, 4) is None
    assert "Claude is back in the main chat window." in game.messages(main)[-1]

    # No chat window free: the entry is there but greyed out.
    game.stub.noFreeWindows = True
    game.stub.ClickLink(main, line, "RightButton")
    item = game.stub.menu["items"][1]
    assert item.text == "Move to New Window" and not item.enabled
    item.Click()
    assert game.raw(game.stub.windows, 4) is None
    game.stub.noFreeWindows = False

    # Left-click opens the Claude line, as clicking "[Party]" opens /p.
    assert game.g.ClaudeChatEditBox is None
    game.stub.ClickLink(main, line, "LeftButton")
    game.advance(0.05)
    assert game.g.ClaudeChatEditBox.shown
    world.close()


def test_game_log_carries_messages_without_screenshots():
    world = World()
    game = Game(world.wow, game_log=True)
    world.pump()  # the bridge sees the addon's hello in the log
    assert world.bridge.state["chan"]["log"] == 1
    game.advance(5)  # the poll after loading tells the addon
    assert game.ns.bridge.chan.log == 1

    used = game.slots_used()
    game.slash("where should I quest next? \u00e9\u4e16")
    assert game.send_frames() is None, "no screenshot is taken once the log is known to work"
    world.pump()
    asked = world.claude.calls[-1][1]
    assert "\nwhere should I quest next? \u00e9\u4e16\n</player_message>" in asked
    assert game_state(asked)["character"]["name"]  # the full snapshot went through the log
    game.advance(4)
    assert any("Head north to the dam." in line for line in game.chat())
    assert game.slots_used() - used == 1, "a reply costs one inbox slot"
    assert world.bridge.state["chan"] == {"log": 2, "instant": 0, "shotFail": 0}

    # With the bridge gone the addon says so after a single look, and the
    # message is picked up from the log when the bridge returns.
    world.bridge.state["chan"]["log"] = 0
    game.slash("second question")
    assert game.send_frames() is None
    game.advance(8)
    assert any("No answer from the bridge" in line for line in game.chat())
    game.slash("third question")
    game.advance(8)
    assert game.stub.screenshots == 1, "an unproven log is backed up by a screenshot"
    world.pump()
    assert [content.split("\n")[-2] for _, content in world.claude.calls[-2:]] == ["second question", "third question"]
    world.close()


def test_screenshots_stop_where_they_leave_out_the_interface():
    world = World()
    game = Game(world.wow)
    game.advance(5)
    game.slash("first")
    assert game.send_frames(interface=False) is not None
    world.pump()
    assert world.claude.calls == [] and world.bridge.state["chan"]["shotFail"] == 0
    game.advance(20)
    assert any("No answer from the bridge" in line for line in game.chat())

    # /reload delivers it, and shows the screenshot to have been useless.
    game.write_saved_variables()
    world.pump()
    assert len(world.claude.calls) == 1 and world.bridge.state["chan"]["shotFail"] == 1
    assert (world.wow / "Screenshots" / "WoWScrnShot_122426_123000.jpg").exists(), "left for the player to deal with"
    game = Game(world.wow, saved=game.saved_variables())
    game.advance(5)
    assert any("Head north to the dam." in line for line in game.chat())
    game.slash("second")
    assert game.send_frames() is None, "no more screenshots"
    assert any("cannot send instantly" in line for line in game.chat())
    world.close()


def test_inbox_addons_fold_away_in_the_addon_list():
    world = World(slots=3)
    addons = world.wow / "Interface" / "AddOns"
    for number in (1, 2, 3):
        toc = (addons / f"ClaudeChat_Slot{number:03d}" / f"ClaudeChat_Slot{number:03d}.toc").read_text()
        assert "## Group: ClaudeChat_Slot001\n" in toc and f"## Category: {install.SLOT_CATEGORY}\n" in toc
    # The addon list loads after us: fold once it has read its saved states.
    game = Game(world.wow)
    assert game.g.ClaudeChatDB.folded is None
    game.lua.execute("g_addonCategoriesCollapsed = { Chat = true }")
    game.stub.Fire("ADDON_LOADED", "Blizzard_AddOnList")
    folds = game.g.g_addonCategoriesCollapsed
    assert folds[install.SLOT_CATEGORY] is True and folds["Chat"] is True
    # Folded once only: if the player opens it again, it stays open.
    folds[install.SLOT_CATEGORY] = None
    game.stub.Fire("ADDON_LOADED", "Blizzard_AddOnList")
    game.stub.Fire("PLAYER_ENTERING_WORLD")
    assert folds[install.SLOT_CATEGORY] is None
    world.close()


def test_lua_strings_cannot_be_broken_out_of():
    lua = lupa.LuaRuntime()
    for text in ['plain', 'quote " backslash \\ newline \n tab \t', ']] -- \0 \\" os.exit()', "\u00fcml\u00e4ut \u2603 \U0001f600", "\\0101", ""]:
        value = lua.eval(bridge.lua_string(text))
        if isinstance(value, bytes):
            value = value.decode("utf-8")
        assert value == text, (text, value)
    table = lua.eval(bridge.lua_value({"a": [1, 2.5, True, None, "x"], 'k"]': {"n": None, "m": False}}))
    assert list(table["a"].values()) == [1, 2.5, True, "x"] and table['k"]']["m"] is False


def test_replies_are_tidied_for_chat():
    assert brain.chat_text("## Route\n**Go** to `Ironforge`.\n* first\n* second\n\n\n\n[map](https://x.test/m)") == \
        "Route\nGo to Ironforge.\n- first\n- second\n\nmap (https://x.test/m)"
    assert brain.chat_text("2 * 3 = 6 and a_b_c stay") == "2 * 3 = 6 and a_b_c stay"
    # A closing list of sources is dropped; the answer and anything that is not such a list stay.
    assert brain.chat_text("It drops in Uldaman.\n\nSources:\n- [Wowhead](https://x.test/a)\n- https://x.test/b\n") == \
        "It drops in Uldaman."
    assert brain.chat_text("Yes.\n\n**Sources:**\n* [a](https://x.test/a)") == "Yes."
    assert brain.chat_text("Sources: the vendor in Booty Bay sells it.") == "Sources: the vendor in Booty Bay sells it."
    assert brain.chat_text("Two sources:\n- the vendor\n- the auction house") == "Two sources:\n- the vendor\n- the auction house"


def test_stale_requests_are_not_answered():
    world = World()
    world.bridge.receive({"id": "old", "char": "A-B", "t": 1000, "kind": "msg", "text": "hi", "hashes": {}, "ctx": {}}, "reload")
    assert world.bridge.jobs.empty()
    world.close()


def log_lines(world, filler: bool = False) -> list[str]:
    lines = (world.wow / "Logs" / "General.log").read_text().splitlines()
    return [line for line in lines if filler or " pad " not in line]


def test_game_state_is_shared_through_the_game_log():
    world = World()
    game = Game(world.wow, game_log=True)
    state = gamestate.GameState(world.wow)
    state.refresh()
    assert state.freshness()["state"] == "no_data"

    game.advance(4)  # the first pass comes a few seconds after the interface loads
    state.refresh()
    assert set(state.sections) == set(gamestate.SECTIONS)
    assert state.get("character")["name"] == "Thorgrim" and state.get("bags")["freeSlots"] == 9
    assert state.freshness(game.g.time())["state"] == "live" and state.every == 10
    game.slash("status")
    assert "Sharing game info with Claude apps on this computer: on, refreshed every 10s" in game.chat()[-1]

    # The game holds log lines back until 48 KB have gathered, so what was written is followed by
    # enough filler to push it into the file.
    everything = log_lines(world, filler=True)
    last_beat = max(i for i, line in enumerate(everything) if " beat " in line)
    assert sum(len(line) + 1 for line in everything[last_beat + 1:]) > 49152

    # While nothing changes, passes write nothing; once a minute a line says the game is still there.
    before = len(log_lines(world))
    game.advance(40)
    assert len(log_lines(world)) == before
    assert state.freshness(game.g.time())["state"] == "live"
    game.advance(30)
    added = log_lines(world)[before:]
    assert len(added) == 1 and " beat " in added[0]

    # A change arrives with the next pass, and only its section is written.
    before = len(log_lines(world))
    game.lua.execute('function GetRealZoneText() return "Wetlands" end')
    game.advance(10)
    state.refresh()
    assert state.get("location")["zone"] == "Wetlands"
    added = log_lines(world)[before:]
    assert " beat " in added[-1] and all(" snap " in line and " location " in line for line in added[:-1])

    # Something that no longer applies is taken away.
    game.lua.execute('local was = UnitExists; function UnitExists(unit) return unit ~= "target" and was(unit) end')
    game.advance(10)
    state.refresh()
    assert state.get("target") is None and state.get("group") is not None

    # The game hides values in combat, so the slower sections wait for it to end.
    game.stub.inCombat = True
    game.lua.execute("function GetMoney() return 999999 end")
    game.stub.Fire("PLAYER_MONEY")
    game.advance(40)
    state.refresh()
    assert state.get("status")["inCombat"] is True
    assert state.get("character")["money"] == "12g 34s 56c" and state.get("stats")["strength"] == 46
    game.stub.inCombat = False
    game.stub.Fire("PLAYER_REGEN_ENABLED")
    game.advance(10)
    state.refresh()
    assert state.get("character")["money"] == "99g 99s 99c" and "inCombat" not in state.get("status")

    # Turned off in the game: said once, then nothing more is written.
    game.slash("share off")
    state.refresh()
    assert state.freshness(game.g.time())["state"] == "sharing_off"
    before = len(log_lines(world))
    game.advance(40)
    assert len(log_lines(world)) == before
    game.slash("share 5")
    state.refresh()
    assert state.freshness(game.g.time())["state"] == "live" and state.every == 5
    assert state.freshness(game.g.time() + 600)["state"] == "stale"

    game.stub.Fire("PLAYER_LOGOUT")
    state.refresh()
    assert state.freshness(game.g.time())["state"] == "logged_out"
    assert state.get("character")["name"] == "Thorgrim", "the last snapshot stays readable"

    # A reload is a new session: what the old one said is dropped.
    game = Game(world.wow, saved=game.saved_variables(), game_log=True)
    game.lua.execute("function IsInGroup() return false end")
    game.advance(4)
    state.refresh()
    assert state.freshness(game.g.time())["state"] == "live" and state.every == 5
    assert state.get("group") is None and state.get("target")["name"] == "Mottled Boar"
    assert state.get("location")["zone"] == "Loch Modan"

    # The game starts its log afresh when it launches.
    (world.wow / "Logs" / "General.log").write_text("")
    state.refresh()
    assert state.freshness()["state"] == "no_data"
    world.close()


def test_chat_messages_fill_in_when_nothing_is_shared():
    world = World()
    game = Game(world.wow, saved={"config": {"share": False}}, game_log=True)
    game.advance(5)
    state = gamestate.GameState(world.wow)
    state.refresh()
    assert state.freshness()["state"] == "no_data"
    game.slash("where should I go?")
    state.refresh()
    assert state.freshness(game.g.time())["state"] == "from_chat_message"
    assert state.get("character")["name"] == "Thorgrim" and state.get("quests")[1]["title"] == "Rat Catching"

    # Sharing takes over as soon as it starts.
    game.slash("share on")
    state.refresh()
    assert state.freshness(game.g.time())["state"] == "live" and all(s.live for s in state.sections.values())
    world.close()


def test_snapshot_can_be_searched_and_summarized():
    world = World()
    game = Game(world.wow, game_log=True)
    game.advance(4)
    state = gamestate.GameState(world.wow)
    state.refresh()
    assert gamestate.search(state, "rough ARROW")["matches"] == [{"in": "bags.items", "match": "Rough Arrow x200"}]
    assert gamestate.search(state, "skinning")["matches"] == [{"in": "skills.Professions", "match": "Skinning 96/150"}]
    quest = gamestate.search(state, "tunnel rat")["matches"]
    assert [m["in"] for m in quest] == ["quests"] and quest[0]["match"]["title"] == "Rat Catching"
    assert gamestate.search(state, "hearthstone thelsamar")["matches"] == [{"in": "character", "match": {"hearthstone": "Thelsamar"}}]
    assert gamestate.search(state, "no such thing")["matches"] == []
    assert "note" in gamestate.search(state, "a", limit=3)

    bags = state.get("bags")
    assert gamestate.summarize("bags", bags) == f"9 of {bags['totalSlots']} slots free, 2 kinds of item"
    assert gamestate.summarize("quests", state.get("quests")).endswith("ready to turn in")
    assert gamestate.summarize("skills", state.get("skills")) == "by Professions"
    assert gamestate.summarize("talents", {"chosen": ["Frenzy 3/5", "Ferocity 5/5"]}) == "2 talents chosen"
    assert gamestate.summarize("talents", state.get("talents")) == "by Beast Mastery"
    world.close()


def test_mcp_server_answers_claude_apps():
    try:
        from mcp import Client, StdioServerParameters
    except ImportError:
        print("      (skipped: needs the mcp package; add --with mcp)")
        return
    import asyncio

    world = World()
    game = Game(world.wow, game_log=True)
    game.advance(4)

    async def ask():
        server = StdioServerParameters(
            command=sys.executable, args=[str(ROOT / "mcp-server" / "server.py"), "--wow-dir", str(world.wow)])
        async with Client(server) as client:
            tools = {tool.name: tool for tool in (await client.list_tools()).tools}
            assert set(tools) == {"wow_overview", "wow_details", "wow_search"}
            assert all(tool.annotations.read_only_hint for tool in tools.values())
            assert "wow_overview" in client.instructions

            async def call(name, **arguments):
                result = await client.call_tool(name, arguments)
                assert not result.is_error, result.content
                return json.loads(result.content[0].text)

            overview = await call("wow_overview")
            assert overview["freshness"]["state"] == "live"
            assert overview["character"]["name"] == "Thorgrim" and overview["target"]["name"] == "Mottled Boar"
            assert "Forever" in overview["game"] and "bags" in overview["moreWithWowDetails"]
            assert "bags" not in overview

            details = await call("wow_details", sections=["bags", "Quests", "mail"])
            assert details["bags"]["items"] == ["Light Feather x10", "Rough Arrow x200"]
            assert details["quests"][1]["title"] == "Rat Catching" and details["unknownSections"]["asked"] == ["mail"]
            everything = await call("wow_details", sections=["all"])
            assert set(gamestate.SECTIONS) <= set(everything)

            # The server follows the game while it runs.
            game.lua.execute('function GetRealZoneText() return "Wetlands" end')
            game.advance(10)
            assert (await call("wow_overview"))["location"]["zone"] == "Wetlands"
            found = await call("wow_search", query="light feather")
            assert found["matches"] == [{"in": "bags.items", "match": "Light Feather x10"}]

    asyncio.run(ask())
    world.close()


def test_registering_with_the_desktop_app_keeps_what_is_there():
    folder = Path(tempfile.mkdtemp(prefix="claudechat-test-"))
    config = folder / "claude_desktop_config.json"
    original = json.dumps({"mcpServers": {"postgres": {"command": "pg"}}, "theme": "dark"})
    config.write_text(original)
    entry = {"command": "/venv/python", "args": ["/repo/mcp-server/server.py"]}
    assert register.set_desktop_entry(config, entry)
    assert json.loads(config.read_text()) == {"mcpServers": {"postgres": {"command": "pg"}, "wow": entry}, "theme": "dark"}
    assert (folder / "claude_desktop_config.json.before-claudechat").read_text() == original
    assert not register.set_desktop_entry(config, entry), "nothing to change the second time"
    assert register.set_desktop_entry(config, None)
    assert json.loads(config.read_text()) == {"mcpServers": {"postgres": {"command": "pg"}}, "theme": "dark"}
    assert not register.set_desktop_entry(config, None)

    fresh = folder / "new" / "claude_desktop_config.json"  # no config file yet
    assert register.set_desktop_entry(fresh, entry) and json.loads(fresh.read_text()) == {"mcpServers": {"wow": entry}}
    shutil.rmtree(folder, ignore_errors=True)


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
