;;; seance-test.el --- Tests for seance -*- lexical-binding: t; -*-

;;; Code:

(require 'ert)
(require 'seance)
(require 'map)

(defvar ghostel-annotation-function)
(defvar ghostel-buffer-name-function)

(defconst seance-test-hook
  (expand-file-name "../bin/seance-hook"
                    (file-name-directory (or load-file-name buffer-file-name))))

(defconst seance-test-statusline
  (expand-file-name "../bin/seance-statusline"
                    (file-name-directory (or load-file-name buffer-file-name))))

(defmacro seance-test-with-terminal (buffers &rest body)
  "Run BODY with BUFFERS bound to fresh terminal buffers.
BUFFERS is a symbol, or a list of them.  The first buffer is named
\"*seance-test*\" and tagged \"1\"; the Nth after it is named
\"*seance-test-N*\" and tagged N."
  (declare (indent 1))
  (let* ((buffers (if (listp buffers) buffers (list buffers)))
         (bufs (mapcar (lambda (_) (make-symbol "buf")) buffers)))
    `(let* ((seance--agents (make-hash-table :test #'equal))
            (seance-notify-function #'ignore)
            ,@(seq-map-indexed
               (lambda (buf i)
                 `(,buf (generate-new-buffer
                         ,(if (= i 0) "*seance-test*"
                            (format "*seance-test-%d*" (1+ i))))))
               bufs)
            ,@(cl-mapcar #'list buffers bufs))
       (unwind-protect
           (progn
             ,@(seq-map-indexed
                (lambda (buf i)
                  `(with-current-buffer ,buf
                     (setq seance--id ,(number-to-string (1+ i)))))
                bufs)
             ,@body)
         (mapc #'kill-buffer (list ,@bufs))))))

(defun seance-test-report (id &rest fields)
  "Report a hook event with FIELDS, a plist of symbol keys, for ID."
  (seance-report id (json-serialize (map-into fields 'alist))))

(defun seance-test-status (id)
  "Return the status of the agent tagged ID."
  (when-let* ((agent (gethash id seance--agents)))
    (seance-agent-status agent)))

(ert-deftest seance-test-event-status ()
  (should (eq (seance--event-status '((hook_event_name . "SessionStart"))) 'idle))
  (should (eq (seance--event-status '((hook_event_name . "UserPromptSubmit"))) 'working))
  (should (eq (seance--event-status '((hook_event_name . "PostToolUse"))) 'working))
  (should (eq (seance--event-status '((hook_event_name . "Notification")
                                          (notification_type . "permission_prompt")))
              'blocked))
  (should (eq (seance--event-status '((hook_event_name . "PostToolUseFailure"))) 'working))
  (should (eq (seance--event-status '((hook_event_name . "Stop"))) 'done))
  (should (eq (seance--event-status '((hook_event_name . "StopFailure"))) 'done))
  (should (eq (seance--event-status '((hook_event_name . "Interrupt"))) 'idle))
  (should (eq (seance--event-status '((hook_event_name . "PermissionRequest"))) 'blocked))
  (should (eq (seance--event-status '((hook_event_name . "SessionEnd"))) 'ended))
  (should (eq (seance--event-status '((hook_event_name . "SessionEnd")
                                      (reason . "prompt_input_exit")))
              'ended))
  (dolist (reason '("clear" "resume"))
    (should-not (seance--event-status `((hook_event_name . "SessionEnd")
                                        (reason . ,reason)))))
  (dolist (type '(nil "permission_prompt" "worker_permission_prompt" "ui_prompt"))
    (should (eq (seance--event-status `((hook_event_name . "Notification")
                                        (notification_type . ,type)))
                'blocked)))
  (dolist (type '("idle_prompt" "auth_success" "elicitation_response"))
    (should-not (seance--event-status `((hook_event_name . "Notification")
                                        (notification_type . ,type)))))
  (should-not (seance--event-status '((hook_event_name . "PostToolUse")
                                          (agent_id . "sub"))))
  (should-not (seance--event-status '((hook_event_name . "PreCompact")))))

(ert-deftest seance-test-report-tracks-lifecycle ()
  (seance-test-with-terminal terminal
    (seance-test-report "1" 'hook_event_name "SessionStart" 'cwd "/tmp/project")
    (should (eq (seance-test-status "1") 'idle))
    (should (equal (seance-agent-cwd (gethash "1" seance--agents)) "/tmp/project"))
    (should (eq (seance-agent-buffer (gethash "1" seance--agents)) terminal))
    (seance-test-report "1" 'hook_event_name "UserPromptSubmit")
    (should (eq (seance-test-status "1") 'working))
    (seance-test-report "1" 'hook_event_name "Notification"
                            'notification_type "permission_prompt"
                            'message "Claude needs your permission to use Bash")
    (should (eq (seance-test-status "1") 'blocked))
    (should (equal (seance-agent-message (gethash "1" seance--agents))
                   "Claude needs your permission to use Bash"))
    (seance-test-report "1" 'hook_event_name "PostToolUse")
    (should (eq (seance-test-status "1") 'working))
    (should-not (seance-agent-message (gethash "1" seance--agents)))
    (seance-test-report "1" 'hook_event_name "Stop")
    (should (eq (seance-test-status "1") 'done))
    (seance-test-report "1" 'hook_event_name "SessionEnd")
    (should-not (gethash "1" seance--agents))))

(ert-deftest seance-test-report-ignores-unknown-terminal ()
  (seance-test-with-terminal _terminal
    (seance-test-report "99" 'hook_event_name "Stop")
    (should (= (hash-table-count seance--agents) 0))))

(ert-deftest seance-test-notifies-once-when-not-watching ()
  (seance-test-with-terminal _terminal
    (let* ((notified nil)
           (seance-notify-function (lambda (agent) (push (seance-agent-status agent) notified))))
      (seance-test-report "1" 'hook_event_name "UserPromptSubmit")
      (seance-test-report "1" 'hook_event_name "Notification" 'notification_type "permission_prompt")
      (seance-test-report "1" 'hook_event_name "Notification" 'notification_type "permission_prompt")
      (seance-test-report "1" 'hook_event_name "Stop")
      (should (equal notified '(done blocked))))))

(ert-deftest seance-test-done-while-watching-is-idle ()
  (seance-test-with-terminal terminal
    (let* ((notified nil)
           (seance-notify-function (lambda (_agent) (setq notified t))))
      (save-window-excursion
        (set-window-buffer (selected-window) terminal)
        (seance-test-report "1" 'hook_event_name "Stop"))
      (should (eq (seance-test-status "1") 'idle))
      (should-not notified))))

(ert-deftest seance-test-selecting-buffer-marks-done-seen ()
  (seance-test-with-terminal terminal
    (seance-test-report "1" 'hook_event_name "Stop")
    (should (eq (seance-test-status "1") 'done))
    (save-window-excursion
      (set-window-buffer (selected-window) terminal)
      (seance--mark-seen))
    (should (eq (seance-test-status "1") 'idle))))

(ert-deftest seance-test-killing-buffer-forgets-agent ()
  (seance-test-with-terminal terminal
    (seance-test-report "1" 'hook_event_name "Stop")
    (with-current-buffer terminal
      (seance--forget-current-buffer))
    (should-not (gethash "1" seance--agents))))

(ert-deftest seance-test-tag-terminal-sets-environment ()
  (with-temp-buffer
    (let ((process-environment (copy-sequence process-environment))
          (seance--next-id 41))
      (seance--tag-terminal)
      (should (equal seance--id "42"))
      (should (equal (getenv "SEANCE_ID") "42")))))

(ert-deftest seance-test-next-prefers-oldest-blocked ()
  (let ((seance--agents (make-hash-table :test #'equal))
        (done (generate-new-buffer "done"))
        (old-blocked (generate-new-buffer "old-blocked"))
        (new-blocked (generate-new-buffer "new-blocked")))
    (unwind-protect
        (progn
          (puthash "1" (seance-agent-create :id "1" :buffer done :status 'done :changed 1)
                   seance--agents)
          (puthash "2" (seance-agent-create :id "2" :buffer new-blocked :status 'blocked :changed 3)
                   seance--agents)
          (puthash "3" (seance-agent-create :id "3" :buffer old-blocked :status 'blocked :changed 2)
                   seance--agents)
          (should (equal (mapcar #'seance-agent-id (seance--sorted-agents)) '("3" "2" "1")))
          (save-window-excursion
            (with-current-buffer old-blocked
              (seance-next)
              (should (eq (window-buffer (selected-window)) new-blocked))))
          (should (equal (seance--mode-line) " [2 blocked, 1 done]")))
      (mapc #'kill-buffer (list done old-blocked new-blocked)))))

(ert-deftest seance-test-truncate-left ()
  (should (equal (seance--truncate-left "~/src/api/" 20) "~/src/api/"))
  (let ((cut (seance--truncate-left "~/work/clients/acme/src/api/" 20)))
    (should (equal cut "…ients/acme/src/api/"))
    (should (= (string-width cut) 20))))

(ert-deftest seance-test-board-lists-agents ()
  (seance-test-with-terminal terminal
    (seance-test-report "1" 'hook_event_name "Notification"
                            'notification_type "permission_prompt"
                            'message "Needs approval" 'cwd "/tmp/project")
    (save-window-excursion
      (seance)
      (should (string-match-p "blocked.*seance-test.*/tmp/project.*Needs approval"
                              (buffer-string)))
      (goto-char (point-min))
      (seance-list-visit)
      (should (eq (current-buffer) terminal)))
    (kill-buffer seance-buffer-name)))

(ert-deftest seance-test-board-pops-up-at-bottom ()
  (seance-test-with-terminal terminal
    (seance-test-report "1" 'hook_event_name "UserPromptSubmit" 'cwd "/tmp")
    (save-window-excursion
      (delete-other-windows)
      (let ((origin (selected-window)))
        (seance)
        (should (eq (current-buffer) (get-buffer seance-buffer-name)))
        (should (window-parameter nil 'seance-popup))
        (should (< (window-height) (window-height origin)))
        (should (eq (window-in-direction 'above) origin))
        (goto-char (point-min))
        (seance-list-visit)
        (should (one-window-p))
        (should (eq (selected-window) origin))
        (should (eq (window-buffer origin) terminal))))
    (kill-buffer seance-buffer-name)))

(ert-deftest seance-test-control-shows-board-above-agent ()
  (seance-test-with-terminal terminal
    (seance-test-report "1" 'hook_event_name "UserPromptSubmit" 'cwd "/tmp")
    (let ((other (generate-new-buffer "*seance-test-other*")))
      (unwind-protect
          (save-window-excursion
            (delete-other-windows)
            (switch-to-buffer other)
            (split-window-right)
            (seance-control)
            (let ((board (selected-window))
                  (below (window-in-direction 'below)))
              (should (eq (current-buffer) (get-buffer seance-buffer-name)))
              (should (= (length (window-list)) 2))
              (should (eq (window-parameter board 'seance-control) below))
              (should (eq (window-buffer below) terminal))
              (should (< (window-height board) (window-height below)))
              ;; Agent events leave its size alone, and so the agent's.
              (with-selected-window board
                (enlarge-window 3))
              (let ((height (window-height below)))
                (seance-test-report "1" 'hook_event_name "Stop")
                (should (= (window-height below) height)))
              (seance-list-visit)
              (should (eq (selected-window) below))
              ;; Calling it again from the board puts the windows back as they were.
              (select-window board)
              (seance-control)
              (should (= (length (window-list)) 2))
              (should (eq (window-buffer (selected-window)) other))
              (should-not (seance--control-board-window))
              ;; Called again from the agent, it keeps the agent.
              (let ((origin (selected-window)))
                (seance-control)
                (seance-list-visit)
                (seance-control)
                (should-not (seance--control-board-window))
                (should (= (length (window-list)) 2))
                (should (eq (selected-window) origin))
                (should (eq (window-buffer origin) terminal)))
              ;; q in the board just closes the board and stays in the agent below.
              (switch-to-buffer other)
              (seance-control)
              (let ((below (window-parameter nil 'seance-control)))
                (seance-list-quit)
                (should (one-window-p))
                (should (eq (selected-window) below))
                (should (eq (window-buffer) terminal))
                (should-not (seance--control-board-window)))))
        (kill-buffer other)))
    (kill-buffer seance-buffer-name)))

(ert-deftest seance-test-control-shows-agent-on-request ()
  (seance-test-with-terminal (first second)
    (seance-test-report "1" 'hook_event_name "Notification"
                            'notification_type "permission_prompt")
    (seance-test-report "2" 'hook_event_name "UserPromptSubmit")
    (save-window-excursion
      (delete-other-windows)
      (switch-to-buffer second)
      (seance-control)
      (let ((below (window-parameter nil 'seance-control)))
        ;; Starts on the current buffer's agent, not the first row.
        (should (equal (tabulated-list-get-id) "2"))
        (should (eq (window-buffer below) second))
        ;; Moving the cursor alone changes nothing below.
        (goto-char (point-min))
        (should (eq (window-buffer below) second))
        (seance-list-display)
        (should (eq (window-buffer below) first))
        ;; o does the same as C-o.
        (should (eq (keymap-lookup seance-list-mode-map "o") #'seance-list-display))
        (should (eq (keymap-lookup seance-list-mode-map "C-o") #'seance-list-display))
        (should (eq (window-buffer) (get-buffer seance-buffer-name)))
        (seance-control-quit)))
    (kill-buffer seance-buffer-name)))

(ert-deftest seance-test-board-next-attention ()
  (seance-test-with-terminal (first _second _third)
    ;; Sorted: 1 blocked, 3 done, 2 working.
    (seance-test-report "1" 'hook_event_name "Notification"
                            'notification_type "permission_prompt")
    (seance-test-report "2" 'hook_event_name "UserPromptSubmit")
    (seance-test-report "3" 'hook_event_name "Stop")
    (save-window-excursion
      (delete-other-windows)
      (switch-to-buffer first)
      (seance-control)
      (let ((below (window-parameter nil 'seance-control)))
        ;; Skips to agents needing attention, wrapping around, and
        ;; leaves the window below alone.
        (seance-list-next-attention)
        (should (equal (tabulated-list-get-id) "3"))
        (seance-list-next-attention)
        (should (equal (tabulated-list-get-id) "1"))
        (forward-line 2)
        (seance-list-next-attention)
        (should (equal (tabulated-list-get-id) "1"))
        (should (eq (window-buffer below) first))
        (seance-control-quit)))
    (kill-buffer seance-buffer-name)))

(ert-deftest seance-test-board-status-opens-directory-below ()
  (seance-test-with-terminal terminal
    (seance-test-report "1" 'hook_event_name "UserPromptSubmit"
                            'cwd temporary-file-directory)
    (let ((opened nil)
          (directory (file-name-as-directory temporary-file-directory)))
      (cl-letf (((symbol-function 'dired)
                 (lambda (directory) (setq opened (list 'dired directory
                                                        (selected-window)))))
                ((symbol-function 'magit-toplevel) (lambda (&rest _) nil)))
        (save-window-excursion
          (delete-other-windows)
          (switch-to-buffer terminal)
          (seance-control)
          (let ((below (window-parameter nil 'seance-control)))
            (seance-list-status)
            (should (equal opened (list 'dired directory below)))
            ;; j opens Dired there whether or not it is in Git.
            (select-window (window-in-direction 'above))
            (setq opened nil)
            (cl-letf (((symbol-function 'magit-toplevel) (lambda (&rest _) "/repo/")))
              (seance-list-dired))
            (should (equal opened (list 'dired directory below)))
            (seance-control-quit)))
        (cl-letf (((symbol-function 'magit-toplevel) (lambda (&rest _) "/repo/"))
                  ((symbol-function 'magit-status-setup-buffer)
                   (lambda (directory)
                     (setq opened (list 'magit directory
                                        display-buffer-overriding-action))))
                  ((symbol-function 'require) (lambda (&rest _) t)))
          (save-window-excursion
            (seance)
            (seance-list-status)
            ;; In the window the board was called from, not another.
            (should (equal opened (list 'magit directory
                                        '(display-buffer-same-window))))))))
    (kill-buffer seance-buffer-name)))

(ert-deftest seance-test-board-renames-agent ()
  (seance-test-with-terminal terminal
    (seance-test-report "1" 'hook_event_name "UserPromptSubmit")
    (with-current-buffer terminal
      (rename-buffer "*pi: project*<2>" t))
    (seance-list-rename terminal " tests ")
    (should (equal (buffer-name terminal) "*pi: project (tests)*"))
    (seance-list-rename terminal "other")
    (should (equal (buffer-name terminal) "*pi: project (other)*"))
    (seance-list-rename terminal "")
    (should (equal (buffer-name terminal) "*pi: project*"))
    ;; Its transcript buffer follows.
    (let ((transcript (seance--transcript-buffer terminal)))
      (unwind-protect
          (progn
            (seance-list-rename terminal "x")
            (should (eq (seance--transcript-buffer terminal) transcript))
            (should (equal (buffer-name transcript) "*pi: project (x) transcript*")))
        (kill-buffer transcript)))
    ;; Interactively, it offers the current name.
    (seance-list-rename terminal "tests")
    (seance)
    (unwind-protect
        (progn
          (goto-char (point-min))
          (cl-letf (((symbol-function 'read-string)
                     (lambda (_prompt initial) (concat initial "-2"))))
            (call-interactively #'seance-list-rename))
          (should (equal (buffer-name terminal) "*pi: project (tests-2)*"))
          (should (string-match-p "pi: project (tests-2)" (buffer-string))))
      (quit-window)
      (kill-buffer seance-buffer-name))))

(ert-deftest seance-test-refresh-tick-keeps-popup-size ()
  (seance-test-with-terminal _terminal
    (seance-test-report "1" 'hook_event_name "UserPromptSubmit")
    (let ((seance-refresh-interval nil))
      (save-window-excursion
        (delete-other-windows)
        (seance)
        (enlarge-window 5)
        (let ((height (window-height)))
          (seance--refresh-tick)
          (should (= (window-height) height))
          (seance--refresh)
          (should (< (window-height) height)))))
    (kill-buffer seance-buffer-name)))

(ert-deftest seance-test-board-shows-blocked-message-as-title ()
  (seance-test-with-terminal terminal
    (seance-test-report "1" 'hook_event_name "Notification"
                            'notification_type "permission_prompt"
                            'message "Needs approval" 'cwd "/tmp")
    (with-current-buffer terminal
      (setq-local ghostel-title "✳ Fix login bug"))
    (save-window-excursion
      (seance)
      ;; Blocked, it shows what it is waiting for in place of its title.
      (should (string-match-p "Needs approval" (buffer-string)))
      (should-not (string-match-p "Fix login bug" (buffer-string)))
      (seance-test-report "1" 'hook_event_name "UserPromptSubmit" 'cwd "/tmp")
      (with-current-buffer seance-buffer-name
        (should-not (string-match-p "Needs approval" (buffer-string)))
        (should (string-match-p "Fix login bug" (buffer-string)))))
    (kill-buffer seance-buffer-name)))

(ert-deftest seance-test-board-kills-agent ()
  (seance-test-with-terminal terminal
    (seance-test-report "1" 'hook_event_name "UserPromptSubmit" 'cwd "/tmp")
    (save-window-excursion
      (seance)
      (goto-char (point-min))
      (cl-letf (((symbol-function 'yes-or-no-p) #'ignore))
        (seance-list-kill))
      (should (buffer-live-p terminal))
      (cl-letf (((symbol-function 'yes-or-no-p) (lambda (_) t)))
        (seance-list-kill))
      (should-not (buffer-live-p terminal))
      (should (= (buffer-size) 0)))
    (kill-buffer seance-buffer-name)))

(ert-deftest seance-test-board-shows-terminal-title ()
  (seance-test-with-terminal terminal
    (seance-test-report "1" 'hook_event_name "UserPromptSubmit" 'cwd "/tmp")
    (with-current-buffer terminal
      (setq-local ghostel-title "✳ Fix login bug"))
    (save-window-excursion
      (seance)
      (should (string-match-p "working.*seance-test.*/tmp.*Fix login bug"
                              (buffer-string)))
      (should-not (string-match-p "✳" (buffer-string))))
    (kill-buffer seance-buffer-name)))

(ert-deftest seance-test-board-without-title ()
  (seance-test-with-terminal _terminal
    (seance-test-report "1" 'hook_event_name "SessionStart" 'cwd "/tmp")
    (should (equal (seance--agent-title (gethash "1" seance--agents)) ""))))

(ert-deftest seance-test-annotation-shows-status ()
  (seance-test-with-terminal terminal
    (seance-test-report "1" 'hook_event_name "UserPromptSubmit" 'cwd "/tmp")
    (with-current-buffer terminal
      (should (eq ghostel-annotation-function #'seance--annotation))
      (should (equal (funcall ghostel-annotation-function) "working")))))

(ert-deftest seance-test-switch-to-agent-reads-agents ()
  (seance-test-with-terminal terminal
    (seance-test-report "1" 'hook_event_name "Stop" 'cwd "/tmp/project")
    (with-current-buffer terminal
      (setq-local ghostel-title "✳ Fix login bug"))
    (let (seen-default seen-annotation)
      (cl-letf (((symbol-function 'completing-read)
                 (lambda (_prompt collection &rest args)
                   (let* ((name (buffer-name terminal))
                          (metadata (funcall collection "" nil 'metadata)))
                     (setq seen-default (nth 4 args)
                           seen-annotation
                           (funcall (alist-get 'annotation-function (cdr metadata))
                                    name))
                     name))))
        (save-window-excursion
          (with-temp-buffer
            (call-interactively #'seance-switch-to-agent)
            (should (eq (window-buffer) terminal)))))
      (should (equal seen-default (buffer-name terminal)))
      (should (string-match-p "done.*Fix login bug.*/tmp/project" seen-annotation)))))

(ert-deftest seance-test-board-cannot-be-spoofed ()
  (seance-test-with-terminal terminal
    (seance-test-report "1" 'hook_event_name "Notification"
                            'notification_type "permission_prompt"
                            'message "Approve?\n done  *claude: bank*  fake\u202eevil"
                            'cwd "/tmp/a\nb")
    (seance-test-report "1" 'model_name "Opus\r\e[2J")
    (with-current-buffer terminal
      (setq-local ghostel-title "✳ Title\nfake row\u2066"))
    (with-current-buffer (seance--board)
      ;; One agent, one row, with no control or direction characters.
      (should (= (count-lines (point-min) (point-max)) 1))
      (should-not (string-match-p "[\u0000-\u0009\u000b-\u001f\u202e\u2066]"
                                  (buffer-string)))
      ;; The line break became a space.
      (should (string-match-p "Approve\\?  done" (buffer-string))))
    ;; Fields of the wrong type are dropped, not shown or fatal.
    (seance-test-report "1" 'hook_event_name "UserPromptSubmit" 'cwd 42)
    (seance-test-report "1" 'model_name 7)
    (let ((agent (gethash "1" seance--agents)))
      (should-not (seance-agent-cwd agent))
      (should-not (seance-agent-model agent)))
    (seance--board)
    (kill-buffer seance-buffer-name)))

(ert-deftest seance-test-reads-only-regular-files ()
  ;; A repository could make its settings a pipe or a link to a device.
  (should-not (seance--read-json-file "/dev/zero"))
  (should-not (seance--read-json-file "/nonexistent/settings.json"))
  (let* ((dir (make-temp-file "seance-big" t))
         (big (expand-file-name "big.json" dir))
         (link (expand-file-name "link.json" dir)))
    (unwind-protect
        (progn
          (with-temp-file big
            (insert "{\"statusLine\":{\"command\":\"x\"}}"))
          (make-symbolic-link big link)
          (should (seance--read-json-file big))
          (should (seance--read-json-file link))
          (with-temp-file big
            (insert "{\"a\":\"" (make-string (* 1024 1024) ?x) "\"}"))
          (should-not (seance--read-json-file big))
          ;; A symlink to an oversized file must not bypass the size limit.
          (should-not (seance--read-json-file link)))
      (delete-directory dir t)))
  (seance-test-with-terminal terminal
    (seance-test-report "1" 'hook_event_name "SessionStart" 'transcript_path "/dev/zero")
    (should-error (seance--transcript-file terminal) :type 'user-error)))

(ert-deftest seance-test-report-skips-noop-refresh-and-keeps-cwd ()
  (seance-test-with-terminal terminal
    (let ((refreshes 0)
          (seance--lighter ""))
      (cl-letf* ((orig (symbol-function 'seance--refresh))
                 ((symbol-function 'seance--refresh)
                  (lambda () (cl-incf refreshes) (funcall orig))))
        (seance-test-report "1" 'hook_event_name "UserPromptSubmit" 'cwd "/tmp/project")
        (should (= refreshes 1))
        ;; Repeat event with no state change skips redrawing, and keeps cwd when omitted.
        (should (eq (seance-test-report "1" 'hook_event_name "PostToolUse") t))
        (should (= refreshes 1))
        (should (equal (seance-agent-cwd (gethash "1" seance--agents)) "/tmp/project"))
        ;; Changing the blocked message refreshes even when status stays blocked.
        (seance-test-report "1" 'hook_event_name "Notification"
                            'notification_type "permission_prompt" 'message "First")
        (should (= refreshes 2))
        (should (equal seance--lighter " [1 blocked]"))
        (seance-test-report "1" 'hook_event_name "Notification"
                            'notification_type "permission_prompt" 'message "Second")
        (should (= refreshes 3))
        (should (equal (seance-agent-message (gethash "1" seance--agents)) "Second"))
        ;; Killing an untracked tagged buffer does not refresh.
        (with-temp-buffer
          (setq seance--id "999")
          (seance--forget-current-buffer))
        (should (= refreshes 3))
        ;; Killing the tracked buffer clears the cached lighter.
        (with-current-buffer terminal
          (seance--forget-current-buffer))
        (should (= refreshes 4))
        (should (equal seance--lighter ""))))))

(ert-deftest seance-test-board-highlights-line ()
  (seance-test-with-terminal _terminal
    (seance-test-report "1" 'hook_event_name "UserPromptSubmit")
    (save-window-excursion
      (seance)
      (should hl-line-mode)
      (should (overlay-start hl-line-overlay)))
    (kill-buffer seance-buffer-name)))

(ert-deftest seance-test-switch-to-agent-without-agents ()
  (let ((seance--agents (make-hash-table :test #'equal)))
    (should-error (seance--read-agent-buffer "Agent") :type 'user-error)))

(ert-deftest seance-test-report-records-context ()
  (seance-test-with-terminal _terminal
    (should-not (seance-test-report "1" 'hook_event_name "Info" 'context_tokens 100))
    (seance-test-report "1" 'hook_event_name "UserPromptSubmit" 'cwd "/tmp")
    (should (eq (seance-test-report "1" 'hook_event_name "Info"
                                    'context_tokens 52400 'context_percent 26.2)
                t))
    (let ((agent (gethash "1" seance--agents)))
      (should (= (seance-agent-context-tokens agent) 52400))
      (should (equal (seance--format-context agent) "52k 26%"))
      (should (eq (seance-test-status "1") 'working))
      (seance-test-report "1" 'hook_event_name "Info"
                          'context_tokens :null 'context_percent :null)
      (should (equal (seance--format-context agent) ""))
      (seance-test-report "1" 'hook_event_name "Info" 'context_tokens 812)
      (should (equal (seance--format-context agent) "812"))
      (seance-test-report "1" 'hook_event_name "Stop")
      (should (equal (seance--format-context agent) "812"))
      (seance-test-report "1" 'hook_event_name "SessionStart")
      (should (equal (seance--format-context agent) "")))))

(ert-deftest seance-test-interrupt-leaves-agent-idle ()
  (seance-test-with-terminal _terminal
    (seance-test-report "1" 'hook_event_name "UserPromptSubmit")
    (seance-test-report "1" 'hook_event_name "Interrupt")
    (should (eq (seance-test-status "1") 'idle))))

(defun seance-test-type (buffer key &optional command)
  "Note KEY, sent by COMMAND, as typed into BUFFER."
  (with-current-buffer buffer
    (let ((last-command-event key)
          (this-command command))
      (seance--note-input))))

(ert-deftest seance-test-answering-prompt-clears-blocked ()
  (seance-test-with-terminal terminal
    (seance-test-report "1" 'hook_event_name "Notification"
                        'notification_type "permission_prompt"
                        'message "Claude needs your permission to use Bash")
    (seance-test-type terminal ?1)
    (should (eq (seance-test-status "1") 'working))
    (should-not (seance-agent-message (gethash "1" seance--agents)))
    (seance-test-type terminal ?x)
    (should (eq (seance-test-status "1") 'working))))

(ert-deftest seance-test-interrupt-key-leaves-agent-idle ()
  (seance-test-with-terminal terminal
    (seance-test-report "1" 'hook_event_name "UserPromptSubmit")
    (seance-test-type terminal 'escape)
    (should (eq (seance-test-status "1") 'idle))
    (seance-test-report "1" 'hook_event_name "Notification"
                        'notification_type "permission_prompt")
    (seance-test-type terminal ?\C-c 'ghostel-send-C-c)
    (should (eq (seance-test-status "1") 'idle))))

(ert-deftest seance-test-input-leaves-done-alone ()
  (seance-test-with-terminal terminal
    (seance-test-report "1" 'hook_event_name "Stop")
    (seance-test-type terminal 'escape)
    (should (eq (seance-test-status "1") 'done))))

(ert-deftest seance-test-board-refresh-timer ()
  (let ((seance--refresh-timer nil)
        (seance-buffer-name "*seance-timer-test*"))
    (unwind-protect
        (progn
          (with-current-buffer (get-buffer-create seance-buffer-name)
            (seance-list-mode))
          (should (timerp seance--refresh-timer))
          (let ((timer seance--refresh-timer))
            (with-current-buffer seance-buffer-name
              (seance-list-mode))
            (should (eq seance--refresh-timer timer)))
          (kill-buffer seance-buffer-name)
          (seance--refresh-tick)
          (should-not seance--refresh-timer))
      (seance--stop-refresh-timer)
      (when (get-buffer seance-buffer-name)
        (kill-buffer seance-buffer-name)))))

(ert-deftest seance-test-board-refresh-timer-disabled ()
  (let ((seance--refresh-timer nil)
        (seance-refresh-interval nil))
    (with-temp-buffer
      (seance-list-mode)
      (should-not seance--refresh-timer))))

(defun seance-test-dead-pid ()
  "Return the process ID of a process that has exited."
  (let ((process (start-process "seance-test" nil "true")))
    (while (process-live-p process)
      (accept-process-output process 0.05))
    (process-id process)))

(ert-deftest seance-test-ignores-agents-the-agent-runs ()
  (seance-test-with-terminal _terminal
    (seance-test-report "1" 'hook_event_name "UserPromptSubmit" 'pid (emacs-pid))
    ;; A `claude -p' the agent runs reports under the same SEANCE_ID.
    (should-not (seance-test-report "1" 'hook_event_name "SessionStart" 'pid 1
                                    'model_name "Haiku"))
    (seance-test-report "1" 'hook_event_name "SessionEnd" 'pid 1)
    (should (eq (seance-test-status "1") 'working))
    (should-not (seance-agent-model (gethash "1" seance--agents)))
    (seance-test-report "1" 'hook_event_name "Stop" 'pid (emacs-pid))
    (should (eq (seance-test-status "1") 'done))))

(ert-deftest seance-test-new-process-takes-over-after-exit ()
  (seance-test-with-terminal _terminal
    (seance-test-report "1" 'hook_event_name "UserPromptSubmit" 'pid (seance-test-dead-pid))
    ;; The agent died without a SessionEnd, and a new one started.
    (seance-test-report "1" 'hook_event_name "SessionStart" 'pid (emacs-pid))
    (should (eq (seance-test-status "1") 'idle))
    (should (eql (seance-agent-pid (gethash "1" seance--agents)) (emacs-pid)))))

(ert-deftest seance-test-clear-keeps-agent ()
  ;; /clear's SessionEnd may reach Emacs after its SessionStart.
  (seance-test-with-terminal _terminal
    (seance-test-report "1" 'hook_event_name "SessionStart")
    (seance-test-report "1" 'hook_event_name "SessionEnd" 'reason "clear")
    (should (eq (seance-test-status "1") 'idle))))

(ert-deftest seance-test-report-records-model ()
  (seance-test-with-terminal _terminal
    (seance-test-report "1" 'hook_event_name "SessionStart")
    (should (eq (seance-test-report "1" 'hook_event_name "Info" 'model_name "Opus 5.5")
                t))
    (let ((agent (gethash "1" seance--agents)))
      (should (equal (seance-agent-model agent) "Opus 5.5"))
      ;; Other events, and Claude Code's own model field, leave it alone.
      (seance-test-report "1" 'hook_event_name "SessionStart" 'model "claude-opus-5-5")
      (should (equal (seance-agent-model agent) "Opus 5.5"))
      (seance-test-report "1" 'hook_event_name "Info" 'model_name :null)
      (should-not (seance-agent-model agent)))))

(ert-deftest seance-test-board-shows-context ()
  (seance-test-with-terminal _terminal
    (seance-test-report "1" 'hook_event_name "UserPromptSubmit" 'cwd "/tmp")
    (seance-test-report "1" 'hook_event_name "Info" 'model_name "Sonnet 5.5"
                        'context_tokens 1250000 'context_percent 62.5)
    (save-window-excursion
      (seance)
      (should (string-match-p "working.*seance-test.*Sonnet 5\\.5.*1\\.2M 62%.*/tmp"
                              (buffer-string))))
    (kill-buffer seance-buffer-name)))

(ert-deftest seance-test-format-tokens ()
  (should (equal (seance--format-tokens 0) "0"))
  (should (equal (seance--format-tokens 999) "999"))
  (should (equal (seance--format-tokens 52400) "52k"))
  (should (equal (seance--format-tokens 999400) "999k"))
  (should (equal (seance--format-tokens 999600) "1.0M")))

(ert-deftest seance-test-format-age ()
  (should (equal (seance--format-age 5) "5s"))
  (should (equal (seance--format-age 125) "2m"))
  (should (equal (seance--format-age 7300) "2h"))
  (should (equal (seance--format-age 200000) "2d")))

(defun seance-test-run-hook (env input &rest args)
  "Run the hook script with ENV, stdin INPUT and ARGS.
Return its exit code and the form it passed to emacsclient."
  (let* ((dir (make-temp-file "seance" t))
         (capture (expand-file-name "eval" dir))
         (client (expand-file-name "emacsclient" dir))
         (coding-system-for-read 'utf-8)
         (coding-system-for-write 'utf-8))
    (unwind-protect
        (progn
          (with-temp-file client
            (insert "#!/bin/sh\nprintf '%s' \"$2\" > " (shell-quote-argument capture) "\n"))
          (set-file-modes client #o755)
          (let* ((process-environment
                  (append (list (concat "SEANCE_EMACSCLIENT=" client)) env process-environment))
                 (code (with-temp-buffer
                         (insert input)
                         (apply #'call-process-region (point-min) (point-max) seance-test-hook
                                              nil nil nil args))))
            (list code
                  (when (file-exists-p capture)
                    (with-temp-buffer
                      (insert-file-contents capture)
                      (car (read-from-string (buffer-string))))))))
      (delete-directory dir t))))

(ert-deftest seance-test-hook-quotes-event-for-emacs ()
  (let* ((message "Say \"hi\" to C:\\path\nnext line ünïcode 🎉 \e[0m")
         (input (json-serialize `((hook_event_name . "Notification")
                                  (message . ,message)
                                  (cwd . "/tmp/project")
                                  (tool_response . ,(make-string 300000 ?x)))))
         (result (seance-test-run-hook '("SEANCE_ID=7") input))
         (form (nth 1 result))
         (event (json-parse-string (nth 2 form) :object-type 'alist :null-object nil)))
    (should (= (car result) 0))
    (should (eq (nth 0 form) 'seance-report))
    (should (equal (nth 1 form) "7"))
    (should (equal (alist-get 'message event) message))
    (should (equal (alist-get 'cwd event) "/tmp/project"))
    (should-not (alist-get 'tool_response event))))

(ert-deftest seance-test-hook-passes-context ()
  (let* ((input "{\"hook_event_name\":\"Info\",\"model_name\":\"Opus\",\"model\":\"x\",\"context_tokens\":5,\"context_percent\":null}")
         (form (nth 1 (seance-test-run-hook '("SEANCE_ID=1") input)))
         (event (json-parse-string (nth 2 form) :object-type 'alist :null-object :null)))
    (should (equal (alist-get 'model_name event) "Opus"))
    (should-not (assq 'model event))
    (should (equal (alist-get 'context_tokens event) 5))
    (should (eq (alist-get 'context_percent event) :null))))

(defun seance-test-run-statusline (env input &rest args)
  "Run the status line script twice with ENV, stdin INPUT and ARGS.
Return the output of each run and the forms passed to emacsclient."
  (let* ((dir (make-temp-file "seance" t))
         (capture (expand-file-name "eval" dir))
         (client (expand-file-name "emacsclient" dir))
         (coding-system-for-read 'utf-8)
         (coding-system-for-write 'utf-8))
    (unwind-protect
        (progn
          (with-temp-file client
            (insert "#!/bin/sh\nprintf '%s\\n' \"$2\" >> " (shell-quote-argument capture)
                    "\necho t\n"))
          (set-file-modes client #o755)
          (let ((process-environment
                 (append env
                         (list (concat "SEANCE_EMACSCLIENT=" client)
                               (concat "XDG_RUNTIME_DIR=" dir)
                               (concat "XDG_CACHE_HOME=" dir))
                         process-environment)))
            (append
             (cl-loop repeat 2
                      collect (with-temp-buffer
                                (insert input)
                                (apply #'call-process-region (point-min) (point-max)
                                       seance-test-statusline t t nil args)
                                (buffer-string)))
             (list (when (file-exists-p capture)
                     (with-temp-buffer
                       (insert-file-contents capture)
                       (let (forms)
                         (condition-case nil
                             (while t (push (read (current-buffer)) forms))
                           (end-of-file))
                         (nreverse forms))))))))
      (delete-directory dir t))))

(defconst seance-test-statusline-input
  (json-serialize
   '((session_id . "abc")
     (model . ((display_name . "Opus")))
     (context_window . ((context_window_size . 200000)
                        (used_percentage . 26)
                        (current_usage . ((input_tokens . 4)
                                          (output_tokens . 500)
                                          (cache_creation_input_tokens . 600)
                                          (cache_read_input_tokens . 51396))))))))

(ert-deftest seance-test-statusline-reports-context-once ()
  (pcase-let ((`(,first ,second ,forms)
               (seance-test-run-statusline '("SEANCE_ID=3") seance-test-statusline-input
                                           "jq -r .model.display_name")))
    (should (equal first "Opus\n"))
    (should (equal second "Opus\n"))
    (should (= (length forms) 1))
    (should (equal (nth 1 (car forms)) "3"))
    (let ((event (json-parse-string (nth 2 (car forms)) :object-type 'alist)))
      (should (equal (alist-get 'hook_event_name event) "Info"))
      (should (equal (alist-get 'model_name event) "Opus"))
      (should (equal (alist-get 'context_tokens event) 52000))
      (should (equal (alist-get 'context_percent event) 26)))))

(ert-deftest seance-test-statusline-cache-without-runtime-dir ()
  ;; With no XDG_RUNTIME_DIR the cache goes in XDG_CACHE_HOME, never a
  ;; shared directory such as /tmp, and still stops repeat reports.
  (pcase-let ((`(,_ ,_ ,forms)
               (seance-test-run-statusline '("SEANCE_ID=3" "XDG_RUNTIME_DIR" "TMPDIR=/nonexistent")
                                           seance-test-statusline-input)))
    (should (= (length forms) 1))))

(ert-deftest seance-test-statusline-unknown-context ()
  (pcase-let ((`(,_ ,_ ,forms)
               (seance-test-run-statusline
                '("SEANCE_ID=3")
                "{\"session_id\":\"abc\",\"context_window\":{\"used_percentage\":7,\"current_usage\":null}}")))
    (let ((event (json-parse-string (nth 2 (car forms)) :object-type 'alist
                                    :null-object :null)))
      (should (eq (alist-get 'context_tokens event) :null))
      (should (eq (alist-get 'context_percent event) :null)))))

(ert-deftest seance-test-statusline-outside-seance ()
  (pcase-let ((`(,first ,_ ,forms)
               (seance-test-run-statusline '("SEANCE_ID") seance-test-statusline-input
                                           "echo plain")))
    (should (equal first "plain\n"))
    (should-not forms)))

(ert-deftest seance-test-hook-passes-pid-and-reason ()
  (let* ((input "{\"hook_event_name\":\"SessionEnd\",\"reason\":\"clear\"}")
         (form (nth 1 (seance-test-run-hook '("SEANCE_ID=1" "CLAUDE_PID=4242") input)))
         (event (json-parse-string (nth 2 form) :object-type 'alist)))
    (should (equal (alist-get 'reason event) "clear"))
    (should (equal (alist-get 'pid event) 4242)))
  ;; Pi sends its own pid, which wins over an inherited CLAUDE_PID.
  (let* ((input "{\"hook_event_name\":\"Stop\",\"pid\":7}")
         (form (nth 1 (seance-test-run-hook '("SEANCE_ID=1" "CLAUDE_PID=4242") input))))
    (should (equal (alist-get 'pid (json-parse-string (nth 2 form) :object-type 'alist)) 7)))
  (let* ((form (nth 1 (seance-test-run-hook '("SEANCE_ID=1" "CLAUDE_PID")
                                            "{\"hook_event_name\":\"Stop\"}"))))
    (should (eq (alist-get 'pid (json-parse-string (nth 2 form) :object-type 'alist
                                                   :null-object :null))
                :null))))

(ert-deftest seance-test-hook-skips-untracked-terminals ()
  (dolist (env '(("SEANCE_ID") ("SEANCE_ID=") ("SEANCE_ID=1;rm")))
    (let ((result (seance-test-run-hook env "{\"hook_event_name\":\"Stop\"}")))
      (should (= (car result) 0))
      (should-not (nth 1 result)))))

(ert-deftest seance-test-hook-prints-nothing ()
  ;; Claude Code adds the output of some hooks to the conversation.
  (let ((process-environment (append '("SEANCE_ID=1" "SEANCE_EMACSCLIENT=echo")
                                     process-environment)))
    (with-temp-buffer
      (insert "{\"hook_event_name\":\"SessionStart\"}")
      (should (= (call-process-region (point-min) (point-max) seance-test-hook t t nil) 0))
      (should (equal (buffer-string) "")))))

(ert-deftest seance-test-hook-ignores-emacsclient-failure ()
  (let ((process-environment (cons "SEANCE_ID=1" process-environment)))
    (should (= (with-temp-buffer
                 (insert "{\"hook_event_name\":\"Stop\"}")
                 (let ((process-environment (cons "SEANCE_EMACSCLIENT=false" process-environment)))
                   (call-process-region (point-min) (point-max) seance-test-hook nil nil nil)))
               0))))

;; Launching agents

(defmacro seance-test-with-fake-ghostel (calls &rest body)
  "Run BODY with ghostel stubbed out, recording `ghostel-exec' calls in CALLS."
  (declare (indent 1))
  (let ((log (make-symbol "log")))
    `(let ((,log nil))
       (cl-letf (((symbol-function 'ghostel-mode) #'ignore)
                 ((symbol-function 'ghostel-exec)
                  (lambda (buffer program &optional args _identity)
                    (push (list buffer program args
                                (buffer-local-value 'default-directory buffer))
                          ,log))))
         (cl-symbol-macrolet ((,calls ,log))
           ,@body)))))

(ert-deftest seance-test-launch-runs-agent-in-directory ()
  (let ((seance-agent-commands '(("claude" "claude" "--verbose")))
        (seance-load-integrations nil))
    (seance-test-with-fake-ghostel calls
      (let ((buffer (seance-launch "claude" "/tmp/project")))
        (unwind-protect
            (progn
              (should (equal (buffer-name buffer) "*claude: project*"))
              (should (equal calls `((,buffer "claude" ("--verbose") "/tmp/project/")))))
          (kill-buffer buffer))))))

;; C-c a a from the control screen's board.
(ert-deftest seance-test-launch-from-control-board-uses-window-below ()
  (let ((seance-agent-commands '(("pi" "pi")))
        (seance-load-integrations nil))
    (seance-test-with-fake-ghostel _calls
      (save-window-excursion
        (delete-other-windows)
        (seance-control)
        (let* ((board (selected-window))
               (below (window-parameter board 'seance-control))
               (buffer (seance-launch "pi" "/tmp/project")))
          (unwind-protect
              (progn
                (should (eq (window-buffer board) (get-buffer seance-buffer-name)))
                (should (eq (window-buffer below) buffer))
                (should (eq (selected-window) below)))
            (kill-buffer buffer)
            (seance-control-quit)))))
    (kill-buffer seance-buffer-name)))

(ert-deftest seance-test-board-launches-in-line-project ()
  (let ((seance-agent-commands '(("pi" "pi")))
        (seance-load-integrations nil))
    (seance-test-with-terminal terminal
      (with-current-buffer terminal
        (setq default-directory "/tmp/line-project/"))
      (seance-test-report "1" 'hook_event_name "UserPromptSubmit")
      (seance-test-with-fake-ghostel calls
        (cl-letf (((symbol-function 'seance--read-agent) (lambda () "pi"))
                  ((symbol-function 'read-string) (lambda (&rest _) ""))
                  ((symbol-function 'project-current) (lambda (&rest _) nil))
                  ((symbol-function 'project-prompt-project-dir)
                   (lambda () default-directory)))
          (save-window-excursion
            (delete-other-windows)
            (switch-to-buffer terminal)
            (seance-control)
            (let* ((board (selected-window))
                   (below (window-parameter board 'seance-control)))
              (seance-list-launch)
              (let ((buffer (window-buffer below)))
                (unwind-protect
                    (progn
                      (should (eq (selected-window) below))
                      (should (equal (nth 3 (car calls)) "/tmp/line-project/")))
                  (kill-buffer buffer)
                  (seance-control-quit)))))))
      (kill-buffer seance-buffer-name))))

(ert-deftest seance-test-launch-names-buffer ()
  (let ((seance-agent-commands '(("pi" "pi")))
        (seance-load-integrations nil))
    (seance-test-with-fake-ghostel _calls
      (let ((first (seance-launch "pi" "/tmp/project/"))
            (second (seance-launch "pi" "/tmp/project"))
            (named (seance-launch "pi" "/tmp/project" " tests "))
            (blank (seance-launch "pi" "/tmp/project" "")))
        (unwind-protect
            (progn
              (should (equal (buffer-name first) "*pi: project*"))
              (should (equal (buffer-name second) "*pi: project*<2>"))
              (should (equal (buffer-name named) "*pi: project (tests)*"))
              (should (equal (buffer-name blank) "*pi: project*<3>"))
              (with-current-buffer first
                (should-not ghostel-buffer-name-function)))
          (mapc #'kill-buffer (list first second named blank)))))))

(ert-deftest seance-test-launch-reads-name-with-two-prefixes ()
  (let ((seance-agent-commands '(("pi" "pi")))
        (seance-load-integrations nil)
        (seance-launch-ask-name nil)
        chose-project)
    (seance-test-with-fake-ghostel _calls
      (cl-letf (((symbol-function 'completing-read) (lambda (&rest _) "pi"))
                ((symbol-function 'read-string) (lambda (&rest _) "tests"))
                ((symbol-function 'seance--launch-directory)
                 (lambda (choose) (setq chose-project choose) "/tmp/project")))
        (let* ((current-prefix-arg '(16))
               (buffer (call-interactively #'seance-launch)))
          (unwind-protect
              (progn
                (should (equal (buffer-name buffer) "*pi: project (tests)*"))
                (should-not chose-project))
            (kill-buffer buffer)))))))

(ert-deftest seance-test-launch-asks-name-when-configured ()
  (let ((seance-agent-commands '(("pi" "pi")))
        (seance-load-integrations nil)
        (answer "tests")
        asked)
    (seance-test-with-fake-ghostel _calls
      (cl-letf (((symbol-function 'completing-read) (lambda (&rest _) "pi"))
                ((symbol-function 'read-string)
                 (lambda (&rest _) (setq asked t) answer))
                ((symbol-function 'seance--launch-directory)
                 (lambda (_choose) "/tmp/project")))
        (let ((current-prefix-arg nil)
              (seance-launch-ask-name nil))
          (kill-buffer (call-interactively #'seance-launch))
          (should-not asked))
        (let* ((current-prefix-arg nil)
               (seance-launch-ask-name t)
               (buffer (call-interactively #'seance-launch)))
          (unwind-protect
              (progn
                (should asked)
                (should (equal (buffer-name buffer) "*pi: project (tests)*")))
            (kill-buffer buffer)))))))

(ert-deftest seance-test-launch-rejects-unknown-agent ()
  (let ((seance-agent-commands '(("claude" "claude"))))
    (seance-test-with-fake-ghostel calls
      (should-error (seance-launch "nope" "/tmp/") :type 'user-error)
      (should-not calls))))

(ert-deftest seance-test-launch-kills-buffer-when-spawn-fails ()
  (let ((seance-agent-commands '(("pi" "pi"))))
    (seance-test-with-fake-ghostel _calls
      (cl-letf (((symbol-function 'ghostel-exec)
                 (lambda (&rest _) (error "No such program"))))
        (should-error (seance-launch "pi" "/tmp/project"))
        (should-not (get-buffer "*pi: project*"))))))

(ert-deftest seance-test-launch-directory ()
  (cl-letf (((symbol-function 'project-current) (lambda (&rest _) '(transient . "/src/here/")))
            ((symbol-function 'project-prompt-project-dir) (lambda (&rest _) "/src/chosen/")))
    (should (equal (seance--launch-directory) "/src/here/"))
    (should (equal (seance--launch-directory t) "/src/chosen/")))
  (cl-letf (((symbol-function 'project-current) #'ignore)
            ((symbol-function 'project-prompt-project-dir) (lambda (&rest _) "/src/chosen/")))
    (should (equal (seance--launch-directory) "/src/chosen/"))))

(ert-deftest seance-test-launch-loads-integrations ()
  (let ((seance-agent-commands '(("claude" "claude" "--verbose")
                                 ("pi" "/usr/bin/pi")))
        (seance-load-integrations t))
    (seance-test-with-fake-ghostel calls
      (dolist (agent '("claude" "pi"))
        (kill-buffer (seance-launch agent "/tmp/project")))
      (pcase-let ((`((,_ ,_ ,pi-args ,_) (,_ ,_ ,claude-args ,_)) calls))
        (should (equal (seq-take claude-args 3)
                       (list "--plugin-dir" (directory-file-name seance--root)
                             "--settings")))
        (should (equal (car (last claude-args)) "--verbose"))
        (should (equal pi-args
                       (list "-e" (expand-file-name "pi/seance.ts" seance--root))))))))

(defmacro seance-test-with-claude-settings (user &rest body)
  "Run BODY with `project' bound to a fresh project directory.
The user's Claude settings hold the JSON string USER, unless it is nil."
  (declare (indent 1))
  (let ((root (make-symbol "root")))
    `(let* ((,root (make-temp-file "seance" t))
            (process-environment
             (cons (concat "CLAUDE_CONFIG_DIR=" (expand-file-name "config" ,root))
                   process-environment)))
       (unwind-protect
           (progn
             (make-directory (expand-file-name "config" ,root))
             (make-directory (expand-file-name "project/.claude" ,root) t)
             (when ,user
               (with-temp-file (expand-file-name "config/settings.json" ,root)
                 (insert ,user)))
             (let ((project (expand-file-name "project/" ,root)))
               ,@body))
         (delete-directory ,root t)))))

(defun seance-test-statusline-setting (directory)
  "Return the statusLine `seance--claude-settings' makes for DIRECTORY."
  (alist-get 'statusLine
             (json-parse-string (seance--claude-settings directory)
                                :object-type 'alist :false-object :false)))

(ert-deftest seance-test-claude-settings-without-statusline ()
  (seance-test-with-claude-settings nil
    (let ((statusline (seance-test-statusline-setting project)))
      (should (equal (alist-get 'type statusline) "command"))
      (should (equal (alist-get 'command statusline)
                     (shell-quote-argument
                      (expand-file-name "bin/seance-statusline" seance--root)))))))

(ert-deftest seance-test-claude-settings-wraps-user-statusline ()
  (seance-test-with-claude-settings
      "{\"statusLine\":{\"type\":\"command\",\"command\":\"~/bin/line 'a b'\",\"padding\":2,\"hideVimModeIndicator\":false}}"
    (let ((statusline (seance-test-statusline-setting project)))
      (should (equal (alist-get 'padding statusline) 2))
      (should (eq (alist-get 'hideVimModeIndicator statusline) :false))
      (should (string-suffix-p (concat " " (shell-quote-argument "~/bin/line 'a b'"))
                               (alist-get 'command statusline))))
    ;; Project settings win over the user's.
    (with-temp-file (expand-file-name ".claude/settings.json" project)
      (insert "{\"statusLine\":{\"type\":\"command\",\"command\":\"project-line\"}}"))
    (should (string-suffix-p " project-line"
                             (alist-get 'command (seance-test-statusline-setting project))))))

(ert-deftest seance-test-claude-statusline-can-be-disabled ()
  (let ((seance-claude-statusline nil))
    (should (equal (seance--integration-args "claude" "/tmp/")
                   (list "--plugin-dir" (directory-file-name seance--root))))))

(ert-deftest seance-test-integration-args-skip-other-programs ()
  (should-not (seance--integration-args "aider")))

(ert-deftest seance-test-integration-files-exist ()
  (should (file-exists-p (expand-file-name "hooks/hooks.json" seance--root)))
  (should (file-executable-p (expand-file-name "bin/seance-send" seance--root)))
  (should (file-executable-p (expand-file-name "bin/seance-hook" seance--root)))
  (should (file-executable-p (expand-file-name "bin/seance-statusline" seance--root))))

;;; Transcripts

(ert-deftest seance-test-hook-passes-transcript-path ()
  (let* ((input "{\"hook_event_name\":\"Stop\",\"transcript_path\":\"/tmp/s.jsonl\"}")
         (form (nth 1 (seance-test-run-hook '("SEANCE_ID=1") input))))
    (should (equal (alist-get 'transcript_path
                              (json-parse-string (nth 2 form) :object-type 'alist))
                   "/tmp/s.jsonl"))))

(ert-deftest seance-test-report-records-transcript ()
  (seance-test-with-terminal _terminal
    (seance-test-report "1" 'hook_event_name "SessionStart" 'transcript_path "/tmp/a.jsonl")
    (let ((agent (gethash "1" seance--agents)))
      (should (equal (seance-agent-transcript agent) "/tmp/a.jsonl"))
      ;; Events without a path, such as Pi's, keep the one recorded.
      (seance-test-report "1" 'hook_event_name "Stop" 'transcript_path :null)
      (should (equal (seance-agent-transcript agent) "/tmp/a.jsonl"))
      ;; /clear starts a new session file.
      (seance-test-report "1" 'hook_event_name "SessionStart" 'transcript_path "/tmp/b.jsonl")
      (should (equal (seance-agent-transcript agent) "/tmp/b.jsonl")))))

(defconst seance-test-transcript-lines
  '(((type . "permission-mode") (permissionMode . "default"))
    ((type . "user") (isMeta . t) (message (role . "user") (content . "Caveat: ignore")))
    ((type . "user") (message (role . "user")
                              (content . "<command-name>/model</command-name>")))
    ((type . "user") (message (role . "user") (content . "Fix the bug")))
    ((type . "assistant") (message (role . "assistant")
                                   (content . [((type . "thinking") (thinking . "hmm"))])))
    ((type . "assistant") (message (role . "assistant")
                                   (content . [((type . "text") (text . "Looking."))])))
    ((type . "assistant") (message (role . "assistant")
                                   (content . [((type . "tool_use") (name . "Bash")
                                                (input (command . "make test\nmore")
                                                       (description . "Run tests")))])))
    ((type . "assistant") (message (role . "assistant")
                                   (content . [((type . "tool_use") (name . "Grep")
                                                (input (pattern . "a`b")))])))
    ((type . "user") (message (role . "user")
                              (content . [((type . "tool_result") (content . "ok"))])))
    ((type . "assistant") (isSidechain . t)
     (message (role . "assistant") (content . [((type . "text") (text . "subagent"))])))
    ((type . "assistant") (message (role . "assistant")
                                   (content . [((type . "text") (text . "Fixed it."))])))
    ((type . "user") (message (role . "user")
                              (content . [((type . "text") (text . "Next"))])))
    ((type . "user") (message (role . "user")
                              (content . [((type . "text")
                                           (text . "[Request interrupted by user]"))]))))
  "A Claude Code transcript, one JSON object per element.")

(defmacro seance-test-with-transcript (file &rest body)
  "Run BODY with FILE bound to a transcript file of the test lines.
It ends with a half-written line, as a file being appended to may."
  (declare (indent 1))
  `(let ((,file (make-temp-file "seance-transcript" nil ".jsonl")))
     (unwind-protect
         (progn
           (with-temp-file ,file
             (dolist (line seance-test-transcript-lines)
               (insert (json-serialize line) "\n"))
             (insert "{\"type\":\"assistant\",\"message\":{"))
           ,@body)
       (delete-file ,file))))

(defconst seance-test-transcript-markdown
  "# You

Fix the bug

## Claude

Looking.

- `Bash: make test`
- `` Grep: a`b ``

Fixed it.

# You

Next

*Interrupted*

"
  "The Markdown for `seance-test-transcript-lines'.")

(defun seance-test-transcript-markdown (file)
  "Return the Markdown seance makes of transcript FILE."
  (with-temp-buffer
    (let ((transcript (seance--transcript file)))
      (seance--insert-transcript (car transcript) (cdr transcript)))
    (buffer-string)))

(ert-deftest seance-test-transcript-renders-markdown ()
  (seance-test-with-transcript file
    (should (equal (seance-test-transcript-markdown file)
                   seance-test-transcript-markdown))))

(defconst seance-test-pi-session-lines
  '(((type . "session") (version . 3) (id . "uuid") (cwd . "/tmp/project"))
    ((type . "message") (id . "s1") (parentId . :null)
     (message (role . "system") (content . "") (sections (preamble . "You are"))))
    ((type . "model_change") (id . "m1") (parentId . "s1") (modelId . "x"))
    ((type . "message") (id . "u1") (parentId . "m1")
     (message (role . "user") (content . "Fix the bug")))
    ((type . "message") (id . "a1") (parentId . "u1")
     (message (role . "assistant") (stopReason . "toolUse")
              (content . [((type . "thinking") (thinking . "hmm"))
                          ((type . "text") (text . "Looking."))
                          ((type . "toolCall") (id . "c1") (name . "bash")
                           (arguments (command . "make test")))
                          ((type . "toolCall") (id . "c2") (name . "read")
                           (arguments (path . "seance.el")))])))
    ((type . "message") (id . "r1") (parentId . "a1")
     (message (role . "toolResult") (toolCallId . "c1") (toolName . "bash")
              (content . [((type . "text") (text . "ok"))])))
    ;; A branch you left with /tree.
    ((type . "message") (id . "u2") (parentId . "r1")
     (message (role . "user") (content . "Abandoned idea")))
    ((type . "message") (id . "a2") (parentId . "u2")
     (message (role . "assistant") (stopReason . "stop")
              (content . [((type . "text") (text . "Not shown."))])))
    ;; The branch you are on, continuing from r1.
    ((type . "message") (id . "a3") (parentId . "r1")
     (message (role . "assistant") (stopReason . "stop")
              (content . [((type . "text") (text . "Fixed it."))])))
    ((type . "message") (id . "u3") (parentId . "a3")
     (message (role . "user") (content . [((type . "text") (text . "Next"))])))
    ((type . "message") (id . "a4") (parentId . "u3")
     (message (role . "assistant") (stopReason . "aborted") (content . [])))
    ((type . "message") (id . "u4") (parentId . "a4")
     (message (role . "user") (content . "Again")))
    ((type . "message") (id . "a5") (parentId . "u4")
     (message (role . "assistant") (stopReason . "error")
              (errorMessage . "rate limited") (content . []))))
  "A Pi session, one JSON object per element.")

(ert-deftest seance-test-pi-transcript-renders-markdown ()
  (let ((file (make-temp-file "seance-pi" nil ".jsonl")))
    (unwind-protect
        (progn
          (with-temp-file file
            (dolist (line seance-test-pi-session-lines)
              (insert (json-serialize line) "\n")))
          (should (equal (seance-test-transcript-markdown file)
                         "# You

Fix the bug

## Pi

Looking.

- `bash: make test`
- `read: seance.el`

Fixed it.

# You

Next

*Interrupted*

# You

Again

*Error: rate limited*

")))
      (delete-file file))))

(ert-deftest seance-test-board-shows-transcript-below ()
  (seance-test-with-transcript file
    (seance-test-with-terminal terminal
      (let ((seance-transcript-major-mode 'text-mode))
        (seance-test-report "1" 'hook_event_name "SessionStart" 'transcript_path file)
        (save-window-excursion
          (delete-other-windows)
          (switch-to-buffer terminal)
          (seance-control)
          (let ((board (selected-window))
                (below (window-parameter nil 'seance-control)))
            (seance-list-transcript)
            (unwind-protect
                (progn
                  (should (eq (selected-window) below))
                  (should (equal (buffer-name (window-buffer below))
                                 "*seance-test transcript*"))
                  (should (eq (current-buffer) (window-buffer below)))
                  (should (= (window-point below) (point-max)))
                  (should (eq (window-buffer board) (get-buffer seance-buffer-name)))
                  ;; Toggling goes back to the agent, still below.
                  (seance-transcript-toggle)
                  (should (eq (window-buffer below) terminal)))
              (kill-buffer "*seance-test transcript*")
              (seance-control-quit))))))
    (kill-buffer seance-buffer-name)))

(ert-deftest seance-test-transcript-toggle ()
  (seance-test-with-transcript file
    (seance-test-with-terminal terminal
      (let ((seance-transcript-major-mode 'text-mode)
            (transcript nil))
        (seance-test-report "1" 'hook_event_name "SessionStart" 'transcript_path file)
        (switch-to-buffer terminal)
        (unwind-protect
            (progn
              (seance-transcript-toggle)
              (setq transcript (current-buffer))
              (should (equal (buffer-name) "*seance-test transcript*"))
              (should (eq (window-buffer) transcript))
              (should (equal (buffer-string) seance-test-transcript-markdown))
              (should (eobp))
              (should buffer-read-only)
              ;; g rereads and keeps point.
              (goto-char (point-min))
              (with-temp-buffer
                (insert-file-contents file)
                (goto-char (point-max))
                (insert "}}\n" (json-serialize '((type . "user")
                                                  (message (content . "Again")))) "\n")
                (write-region nil nil file))
              (seance-transcript-refresh)
              (should (bobp))
              (should (string-suffix-p "# You\n\nAgain\n\n" (buffer-string)))
              ;; Toggling again goes back to the agent.
              (seance-transcript-toggle)
              (should (eq (window-buffer) terminal)))
          (when (buffer-live-p transcript)
            (kill-buffer transcript)))))))

(defmacro seance-test-with-prompt (terminal prompt &rest body)
  "Run BODY as if Ctrl+G in agent buffer TERMINAL opened buffer PROMPT.
Runs the server hooks seance uses, in the order emacsclient would."
  (declare (indent 2))
  (let ((file (make-symbol "file")))
    `(seance-test-with-transcript ,file
       (seance-test-with-terminal ,terminal
         (let ((seance-transcript-major-mode 'text-mode)
               (seance-transcript-with-prompt t)
               (,prompt (generate-new-buffer "claude-prompt-abc.md")))
           (seance-test-report "1" 'hook_event_name "SessionStart" 'transcript_path ,file)
           (delete-other-windows)
           (switch-to-buffer ,terminal)
           (unwind-protect
               (progn
                 (with-current-buffer ,prompt
                   (setq buffer-file-name "/tmp/claude-prompt-abc.md")
                   (seance--note-prompt-source))
                 (switch-to-buffer ,prompt)
                 (seance--prompt-opened)
                 ,@body)
             (with-current-buffer ,prompt
               (setq buffer-file-name nil))
             (kill-buffer ,prompt)
             (when-let* ((transcript (get-buffer "*seance-test transcript*")))
               (kill-buffer transcript))
             (delete-other-windows)))))))

(defun seance-test-transcript-window ()
  "Return the window above the selected one if it shows a transcript."
  (when-let* ((window (window-in-direction 'above)))
    (and (buffer-local-value 'seance-transcript-mode (window-buffer window))
         window)))

(ert-deftest seance-test-transcript-caches-unchanged-file ()
  (seance-test-with-transcript file
    (seance-test-with-terminal terminal
      (let ((seance-transcript-major-mode 'text-mode)
            (parses 0)
            (transcript nil))
        (seance-test-report "1" 'hook_event_name "SessionStart" 'transcript_path file)
        (unwind-protect
            (cl-letf* ((orig (symbol-function 'seance--transcript))
                       ((symbol-function 'seance--transcript)
                        (lambda (path) (cl-incf parses) (funcall orig path))))
              (setq transcript (seance--open-transcript terminal))
              (should (= parses 1))
              ;; Opening again with an unchanged file reuses the buffer contents.
              (should (eq (seance--open-transcript terminal) transcript))
              (should (= parses 1))
              ;; Explicit refresh always rereads.
              (with-current-buffer transcript
                (seance-transcript-refresh))
              (should (= parses 2))
              ;; Appending to the file invalidates the cache.
              (with-temp-buffer
                (insert-file-contents file)
                (goto-char (point-max))
                (insert "}}\n" (json-serialize '((type . "user")
                                                  (message (content . "Updated")))) "\n")
                (write-region nil nil file))
              (seance--open-transcript terminal)
              (should (= parses 3))
              (with-current-buffer transcript
                (should (string-suffix-p "# You\n\nUpdated\n\n" (buffer-string)))))
          (when (buffer-live-p transcript)
            (kill-buffer transcript)))))))

(ert-deftest seance-test-transcript-handles-malformed-lines-and-nil-text ()
  (let ((file (make-temp-file "seance-malformed" nil ".jsonl")))
    (unwind-protect
        (progn
          (with-temp-file file
            ;; Broken line matching the regexp followed by a valid line whose
            ;; content mentions the regexp twice, plus a nil text block.
            (insert "{\"type\":\"user\",\"broken\n"
                    (json-serialize '((type . "user")
                                      (message (content . [((type . "text") (text . :null))
                                                           ((type . "text")
                                                            (text . "\"type\":\"user\" ok"))]))))
                    "\n"))
          (should (equal (seance-test-transcript-markdown file)
                         "# You\n\n\"type\":\"user\" ok\n\n")))
      (delete-file file))))

(ert-deftest seance-test-prompt-shows-transcript ()
  (seance-test-with-prompt terminal prompt
    (should (eq (window-buffer) prompt))
    (let ((window (seance-test-transcript-window)))
      (should window)
      (should (= (window-point window)
                 (with-current-buffer (window-buffer window) (point-max)))))
    ;; The toggle hides and shows it.
    (with-current-buffer prompt
      (seance-transcript-toggle)
      (should-not (seance-test-transcript-window))
      (should (one-window-p))
      (seance-transcript-toggle)
      (should (seance-test-transcript-window)))
    ;; Finishing the prompt closes it.
    (with-current-buffer prompt
      (seance--prompt-done))
    (should (one-window-p))
    (should (eq (window-buffer) prompt))
    ;; If the transcript window was switched to another buffer, one toggle
    ;; reopens the transcript and hiding clears `seance-beside-prompt'.
    (let ((other (generate-new-buffer "*seance-other*")))
      (unwind-protect
          (with-current-buffer prompt
            (seance-transcript-toggle)
            (set-window-buffer (seance-test-transcript-window) other)
            (seance-transcript-toggle)
            (let ((window (seance-test-transcript-window)))
              (should window)
              (should (window-parameter window 'seance-beside-prompt))
              (seance--prompt-done)
              (should-not (and (window-live-p window)
                               (window-parameter window 'seance-beside-prompt)))))
        (kill-buffer other)))))

(ert-deftest seance-test-prompt-transcript-quits-with-q ()
  (seance-test-with-prompt terminal prompt
    (select-window (seance-test-transcript-window))
    (seance-transcript-toggle)
    (should (one-window-p))
    (should (eq (window-buffer) prompt))))

(ert-deftest seance-test-prompt-transcript-can-be-off ()
  (let ((seance-transcript-with-prompt nil)
        (seance-transcript-major-mode 'text-mode))
    (seance-test-with-transcript file
      (seance-test-with-terminal terminal
        (seance-test-report "1" 'hook_event_name "SessionStart" 'transcript_path file)
        (delete-other-windows)
        (switch-to-buffer terminal)
        (let ((prompt (generate-new-buffer "claude-prompt-abc.md")))
          (unwind-protect
              (with-current-buffer prompt
                (setq buffer-file-name "/tmp/claude-prompt-abc.md")
                (seance--note-prompt-source)
                (should (eq seance--prompt-source terminal))
                (switch-to-buffer prompt)
                (seance--prompt-opened)
                (should (one-window-p))
                ;; The toggle still shows it.
                (seance-transcript-toggle)
                (should (seance-test-transcript-window))
                (seance--prompt-done)
                (should (one-window-p))
                (setq buffer-file-name nil))
            (kill-buffer prompt)
            (when-let* ((transcript (get-buffer "*seance-test transcript*")))
              (kill-buffer transcript))))))))

(ert-deftest seance-test-prompt-ignores-other-files ()
  (seance-test-with-terminal terminal
    (seance-test-report "1" 'hook_event_name "SessionStart")
    (switch-to-buffer terminal)
    (dolist (name '("/tmp/notes.md" "/tmp/prompt.md" "/tmp/claude-prompt-abc.md"
                    "/tmp/pi-editor-x1/prompt.md"))
      (with-temp-buffer
        (setq buffer-file-name name)
        ;; Only a prompt file opened from an agent's window counts.
        (seance--note-prompt-source)
        (should (eq (and seance--prompt-source t)
                    (and (member name '("/tmp/claude-prompt-abc.md"
                                        "/tmp/pi-editor-x1/prompt.md"))
                         t)))
        (setq buffer-file-name nil))))
  (with-temp-buffer
    (setq buffer-file-name "/tmp/claude-prompt-abc.md")
    (save-window-excursion
      (switch-to-buffer (get-buffer-create "*not an agent*"))
      (seance--note-prompt-source))
    (should-not seance--prompt-source)
    (setq buffer-file-name nil)
    (kill-buffer "*not an agent*")))

(ert-deftest seance-test-transcript-toggle-errors ()
  (with-temp-buffer
    (should-error (seance-transcript-toggle) :type 'user-error))
  (seance-test-with-terminal terminal
    (seance-test-report "1" 'hook_event_name "SessionStart")
    (with-current-buffer terminal
      (should-error (seance-transcript-toggle) :type 'user-error))))

;;; Antigravity CLI

(defun seance-test-agy (id state &rest fields)
  "Report an Antigravity status line event in STATE, with FIELDS, for ID."
  (apply #'seance-test-report id 'hook_event_name "AgyState" 'agent_state state
         fields))

(ert-deftest seance-test-agy-tracks-lifecycle ()
  (seance-test-with-terminal terminal
    (seance-test-agy "1" "authenticating" 'cwd "/tmp/project")
    (should (eq (seance-test-status "1") 'idle))
    (should (eq (seance-agent-buffer (gethash "1" seance--agents)) terminal))
    ;; Starting up and sitting idle are not a finished turn.
    (seance-test-agy "1" "idle")
    (should (eq (seance-test-status "1") 'idle))
    (seance-test-agy "1" "working")
    (should (eq (seance-test-status "1") 'working))
    (seance-test-agy "1" "tool_use" 'tool_confirmation_pending t
                     'message "Waiting for tool approval")
    (should (eq (seance-test-status "1") 'blocked))
    (should (equal (seance-agent-message (gethash "1" seance--agents))
                   "Waiting for tool approval"))
    (seance-test-agy "1" "tool_use")
    (should (eq (seance-test-status "1") 'working))
    (should-not (seance-agent-message (gethash "1" seance--agents)))
    (seance-test-agy "1" "idle")
    (should (eq (seance-test-status "1") 'done))
    ;; Still idle on the next report: no new turn has finished.
    (seance--set-status (gethash "1" seance--agents) 'idle)
    (seance-test-agy "1" "idle")
    (should (eq (seance-test-status "1") 'idle))
    (seance-test-agy "1" "working")
    (seance-test-agy "1" "error")
    (should (eq (seance-test-status "1") 'done))))

(ert-deftest seance-test-report-answers-t-when-recorded ()
  ;; The status line caches only reports Emacs answers t to, so a report
  ;; that changes nothing must still answer t, or it is sent again on
  ;; every redraw.
  (seance-test-with-terminal _terminal
    (should-not (seance-test-report "1" 'hook_event_name "Info" 'model_name "G"))
    (should (eq (seance-test-agy "1" "idle" 'model_name "G") t))
    (should (eq (seance-test-agy "1" "idle" 'model_name "G") t))
    (should (eq (seance-test-report "1" 'hook_event_name "Info" 'model_name "G") t))
    (should-not (seance-test-report "2" 'hook_event_name "SessionStart"))))

(ert-deftest seance-test-agy-prompt ()
  (should (equal (seance--agy-prompt
                  "<USER_REQUEST>\nFix it\n</USER_REQUEST>\n<USER_SETTINGS_CHANGE>x</USER_SETTINGS_CHANGE>")
                 "Fix it"))
  (should (equal (seance--agy-prompt "plain") "plain"))
  (should-not (seance--agy-prompt "<USER_REQUEST>\n\n</USER_REQUEST>"))
  ;; A long prompt must not overflow the regexp matcher.
  (let ((long (make-string 200000 ?x)))
    (should (equal (seance--agy-prompt (concat "<USER_REQUEST>\n" long "\n</USER_REQUEST>"))
                   long))))

(ert-deftest seance-test-agy-interrupt-stays-idle ()
  (seance-test-with-terminal terminal
    (seance-test-agy "1" "working")
    (with-current-buffer terminal
      (let ((last-command-event 'escape))
        (seance--note-input)))
    (should (eq (seance-test-status "1") 'idle))
    (seance-test-agy "1" "idle")
    (should (eq (seance-test-status "1") 'idle))))

(ert-deftest seance-test-agy-title ()
  (seance-test-with-terminal terminal
    (seance-test-agy "1" "idle" 'title :null)
    (let ((agent (gethash "1" seance--agents)))
      (should (equal (seance--agent-title agent) ""))
      (seance-test-agy "1" "working" 'title "Fix\nlogin")
      (should (equal (seance--agent-title agent) "Fix login"))
      ;; A terminal title wins.
      (with-current-buffer terminal
        (setq-local ghostel-title "Other"))
      (should (equal (seance--agent-title agent) "Other")))))

(ert-deftest seance-test-statusline-reports-agy-state ()
  (let ((input (json-serialize
                '((product . "antigravity")
                  (session_id . "e12a")
                  (cwd . "/tmp/project")
                  (agent_state . "tool_use")
                  (tool_confirmation_pending . t)
                  (conversation_title . "Fix login")
                  (transcript_path . "/tmp/t.jsonl")
                  (model . ((id . "Gemini") (display_name . "Gemini")))
                  (context_window . ((used_percentage . 1.5)
                                     (current_usage . ((input_tokens . 2000)
                                                       (cache_read_input_tokens . 8000)))))))))
    (pcase-let ((`(,_ ,_ ,forms) (seance-test-run-statusline '("SEANCE_ID=3") input)))
      (should (= (length forms) 1))
      (let ((event (json-parse-string (nth 2 (car forms)) :object-type 'alist)))
        (should (equal (alist-get 'hook_event_name event) "AgyState"))
        (should (equal (alist-get 'agent_state event) "tool_use"))
        (should (eq (alist-get 'tool_confirmation_pending event) t))
        (should (equal (alist-get 'message event) "Waiting for tool approval"))
        (should (equal (alist-get 'title event) "Fix login"))
        (should (equal (alist-get 'cwd event) "/tmp/project"))
        (should (equal (alist-get 'transcript_path event) "/tmp/t.jsonl"))
        (should (equal (alist-get 'model_name event) "Gemini"))
        (should (equal (alist-get 'context_tokens event) 10000))
        (should (integerp (alist-get 'pid event)))))))

(defmacro seance-test-with-agy-settings (user &rest body)
  "Run BODY with HOME holding Antigravity settings with JSON string USER.
No settings file when USER is nil."
  (declare (indent 1))
  (let ((home (make-symbol "home")))
    `(let* ((,home (make-temp-file "seance" t))
            (process-environment (cons (concat "HOME=" ,home) process-environment)))
       (unwind-protect
           (progn
             (when ,user
               (make-directory (expand-file-name ".gemini/antigravity-cli" ,home) t)
               (with-temp-file (expand-file-name ".gemini/antigravity-cli/settings.json"
                                                 ,home)
                 (insert ,user)))
             ,@body)
         (delete-directory ,home t)))))

(defun seance-test-agy-statusline ()
  "Return the statusLine `seance--integration-args' gives agy."
  (let ((args (seance--integration-args "/opt/bin/agy" "/tmp/")))
    (should (equal (car args) "--settings"))
    (alist-get 'statusLine (json-parse-string (nth 1 args) :object-type 'alist
                                              :false-object :false))))

(ert-deftest seance-test-agy-settings-without-statusline ()
  (seance-test-with-agy-settings nil
    (let ((statusline (seance-test-agy-statusline)))
      (should (equal (alist-get 'command statusline)
                     (shell-quote-argument
                      (expand-file-name "bin/seance-statusline" seance--root))))
      ;; Keep the CLI's own status line, with seance's empty one below.
      (should (eq (alist-get 'stack_with_default statusline) t)))))

(ert-deftest seance-test-agy-settings-wrap-user-statusline ()
  (seance-test-with-agy-settings
      "{\"statusLine\":{\"type\":\"command\",\"command\":\"~/line.sh\",\"padding\":1}}"
    (let ((statusline (seance-test-agy-statusline)))
      (should (string-suffix-p (concat " " (shell-quote-argument "~/line.sh"))
                               (alist-get 'command statusline)))
      (should (equal (alist-get 'padding statusline) 1))
      (should-not (assq 'stack_with_default statusline)))))

(defconst seance-test-agy-transcript-lines
  '(((step_index . 0) (source . "USER_EXPLICIT") (type . "USER_INPUT") (status . "DONE")
     (content . "<USER_REQUEST>\nFix the bug\n</USER_REQUEST>\n<ADDITIONAL_METADATA>\nThe time.\n</ADDITIONAL_METADATA>"))
    ((step_index . 1) (source . "MODEL") (type . "PLANNER_RESPONSE") (status . "DONE")
     (thinking . "Hmm")
     (content . "Looking.")
     (tool_calls . [((name . "run_command")
                     (args . ((CommandLine . "\"make test\"")
                              (WaitMsBeforeAsync . "5000"))))
                    ((name . "view_file")
                     (args . ((AbsolutePath . "\"/src/seance.el\""))))]))
    ((step_index . 2) (source . "MODEL") (type . "GENERIC") (status . "DONE")
     (content . "Command exited with code 0."))
    ((step_index . 3) (source . "MODEL") (type . "PLANNER_RESPONSE") (status . "DONE")
     (content . "Fixed it."))
    ((step_index . 4) (source . "USER_EXPLICIT") (type . "USER_INPUT") (status . "DONE")
     (content . "<USER_REQUEST>\nNext\n</USER_REQUEST>"))
    ((step_index . 5) (source . "MODEL") (type . "PLANNER_RESPONSE") (status . "CANCELED")
     (content . ""))))

(ert-deftest seance-test-agy-transcript-renders-markdown ()
  (let ((file (make-temp-file "seance-agy" nil ".jsonl")))
    (unwind-protect
        (progn
          (with-temp-file file
            (dolist (line seance-test-agy-transcript-lines)
              (insert (json-serialize line) "\n")))
          (should (equal (seance-test-transcript-markdown file)
                         "# You

Fix the bug

## Antigravity

Looking.

- `run_command: make test`
- `view_file: /src/seance.el`

Fixed it.

# You

Next

*Interrupted*

")))
      (delete-file file))))

(ert-deftest seance-test-agy-transcript-path ()
  (let* ((home (make-temp-file "seance" t))
         (app (expand-file-name ".gemini/antigravity/brain/c1/t.jsonl" home))
         (cli (expand-file-name ".gemini/antigravity-cli/brain/c1/t.jsonl" home)))
    (unwind-protect
        (progn
          ;; Neither exists yet: keep the path as reported.
          (should (equal (seance--agy-transcript-path app) app))
          (make-directory (file-name-directory cli) t)
          (write-region "" nil cli)
          (should (equal (seance--agy-transcript-path app) cli))
          ;; Antigravity 2.0's own transcripts are where it says.
          (make-directory (file-name-directory app) t)
          (write-region "" nil app)
          (should (equal (seance--agy-transcript-path app) app))
          (should-not (seance--agy-transcript-path nil))
          (should (equal (seance--agy-transcript-path "/tmp/x.jsonl") "/tmp/x.jsonl")))
      (delete-directory home t))))

(ert-deftest seance-test-agy-prompt-file ()
  (should (string-match-p seance--prompt-file-regexp
                          "/var/folders/x/T/jetski-prompt-1174663245.txt"))
  (should-not (string-match-p seance--prompt-file-regexp "/tmp/jetski-prompt-1/notes.md")))

;;; Codex

(ert-deftest seance-test-codex-tracks-lifecycle ()
  (seance-test-with-terminal terminal
    (seance-test-report "1" 'hook_event_name "SessionStart" 'cwd "/tmp/project")
    (should (eq (seance-test-status "1") 'idle))
    (seance-test-report "1" 'hook_event_name "UserPromptSubmit" 'cwd "/tmp/project")
    (should (eq (seance-test-status "1") 'working))
    (seance-test-report "1" 'hook_event_name "PermissionRequest" 'cwd "/tmp/project"
                        'message "Approve git push")
    (should (eq (seance-test-status "1") 'blocked))
    (should (equal (seance-agent-message (gethash "1" seance--agents))
                   "Approve git push"))
    (seance-test-report "1" 'hook_event_name "PostToolUse" 'cwd "/tmp/project")
    (should (eq (seance-test-status "1") 'working))
    ;; Only the context use: the status stays.
    (seance-test-report "1" 'hook_event_name "PostModelRequest" 'cwd "/tmp/project"
                        'context_tokens 1200 'context_percent 4.6)
    (should (eq (seance-test-status "1") 'working))
    (should (equal (seance--format-context (gethash "1" seance--agents)) "1k 5%"))
    (seance-test-report "1" 'hook_event_name "Interrupt" 'cwd "/tmp/project")
    (should (eq (seance-test-status "1") 'idle))
    (seance-test-report "1" 'hook_event_name "UserPromptSubmit" 'cwd "/tmp/project")
    (seance-test-report "1" 'hook_event_name "Stop" 'cwd "/tmp/project")
    (should (eq (seance-test-status "1") 'done))
    ;; Codex's SessionEnd reason is always "other".
    (seance-test-report "1" 'hook_event_name "SessionEnd" 'reason "other")
    (should-not (gethash "1" seance--agents))
    (should (buffer-live-p terminal))))

(defun seance-test-run-codex-hook (input)
  "Run the hook script for Codex with stdin INPUT, an alist.
Codex's model cache knows one model.  Return the event passed to Emacs."
  (let ((home (make-temp-file "seance-codex" t)))
    (unwind-protect
        (progn
          (with-temp-file (expand-file-name "models_cache.json" home)
            (insert (json-serialize
                     '((models . [((slug . "gpt-test") (display_name . "GPT-Test")
                                   (context_window . 200000)
                                   (effective_context_window_percent . 95))])))))
          (let ((form (nth 1 (seance-test-run-hook
                              (list "SEANCE_ID=4" (concat "CODEX_HOME=" home))
                              (json-serialize input) "codex"))))
            (should (equal (nth 1 form) "4"))
            (json-parse-string (nth 2 form) :object-type 'alist :null-object nil)))
      (delete-directory home t))))

(ert-deftest seance-test-hook-reports-codex-events ()
  (let ((event (seance-test-run-codex-hook
                '((hook_event_name . "PermissionRequest") (session_id . "s")
                  (cwd . "/tmp/project") (model . "gpt-test") (turn_id . "t")
                  (tool_name . "Bash") (tool_input . ((command . "git push")))
                  (transcript_path . "/tmp/rollout.jsonl")))))
    (should (equal (alist-get 'hook_event_name event) "PermissionRequest"))
    (should (equal (alist-get 'model_name event) "GPT-Test"))
    (should (equal (alist-get 'message event) "Approve git push"))
    (should (equal (alist-get 'cwd event) "/tmp/project"))
    (should (equal (alist-get 'transcript_path event) "/tmp/rollout.jsonl"))
    (should (natnump (alist-get 'pid event)))
    (should-not (assq 'tool_input event)))
  ;; Codex's description of the call says it best.
  (should (equal (alist-get 'message
                            (seance-test-run-codex-hook
                             '((hook_event_name . "PermissionRequest")
                               (model . "gpt-test") (tool_name . "Bash")
                               (tool_input . ((command . "git push")
                                              (description . "Push to origin"))))))
                 "Push to origin"))
  ;; A tool input that is not an object names the tool instead.
  (should (equal (alist-get 'message
                            (seance-test-run-codex-hook
                             '((hook_event_name . "PermissionRequest")
                               (model . "gpt-test") (tool_name . "apply_patch")
                               (tool_input . "*** Begin Patch"))))
                 "Approve apply_patch"))
  ;; A model missing from the cache keeps its slug.
  (should (equal (alist-get 'model_name
                            (seance-test-run-codex-hook
                             '((hook_event_name . "Stop") (model . "gpt-new"))))
                 "gpt-new")))

(ert-deftest seance-test-hook-reports-codex-context ()
  (let ((event (seance-test-run-codex-hook
                '((hook_event_name . "PostModelRequest") (model . "gpt-test")
                  (kind . "sampling") (status . "completed")
                  (token_usage . ((input_tokens . 18000) (cached_input_tokens . 9000)
                                  (output_tokens . 1000) (reasoning_output_tokens . 0)
                                  (total_tokens . 19000)))))))
    (should (equal (alist-get 'context_tokens event) 19000))
    ;; Out of the 95% of the window Codex lets the model use.
    (should (= (alist-get 'context_percent event) 10)))
  ;; A subagent's model and context use are not the agent's.
  (let ((event (seance-test-run-codex-hook
                '((hook_event_name . "PostModelRequest") (model . "gpt-test")
                  (agent_id . "a1") (kind . "sampling")
                  (token_usage . ((total_tokens . 5)))))))
    (should (equal (alist-get 'agent_id event) "a1"))
    (should-not (assq 'model_name event))
    (should-not (assq 'context_tokens event)))
  ;; Nor is a compaction's.
  (should-not (assq 'context_tokens
                    (seance-test-run-codex-hook
                     '((hook_event_name . "PostModelRequest") (model . "gpt-test")
                       (kind . "foreground_compaction")
                       (token_usage . ((total_tokens . 5))))))))

(ert-deftest seance-test-codex-args ()
  (let* ((args (seance--integration-args "/usr/local/bin/codex"))
         (hook (concat (shell-quote-argument
                        (expand-file-name "bin/seance-hook" seance--root))
                       " codex"))
         (overrides (seq-remove (lambda (arg) (equal arg "-c")) (cdr args))))
    (should (equal (car args) "--no-daemon"))
    (should (= (length (cdr args)) (* 2 (length seance--codex-hooks))))
    (dolist (hook-event seance--codex-hooks)
      (should (seq-some (lambda (arg)
                          (string-prefix-p (format "hooks.%s=" (car hook-event)) arg))
                        overrides)))
    (dolist (override overrides)
      (should (string-search (concat "command=" (seance--toml-string hook)) override)))
    (should (seq-some (lambda (arg) (string-search ",async=true}" arg)) overrides))
    (should (equal (seance--toml-string "a \"b\" \\ c\n")
                   "\"a \\\"b\\\" \\\\ c\\n\""))))

(defconst seance-test-codex-transcript-lines
  '(((timestamp . "t") (ordinal . 0) (type . "session_meta")
     (payload . ((id . "s1") (cwd . "/src"))))
    ((type . "response_item")
     (payload . ((type . "message") (role . "user")
                 (content . [((type . "input_text")
                              (text . "<environment_context>x</environment_context>"))]))))
    ((type . "event_msg")
     (payload . ((type . "item_completed")
                 (item . ((type . "UserMessage")
                          (content . [((type . "text") (text . "Fix the bug"))]))))))
    ((type . "event_msg")
     (payload . ((type . "item_completed")
                 (item . ((type . "AgentMessage")
                          (content . [((type . "Text") (text . "Looking."))]))))))
    ((type . "event_msg")
     (payload . ((type . "item_completed")
                 (item . ((type . "Reasoning") (summary . "hmm"))))))
    ((type . "event_msg")
     (payload . ((type . "item_completed")
                 (item . ((type . "CommandExecution")
                          (command . ["/bin/zsh" "-lc" "make test"])
                          (aggregated_output . "ok"))))))
    ((type . "event_msg")
     (payload . ((type . "item_completed")
                 (item . ((type . "FileChange")
                          (changes . ((/src/seance.el . ((type . "update"))))))))))
    ((type . "event_msg")
     (payload . ((type . "item_completed")
                 (item . ((type . "AgentMessage")
                          (content . [((type . "Text") (text . "Fixed it."))]))))))
    ((type . "event_msg")
     (payload . ((type . "item_completed")
                 (item . ((type . "UserMessage")
                          (content . [((type . "text") (text . "Next"))]))))))
    ((type . "event_msg") (payload . ((type . "turn_aborted") (reason . "interrupted")))))
  "A Codex rollout, one JSON object per element.")

(ert-deftest seance-test-codex-transcript-renders-markdown ()
  (let ((file (make-temp-file "rollout" nil ".jsonl")))
    (unwind-protect
        (progn
          (with-temp-file file
            (dolist (line seance-test-codex-transcript-lines)
              (insert (json-serialize line) "\n")))
          (should (eq (seance--transcript-kind file) 'codex))
          (should (equal (seance-test-transcript-markdown file)
                         "# You

Fix the bug

## Codex

Looking.

- `Shell: make test`
- `Edit: /src/seance.el`

Fixed it.

# You

Next

*Interrupted*

")))
      (delete-file file))))

(ert-deftest seance-test-codex-command ()
  (should (equal (seance--codex-command '("/bin/zsh" "-lc" "ls -a")) "ls -a"))
  (should (equal (seance--codex-command '("git" "commit" "-m" "a b"))
                 "git commit -m \"a b\""))
  (should (equal (seance--codex-command "ls") "ls")))

(ert-deftest seance-test-directory-title-is-no-title ()
  ;; Codex titles its terminal with the directory's name.
  (seance-test-with-terminal terminal
    (seance-test-report "1" 'hook_event_name "SessionStart" 'cwd "/tmp/project")
    (let ((agent (gethash "1" seance--agents)))
      (with-current-buffer terminal
        (setq-local ghostel-title "⠋ project"))
      (should (equal (seance--agent-title agent) ""))
      (with-current-buffer terminal
        (setq-local ghostel-title "Fix login"))
      (should (equal (seance--agent-title agent) "Fix login")))))

(ert-deftest seance-test-codex-prompt-file ()
  (should (string-match-p seance--prompt-file-regexp
                          "/Users/me/.codex/editor/.tmpqHeODU.md"))
  (should-not (string-match-p seance--prompt-file-regexp
                              "/Users/me/.codex/editor/sub/notes.txt")))

;;; seance-test.el ends here
