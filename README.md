# seance

A status board for Claude Code and Pi sessions running in
[ghostel](https://github.com/dakra/ghostel) buffers. It uses Claude Code
hooks and `emacsclient`; there is no server or multiplexer to run.

- `M-x seance` lists each agent with its status (blocked, done, working,
  idle), buffer, topic (the terminal title Claude Code sets, or a Pi
  session's `/name`), model, context
  used (`52k 26%`), directory and time in its current state. A blocked
  agent shows what it is waiting for in place of its title. The board pops
  up at the bottom of the frame; `RET` visits the agent in the window you
  came from, `C-o` shows it in another window, `k` kills it and `q`
  closes the board. Also in the board: `a` launches a new agent in the
  current line's project, `N` moves to the next agent that is blocked or
  done, `t` shows the agent's transcript, `v` shows its directory in
  Magit (or Dired outside Git), `j` shows it in Dired, and `r` names or
  renames it.
- `M-x seance-control` fills the frame with a control screen: the board
  on top and one agent's terminal below it. In the board, `RET` shows the
  agent on the current line below and moves you into it; `C-o` shows it
  without leaving the board. `a`, `t`, `v` and `j` show what they open
  below the board too. Call `seance-control` again to put back the
  windows you had: from the agent, with that agent in the window you
  started from; from the board (or with `q` there), just as they were. It
  starts on the current buffer's agent, or else the one most in need of
  attention.
- `M-x seance-launch` starts Claude Code or Pi in a new ghostel buffer at
  the current project's root. With a prefix argument, or outside a project,
  it asks for a project. The buffer is named `*claude: PROJECT*` (a second
  one in the same project gets `<2>`) and keeps that name. With two prefix
  arguments it asks for a name to tell agents apart, giving
  `*pi: PROJECT (NAME)*`; `M-x rename-buffer` works at any time too.
- `M-x seance-next` visits the agent that has waited longest: blocked ones
  first, then finished ones.
- `M-x seance-switch-to-agent` picks an agent buffer with
  `completing-read`, showing status, title and directory, most urgent
  first. Ghostel's own pickers (`ghostel-list-buffers`, `ghostel-project`)
  also show agent status.
- `M-x seance-transcript-toggle` in an agent's buffer shows its
  conversation as Markdown in a read-only buffer, in the same window, at
  the latest reply. Your prompts are top-level headings, replies are under
  them, and each tool call is one line; thinking and tool output are left
  out. Toggle again, or press `q`, to go back to the agent; `g` rereads
  the conversation. It's read from the session file Claude Code or Pi keeps, so
  nothing is built while the agent is working. Set
  `seance-transcript-major-mode` to change the mode (by default
  `markdown-mode` if you have it). For Pi it follows the branch you're
  on, as `/tree` shows it.
- With `emacsclient` as your `$EDITOR`, pressing Ctrl+G in an agent's
  buffer opens the prompt in Emacs with the agent's transcript
  above it, so you can read back and copy from the conversation while you
  write. `C-x #` sends the prompt and closes the transcript. In the prompt,
  `C-c a t` hides or shows the transcript; set
  `seance-transcript-with-prompt` to nil to show it only when you ask.
- The mode line shows `[2 blocked, 1 done]` when an agent needs you.
- You get a message when an agent blocks or finishes and its buffer isn't
  in the selected window. A finished agent returns to idle once you view
  its buffer.

## How it works

1. `seance-mode` adds a `ghostel-pre-spawn-hook` that gives each new
   ghostel terminal a unique `SEANCE_ID` environment variable.
2. `claude` started in that terminal inherits it, and so do its hooks.
3. `bin/seance-hook` (run by the Claude plugin in `hooks/hooks.json`, or by
   `pi/seance.ts`) trims the hook's JSON input with `jq` and sends it to
   Emacs with `emacsclient --eval '(seance-report ID JSON)'`.

| Hook event           | Status                                      |
|----------------------|---------------------------------------------|
| `SessionStart`       | idle                                        |
| `UserPromptSubmit`   | working                                     |
| `PostToolUse`        | working (clears blocked after approval)     |
| `PostToolUseFailure` | working                                     |
| `Notification`       | blocked, when it asks for permission        |
| `Stop`               | done                                        |
| `StopFailure`        | done (the turn ended on an API error)       |
| `Interrupt` (Pi)     | idle (you aborted the run)                  |
| `SessionEnd`         | removed, unless after `/clear` or `/resume` |

Claude Code runs no hook when you interrupt a turn, so seance also
watches what you type into an agent's buffer. Esc or C-c sets a blocked or
working agent to idle, and any other key sets a blocked agent to working,
since you've answered its prompt. These are guesses; the agent's next hook
event replaces them. One case stays wrong: if you turn down a permission
prompt by picking "No" rather than pressing Esc, the agent shows as working
until you send it a new prompt.

Programs an agent runs inherit its `SEANCE_ID`, so an agent it starts
itself, such as `claude -p` in a script, reports under the same ID. Each
report carries the agent's process ID (`CLAUDE_PID` for Claude Code), and
Emacs ignores reports from another process while the agent's own is still
running.

Sessions outside a seance-tagged ghostel buffer have no `SEANCE_ID`, so the
hook exits immediately. It always exits 0 and times out after 5 seconds, so
a missing Emacs server never blocks the agent.

Hooks don't carry the model or context use, so those come from elsewhere:

- Claude Code: `bin/seance-statusline` runs as the session's status line.
  Claude Code passes it the model and context window usage after every
  message; it forwards changes to Emacs, then runs your own status line
  command so that still shows.
- Pi: `pi/seance.ts` reads `ctx.model` and `ctx.getContextUsage()` after
  every turn and on model switch.

Both columns are blank until the first reply, and again just after a
compaction.

## Requirements

- Emacs 29.1+, ghostel, `jq`, `timeout` (coreutils).
- An Emacs server. `seance-mode` starts one unless `seance-start-server`
  is nil.

## Install

```elisp
(use-package seance
  :vc (:url "https://github.com/lukejewers/seance")
  :after ghostel
  :bind-keymap ("C-c a" . seance-command-map)
  :config
  (seance-mode 1))
```

| Key         | Command                   |
|-------------|---------------------------|
| `C-c a a`   | `seance-launch`           |
| `C-c a b`   | `seance-switch-to-agent`  |
| `C-c a l`   | `seance-control`          |
| `C-c a C-b` | `seance` (the board popup) |
| `C-c a n`   | `seance-next`             |
| `C-c a t`   | `seance-transcript-toggle` |

Only terminals spawned after `seance-mode` is enabled are tracked.

Agents started with `seance-launch` need no further setup. For that session
only, Claude Code gets this checkout as a plugin (`--plugin-dir`) and
`bin/seance-statusline` as its status line (`--settings`, wrapping the
`statusLine` from your project or user settings); Pi gets `pi/seance.ts`
(`-e`).

### Agents started by hand

To track agents you start yourself in a ghostel terminal, install the
integrations once. They do nothing outside a seance-tagged terminal.

- Claude Code (the repo is its own plugin marketplace):

  ```sh
  claude plugin marketplace add lukejewers/seance
  claude plugin install seance@seance
  ```

- Pi (the repo is a Pi package):

  ```sh
  pi install git:github.com/lukejewers/seance
  ```

Then set `seance-load-integrations` to nil so launched agents don't load
them twice.

A plugin can't set a status line, so for the Model and Context columns,
point `statusLine` in `~/.claude/settings.json` at the wrapper, passing your
own status line command (if any) as its argument:

```json
"statusLine": {
  "type": "command",
  "command": "~/projects/seance/bin/seance-statusline '~/bin/my-statusline'"
}
```

## Customising

- `seance-agent-commands`: agents offered by `seance-launch`, as
  `(NAME PROGRAM ARGS...)`. Defaults to `claude` and `pi`. The program runs
  without a shell, so it must be on `exec-path`. Its buffer closes when the
  agent exits, unless `ghostel-kill-buffer-on-exit` is nil.
- `seance-launch-ask-name`: whether `seance-launch` always asks for a name
  to put in the buffer name, as with two prefix arguments. Default nil.
- `seance-load-integrations`: whether `seance-launch` passes the plugin and
  extension flags. Default t.
- `seance-claude-statusline`: whether `seance-launch` wraps Claude Code's
  status line to fill the Model and Context columns. Default t.
- `seance-notify-function`: called with a `seance-agent` struct. The default
  echoes a message; `notify-send` or `alert` work too.
- `seance-notify-statuses`: statuses that notify. Default `(blocked done)`.
- `seance-refresh-interval`: seconds between redraws of the board while
  it's shown, which keeps the Since column current. Default 10; nil
  redraws only when an agent reports something.

## Development

```sh
make check
```

Byte-compiles the package and tests with warnings as errors, then runs the
ERT suite, which includes end-to-end runs of the hook and status line
scripts against a fake `emacsclient`.
