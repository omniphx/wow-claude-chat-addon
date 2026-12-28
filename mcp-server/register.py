#!/usr/bin/env python3
"""Set up the ClaudeChat MCP server and add it to the Claude apps on this computer.

Creates the server's Python environment, then registers the server, under
the name "wow", with the Claude desktop app (its config file is backed up
first) and with Claude Code (for every project).

    python3 mcp-server/register.py                 # set up and register
    python3 mcp-server/register.py --uninstall     # remove it from both apps
"""

from __future__ import annotations

import argparse
import json
import os
import shutil
import subprocess
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
NAME = "wow"
VENV = HERE / ".venv"


def venv_python() -> Path:
    return VENV / ("Scripts/python.exe" if os.name == "nt" else "bin/python")


def ensure_environment() -> Path:
    python = venv_python()
    if not python.exists():
        print("Setting up the server's Python environment...")
        requirements = str(HERE / "requirements.txt")
        if shutil.which("uv"):
            subprocess.run(["uv", "venv", str(VENV)], check=True)
            subprocess.run(["uv", "pip", "install", "--python", str(python), "-r", requirements], check=True)
        else:
            subprocess.run([sys.executable, "-m", "venv", str(VENV)], check=True)
            subprocess.run([str(python), "-m", "pip", "install", "-r", requirements], check=True)
    return python


def desktop_config() -> Path:
    if sys.platform == "darwin":
        return Path.home() / "Library" / "Application Support" / "Claude" / "claude_desktop_config.json"
    if os.name == "nt":
        return Path(os.environ.get("APPDATA", str(Path.home()))) / "Claude" / "claude_desktop_config.json"
    return Path.home() / ".config" / "Claude" / "claude_desktop_config.json"


def set_desktop_entry(config_file: Path, entry: dict | None) -> bool:
    """Add (or with None, remove) the server in the desktop app's config. Returns whether the file changed."""
    try:
        before = config_file.read_text(encoding="utf-8")
    except FileNotFoundError:
        before = ""
    config = json.loads(before) if before.strip() else {}
    if not isinstance(config, dict):
        raise ValueError(f"{config_file} does not hold a JSON object.")
    servers = config.get("mcpServers")
    if not isinstance(servers, dict):
        servers = {}
    if (servers.get(NAME) == entry) if entry is not None else (NAME not in servers):
        return False
    if entry is None:
        del servers[NAME]
    else:
        servers[NAME] = entry
    config["mcpServers"] = servers
    if before:
        config_file.with_name(config_file.name + ".before-claudechat").write_text(before, encoding="utf-8")
    config_file.parent.mkdir(parents=True, exist_ok=True)
    config_file.write_text(json.dumps(config, indent=2) + "\n", encoding="utf-8")
    return True


def claude_code(*args: str) -> subprocess.CompletedProcess:
    return subprocess.run(["claude", "mcp", *args], capture_output=True, text=True)


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--uninstall", action="store_true", help="remove the server from the Claude apps")
    parser.add_argument("--wow-dir", help="game folder, if the server cannot find it by itself")
    parser.add_argument("--no-desktop", action="store_true", help="leave the Claude desktop app alone")
    parser.add_argument("--no-code", action="store_true", help="leave Claude Code alone")
    args = parser.parse_args()

    entry = None
    if not args.uninstall:
        command = [str(ensure_environment()), str(HERE / "server.py")]
        if args.wow_dir:
            command += ["--wow-dir", str(Path(args.wow_dir).expanduser())]
        entry = {"command": command[0], "args": command[1:]}

    if not args.no_desktop:
        config_file = desktop_config()
        if not config_file.parent.is_dir():
            print("Claude desktop app: not found, skipped.")
        elif set_desktop_entry(config_file, entry):
            print(f"Claude desktop app: {'removed from' if args.uninstall else 'added to'} {config_file} "
                  "(the previous file is kept beside it as .before-claudechat). Quit and reopen the app.")
        else:
            print("Claude desktop app: already up to date.")

    if not args.no_code:
        if not shutil.which("claude"):
            print("Claude Code: not found, skipped.")
        else:
            removed = claude_code("remove", "--scope", "user", NAME)
            if args.uninstall:
                print("Claude Code: removed." if removed.returncode == 0 else "Claude Code: was not registered.")
            else:
                added = claude_code("add", "--scope", "user", NAME, "--", *command)
                if added.returncode == 0:
                    print("Claude Code: added for every project. New sessions will have it.")
                else:
                    print(f"Claude Code: could not add it: {(added.stderr or added.stdout).strip()}")


if __name__ == "__main__":
    main()
