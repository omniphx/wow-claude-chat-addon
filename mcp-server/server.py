#!/usr/bin/env python3
"""MCP server that lets Claude apps on this computer see your World of Warcraft character.

The ClaudeChat addon writes a snapshot of the game to the game's log every
few seconds; this server reads it. It is started by the Claude app (stdio),
not by hand: see register.py.

    WOW_DIR=/path/to/_forever_ server.py      # only if the game folder is not found by itself
"""

from __future__ import annotations

import argparse
import json
import threading
from typing import Annotated

from mcp.server import MCPServer
from mcp.types import ToolAnnotations
from pydantic import Field

import gamestate

INSTRUCTIONS = """\
A read-only view of the user's own World of Warcraft character, read from the game running on this computer \
(the ClaudeChat addon refreshes it about every 10 seconds while they play). Use it whenever the user asks about \
their character, gear, bags, quests, professions, talents, where they are, what they are fighting, or what to do \
next in the game: look before answering instead of asking them to describe it.

Start with wow_overview. It says who and where the character is, how current the data is, and what else can be \
fetched with wow_details; wow_search finds an item, quest, spell or anything else by name.

These tools describe the character only, not the game world. For quest steps, drop sources, vendors, routes and \
the like, use what you know or search, and answer for the version of the game named in the overview. The tools \
cannot do anything in the game. When the overview says the data is not live, say so if it matters to the answer.\
"""

READ_ONLY = ToolAnnotations(read_only_hint=True, destructive_hint=False, idempotent_hint=True, open_world_hint=False)
OVERVIEW = ["character", "location", "status", "group", "target"]

mcp = MCPServer("wow", instructions=INSTRUCTIONS)
state = gamestate.GameState(None, "The server has not looked for the game yet.")
lock = threading.Lock()


def text(value) -> str:
    return json.dumps(value, ensure_ascii=False, separators=(",", ":"))


def game_version(character) -> str | None:
    client = character.get("client") if isinstance(character, dict) else None
    if not isinstance(client, dict):
        return None
    version, interface = client.get("version"), client.get("interface")
    if isinstance(interface, int) and 16000 <= interface < 17000:
        return (f"World of Warcraft Forever, client {version}: Classic-era content (the original world and levelling) "
                "on the modern game client. Not a retail expansion.")
    return f"World of Warcraft client {version} (interface {interface})"


@mcp.tool(title="WoW: character overview", annotations=READ_ONLY)
def wow_overview() -> str:
    """The user's World of Warcraft character right now: name, class, level, money, where they are, buffs,
    pet, whether they are in combat, group and current target, plus how current the data is and what else
    wow_details can return. (The game hides some live numbers, such as current health, from addons.)
    Call this first for any question about their game."""
    with lock:
        state.refresh()
        result = {"freshness": state.freshness()}
        version = game_version(state.get("character"))
        if version:
            result["game"] = version
        for name in OVERVIEW:
            if state.get(name) is not None:
                result[name] = state.get(name)
        more = {name: gamestate.summarize(name, state.get(name)) for name in gamestate.SECTIONS
                if name not in OVERVIEW and state.get(name) is not None}
        if more:
            result["moreWithWowDetails"] = more
        return text(result)


@mcp.tool(title="WoW: character details", annotations=READ_ONLY)
def wow_details(
    sections: Annotated[list[str], Field(description=(
        "Which parts to return. Any of: stats, equipment, bags, quests, skills, talents, spells, reputation, "
        "addons, character, location, status, group, target. Use [\"all\"] for everything."
    ))],
) -> str:
    """Full detail for parts of the user's World of Warcraft character: stats, equipment (with item level and
    durability), bags, quest log with objectives, professions and other skills, talents, spells, reputation,
    installed addons. Ask only for the parts the question needs."""
    with lock:
        state.refresh()
        wanted = gamestate.SECTIONS if any(name.lower() == "all" for name in sections) else [name.lower() for name in sections]
        result = {"freshness": state.freshness()}
        missing, unknown = [], []
        for name in wanted:
            if name not in gamestate.SECTIONS:
                unknown.append(name)
            elif state.get(name) is None:
                missing.append(name)
            else:
                result[name] = state.get(name)
        if missing:
            result["notAvailable"] = {
                "sections": missing,
                "note": "Nothing to report for these right now (for example no target, or not in a group).",
            }
        if unknown:
            result["unknownSections"] = {"asked": unknown, "valid": gamestate.SECTIONS}
        return text(result)


@mcp.tool(title="WoW: search character", annotations=READ_ONLY)
def wow_search(
    query: Annotated[str, Field(description=(
        "Words to look for, such as an item, quest, spell, skill or faction name. Every word must appear; "
        "case does not matter."
    ))],
) -> str:
    """Find something by name across everything known about the user's World of Warcraft character: bags,
    equipment, quest log, spells, skills, talents, reputation. Answers "do I have ...", "how many ... do I have",
    "which quest needs ...". Each match says where it was found."""
    with lock:
        state.refresh()
        result = gamestate.search(state, query)
        result["freshness"] = state.freshness()
        return text(result)


def main() -> None:
    global state
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--wow-dir", help="game folder, e.g. '/Applications/World of Warcraft/_forever_'")
    args = parser.parse_args()
    state = gamestate.from_environment(args.wow_dir)
    mcp.run()


if __name__ == "__main__":
    main()
