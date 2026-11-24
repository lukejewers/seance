;;; seance-test.el --- Tests for seance -*- lexical-binding: t; -*-

;;; Code:

(require 'ert)
(require 'seance)
(require 'map)

(defconst seance-test-hook
  (expand-file-name "../bin/seance-hook"
                    (file-name-directory (or load-file-name buffer-file-name))))

(defmacro seance-test-with-terminal (buffer &rest body)
  "Run BODY with BUFFER bound to a fresh terminal buffer tagged \"1\"."
  (declare (indent 1))
  `(let ((seance--agents (make-hash-table :test #'equal))
         (seance-notify-function #'ignore)
         (,buffer (generate-new-buffer "*seance-test*")))
     (unwind-protect
         (progn
           (with-current-buffer ,buffer
             (setq seance--id "1"))
           ,@body)
       (kill-buffer ,buffer))))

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
  (should (eq (seance--event-status '((hook_event_name . "Stop"))) 'done))
  (should (eq (seance--event-status '((hook_event_name . "SessionEnd"))) 'ended))
  (should-not (seance--event-status '((hook_event_name . "Notification")
                                          (notification_type . "idle_prompt"))))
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
    (let ((notified nil)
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

(ert-deftest seance-test-board-shows-terminal-title ()
  (seance-test-with-terminal terminal
    (seance-test-report "1" 'hook_event_name "UserPromptSubmit" 'cwd "/tmp")
    (with-current-buffer terminal
      (setq-local ghostel-title "✳ Fix login bug"))
    (save-window-excursion
      (seance)
      (should (string-match-p "working.*seance-test.*Fix login bug.*/tmp"
                              (buffer-string)))
      (should-not (string-match-p "✳" (buffer-string))))
    (kill-buffer seance-buffer-name)))

(ert-deftest seance-test-board-without-title ()
  (seance-test-with-terminal terminal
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

(ert-deftest seance-test-switch-to-agent-without-agents ()
  (let ((seance--agents (make-hash-table :test #'equal)))
    (should-error (seance--read-agent-buffer "Agent") :type 'user-error)))

(ert-deftest seance-test-format-age ()
  (should (equal (seance--format-age 5) "5s"))
  (should (equal (seance--format-age 125) "2m"))
  (should (equal (seance--format-age 7300) "2h"))
  (should (equal (seance--format-age 200000) "2d")))

(defun seance-test-run-hook (env input)
  "Run the hook script with ENV and stdin INPUT.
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
                         (call-process-region (point-min) (point-max) seance-test-hook
                                              nil nil nil))))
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

(ert-deftest seance-test-hook-skips-untracked-terminals ()
  (dolist (env '(("SEANCE_ID") ("SEANCE_ID=") ("SEANCE_ID=1;rm")))
    (let ((result (seance-test-run-hook env "{\"hook_event_name\":\"Stop\"}")))
      (should (= (car result) 0))
      (should-not (nth 1 result)))))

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
  `(let ((,calls nil))
     (cl-letf (((symbol-function 'ghostel-mode) #'ignore)
               ((symbol-function 'ghostel-exec)
                (lambda (buffer program &optional args _identity)
                  (push (list buffer program args
                              (buffer-local-value 'default-directory buffer))
                        ,calls))))
       ,@body)))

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
        (should (equal claude-args
                       (list "--plugin-dir" (directory-file-name seance--root)
                             "--verbose")))
        (should (equal pi-args
                       (list "-e" (expand-file-name "pi/seance.ts" seance--root))))))))

(ert-deftest seance-test-integration-args-skip-other-programs ()
  (should-not (seance--integration-args "aider")))

(ert-deftest seance-test-integration-files-exist ()
  (should (file-exists-p (expand-file-name "hooks/hooks.json" seance--root)))
  (should (file-executable-p (expand-file-name "bin/seance-hook" seance--root))))

;;; seance-test.el ends here
