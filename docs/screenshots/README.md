# Taking the screenshots

The README's screenshots come from a real Emacs running Switchboard with sample sessions. Nothing in them is mocked up, but no agents run: each terminal prints a prepared transcript, and git and GitHub aren't read, so every row shows exactly what its scene gives it.

`tools/shoot.sh` does all of it: it starts that Emacs, builds each scene, and captures the window in a light and a dark theme into this folder.

```sh
docs/screenshots/tools/shoot.sh              # every scene
docs/screenshots/tools/shoot.sh stages       # one, or a few
```

It takes about two minutes for all of them. Don't use the mouse or keyboard in its Emacs while it runs.

## What you need

- macOS. Windows are captured with `screencapture`, which needs **Screen Recording** permission for the terminal you run it from (System Settings → Privacy & Security → Screen Recording). Without it, the images come out blank.
- `swiftc`, from the Command Line Tools (`xcode-select --install`), to build a small helper that finds the Emacs window.
- `python3`, `git` and `emacsclient`.
- An Emacs with ghostel's native module, and these packages installed in one folder: ghostel, transient and its dependencies (compat, cond-let, llama), and modus-themes. By default that's Doom's `~/.config/emacs/.local/straight/build-VERSION`.
- The Berkeley Mono font, and STIX Two Math, which macOS has, for Claude Code's ⏺ symbols.

## Settings

All optional, as environment variables:

| Variable | Default | What it is |
| --- | --- | --- |
| `SHOTS_EMACS` | `emacs` | The Emacs to run. It must be a GUI Emacs, and `emacs` mustn't fork: the window is found by its process id |
| `SHOTS_PACKAGES` | Doom's straight build folder for that Emacs's version | A folder whose subfolders are the packages above |
| `SHOTS_FONT`, `SHOTS_FONT_SIZE` | `Berkeley Mono`, `18` | The font, and its size in pixels |
| `SHOTS_WORK` | a new temporary folder | Where the sample projects, transcripts and that Emacs's settings go |

That Emacs runs with `-Q`, its own settings folder under `SHOTS_WORK`, and its own server, `sbshots`. It never touches your Emacs, your saved sessions or your notifications.

## How it works

| File | What it does |
| --- | --- |
| `tools/shoot.sh` | Runs everything: builds the helper, writes the transcripts, starts Emacs, then for each scene and theme builds it, waits for the terminals to draw, and captures `SCENE-light.png` and `SCENE-dark.png` |
| `tools/setup.el` | Sets up that Emacs: fonts, Modus themes, and terminal colors as in Ghostty (Monokai Pro Light Sun and Monokai Pro). Turns off saving, notifications, the menu bar and reading git and GitHub, and makes terminals print transcripts instead of running agents. Also has the helpers scenes use: `shots-mk` for a sample session, `shots-agent` for a subagent |
| `tools/scenes.el` | One `shots-scene-NAME` function per screenshot, each building its sessions from scratch |
| `tools/make_tx.py` | Writes the transcripts: text with terminal colors, laid out as Claude Code draws a conversation |
| `tools/winid.swift` | Prints the window id of a process's window, for `screencapture -l` |

## Changing a screenshot

1. Edit its scene in `tools/scenes.el`. A session is `(shots-mk ID TITLE HARNESS STATUS :project ... :worktree ... :branch ... :pr ...)`; any session slot can be set the same way. Its terminal prints the transcript named by `:tx`, or `idle`.
2. For new terminal text, add a transcript to `tools/make_tx.py`; keep its lines under 70 characters, the terminal's width.
3. Run `tools/shoot.sh SCENE` and look at both images.
4. For a new scene, add it to `SCENES` in `tools/shoot.sh` and to the README.

To look at a scene by hand, start the Emacs as `shoot.sh` does and call it:

```sh
export SHOTS_WORK=$(mktemp -d) SHOTS_PACKAGES=~/.config/emacs/.local/straight/build-31.1
python3 docs/screenshots/tools/make_tx.py $SHOTS_WORK/tx
python3 docs/screenshots/tools/make_tx.py $SHOTS_WORK/tx-dark dark
emacs -Q -l docs/screenshots/tools/setup.el -l docs/screenshots/tools/scenes.el &
emacsclient -s sbshots --eval '(shots-scene-stages)'
```

## Scenes

| Scene | Shows |
| --- | --- |
| `overview` | The list by project, beside a working session with subagents and helpers |
| `helpers` | A helper's terminal, opened from its row under its parent |
| `subagents` | Subagents listed under a session, one asking for permission, and a bar under another |
| `new-session` | The new-session menu |
| `stages` | The list grouped by stage, beside a session whose checks failed |
| `review` | A session whose pull request has new comments, beside `d`'s diff of its changes, in a real repository |
| `next-step` | The `.` menu on a session whose checks failed |
| `auto-fix` | A session fixing its failed checks on its own, with the request Switchboard typed in |
| `menubar` | The menu bar icon working, with a pull request to fix, and with sessions that need you, as `menubar-STATE.png`; and its menu, as `menubar-menu.png`. Light only: the menu bar follows macOS, not Emacs |

For `menubar`, the scene starts Switchboard's real menu bar app, which Emacs builds into `SHOTS_WORK` first; you'll see a second penguin in your menu bar while it runs. macOS draws every menu bar icon in one window, so the app can't be captured by its window: for the screenshots, it also reads two lines Emacs never sends. `menu` opens its menu as a click would, and `frame` writes on stderr where its icon is, which `shoot.sh` captures. The icon's look follows your menu bar's, which depends on your wallpaper.
