# Switchboard

A sidebar in Emacs that lists your coding agent sessions and shows what each one is doing. It supports Claude Code, Codex and Pi. Each agent runs in its own [ghostel](https://github.com/dakra/ghostel) terminal, usually in its own git worktree.

![The session list next to an agent's terminal, with sessions in different states](docs/screenshots/overview-light.png)

<details>
<summary>Dark theme</summary>

![The session list next to an agent's terminal, with sessions in different states, in a dark theme](docs/screenshots/overview-dark.png)

</details>

The screenshots show sample data in Emacs's built-in Modus themes. Each has a dark version folded under it. [docs/screenshots](docs/screenshots/README.md) tells how they're taken.

| Status | Meaning |
| --- | --- |
| WORKING | The agent is mid-turn |
| WAITING ON AGENTS | Its turn ended, but subagents it started still run |
| NEEDS YOU | It is waiting on a permission prompt |
| ERROR | The turn died on an API error |
| STOPPED | You interrupted it with Esc |
| READY | It finished and waits for your next prompt |
| EXITED | The process is gone; `r` resumes it |

Once you've seen a turn, an idle session shows where its work stands after READY, as in READY · DRAFT PR:

| Status | Meaning |
| --- | --- |
| COMMITTED | Its branch has commits its base lacks, and no pull request |
| PR OPEN, DRAFT PR | Its pull request is open, with nothing running or asked of it |
| CHECKS RUNNING | Checks are running on its pull request |
| CHECKS FAILED | A check failed; the row names it |
| TO REVIEW | Someone commented on its pull request since its last push and since you last opened it |
| CHANGES REQUESTED | A reviewer asked for changes |
| CONFLICTS | Its pull request conflicts with its base |
| APPROVED | Its pull request is approved, ready for you to merge |
| MERGED, PR CLOSED | Its pull request was merged, or closed without merging |

A session with a branch of its own gets a third line on its row: its worktree and branch, and its pull request with its checks and how many comments it has, such as "draft #8735 💬 4". While the agent works, a badge there shows how the checks stand. `n` goes to failed checks, requested changes and conflicts right after prompts and errors, and `t` groups the list by whose move it is: yours, someone else's or the agent's. The pull request states need `gh`.

![The list grouped by stage: sessions whose checks failed, that are committed, approved or to review under Yours, one with checks running and a draft under Waiting on others, a working one, and a merged one under Done](docs/screenshots/stages-light.png)

<details>
<summary>Dark theme</summary>

![The list grouped by stage: sessions whose checks failed, that are committed, approved or to review under Yours, one with checks running and a draft under Waiting on others, a working one, and a merged one under Done, in a dark theme](docs/screenshots/stages-dark.png)

</details>

TO REVIEW comes before them all. It counts comments and reviews, inline ones included, but not yours or bots' (`switchboard-pr-bots`). Opening the pull request with `o` clears it until someone comments again. `d` shows a session's changes against its base, new files included.

![A session whose pull request has new comments, TO REVIEW, beside the diff of its changes](docs/screenshots/review-light.png)

<details>
<summary>Dark theme</summary>

![A session whose pull request has new comments, TO REVIEW, beside the diff of its changes, in a dark theme](docs/screenshots/review-dark.png)

</details>

`o` opens the session's pull request in the browser, or if it has none, pushes its branch and opens GitHub's page to make one; on main or master, it opens the repository. `.` offers what to do next with the work: ask the agent to fix failed checks, make requested changes, rebase or open a pull request; show the checks or open the pull request; or close the session once it's merged.

![The next-step menu for a session whose checks failed, offering to ask its agent to fix them](docs/screenshots/next-step-light.png)

<details>
<summary>Dark theme</summary>

![The next-step menu for a session whose checks failed, offering to ask its agent to fix them, in a dark theme](docs/screenshots/next-step-dark.png)

</details>

You're notified when a pull request's checks fail, a reviewer asks for changes, it conflicts, or it's approved or merged; `switchboard-notify` picks which. To have an idle agent fix its own pull request when its checks fail, changes are asked for or it conflicts, set `switchboard-auto-fix` to t or to a list of projects, or turn it on for one session with `.` then `a`. It gets three tries per pull request (`switchboard-auto-fix-tries`), and its row says FIX 1/3 while it works on one.

![A session fixing its failed checks on its own, its row saying FIX 1/3, with the request Switchboard typed into its terminal](docs/screenshots/auto-fix-light.png)

<details>
<summary>Dark theme</summary>

![A session fixing its failed checks on its own, its row saying FIX 1/3, with the request Switchboard typed into its terminal, in a dark theme](docs/screenshots/auto-fix-dark.png)

</details>

Subagents a session starts are listed under it, each with the tool it's running. Sessions you aren't looking at show them as a bar instead, with one segment per agent. A subagent that needs permission turns its session to NEEDS YOU.

![A session with four subagents listed under it, one asking for permission, above a session showing its subagents as a bar](docs/screenshots/subagents-light.png)

<details>
<summary>Dark theme</summary>

![A session with four subagents listed under it, one asking for permission, above a session showing its subagents as a bar, in a dark theme](docs/screenshots/subagents-dark.png)

</details>

Agents can also start each other as helpers with the `sb` command. Each helper gets its own terminal, and can run a different agent or use its own worktree. Helpers are listed under the session that started them, and can start helpers of their own. With `--project`, an agent can open a session in another project, such as the iOS app beside a web app. It's listed in that project's group and stays open after it reports, and the agent that opened it can still steer it or close it. With `--detach`, the agent starts a session of your own instead, listed at the top level like one you started, with no link back to it. Run `bin/sb --skill` for the manual.

![A helper's terminal open beside the list, with its row under the parent session and a nested helper below it](docs/screenshots/helpers-light.png)

<details>
<summary>Dark theme</summary>

![A helper's terminal open beside the list, with its row under the parent session and a nested helper below it, in a dark theme](docs/screenshots/helpers-dark.png)

</details>

Switchboard is developed on macOS. It hasn't been tried on Linux, where its notifications and some scripts won't work yet.

## Requirements

- Emacs 30.1 or newer with SVG and dynamic module support. So far it has only been run on 31.1.
- [ghostel](https://melpa.org/#/ghostel), from MELPA. It needs a native module; see [First session](#first-session).
- At least one of `claude`, `codex` or `pi`.
- `git`.

Optional:

- `jq` keeps large hook payloads out of Emacs.
- `terminal-notifier` makes notifications clickable. Without it they come from `osascript`, and clicking them does nothing.
- `gh` shows pull request state, with its checks and reviews.
- [magit](https://magit.vc), for `D` in the list, and for `d` to show diffs in.
- [evil-ghostel](https://melpa.org/#/evil-ghostel), if you use evil.

```sh
brew install jq terminal-notifier gh
```

## Install

Switchboard doesn't bind any global keys itself. The bindings below are the suggested layout, so copy them or change them as you like.

| Key | Command | What it does |
| --- | --- | --- |
| `SPC e e` | `switchboard` | Show the session list |
| `SPC e c` | `switchboard-new` | Start a new session |
| `SPC e w` | `switchboard-toggle-focus` | Move between the list and the terminal |
| `SPC e n` | `switchboard-next-attention` | Go to the next session that needs you |
| `SPC e r` | `switchboard-resume-all` | Resume all sessions |
| `SPC e s` | `switchboard-shell` | Toggle a shell in the session's worktree |
| `SPC e z` | `switchboard-zoom` | Zoom the agent or its shell |
| `Cmd-{` | `switchboard-previous-session` | Go to the previous session |
| `Cmd-}` | `switchboard-next-session` | Go to the next session |
| `Cmd-Shift-Return` | `switchboard-zoom` | Zoom the agent or its shell |

### Doom

In `packages.el`:

```elisp
(package! switchboard
  :recipe (:host github :repo "arturopuente/switchboard"
           :files ("switchboard.el" "switchboard-hook.sh" "switchboard-pi.ts" "bin")))
```

Then run `doom sync`, and add the bindings to `config.el`:

```elisp
(map! "s-{" #'switchboard-previous-session
      "s-}" #'switchboard-next-session
      "s-S-<return>" #'switchboard-zoom)

(map! :leader
      (:prefix ("e" . "agents")
       :desc "Session list"         "e" #'switchboard
       :desc "List <-> terminal"    "w" #'switchboard-toggle-focus
       :desc "New session"          "c" #'switchboard-new
       :desc "Next needing you"     "n" #'switchboard-next-attention
       :desc "Resume all sessions"  "r" #'switchboard-resume-all
       :desc "Shell in worktree"    "s" #'switchboard-shell
       :desc "Zoom agent/shell"     "z" #'switchboard-zoom))
```

### Other setups

Add MELPA to `package-archives` first, so that ghostel can be installed. `SPC` is only a leader key in Doom and similar setups, so this uses the same letters under `C-c e`. With `use-package` (Emacs 30 or newer):

```elisp
(use-package switchboard
  :vc (:url "https://github.com/arturopuente/switchboard" :rev :newest)
  :bind (("C-c e e" . switchboard)
         ("C-c e w" . switchboard-toggle-focus)
         ("C-c e c" . switchboard-new)
         ("C-c e n" . switchboard-next-attention)
         ("C-c e r" . switchboard-resume-all)
         ("C-c e s" . switchboard-shell)
         ("C-c e z" . switchboard-zoom)
         ("s-{" . switchboard-previous-session)
         ("s-}" . switchboard-next-session)
         ("s-S-<return>" . switchboard-zoom)))
```

## macOS setup

**PATH.** Emacs started from the Dock doesn't get your shell's PATH, so it may not find `claude`, `codex` or `emacsclient`. Doom handles this with `doom env`. In other setups, use [exec-path-from-shell](https://github.com/purcell/exec-path-from-shell).

**Notifications.** `terminal-notifier` stays silent until macOS has asked you to allow it, and only launching it as an app brings up that prompt:

```sh
open -W -a "$(brew --prefix terminal-notifier)/terminal-notifier.app" \
  --args -title Switchboard -message "Notifications are on"
```

**Menu bar.** `M-x switchboard-menubar-mode` shows the sessions in the menu bar, for when other windows cover Emacs. The icon is a penguin whose belly shows the most urgent status: blue while sessions work, green when one finished with news, and red when one errored or its pull request needs fixing, with a count of the ones that need you or errored. When a session needs you, the whole icon turns red. Its menu lists every session, grouped as the list is, and picking one brings Emacs forward on it. It's a small Swift app that Emacs builds with `swiftc` the first time, so it needs the Command Line Tools (`xcode-select --install`), but no Apple developer account. It starts the first time the list opens, and quits when Emacs does. To keep it off, set `switchboard-menubar` to nil.

<p>
<img src="docs/screenshots/menubar-working.png" height="30" alt="The penguin with a blue belly: sessions are working">
&nbsp;
<img src="docs/screenshots/menubar-to-fix.png" height="30" alt="The penguin with a red belly: a pull request needs fixing">
&nbsp;
<img src="docs/screenshots/menubar-needs-you.png" height="30" alt="The penguin all red, with a count of 2: sessions need you">
</p>

<img src="docs/screenshots/menubar-menu.png" width="560" alt="The menu bar icon's menu, listing every session by project with its status and how long it's been in it">

**Cmd keys.** Inside its terminals, Switchboard maps Cmd keys such as Cmd-V for paste. See `switchboard-terminal-keys` to change them.

## Use

`M-x switchboard` opens the list. Press `c` to start a session and `?` to see every key.

To have Emacs open on the list when it starts without a file or directory to open, such as from the Dock, add this to your config. It's off by default.

```elisp
(setq switchboard-open-at-startup t)
```

![The new-session menu, with options for a worktree, name, first prompt and agent](docs/screenshots/new-session-light.png)

<details>
<summary>Dark theme</summary>

![The new-session menu, with options for a worktree, name, first prompt and agent, in a dark theme](docs/screenshots/new-session-dark.png)

</details>

Sessions use their own settings, so your global Claude Code and Codex configuration isn't changed. New worktrees go in `~/.worktrees/`; set `switchboard-worktree-directory` to change that. `P` removes worktrees no session uses: those, and any an agent made elsewhere for a project you have sessions in. A branch counts as merged once its pull request is, squashed or not, unless it has commits from after. `M-x customize-group RET switchboard` lists the other options.

**Codex.** Codex skips hooks until you trust them, so run `/hooks` in a Codex session once. You need to do this again if Switchboard's folder moves. Until then, Switchboard falls back to Codex's `notify`, which shows less detail.

## First session

The first time you start a session, ghostel asks what to do about its native module. Press `d` to download a pre-built one. The session's row already says READY at this point, and the agent starts once the download finishes.

To skip the question, add this to your config:

```elisp
(setq ghostel-module-auto-install 'download)
```

## What Switchboard adds to your agents

Switchboard changes how it starts each agent. These changes apply only to sessions it starts, and there's no setting to turn them off yet.

| Agent | What it adds |
| --- | --- |
| Claude Code | Hooks that report events, a line in the system prompt about `sb`, and permission to run `sb` without asking |
| Codex | Hooks and `notify` that report events, a line in its developer instructions about `sb`, and write access to Switchboard's request folder for `sb` |
| Pi | An extension that reports events, and a line in the system prompt about `sb` |

**Helpers.** Because of this, an agent can start other agents on its own, and under Claude Code it won't ask you first. Helpers can start helpers one level down, and a session and its helpers can have 10 running at once. Permission prompts still come to you, because `sb send` refuses to answer them.

**Your data.** Hook events go from the agent to Emacs on your machine. Switchboard itself sends nothing elsewhere, except that `gh` asks GitHub about each project's pull requests if you have it installed.

## Tests

```sh
./test.sh
```

## License

Apache-2.0. See [LICENSE](LICENSE).
