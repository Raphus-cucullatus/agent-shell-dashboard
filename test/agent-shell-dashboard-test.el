;;; agent-shell-dashboard-test.el --- Transcript regression tests -*- lexical-binding: t; -*-

(require 'ert)
(require 'agent-shell-dashboard)

(defvar projectile-known-projects nil)

(defun agent-shell-dashboard-test--parse (text)
  "Parse TEXT in a temporary standard transcript directory."
  (let* ((root (make-temp-file "agent-shell-dashboard-test-" t))
         (file (expand-file-name ".agent-shell/transcripts/session.md" root)))
    (unwind-protect
        (progn
          (make-directory (file-name-directory file) t)
          (with-temp-file file (insert text))
          (agent-shell-dashboard--parse-transcript file))
      (delete-directory root t))))

(ert-deftest agent-shell-dashboard-test-legacy-header ()
  (let ((session (agent-shell-dashboard-test--parse
                  "# Agent Shell Transcript

**Agent:** Example
**Started:** 2026-07-09 22:38:46
**Working Directory:** /tmp/project/
**Session ID:** legacy-session
**Title:** Legacy topic

---

## User (2026-07-09 22:38:46)

Hello
")))
    (should (equal (plist-get session :id) "legacy-session"))
    (should (equal (plist-get session :cwd) "/tmp/project/"))
    (should (equal (plist-get session :agent) "Example"))
    (should (equal (plist-get session :name) "Legacy topic"))
    (should (= (plist-get session :opened)
               (float-time (date-to-time "2026-07-09 22:38:46"))))))

(ert-deftest agent-shell-dashboard-test-frontmatter-header ()
  (let ((session (agent-shell-dashboard-test--parse
                  "---
agent: \"Example\"
started: 2026-12-01T21:15:54+08:00
working_directory: \"/tmp/project/\"
session_id: \"yaml-session\"
model: \"example-model\"
---

# Agent Shell Transcript

**Title:** 会话 topic

## User (2026-12-01 21:15:54)

**Session ID:** body-session
")))
    (should (equal (plist-get session :id) "yaml-session"))
    (should (equal (plist-get session :cwd) "/tmp/project/"))
    (should (equal (plist-get session :agent) "Example"))
    (should (equal (plist-get session :name) "会话 topic"))
    (should (= (plist-get session :opened)
               (float-time (date-to-time "2026-12-01T13:15:54Z"))))))

(ert-deftest agent-shell-dashboard-test-frontmatter-escaped-strings ()
  (let* ((cwd "/tmp/project \"quoted\" \\ 路径/")
         (title "Topic: \"quoted\" \\ 会话")
         (session (agent-shell-dashboard-test--parse
                   (format "---\nagent: \"Example\"\nsession_id: \"escaped\"\nworking_directory: %s\ntitle: %s\n---\n\n# Agent Shell Transcript\n"
                           (json-encode-string cwd)
                           (json-encode-string title)))))
    (should (equal (plist-get session :cwd) cwd))
    (should (equal (plist-get session :name) title))))

(ert-deftest agent-shell-dashboard-test-missing-id ()
  ;; The fixture must have a determinable cwd, so rejection tests the ID.
  (should (equal (plist-get (agent-shell-dashboard-test--parse
                            "---\nsession_id: \"valid\"\n---\n") :id)
                 "valid"))
  (dolist (header '("---\nagent: \"Example\"\n---\n"
                    "---\nsession_id: \"\"\n---\n"
                    "---\nsession_id: \"   \"\n---\n"
                    "---\nsession_id: \"broken\n---\n"
                    "---\nsession_id: \"unclosed\"\n"
                    "# Agent Shell Transcript\n"))
    (should-not
     (agent-shell-dashboard-test--parse
      (concat header "\n## User\n\n**Session ID:** body-only\n"
              "session_id: \"body-only\"\n")))))

(ert-deftest agent-shell-dashboard-test-quoted-header-trailing-data ()
  (dolist (value '("\"valid\" garbage" "\"valid\" \"another\""))
    (should-not (agent-shell-dashboard-test--parse
                 (format "---\nsession_id: %s\n---\n" value)))))

(ert-deftest agent-shell-dashboard-test-transcript-dirs ()
  (let* ((root (file-truename (make-temp-file "agent-shell-dashboard-test-" t)))
         (project (expand-file-name "known/" root))
         (alias (expand-file-name "alias/" root))
         (projectile (expand-file-name "projectile/" root))
         (custom (expand-file-name "custom/" root))
         (unregistered (expand-file-name "unregistered/" root))
         (shell (generate-new-buffer " *dashboard-directory-test*"))
         (remote-shell (generate-new-buffer " *dashboard-remote-directory-test*"))
         (projectile-known-projects (list projectile)))
    (unwind-protect
        (progn
          (dolist (dir (list (expand-file-name ".agent-shell/transcripts/" project)
                             (expand-file-name ".agent-shell/transcripts/" projectile)
                             (expand-file-name ".agent-shell/transcripts/" unregistered)
                             custom))
            (make-directory dir t))
          (make-symbolic-link project (directory-file-name alias))
          (with-current-buffer shell
            (setq-local default-directory unregistered)
            (setq-local agent-shell--transcript-file (expand-file-name "session.md" custom)))
          (with-current-buffer remote-shell
            (setq-local agent-shell--transcript-file "/ssh:test:/transcripts/session.md"))
          (let ((directory-p (symbol-function 'file-directory-p)))
            (cl-letf (((symbol-function 'project-known-project-roots)
                       (lambda () (list project alias "/ssh:test:/project/"
                                        (expand-file-name "missing/" root))))
                      ((symbol-function 'agent-shell-dashboard--buffers)
                       (lambda () (list shell remote-shell)))
                      ((symbol-function 'file-directory-p)
                       (lambda (dir)
                         ;; Remote paths must be excluded before filesystem access.
                         (should-not (file-remote-p dir))
                         (funcall directory-p dir))))
              (let ((from-project (let ((default-directory project))
                                    (agent-shell-dashboard--transcript-dirs)))
                    (from-unregistered (let ((default-directory unregistered))
                                         (agent-shell-dashboard--transcript-dirs))))
                (should (equal from-project from-unregistered))
                (should (equal (sort from-project #'string<)
                               (sort (list custom
                                           (expand-file-name ".agent-shell/transcripts/" project)
                                           (expand-file-name ".agent-shell/transcripts/" projectile))
                                     #'string<)))))))
      (kill-buffer shell)
      (kill-buffer remote-shell)
      (delete-directory root t))))

(ert-deftest agent-shell-dashboard-test-missing-cwd ()
  (let* ((root (file-name-as-directory
                (file-truename (make-temp-file "agent-shell-dashboard-test-" t))))
         (dir (expand-file-name ".agent-shell/transcripts/" root))
         (file (expand-file-name "session.md" dir))
         (custom (expand-file-name "custom.md" root)))
    (unwind-protect
        (progn
          (make-directory dir t)
          (dolist (header '("# Agent Shell Transcript\n\n**Session ID:** legacy\n"
                            "---\nsession_id: \"yaml\"\n---\n"
                            "---\nsession_id: \"empty\"\nworking_directory: \"\"\n---\n"
                            "---\nsession_id: \"relative\"\nworking_directory: \"relative/\"\n---\n"))
            (with-temp-file file (insert header))
            (with-temp-file custom (insert header))
            (dolist (default-directory (list root user-emacs-directory))
              (should (equal (plist-get (agent-shell-dashboard--parse-transcript file) :cwd)
                             root))
              (should-not (agent-shell-dashboard--parse-transcript custom))))
          ;; An explicit header works in custom storage and overrides the layout.
          (dolist (path (list file custom))
            (with-temp-file path
              (insert "---\nsession_id: \"explicit\"\nworking_directory: \"/tmp/explicit/\"\n---\n"))
            (should (equal (plist-get (agent-shell-dashboard--parse-transcript path) :cwd)
                           "/tmp/explicit/"))))
      (delete-directory root t))))

(ert-deftest agent-shell-dashboard-test-recent-discovery ()
  (let* ((dir (make-temp-file "agent-shell-dashboard-test-" t))
         (project-a (expand-file-name "a/" dir))
         (project-b (expand-file-name "b/" dir))
         (transcripts-a (expand-file-name ".agent-shell/transcripts/" project-a))
         (transcripts-b (expand-file-name ".agent-shell/transcripts/" project-b))
         (projectile-known-projects nil)
         (live (make-hash-table :test 'equal))
         (agent-shell-dashboard-recent-sessions-count 2))
    (unwind-protect
        (progn
          (make-directory transcripts-a t)
          (make-directory transcripts-b t)
          ;; A resumed session can have several transcript files.  Keep only
          ;; its newest file, and exclude live sessions before applying the cap.
          (dolist (spec '(("oldest.md" "capped" 500 a)
                          ("legacy.md" "legacy" 1000 a legacy)
                          ("older.md" "resumed" 2000 a)
                          ("newer.md" "resumed" 4000 b)
                          ("live.md" "live" 5000 b)))
            (let ((file (expand-file-name (nth 0 spec)
                                          (if (eq (nth 3 spec) 'a)
                                              transcripts-a transcripts-b))))
              (with-temp-file file
                (insert (if (nth 4 spec)
                            (format "# Agent Shell Transcript\n\n**Session ID:** %s\n"
                                    (nth 1 spec))
                          (format "---\nsession_id: %s\n---\n\n# Agent Shell Transcript\n"
                                  (json-encode-string (nth 1 spec))))))
              (set-file-times file (seconds-to-time (nth 2 spec)))))
          (puthash "live" t live)
          (cl-letf (((symbol-function 'project-known-project-roots)
                     (lambda () (list project-a project-b)))
                    ((symbol-function 'agent-shell-dashboard--buffers) (lambda () nil))
                    ((symbol-function 'agent-shell-dashboard--live-session-ids)
                     (lambda () live)))
            (let ((sessions (let ((default-directory project-a))
                              (agent-shell-dashboard--recent-sessions-default))))
              (should (equal sessions
                             (let ((default-directory project-b))
                               (agent-shell-dashboard--recent-sessions-default))))
              (should (equal (mapcar (lambda (s) (plist-get s :id)) sessions)
                             '("resumed" "legacy")))
              (should (= (plist-get (car sessions) :time) 4000))
              (should (equal (file-name-nondirectory
                              (plist-get (car sessions) :file)) "newer.md")))))
      (delete-directory dir t))))

(ert-deftest agent-shell-dashboard-test-recent-row ()
  (let* ((agent-shell-dashboard-session-name-function nil)
         (session '(:id "recent" :cwd "/tmp/project/" :name "Topic"
                    :opened 1000 :time 4000)))
    (should (equal (agent-shell-dashboard--session-label session) "Topic"))
    (should (equal (agent-shell-dashboard--session-label '(:cwd "/tmp/project/"))
                   "project"))
    (let ((agent-shell-dashboard-session-name-function (lambda (_s) "Custom")))
      (should (equal (agent-shell-dashboard--session-label session) "Custom")))
    (let ((date (format-time-string "%Y-%m-%d %H:%M" (seconds-to-time 4000)))
          (fallback-date (format-time-string "%Y-%m-%d %H:%M" (seconds-to-time 1000))))
      (with-temp-buffer
        (agent-shell-dashboard--insert-recent-session-row session)
        (should (string-match-p (concat "project  +" (regexp-quote date))
                                (buffer-string)))
        (should (equal (get-text-property (point-min) 'agent-shell-dashboard-session)
                       session))
        (goto-char (point-min))
        (search-forward "project")
        (should (equal (get-text-property (1- (point)) 'help-echo) "/tmp/project/"))
        (erase-buffer)
        (agent-shell-dashboard--insert-recent-session-row
         '(:id "fallback" :cwd "/tmp/project/" :opened 1000))
        (should (string-match-p (regexp-quote fallback-date) (buffer-string)))
        (erase-buffer)
        (agent-shell-dashboard--insert-recent-session-row '(:id "no-date"))
        (should (string-suffix-p "—\n" (buffer-string)))))))

(ert-deftest agent-shell-dashboard-test-recent-columns ()
  (let* ((time (float-time (encode-time 0 30 21 1 12 2026)))
         (date (format-time-string "%Y-%m-%d %H:%M" (seconds-to-time time)))
         (sessions (list (list :id "ascii" :name "Short title" :cwd "/tmp/project/" :time time)
                         (list :id "unicode" :name (make-string 40 ?会)
                               :cwd "/tmp/project-with-a-very-long-name/" :time time)))
         (agent-shell-dashboard-session-name-function nil))
    (dolist (width '(43 80 120))
      (with-temp-buffer
        (cl-letf (((symbol-function 'window-body-width) (lambda (&rest _) width)))
          (let ((agent-shell-dashboard-recent-sessions-function
                 (lambda () sessions)))
            (agent-shell-dashboard--insert-recent-sessions)))
        (let* ((lines (split-string (buffer-string) "\n" t))
               (header (seq-find (lambda (line) (string-match-p "Title.*Project.*Date" line))
                                 lines))
               (rows (seq-filter (lambda (line) (string-prefix-p "  ↻ " line)) lines))
               stops)
          (should (= (length rows) 2))
          ;; Compare display alignment stops, not character counts: fallback
          ;; fonts need not render a Chinese character as two Latin cells.
          (dolist (line (cons header rows))
            (let (columns)
              (dotimes (i (length line))
                (let ((display (get-text-property i 'display line)))
                  (when (eq (car-safe display) 'space)
                    (push (plist-get (cdr display) :align-to) columns)))
                (should-not (memq 'fixed-pitch
                                 (ensure-list (get-text-property i 'face line)))))
              (setq columns (nreverse columns))
              (should (= (length columns) 3))
              (if stops (should (equal columns stops)) (setq stops columns))))
          (should (<= (+ (car (last stops)) 16) width))
          (dolist (row rows) (should (string-match-p (regexp-quote date) row)))
          (should (string-match-p "…" (cadr rows))))))))

(ert-deftest agent-shell-dashboard-test-recent-field-pixels ()
  ;; Simulate a fallback font whose CJK glyphs are wider than string-width
  ;; predicts.  Keep the default face and fit within the actual pixel budget.
  (cl-letf (((symbol-function 'display-graphic-p) (lambda (&rest _) t))
            ((symbol-function 'default-font-width) (lambda () 8))
            ((symbol-function 'string-pixel-width)
             (lambda (text &optional _buffer)
               (seq-reduce (lambda (sum char) (+ sum (if (> char 127) 24 8))) text 0))))
    (let ((field (agent-shell-dashboard--column-field (make-string 20 ?会) 12 'default)))
      (should (<= (string-pixel-width field) (* 12 8)))
      (should (string-suffix-p "…" field))
      (should (eq (get-text-property 0 'face field) 'default)))))

(ert-deftest agent-shell-dashboard-test-pixel-api-versions ()
  (dolist (emacs-major-version '(29 30 31))
    (with-temp-buffer
      (let ((dashboard (current-buffer))
            (session (generate-new-buffer " *pixel-api-session*")))
        (unwind-protect
            (cl-letf (((symbol-function 'display-graphic-p) (lambda (&rest _) t))
                      ((symbol-function 'default-font-width) (lambda () 8))
                      ((symbol-function 'string-pixel-width)
                       (if (< emacs-major-version 31)
                           (lambda (text) (* 8 (string-width text)))
                         (lambda (text &optional buffer)
                           (should (eq buffer dashboard))
                           (* 8 (string-width text)))))
                      ((symbol-function 'agent-shell-dashboard--category) (lambda (_b) 'ready))
                      ((symbol-function 'agent-shell-dashboard--linked-worktree-p) (lambda (_dir) nil)))
              (should (= (length (agent-shell-dashboard--session-column-widths (list session))) 7))
              (should (stringp (agent-shell-dashboard--column-field "Long title" 5 'default))))
          (kill-buffer session))))))

(ert-deftest agent-shell-dashboard-test-live-columns-wide-badge ()
  (with-temp-buffer
    (cl-letf (((symbol-function 'display-graphic-p) (lambda (&rest _) t))
              ((symbol-function 'default-font-width) (lambda () 8))
              ((symbol-function 'string-pixel-width) (lambda (&rest _) (* 17 8)))
              ((symbol-function 'window-body-width) (lambda (&rest _) 80))
              ((symbol-function 'agent-shell-dashboard--category) (lambda (_b) 'ready))
              ((symbol-function 'agent-shell-dashboard--linked-worktree-p) (lambda (_dir) t)))
      ;; Include the indent and all six column gaps in the rendered extent.
      (should (<= (+ 14 (apply #'+ (agent-shell-dashboard--session-column-widths
                                   (list (current-buffer))))) 80)))))

(ert-deftest agent-shell-dashboard-test-resume-recent ()
  (with-temp-buffer
    (let ((target (current-buffer)) expected-no-focus)
      (cl-letf (((symbol-function 'agent-shell--auto-preferred-config) (lambda () 'test-config))
                ((symbol-function 'agent-shell--start)
                 (lambda (&rest args)
                   (should (equal (plist-get args :session-id) "yaml-session"))
                   (should (eq (plist-get args :config) 'test-config))
                   (should (plist-get args :new-session))
                   (should (equal (plist-get args :cwd) "/tmp/project/"))
                   (should (eq (plist-get args :no-focus) expected-no-focus))
                   (should (equal default-directory "/tmp/project/"))
                   target)))
        (should (eq (agent-shell-dashboard--resume-recent-default
                     '(:id "yaml-session" :cwd "/tmp/project/")) target))
        (setq expected-no-focus t)
        (should (eq (agent-shell-dashboard--resume-recent-default
                     '(:id "yaml-session" :cwd "/tmp/project/") t) target))
        (should-error (agent-shell-dashboard--resume-recent-default '(:id "yaml-session"))
                      :type 'user-error)))))

(ert-deftest agent-shell-dashboard-test-resume-cwd-core ()
  (let* ((root (make-temp-file "agent-shell-dashboard-test-" t))
         (target (expand-file-name "target/" root))
         (other (expand-file-name "other/" root))
         (agent-shell-cwd-function (lambda () other))
         (config '((:shell-prompt . "Test> ") (:shell-prompt-regexp . "Test> ")
                   (:buffer-name . "Test") (:mode-line-name . "Test")))
         actual-cwd)
    (unwind-protect
        (progn
          (make-directory target t)
          (make-directory other t)
          (cl-letf (((symbol-function 'agent-shell--auto-preferred-config) (lambda () config))
                    ((symbol-function 'shell-maker-start-v2)
                     (lambda (&rest _args)
                       (setq actual-cwd default-directory)
                       ;; Stop at the process creation boundary, after real cwd selection.
                       (throw 'started t))))
            (should (catch 'started
                      (agent-shell-dashboard--resume-recent-default
                       (list :id "resume-cwd" :cwd target)))))
          (should (equal actual-cwd target)))
      (delete-directory root t))))

(ert-deftest agent-shell-dashboard-test-other-window-live ()
  (let ((dashboard (generate-new-buffer " *dashboard-open-test*"))
        (target (generate-new-buffer " *dashboard-target-test*"))
        (spare (generate-new-buffer " *dashboard-spare-test*")))
    (unwind-protect
        (progn
          (with-current-buffer dashboard
            (agent-shell-dashboard-mode)
            (let ((inhibit-read-only t))
              (insert (propertize "Session\n" 'agent-shell-dashboard-buffer target)))
            (goto-char (point-min))
            (let ((display-buffer-overriding-action '((display-buffer-same-window))) called)
              (cl-letf (((symbol-function 'pop-to-buffer)
                         (lambda (buffer &rest _args)
                           (setq called t)
                           (should (eq buffer target))
                           (should (equal display-buffer-overriding-action
                                          '((display-buffer-same-window)))))))
                (call-interactively (key-binding (kbd "RET")))
                (should called))))
          (dolist (key '("o" "C-o"))
            (dolist (case '(single spare visible))
              (save-window-excursion
                (delete-other-windows)
                (switch-to-buffer dashboard)
                (goto-char (+ (point-min) 2))
                (when (memq case '(spare visible))
                  (set-window-buffer (split-window-right) (if (eq case 'visible) target spare)))
                (let ((origin (selected-window)) (pos (point)))
                  (dotimes (_ 2)
                    (select-window origin)
                    (call-interactively (key-binding (kbd key)))
                    (should (eq (window-buffer origin) dashboard))
                    (should (= (window-point origin) pos))
                    (should (= (length (window-list)) 2))
                    (should (not (eq (get-buffer-window target) origin)))
                    (should (eq (selected-window)
                                (if (equal key "C-o") origin (get-buffer-window target))))))))))
      (kill-buffer dashboard)
      (kill-buffer target)
      (kill-buffer spare))))

(ert-deftest agent-shell-dashboard-test-other-window-recent ()
  (let ((dashboard (generate-new-buffer " *dashboard-resume-test*"))
        (target (generate-new-buffer " *dashboard-restored-test*"))
        (agent-shell-dashboard-resume-recent-function #'agent-shell-dashboard--resume-recent-default)
        deferred no-focus)
    (unwind-protect
        (progn
          (with-current-buffer dashboard
            (agent-shell-dashboard-mode)
            (let ((inhibit-read-only t))
              (insert (propertize "Recent\n" 'agent-shell-dashboard-session
                                  '(:id "recent" :cwd "/tmp/")))))
          (cl-letf (((symbol-function 'agent-shell--auto-preferred-config) (lambda () 'test-config))
                    ((symbol-function 'agent-shell--start)
                     (lambda (&rest args)
                       (should (equal (plist-get args :session-id) "recent"))
                       (setq no-focus (plist-get args :no-focus))
                       ;; Model the core's prompt strategy: display later only
                       ;; when no-focus was not requested. Use its real wrapper.
                       (unless no-focus
                         (setq deferred (agent-shell--preserving-display-override
                                         (lambda () (agent-shell--display-buffer target)))))
                       target)))
            (dolist (key '("o" "C-o"))
              (save-window-excursion
                (delete-other-windows)
                (switch-to-buffer dashboard)
                (goto-char (point-min))
                (setq deferred nil no-focus nil)
                (let ((origin (selected-window)))
                  (call-interactively (key-binding (kbd key)))
                  (if (equal key "o")
                      (progn
                        (should-not no-focus)
                        (should deferred)
                        ;; The user can select another window while restoration
                        ;; is pending. Keep the original dashboard window intact.
                        (let ((other (split-window-right)))
                          (set-window-buffer other (get-buffer "*scratch*"))
                          (select-window other))
                        (funcall deferred)
                        (should (eq (selected-window) (get-buffer-window target))))
                    (should no-focus)
                    (should-not deferred)
                    (should (eq (selected-window) origin)))
                  (should (eq (window-buffer origin) dashboard))
                  (should (get-buffer-window target))
                  (should (= (length (window-list)) 2)))))))
      (kill-buffer dashboard)
      (kill-buffer target))))

(ert-deftest agent-shell-dashboard-test-other-window-errors ()
  (let ((dashboard (generate-new-buffer " *dashboard-errors-test*"))
        (dead (generate-new-buffer " *dashboard-dead-test*"))
        (live (generate-new-buffer " *dashboard-live-test*")))
    (unwind-protect
        (save-window-excursion
          (delete-other-windows)
          (switch-to-buffer dashboard)
          (agent-shell-dashboard-mode)
          (kill-buffer dead)
          (let ((inhibit-read-only t))
            (dolist (content (list "Header\n"
                                  (propertize "Dead session\n" 'agent-shell-dashboard-buffer dead)))
              (erase-buffer)
              (insert content)
              (goto-char (point-min))
              (dolist (key '("o" "C-o"))
                (should-error (call-interactively (key-binding (kbd key))) :type 'user-error)
                (should (eq (window-buffer (selected-window)) dashboard))
                (should (= (length (window-list)) 1))))
            (erase-buffer)
            (insert (propertize "Live\n" 'agent-shell-dashboard-buffer live))
            (goto-char (point-min))
            (cl-letf (((symbol-function 'display-buffer-reuse-window) (lambda (&rest _) nil))
                      ((symbol-function 'display-buffer-use-some-window) (lambda (&rest _) nil))
                      ((symbol-function 'display-buffer-pop-up-window) (lambda (&rest _) nil)))
              (dolist (key '("o" "C-o"))
                (should-error (call-interactively (key-binding (kbd key))) :type 'user-error)
                (should (eq (window-buffer (selected-window)) dashboard))))
            (erase-buffer)
            (insert (propertize "Recent\n" 'agent-shell-dashboard-session '(:id "recent")))
            (goto-char (point-min))
            (let ((agent-shell-dashboard-resume-recent-function
                   (lambda (_session &optional no-focus) (should no-focus) nil)))
              (should-error (call-interactively (key-binding (kbd "C-o"))) :type 'user-error)
              (should (eq (window-buffer (selected-window)) dashboard))
              (should (= (length (window-list)) 1)))))
      (kill-buffer dashboard)
      (kill-buffer live)
      (when (buffer-live-p dead) (kill-buffer dead)))))

(ert-deftest agent-shell-dashboard-test-model-columns ()
  (with-temp-buffer
    (let ((state '(:usage ((:context-used . 236000) (:context-size . 451000))))
          (thought "Xhigh"))
      (cl-letf (((symbol-function 'agent-shell--state) (lambda () state))
                ((symbol-function 'agent-shell-get-model-name)
                 (lambda (_state) "GPT-6.1-Sol (451k context)"))
                ((symbol-function 'agent-shell-get-thought-level-name) (lambda (_state) thought)))
        (should (equal (agent-shell-dashboard--model-columns (current-buffer))
                       '("GPT-6.1-Sol" "236k/451k" "Xhigh")))
        (setq state nil thought nil)
        (should (equal (agent-shell-dashboard--model-columns (current-buffer))
                       '("GPT-6.1-Sol" "—" "—")))))))

(ert-deftest agent-shell-dashboard-test-live-columns ()
  (let* ((a (generate-new-buffer " *Short title*"))
         (b (generate-new-buffer (concat " *" (make-string 40 ?会) "*")))
         (agent-shell-dashboard-excerpt-function (lambda (_buffer _message) "A short summary")))
    (unwind-protect
        (progn
          (with-current-buffer a (setq default-directory "/tmp/project/"))
          (with-current-buffer b (setq default-directory "/tmp/project-with-a-long-name/"))
          (cl-letf (((symbol-function 'agent-shell-dashboard--category)
                     (lambda (buffer) (if (eq buffer b) 'done 'working)))
                    ((symbol-function 'agent-shell-dashboard--linked-worktree-p)
                     (lambda (cwd) (equal cwd "/tmp/project-with-a-long-name/")))
                    ((symbol-function 'agent-shell--state)
                     (lambda () '(:usage ((:context-used . 236000) (:context-size . 451000)))))
                    ((symbol-function 'agent-shell-get-model-name)
                     (lambda (_state) "GPT-6.1-Sol (451k context)"))
                    ((symbol-function 'agent-shell-get-thought-level-name) (lambda (_state) "Xhigh"))
                    ((symbol-function 'agent-shell-dashboard--last-agent-message)
                     (lambda (_buffer) "Would you like to continue?")))
            (dolist (width '(80 120 180))
              (with-temp-buffer
                (agent-shell-dashboard-mode)
                (let ((inhibit-read-only t))
                  (cl-letf (((symbol-function 'window-body-width) (lambda (&rest _) width)))
                    (let ((widths (agent-shell-dashboard--session-column-widths (list a b))))
                      (agent-shell-dashboard--insert-needs-you (list b a) widths)
                      (agent-shell-dashboard--insert-sessions (list a b) widths))))
                (let ((headers 0) (rows 0) stops)
                  (goto-char (point-min))
                  (while (not (eobp))
                    (let* ((start (line-beginning-position))
                           (line (buffer-substring start (line-end-position)))
                           (row (get-text-property start 'agent-shell-dashboard-buffer))
                           (header (string-match-p "Status.*Title.*Project.*Model.*Context.*Thought.*Activity" line)))
                      (when header (setq headers (1+ headers)))
                      (when row (setq rows (1+ rows)))
                      (when (or row header)
                        (let (columns)
                          (dotimes (i (length line))
                            (let ((display (get-text-property i 'display line)))
                              (when (eq (car-safe display) 'space)
                                (push (plist-get (cdr display) :align-to) columns))))
                          (setq columns (nreverse columns))
                          (should (= (length columns) 7))
                          (if stops (should (equal columns stops)) (setq stops columns))
                          (should (<= (+ (car (last columns)) 9) width)))))
                    (forward-line 1))
                  (should (= headers 2))
                  (should (= rows 3)))
                (goto-char (point-min))
                (search-forward "A short summary")
                (should-not (agent-shell-dashboard--row-at-point-p (line-beginning-position)))
                (goto-char (text-property-any (point-min) (point-max) 'agent-shell-dashboard-buffer b))
                (call-interactively (key-binding (kbd "n")))
                (should (eq (agent-shell-dashboard--buffer-at-point) a))))))
      (kill-buffer a)
      (kill-buffer b))))

(ert-deftest agent-shell-dashboard-test-session-order ()
  (let* ((a (generate-new-buffer " *dashboard-order-A*"))
         (b (generate-new-buffer " *dashboard-order-B*"))
         (c (generate-new-buffer " *dashboard-order-C*"))
         (categories (make-hash-table :test 'eq))
         (agent-shell-dashboard--session-order (make-hash-table :test 'eq))
         (agent-shell-dashboard--next-session-order 0)
         (agent-shell-dashboard--activity (make-hash-table :test 'eq))
         (agent-shell-dashboard--unseen (make-hash-table :test 'eq)))
    (unwind-protect
        (cl-letf (((symbol-function 'agent-shell-dashboard--category)
                   (lambda (buffer) (gethash buffer categories 'working))))
          (should (equal (agent-shell-dashboard--sorted-sessions (list a b)) (list a b)))
          ;; Real activity updates and reversed MRU input must not move rows.
          (dolist (emitter (list b a b a))
            (with-current-buffer emitter (agent-shell-dashboard--record-activity))
            (should (equal (agent-shell-dashboard--sorted-sessions (list b a)) (list a b))))
          (with-current-buffer a (rename-buffer " *dashboard-order-renamed*" t))
          (puthash a 'ready categories)
          (puthash b 'waiting categories)
          (should (equal (agent-shell-dashboard--sorted-sessions (list b a)) (list a b)))
          (should (equal (agent-shell-dashboard--sorted-sessions (list c b a)) (list a b c)))
          (puthash a 'killed categories)
          (should (equal (agent-shell-dashboard--sorted-sessions (list a c b)) (list b c a)))
          (puthash a 'working categories)
          (should (equal (agent-shell-dashboard--sorted-sessions (list c a b)) (list a b c)))
          ;; Sorting also installs cleanup for buffers predating dashboard load.
          (kill-buffer b)
          (should-not (gethash b agent-shell-dashboard--session-order))
          (should-not (gethash b agent-shell-dashboard--activity))
          (should-not (gethash b agent-shell-dashboard--unseen))
          (should (equal (agent-shell-dashboard--sorted-sessions (list c a)) (list a c))))
      (dolist (buffer (list a b c))
        (when (buffer-live-p buffer) (kill-buffer buffer))))))

(ert-deftest agent-shell-dashboard-test-render-session-order ()
  (let* ((a (generate-new-buffer " *dashboard-render-A*"))
         (b (generate-new-buffer " *dashboard-render-B*"))
         (agent-shell-dashboard--session-order (make-hash-table :test 'eq))
         (agent-shell-dashboard--next-session-order 0)
         (agent-shell-dashboard--activity (make-hash-table :test 'eq))
         sessions needs-you)
    (unwind-protect
        (progn
          (agent-shell-dashboard--register-session a)
          (agent-shell-dashboard--register-session b)
          (puthash a 100 agent-shell-dashboard--activity)
          (puthash b 200 agent-shell-dashboard--activity)
          (with-temp-buffer
            (cl-letf (((symbol-function 'agent-shell-dashboard--buffers) (lambda () (list b a)))
                      ((symbol-function 'agent-shell-dashboard--category) (lambda (_b) 'waiting))
                      ((symbol-function 'agent-shell-dashboard--insert-sessions)
                       (lambda (buffers &optional _widths) (setq sessions buffers)))
                      ((symbol-function 'agent-shell-dashboard--insert-needs-you)
                       (lambda (buffers &optional _widths) (setq needs-you buffers)))
                      ((symbol-function 'agent-shell-dashboard--insert-recent-sessions) #'ignore))
              (agent-shell-dashboard--render)))
          (should (equal sessions (list a b)))
          (should (equal needs-you (list b a))))
      (kill-buffer a)
      (kill-buffer b))))

(ert-deftest agent-shell-dashboard-test-item-navigation ()
  (with-temp-buffer
    (agent-shell-dashboard-mode)
    (let ((inhibit-read-only t) rows)
      (insert "Banner\n\nNeeds you\n\n")
      (push (point) rows)
      (insert (propertize "Waiting session\n" 'agent-shell-dashboard-buffer 'waiting))
      (insert "  Reply excerpt\n\nSessions\n\n")
      (push (point) rows)
      (insert (propertize "Ready session\n" 'agent-shell-dashboard-buffer 'ready))
      (insert "\nQuick actions\n  [c] New session\n\nRecent sessions\n\n"
              "    Title  Project  Date\n")
      (push (point) rows)
      (insert (propertize "Recent session\n" 'agent-shell-dashboard-session '(:id "recent")))
      (insert "\nFooter\n")
      (setq rows (nreverse rows))
      (goto-char (point-min))
      ;; Dispatch the actual keys, rather than calling navigation functions.
      (dolist (pos rows)
        (call-interactively (key-binding (kbd "n")))
        (should (= (point) pos)))
      (call-interactively (key-binding (kbd "n")))
      (should (= (point) (car (last rows))))
      (dolist (pos (cdr (reverse rows)))
        (call-interactively (key-binding (kbd "p")))
        (should (= (point) pos)))
      (call-interactively (key-binding (kbd "p")))
      (should (= (point) (car rows)))
      (goto-char (point-max))
      (call-interactively (key-binding (kbd "p")))
      (should (= (point) (car (last rows))))))
  (with-temp-buffer
    (agent-shell-dashboard-mode)
    (let ((inhibit-read-only t)) (insert "No sessions\n\nQuick actions\n"))
    (goto-char (point-min))
    (call-interactively (key-binding (kbd "n")))
    (should (= (point) (point-min)))
    (call-interactively (key-binding (kbd "p")))
    (should (= (point) (point-min)))))

(ert-deftest agent-shell-dashboard-test-modus-after-compilation ()
  (let* ((colors '(blue-warmer fg-dim red-warmer cyan-cooler yellow-warmer
                  magenta-cooler green-cooler bg-green-subtle bg-yellow-subtle
                  bg-red-subtle green-faint border red bg-cyan-subtle))
         (compiled (cl-letf (((symbol-function 'modus-themes-with-colors) nil))
                     (let ((function (symbol-function 'agent-shell-dashboard--apply-theme-faces))
                           (byte-compile-warnings nil))
                       (if (subrp function) function (byte-compile function)))))
         (active t) applied)
    (cl-letf (((symbol-function 'agent-shell-dashboard--modus-active-p) (lambda () active))
              ((symbol-function 'modus-themes-with-colors)
               (cons 'macro
                     (lambda (&rest body)
                       `(let ,(mapcar (lambda (color) (list color "#112233")) colors)
                          ,@body))))
              ((symbol-function 'face-spec-set)
               (lambda (face spec &rest _args) (push (cons face spec) applied))))
      ;; The macro becomes available only after the caller has been compiled.
      (funcall compiled)
      (let ((spec (cdr (assq 'agent-shell-dashboard-banner applied))))
        (should (equal (plist-get (cdr (car spec)) :foreground) "#112233")))
      (setq active nil applied nil)
      (funcall compiled)
      (should (= (length applied) (length agent-shell-dashboard--faces)))
      (should (seq-every-p (lambda (entry) (null (cdr entry))) applied)))))

;;; agent-shell-dashboard-test.el ends here
