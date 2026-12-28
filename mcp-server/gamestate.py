"""Reads the game snapshot that the ClaudeChat addon writes to the game's log.

Standard library only, so it can be used and tested without the MCP SDK.

The addon (Share.lua) writes these lines, each after the tag "ClaudeChat1":

    snap <session> <time> <section> <n> <of> <adler32> <base64>   a section, in parts
    gone <session> <time> <section>                               a section that no longer applies
    beat <session> <time> <seconds>                               all sections are current
    bye  <session> <time> <reason>                                logout / reload, or sharing turned off

A session is one load of the game's interface. Messages typed to Claude in
the game ("part" lines) also carry a snapshot; it is used when nothing has
been shared.
"""

from __future__ import annotations

import base64
import json
import os
import time
import zlib
from dataclasses import dataclass
from pathlib import Path

HERE = Path(__file__).resolve().parent
TAG = b"ClaudeChat1 "
BLOCK = 4 << 20  # bytes of log read at a time

SECTIONS = [
    "character", "location", "status", "stats", "equipment", "bags", "quests",
    "skills", "talents", "spells", "reputation", "group", "target", "addons",
]


@dataclass
class Section:
    data: object
    at: float  # when the game wrote it
    live: bool  # shared by the addon, as opposed to sent along with a chat message


def find_wow_dir(configured: str | None = None) -> tuple[Path | None, str]:
    """The game folder to read, or None and the reason there is none."""
    if configured:
        path = Path(configured).expanduser()
        if (path / "Interface").is_dir():
            return path, ""
        return None, f"{path} does not look like a game folder (no Interface folder inside)."
    try:
        saved = json.loads((HERE.parent / "bridge" / "config.json").read_text(encoding="utf-8")).get("wow_dir")
    except (OSError, ValueError, AttributeError):
        saved = None
    if saved and (Path(saved) / "Interface").is_dir():
        return Path(saved), ""
    roots = [
        Path("/Applications/World of Warcraft"),
        Path("C:/Program Files (x86)/World of Warcraft"),
        Path("C:/Program Files/World of Warcraft"),
    ]
    found = [p for root in roots if root.is_dir() for p in sorted(root.glob("_*_"))
             if (p / "Interface" / "AddOns" / "ClaudeChat").is_dir()]
    if not found:
        return None, ("Could not find a World of Warcraft folder with the ClaudeChat addon installed. "
                      "Run install.py, or set WOW_DIR to the game folder (the one that contains Interface).")

    def last_played(path: Path) -> float:
        try:
            return (path / "Logs").stat().st_mtime
        except OSError:
            return 0

    return max(found, key=last_played), ""


def ago(seconds: float) -> str:
    seconds = max(0, int(seconds))
    for size, unit in ((86400, "day"), (3600, "hour"), (60, "minute")):
        if seconds >= size:
            count = seconds // size
            return f"{count} {unit}{'s' if count != 1 else ''} ago"
    return f"{seconds} second{'s' if seconds != 1 else ''} ago"


class GameState:
    """The latest snapshot of the game, kept up to date from the game's log files."""

    def __init__(self, wow_dir: Path | None, problem: str = ""):
        self.wow_dir = wow_dir
        self.problem = problem  # why there is no game folder
        self.offsets: dict[Path, int] = {}
        self.tails: dict[Path, bytes] = {}
        self.ours: set[Path] = set()  # log files that held addon lines
        self.clear()

    def clear(self) -> None:
        self.session: str | None = None
        self.sections: dict[str, Section] = {}
        self.beat_at: float | None = None  # when the addon last said everything was current
        self.every: float | None = None  # seconds between the addon's passes
        self.quiet: float | None = None  # longest the addon stays silent while nothing changes
        self.ended: tuple[float, str] | None = None  # when and why sharing stopped
        self.message_at: float | None = None  # the newest chat message whose snapshot was used
        self.partial: dict[tuple, dict] = {}

    # -- reading the log ----------------------------------------------------

    def refresh(self) -> None:
        """Read what the game has added to its logs since the last call."""
        logs = self.wow_dir / "Logs" if self.wow_dir else None
        if logs is None or not logs.is_dir():
            return
        for path in sorted(logs.glob("*.log")):
            try:
                size = path.stat().st_size
            except OSError:
                continue
            offset = self.offsets.get(path, 0)
            if size < offset:  # the game starts its logs afresh when it launches
                offset = 0
                self.tails.pop(path, None)
                if path in self.ours:
                    self.clear()
            try:
                with path.open("rb") as handle:
                    handle.seek(offset)
                    while offset < size:
                        data = handle.read(min(BLOCK, size - offset))
                        if not data:
                            break
                        offset += len(data)
                        self.read_block(path, data)
            except OSError:
                pass
            self.offsets[path] = offset

    def read_block(self, path: Path, data: bytes) -> None:
        lines = (self.tails.pop(path, b"") + data).split(b"\n")
        if lines[-1]:
            self.tails[path] = lines[-1][-65536:]  # a line still being written
        for line in lines[:-1]:
            at = line.find(TAG)
            if at >= 0:
                self.ours.add(path)
                try:
                    self.read_line(line[at + len(TAG):].decode("ascii", errors="replace").split())
                except (IndexError, KeyError, ValueError):
                    pass  # a damaged line; the addon writes the section again when it changes

    def read_line(self, fields: list[str]) -> None:
        kind = fields[0]
        if kind == "part":
            request = self.assemble(("message", fields[1]), int(fields[2]), int(fields[3]), int(fields[4]), fields[5])
            if isinstance(request, dict):
                self.use_message(request)
            return
        if kind not in ("snap", "gone", "beat", "bye"):
            return
        session, at = fields[1], float(fields[2])
        if session != self.session:  # the interface was loaded again; everything is rewritten
            self.clear()
            self.session = session
        if kind == "bye":
            self.ended = (at, fields[3] if len(fields) > 3 else "logout")
            return
        self.ended = None
        if kind == "snap":
            name = fields[3]
            data = self.assemble(("section", name), int(fields[4]), int(fields[5]), int(fields[6]), fields[7])
            if data is not None and name in SECTIONS:
                self.sections[name] = Section(data, at, True)
        elif kind == "gone":
            self.sections.pop(fields[3], None)
        elif kind == "beat":
            self.beat_at = at
            self.every = float(fields[3]) if len(fields) > 3 else None
            self.quiet = float(fields[4]) if len(fields) > 4 else None

    def assemble(self, key: tuple, number: int, total: int, checksum: int, chunk: str):
        """Collect one part; returns the decoded JSON value once all parts are in."""
        entry = self.partial.get(key)
        if number == 1 or entry is None or entry["sum"] != checksum or entry["total"] != total:
            entry = self.partial[key] = {"total": total, "sum": checksum, "chunks": {}}
        entry["chunks"][number] = chunk
        if len(entry["chunks"]) < total:
            return None
        del self.partial[key]
        text = "".join(entry["chunks"][n] for n in range(1, total + 1))
        payload = base64.urlsafe_b64decode(text + "=" * (-len(text) % 4))
        if zlib.adler32(payload) != checksum:
            return None
        return json.loads(payload.decode("utf-8", errors="replace"))

    def use_message(self, request: dict) -> None:
        """Take the snapshot sent with a chat message, where nothing newer was shared."""
        at = float(request.get("t") or 0)
        sent, hashes = request.get("ctx") or {}, request.get("hashes") or {}
        if not isinstance(sent, dict) or not isinstance(hashes, dict):
            return
        if any(section.live for section in self.sections.values()) or at < (self.message_at or 0):
            return
        self.message_at = at
        for name, data in sent.items():
            if name in SECTIONS:
                self.sections[name] = Section(data, at, False)
        for name in [name for name in self.sections if name not in hashes]:
            del self.sections[name]  # no longer applies, e.g. the target was dropped

    # -- answering ----------------------------------------------------------

    def freshness(self, now: float | None = None) -> dict:
        """How current the snapshot is, in words Claude can pass on."""
        now = time.time() if now is None else now
        if not self.sections:
            if self.wow_dir is None:
                note = self.problem or "No game folder was found."
            elif self.ended and self.ended[1] == "off":
                note = "Sharing is turned off in the game. Typing /claude share on in the game starts it."
            else:
                note = ("The game has not shared anything yet. It must be running, logged in to a character, with the "
                        "ClaudeChat addon enabled and up to date; in the game, /claude status shows whether sharing is on.")
            return {"state": "no_data", "note": note}

        if not any(section.live for section in self.sections.values()):
            age = now - (self.message_at or 0)
            return {
                "state": "from_chat_message", "secondsAgo": max(0, int(age)),
                "note": (f"Live sharing is not running. This is the snapshot that went with the player's last /claude "
                         f"message in the game, {ago(age)}; parts that did not change since an earlier message may "
                         f"be missing. Typing /reload in the game starts live sharing."),
            }

        heard = max([self.beat_at or 0] + [section.at for section in self.sections.values()])
        age = now - heard
        result = {"secondsAgo": max(0, int(age))}
        if self.ended:
            when = ago(now - self.ended[0])
            if self.ended[1] == "off":
                result.update(state="sharing_off", note=f"Sharing was turned off in the game {when} (/claude share on "
                              "starts it again). The data is from then.")
            else:
                result.update(state="logged_out", note=f"The character logged out, or the interface was reloaded, {when}. "
                              "The data is from then.")
        elif age <= (self.quiet or 0) + 2 * (self.every or 10) + 5:
            result.update(state="live", note=f"Live: the game last reported {ago(age)}. It checks about every "
                          f"{int(self.every or 10)} seconds and reports when something has changed.")
        else:
            result.update(state="stale", note=f"The game last reported {ago(age)}. It may be closed, on a loading screen "
                          "or at character select. The data is from then.")
        return result

    def get(self, name: str):
        section = self.sections.get(name)
        return section.data if section else None


def summarize(name: str, data) -> str:
    """One line saying what a section holds, for the overview."""
    if name == "bags" and isinstance(data, dict):
        items = data.get("items") or []
        return f"{data.get('freeSlots', '?')} of {data.get('totalSlots', '?')} slots free, {len(items)} kinds of item"
    if name == "quests" and isinstance(data, list):
        ready = sum(1 for quest in data if isinstance(quest, dict) and quest.get("readyToTurnIn"))
        return f"{len(data)} quests in the log, {ready} ready to turn in"
    if name == "equipment" and isinstance(data, dict):
        broken = data.get("brokenItems")
        filled = len([key for key in data if key != "brokenItems"])
        return f"{filled} slots filled" + (f", {broken} broken" if broken else "")
    if name == "talents" and isinstance(data, dict) and isinstance(data.get("chosen"), list):
        return f"{len(data['chosen'])} talents chosen"
    if isinstance(data, list):
        return f"{len(data)} entries"
    if isinstance(data, dict):
        if data and all(isinstance(value, (list, dict)) for value in data.values()):
            return "by " + ", ".join(list(data)[:8]) + (", ..." if len(data) > 8 else "")
        return f"{len(data)} values"
    return "available"


def records(path: str, value, inside_list: bool = False):
    """Split a section into the pieces a search reports: (where, piece)."""
    if isinstance(value, dict) and not inside_list:
        for key, item in value.items():
            if isinstance(item, (dict, list)):
                yield from records(f"{path}.{key}", item)
            else:
                yield path, {key: item}
    elif isinstance(value, list):
        for item in value:
            if isinstance(item, list):
                yield from records(path, item)
            else:
                yield path, item  # a name, or a whole entry such as one quest
    else:
        yield path, value


def search(state: GameState, query: str, limit: int = 40) -> dict:
    """Every piece of the snapshot that mentions all the words of the query."""
    words = query.lower().split()
    found, total = [], 0
    for name in SECTIONS:
        data = state.get(name)
        if data is None:
            continue
        for where, piece in records(name, data):
            text = (where + " " + json.dumps(piece, ensure_ascii=False)).lower()
            if words and all(word in text for word in words):
                total += 1
                if len(found) < limit:
                    found.append({"in": where, "match": piece})
    result = {"query": query, "matches": found}
    if total > len(found):
        result["note"] = f"{total} matches; the first {len(found)} are shown. Use more specific words to narrow it down."
    return result


def from_environment(wow_dir: str | None = None) -> GameState:
    path, problem = find_wow_dir(wow_dir or os.environ.get("WOW_DIR"))
    return GameState(path, problem)
