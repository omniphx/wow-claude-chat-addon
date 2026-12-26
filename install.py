#!/usr/bin/env python3
"""Install (or remove) the ClaudeChat addon in a World of Warcraft folder.

Copies the addon and creates its "inbox slot" addons: tiny load-on-demand
addons whose only file the bridge rewrites and the game reads when one is
loaded. Each slot can be read once per UI load, so the number of slots is
the number of times the addon can check for a reply between two /reloads.

The game only notices new addon folders when it starts, so restart it after
installing.
"""

from __future__ import annotations

import argparse
import json
import shutil
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
SOURCE = HERE / "addon" / "ClaudeChat"
CONFIG = HERE / "bridge" / "config.json"
EMPTY_INBOX = "-- Written by the ClaudeChat bridge. Do not edit.\nClaudeChat_Inbox = {}\n"


def game_folders() -> list[Path]:
    roots = [Path("/Applications/World of Warcraft"), Path("C:/Program Files (x86)/World of Warcraft")]
    return [p for root in roots if root.is_dir() for p in sorted(root.glob("_*_")) if (p / "Interface").is_dir()]


def interface_line() -> str:
    for line in (SOURCE / "ClaudeChat.toc").read_text(encoding="utf-8").splitlines():
        if line.startswith("## Interface:"):
            return line
    sys.exit("ClaudeChat.toc has no Interface line.")


# The inbox addons get their own category in the game's addon list, grouped
# under the first one, so the whole set folds away behind one header.
SLOT_CATEGORY = "ClaudeChat inboxes"


def slot_toc(number: int) -> str:
    return "\n".join([
        interface_line(),
        f"## Title: ClaudeChat inbox {number:03d}",
        "## Notes: Carries replies from the ClaudeChat bridge into the game. Managed automatically.",
        "## LoadOnDemand: 1",
        "## Dependencies: ClaudeChat",
        "## Group: ClaudeChat_Slot001",
        f"## Category: {SLOT_CATEGORY}",
        "",
        "inbox.lua",
        "",
    ])


def uninstall(addons: Path) -> None:
    removed = 0
    for path in [addons / "ClaudeChat", *addons.glob("ClaudeChat_Slot*")]:
        if path.is_dir():
            shutil.rmtree(path)
            removed += 1
    print(f"Removed {removed} ClaudeChat folders from {addons}.")


def install(addons: Path, slots: int) -> None:
    addons.mkdir(parents=True, exist_ok=True)
    target = addons / "ClaudeChat"
    if target.exists():
        shutil.rmtree(target)
    shutil.copytree(SOURCE, target)

    wanted = {f"ClaudeChat_Slot{n:03d}" for n in range(1, slots + 1)}
    for old in addons.glob("ClaudeChat_Slot*"):
        if old.name not in wanted and old.is_dir():
            shutil.rmtree(old)
    for number in range(1, slots + 1):
        name = f"ClaudeChat_Slot{number:03d}"
        folder = addons / name
        folder.mkdir(exist_ok=True)
        (folder / f"{name}.toc").write_text(slot_toc(number), encoding="utf-8")
        inbox = folder / "inbox.lua"
        if not inbox.exists():
            inbox.write_text(EMPTY_INBOX, encoding="utf-8")
    print(f"Installed ClaudeChat and {slots} inbox slots into {addons}.")


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--wow-dir", help="game folder, e.g. '/Applications/World of Warcraft/_forever_'")
    parser.add_argument("--slots", type=int, default=250, help="number of inbox slots (default 250)")
    parser.add_argument("--uninstall", action="store_true", help="remove the addon and its slots")
    args = parser.parse_args()

    if args.wow_dir:
        wow_dir = Path(args.wow_dir).expanduser()
    else:
        found = game_folders()
        if len(found) != 1:
            listing = "\n  ".join(map(str, found)) or "(none found)"
            sys.exit(f"Pass --wow-dir to choose the game folder. Found:\n  {listing}")
        wow_dir = found[0]
    if not (wow_dir / "Interface").is_dir():
        sys.exit(f"{wow_dir} does not look like a game folder (no Interface folder inside).")
    if not 1 <= args.slots <= 999:
        sys.exit("--slots must be between 1 and 999.")

    addons = wow_dir / "Interface" / "AddOns"
    if args.uninstall:
        uninstall(addons)
        return
    install(addons, args.slots)

    config = json.loads(CONFIG.read_text(encoding="utf-8")) if CONFIG.exists() else {}
    config["wow_dir"] = str(wow_dir)
    CONFIG.write_text(json.dumps(config, indent=2) + "\n", encoding="utf-8")
    print("Restart the game so it sees the new addons, then start the bridge: bridge/run.sh")


if __name__ == "__main__":
    main()
