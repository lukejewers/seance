# seance

A small status board for Claude Code sessions running in
[ghostel](https://github.com/dakra/ghostel) buffers. No background server, no
terminal multiplexer: just ghostel, Claude Code hooks and `emacsclient`.

- `M-x seance` lists every agent with its status (blocked, done, working,
  idle), buffer, terminal title (the topic Claude Code sets), directory, how
  long it has been in that state and, for blocked agents, what it is waiting
  for. `RET` jumps to the agent.
- `M-x seance-launch` starts Claude Code or Pi in a new ghostel buffer at
  the current project's root. With a prefix argument, or outside a project,
  it asks you to pick a project first.
- `M-x seance-next` jumps to the agent that has waited longest: blocked
  ones first, then finished ones.
- `M-x seance-switch-to-agent` is `C-x b` for agents: it picks an agent
  buffer with `completing-read`, showing each agent's status, title and
  directory, most in need of attention first. Ghostel's own buffer pickers
  (`ghostel-list-buffers`, `ghostel-project`) show the agent's status too.
- The mode line shows `[2 blocked, 1 done]` when anything needs you.
- You get a message when an agent blocks or finishes while its buffer is not
  in the selected window. A finished agent goes back to idle once you look at
  its buffer.

## How it works

1. `seance-mode` adds a `ghostel-pre-spawn-hook` that gives each new
   ghostel terminal a unique `SEANCE_ID` environment variable.
2. `claude` started in that terminal inherits it, and so do its hooks.
3. `bin/seance-hook` (run by the Claude plugin in `hooks/hooks.json`, or by
   `pi/seance.ts`) trims the hook's JSON input with `jq` and sends it to
   Emacs with `emacsclient --eval '(seance-report ID JSON)'`.

| Hook event         | Status                                   |
|--------------------|------------------------------------------|
| `SessionStart`     | idle                                     |
| `UserPromptSubmit` | working                                  |
| `PostToolUse`      | working (clears blocked after approval)  |
| `Notification`     | blocked (the 60s `idle_prompt` is ignored) |
| `Stop`             | done                                     |
| `SessionEnd`       | removed from the board                   |

Claude sessions outside an seance-tagged ghostel buffer have no
`SEANCE_ID`, so the hook exits immediately. The hook always exits 0 and
times out after 5 seconds, so a missing Emacs server never blocks Claude.

## Requirements

- Emacs 29.1+, ghostel, `jq`, `timeout` (coreutils).
- An Emacs server. `seance-mode` starts one unless
  `seance-start-server` is nil.

## Install

Emacs:

```elisp
(use-package seance
  :load-path "~/projects/seance"
  :after ghostel
  :bind-keymap ("C-c a" . seance-command-map)
  :config
  (seance-mode 1))
```

`C-c a a` launches an agent, `C-c a b` switches to an agent, `C-c a C-b`
opens the board (like `C-x b` and `C-x C-b`) and `C-c a n` jumps to the
next agent. Only terminals spawned after `seance-mode` is on are tracked.

Agents started with `seance-launch` need nothing else: Claude Code gets this
checkout as a plugin (`--plugin-dir`) and Pi gets `pi/seance.ts` (`-e`) for
that session only.

To also track agents you start by hand in a ghostel terminal, install the
integrations once. They do nothing outside a seance-tagged terminal.

- Claude Code: the repo is its own plugin marketplace.

  ```sh
  claude plugin marketplace add lukejewers/seance
  claude plugin install seance@seance
  ```

- Pi: the repo is a Pi package.

  ```sh
  pi install git:github.com/lukejewers/seance
  ```

If you install them, set `seance-load-integrations` to nil so launched agents
don't load them twice.

## Customising

- `seance-agent-commands`: the agents `seance-launch` offers, as
  `(NAME PROGRAM ARGS...)`. Defaults to `claude` and `pi`. The program runs
  directly (no shell), so it must be on `exec-path`. Its buffer closes
  when the agent exits, unless `ghostel-kill-buffer-on-exit` is nil.
- `seance-load-integrations`: whether `seance-launch` passes the plugin and
  extension flags. Defaults to t.
- `seance-notify-function`: called with an `seance-agent` struct. The
  default echoes a message; swap in `notify-send` or `alert` if you like.
- `seance-notify-statuses`: defaults to `(blocked done)`.

## Development

```sh
make check
```

Byte-compiles with warnings as errors and runs the ERT suite, including
end-to-end runs of the hook script against a fake `emacsclient`.
