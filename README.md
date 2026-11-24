# seance

A small status board for Claude Code sessions running in
[ghostel](https://github.com/dakra/ghostel) buffers. No background server, no
terminal multiplexer: just ghostel, Claude Code hooks and `emacsclient`.

- `M-x seance` lists every agent with its status (blocked, done, working,
  idle), buffer, directory, how long it has been in that state and, for
  blocked agents, what it is waiting for. `RET` jumps to the agent.
- `M-x seance-next` jumps to the agent that has waited longest: blocked
  ones first, then finished ones.
- The mode line shows `[2 blocked, 1 done]` when anything needs you.
- You get a message when an agent blocks or finishes while its buffer is not
  in the selected window. A finished agent goes back to idle once you look at
  its buffer.

## How it works

1. `seance-mode` adds a `ghostel-pre-spawn-hook` that gives each new
   ghostel terminal a unique `SEANCE_ID` environment variable.
2. `claude` started in that terminal inherits it, and so do its hooks.
3. `bin/seance-hook` trims the hook's JSON input with `jq` and sends it to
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

`C-c a b` opens the board, `C-c a n` jumps to the next agent. Only terminals
spawned after `seance-mode` is on are tracked.

Claude Code: merge `hooks.json` into the `hooks` section of
`~/.claude/settings.json`.

## Customising

- `seance-notify-function`: called with an `seance-agent` struct. The
  default echoes a message; swap in `notify-send` or `alert` if you like.
- `seance-notify-statuses`: defaults to `(blocked done)`.

## Development

```sh
make check
```

Byte-compiles with warnings as errors and runs the ERT suite, including
end-to-end runs of the hook script against a fake `emacsclient`.
