# seance

A status board for Claude Code, Codex, Pi and Antigravity CLI (`agy`)
agents running in
[ghostel](https://github.com/dakra/ghostel) buffers. Agents report to
Emacs through hooks and `emacsclient`. There's nothing else to run.

![The control screen: the board above an agent's transcript](screenshot.png)

## Commands

- `seance` pops up the board: one line per agent with its status
  (blocked, done, working, idle), buffer, title, model, context used,
  directory and how long it's been in that state. A blocked agent shows
  what it's waiting for instead of its title.
- `seance-control` fills the frame with the board on top and an agent
  below. Anything you open from the board goes in the bottom window.
  Press `q` in the board to close it and stay in the window below, or
  run `seance-control` again to get your windows back.
- `seance-launch` starts an agent in a new ghostel buffer at the project
  root, asking for an optional name to give `*claude: PROJECT (NAME)*`
  or `*claude: PROJECT*`. `C-u` asks for a project. With
  `seance-launch-ask-name` set to nil, `C-u C-u` asks for a name.
- `seance-next` jumps to the agent that has waited longest. Blocked
  agents come before finished ones.
- `seance-switch-to-agent` picks an agent with `completing-read`, most
  urgent first. Ghostel's own buffer pickers show status too.
- `seance-transcript-toggle` swaps an agent's terminal for its
  conversation as read-only Markdown. Prompts are headings and tool calls
  are one line each. Thinking and tool output are left out. `q` goes back
  to the agent and `g` rereads the conversation. For Pi it follows the
  branch you're on. Antigravity's and Codex's transcripts are there once
  you've sent the first prompt.

The mode line shows `[2 blocked, 1 done]` when agents need you. You also
get a message when an agent you're not looking at blocks or finishes. A
finished agent goes back to idle once you look at it.

If `$EDITOR` is `emacsclient`, Ctrl+G in an agent opens its prompt in
Emacs with the transcript above it. `C-x #` sends the prompt. `C-c a t`
hides or shows the transcript.

## Board keys

| Key   | Action                                              |
|-------|-----------------------------------------------------|
| `RET` | Visit the agent                                     |
| `o`   | Show the agent, staying on the board (also `C-o`)   |
| `N`   | Move to the next blocked or finished agent          |
| `a`   | Launch an agent in this agent's project             |
| `t`   | Show the transcript                                 |
| `v`   | Magit status for the agent's directory, or Dired    |
| `j`   | Dired for the agent's directory                     |
| `r`   | Rename the agent                                    |
| `k`   | Kill the agent                                      |
| `g`   | Refresh                                             |
| `q`   | Close the board                                     |

From the popup, `RET`, `a`, `t`, `v` and `j` close the board and open in
the window you came from. `v` and `j` use the agent's current directory,
which may be a worktree. `a` uses the directory the agent was launched in.

## Install

Requires Emacs 29.1+, ghostel, `jq` and `timeout`.

```elisp
(use-package seance
  :vc (:url "https://github.com/lukejewers/seance")
  :after ghostel
  :bind-keymap ("C-c a" . seance-command-map)
  :config
  (seance-mode 1))
```

| Key         | Command                    |
|-------------|----------------------------|
| `C-c a a`   | `seance-launch`            |
| `C-c a b`   | `seance-switch-to-agent`   |
| `C-c a l`   | `seance-control`           |
| `C-c a C-b` | `seance`                   |
| `C-c a n`   | `seance-next`              |
| `C-c a t`   | `seance-transcript-toggle` |

`seance-mode` starts an Emacs server if one isn't running. It only tracks
terminals opened after it's turned on.

Agents started with `seance-launch` need no other setup. Claude Code gets
this repo as a plugin and `bin/seance-statusline` as its status line, for
that session only. Codex gets `bin/seance-hook` as its hooks through `-c`.
Codex runs a hook only once you've trusted it, so the first time it says
"Hooks need review" for seance's 8 hooks: review them, or pick "Trust all
and continue". It remembers, until the hooks change. `/hooks` in Codex
shows them again.
Pi gets `pi/seance.ts`. Antigravity gets
`bin/seance-statusline` as its status line through `--settings`, wrapping
yours from `~/.gemini/antigravity-cli/settings.json` if you have one.

### Agents started by hand

To track agents you start yourself in a ghostel terminal, install the
integrations once. Outside a seance terminal they do nothing.

```sh
claude plugin marketplace add lukejewers/seance
claude plugin install seance@seance
pi install git:github.com/lukejewers/seance
```

Then set `seance-load-integrations` to nil so launched agents don't load
them twice.

Plugins can't set a status line, so to get the Model and Context columns,
point `statusLine` in `~/.claude/settings.json` at the wrapper. Pass your
own status line command, if you have one:

```json
"statusLine": {
  "type": "command",
  "command": "~/projects/seance/bin/seance-statusline '~/bin/my-statusline'"
}
```

For Codex, add the hooks to `~/.codex/hooks.json`, then trust them in
`/hooks`. Start Codex with `--no-daemon` (see [How it works](#how-it-works)).

```json
{
  "hooks": {
    "SessionStart": [{"hooks": [{"type": "command", "command": "~/projects/seance/bin/seance-hook codex"}]}],
    "UserPromptSubmit": [{"hooks": [{"type": "command", "command": "~/projects/seance/bin/seance-hook codex"}]}],
    "PermissionRequest": [{"hooks": [{"type": "command", "command": "~/projects/seance/bin/seance-hook codex"}]}],
    "PostToolUse": [{"hooks": [{"type": "command", "command": "~/projects/seance/bin/seance-hook codex"}]}],
    "PostModelRequest": [{"hooks": [{"type": "command", "command": "~/projects/seance/bin/seance-hook codex", "async": true}]}],
    "Stop": [{"hooks": [{"type": "command", "command": "~/projects/seance/bin/seance-hook codex"}]}],
    "Interrupt": [{"hooks": [{"type": "command", "command": "~/projects/seance/bin/seance-hook codex", "timeout": 3}]}],
    "SessionEnd": [{"hooks": [{"type": "command", "command": "~/projects/seance/bin/seance-hook codex", "timeout": 3}]}]
  }
}
```

Antigravity reports only through its status line, so for `agy` that's
the whole integration. Add this to `~/.gemini/antigravity-cli/settings.json`.
`stack_with_default` keeps agy's own status line. If you have a status line
command of your own, pass it as above instead.

```json
"statusLine": {
  "type": "command",
  "command": "~/projects/seance/bin/seance-statusline",
  "stack_with_default": true
}
```

## Options

- `seance-agent-commands`: agents `seance-launch` offers, as
  `(NAME PROGRAM ARGS...)`. Default `claude`, `codex`, `pi` and `agy`.
  Run without a shell, so the program must be on `exec-path`.
- `seance-launch-ask-name`: always ask for a name. Default t.
- `seance-load-integrations`: pass the plugin and extension flags when
  launching. Default t.
- `seance-claude-statusline`: wrap Claude Code's status line when
  launching. Default t.
- `seance-notify-function`: called with the agent. Default echoes a
  message.
- `seance-notify-statuses`: which statuses notify. Default
  `(blocked done)`.
- `seance-refresh-interval`: seconds between board redraws. Default 10.
  Nil redraws only when an agent reports.
- `seance-transcript-major-mode`: mode for transcripts. Default
  `markdown-mode` if installed.
- `seance-transcript-with-prompt`: show the transcript above Ctrl+G
  prompts. Default t.
- `seance-start-server`: start an Emacs server. Default t.

## How it works

`seance-mode` gives each new ghostel terminal a `SEANCE_ID` environment
variable. The agent and its hooks inherit it. `bin/seance-hook` sends
each hook event to Emacs with `emacsclient --eval '(seance-report ID
JSON)'`. Outside a seance terminal there's no ID, so the hook exits
straight away. It always exits 0 and times out after 5 seconds, so a
missing Emacs never holds up the agent.

| Hook event                  | Status                                      |
|-----------------------------|---------------------------------------------|
| `SessionStart`              | idle                                        |
| `UserPromptSubmit`          | working                                     |
| `PostToolUse`               | working                                     |
| `PostToolUseFailure`        | working                                     |
| `Notification`              | blocked, if it's asking for permission      |
| `PermissionRequest` (Codex) | blocked                                     |
| `Stop`                      | done                                        |
| `StopFailure`               | done                                        |
| `Interrupt` (Pi, Codex)     | idle                                        |
| `SessionEnd`                | removed, except after `/clear` or `/resume` |

Claude Code has no hook for interrupts, so seance also watches your keys.
Esc or C-c marks the agent idle, and any other key marks a blocked agent
working. The next hook event corrects these guesses. One case stays wrong:
answering "No" to a permission prompt leaves the agent marked working
until you send it something.

A `claude -p` started by an agent inherits its ID. Reports carry the
process ID, so Emacs ignores the child while the agent itself is running.

Codex can run sessions in a shared background server, which a Codex in
another terminal may have started. That server wouldn't have this
terminal's `SEANCE_ID` to give the hooks, so `seance-launch` starts Codex
with `--no-daemon`. Codex's process ID comes from the hook's parent.
Codex sets the terminal title to its directory, so its Title column stays
blank unless a permission prompt is showing.

Antigravity has hooks, but none for permission prompts, and seance
can't load them for one session. Instead `bin/seance-statusline` reports
the agent state from agy's status line: working while it's busy, blocked
while a tool approval is showing, and done when it goes back to idle.
The status line runs at most every 300ms, so a very short turn may not
show as working. Antigravity has no session end either, so an agent you
quit stays on the board until you kill its buffer. It sets no terminal
title, so the Title column shows its conversation title instead.

Claude Code's hooks don't include the model or context use. For Claude
Code these come from `bin/seance-statusline`, which forwards them to Emacs
and then runs your own status line. For Pi, `pi/seance.ts` reads them
after each turn. For Codex, `bin/seance-hook` takes them from each model
request, using Codex's model cache for the model's name and context window.
Both columns are blank until the first reply and just after a compaction.

## Development

```sh
make check
```

Byte-compiles with warnings as errors, then runs the tests.
