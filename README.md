# Claude's Forge

A little pixel robot blacksmith that lives at the top of your screen (in the MacBook notch, or top center on Windows) and shows what Claude is doing: in Claude Code, and on macOS also in the Claude app and on claude.ai in Chrome.

- **Idle:** he sleeps in a midnight-blue bed in a cozy cave.
- **Working:** he walks to his anvil and hammers away. Each hit shows a line of what Claude is doing (your prompt, shell commands, code being written, files being read), with a timer.
- **Done:** a chime, a green banner, he walks back to bed, and he tells you out loud what happened.
- **Needs you:** an amber alert with a ping when Claude is waiting on a permission prompt.

Claude Code support works by tailing `~/.notchforge/events.jsonl`, which Claude Code [hooks](https://docs.claude.com/en/docs/claude-code/hooks) append to.

## macOS

### Requirements

- macOS 14+ (built for MacBooks with a notch; falls back to the menu bar on other screens)
- Xcode command line tools (`swiftc`)
- `jq` (ships with macOS 15+ at `/usr/bin/jq`)
- Claude Code

### Install

```sh
./build.sh     # compiles NotchForge.app into ~/Applications
./install.sh   # adds the Claude Code hooks and a login item
```

Then, for the parts outside Claude Code:

- **Claude desktop app:** when macOS asks, turn on NotchForge under System Settings > Privacy & Security > Accessibility. Everything else works without it. You have to allow it again after each `./build.sh`, because macOS ties the permission to the exact build.
- **claude.ai in Chrome:** open `chrome://extensions`, turn on Developer mode, click **Load unpacked** and pick the `chrome` folder. Reload any claude.ai tabs that are already open.

`install.sh` backs up `~/.claude/settings.json` to `settings.json.notchforge-backup` and keeps your existing settings.

### Use

- Run any `claude` session and watch the notch.
- Click the bot and the island grows into the office. The minus button, Escape, or a click anywhere else makes it small again.
- Clicking a Done or Needs-you alert also stops the voice. Click the worker to jump to the chat.
- Right-click for Run demo, Mute sounds, Speak updates, Say last update again, Reset and Quit.
- `./test.sh` sends fake hook events for a quick check.

### The office

Click the bot (or right-click it and pick **Open the office**) and the island opens up to show everyone at work. Each running chat, in Claude Code, the Claude app or claude.ai, is a worker with a desk. They type while Claude works, raise a hand when it needs you, and go to the break room when it is done. Subagents get a desk too. Hover for details, click to jump to the chat.

The picture is `office/index.html`. To try a change without rebuilding, save your version as `~/.notchforge/office.html` and reopen the office.

### Visitors

When nothing is running, someone walks in with an idea: something to look up for one of your projects, or a reel you saved that would help. **go for it** sits them down to do it, **nah** sends them home. When they are done, click them to read what they found. It is also saved in `~/.notchforge/ideas`.

- They only show up while the office is open and Claude is idle.
- Pitches come from the README and last commit of your project folders, `~/.notchforge/about.md` (edit it to steer them), and the reels you sent to [Agent Dood](https://www.instagram.com/agentdood/) if it is connected to your Claude account.
- They run on Claude Code and count towards your plan: one small request for six pitches, at most once an hour, and one task for each **go for it**.
- They can read and search, never change anything. Someone working from a reel in one of your folders gets no web access.

### Spoken updates

- **Claude Code:** the project, the first sentence or two of Claude's final message, and its closing question if there is one. Permission prompts are spoken too.
- **Claude app and claude.ai:** the chat's title and that it is done. Message text is never read there.
- Quiet while any app is using the microphone, so it won't talk over a call. Several updates at once take turns.
- Sending a new prompt cuts off the update about that session.
- The voice is George, a British AI voice from [Kokoro](https://huggingface.co/hexgrad/Kokoro-82M) (Apache 2.0) that runs on your Mac. Install it once with `./voice/setup.sh` (about 326 MB, needs `uv`). Without it, the Daniel voice from macOS is used.
- Speed: `defaults write dev.jaydon.notchforge voiceSpeed -float 1.3` (1.25 is the default)
- Other voices: put one of `bm_george`, `bm_fable`, `bm_lewis`, `bm_daniel`, or a blend such as `bm_george 0.5 bm_lewis 0.5`, in `~/.notchforge/voice/voice.txt`.

### Hold F5 to talk

Hold F5, wait for the tick, talk, and let go. Claude's answer is spoken. Press F5 again to cut it off or ask something else. It is one ongoing conversation; right-click for **New conversation**, or to turn F5 off.

- Needs macOS 26 and the microphone permission (asked for again after each `./build.sh`).
- Your voice is turned into text on your Mac. The text goes to Claude through Claude Code and counts towards your plan.
- Claude can search the web here. It cannot open files or run commands.
- The microphone is only on while F5 is down, for a minute at most.
- While this is on, F5 no longer starts Apple's Dictation. Quit from the menu to give it back.

### How it sees the Claude app and claude.ai

It looks for the "Stop response" button and for chats marked "Running" in the sidebar, once a second at most. It learns only that a chat is busy, its id and its title, never message text, and nothing leaves your Mac. The Chrome extension runs on claude.ai only and reports to the app at `127.0.0.1:47615`, which refuses everything but that extension.

Limits: English interface only; replies shorter than about a second (three in the desktop app) are skipped; a chat that is not open on screen is seen only through the sidebar.

Tests: `./tests/run.sh` on a Mac, and `tests/extension.mjs` for the extension.

### Uninstall

```sh
./uninstall.sh
```

Removes the hooks, the login item, the app, its Accessibility permission and `~/.notchforge`. Remove the extension at `chrome://extensions`.

## Windows

The Windows version lives in [`windows/`](windows). It is a native Win32 app written in Go with no runtime to install.

### Install

1. Download `claudes-forge-windows.zip` from the [latest release](../../releases/latest) and unzip it.
2. Run `claudes-forge.exe`. Windows SmartScreen may warn because the app is unsigned; choose **More info**, then **Run anyway**.

That copies the app to `%LOCALAPPDATA%\ClaudesForge`, adds the Claude Code hooks to `%USERPROFILE%\.claude\settings.json` (the original is backed up as `settings.json.claudes-forge-backup`), starts it at sign-in, and launches it at the top center of your main screen.

Left-click dismisses an alert. Right-click opens Run demo, Mute sounds, Reset and Quit.

### Uninstall

Run `claudes-forge.exe --uninstall` from the unzipped folder.

### Build from source

```sh
cd windows
./build.sh        # needs Go 1.22+, works from macOS, Linux or Windows (Git Bash)
go run .          # on macOS/Linux: renders preview PNGs of the demo
go test ./...
```
