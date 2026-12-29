# ClaudeChat

Talk to Claude from the World of Warcraft chat box. Type `/claude`, and the
chat line becomes a conversation with Claude the way `/p` makes it party chat.
Every message carries a snapshot of your game (character, location, gear, bags,
quest log, skills, talents, spells, reputation, group, target), so Claude can
answer questions like "which of these quests should I do first?" directly.

The same snapshot is also shared with the Claude apps on your computer (the
Claude desktop app, Claude Code) through an MCP server, so you can ask Claude
about your character from outside the game while you play.

Built for WoW Forever (interface 16001). Claude can only talk; it cannot press
keys or act in the game. If you ask it for a script, you can run it
with a click.

## Parts

- `addon/ClaudeChat` is the addon.
- `bridge/` is a small program that runs on the same computer while you play.
  Addons cannot use the network, so the bridge carries messages to Claude and
  back.
- `mcp-server/` lets Claude apps on the same computer read your game. It does
  not need the bridge.
- `install.py` copies the addon into the game folder.

## Setup

1. Install the addon, then restart the game (it only notices new addon folders
   when it starts):

   ```
   python3 install.py
   ```

2. Start the bridge and leave it running while you play:

   ```
   bridge/run.sh
   ```

   The bridge reaches Claude through the Claude API if it finds API
   credentials, and otherwise through the `claude` command from Claude Code,
   using the account that is signed in there. For the API:

   ```
   ant auth login   # or set ANTHROPIC_API_KEY, ant CLI: https://platform.claude.com/docs/en/cli-sdks-libraries/cli/quickstart
   ```

## In the game

| Command | What it does |
|---|---|
| `/claude` | Start talking to Claude. Enter keeps opening the Claude line until you use another channel (`/s`, `/p`, a whisper reply). |
| `/claude <message>` | Send one message without changing channel. |
| `/claude window` | Give Claude its own chat window. It starts as a tab next to General; drag the tab to undock it, like any chat window. While its tab is selected, Enter talks to Claude. `/claude window off` (or closing the window) puts Claude back in the main chat. Right-clicking a `[Claude]` tag in chat offers the same as **Move to New Window**, as the game does for `[Party]`; left-clicking the tag opens the Claude line. |
| `/claude run` | Open the last thing Claude offered to run, or right-click its link. |
| `/claude off` | Leave Claude mode. |
| `/claude reset` | Make Claude forget the conversation. |
| `/claude context` | Show what game information is being sent. |
| `/claude status` | Show the connection state. |
| `/claude check` | Look for a reply again after a long wait. |
| `/claude share on` / `off` / `<seconds>` | Share your game info with the Claude apps on this computer (on by default), and how often it is refreshed (default 10 seconds). |

`/cl` is a shorter alias. Slash commands typed on the Claude line go to the
normal chat box, so `/dance` and macros work as usual.

### Things Claude can offer to do

Ask for something and Claude can put a link under its reply. Nothing happens
until you click it.

| Ask for | What happens |
|---|---|
| "Sell my greys" | **[Run]** sells up to 12 grey stacks at an open merchant, so that all of them can be bought back. |
| "Post my wool cloth" | The addon finds the item and compares the price with a merchant's and with the auction house search on your screen. It asks first if the price looks low or there is nothing to compare it with. |
| "What should I wear?" | One link per swap. It asks first if the item may bind to you. |
| "Which quests should I drop?" | Always asks first, with the quest's name. |
| "Where is that?" | **[Run]** sets a waypoint. |
| Any other script | **[Review]** shows the whole code, with a **Run** button. |

Several offers in one reply share a box with a **Run** button each.

### Items and quests

When Claude names an item or quest it knows the id of, the name is a link like
the ones players post: click it to see the details. If the id turns out to be
for something else, or the game does not have the name in time, you see the
plain name instead. To share a link, start a line in another channel first
(`/s` or `/p`), then shift-click it.

## How messages travel

Sending: the addon writes the message, encoded, into the game's own log
(`Logs/General.log`, through `C_Log.LogMessage`), which the bridge follows.
Nothing shows on screen. The log is a plain local file that the game starts
afresh each launch. The game holds log lines in memory until 48 KB have
gathered, so the addon follows each message with about 50 KB of filler lines
to push it into the file at once.

Where the game has no such log, the addon instead draws the message as a small
grid of grey squares in the top-left corner for a moment and takes a
screenshot; the bridge reads the grid from the file and deletes it. Your own
screenshots are left alone. Some games leave the interface out of their
screenshots (WoW Forever on a Mac does). The bridge notices, names the
screenshots that were wasted, and the addon stops taking them.

Receiving: the bridge writes Claude's reply into the files of the "ClaudeChat
inbox" addons that the installer creates. The game reads such a file at the
moment the addon is loaded, so the addon loads one each time it checks for a
reply. It times the first check by how long recent replies took, so a reply
usually costs one. Each can be used once per UI load, so after a very long
conversation the addon asks for a `/reload` to refill them (250 checks per load
by default; change it with `python3 install.py --slots 400`). Logging in
refills them too. In the game's addon list they sit in
their own "ClaudeChat inboxes" category, which the addon folds shut once; leave
them enabled.

If a message does not get through (the bridge reports it, or nothing answers),
`/reload` delivers it: unanswered messages are also kept in the addon's saved
variables, which the bridge reads. `/claude mode reload` sends that way every
time.

`/claude status` shows which way messages are leaving. For games sending by
screenshot, if messages often fail to arrive, try `/claude cell 6` (larger
squares) or `/claude lossless on` (uncompressed screenshots).

## Claude apps on your computer (MCP)

To ask Claude about your game from the Claude desktop app or Claude Code
instead of the chat box:

```
python3 mcp-server/register.py
```

This sets up the server's Python environment and adds a server named `wow` to
the Claude desktop app (its config file is copied to
`claude_desktop_config.json.before-claudechat` first) and to Claude Code for
every project. Quit and reopen the desktop app afterwards. Use `--no-desktop`
or `--no-code` to leave one of them alone, and `--uninstall` to remove it.

While you are logged in, the addon writes the parts of the snapshot that
changed to the game's log (`Logs/General.log`) every 10 seconds, and the server
reads them from there. Claude gets three read-only tools:

| Tool | What it returns |
|---|---|
| `wow_overview` | Who and where the character is, buffs, pet, group, target, how current the data is, and what else there is. |
| `wow_details` | Any of: stats, equipment, bags, quests, skills, talents, spells, reputation, addons. |
| `wow_search` | Everything that mentions a name: "do I have any Healing Potions?", "which quest needs Tunnel Rat Ears?" |

Every answer says how current it is: live, or from when the character logged
out or the game was closed. The log is a file on your own computer that the
game starts afresh at each launch. Because of the filler described under
"How messages travel", each report costs about 50 KB of log: up to 18 MB per
hour while things keep changing (moving, fighting), about 3 MB per hour while
standing still. `/claude share 30` reports less often and `/claude share off`
stops it. Before sharing has started in a
session, the server falls back to the snapshot that went with your last
`/claude` message.

If the server cannot find the game folder, register it with
`--wow-dir '/path/to/World of Warcraft/_forever_'`.

## Bridge options

```
bridge/run.sh --model claude-sonnet-5-6 --effort medium --no-web-search --backend cli
```

Defaults: `claude-opus-5-6`, effort `low`, web search on. The same settings can
go in `bridge/config.json` as `model`, `effort`, `web_search` and `backend`.
Conversations and the last game snapshot per character are kept in
`bridge/state/`.

## Tests

The tests run the real addon code in Lua 5.1 against a stand-in game client and
the real bridge code, through real screenshot and addon files:

```
uv run --with lupa --with pillow --with mcp python tests/test_all.py
uv run --with lupa python tests/test_scripts.py
uv run --with lupa python tests/test_links.py
```

They also start the MCP server and call its tools the way a Claude app does.

## Uninstall

```
python3 install.py --uninstall
python3 mcp-server/register.py --uninstall
```
