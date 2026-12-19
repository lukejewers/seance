;;; seance.el --- Status board for AI agents running in ghostel -*- lexical-binding: t; -*-

;; Author: Luke Jewers
;; Version: 0.1.0
;; Package-Requires: ((emacs "29.1"))
;; Keywords: tools, processes

;;; Commentary:

;; Tracks Claude Code, Codex, Pi and Antigravity CLI sessions running in
;; ghostel buffers.  Each ghostel terminal gets a SEANCE_ID environment
;; variable when it spawns.  Claude Code and Codex hooks run
;; bin/seance-hook, which reports lifecycle events back to Emacs with
;; emacsclient.  Antigravity
;; reports through its status line, bin/seance-statusline.  Agents show
;; up in a board buffer, a mode-line lighter and notifications.  See
;; README.md.

;;; Code:

(require 'cl-lib)
(require 'project)
(require 'seq)
(require 'server)
(require 'subr-x)
(require 'hl-line)
(require 'tabulated-list)

(defvar ghostel-pre-spawn-hook)
(defvar ghostel-title)
(defvar ghostel-annotation-function)
(defvar ghostel-buffer-name-function)
(declare-function ghostel-mode "ghostel")
(declare-function ghostel-exec "ghostel" (buffer program &optional args identity))
(declare-function ghostel--on-user-input "ghostel")
(declare-function magit-toplevel "magit-git" (&optional directory))
(declare-function magit-status-setup-buffer "magit-status" (&optional directory))

(defgroup seance nil
  "Status board for AI agents running in ghostel."
  :group 'tools
  :prefix "seance-")

(defcustom seance-notify-statuses '(blocked done)
  "Statuses that call `seance-notify-function' when an agent enters them."
  :type '(set (const blocked) (const done) (const working) (const idle)))

(defcustom seance-notify-function #'seance-notify-message
  "Function called with an `seance-agent' that needs attention.
It is only called when the agent's buffer is not in the selected window."
  :type 'function)

(defcustom seance-buffer-name "*seance*"
  "Name of the board buffer."
  :type 'string)

(defcustom seance-refresh-interval 10
  "Seconds between redraws of the board while it is shown.
The redraw keeps the Since column current between agent events.  Nil
redraws only when an agent reports something."
  :type '(choice (const :tag "Only on agent events" nil) number))

(defcustom seance-start-server t
  "Whether `seance-mode' starts the Emacs server for emacsclient."
  :type 'boolean)

(defcustom seance-agent-commands '(("claude" "claude")
                                   ("codex" "codex")
                                   ("pi" "pi")
                                   ("agy" "agy"))
  "Agents `seance-launch' can start.
Each element is (NAME PROGRAM ARGS...).  PROGRAM is looked up in
`exec-path' and run directly, without a shell."
  :type '(alist :key-type (string :tag "Name")
                :value-type (repeat :tag "Program and arguments" string)))

(defcustom seance-load-integrations t
  "Whether `seance-launch' loads seance's agent integrations itself.
When non-nil, Claude Code gets this checkout as a plugin with
--plugin-dir, Codex gets bin/seance-hook as its hooks with -c, Pi gets
pi/seance.ts with -e and the Antigravity CLI gets bin/seance-statusline
as its status line with --settings, so launched agents report to the
board without installing anything.  Codex runs a hook only once you
have trusted it, which it asks about the first time.
Turn this off if you have installed the integrations and do not want
them loaded twice."
  :type 'boolean)

(defcustom seance-claude-statusline t
  "Whether `seance-launch' wraps Claude Code's status line.
When non-nil, and `seance-load-integrations' is too, Claude Code runs
bin/seance-statusline as its status line command.  That reports the
model and how much of the context window is used to the board, then
runs the status line command from your Claude settings, if any, so the
status line looks the same as before."
  :type 'boolean)

(defcustom seance-launch-ask-name nil
  "Whether `seance-launch' always asks for a name for the new agent.
The name goes in the buffer name, as \"*pi: project (NAME)*\", to tell
agents in the same project apart.  An empty answer leaves it out.  When
nil, `seance-launch' asks only with two prefix arguments."
  :type 'boolean)

(defconst seance--root
  (file-name-directory (or load-file-name buffer-file-name default-directory))
  "Directory holding seance.el and its agent integrations.")

(defface seance-blocked '((t :inherit error))
  "Face for agents waiting on you.")

(defface seance-done '((t :inherit success))
  "Face for agents that finished while you were elsewhere.")

(defface seance-working '((t :inherit warning))
  "Face for agents that are working.")

(defface seance-idle '((t :inherit shadow))
  "Face for idle agents.")

(cl-defstruct (seance-agent (:constructor seance-agent-create))
  id buffer status message cwd changed context-tokens context-percent model pid
  transcript title)

(defvar seance--agents (make-hash-table :test #'equal)
  "Agents keyed by SEANCE_ID.")

(defvar seance--next-id 0
  "Last SEANCE_ID handed to a terminal.")

(defvar-local seance--id nil
  "SEANCE_ID of the terminal in this buffer.")
(put 'seance--id 'permanent-local t)

(defun seance--status-rank (status)
  "Return STATUS's sort rank, lowest for most in need of attention."
  (pcase status
    ('blocked 0)
    ('done 1)
    ('working 2)
    ('idle 3)
    (_ 4)))

(defconst seance--blocking-notifications
  '(nil "permission_prompt" "worker_permission_prompt" "ui_prompt")
  "Notification types that mean the agent is waiting on you.
Claude Code also notifies for things that need nothing from you, such
as a finished login or an answered MCP question.  nil is for agents that
send no type; ui_prompt is Pi's.")

(defconst seance--agy-working-states '("working" "tool_use" "reviewing")
  "Antigravity CLI agent states in which the agent is busy.")

(defun seance--agy-status (event previous)
  "Return the status implied by Antigravity status line EVENT, or nil.
PREVIOUS is the agent's status before EVENT, nil for a new agent.  The
status line says only what the agent is doing now, so going from busy
to idle means it has finished.  nil leaves the status as it is."
  (let ((state (alist-get 'agent_state event)))
    (cond ((alist-get 'tool_confirmation_pending event) 'blocked)
          ((member state seance--agy-working-states) 'working)
          ((memq previous '(working blocked))
           (and (member state '("idle" "error")) 'done))
          ((not previous) 'idle))))

(defun seance--event-status (event &optional previous)
  "Return the status implied by hook EVENT, or nil to ignore it.
EVENT is an alist parsed from Claude Code or Codex hook input, or from the
Antigravity CLI's status line, which needs PREVIOUS, the agent's
status before EVENT.  The status `ended' means the session is over."
  (pcase (alist-get 'hook_event_name event)
    ("AgyState" (seance--agy-status event previous))
    ("SessionStart" 'idle)
    ("UserPromptSubmit" 'working)
    ((or "PostToolUse" "PostToolUseFailure")
     (unless (alist-get 'agent_id event) 'working))
    ("PermissionRequest" 'blocked)
    ("Notification" (and (member (alist-get 'notification_type event)
                                 seance--blocking-notifications)
                         'blocked))
    ((or "Stop" "StopFailure") 'done)
    ("Interrupt" 'idle)
    ;; After /clear or /resume the same process starts a new session.
    ("SessionEnd" (unless (member (alist-get 'reason event) '("clear" "resume"))
                    'ended))))

(defun seance-report (id json)
  "Record the hook or status line event JSON for the terminal tagged ID.
Called by bin/seance-hook and bin/seance-statusline through
emacsclient.  Returns t if the agent is tracked once JSON is recorded,
changed or not, so the status line stops sending the same report."
  (let* ((event (json-parse-string json :object-type 'alist
                                   :null-object nil :false-object nil))
         (agent (gethash id seance--agents))
         (status (seance--event-status event (and agent (seance-agent-status agent)))))
    (unless (seance--foreign-p agent event)
      (let ((changed nil))
        (when status
          (setq changed (seance--update id agent status event)
                agent (gethash id seance--agents)))
        (when (and agent (seance--update-info agent event))
          (setq changed t))
        (when changed
          (seance--refresh)))
      (and agent t))))

(defun seance--foreign-p (agent event)
  "Return non-nil if EVENT is not from AGENT.
Programs the agent runs inherit its terminal's SEANCE_ID, so an agent
it starts, such as `claude -p', reports under the same ID.  EVENT's
pid tells them apart.  A new process takes over the ID once the
agent's own process has exited."
  (when-let* ((own (and agent (seance-agent-pid agent)))
              (pid (alist-get 'pid event)))
    (and (/= pid own) (process-attributes own) t)))

(defun seance--display-text (value)
  "Return VALUE, a string, safe to show on one line, or nil if not a string.
Control characters, line breaks included, and bidirectional formatting
characters become spaces.  Agents, and the programs and models behind
them, choose titles and messages, and these characters could otherwise
break the board's rows or reorder what it shows."
  (and (stringp value)
       (replace-regexp-in-string
        "[\u0000-\u001f\u007f-\u009f\u061c\u200e\u200f\u202a-\u202e\u2066-\u2069]"
        " " value t t)))

(defun seance--update-info (agent event)
  "Record the model and context use in EVENT for AGENT.
EVENT carries them as model_name, context_tokens and context_percent,
any of which may be null when unknown.  A SessionStart event without
the context fields clears the context use.  Also records EVENT's
title, for agents that set no terminal title, and its
transcript_path, which the board does not show.  Returns non-nil if
that changed anything shown on the board."
  (let ((model (assq 'model_name event))
        (tokens (assq 'context_tokens event))
        (percent (assq 'context_percent event))
        (title (assq 'title event))
        (transcript (alist-get 'transcript_path event))
        (changed nil))
    (when (stringp transcript)
      (setf (seance-agent-transcript agent) transcript))
    (cl-macrolet ((set-text (place field)
                    `(when ,field
                       (let ((text (seance--display-text (cdr ,field))))
                         (unless (equal ,place text)
                           (setf ,place text
                                 changed t))))))
      (set-text (seance-agent-title agent) title)
      (set-text (seance-agent-model agent) model))
    (when (or tokens percent
              (equal (alist-get 'hook_event_name event) "SessionStart"))
      (unless (and (eql (seance-agent-context-tokens agent) (cdr tokens))
                   (eql (seance-agent-context-percent agent) (cdr percent)))
        (setf (seance-agent-context-tokens agent) (cdr tokens)
              (seance-agent-context-percent agent) (cdr percent)
              changed t)))
    changed))

(defun seance--buffer-for-id (id &optional agent)
  "Return the live buffer whose terminal is tagged ID, or nil."
  (let ((known (and agent (seance-agent-buffer agent))))
    (if (and (buffer-live-p known)
             (equal (buffer-local-value 'seance--id known) id))
        known
      (seq-find (lambda (buffer) (equal (buffer-local-value 'seance--id buffer) id))
                (buffer-list)))))

(defun seance--buffer-agent (&optional buffer)
  "Return the agent in BUFFER, or the current buffer, or nil."
  (when-let* ((id (buffer-local-value 'seance--id (or buffer (current-buffer)))))
    (gethash id seance--agents)))

(defun seance--watching-p (buffer)
  "Return non-nil if BUFFER is shown in the selected window."
  (eq buffer (window-buffer (selected-window))))

(defun seance--update (id agent status event)
  "Set the agent tagged ID to STATUS, using details from hook EVENT.
AGENT is the existing `seance-agent' for ID, or nil.  Returns non-nil
if anything shown on the board changed; the caller redraws the board."
  (let ((buffer (seance--buffer-for-id id agent)))
    (if (or (eq status 'ended) (not buffer))
        (when agent
          (remhash id seance--agents)
          t)
      (let* ((changed (not agent))
             (agent (or agent
                        (puthash id (seance-agent-create :id id) seance--agents)))
             (watching (seance--watching-p buffer))
             (status (if (and (eq status 'done) watching) 'idle status))
             (old-message (seance-agent-message agent)))
        (with-current-buffer buffer
          (setq-local ghostel-annotation-function #'seance--annotation))
        (setf (seance-agent-buffer agent) buffer
              (seance-agent-pid agent) (or (alist-get 'pid event)
                                           (seance-agent-pid agent)))
        (when-let* ((cell (assq 'cwd event)))
          (let ((cwd (and (stringp (cdr cell)) (cdr cell))))
            (unless (equal (seance-agent-cwd agent) cwd)
              (setf (seance-agent-cwd agent) cwd)
              (setq changed t))))
        (let ((status-changed (seance--set-status agent status
                                                  (alist-get 'message event))))
          (when (or status-changed
                    (not (equal old-message (seance-agent-message agent))))
            (setq changed t))
          (when (and status-changed
                     (memq status seance-notify-statuses)
                     (not watching))
            (funcall seance-notify-function agent)))
        changed))))

(defun seance--set-status (agent status &optional message)
  "Set AGENT to STATUS, and return non-nil if that changed its status.
MESSAGE says what a blocked agent is waiting for; other statuses
have none."
  (setf (seance-agent-message agent) (and (eq status 'blocked)
                                         (seance--display-text message)))
  (unless (eq status (seance-agent-status agent))
    (setf (seance-agent-status agent) status
          (seance-agent-changed agent) (float-time))
    t))

(defun seance--note-input (&rest _)
  "Update the agent in this buffer for the key being sent to it.
Runs after `ghostel--on-user-input', which ghostel calls for every
key it sends to the terminal.  Claude Code runs no hook when you
interrupt a turn, so Esc or C-c sets a blocked or working agent idle,
and any other key sets a blocked agent working, as you have answered
its prompt.  The agent's next hook event overrides either guess."
  (when-let* ((agent (seance--buffer-agent))
              (status (seance-agent-status agent))
              (new (if (or (eq this-command 'ghostel-send-C-c)
                           (memq last-command-event '(escape 27 3)))
                       (and (memq status '(blocked working)) 'idle)
                     (and (eq status 'blocked) 'working)))
              ((seance--set-status agent new)))
    (seance--refresh)))

(defun seance--status-face (status)
  "Return the face for STATUS."
  (pcase status
    ('blocked 'seance-blocked)
    ('done 'seance-done)
    ('working 'seance-working)
    (_ 'seance-idle)))

(defun seance--status-label (agent)
  "Return AGENT's status as a propertized string."
  (let ((status (seance-agent-status agent)))
    (propertize (symbol-name status) 'face (seance--status-face status))))

(defun seance--agent-live-p (agent)
  "Return non-nil if AGENT's buffer has not been killed."
  (buffer-live-p (seance-agent-buffer agent)))

(defun seance--agent-launch-directory (agent)
  "Return the directory AGENT was launched in."
  (buffer-local-value 'default-directory (seance-agent-buffer agent)))

(defun seance--agent-cwd-label (agent)
  "Return AGENT's working directory for display, or the empty string."
  (seance--display-text (abbreviate-file-name (or (seance-agent-cwd agent) ""))))

(defconst seance--generic-titles '("Claude Code" "pi")
  "Terminal titles that say nothing about what the agent is doing.")

(defun seance-notify-message (agent)
  "Echo that AGENT needs attention."
  (message "%s%s: %s%s"
           (buffer-name (seance-agent-buffer agent))
           (let ((title (seance--agent-title agent)))
             (if (or (string-empty-p title) (member title seance--generic-titles))
                 ""
               (format " (%s)" (seance--truncate title))))
           (seance--status-label agent)
           (if-let* ((text (seance-agent-message agent)))
               (concat " - " text)
             "")))

(defun seance--agent< (a b)
  "Return non-nil if agent A needs attention before agent B."
  (let ((rank-a (seance--status-rank (seance-agent-status a)))
        (rank-b (seance--status-rank (seance-agent-status b))))
    (if (= rank-a rank-b)
        (< (seance-agent-changed a) (seance-agent-changed b))
      (< rank-a rank-b))))

(defun seance--sorted-agents ()
  "Return agents with live buffers, most in need of attention first."
  (sort (seq-filter #'seance--agent-live-p
                    (hash-table-values seance--agents))
        #'seance--agent<))

(defvar seance--lighter ""
  "Cached mode-line lighter for `seance-mode'.")

(defun seance--mode-line ()
  "Return the mode-line lighter for `seance-mode'."
  (let ((blocked 0) (done 0))
    (maphash (lambda (_id agent)
               (when (seance--agent-live-p agent)
                 (pcase (seance-agent-status agent)
                   ('blocked (cl-incf blocked))
                   ('done (cl-incf done)))))
             seance--agents)
    (let ((parts (delq nil
                       (list (when (> blocked 0)
                               (propertize (format "%d blocked" blocked)
                                           'face 'seance-blocked))
                             (when (> done 0)
                               (propertize (format "%d done" done)
                                           'face 'seance-done))))))
      (if parts
          (concat " [" (string-join parts ", ") "]")
        ""))))

(defun seance--format-age (seconds)
  "Return SECONDS as a short age such as 42s, 5m, 3h or 2d."
  (let ((seconds (max 0 (floor seconds))))
    (cond ((< seconds 60) (format "%ds" seconds))
          ((< seconds 3600) (format "%dm" (/ seconds 60)))
          ((< seconds 86400) (format "%dh" (/ seconds 3600)))
          (t (format "%dd" (/ seconds 86400))))))

(defun seance--clean-title (title)
  "Return the topic in terminal TITLE, or \"\" if it has none.
Claude Code starts its title with a spinner or \"✳\", which this
drops.  Pi's title is \"π - NAME - DIR\", or \"π - DIR\" until the
session has a name, so this returns NAME or \"\"."
  (cond ((not (stringp title)) "")
        ((string-match "\\`\\(?:π\\|pi\\) - \\(.+\\)\\'" title)
         (string-join (butlast (split-string (match-string 1 title) " - ")) " - "))
        (t (replace-regexp-in-string "\\`[^[:alnum:][:space:]]\\{1,2\\} +" "" title))))

(defun seance--agent-title (agent)
  "Return the terminal title of AGENT's buffer, or the empty string.
The Antigravity CLI sets no terminal title, and Codex's is only the
name of its directory, so without one this is the conversation title
the agent reported, if any."
  (let ((title (seance--clean-title
                (seance--display-text (with-current-buffer (seance-agent-buffer agent)
                                        (and (boundp 'ghostel-title) ghostel-title))))))
    (if (or (string-empty-p title)
            (equal title (file-name-nondirectory
                          (directory-file-name (seance--agent-directory agent)))))
        (or (seance-agent-title agent) "")
      title)))

(defun seance--truncate (string)
  "Return STRING cut to 40 columns, to keep a notification short."
  (truncate-string-to-width string 40 nil nil t))

(defun seance--agent-summary (agent)
  "Return what AGENT is blocked on, or else its terminal title."
  (or (seance-agent-message agent) (seance--agent-title agent)))

(defun seance--annotation ()
  "Return the current buffer's agent status for ghostel's buffer pickers.
The value of `ghostel-annotation-function' in tracked buffers."
  (when-let* ((agent (seance--buffer-agent)))
    (seance--status-label agent)))

(defun seance--format-tokens (tokens)
  "Return TOKENS as a short count such as 812, 52k or 1.2M."
  (cond ((< tokens 1000) (format "%d" tokens))
        ((< tokens 999500) (format "%dk" (round tokens 1000)))
        (t (format "%.1fM" (/ tokens 1e6)))))

(defun seance--format-context (agent)
  "Return AGENT's context use such as \"52k 26%\", or the empty string."
  (let ((tokens (seance-agent-context-tokens agent))
        (percent (seance-agent-context-percent agent)))
    (string-join (delq nil (list (and (numberp tokens) (seance--format-tokens tokens))
                                 (and (numberp percent) (format "%d%%" (round percent)))))
                 " ")))

(defconst seance--directory-width 20
  "Width of the board's Directory column.")

(defun seance--truncate-left (string width)
  "Return STRING cut from the left to WIDTH columns, marked with \"…\".
For a directory, the end of the path says most."
  (let ((length (string-width string)))
    (if (<= length width)
        string
      (concat "…" (truncate-string-to-width string length (- length (1- width)))))))

(defun seance--entry (agent)
  "Return the `tabulated-list-entries' entry for AGENT."
  (list (seance-agent-id agent)
        (vector (seance--status-label agent)
                (buffer-name (seance-agent-buffer agent))
                (or (seance-agent-model agent) "")
                (seance--format-context agent)
                (seance--truncate-left (seance--agent-cwd-label agent)
                                       seance--directory-width)
                (seance--format-age (- (float-time) (seance-agent-changed agent)))
                (seance--agent-summary agent))))

(defun seance--populate ()
  "Fill `tabulated-list-entries' with the current agents."
  (setq tabulated-list-entries (mapcar #'seance--entry (seance--sorted-agents))))

(defun seance--redraw-board (board)
  "Refill the rows of BOARD, the board buffer."
  (with-current-buffer board
    (when (derived-mode-p 'seance-list-mode)
      (seance--populate)
      ;; From the board's window, if it is shown, so that the window's
      ;; point stays on the same agent when another window is selected.
      (save-selected-window
        (when-let* ((window (get-buffer-window board t)))
          (select-window window 'norecord))
        (tabulated-list-print t)
        ;; hl-line moves its overlay only after a command, not a redraw.
        (when hl-line-mode
          (hl-line-highlight))))))

(defun seance--board ()
  "Return the board buffer, set up and filled with the current agents."
  (let ((board (get-buffer-create seance-buffer-name)))
    (with-current-buffer board
      ;; Every time, so the column layout matches this version of the code.
      (seance-list-mode))
    (seance--redraw-board board)
    board))

(defun seance--refresh ()
  "Redraw the board, fit its popup to the agents, and update mode lines."
  (setq seance--lighter (seance--mode-line))
  (when-let* ((board (get-buffer seance-buffer-name)))
    (seance--redraw-board board)
    ;; Not the control screen's board, as resizing it would resize the
    ;; agent's terminal below, and the agent would redraw its screen.
    (dolist (window (get-buffer-window-list board nil t))
      (when (window-parameter window 'seance-popup)
        (seance--fit-board window))))
  (force-mode-line-update t))

(defvar seance--refresh-timer nil
  "Timer that redraws the board while it is shown.")

(defun seance--refresh-tick ()
  "Redraw the board if it is shown; stop the timer once it is killed.
Only agent events add or remove rows, so this leaves the popup's size
alone, in case you have resized it."
  (let ((board (get-buffer seance-buffer-name)))
    (cond ((not board) (seance--stop-refresh-timer))
          ((get-buffer-window board t) (seance--redraw-board board)))))

(defun seance--stop-refresh-timer ()
  "Stop redrawing the board on a timer."
  (when seance--refresh-timer
    (cancel-timer seance--refresh-timer)
    (setq seance--refresh-timer nil)))

(defun seance--fit-board (window &optional divisor)
  "Shrink or grow WINDOW to fit the board, up to 1/DIVISOR of the frame.
DIVISOR defaults to 2, for half the frame."
  (fit-window-to-buffer window (/ (frame-height (window-frame window))
                                  (or divisor 2))))

(defconst seance--agent-display-action
  (append display-buffer--same-window-action '((category . comint)))
  "How `seance-launch' and `seance-switch-to-agent' show an agent.")

(defun seance--line-agent ()
  "Return the live agent on the current line of the board, or nil."
  (when-let* ((agent (gethash (tabulated-list-get-id) seance--agents))
              ((seance--agent-live-p agent)))
    agent))

(defun seance--agent-lines (pred)
  "Return the starts of the board's lines whose agent satisfies PRED, in order."
  (let ((lines nil))
    (save-excursion
      (goto-char (point-min))
      (while (not (eobp))
        (when-let* ((agent (seance--line-agent))
                    ((funcall pred agent)))
          (push (point) lines))
        (forward-line 1)))
    (nreverse lines)))

(defun seance--needs-attention-p (agent)
  "Return non-nil if AGENT is blocked or has finished."
  (memq (seance-agent-status agent) '(blocked done)))

(defun seance--list-agent ()
  "Return the live agent on the current line of the board."
  (or (seance--line-agent)
      (user-error "No agent on this line")))

(defun seance--list-buffer ()
  "Return the buffer of the live agent on the current line of the board."
  (seance-agent-buffer (seance--list-agent)))

(defun seance-list-kill ()
  "Kill the agent on the current line, after confirming."
  (interactive)
  (let ((buffer (seance--list-buffer)))
    (when (yes-or-no-p (format "Kill agent in %s? " (buffer-name buffer)))
      ;; Already confirmed, so skip the running-process query.
      (let ((kill-buffer-query-functions nil))
        (kill-buffer buffer))
      (seance--refresh))))

(defun seance--control-target ()
  "Return the agent window below the board, if this is the control screen."
  (let ((window (window-parameter nil 'seance-control)))
    (and (window-live-p window) window)))

(defun seance--leave-board ()
  "Select the window that things picked from the board should show in.
From the control screen's board, select the window below it and return
non-nil.  From the board popup, close it, going back to the window it
was called from.  Elsewhere, do nothing."
  (if-let* ((target (seance--control-target)))
      (progn (select-window target) t)
    (when (window-parameter nil 'seance-popup)
      (quit-window))
    nil))

(defun seance--show-agent (buffer &optional action)
  "Show agent BUFFER and select its window, never in the board's window.
From the control screen's board, show it in the window below the
board.  From the board popup, close the popup first.  Otherwise, or
after closing the popup, call `pop-to-buffer' with ACTION."
  (if (seance--leave-board)
      (progn
        (set-window-buffer nil buffer)
        ;; As `pop-to-buffer' would, so callers can go on in BUFFER.
        (set-buffer buffer))
    (pop-to-buffer buffer action)))

(defun seance-list-next-attention ()
  "Move to the next agent that is blocked or done, wrapping around."
  (interactive)
  (let ((lines (seance--agent-lines #'seance--needs-attention-p)))
    (if (not lines)
        (message "No agents need attention")
      (goto-char (or (seq-find (lambda (pos) (> pos (line-end-position))) lines)
                     (car lines))))))

(defun seance-list-transcript ()
  "Show the transcript of the agent on the current line, at its end.
On the control screen, show it in the window below the board.  In the
transcript, \\[seance-transcript-toggle] goes to the agent."
  (interactive)
  (let ((buffer (seance--open-transcript
                 (seance--list-buffer))))
    (seance--show-agent buffer display-buffer--same-window-action)
    ;; After display, which may restore the window's old point.
    (goto-char (point-max))))

(defun seance--agent-directory (agent)
  "Return AGENT's working directory, or else where it was launched."
  (or (seance-agent-cwd agent)
      (seance--agent-launch-directory agent)))

(defun seance--open-in-agent-directory (open)
  "Call OPEN with the current line's agent's directory, off the board.
On the control screen, what OPEN shows goes in the window below the
board; from the popup, in the window the board was called from."
  (let ((directory (file-name-as-directory
                    (seance--agent-directory (seance--list-agent)))))
    (seance--leave-board)
    ;; Here, like RET, though from a terminal Magit uses another window,
    ;; which on the control screen is the board.
    (let ((display-buffer-overriding-action '(display-buffer-same-window)))
      (funcall open directory))))

(defun seance-list-status ()
  "Show the version control status of the current line's agent's directory.
That is Magit's status buffer when Magit is installed and the directory
is in a Git repository, and otherwise Dired.  On the control screen,
show it in the window below the board."
  (interactive)
  (seance--open-in-agent-directory
   (lambda (directory)
     (if (and (require 'magit nil t)
              (magit-toplevel directory))
         (magit-status-setup-buffer directory)
       (dired directory)))))

(defun seance-list-dired ()
  "Show the current line's agent's directory in Dired.
On the control screen, show it in the window below the board."
  (interactive)
  (seance--open-in-agent-directory #'dired))

(defconst seance--buffer-name-regexp
  "\\`\\*\\(.+?\\)\\(?: (\\(.*\\))\\)?\\*\\(?:<[0-9]+>\\)?\\'"
  "Matches an agent buffer's name, \"*AGENT: PROJECT (NAME)*\".
Group 1 is \"AGENT: PROJECT\" and group 2 is NAME, if it has one.")

(defun seance--agent-buffer-name (base name)
  "Return the buffer name for an agent with BASE \"AGENT: PROJECT\" and NAME.
NAME is left out when it is nil or blank."
  (let ((name (and name (string-trim name))))
    (if (and name (not (string-empty-p name)))
        (format "*%s (%s)*" base name)
      (format "*%s*" base))))

(defun seance--split-agent-buffer-name (buffer)
  "Return (BASE . NAME) from agent BUFFER's name.
This is the reverse of `seance--agent-buffer-name'.  NAME is nil if the
buffer has none."
  (let ((old (buffer-name buffer)))
    (if (string-match seance--buffer-name-regexp old)
        (cons (match-string 1 old) (match-string 2 old))
      (cons (string-trim old "\\*" "\\*") nil))))

(defun seance-list-rename (buffer name)
  "Give agent BUFFER the name NAME, as `seance-launch' would have.
A blank NAME takes the name off.  Interactively, rename the agent on
the current line."
  (interactive
   (let ((buffer (seance--list-buffer)))
     (list buffer
           (read-string "Name (empty for none): "
                        (cdr (seance--split-agent-buffer-name buffer))))))
  (let ((transcript (get-buffer (seance--transcript-buffer-name buffer))))
    (with-current-buffer buffer
      (rename-buffer (seance--agent-buffer-name
                      (car (seance--split-agent-buffer-name buffer)) name)
                     t))
    ;; Keep the transcript's name in step, or `t' would make another.
    (when transcript
      (with-current-buffer transcript
        (rename-buffer (seance--transcript-buffer-name buffer) t))))
  (seance--refresh))

(defun seance-list-visit ()
  "Switch to the agent on the current line.
On the control screen, show it in the window below the board and
select that window."
  (interactive)
  (seance--show-agent (seance--list-buffer)
                      display-buffer--same-window-action))

(defun seance-list-display ()
  "Show the agent on the current line in another window, staying here.
On the control screen, show it in the window below the board."
  (interactive)
  (let ((buffer (seance--list-buffer)))
    (if-let* ((target (seance--control-target)))
        (set-window-buffer target buffer)
      (display-buffer buffer '(nil (inhibit-same-window . t))))))

(defun seance-list-launch ()
  "Launch a new agent, like `seance-launch'.
The project defaults to that of the agent on the current line.  On the
control screen, the new agent shows in the window below the board."
  (interactive)
  (let* ((agent (seance--line-agent))
         (default-directory (if agent
                                (seance--agent-launch-directory agent)
                              default-directory)))
    (call-interactively #'seance-launch)))

(defun seance-list-quit ()
  "Close the board.
On the control screen, close the board window and select the window
below it."
  (interactive)
  (if-let* ((target (seance--control-target)))
      (let ((board (current-buffer)))
        (delete-window)
        (bury-buffer board)
        (select-window target))
    (quit-window)))

(defvar-keymap seance-list-mode-map
  :parent tabulated-list-mode-map
  "RET" #'seance-list-visit
  "a" #'seance-list-launch
  "N" #'seance-list-next-attention
  "t" #'seance-list-transcript
  "v" #'seance-list-status
  "j" #'seance-list-dired
  "r" #'seance-list-rename
  "o" #'seance-list-display
  "C-o" #'seance-list-display
  "k" #'seance-list-kill
  "q" #'seance-list-quit)

(define-derived-mode seance-list-mode tabulated-list-mode "Seance"
  "Major mode for the agent board."
  (setq tabulated-list-format `[("Status" 8 nil)
                                ("Buffer" 32 nil)
                                ("Model" 14 nil)
                                ("Context" 9 nil)
                                ("Directory" ,seance--directory-width nil)
                                ("Since" 6 nil)
                                ("Title" 0 nil)])
  (setq tabulated-list-padding 1)
  (hl-line-mode 1)
  (add-hook 'tabulated-list-revert-hook #'seance--populate nil t)
  (tabulated-list-init-header)
  (when (and seance-refresh-interval (not seance--refresh-timer))
    (setq seance--refresh-timer
          (run-with-timer seance-refresh-interval seance-refresh-interval
                          #'seance--refresh-tick))))

;;;###autoload
(defun seance ()
  "Pop up the agent board at the bottom of the frame, like `bs-show'.
Visiting an agent closes the board and shows the agent in the window
it was called from.  Customize `display-buffer-alist' to place the
board elsewhere."
  (interactive)
  (let ((board (seance--board)))
    (let* ((windows (window-list nil 'no-minibuf))
           (window (display-buffer board '((display-buffer-reuse-window
                                            display-buffer-at-bottom)
                                           (window-height . seance--fit-board)))))
      (when window
        (unless (memq window windows)
          (set-window-parameter window 'seance-popup t))
        (select-window window)))))

;;; Control screen

(defun seance--control-board-window ()
  "Return the control screen's board window in the selected frame, or nil."
  (seq-find (lambda (window) (window-parameter window 'seance-control))
            (window-list nil 'no-minibuf)))

;;;###autoload
(defun seance-control ()
  "Fill the frame with the agent board above one agent's terminal.
In the board, RET shows the agent on the current line in the window
below and selects it, and C-o shows it there without leaving the
board.  The agent shown first is the current buffer's, if it is an
agent, or else the one most in need of attention.

Called again, leave the control screen with `seance-control-quit'."
  (interactive)
  (if (seance--control-board-window)
      (seance-control-quit)
    (let ((agent (or (seance--buffer-agent) (car (seance--sorted-agents))))
          (configuration (current-window-configuration))
          (board (seance--board)))
      ;; Side windows included; `seance-control-quit' brings them back.
      (let ((ignore-window-parameters t))
        (delete-other-windows))
      ;; This window may have been the board's popup.
      (set-window-parameter nil 'seance-popup nil)
      (set-window-dedicated-p nil nil)
      (let* ((agent-window (selected-window))
             (board-window (split-window agent-window nil 'above)))
        (set-window-buffer board-window board)
        (set-window-parameter board-window 'seance-control agent-window)
        (set-window-parameter board-window 'seance-control-configuration
                              configuration)
        (select-window board-window)
        (goto-char (point-min))
        (when agent
          (set-window-buffer agent-window (seance-agent-buffer agent))
          (when-let* ((line (car (seance--agent-lines
                                  (lambda (other) (eq other agent))))))
            (goto-char line)))
        (when hl-line-mode
          (hl-line-highlight))
        (seance--fit-board board-window 3)))))

(defun seance-control-quit ()
  "Leave the control screen, putting back the windows it replaced.
From the window below the board, keep what it shows: select it where
those windows already show it, or else show it in the window that was
selected."
  (interactive)
  (when-let* ((board (seance--control-board-window)))
    (let ((keep (unless (eq board (selected-window))
                  (window-buffer))))
      (set-window-configuration
       (window-parameter board 'seance-control-configuration))
      (when keep
        (if-let* ((window (get-buffer-window keep)))
            (select-window window)
          (switch-to-buffer keep nil t))))))

;;;###autoload
(defun seance-next ()
  "Switch to the agent that has waited longest for attention.
Blocked agents come before agents that have finished."
  (interactive)
  (if-let* ((agent (seq-find (lambda (agent)
                               (and (seance--needs-attention-p agent)
                                    (not (eq (seance-agent-buffer agent) (current-buffer)))))
                             (seance--sorted-agents))))
      (seance--show-agent (seance-agent-buffer agent))
    (message "No agents need attention")))

(defun seance--read-json-file (file)
  "Return the JSON object in FILE as an alist, or nil if it can't be read.
Only a readable regular file of up to 1 MiB is read: a project's settings
come from its repository, which could make one a pipe, a device or a
huge file to hang Emacs."
  (when (seance--safe-file-p file (* 1024 1024))
    (ignore-errors
      (with-temp-buffer
        (insert-file-contents file)
        (json-parse-buffer :object-type 'alist
                           :null-object :null :false-object :false)))))

(defun seance--safe-file-p (file &optional max-size)
  "Return non-nil if FILE is a readable regular file, of at most MAX-SIZE bytes.
Reading a pipe or a device such as /dev/zero would never finish."
  (and (file-regular-p file)
       (file-readable-p file)
       (or (not max-size)
           (when-let* ((attrs (file-attributes (file-truename file))))
             (<= (file-attribute-size attrs) max-size)))))

(defun seance--statusline-setting (statusline &optional extra)
  "Return STATUSLINE, a statusLine setting, wrapped in bin/seance-statusline.
The command becomes bin/seance-statusline, given STATUSLINE's own
command, if any, to run.  STATUSLINE's other keys, such as padding,
are kept.  Without a command of its own, EXTRA, an alist, is added."
  (let* ((command (alist-get 'command statusline))
         (own (and (stringp command) (not (string-empty-p command))))
         (extra (unless own extra))
         (wrapper (shell-quote-argument
                   (expand-file-name "bin/seance-statusline" seance--root))))
    `((type . "command")
      ,@(seq-remove (lambda (entry)
                      (memq (car entry) `(type command ,@(mapcar #'car extra))))
                    statusline)
      ,@extra
      (command . ,(if own
                      (concat wrapper " " (shell-quote-argument command))
                    wrapper)))))

(defun seance--statusline-settings (files &optional extra)
  "Return --settings JSON wrapping the first statusLine found in FILES.
EXTRA is passed to `seance--statusline-setting'."
  (let ((statusline
         (seq-some (lambda (file)
                     (let ((s (alist-get 'statusLine (seance--read-json-file file))))
                       (and (consp s) s)))
                   files)))
    (json-serialize
     `((statusLine . ,(seance--statusline-setting statusline extra)))
     :null-object :null :false-object :false)))

(defun seance--claude-settings (directory)
  "Return the --settings JSON that wraps the status line in DIRECTORY.
Looks in the project's local and shared settings, then the user's."
  (let ((config (or (getenv "CLAUDE_CONFIG_DIR") "~/.claude")))
    (seance--statusline-settings
     (list (expand-file-name ".claude/settings.local.json" directory)
           (expand-file-name ".claude/settings.json" directory)
           (expand-file-name "settings.json" config)))))

(defconst seance--codex-hooks
  '(("SessionStart") ("UserPromptSubmit") ("PermissionRequest")
    ("PostToolUse") ("PostModelRequest" . "async=true") ("Stop")
    ;; Codex waits at most 1 second for these unless told otherwise.
    ("Interrupt" . "timeout=3") ("SessionEnd" . "timeout=3"))
  "Codex hook events that report to seance, each with extra handler settings.
PostModelRequest only brings the context use, so it need not hold up
the agent.")

(defun seance--toml-string (string)
  "Return STRING as a TOML basic string."
  ;; JSON's string escapes are all valid in TOML.
  (substring (json-serialize (vector string)) 1 -1))

(defun seance--codex-args ()
  "Return the arguments that give Codex bin/seance-hook as its hooks.
The hooks go in as -c config overrides, for this session only.  Codex
runs them only once you have trusted them, which it asks about when
it starts and then remembers.  --no-daemon keeps the session out of Codex's
shared background server: one started in another terminal would run
the hooks without this terminal's SEANCE_ID."
  (let ((command (seance--toml-string
                  (concat (shell-quote-argument
                           (expand-file-name "bin/seance-hook" seance--root))
                          " codex"))))
    (cons "--no-daemon"
          (mapcan (lambda (hook)
                    (list "-c"
                          (format "hooks.%s=[{hooks=[{type=\"command\",command=%s%s}]}]"
                                  (car hook) command
                                  (if (cdr hook) (concat "," (cdr hook)) ""))))
                  seance--codex-hooks))))

(defun seance--integration-args (program &optional directory)
  "Return arguments that load seance's integration into PROGRAM.
PROGRAM is matched by its file name: claude, codex, pi, or agy for the
Antigravity CLI.  DIRECTORY is where it will run, used to find Claude
Code's project settings.  Returns nil for other programs, or when the
integration files are missing."
  (pcase (file-name-nondirectory program)
    ("claude"
     (when (file-exists-p (expand-file-name ".claude-plugin/plugin.json" seance--root))
       (append (list "--plugin-dir" (directory-file-name seance--root))
               (and seance-claude-statusline
                    (list "--settings"
                          (seance--claude-settings
                           (or directory default-directory)))))))
    ("codex" (seance--codex-args))
    ("pi"
     (let ((extension (expand-file-name "pi/seance.ts" seance--root)))
       (when (file-exists-p extension)
         (list "-e" extension))))
    ((or "agy" "antigravity")
     (list "--settings"
           (seance--statusline-settings
            (list (expand-file-name "~/.gemini/antigravity-cli/settings.json"))
            '((stack_with_default . t)))))))

(defvar seance--agent-history nil
  "Minibuffer history of agent names for `seance-launch'.")

(defun seance--read-agent ()
  "Read the name of an agent in `seance-agent-commands'."
  (let ((default (or (car seance--agent-history)
                     (caar seance-agent-commands))))
    (completing-read (format-prompt "Agent" default)
                     seance-agent-commands nil t nil
                     'seance--agent-history default)))

(defun seance--launch-directory (&optional choose)
  "Return the directory to launch an agent in.
That is the current project's root, unless CHOOSE is non-nil or there
is no current project, in which case ask for a project."
  (or (and (not choose)
           (when-let* ((project (project-current)))
             (project-root project)))
      (project-prompt-project-dir)))

;;;###autoload
(defun seance-launch (agent directory &optional name)
  "Start AGENT in a new ghostel terminal in DIRECTORY.
AGENT is a name in `seance-agent-commands'.  The buffer is named
\"*AGENT: PROJECT*\", or \"*AGENT: PROJECT (NAME)*\" when NAME is a
non-empty string, and keeps that name.  Interactively, DIRECTORY is the
current project's root; with one prefix argument, or outside a project,
choose a project.  Ask for NAME when `seance-launch-ask-name' is
non-nil, or with two prefix arguments, which also keep the current
project.
Returns the new buffer."
  (interactive (list (seance--read-agent)
                     (seance--launch-directory (equal current-prefix-arg '(4)))
                     (and (or seance-launch-ask-name
                              (equal current-prefix-arg '(16)))
                          (read-string "Name (optional): "))))
  (unless (fboundp 'ghostel-exec)
    (require 'ghostel))
  (let* ((command (or (cdr (assoc agent seance-agent-commands))
                      (user-error "Unknown agent: %s" agent)))
         (directory (file-name-as-directory (expand-file-name directory)))
         (project (file-name-nondirectory (directory-file-name directory)))
         (buffer (generate-new-buffer
                  (seance--agent-buffer-name (format "%s: %s" agent project)
                                             name))))
    (with-current-buffer buffer
      (setq default-directory directory)
      ;; Before display, so `display-buffer-alist' rules can match the mode.
      (ghostel-mode)
      ;; Keep the name fixed, whatever the user's ghostel setting.
      (setq-local ghostel-buffer-name-function nil))
    ;; Display first, so the terminal is sized to its window.
    (seance--show-agent buffer seance--agent-display-action)
    (condition-case err
        (ghostel-exec buffer (car command)
                      (append (and seance-load-integrations
                                   (seance--integration-args (car command) directory))
                              (cdr command)))
      ((error quit)
       (kill-buffer buffer)
       (signal (car err) (cdr err))))
    buffer))

(defun seance--tag-terminal ()
  "Give the terminal about to spawn in this buffer a fresh SEANCE_ID."
  (when (and seance--id (gethash seance--id seance--agents))
    (remhash seance--id seance--agents)
    (seance--refresh))
  (setq seance--id (number-to-string (cl-incf seance--next-id)))
  (setenv "SEANCE_ID" seance--id))

(defun seance--forget-current-buffer ()
  "Stop tracking the agent in the buffer being killed."
  (when (and seance--id (gethash seance--id seance--agents))
    (remhash seance--id seance--agents)
    (seance--refresh)))

(defun seance--mark-seen (&rest _)
  "Mark a finished agent idle once its buffer is selected."
  (when-let* ((agent (seance--buffer-agent (window-buffer (selected-window))))
              ((eq (seance-agent-status agent) 'done)))
    (seance--set-status agent 'idle)
    (seance--refresh)))

(defun seance--read-agent-buffer (prompt)
  "Read the name of an agent buffer with PROMPT and return the buffer.
Candidates are ordered by need for attention, and annotated with the
agent's status, terminal title and directory.  The default is the first
one that is not the current buffer."
  (let* ((agents (or (seance--sorted-agents) (user-error "No agents")))
         (table (mapcar (lambda (agent)
                          (cons (buffer-name (seance-agent-buffer agent)) agent))
                        agents))
         (width (apply #'max (mapcar (lambda (entry) (string-width (car entry)))
                                     table)))
         (annotate
          (lambda (name)
            (when-let* ((agent (cdr (assoc name table))))
              (concat (make-string (- (1+ width) (string-width name)) ?\s)
                      (string-pad (seance--status-label agent) 8)
                      (truncate-string-to-width (seance--agent-summary agent) 40
                                                nil ?\s t)
                      "  "
                      (seance--agent-cwd-label agent)))))
         (collection
          (lambda (string pred action)
            (if (eq action 'metadata)
                `(metadata (category . buffer)
                           (annotation-function . ,annotate)
                           (display-sort-function . identity)
                           (cycle-sort-function . identity))
              (complete-with-action action table string pred))))
         (default (car (or (seq-find (lambda (entry)
                                       (not (eq (seance-agent-buffer (cdr entry))
                                                (current-buffer))))
                                     table)
                           (car table))))
         (name (completing-read (format-prompt prompt default)
                                collection nil t nil nil default)))
    (seance-agent-buffer (cdr (assoc name table)))))

;;;###autoload
(defun seance-switch-to-agent (buffer)
  "Switch to the agent BUFFER.
Interactively, choose from the tracked agents, the ones most in need of
attention first."
  (interactive (list (seance--read-agent-buffer "Agent")))
  (seance--show-agent buffer seance--agent-display-action))

;;; Transcripts

(defcustom seance-transcript-major-mode
  (if (fboundp 'markdown-mode) 'markdown-mode 'text-mode)
  "Major mode for transcript buffers, which hold Markdown."
  :type 'function)

(defvar-local seance--transcript-source nil
  "The agent buffer whose conversation this transcript buffer shows.")

(defvar-keymap seance-transcript-mode-map
  "q" #'seance-transcript-toggle
  "g" #'seance-transcript-refresh)

(define-minor-mode seance-transcript-mode
  "Minor mode for an agent's transcript buffer.
\\<seance-transcript-mode-map>\\[seance-transcript-toggle] goes back to \
the agent and \\[seance-transcript-refresh] rereads the conversation."
  :lighter " Transcript")

(defconst seance--tool-input-keys
  '(command file_path path pattern url query description prompt skill
            CommandLine AbsolutePath TargetFile Path DirectoryPath SearchPath
            Query Url Pattern toolSummary paths)
  "Tool inputs that best describe a tool call, most telling first.")

(defun seance--read-json-lines (file &optional regexp)
  "Return the JSON objects on the lines of FILE, as alists, in order.
When REGEXP is non-nil, only parse lines it matches.  Lines that don't
parse are skipped, so a line still being written is too."
  (with-temp-buffer
    (insert-file-contents file)
    (goto-char (point-min))
    (let ((objects nil))
      (while (if regexp
                 (re-search-forward regexp nil t)
               (not (eobp)))
        (beginning-of-line)
        (let ((end (line-end-position)))
          (when-let* ((object (ignore-errors
                                (json-parse-buffer :object-type 'alist
                                                   :array-type 'list
                                                   :null-object nil
                                                   :false-object nil))))
            (push object objects))
          (goto-char end)
          (forward-line 1)))
      (nreverse objects))))

(defun seance--transcript-prompt (content)
  "Return what the user wrote in message CONTENT, or nil if nothing.
CONTENT is a string or a list of content blocks.  Tool results, and
the markup Claude Code records for slash commands, give nil."
  (let ((text (string-trim
               (if (stringp content)
                   content
                 (mapconcat (lambda (block)
                              (if (equal (alist-get 'type block) "text")
                                  (or (alist-get 'text block) "")
                                ""))
                            content "\n\n")))))
    (unless (or (string-empty-p text)
                (string-match-p "\\`<\\(?:command-\\|local-command-\\)" text))
      text)))

(defun seance--claude-transcript (file)
  "Return the conversation in Claude Code transcript FILE as items.
See `seance--insert-transcript' for the items."
  (let ((items nil))
    (dolist (entry (seance--read-json-lines
                    file "\"type\":\"\\(?:user\\|assistant\\)\""))
      (let ((content (alist-get 'content (alist-get 'message entry))))
        (unless (or (alist-get 'isSidechain entry)
                    (alist-get 'isMeta entry)
                    (alist-get 'isCompactSummary entry))
          (pcase (alist-get 'type entry)
            ("user"
             (when-let* ((prompt (seance--transcript-prompt content)))
               (push (if (string-prefix-p "[Request interrupted" prompt)
                         '(note "Interrupted")
                       (list 'prompt prompt))
                     items)))
            ("assistant"
             (dolist (block (and (listp content) content))
               (pcase (alist-get 'type block)
                 ("text" (push (list 'text (alist-get 'text block)) items))
                 ("tool_use" (push (list 'tool (alist-get 'name block)
                                         (alist-get 'input block))
                                   items)))))))))
    (nreverse items)))

(defun seance--error-note (text)
  "Return the transcript note for an error, with message TEXT if a string."
  (list 'note (if (stringp text) (concat "Error: " text) "Error")))

(defun seance--pi-branch (entries)
  "Return the entries on the current branch of Pi session ENTRIES.
Pi keeps every branch of a session in one file, linked by parentId,
and the last entry is where you are.  Walk back from it to the root."
  (let ((by-id (make-hash-table :test #'equal))
        (leaf nil))
    (dolist (entry entries)
      (when-let* ((id (alist-get 'id entry))
                  ((not (equal (alist-get 'type entry) "session"))))
        (puthash id entry by-id)
        (setq leaf entry)))
    (let ((branch nil)
          (seen (make-hash-table :test #'equal)))
      (while (and leaf (not (gethash (alist-get 'id leaf) seen)))
        (puthash (alist-get 'id leaf) t seen)
        (push leaf branch)
        (setq leaf (gethash (alist-get 'parentId leaf) by-id)))
      branch)))

(defun seance--pi-transcript (file)
  "Return the conversation in Pi session FILE as items.
See `seance--insert-transcript' for the items."
  (let ((items nil))
    (dolist (entry (seance--pi-branch (seance--read-json-lines file)))
      (when (equal (alist-get 'type entry) "message")
        (let* ((message (alist-get 'message entry))
               (content (alist-get 'content message)))
          (pcase (alist-get 'role message)
            ("user"
             (when-let* ((prompt (seance--transcript-prompt content)))
               (push (list 'prompt prompt) items)))
            ("assistant"
             (dolist (block (and (listp content) content))
               (pcase (alist-get 'type block)
                 ("text" (push (list 'text (alist-get 'text block)) items))
                 ("toolCall" (push (list 'tool (alist-get 'name block)
                                         (alist-get 'arguments block))
                                   items))))
             (pcase (alist-get 'stopReason message)
               ("aborted" (push '(note "Interrupted") items))
               ("error" (push (seance--error-note (alist-get 'errorMessage message))
                              items))))))))
    (nreverse items)))

(defun seance--agy-argument (value)
  "Return Antigravity tool argument VALUE decoded.
The transcript holds each argument as JSON in a string, such as
\"\\\"make test\\\"\", so decode the string when it parses."
  (or (and (stringp value)
           (ignore-errors (json-parse-string value :null-object nil
                                             :false-object nil)))
      value))

(defun seance--agy-prompt (content)
  "Return what the user wrote in Antigravity user input CONTENT, or nil.
The CLI wraps it in <USER_REQUEST> and adds metadata after it."
  (when (stringp content)
    (let* ((open "<USER_REQUEST>")
           (start (string-search open content))
           (end (and start (string-search "</USER_REQUEST>" content start))))
      (seance--transcript-prompt
       (if end
           (substring content (+ start (length open)) end)
         content)))))

(defun seance--agy-transcript (file)
  "Return the conversation in Antigravity CLI transcript FILE as items.
See `seance--insert-transcript' for the items.  Each line is a step;
tool output and other steps are left out."
  (let ((items nil))
    (dolist (step (seance--read-json-lines
                   file "\"type\":\"\\(?:USER_INPUT\\|PLANNER_RESPONSE\\)\""))
      (pcase (alist-get 'type step)
        ("USER_INPUT"
         (when-let* ((prompt (seance--agy-prompt (alist-get 'content step))))
           (push (list 'prompt prompt) items)))
        ("PLANNER_RESPONSE"
         (let ((text (alist-get 'content step)))
           (when (stringp text)
             (push (list 'text text) items)))
         (dolist (call (alist-get 'tool_calls step))
           (push (list 'tool (alist-get 'name call)
                       (mapcar (lambda (arg)
                                 (cons (car arg) (seance--agy-argument (cdr arg))))
                               (alist-get 'args call)))
                 items))))
      (when (member (alist-get 'status step) '("CANCELED" "CANCELLED"))
        (push '(note "Interrupted") items)))
    (nreverse items)))

(defun seance--codex-command (command)
  "Return Codex COMMAND, a string or a list of arguments, as one string.
Codex runs commands through a shell, as (\"/bin/zsh\" \"-lc\" SCRIPT),
so that gives SCRIPT."
  (cond ((stringp command) command)
        ((and (= (length command) 3)
              (member (nth 1 command) '("-c" "-lc")))
         (nth 2 command))
        (t (combine-and-quote-strings (seq-filter #'stringp command)))))

(defun seance--codex-item (item)
  "Return the transcript item for Codex thread ITEM, or nil to leave it out.
See `seance--insert-transcript' for the items."
  (pcase (alist-get 'type item)
    ("UserMessage"
     (when-let* ((prompt (seance--transcript-prompt (alist-get 'content item))))
       (list 'prompt prompt)))
    ("AgentMessage"
     (list 'text (mapconcat (lambda (block)
                              (if (member (alist-get 'type block) '("Text" "text"))
                                  (or (alist-get 'text block) "")
                                ""))
                            (alist-get 'content item) "\n\n")))
    ("CommandExecution"
     (list 'tool "Shell"
           `((command . ,(seance--codex-command (alist-get 'command item))))))
    ("FileChange"
     (list 'tool "Edit"
           `((paths . ,(mapconcat (lambda (change)
                                    (abbreviate-file-name (symbol-name (car change))))
                                  (alist-get 'changes item) ", ")))))
    ("McpToolCall"
     (list 'tool (or (alist-get 'tool item) "MCP") (alist-get 'arguments item)))
    ("WebSearch" (list 'tool "WebSearch" item))))

(defun seance--codex-transcript (file)
  "Return the conversation in Codex rollout FILE as items.
See `seance--insert-transcript' for the items.  Codex records each
finished prompt, reply and tool call as an item_completed event;
tool output, reasoning and the model's raw input are left out."
  (let ((items nil))
    (dolist (line (seance--read-json-lines
                   file "\"type\":\"\\(?:item_completed\\|turn_aborted\\|error\\)\""))
      (let ((event (alist-get 'payload line)))
        (when (equal (alist-get 'type line) "event_msg")
          (pcase (alist-get 'type event)
            ("item_completed"
             (when-let* ((item (seance--codex-item (alist-get 'item event))))
               (push item items)))
            ("turn_aborted" (push '(note "Interrupted") items))
            ("error" (push (seance--error-note (alist-get 'message event)) items))))))
    (nreverse items)))

(defun seance--transcript-kind (file)
  "Return which agent wrote transcript FILE: claude, codex, pi or agy.
Pi sessions start with a header, Codex rollouts with session metadata
and Antigravity steps with an index."
  (with-temp-buffer
    (insert-file-contents file nil 0 200)
    (cond ((looking-at-p "{\"type\":\"session\"") 'pi)
          ((looking-at-p "{\"step_index\"") 'agy)
          ((re-search-forward "\\`{[^{]*\"type\":\"session_meta\"" nil t) 'codex)
          (t 'claude))))

(defun seance--transcript (file)
  "Return (AGENT . ITEMS): who replies in transcript FILE, and what was said."
  (pcase (seance--transcript-kind file)
    ('pi (cons "Pi" (seance--pi-transcript file)))
    ('agy (cons "Antigravity" (seance--agy-transcript file)))
    ('codex (cons "Codex" (seance--codex-transcript file)))
    (_ (cons "Claude" (seance--claude-transcript file)))))

(defun seance--tool-summary (name input)
  "Return a one-line summary of a call to tool NAME with INPUT, an alist."
  (let* ((detail (and (consp input)
                      (seq-some (lambda (key)
                                  (let ((value (alist-get key input)))
                                    (and (stringp value)
                                         (not (string-empty-p value))
                                         value)))
                                seance--tool-input-keys)))
         (first-line (and detail
                          (if-let* ((nl (string-search "\n" detail)))
                              (substring detail 0 nl)
                            detail)))
         (summary (concat name
                          (and first-line
                               (concat ": " (truncate-string-to-width
                                             first-line 100 nil nil t))))))
    (if (string-search "`" summary)
        (format "`` %s ``" summary)
      (format "`%s`" summary))))

(defun seance--insert-transcript (agent items)
  "Insert a conversation with AGENT as Markdown at point.
ITEMS are, in order, (prompt TEXT) for what you wrote, (text TEXT) and
\(tool NAME INPUT) for the agent's replies and tool calls, and (note
TEXT) for things such as an interruption.  Each prompt is a level-one
heading, so outline commands move between turns.  Replies are under a
level-two heading naming AGENT, with each tool call as a one-line list
item."
  (let ((last nil))                     ; nil, text or tool
    (cl-flet ((put (kind &rest strings)
                (when (and (eq last 'tool) (not (eq kind 'tool)))
                  (insert "\n"))
                (apply #'insert strings)
                (setq last kind))
              (reply ()
                (unless last
                  (insert "## " agent "\n\n"))))
      (dolist (item items)
        (pcase item
          (`(prompt ,text)
           (put nil "# You\n\n" text "\n\n"))
          (`(text ,text)
           (let ((text (string-trim (or text ""))))
             (unless (string-empty-p text)
               (reply)
               (put 'text text "\n\n"))))
          (`(tool ,name ,input)
           (reply)
           (put 'tool "- " (seance--tool-summary name input) "\n"))
          (`(note ,text)
           (put 'text "*" text "*\n\n")))))
    (when (eq last 'tool)
      (insert "\n"))))

(defun seance--agy-transcript-path (file)
  "Return where Antigravity CLI transcript FILE really is.
The CLI's status line names the Antigravity app's data directory,
~/.gemini/antigravity, rather than its own, ~/.gemini/antigravity-cli.
Return FILE in the CLI's directory when it is only there."
  (let ((cli (and (stringp file)
                  (replace-regexp-in-string "/\\.gemini/antigravity/brain/"
                                            "/.gemini/antigravity-cli/brain/"
                                            file t t))))
    (if (and cli (not (equal cli file))
             (not (file-exists-p file)) (file-exists-p cli))
        cli
      file)))

(defun seance--transcript-file (buffer)
  "Return the transcript file of the agent in BUFFER.
Signal a `user-error' if it is not an agent or has none yet."
  (let* ((agent (or (seance--buffer-agent buffer)
                    (user-error "%s is not a seance agent" (buffer-name buffer))))
         (file (seance--agy-transcript-path (seance-agent-transcript agent))))
    (unless (and (stringp file) (seance--safe-file-p file))
      (user-error "No transcript for %s yet" (buffer-name buffer)))
    file))

(defvar-local seance--transcript-stamp nil
  "File identity (FILE MTIME SIZE) last rendered into this transcript buffer.")

(defun seance--transcript-stamp (file)
  "Return a stamp for FILE's current contents, or nil."
  (when-let* ((attrs (file-attributes (file-truename file))))
    (list file (file-attribute-modification-time attrs)
          (file-attribute-size attrs))))

(defun seance--render-transcript (buffer file &optional force)
  "Fill transcript BUFFER with the conversation in FILE.
Unless FORCE is non-nil, skip rereading when FILE is unchanged."
  (let ((stamp (seance--transcript-stamp file)))
    (with-current-buffer buffer
      (when (or force (not stamp) (not (equal stamp seance--transcript-stamp)))
        (let ((transcript (seance--transcript file))
              (inhibit-read-only t))
          (erase-buffer)
          (seance--insert-transcript (car transcript) (cdr transcript))
          (setq seance--transcript-stamp stamp))))))

(defun seance--live-source (source)
  "Return agent buffer SOURCE, or signal a `user-error' if it was killed."
  (unless (buffer-live-p source)
    (user-error "The agent's buffer has been killed"))
  source)

(defun seance--open-transcript (source)
  "Return the transcript buffer of agent buffer SOURCE, up to date."
  (let* ((file (seance--transcript-file source))
         (buffer (seance--transcript-buffer source)))
    (seance--render-transcript buffer file)
    buffer))

(defun seance--transcript-buffer-name (source)
  "Return the name of the transcript buffer for agent buffer SOURCE."
  (format "*%s transcript*" (string-trim (buffer-name source) "\\*" "\\*")))

(defun seance--transcript-buffer (source)
  "Return the transcript buffer for agent buffer SOURCE, creating it."
  (let ((buffer (get-buffer-create (seance--transcript-buffer-name source))))
    (with-current-buffer buffer
      (unless (eq major-mode seance-transcript-major-mode)
        (funcall seance-transcript-major-mode))
      (seance-transcript-mode 1)
      (setq seance--transcript-source source
            buffer-read-only t))
    buffer))

(defun seance-transcript-refresh ()
  "Reread the conversation into this transcript buffer.
Point stays where it was, or at the end if it was there."
  (interactive)
  (let ((at-end (eobp))
        (pos (point))
        (file (seance--transcript-file
               (seance--live-source seance--transcript-source))))
    (seance--render-transcript (current-buffer) file t)
    (goto-char (if at-end (point-max) (min pos (point-max))))))

;;; The transcript beside the agent's prompt editor

(defcustom seance-transcript-with-prompt t
  "Whether to show an agent's transcript while you edit its prompt.
Claude Code's, Codex's, Pi's and the Antigravity CLI's Ctrl+G open the prompt
in $EDITOR.  When that is emacsclient and you pressed Ctrl+G in an
agent's buffer, the agent's transcript shows above the prompt until
you finish with `server-edit'.
Either way, `seance-transcript-toggle' in the prompt shows or hides it."
  :type 'boolean)

(defconst seance--prompt-file-regexp
  "/\\(?:claude-prompt-[^/]*\\.md\\|\\.codex/editor/[^/]*\\.md\\|pi-editor-[^/]*/prompt\\.md\\|jetski-prompt-[^/]*\\.txt\\)\\'"
  "Matches the file Claude Code's, Codex's, Pi's or Antigravity's Ctrl+G opens.")

(defvar-local seance--prompt-source nil
  "The agent buffer whose prompt this buffer edits.")

(defvar-local seance--prompt-transcript-window nil
  "The window showing the transcript beside this prompt buffer.")

(defun seance--note-prompt-source ()
  "Record which agent the prompt file being visited is for.
Runs from `server-visit-hook', while the window you pressed Ctrl+G in
is still selected and still shows the agent."
  (when-let* ((file buffer-file-name)
              ((string-match-p seance--prompt-file-regexp file))
              (source (window-buffer (selected-window)))
              ((seance--buffer-agent source)))
    (setq seance--prompt-source source)))

(defun seance--show-prompt-transcript ()
  "Show the agent's transcript above this prompt buffer, at its end."
  (let* ((buffer (seance--open-transcript
                  (seance--live-source seance--prompt-source)))
         (window (display-buffer buffer `((display-buffer-in-direction)
                                          (direction . above)
                                          (window . ,(selected-window))
                                          (window-height . 0.6)))))
    (when window
      (setq seance--prompt-transcript-window window)
      (set-window-parameter window 'seance-beside-prompt t)
      (with-selected-window window
        (goto-char (point-max))
        (recenter -1)))))

(defun seance--prompt-transcript-window ()
  "Return the live transcript window beside this prompt buffer, or nil."
  (let ((window seance--prompt-transcript-window))
    (and (window-live-p window)
         (buffer-local-value 'seance-transcript-mode (window-buffer window))
         window)))

(defun seance--hide-prompt-transcript ()
  "Close the transcript window beside this prompt buffer, if it is open."
  (let ((window (seance--prompt-transcript-window)))
    (setq seance--prompt-transcript-window nil)
    (when window
      (set-window-parameter window 'seance-beside-prompt nil)
      (quit-restore-window window 'bury))))

(defun seance--prompt-opened ()
  "Show the transcript above a prompt buffer emacsclient has just shown.
Runs from `server-switch-hook'."
  (with-current-buffer (window-buffer (selected-window))
    (when (and seance-transcript-with-prompt seance--prompt-source)
      ;; Before the agent's first event there is no transcript to show.
      (ignore-error user-error
        (seance--show-prompt-transcript)))))

(defun seance--prompt-done ()
  "Close the transcript beside the prompt buffer being finished.
Runs from `server-done-hook', also when the prompt buffer is killed."
  (when seance--prompt-source
    (seance--hide-prompt-transcript)))

;;;###autoload
(defun seance-transcript-toggle ()
  "Switch between an agent's terminal and its conversation as Markdown.
In an agent buffer, read the agent's Claude Code, Codex, Pi or
Antigravity transcript into a read-only buffer and show it at the end,
in the same window.  In that transcript buffer, go back to the agent.
In a prompt opened by the agent's Ctrl+G, show or hide the transcript
above it."
  (interactive)
  (cond
   (seance--prompt-source
    (if (seance--prompt-transcript-window)
        (seance--hide-prompt-transcript)
      (seance--show-prompt-transcript)))
   ((and seance-transcript-mode (window-parameter nil 'seance-beside-prompt))
    (set-window-parameter nil 'seance-beside-prompt nil)
    (quit-restore-window nil 'bury))
   (seance-transcript-mode
    (pop-to-buffer (seance--live-source seance--transcript-source)
                   display-buffer--same-window-action))
   (t
    (let ((buffer (seance--open-transcript (current-buffer))))
      (pop-to-buffer buffer display-buffer--same-window-action)
      ;; After display, which may restore this window's old point.
      (goto-char (point-max))))))

(defvar-keymap seance-command-map
  "a" #'seance-launch
  "b" #'seance-switch-to-agent
  "l" #'seance-control
  "C-b" #'seance
  "n" #'seance-next
  "t" #'seance-transcript-toggle)

(defconst seance--hooks
  '((ghostel-pre-spawn-hook . seance--tag-terminal)
    (kill-buffer-hook . seance--forget-current-buffer)
    (window-selection-change-functions . seance--mark-seen)
    (window-buffer-change-functions . seance--mark-seen)
    (server-visit-hook . seance--note-prompt-source)
    (server-switch-hook . seance--prompt-opened)
    (server-done-hook . seance--prompt-done))
  "Hooks managed by `seance-mode'.")

;;;###autoload
(define-minor-mode seance-mode
  "Track AI agents running in ghostel buffers.
Only terminals spawned while this mode is on are tracked."
  :global t
  :lighter (:eval seance--lighter)
  (let ((hook-fn (if seance-mode #'add-hook #'remove-hook)))
    (pcase-dolist (`(,hook . ,fn) seance--hooks)
      (funcall hook-fn hook fn)))
  (if seance-mode
      (progn
        (when (and seance-start-server (not (server-running-p)))
          (server-start))
        (advice-add 'ghostel--on-user-input :after #'seance--note-input)
        (setq seance--lighter (seance--mode-line)))
    (advice-remove 'ghostel--on-user-input #'seance--note-input)
    (seance--stop-refresh-timer)
    (setq seance--lighter "")))

(provide 'seance)
;;; seance.el ends here
