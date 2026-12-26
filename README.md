# ClaudeChat

Talk to Claude from the World of Warcraft chat box. Type `/claude`, and the
chat line becomes a conversation with Claude the way `/p` makes it party chat.
Every message carries a snapshot of your game (character, location, gear, bags,
quest log, skills, talents, spells, reputation, group, target), so Claude can
answer questions like "which of these quests should I do first?" directly.

Built for WoW Forever (interface 16001). Claude can only talk; it cannot press
keys or act in the game.

## Parts

- `addon/ClaudeChat` is the addon.
- `bridge/` is a small program that runs on the same computer while you play.
  Addons cannot use the network, so the bridge carries messages to Claude and
  back.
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
| `/claude window` | Give Claude its own chat window. It starts as a tab next to General; drag the tab to undock it, like any chat window. While its tab is selected, Enter talks to Claude. `/claude window off` (or closing the window) puts Claude back in the main chat. |
| `/claude off` | Leave Claude mode. |
| `/claude reset` | Make Claude forget the conversation. |
| `/claude context` | Show what game information is being sent. |
| `/claude status` | Show the connection state. |
| `/claude check` | Look for a reply again after a long wait. |

`/cl` is a shorter alias. Slash commands typed on the Claude line go to the
normal chat box, so `/dance` and macros work as usual.

## How messages travel

Sending: the addon draws the message as a small grid of grey squares in the
top-left corner for a moment and takes a screenshot. The bridge reads the grid
from the screenshot file and deletes that file. Your own screenshots are left
alone.

Receiving: the bridge writes Claude's reply into the files of the "ClaudeChat
inbox" addons that the installer creates. The game reads such a file at the
moment the addon is loaded, so the addon loads one each time it checks for a
reply. Each can be used once per UI load, so after many messages the addon
asks for a `/reload` to refill them (250 checks per load by default; change it
with `python3 install.py --slots 400`). In the game's addon list they sit in
their own "ClaudeChat inboxes" category, which the addon folds shut once; leave
them enabled.

If a message does not get through (the bridge reports it, or nothing answers),
`/reload` delivers it: unanswered messages are also kept in the addon's saved
variables, which the bridge reads. `/claude mode reload` sends that way every
time.

If messages often fail to arrive, try `/claude cell 6` (larger squares) or
`/claude lossless on` (uncompressed screenshots).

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
uv run --with lupa --with pillow python tests/test_all.py
```

## Uninstall

```
python3 install.py --uninstall
```
