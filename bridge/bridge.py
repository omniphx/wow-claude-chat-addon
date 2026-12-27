#!/usr/bin/env python3
"""ClaudeChat bridge: carries messages between the game and Claude.

Run it while you play. It follows the game's log for messages written by
the addon (and, as fallbacks, the Screenshots folder for beacons the addon
draws and the addon's saved variables, written on /reload), asks Claude, and
writes the replies where the addon can load them.
"""

from __future__ import annotations

import argparse
import base64
import json
import os
import queue
import re
import shutil
import sys
import statistics
import threading
import time
import zlib
from pathlib import Path

import beacon
import brain

HERE = Path(__file__).resolve().parent
PROTO = 1
TICK = 0.2  # seconds between looks at the game's folders
MAX_AGE = 900  # seconds; older requests are stale and are not answered
KEEP_REPLIES = 20
KEEP_ACKS = 60
HISTORY_MESSAGES = 40  # how much of the conversation Claude is shown
IMAGE_TYPES = {".jpg", ".jpeg", ".tga", ".png"}
OUTBOX = re.compile(rb'\["outbox"\]\s*=\s*"([0-9a-f]*)"')
LOG_TAG = b"ClaudeChat1 "  # starts every line the addon writes to the game's log
LOG_BACKLOG = 1 << 20  # bytes of existing log read at startup
PART_TIMEOUT = 20  # seconds before an incomplete logged message is dropped
PROMPT = 6  # seconds; a message that arrives this soon came through instantly
SHOT_WINDOW = (-2, 6)  # seconds around a request in which its screenshot is saved
KEEP_TIMINGS = 9


def log(text: str) -> None:
    print(time.strftime("%H:%M:%S"), text, flush=True)


# ---------------------------------------------------------------------------
# Writing Lua
# ---------------------------------------------------------------------------


def lua_string(text: str) -> str:
    """A Lua string literal. Everything outside plain printable ASCII is
    written as a \\ddd escape, so no input can end the string early."""
    out = ['"']
    for byte in text.encode("utf-8"):
        if 32 <= byte < 127 and byte not in (34, 92):
            out.append(chr(byte))
        else:
            out.append("\\%03d" % byte)
    out.append('"')
    return "".join(out)


def lua_value(value) -> str:
    if value is None:
        return "nil"
    if isinstance(value, bool):
        return "true" if value else "false"
    if isinstance(value, (int, float)):
        return repr(value)
    if isinstance(value, str):
        return lua_string(value)
    if isinstance(value, (list, tuple)):
        return "{" + ",".join(lua_value(v) for v in value) + "}"
    if isinstance(value, dict):
        return "{" + ",".join(f"[{lua_string(str(k))}]={lua_value(v)}" for k, v in value.items() if v is not None) + "}"
    raise TypeError(f"cannot write {type(value).__name__} as Lua")


def request_time(rid: str) -> float | None:
    """Request ids start with the time they were made, in hex."""
    try:
        return float(int(rid.split("-")[0], 16))
    except ValueError:
        return None


def write_atomic(path: Path, text: str) -> None:
    temp = path.with_name(path.name + ".tmp")
    temp.write_text(text, encoding="utf-8")
    os.replace(temp, path)


# ---------------------------------------------------------------------------
# The bridge
# ---------------------------------------------------------------------------


class Bridge:
    def __init__(self, wow_dir: Path, state_dir: Path, backend):
        self.wow_dir = wow_dir
        self.addons_dir = wow_dir / "Interface" / "AddOns"
        self.shots_dir = wow_dir / "Screenshots"
        self.logs_dir = wow_dir / "Logs"
        self.state_dir = state_dir
        self.state_file = state_dir / "state.json"
        self.backend = backend
        self.lock = threading.RLock()
        self.jobs: queue.Queue = queue.Queue()
        self.shot_sizes: dict[str, int] = {}
        self.shots_done: set[str] = set()
        self.saved_mtimes: dict[Path, float] = {}
        self.plain_shots: dict[str, float] = {}  # screenshots without a beacon, and when they were saved
        self.log_offsets: dict[Path, int] = {}
        self.log_tails: dict[Path, bytes] = {}
        self.parts: dict[str, dict] = {}  # logged messages still arriving
        self.running = False
        self.state = {"chars": {}, "handled": {}, "replies": [], "err": None, "errAt": None}
        if self.state_file.exists():
            try:
                self.state.update(json.loads(self.state_file.read_text(encoding="utf-8")))
            except (OSError, json.JSONDecodeError) as error:
                log(f"Starting with fresh state ({error}).")
        # Requests received promptly by each channel, and screenshots that
        # came out without their beacon. The addon picks its channel by these.
        chan = self.state.setdefault("chan", {})
        for name in ("log", "instant", "shotFail"):
            chan.setdefault(name, 0)
        self.state.setdefault("timings", [])  # seconds recent replies took

    # -- state -------------------------------------------------------------

    def save(self) -> None:
        with self.lock:
            cutoff = time.time() - 86400
            self.state["handled"] = {k: t for k, t in self.state["handled"].items() if t > cutoff}
            write_atomic(self.state_file, json.dumps(self.state, ensure_ascii=False))

    def character(self, name: str) -> dict:
        return self.state["chars"].setdefault(name, {"ctx": {}, "hashes": {}, "history": []})

    # -- inbound to the game ------------------------------------------------

    def slot_dirs(self) -> list[Path]:
        return sorted(p for p in self.addons_dir.glob("ClaudeChat_Slot*") if p.is_dir())

    def write_inbox(self) -> None:
        """Put the current state into every slot. The addon reads whichever
        slot it loads next."""
        with self.lock:
            recent = sorted(self.state["handled"].items(), key=lambda item: item[1])[-KEEP_ACKS:]
            inbox = {
                "proto": PROTO,
                "time": int(time.time()),
                "acks": {rid: True for rid, _ in recent},
                "replies": self.state["replies"][-KEEP_REPLIES:],
                "ctx": {name: char["hashes"] for name, char in self.state["chars"].items()},
                "chan": dict(self.state["chan"]),
                "eta": round(statistics.median(self.state["timings"]), 1) if self.state["timings"] else None,
                "err": self.state.get("err"),
                "errAt": self.state.get("errAt"),
            }
            text = "-- Written by the ClaudeChat bridge. Do not edit.\nClaudeChat_Inbox = " + lua_value(inbox) + "\n"
            for slot in self.slot_dirs():
                try:
                    write_atomic(slot / "inbox.lua", text)
                except OSError as error:
                    log(f"Could not write {slot.name}: {error}")

    # -- requests -------------------------------------------------------------

    def receive(self, request: dict, source: str) -> None:
        rid, char_name = request.get("id"), request.get("char")
        if not isinstance(rid, str) or not isinstance(char_name, str):
            return
        with self.lock:
            if rid in self.state["handled"]:
                return
            self.state["handled"][rid] = time.time()
            age = time.time() - float(request.get("t") or 0)
            if age > MAX_AGE:
                self.save()
                return
            if source in ("log", "instant") and abs(age) <= PROMPT:
                self.state["chan"][source] += 1

            # Sections the addon left out are ones it believes we hold.
            char = self.character(char_name)
            sent, hashes = request.get("ctx") or {}, request.get("hashes") or {}
            ctx, kept, stale = {}, {}, []
            for name, digest in hashes.items():
                if name in sent:
                    ctx[name], kept[name] = sent[name], digest
                elif name in char["ctx"]:
                    ctx[name] = char["ctx"][name]
                    if char["hashes"].get(name) == digest:
                        kept[name] = digest
                    else:
                        # Ours is an older version. Keeping its old hash
                        # makes the addon send the section next time.
                        kept[name] = char["hashes"].get(name)
                        stale.append(name)
            char["ctx"], char["hashes"] = ctx, {k: v for k, v in kept.items() if v}
            self.save()
        if source != "instant":
            self.note_lost_beacons()
        self.write_inbox()  # acknowledges receipt
        log(f"<- {char_name} ({source}): {request.get('text') or request.get('kind')}")
        self.jobs.put((request, stale))

    def worker(self) -> None:
        while True:
            self.work(*self.jobs.get())

    def work(self, request: dict, stale: list[str]) -> None:
        """Answer one request and publish the reply."""
        started = time.time()
        reply = {"id": request["id"], "t": int(started)}
        try:
            reply["text"] = self.answer(request, stale)
        except brain.BrainError as error:
            reply.update(text=str(error), err=True)
        except Exception as error:  # keep serving the next message
            reply.update(text=f"The bridge hit an unexpected error: {error}", err=True)
        with self.lock:
            self.state["replies"] = (self.state["replies"] + [reply])[-KEEP_REPLIES:]
            if not reply.get("err") and request.get("kind") != "reset":
                self.state["timings"] = (self.state["timings"] + [round(time.time() - started, 1)])[-KEEP_TIMINGS:]
            self.save()
        self.write_inbox()
        log(f"-> {request.get('char')} ({time.time() - started:.1f}s): {reply['text'][:120]!r}")

    def answer(self, request: dict, stale: list[str]) -> str:
        with self.lock:
            char = self.character(request["char"])
            history = list(char["history"])
            game_state = dict(char["ctx"])
        if request.get("kind") == "reset":
            with self.lock:
                char["history"] = []
            return "Conversation cleared. Starting fresh."

        text = str(request.get("text") or "").strip()
        reply = brain.chat_text(self.backend.ask(history, brain.user_content(game_state, stale, text)))
        with self.lock:
            # Earlier turns are kept as plain text; only the newest message
            # carries a snapshot of the game.
            char["history"] = (char["history"] + [
                {"role": "user", "content": text},
                {"role": "assistant", "content": reply},
            ])[-HISTORY_MESSAGES:]
        return reply

    # -- outbound from the game -----------------------------------------------

    def scan_logs(self) -> None:
        """Read what the game has added to its log files since last time."""
        if not self.logs_dir.is_dir():
            return
        for path in self.logs_dir.glob("*.log"):
            try:
                size = path.stat().st_size
            except OSError:
                continue
            offset = self.log_offsets.get(path)
            if offset is None:
                # At startup, look back a little: a message sent just before
                # the bridge started still gets its answer.
                offset = 0 if self.running else max(0, size - LOG_BACKLOG)
            if size < offset:  # the game starts its logs afresh at launch
                offset = 0
                self.log_tails.pop(path, None)
            self.log_offsets[path] = offset
            if size == offset:
                continue
            try:
                with path.open("rb") as handle:
                    handle.seek(offset)
                    data = handle.read(size - offset)
            except OSError:
                continue
            self.log_offsets[path] = offset + len(data)
            lines = (self.log_tails.pop(path, b"") + data).split(b"\n")
            if lines[-1]:
                self.log_tails[path] = lines[-1][-65536:]  # a line still being written
            for line in lines[:-1]:
                at = line.find(LOG_TAG)
                if at >= 0:
                    self.read_log_line(line[at + len(LOG_TAG):].decode("ascii", errors="replace").split())

        for rid, entry in list(self.parts.items()):
            if time.time() - entry["at"] > PART_TIMEOUT:
                del self.parts[rid]
                log(f"Dropped a message from the game log: only {len(entry['chunks'])} of {entry['total']} lines arrived.")

    def read_log_line(self, fields: list[str]) -> None:
        try:
            if fields[0] == "hello":
                # Written by the addon as the UI loads. Seeing it straight
                # away shows that the log reaches us without delay.
                if abs(time.time() - float(fields[1])) <= PROMPT:
                    with self.lock:
                        first = not self.state["chan"]["log"]
                        self.state["chan"]["log"] += 1
                        self.save()
                    self.write_inbox()
                    if first:
                        log("The game log reaches the bridge: messages will be sent through it.")
                return
            if fields[0] != "part":
                return
            rid, number, total, checksum, data = fields[1], int(fields[2]), int(fields[3]), int(fields[4]), fields[5]
            if rid in self.state["handled"]:
                return
            entry = self.parts.setdefault(rid, {"total": total, "sum": checksum, "chunks": {}, "at": time.time()})
            entry["chunks"][number] = data
            if len(entry["chunks"]) < entry["total"]:
                return
            del self.parts[rid]
            text = "".join(entry["chunks"][n] for n in range(1, entry["total"] + 1))
            payload = base64.urlsafe_b64decode(text + "=" * (-len(text) % 4))
            if zlib.adler32(payload) != entry["sum"]:
                log("A message in the game log arrived damaged; /reload in game will deliver it.")
                return
            request = json.loads(payload.decode("utf-8", errors="replace"))
        except (IndexError, KeyError, ValueError) as error:
            log(f"Could not read a ClaudeChat line in the game log: {error}")
            return
        if isinstance(request, dict):
            self.receive(request, "log")

    def note_lost_beacons(self) -> bool:
        """A screenshot saved as a request was made, yet holding no beacon,
        means this game leaves the interface out of its screenshots. The
        addon stops taking them once told. True when this is news."""
        with self.lock:
            if self.state["chan"]["shotFail"] or not self.plain_shots:
                return False
            times = [t for t in map(request_time, self.state["handled"]) if t]
            lost = [name for name, saved in self.plain_shots.items()
                    if any(SHOT_WINDOW[0] <= saved - t <= SHOT_WINDOW[1] for t in times)]
            if not lost:
                return False
            self.state["chan"]["shotFail"] = len(lost)
            self.save()
        log(f"This game's screenshots leave out the interface, so they cannot carry messages; the addon will stop "
            f"taking them. Left behind in {self.shots_dir}: {', '.join(sorted(lost))}")
        return True

    def remember_plain_shot(self, path: Path) -> None:
        try:
            self.plain_shots[path.name] = path.stat().st_mtime
        except OSError:
            pass

    def scan_screenshots(self) -> None:
        if not self.shots_dir.is_dir():
            return
        for path in self.shots_dir.iterdir():
            if path.name in self.shots_done or path.suffix.lower() not in IMAGE_TYPES:
                continue
            try:
                size = path.stat().st_size
            except OSError:
                continue
            # Wait until the game has finished writing the file.
            if size == 0 or self.shot_sizes.get(path.name) != size:
                self.shot_sizes[path.name] = size
                continue
            self.shots_done.add(path.name)
            self.shot_sizes.pop(path.name, None)
            self.read_screenshot(path)

    def read_screenshot(self, path: Path) -> None:
        try:
            payload = beacon.decode(path)
        except beacon.BeaconError as error:
            log(f"Unreadable beacon in {path.name}: {error}")
            failed = self.state_dir / "failed-beacons"
            failed.mkdir(exist_ok=True)
            for old in sorted(failed.iterdir())[:-4]:
                old.unlink(missing_ok=True)
            shutil.move(str(path), failed / path.name)
            with self.lock:
                self.state["err"], self.state["errAt"] = str(error), int(time.time())
                self.save()
            self.write_inbox()
            return
        except Exception as error:  # not an image we can open; leave it alone
            log(f"Skipping {path.name}: {error}")
            return
        if payload is None:
            # An ordinary screenshot; not ours to touch.
            self.remember_plain_shot(path)
            if self.note_lost_beacons():
                self.write_inbox()
            return
        path.unlink(missing_ok=True)
        try:
            request = json.loads(payload.decode("utf-8", errors="replace"))
        except json.JSONDecodeError as error:
            log(f"Beacon held invalid JSON: {error}")
            return
        self.receive(request, "instant")

    def scan_saved_variables(self) -> None:
        for path in self.wow_dir.glob("WTF/Account/*/SavedVariables/ClaudeChat.lua"):
            try:
                mtime = path.stat().st_mtime
                if self.saved_mtimes.get(path) == mtime:
                    continue
                data = path.read_bytes()
            except OSError:
                continue
            self.saved_mtimes[path] = mtime
            match = OUTBOX.search(data)
            if not match:
                continue
            try:
                requests = json.loads(bytes.fromhex(match.group(1).decode()).decode("utf-8", errors="replace"))
            except ValueError as error:
                log(f"Could not read the outbox in {path.name}: {error}")
                continue
            for request in requests:
                if isinstance(request, dict):
                    self.receive(request, "reload")

    # -- main loop ----------------------------------------------------------

    def run(self) -> None:
        slots = self.slot_dirs()
        if not slots:
            sys.exit(f"No ClaudeChat_Slot addons in {self.addons_dir}. Run install.py first.")
        # Screenshots already on disk are not read again.
        if self.shots_dir.is_dir():
            for path in self.shots_dir.iterdir():
                self.shots_done.add(path.name)
                if path.suffix.lower() in IMAGE_TYPES:
                    self.remember_plain_shot(path)
        self.note_lost_beacons()
        self.scan_logs()
        self.running = True
        self.write_inbox()
        threading.Thread(target=self.worker, daemon=True).start()
        log(f"Bridge running. Game: {self.wow_dir}")
        log(f"Claude via {self.backend.name} ({self.backend.model}, effort {self.backend.effort}); {len(slots)} inbox slots.")
        log("In game, type /claude. Ctrl+C here to stop.")
        while True:
            self.scan_logs()
            self.scan_screenshots()
            self.scan_saved_variables()
            time.sleep(TICK)


# ---------------------------------------------------------------------------
# Startup
# ---------------------------------------------------------------------------


def find_wow_dir(configured: str | None) -> Path:
    if configured:
        path = Path(configured).expanduser()
        if not (path / "Interface" / "AddOns").is_dir():
            sys.exit(f"{path} does not look like a game folder (no Interface/AddOns inside).")
        return path
    roots = [Path("/Applications/World of Warcraft"), Path("C:/Program Files (x86)/World of Warcraft")]
    found = [p for root in roots if root.is_dir() for p in sorted(root.glob("_*_"))
             if (p / "Interface" / "AddOns" / "ClaudeChat").is_dir()]
    if len(found) == 1:
        return found[0]
    if not found:
        sys.exit("Could not find a game folder with ClaudeChat installed. Run install.py, or pass --wow-dir.")
    sys.exit("ClaudeChat is installed in several game folders; pick one with --wow-dir:\n  " + "\n  ".join(map(str, found)))


def main() -> None:
    config = {}
    config_file = HERE / "config.json"
    if config_file.exists():
        config = json.loads(config_file.read_text(encoding="utf-8"))

    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--wow-dir", default=config.get("wow_dir"), help="game folder, e.g. '.../World of Warcraft/_forever_'")
    parser.add_argument("--backend", choices=["auto", "api", "cli"], default=config.get("backend", "auto"))
    parser.add_argument("--model", default=config.get("model", brain.DEFAULT_MODEL))
    parser.add_argument("--effort", choices=["low", "medium", "high", "xhigh", "max"], default=config.get("effort", "low"))
    parser.add_argument("--no-web-search", action="store_true", default=not config.get("web_search", True))
    args = parser.parse_args()

    state_dir = HERE / "state"
    state_dir.mkdir(exist_ok=True)
    try:
        backend = brain.make_backend(args.backend, args.model, args.effort, not args.no_web_search, state_dir / "claude-cwd")
    except brain.BrainError as error:
        sys.exit(str(error))
    try:
        Bridge(find_wow_dir(args.wow_dir), state_dir, backend).run()
    except KeyboardInterrupt:
        log("Stopped.")


if __name__ == "__main__":
    main()
