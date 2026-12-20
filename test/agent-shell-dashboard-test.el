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

(ert-deftest agent-shell-dashboard-test-recent-title-fits-display-labels ()
  (let* ((custom '(:id "custom" :cwd "/tmp/project/"))
         (fallback '(:id "fallback" :cwd "/tmp/project/"))
         (title "CJK 会话状态调度分析")
         (agent-shell-dashboard-recent-sessions-function
          (lambda () (list custom fallback)))
         (calls nil)
         (agent-shell-dashboard-session-name-function
          (lambda (session)
            (push session calls)
            (when (eq session custom) title))))
    (with-temp-buffer
      (cl-letf (((symbol-function 'window-body-width) (lambda (&rest _) 120))
                ((symbol-function 'display-graphic-p) (lambda (&rest _) nil)))
        (agent-shell-dashboard--insert-recent-sessions))
      (should (equal (nreverse calls) (list custom fallback)))
      (dolist (session (list custom fallback))
        (goto-char (text-property-any (point-min) (point-max)
                                      'agent-shell-dashboard-session session))
        ;; The project field starts immediately after the second column stop.
        (let ((start (point)))
          (end-of-line)
          (should (search-backward "  project" start t)))
        (should (equal (get-text-property (1+ (match-beginning 0)) 'display)
                       `(space :align-to ,(+ 6 (string-width title))))))
      (goto-char (point-min))
      (should (search-forward title nil t))
      (should (equal (get-text-property (1- (point)) 'help-echo) title)))))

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
      (should (eq (get-text-property 0 'face field) 'default)))
    (let* ((title (make-string 5 ?会))
           (width (agent-shell-dashboard--title-column-width (list title) 5 40)))
      ;; The terminal width is 10 columns, but 15 are needed in this font.
      (should (= width 15))
      (should (equal (agent-shell-dashboard--column-field title width 'default) title))
      (should (= (agent-shell-dashboard--title-column-width (list title) 5 12) 12)))))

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

(ert-deftest agent-shell-dashboard-test-session-row-mouse-properties ()
  (let* ((a (generate-new-buffer " *dashboard-mouse-A*"))
         (b (generate-new-buffer " *dashboard-mouse-B*"))
         (agent-shell-dashboard-excerpt-function
          (lambda (_buffer _message) "A short summary")))
    (unwind-protect
        (progn
          (with-current-buffer a (setq default-directory "/tmp/project/"))
          (with-current-buffer b (setq default-directory "/tmp/project/"))
          (with-temp-buffer
            (agent-shell-dashboard-mode)
            (cl-letf (((symbol-function 'agent-shell-dashboard--category)
                       (lambda (buffer) (if (eq buffer b) 'unread 'working)))
                      ((symbol-function 'agent-shell-dashboard--linked-worktree-p)
                       (lambda (_cwd) nil))
                      ((symbol-function 'agent-shell--state) (lambda () nil))
                      ((symbol-function 'agent-shell-get-model-name)
                       (lambda (_state) "Model"))
                      ((symbol-function 'agent-shell-get-thought-level-name)
                       (lambda (_state) "High"))
                      ((symbol-function 'agent-shell-dashboard--last-agent-message)
                       (lambda (_buffer) "Would you like to continue?"))
                      ((symbol-function 'window-body-width) (lambda (&rest _) 120)))
              (let ((inhibit-read-only t))
                (agent-shell-dashboard--insert-needs-you (list b a))
                (agent-shell-dashboard--insert-sessions (list a b)))
              (require 'mouse)
              (should (eq (lookup-key agent-shell-dashboard-session-row-mouse-map
                                      [mouse-2])
                          #'agent-shell-dashboard-mouse-preview))
              ;; Both Needs you and Sessions live rows are one overlay each.
              (let ((rows 0) (pos (point-min)))
                (while (< pos (point-max))
                  (when (get-text-property pos 'agent-shell-dashboard-buffer)
                    (setq rows (1+ rows))
                    (let* ((buffer (get-text-property pos 'agent-shell-dashboard-buffer))
                           (end (next-single-property-change
                                 pos 'agent-shell-dashboard-buffer nil (point-max)))
                           (overlays (cl-remove-if-not
                                      (lambda (ov) (overlay-get ov 'mouse-face))
                                      (overlays-at pos))))
                      ;; The interactive row is an overlay, not text
                      ;; properties: equal adjacent `mouse-face' text
                      ;; properties would merge rows into one highlight run.
                      (should-not (get-text-property pos 'mouse-face))
                      (should-not (get-text-property pos 'keymap))
                      (should (eq (get-char-property pos 'mouse-face) 'highlight))
                      (should (eq (get-char-property pos 'keymap)
                                  agent-shell-dashboard-session-row-mouse-map))
                      (should (eq (get-char-property pos 'follow-link) 'mouse-face))
                      (should (= (length overlays) 1))
                      (let ((ov (car overlays)))
                        (should (eq (overlay-start ov) pos))
                        ;; The overlay covers the visible row text and stops
                        ;; before its trailing newline (a Needs you block
                        ;; extends over its summary sub-lines, so its end is
                        ;; past the table row's own newline).  Covering the
                        ;; trailing newline would bleed the highlight into the
                        ;; next line.
                        (should (>= (overlay-end ov) (1- end)))
                        (should (eq (char-after (overlay-end ov)) ?\n))
                        (should-not (get-char-property (overlay-end ov)
                                                       'mouse-face))
                        (should (eq (overlay-get ov 'agent-shell-dashboard-buffer)
                                    buffer))
                        (should (eq (overlay-get ov 'keymap)
                                    agent-shell-dashboard-session-row-mouse-map))
                        (should (eq (overlay-get ov 'follow-link) 'mouse-face))
                        (should (overlay-get ov 'evaporate)))
                      (goto-char pos)
                      (should (eq (key-binding [mouse-2])
                                  #'agent-shell-dashboard-mouse-preview))
                      ;; The row keymap must not shadow keyboard actions.
                      (should (eq (key-binding (kbd "o"))
                                  #'agent-shell-dashboard-open-other-window))
                      (should (eq (key-binding (kbd "RET"))
                                  #'agent-shell-dashboard-open))))
                  (setq pos (next-single-property-change
                             pos 'agent-shell-dashboard-buffer nil (point-max))))
                (should (= rows 3))
                (should (= (length (cl-remove-if-not
                                    (lambda (ov) (overlay-get ov 'mouse-face))
                                    (overlays-in (point-min) (point-max))))
                           3))
                ;; `mouse-on-link-p' sees the overlay's follow-link and
                ;; mouse-face, so quick mouse-1 clicks follow the row.
                (save-window-excursion
                  (delete-other-windows)
                  (set-window-buffer (selected-window) (current-buffer))
                  (let* ((row (text-property-any (point-min) (point-max)
                                                 'agent-shell-dashboard-buffer a))
                         (posn (list (selected-window) row '(0 . 0) 0 nil row)))
                    (should (eq (mouse-on-link-p posn) t))))
                ;; Needs you hint/excerpt sub-lines belong to the same block
                ;; overlay, so hover and clicks cover the whole session block,
                ;; while row navigation still stops only on the table row.
                (let ((block-ov
                       (let ((row (text-property-any (point-min) (point-max)
                                                     'agent-shell-dashboard-buffer b)))
                         (car (cl-remove-if-not
                               (lambda (ov) (overlay-get ov 'mouse-face))
                               (overlays-at row))))))
                  (should block-ov)
                  (dolist (text '("ends with a question" "A short summary"))
                    (goto-char (point-min))
                    (search-forward text)
                    (backward-char 1)
                    (should-not (agent-shell-dashboard--row-at-point-p
                                 (line-beginning-position)))
                    (should-not (get-text-property (point) 'agent-shell-dashboard-buffer))
                    (should (eq (get-char-property (point) 'mouse-face) 'highlight))
                    (should (eq (get-char-property (point) 'keymap)
                                agent-shell-dashboard-session-row-mouse-map))
                    (should (eq (get-char-property (point) 'follow-link) 'mouse-face))
                    (should (eq (get-char-property (point)
                                                   'agent-shell-dashboard-buffer)
                                b))
                    (should (eq (car (cl-remove-if-not
                                      (lambda (ov) (overlay-get ov 'mouse-face))
                                      (overlays-at (point))))
                                block-ov))
                    (save-window-excursion
                      (delete-other-windows)
                      (set-window-buffer (selected-window) (current-buffer))
                      (let ((posn (list (selected-window) (point) '(0 . 0) 0
                                        nil (point))))
                        (should (eq (mouse-on-link-p posn) t)))))
                  ;; The block overlay stops before its trailing newline so
                  ;; highlighting cannot bleed into the next row/heading.
                  (goto-char (point-min))
                  (search-forward "A short summary")
                  (should (eq (char-after (point)) ?\n))
                  (should (= (overlay-end block-ov) (point)))
                  (should-not (get-char-property (point) 'mouse-face)))
                ;; Recent session rows stay out of scope.
                (let ((session '(:id "recent" :cwd "/tmp/project/" :time 0)))
                  (goto-char (point-max))
                  (let ((inhibit-read-only t))
                    (agent-shell-dashboard--insert-recent-session-row
                     session '(12 . 12) "Recent"))
                  (goto-char (text-property-any (point-min) (point-max)
                                                'agent-shell-dashboard-session session))
                  (should (get-text-property (point) 'agent-shell-dashboard-session))
                  (should-not (get-text-property (point) 'keymap))
                  (should-not (get-text-property (point) 'mouse-face))
                  (should-not (get-char-property (point) 'keymap))
                  (should-not (get-char-property (point) 'mouse-face))
                  (should-not (get-char-property (point) 'follow-link)))
                ;; Full redraws call `erase-buffer'; evaporating overlays
                ;; must not accumulate across refreshes.
                (let ((inhibit-read-only t))
                  (erase-buffer))
                (should-not (cl-remove-if-not
                             (lambda (ov) (overlay-get ov 'mouse-face))
                             (overlays-in (point-min) (point-max))))))))
      (kill-buffer a)
      (kill-buffer b))))

(ert-deftest agent-shell-dashboard-test-mouse-preview ()
  (let ((dashboard (generate-new-buffer " *dashboard-mouse-open*"))
        (target (generate-new-buffer " *dashboard-mouse-target*"))
        (dead (generate-new-buffer " *dashboard-mouse-dead*"))
        (recent '(:id "recent")))
    (unwind-protect
        (progn
          (with-current-buffer dashboard
            (agent-shell-dashboard-mode)
            (let ((inhibit-read-only t))
              (insert (propertize "Live session row\n"
                                  'agent-shell-dashboard-buffer target)
                      "Not a row\n"
                      (propertize "Dead session row\n"
                                  'agent-shell-dashboard-buffer dead)
                      (propertize "Recent session row\n"
                                  'agent-shell-dashboard-session recent))))
          (kill-buffer dead)
          (save-window-excursion
            (delete-other-windows)
            (switch-to-buffer dashboard)
            (let* ((origin (selected-window))
                   (pos (text-property-any (point-min) (point-max)
                                           'agent-shell-dashboard-buffer target)))
              ;; Click from a non-selected dashboard window; the clicked
              ;; dashboard window becomes selected and keeps its point, while
              ;; the session previews in another window without taking focus.
              (let ((other (split-window-right)))
                (set-window-buffer other (get-buffer "*scratch*"))
                (select-window other)
                (agent-shell-dashboard-mouse-preview
                 (list 'mouse-2 (list origin pos '(0 . 0) 0)))
                (should (eq (window-buffer origin) dashboard))
                (should (= (window-point origin) pos))
                (should (eq (selected-window) origin))
                (should (eq (window-buffer other) target))
                (should (= (length (window-list)) 2)))))
          ;; An invalid click in a non-selected window must not select it or
          ;; move its point.
          (save-window-excursion
            (delete-other-windows)
            (switch-to-buffer dashboard)
            (goto-char (point-min))
            (let* ((origin (selected-window))
                   (other (split-window-right))
                   (bad (save-excursion
                          (goto-char (point-min))
                          (search-forward "Not a row")
                          (match-beginning 0))))
              (set-window-buffer other dashboard)
              (select-window other)
              (should-error
               (agent-shell-dashboard-mouse-preview
                (list 'mouse-2 (list origin bad '(0 . 0) 0)))
               :type 'user-error)
              (should (eq (selected-window) other))
              (should (= (window-point origin) (point-min)))))
          (dolist (case '(not-row dead recent no-position))
            (save-window-excursion
              (delete-other-windows)
              (switch-to-buffer dashboard)
              (goto-char (point-min))
              (let* ((origin (selected-window))
                     (event
                      (pcase case
                        ('not-row
                         (list 'mouse-2 (list origin
                                              (save-excursion
                                                (search-forward "Not a row")
                                                (match-beginning 0))
                                              '(0 . 0) 0)))
                        ('dead
                         (list 'mouse-2 (list origin
                                              (text-property-any
                                               (point-min) (point-max)
                                               'agent-shell-dashboard-buffer dead)
                                              '(0 . 0) 0)))
                        ('recent
                         (list 'mouse-2 (list origin
                                              (text-property-any
                                               (point-min) (point-max)
                                               'agent-shell-dashboard-session recent)
                                              '(0 . 0) 0)))
                        ('no-position
                         (list 'mouse-2 (list origin nil '(0 . 0) 0))))))
                (should-error
                 (agent-shell-dashboard-mouse-preview event)
                 :type 'user-error)
                (should (eq (selected-window) origin))
                (should (eq (window-buffer origin) dashboard))
                (should (= (length (window-list)) 1))))))
      (kill-buffer dashboard)
      (kill-buffer target)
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
                     (lambda (buffer) (if (eq buffer b) 'unread 'working)))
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

(defun agent-shell-dashboard-test--row-count (buffer session)
  "Count rows for SESSION in BUFFER, excluding headers and summaries."
  (with-current-buffer buffer
    (let ((pos (point-min)) (count 0))
      (while (< pos (point-max))
        (when (eq (get-text-property pos 'agent-shell-dashboard-buffer) session)
          (setq count (1+ count)))
        (setq pos (next-single-property-change
                   pos 'agent-shell-dashboard-buffer nil (point-max))))
      count)))

(defun agent-shell-dashboard-test--viewport (shell mode)
  "Create SHELL's viewport in MODE without requiring a running agent."
  ;; Header rendering needs live agent state; keep real association and modes.
  (cl-letf (((symbol-function 'agent-shell-viewport--update-header) #'ignore))
    (let ((viewport (agent-shell-viewport--buffer :shell-buffer shell)))
      (with-current-buffer viewport
        (funcall mode)
        (setq-local agent-shell-viewport--clean-up nil))
      viewport)))

(ert-deftest agent-shell-dashboard-test-display-hook-registration ()
  (let ((window-state-change-functions (list 'agent-shell-dashboard--track-seen))
        (window-selection-change-functions (list 'agent-shell-dashboard--track-seen))
        (agent-shell-mode-hook nil))
    (dotimes (_ 2) (agent-shell-dashboard--install-hooks))
    (should (equal window-state-change-functions
                   (list #'agent-shell-dashboard--track-dashboard-display)))
    (should-not (memq 'agent-shell-dashboard--track-seen
                      window-selection-change-functions))))

(defun agent-shell-dashboard-test--shell (name)
  "Make an isolated core session with a live pipe and no external agent."
  (let ((buffer (generate-new-buffer name)))
    (with-current-buffer buffer
      (setq-local major-mode 'agent-shell-mode
                  shell-maker--config (make-shell-maker-config :name "Agent")
                  shell-maker--busy nil
                  agent-shell--state (agent-shell--make-state :buffer buffer)
                  default-directory temporary-file-directory)
      (map-put! (map-elt agent-shell--state :session) :id name)
      (make-pipe-process :name name :buffer buffer :noquery t)
      (agent-shell-dashboard--register-session buffer))
    buffer))

(defmacro agent-shell-dashboard-test--with-sessions (&rest body)
  "Run BODY with real core sessions TARGET and OTHER and a visible DASHBOARD."
  (declare (indent 0) (debug t))
  `(let* ((dashboard (generate-new-buffer " *sync-dashboard*"))
          (agent-shell-dashboard-buffer-name (buffer-name dashboard))
          (agent-shell-dashboard--unseen (make-hash-table :test 'eq))
          (agent-shell-dashboard--activity (make-hash-table :test 'eq))
          (agent-shell-dashboard--session-order (make-hash-table :test 'eq))
          (agent-shell-dashboard--next-session-order 0)
          (agent-shell-dashboard--check-timer nil)
          (agent-shell-dashboard--debounce-timer nil)
          (agent-shell-dashboard-event-refresh t)
          (agent-shell-dashboard-event-refresh-delay 0.01)
          (agent-shell-dashboard-refresh-check-seconds nil)
          (agent-shell-dashboard-idle-refresh-seconds 30)
          (agent-shell-dashboard-recent-sessions-function (lambda () nil))
          (case-fold-search nil)
          (agent-shell-inhibit-system-sleep nil)
          (target (agent-shell-dashboard-test--shell " *sync-target*"))
          (other (agent-shell-dashboard-test--shell " *sync-other*")))
     (unwind-protect
         (cl-letf (((symbol-function 'agent-shell-dashboard--last-agent-message) (lambda (_) nil))
                   ((symbol-function 'agent-shell-dashboard--linked-worktree-p) (lambda (_) nil))
                   ((symbol-function 'agent-shell--update-fragment) (lambda (&rest _) nil))
                   ((symbol-function 'agent-shell--update-streamed-fragment) (lambda (&rest _) nil))
                   ((symbol-function 'agent-shell--delete-fragment) (lambda (&rest _) nil))
                   ((symbol-function 'agent-shell--update-header-and-mode-line) (lambda () nil))
                   ((symbol-function 'agent-shell--make-diff-infos) (lambda (&rest _) nil))
                   ((symbol-function 'agent-shell--make-tool-call-permission-text) (lambda (&rest _) "Allow?"))
                   ((symbol-function 'agent-shell-jump-to-latest-permission-button-row) (lambda () nil))
                   ((symbol-function 'agent-shell--start-idle-timer) (lambda (&rest _) nil))
                   ((symbol-function 'acp-send-response) (lambda (&rest _) nil)))
           (save-window-excursion
             (delete-other-windows)
             (switch-to-buffer dashboard)
             (agent-shell-dashboard-mode)
             (agent-shell-dashboard-refresh)
             (agent-shell-dashboard--cancel-refresh-timers)
             ,@body))
       (agent-shell-dashboard--cancel-refresh-timers)
       (dolist (buffer (list target other dashboard))
         (when (buffer-live-p buffer) (kill-buffer buffer)))
       (agent-shell-dashboard--cancel-refresh-timers))))

(defun agent-shell-dashboard-test--deliver-check ()
  "Deliver the pending event check without leaving a second timer queued."
  (when (timerp agent-shell-dashboard--debounce-timer)
    (cancel-timer agent-shell-dashboard--debounce-timer))
  (agent-shell-dashboard--run-scheduled-check))

(ert-deftest agent-shell-dashboard-test-live-title-width-on-refresh ()
  (agent-shell-dashboard-test--with-sessions
    (let ((title "会话状态与任务调度分析")
          (agent-shell-dashboard-idle-refresh-seconds nil))
      (with-current-buffer target
        (rename-buffer "*RDMA*")
        (setq default-directory "/tmp/layout-project/"))
      (with-current-buffer other
        (rename-buffer (concat "*" title "*"))
        (setq default-directory "/tmp/layout-project/"))
      (cl-letf (((symbol-function 'window-body-width) (lambda (&rest _) 120))
                ((symbol-function 'display-graphic-p) (lambda (&rest _) nil)))
        (cl-labels ((project-stops ()
                      (save-excursion
                        (goto-char (point-min))
                        (let (columns)
                          (while (search-forward "layout-project" nil t)
                            (push (get-text-property (1- (match-beginning 0)) 'display)
                                  columns))
                          columns))))
          (agent-shell-dashboard--check)
          (let ((stop `(space :align-to ,(+ 18 (string-width title)))))
            (should (equal (project-stops) (list stop stop)))
            (should (agent-shell-dashboard--goto-buffer-row target))
            (should (call-interactively (key-binding (kbd "u"))))
            (should (equal (project-stops) (list stop stop stop)))
            (should (call-interactively (key-binding (kbd "r"))))
            (should (equal (project-stops) (list stop stop))))
          (with-current-buffer other (rename-buffer "*短名*"))
          (agent-shell-dashboard--check)
          (should (equal (project-stops) '((space :align-to 23) (space :align-to 23)))))))))

(ert-deftest agent-shell-dashboard-test-turn-complete-checks-current-state ()
  (agent-shell-dashboard-test--with-sessions
    (with-current-buffer target
      (setq shell-maker--busy t)
      (agent-shell--emit-event :event 'agent-message-chunk))
    (agent-shell-dashboard-test--deliver-check)
    (should (= (agent-shell-dashboard-test--row-count dashboard target) 1))
    (with-current-buffer target
      (cl-letf (((symbol-function 'shell-maker--write-reply) (lambda (&rest _) nil)))
        (let ((shell-maker-finish-output-hook nil))
          (shell-maker-finish-output :config shell-maker--config :success nil)))
      (agent-shell--emit-event :event 'turn-complete))
    (should (timerp agent-shell-dashboard--debounce-timer))
    (agent-shell-dashboard-test--deliver-check)
    (should (eq (agent-shell-dashboard--category target) 'unread))
    (should (= (agent-shell-dashboard-test--row-count dashboard target) 2))
    ;; The same completion event may immediately start a queued prompt.
    (with-current-buffer target
      (agent-shell--emit-event :event 'turn-complete)
      (setq shell-maker--busy t))
    (agent-shell-dashboard-test--deliver-check)
    (should (eq (agent-shell-dashboard--category target) 'working))
    (should (= (agent-shell-dashboard-test--row-count dashboard target) 1))))

(ert-deftest agent-shell-dashboard-test-permission-events-refresh-both-directions ()
  (agent-shell-dashboard-test--with-sessions
    (let ((agent-shell-permission-responder-function nil))
      (with-current-buffer target (setq shell-maker--busy t))
      (agent-shell-dashboard--check)
      (with-current-buffer target
        (agent-shell--on-request
         :state agent-shell--state
         :acp-request '((id . 1) (method . "session/request_permission")
                        (params . ((toolCall . ((toolCallId . "tool") (title . "Command")
                                               (kind . "execute") (status . "pending")))
                                   (options . [((optionId . "allow") (name . "Allow")
                                                (kind . "allow_once"))]))))))
      (agent-shell-dashboard-test--deliver-check)
      (should (eq (agent-shell-dashboard--category target) 'waiting))
      (should (= (agent-shell-dashboard-test--row-count dashboard target) 2))
      (with-current-buffer target
        (agent-shell--send-permission-response
         :client nil :state agent-shell--state :request-id 1 :tool-call-id "tool" :option-id "allow"))
      (agent-shell-dashboard-test--deliver-check)
      (should (eq (agent-shell-dashboard--category target) 'working))
      (should (= (agent-shell-dashboard-test--row-count dashboard target) 1)))))

(ert-deftest agent-shell-dashboard-test-slow-metadata-and-manual-refresh ()
  (agent-shell-dashboard-test--with-sessions
    (with-current-buffer target
      (map-put! (map-elt agent-shell--state :session) :models
                '(((:model-id . "old") (:name . "Old")) ((:model-id . "new") (:name . "New"))))
      (map-put! (map-elt agent-shell--state :session) :model-id "old"))
    (agent-shell-dashboard-refresh)
    (let ((before (buffer-string)))
      (with-current-buffer target
        (cl-letf (((symbol-function 'agent-shell--send-request)
                   (lambda (&rest args) (funcall (plist-get args :on-success) nil))))
          (agent-shell--config-option-set-model-id :model-id "new"))
        (agent-shell--on-notification
         :state agent-shell--state
         :acp-notification '((method . "session/update")
                             (params . ((update . ((sessionUpdate . "usage_update")
                                                   (used . 2000) (size . 16000)))))))
        (agent-shell--on-notification
         :state agent-shell--state
         :acp-notification '((method . "session/update")
                             (params . ((update . ((sessionUpdate . "config_option_update")
                                                   (configOptions . [((id . "reasoning") (category . "thought_level")
                                                                      (type . "select") (currentValue . "high")
                                                                      (options . [((value . "high") (name . "High"))]))]))))))))
      (should-not (agent-shell-dashboard--unseen-p target))
      (agent-shell-dashboard--check)
      (should (equal before (buffer-string)))
      (setq agent-shell-dashboard--last-refresh-time (- (float-time) 31))
      (agent-shell-dashboard--check)
      (should (string-match-p "New" (buffer-string)))
      (should (string-match-p "2k/16k" (buffer-string)))
      (should (string-match-p "High" (buffer-string)))
      (with-current-buffer target
        (map-put! (map-elt agent-shell--state :session) :model-id "old"))
      ;; Manual g bypasses the slow-field deadline.
      (call-interactively (key-binding (kbd "g")))
      (should (string-match-p "Old" (buffer-string))))))

(ert-deftest agent-shell-dashboard-test-membership-and-process-death ()
  (agent-shell-dashboard-test--with-sessions
    (let ((new (agent-shell-dashboard-test--shell " *sync-new*")))
      (unwind-protect
          (progn
            (should (= (agent-shell-dashboard-test--row-count dashboard new) 0))
            (agent-shell-dashboard-test--deliver-check)
            (should (= (agent-shell-dashboard-test--row-count dashboard new) 1))
            (kill-buffer new)
            (agent-shell-dashboard-test--deliver-check)
            (should (= (agent-shell-dashboard-test--row-count dashboard new) 0)))
        (when (buffer-live-p new) (kill-buffer new))))
    (delete-process (get-buffer-process target))
    (should (eq (agent-shell-dashboard--category target) 'killed))
    (should-not (string-match-p "Killed" (buffer-string)))
    ;; No process event is required for the periodic fallback.
    (agent-shell-dashboard--check)
    (should (string-match-p "Killed" (buffer-string)))))

(ert-deftest agent-shell-dashboard-test-unchanged-check-does-no-expensive-work ()
  (agent-shell-dashboard-test--with-sessions
    (cl-letf (((symbol-function 'agent-shell-dashboard--render) (lambda () (ert-fail "Unexpected render")))
              ((symbol-function 'agent-shell-dashboard--model-columns) (lambda (_) (ert-fail "Model read")))
              ((symbol-function 'insert-file-contents) (lambda (&rest _) (ert-fail "Transcript read")))
              ((symbol-function 'directory-files) (lambda (&rest _) (ert-fail "History scan"))))
      (dotimes (_ 20) (agent-shell-dashboard--check)))))

(ert-deftest agent-shell-dashboard-test-hidden-check-and-ordinary-redisplay ()
  (agent-shell-dashboard-test--with-sessions
    (let ((before (buffer-string)))
      (switch-to-buffer "*scratch*")
      (with-current-buffer target
        (agent-shell--emit-event :event 'agent-message-chunk))
      (cl-letf (((symbol-function 'agent-shell-dashboard--fast-snapshot)
                 (lambda () (ert-fail "Checked hidden dashboard"))))
        (agent-shell-dashboard-test--deliver-check))
      (should (equal before (with-current-buffer dashboard (buffer-string))))
      (switch-to-buffer dashboard)
      (if noninteractive
          (run-hook-with-args 'window-state-change-functions (selected-frame))
        (sit-for 0.05))
      (should (= (agent-shell-dashboard-test--row-count dashboard target) 2)))))

(ert-deftest agent-shell-dashboard-test-content-events-exclude-input-and-separators ()
  (agent-shell-dashboard-test--with-sessions
    (with-current-buffer target
      (agent-shell--append-transcript :text "## User\n\nInput\n" :file-path nil)
      (agent-shell--append-transcript :text "\n\n" :file-path nil)
      (dolist (event '(input-submitted usage-update config-option-update permission-response turn-complete))
        (agent-shell--emit-event :event event))
      (should-not (agent-shell-dashboard--unseen-p target))
      (should (= (agent-shell-dashboard--activity-of target) 0))
      (dolist (event '(agent-message-chunk tool-call-update error))
        (remhash target agent-shell-dashboard--unseen)
        (agent-shell--emit-event :event event)
        (should (agent-shell-dashboard--unseen-p target))
        (should (> (agent-shell-dashboard--activity-of target) 0))))))

(ert-deftest agent-shell-dashboard-test-thought-plan-adapter-and-pending-restore ()
  (agent-shell-dashboard-test--with-sessions
    (with-current-buffer target
      (dolist (type '("agent_thought_chunk" "plan" "user_message_chunk" "usage_update"))
        (dolist (pending '(nil t))
          (remhash target agent-shell-dashboard--unseen)
          (remhash target agent-shell-dashboard--activity)
          (map-put! agent-shell--state :pending-restore pending)
          (let ((calls 0))
            (should (eq (agent-shell-dashboard--track-notification
                         (lambda (&rest _) (setq calls (1+ calls)) 'original-result)
                         :state agent-shell--state
                         :acp-notification `((method . "session/update")
                                             (params . ((update . ((sessionUpdate . ,type)))))))
                        'original-result))
            (should (= calls 1)))
          (should (eq (not (null (agent-shell-dashboard--unseen-p target)))
                      (and (not pending) (not (null (member type '("agent_thought_chunk" "plan")))))))))
      (map-put! agent-shell--state :pending-restore nil))))

(ert-deftest agent-shell-dashboard-test-session-restored-clears-replay-unseen ()
  (agent-shell-dashboard-test--with-sessions
    (with-current-buffer target
      (remhash target agent-shell-dashboard--unseen)
      (agent-shell--emit-event :event 'agent-message-chunk)
      (should (agent-shell-dashboard--unseen-p target))
      (should (eq (agent-shell-dashboard--category target) 'unread))
      (agent-shell--emit-event :event 'session-restored)
      (should-not (agent-shell-dashboard--unseen-p target))
      (should (eq (agent-shell-dashboard--category target) 'ready))
      ;; Output arriving after restore settles is a new reminder.
      (agent-shell--emit-event :event 'agent-message-chunk)
      (should (agent-shell-dashboard--unseen-p target)))))

(ert-deftest agent-shell-dashboard-test-subscription-reload-restart-and-cleanup ()
  (agent-shell-dashboard-test--with-sessions
    (agent-shell-dashboard--install-hooks)
    (agent-shell-dashboard--install-hooks)
    (with-current-buffer target
      (should (= (seq-count (lambda (sub) (eq (map-elt sub :on-event) #'agent-shell-dashboard--on-event))
                            (map-elt agent-shell--state :event-subscriptions)) 1))
      (setq agent-shell--state (agent-shell--make-state :buffer target))
      (agent-shell-dashboard--check)
      (agent-shell--emit-event :event 'agent-message-chunk)
      (should (agent-shell-dashboard--unseen-p target))
      (let ((state agent-shell--state))
        (kill-buffer target)
        (should-not (seq-find (lambda (sub) (eq (map-elt sub :on-event) #'agent-shell-dashboard--on-event))
                              (map-elt state :event-subscriptions)))))
    (should-not (advice-member-p #'agent-shell-dashboard--record-activity 'agent-shell--append-transcript))
    (should-not (advice-member-p #'agent-shell-dashboard--schedule-refresh 'agent-shell--append-transcript))))

(ert-deftest agent-shell-dashboard-test-event-deadline-is-not-postponed ()
  (agent-shell-dashboard-test--with-sessions
    (agent-shell-dashboard--schedule-refresh)
    (let ((timer agent-shell-dashboard--debounce-timer))
      (dotimes (_ 100) (agent-shell-dashboard--schedule-refresh))
      (should (eq timer agent-shell-dashboard--debounce-timer)))
    (with-current-buffer target (setq shell-maker--busy t))
    (sleep-for 0.05)
    (should-not agent-shell-dashboard--debounce-timer)
    (should (string-match-p "Busy" (buffer-string)))))

(ert-deftest agent-shell-dashboard-test-completion-during-another-session-stream ()
  (agent-shell-dashboard-test--with-sessions
    (setq agent-shell-dashboard-event-refresh-delay 0.02)
    (dolist (shell (list target other))
      (with-current-buffer shell
        (setq shell-maker--busy t)
        (agent-shell--emit-event :event 'agent-message-chunk)))
    (agent-shell-dashboard-test--deliver-check)
    (with-current-buffer target
      (setq shell-maker--busy nil)
      (agent-shell--emit-event :event 'turn-complete))
    (let (updated-during-stream)
      (dotimes (i 15)
        (with-current-buffer other (agent-shell--emit-event :event 'agent-message-chunk))
        (sleep-for 0.01)
        (when (and (< i 14) (= (agent-shell-dashboard-test--row-count dashboard target) 2))
          (setq updated-during-stream t)))
      (should updated-during-stream)
      (should (eq (agent-shell-dashboard--category other) 'working)))))

(ert-deftest agent-shell-dashboard-test-periodic-fallback-and-timer-cleanup ()
  (agent-shell-dashboard-test--with-sessions
    (setq agent-shell-dashboard-event-refresh nil
          agent-shell-dashboard-refresh-check-seconds 0.01)
    (agent-shell-dashboard--ensure-check-timer)
    (let ((timer agent-shell-dashboard--check-timer))
      (agent-shell-dashboard--ensure-check-timer)
      (should (eq timer agent-shell-dashboard--check-timer))
      (with-current-buffer target (setq shell-maker--busy t))
      (sleep-for 0.05)
      (should (string-match-p "Busy" (buffer-string)))
      (kill-buffer dashboard)
      (should-not agent-shell-dashboard--check-timer)
      (should-not (memq timer timer-list)))))

(ert-deftest agent-shell-dashboard-test-change-during-render-is-not-masked ()
  (agent-shell-dashboard-test--with-sessions
    (let ((render (symbol-function 'agent-shell-dashboard--render)))
      (cl-letf (((symbol-function 'agent-shell-dashboard--render)
                 (lambda ()
                   (funcall render)
                   ;; Model a core update while filesystem work yields.
                   (with-current-buffer target (setq shell-maker--busy t)))))
        (agent-shell-dashboard-refresh)
        (should-not (string-match-p "Busy" (buffer-string)))
        (agent-shell-dashboard--check)
        (should (string-match-p "Busy" (buffer-string)))))))

(ert-deftest agent-shell-dashboard-test-entry-records-visible-snapshot ()
  (agent-shell-dashboard-test--with-sessions
    (kill-buffer dashboard)
    ;; Batch mode cannot originate a user-interactive command loop.
    (cl-letf (((symbol-function 'called-interactively-p) (lambda (&rest _) t)))
      (setq dashboard (call-interactively #'agent-shell-dashboard)))
    (should (eq dashboard (current-buffer)))
    (should agent-shell-dashboard--was-visible)
    (should agent-shell-dashboard--last-refresh-time)
    (should (equal agent-shell-dashboard--render-snapshot
                   (agent-shell-dashboard--fast-snapshot)))
    (should (agent-shell-dashboard--buffer-at-point))
    (cl-letf (((symbol-function 'agent-shell-dashboard--render)
               (lambda () (ert-fail "Redundant first state check"))))
      (agent-shell-dashboard--check))))

(ert-deftest agent-shell-dashboard-test-thought-and-plan-through-core-dispatch ()
  (agent-shell-dashboard-test--with-sessions
    (with-current-buffer target
      (dolist (update '(((sessionUpdate . "agent_thought_chunk")
                         (content . ((type . "text") (text . "Thinking"))))
                        ((sessionUpdate . "plan") (entries . []))))
        (remhash target agent-shell-dashboard--unseen)
        (remhash target agent-shell-dashboard--activity)
        (agent-shell--on-notification
         :state agent-shell--state
         :acp-notification `((method . "session/update") (params . ((update . ,update)))))
        (should (agent-shell-dashboard--unseen-p target))
        (should (> (agent-shell-dashboard--activity-of target) 0))))))

(ert-deftest agent-shell-dashboard-test-existing-dashboard-gets-timer-owner-cleanup ()
  (agent-shell-dashboard-test--with-sessions
    ;; An existing buffer retains its old mode hooks across package reload.
    (remove-hook 'kill-buffer-hook #'agent-shell-dashboard--cancel-refresh-timers t)
    (setq agent-shell-dashboard-refresh-check-seconds 0.01)
    (agent-shell-dashboard--ensure-check-timer)
    (agent-shell-dashboard--ensure-check-timer)
    (agent-shell-dashboard--schedule-refresh)
    (let ((periodic agent-shell-dashboard--check-timer)
          (pending agent-shell-dashboard--debounce-timer))
      (should (= (seq-count (lambda (fn) (eq fn #'agent-shell-dashboard--cancel-refresh-timers))
                            kill-buffer-hook) 1))
      (kill-buffer dashboard)
      (should-not agent-shell-dashboard--check-timer)
      (should-not agent-shell-dashboard--debounce-timer)
      (should-not (memq periodic timer-list))
      (should-not (memq pending timer-list)))))

(ert-deftest agent-shell-dashboard-test-acknowledge-current-session ()
  (agent-shell-dashboard-test--with-sessions
    (let ((agent-shell-dashboard-event-refresh nil)
          (agent-shell-dashboard-idle-refresh-seconds nil))
      (dolist (buffer (list target other))
        (puthash buffer t agent-shell-dashboard--unseen))
      (agent-shell-dashboard-refresh)
      (should (agent-shell-dashboard--goto-buffer-row target))
      (should (eq (key-binding (kbd "r")) #'agent-shell-dashboard-acknowledge))
      (should (call-interactively (key-binding (kbd "r"))))
      (should-not (agent-shell-dashboard--unseen-p target))
      (should (agent-shell-dashboard--unseen-p other))
      (should (eq (agent-shell-dashboard--category target) 'ready))
      (should (= (agent-shell-dashboard-test--row-count dashboard target) 1))
      (should (= (agent-shell-dashboard-test--row-count dashboard other) 2))
      (should (eq (agent-shell-dashboard--buffer-at-point) target))
      (cl-letf (((symbol-function 'agent-shell-dashboard-refresh)
                 (lambda () (ert-fail "Redrew an unchanged acknowledgment"))))
        (should-not (agent-shell-dashboard-acknowledge target)))
      (goto-char (point-min))
      (should-error (agent-shell-dashboard-acknowledge) :type 'user-error)
      (should (agent-shell-dashboard--unseen-p other))
      ;; An update delivered during the acknowledgment's redraw is newer
      ;; than the reminder being cleared, and must remain unseen.
      (puthash target t agent-shell-dashboard--unseen)
      (let ((render (symbol-function 'agent-shell-dashboard--render)))
        (cl-letf (((symbol-function 'agent-shell-dashboard--render)
                   (lambda ()
                     (funcall render)
                     (with-current-buffer target
                       (agent-shell--emit-event :event 'agent-message-chunk)))))
          (should (agent-shell-dashboard-acknowledge target))))
      (should (agent-shell-dashboard--unseen-p target))
      (agent-shell-dashboard--check)
      (should (= (agent-shell-dashboard-test--row-count dashboard target) 2)))))

(ert-deftest agent-shell-dashboard-test-acknowledge-invalid-target ()
  (with-temp-buffer
    (insert (propertize "Recent session" 'agent-shell-dashboard-session '(:id "closed")))
    (goto-char (point-min))
    (dolist (command '(agent-shell-dashboard-acknowledge agent-shell-dashboard-mark-unread))
      (should-error (funcall command) :type 'user-error)
      (should-error (funcall command (current-buffer)) :type 'user-error)))
  (let ((dead (generate-new-buffer " *acknowledge-dead*")))
    (kill-buffer dead)
    (dolist (command '(agent-shell-dashboard-acknowledge agent-shell-dashboard-mark-unread))
      (should-error (funcall command dead) :type 'user-error))))

(ert-deftest agent-shell-dashboard-test-unread-survives-display ()
  (dolist (key '("RET" "o" "C-o" switch-to-buffer set-window-buffer
                agent-shell-viewport-view-mode agent-shell-viewport-edit-mode))
    (agent-shell-dashboard-test--with-sessions
      (let* ((agent-shell-dashboard-event-refresh nil)
             (viewport (when (memq key '(agent-shell-viewport-view-mode
                                        agent-shell-viewport-edit-mode))
                         (agent-shell-dashboard-test--viewport target key))))
        (unwind-protect
            (progn
              (dolist (buffer (list target other))
                (puthash buffer t agent-shell-dashboard--unseen))
              (agent-shell-dashboard-refresh)
              (should (agent-shell-dashboard--goto-buffer-row target))
              (let ((display-buffer-overriding-action '((display-buffer-same-window))))
                (cond
                 ((stringp key) (call-interactively (key-binding (kbd key))))
                 ((eq key 'switch-to-buffer) (switch-to-buffer target))
                 (t (set-window-buffer (split-window-right) (or viewport target)))))
              (should (get-buffer-window (or viewport target) 'visible))
              (if noninteractive
                  (run-hook-with-args 'window-state-change-functions (selected-frame))
                (sit-for 0.05))
              (should (agent-shell-dashboard--unseen-p target))
              (should (agent-shell-dashboard--unseen-p other))
              ;; Manual refresh and periodic state checks cannot acknowledge.
              (agent-shell-dashboard-refresh)
              (agent-shell-dashboard--check)
              (should (= (agent-shell-dashboard-test--row-count dashboard target) 2))
              (should (agent-shell-dashboard-acknowledge target))
              (should-not (agent-shell-dashboard--unseen-p target))
              (should (agent-shell-dashboard--unseen-p other))
              ;; Later output is a new reminder, including while still visible.
              (with-current-buffer target
                (agent-shell--emit-event :event 'agent-message-chunk))
              (should (agent-shell-dashboard--unseen-p target))
              (agent-shell-dashboard-refresh)
              (should (= (agent-shell-dashboard-test--row-count dashboard target) 2)))
          (when (buffer-live-p viewport) (kill-buffer viewport)))))))

(ert-deftest agent-shell-dashboard-test-visible-output-is-unread ()
  (agent-shell-dashboard-test--with-sessions
    (set-window-buffer (split-window-right) target)
    (with-current-buffer target
      (dolist (event '(agent-message-chunk tool-call-update error))
        (agent-shell--emit-event :event event)
        (agent-shell-dashboard-test--deliver-check)
        (should (agent-shell-dashboard--unseen-p target))
        (should (= (agent-shell-dashboard-test--row-count dashboard target) 2))
        (should (agent-shell-dashboard-acknowledge target))
        (should (= (agent-shell-dashboard-test--row-count dashboard target) 1)))
      (dolist (event '(input-submitted usage-update config-option-update turn-complete))
        (agent-shell--emit-event :event event))
      (should-not (agent-shell-dashboard--unseen-p target))
      (agent-shell--emit-event :event 'agent-message-chunk))
    (should (agent-shell-dashboard--unseen-p target))
    (agent-shell-dashboard--track-dashboard-display (selected-frame))
    (should (agent-shell-dashboard--unseen-p target))))

(ert-deftest agent-shell-dashboard-test-mark-unread-current-session ()
  (agent-shell-dashboard-test--with-sessions
    (let ((agent-shell-dashboard-event-refresh nil)
          (agent-shell-dashboard-idle-refresh-seconds nil)
          (ordinal (gethash target agent-shell-dashboard--session-order)))
      (set-window-buffer (split-window-right) target)
      (should (agent-shell-dashboard--goto-buffer-row target))
      (should (call-interactively (key-binding (kbd "u"))))
      (should (eq (agent-shell-dashboard--category target) 'unread))
      (should-not (agent-shell-dashboard--unseen-p other))
      (should (= (agent-shell-dashboard-test--row-count dashboard target) 2))
      (should (eq (agent-shell-dashboard--buffer-at-point) target))
      (should (string-match-p "Unread" (buffer-string)))
      (should (string-match-p "1 unread" (buffer-string)))
      (if noninteractive
          (run-hook-with-args 'window-state-change-functions (selected-frame))
        (sit-for 0.05))
      (agent-shell-dashboard-refresh)
      (agent-shell-dashboard--check)
      (should (agent-shell-dashboard--unseen-p target))
      (cl-letf (((symbol-function 'agent-shell-dashboard-refresh)
                 (lambda () (ert-fail "Redrew an unchanged unread reminder"))))
        (should-not (agent-shell-dashboard-mark-unread target)))
      (should (call-interactively (key-binding (kbd "r"))))
      (should (eq (agent-shell-dashboard--category target) 'ready))
      (should (= (agent-shell-dashboard-test--row-count dashboard target) 1))
      (should-not (gethash target agent-shell-dashboard--activity))
      (should (= ordinal (gethash target agent-shell-dashboard--session-order)))
      ;; Marking creates no historical persistence beyond the session buffer.
      (should (agent-shell-dashboard-mark-unread target))
      (kill-buffer target)
      (should-not (gethash target agent-shell-dashboard--unseen)))))

(ert-deftest agent-shell-dashboard-test-reminder-keybindings-reload ()
  (agent-shell-dashboard-test--with-sessions
    (let ((map agent-shell-dashboard-mode-map)
          (file (symbol-file 'agent-shell-dashboard 'defun))
          (agent-shell-dashboard-rename-function 'test-rename)
          (installs 0) renamed)
      ;; Model a dashboard left open across the previous keymap definitions.
      (keymap-set map "A" #'agent-shell-dashboard-acknowledge)
      (keymap-set map "r" #'agent-shell-dashboard-rename-at-point)
      (keymap-set map "R" #'agent-shell-dashboard-resume-session)
      (let ((counter (lambda (&rest _) (setq installs (1+ installs)))))
        (advice-add 'agent-shell-dashboard--install-hooks :before counter)
        (unwind-protect (load file nil t)
          (advice-remove 'agent-shell-dashboard--install-hooks counter)))
      (should (= installs 1))
      (should (eq map agent-shell-dashboard-mode-map))
      (dolist (binding agent-shell-dashboard--bindings)
        (should (eq (lookup-key map (kbd (car binding))) (cadr binding))))
      (should-not (eq (lookup-key map (kbd "A")) #'agent-shell-dashboard-acknowledge))
      (should (agent-shell-dashboard--goto-buffer-row target))
      (cl-letf (((symbol-function 'test-rename)
                 (lambda () (interactive) (setq renamed (current-buffer)))))
        (call-interactively (key-binding (kbd "R"))))
      (should (eq renamed target))
      (with-temp-buffer
        (agent-shell-dashboard--insert-actions)
        (should (string-match-p "\\[r\\] Mark as read" (buffer-string)))
        (should (string-match-p "\\[u\\] Mark as unread" (buffer-string)))
        (should (string-match-p "\\[R\\] Rename" (buffer-string)))
        (should-not (string-match-p "Reopen\\|\\[A\\]" (buffer-string)))))))

(ert-deftest agent-shell-dashboard-test-recent-cursor-survives-refresh ()
  (agent-shell-dashboard-test--with-sessions
    (let* ((recent '((:id "recent-a" :name "Recent A" :cwd "/tmp/")
                     (:id "recent-b" :name "Recent B" :cwd "/tmp/")
                     (:id "recent-c" :name "Recent C" :cwd "/tmp/")))
           ;; Discovery parses new plists on each refresh; object identity
           ;; cannot substitute for the stable session id.
           (agent-shell-dashboard-recent-sessions-function (lambda () (copy-tree recent)))
           (other-window (split-window-right)))
      (set-window-buffer other-window dashboard)
      (agent-shell-dashboard-refresh)
      (goto-char (point-min))
      (search-forward "Recent B")
      (beginning-of-line)
      (save-excursion
        (goto-char (point-min))
        (search-forward "Recent C")
        (set-window-point other-window (line-beginning-position)))
      (with-current-buffer target
        (agent-shell--emit-event :event 'agent-message-chunk))
      (agent-shell-dashboard-test--deliver-check)
      (should (equal (plist-get (agent-shell-dashboard--session-at-point) :id) "recent-b"))
      (should (equal (plist-get (get-text-property (window-point other-window)
                                                  'agent-shell-dashboard-session) :id)
                     "recent-c"))
      ;; Reordering the history must preserve each window's selected session.
      (setq recent (reverse recent))
      (agent-shell-dashboard-refresh)
      (should (equal (plist-get (agent-shell-dashboard--session-at-point) :id) "recent-b"))
      (should (equal (plist-get (get-text-property (window-point other-window)
                                                  'agent-shell-dashboard-session) :id)
                     "recent-c")))))

(ert-deftest agent-shell-dashboard-test-configurable-action-commands ()
  (agent-shell-dashboard-test--with-sessions
    (let* (renamed
           (agent-shell-dashboard-rename-function
            (lambda () (interactive) (setq renamed (current-buffer)))))
      (should (agent-shell-dashboard--goto-buffer-row target))
      (call-interactively (key-binding (kbd "R")))
      (should (eq renamed target))
      ;; Invalid custom actions report their configuration instead of invoking
      ;; a non-interactive function or signaling a symbol type error.
      (dolist (invalid (list nil 'undefined-test-action
                            (lambda () (ert-fail "Called a non-interactive action"))))
        (let ((agent-shell-dashboard-rename-function invalid))
          (call-interactively (key-binding (kbd "R"))))))))

(defmacro agent-shell-dashboard-test--with-summary-jobs (&rest body)
  "Run BODY with controlled summary JOBS and a live TARGET buffer."
  (declare (indent 0) (debug t))
  `(let ((target (generate-new-buffer " *summary-target*"))
         (agent-shell-dashboard--summary-cache (make-hash-table :test 'eq))
         (agent-shell-dashboard--summary-failures (make-hash-table :test 'eq))
         (agent-shell-dashboard--summary-inflight (make-hash-table :test 'eq))
         (refreshes 0) jobs)
     (unwind-protect
         (cl-letf (((symbol-function 'make-process)
                    (lambda (&rest args) (push args jobs) args))
                   ((symbol-function 'process-send-string) #'ignore)
                   ((symbol-function 'process-send-eof) #'ignore)
                   ((symbol-function 'process-status) (lambda (_) 'exit))
                   ((symbol-function 'process-exit-status)
                    (lambda (job) (or (plist-get job :test-exit-status) 0)))
                   ((symbol-function 'executable-find) (lambda (_) "/test/summarizer"))
                   ((symbol-function 'agent-shell-dashboard--maybe-refresh)
                    (lambda () (setq refreshes (1+ refreshes)))))
           ,@body)
       (dolist (job jobs)
         (when (buffer-live-p (plist-get job :buffer))
           (kill-buffer (plist-get job :buffer))))
       (when (buffer-live-p target) (kill-buffer target)))))

(defun agent-shell-dashboard-test--finish-summary (job text &optional status)
  "Complete controlled JOB with TEXT and exit STATUS."
  (when (buffer-live-p (plist-get job :buffer))
    (with-current-buffer (plist-get job :buffer) (insert text)))
  (setq job (plist-put job :test-exit-status (or status 0)))
  (funcall (plist-get job :sentinel) job "finished"))

(defmacro agent-shell-dashboard-test--with-conclusions-jobs (&rest body)
  "Run BODY with controlled JOBS and an isolated conclusions REPORT."
  (declare (indent 0) (debug t))
  `(agent-shell-dashboard-test--with-summary-jobs
     (let ((report (generate-new-buffer " *conclusions-report-test*"))
           (create-buffer (symbol-function 'get-buffer-create)))
       (unwind-protect
           (save-window-excursion
             (cl-letf (((symbol-function 'agent-shell-dashboard--buffers) (lambda () (list target)))
                       ((symbol-function 'get-buffer-create)
                        (lambda (name &rest args)
                          (if (equal name "*agent-shell-conclusions*") report
                            (apply create-buffer name args)))))
               ,@body))
         (when (buffer-live-p report) (kill-buffer report))))))

(ert-deftest agent-shell-dashboard-test-conclusions-completion-order ()
  (dolist (order '(old-first new-first))
    (agent-shell-dashboard-test--with-conclusions-jobs
      (agent-shell-dashboard-conclusions-default)
      (agent-shell-dashboard-conclusions-default)
      (let ((current (car jobs)) (old (cadr jobs)))
        (when (eq order 'new-first)
          (agent-shell-dashboard-test--finish-summary current "1| CURRENT RESULT\n"))
        (let ((before (with-current-buffer report (buffer-string))))
          (agent-shell-dashboard-test--finish-summary old "1| STALE RESULT\n")
          (should (equal before (with-current-buffer report (buffer-string)))))
        (when (eq order 'old-first)
          (agent-shell-dashboard-test--finish-summary current "1| CURRENT RESULT\n"))
        (with-current-buffer report
          (should (string-match-p "CURRENT RESULT" (buffer-string)))
          (should-not (string-match-p "STALE RESULT" (buffer-string)))
          (should-not agent-shell-dashboard--conclusions-request))
        (should-not (buffer-live-p (plist-get old :buffer)))
        (should-not (buffer-live-p (plist-get current :buffer)))))))

(ert-deftest agent-shell-dashboard-test-conclusions-start-failure ()
  (dolist (stage '(create send))
    (dolist (newer '(nil t))
      (agent-shell-dashboard-test--with-conclusions-jobs
        (let ((create (symbol-function 'make-process))
              (first t) failed-output deleted)
          (cl-letf (((symbol-function 'make-process)
                     (lambda (&rest args)
                       (if (or (not first) (eq stage 'send))
                           (apply create args)
                         (setq first nil failed-output (plist-get args :buffer))
                         (when newer (agent-shell-dashboard-conclusions-default))
                         (error "Controlled creation failure"))))
                    ((symbol-function 'process-send-string)
                     (lambda (job _text)
                       (when (and first (eq stage 'send))
                         (setq first nil failed-output (plist-get job :buffer))
                         (when newer (agent-shell-dashboard-conclusions-default))
                         (error "Controlled pipe failure"))))
                    ((symbol-function 'process-live-p)
                     (lambda (job) (and (memq job jobs) (not (memq job deleted)))))
                    ((symbol-function 'delete-process)
                     (lambda (job)
                       (push job deleted)
                       (agent-shell-dashboard-test--finish-summary job "1| FAILED RESULT" 1))))
            (agent-shell-dashboard-conclusions-default))
          (should-not (buffer-live-p failed-output))
          (should (= (length deleted) (if (eq stage 'send) 1 0)))
          (if (not newer)
              (with-current-buffer report
                (should (string-match-p "Failed to start" (buffer-string)))
                (should-not agent-shell-dashboard--conclusions-request))
            (with-current-buffer report
              (should (string-match-p "Analyzing" (buffer-string)))
              (should-not (string-match-p "Failed to start" (buffer-string))))
            (agent-shell-dashboard-test--finish-summary (car jobs) "1| CURRENT RESULT\n")
            (with-current-buffer report
              (should (string-match-p "CURRENT RESULT" (buffer-string)))
              (should-not agent-shell-dashboard--conclusions-request))))))))

(ert-deftest agent-shell-dashboard-test-conclusions-terminal-cleanup ()
  (dolist (failure '(exit-status empty killed-output killed-report))
    (agent-shell-dashboard-test--with-conclusions-jobs
      (agent-shell-dashboard-conclusions-default)
      (let ((job (car jobs)))
        (pcase failure
          ('killed-output (kill-buffer (plist-get job :buffer)))
          ('killed-report (kill-buffer report)))
        (agent-shell-dashboard-test--finish-summary
         job (if (eq failure 'empty) "" "1| UNUSABLE RESULT\n")
         (if (eq failure 'exit-status) 1 0))
        (should-not (buffer-live-p (plist-get job :buffer)))
        (when (buffer-live-p report)
          (with-current-buffer report
            (should-not agent-shell-dashboard--conclusions-request)
            (should-not (string-match-p "UNUSABLE RESULT" (buffer-string)))
            (should (string-match-p (if (eq failure 'exit-status) "process failed" "No output")
                                   (buffer-string)))))))))

(ert-deftest agent-shell-dashboard-test-summary-completion-order ()
  (dolist (order '(old-first new-first same-message))
    (agent-shell-dashboard-test--with-summary-jobs
      (agent-shell-dashboard-excerpt-summary target "OLD MESSAGE")
      (let ((old-job (car jobs)))
        (agent-shell-dashboard-excerpt-summary target "NEW MESSAGE")
        (when (eq order 'same-message)
          ;; Returning to the same content still creates a distinct request.
          (agent-shell-dashboard-excerpt-summary target "OLD MESSAGE"))
        (let* ((current-job (car jobs))
               (message (if (eq order 'same-message) "OLD MESSAGE" "NEW MESSAGE"))
               (count (length jobs)))
          (agent-shell-dashboard-excerpt-summary target message)
          (should (= count (length jobs)))
          (when (eq order 'new-first)
            (agent-shell-dashboard-test--finish-summary current-job "CURRENT SUMMARY\nextra"))
          (agent-shell-dashboard-test--finish-summary old-job "STALE SUMMARY")
          (agent-shell-dashboard-excerpt-summary target message)
          (should (= count (length jobs)))
          (unless (eq order 'new-first)
            (should (= refreshes 0))
            (agent-shell-dashboard-test--finish-summary current-job "CURRENT SUMMARY\nextra"))
          (should (equal (agent-shell-dashboard-excerpt-summary target message)
                         "CURRENT SUMMARY"))
          (should (= refreshes 1))
          (should-not (gethash target agent-shell-dashboard--summary-inflight))
          (should-not (buffer-live-p (plist-get old-job :buffer)))
          (should-not (buffer-live-p (plist-get current-job :buffer))))))))

(ert-deftest agent-shell-dashboard-test-summary-start-failure ()
  (dolist (newer '(nil t))
    (agent-shell-dashboard-test--with-summary-jobs
      (let ((create (symbol-function 'make-process))
            (first t) failed-output)
        (cl-letf (((symbol-function 'make-process)
                   (lambda (&rest args)
                     (if (not first)
                         (apply create args)
                       (setq first nil failed-output (plist-get args :buffer))
                       (when newer
                         (agent-shell-dashboard-excerpt-summary target "NEW MESSAGE"))
                       (error "Controlled process creation failure")))))
          (agent-shell-dashboard-excerpt-summary target "OLD MESSAGE"))
        (should-not (buffer-live-p failed-output))
        (if (not newer)
            (progn
              (should-not (gethash target agent-shell-dashboard--summary-inflight))
              (should (equal (agent-shell-dashboard-excerpt-summary target "OLD MESSAGE")
                             "OLD MESSAGE"))
              (should-not jobs))
          (should (= (length jobs) 1))
          (agent-shell-dashboard-excerpt-summary target "NEW MESSAGE")
          (should (= (length jobs) 1))
          (agent-shell-dashboard-test--finish-summary (car jobs) "CURRENT SUMMARY")
          (should (equal (agent-shell-dashboard-excerpt-summary target "NEW MESSAGE")
                         "CURRENT SUMMARY")))))))

(ert-deftest agent-shell-dashboard-test-summary-terminal-cleanup ()
  (dolist (failure '(exit-status empty killed-output killed-target))
    (agent-shell-dashboard-test--with-summary-jobs
      (puthash target '(0 . "PREVIOUS SUMMARY") agent-shell-dashboard--summary-cache)
      (agent-shell-dashboard-excerpt-summary target "NEW MESSAGE")
      (let ((job (car jobs)))
        (pcase failure
          ('killed-output (kill-buffer (plist-get job :buffer)))
          ('killed-target (kill-buffer target)))
        (agent-shell-dashboard-test--finish-summary
         job (if (eq failure 'empty) "" "ERROR OUTPUT")
         (if (eq failure 'exit-status) 1 0))
        (should-not (gethash target agent-shell-dashboard--summary-inflight))
        (should-not (buffer-live-p (plist-get job :buffer)))
        (should (equal (cdr (gethash target agent-shell-dashboard--summary-cache))
                       "PREVIOUS SUMMARY"))
        (if (eq failure 'killed-target)
            (should (= refreshes 0))
          (should (= refreshes 1))
          (should (equal (agent-shell-dashboard-excerpt-summary target "NEW MESSAGE")
                         "NEW MESSAGE"))
          (should (= (length jobs) 1))
          ;; After the cooldown, retry on render while retaining the excerpt.
          (setcdr (gethash target agent-shell-dashboard--summary-failures) 0)
          (should (equal (agent-shell-dashboard-excerpt-summary target "NEW MESSAGE")
                         "NEW MESSAGE"))
          (should (= (length jobs) 2))
          (agent-shell-dashboard-test--finish-summary (car jobs) "RECOVERED")
          (should (equal (agent-shell-dashboard-excerpt-summary target "NEW MESSAGE")
                         "RECOVERED")))))))

(ert-deftest agent-shell-dashboard-test-acknowledge-busy-does-not-mute-output ()
  (agent-shell-dashboard-test--with-sessions
    (with-current-buffer target
      (setq shell-maker--busy t)
      (agent-shell--emit-event :event 'agent-message-chunk))
    (agent-shell-dashboard-test--deliver-check)
    (should (agent-shell-dashboard--goto-buffer-row target))
    (should (call-interactively (key-binding (kbd "r"))))
    (should (eq (agent-shell-dashboard--category target) 'working))
    (should-not (agent-shell-dashboard--unseen-p target))
    (should (agent-shell-dashboard-mark-unread target))
    (should (eq (agent-shell-dashboard--category target) 'working))
    (should (agent-shell-dashboard-acknowledge target))
    (with-current-buffer target
      (agent-shell--emit-event :event 'agent-message-chunk)
      (setq shell-maker--busy nil)
      (agent-shell--emit-event :event 'turn-complete))
    (agent-shell-dashboard-test--deliver-check)
    (should (eq (agent-shell-dashboard--category target) 'unread))
    (should (= (agent-shell-dashboard-test--row-count dashboard target) 2))))

(ert-deftest agent-shell-dashboard-test-acknowledge-keeps-permission-wait ()
  (agent-shell-dashboard-test--with-sessions
    (let ((agent-shell-dashboard-event-refresh nil)
          (agent-shell-permission-responder-function nil))
      (with-current-buffer target
        (setq shell-maker--busy t)
        (agent-shell--emit-event :event 'agent-message-chunk)
        (agent-shell--on-request
         :state agent-shell--state
         :acp-request '((id . 1) (method . "session/request_permission")
                        (params . ((toolCall . ((toolCallId . "tool") (title . "Command")
                                               (kind . "execute") (status . "pending")))
                                   (options . [((optionId . "allow") (name . "Allow")
                                                (kind . "allow_once"))]))))))
      (agent-shell-dashboard-refresh)
      (should (agent-shell-dashboard--goto-buffer-row target))
      (cl-letf (((symbol-function 'acp-send-response)
                 (lambda (&rest _) (ert-fail "Acknowledgment answered a permission"))))
        (should (call-interactively (key-binding (kbd "r")))))
      (should-not (agent-shell-dashboard--unseen-p target))
      (should (eq (agent-shell-status :shell-buffer target) 'blocked))
      (should (eq (agent-shell-dashboard--category target) 'waiting))
      (should (equal (map-nested-elt (buffer-local-value 'agent-shell--state target)
                                    '(:tool-calls "tool" :permission-request-id)) 1))
      (should (agent-shell-dashboard-mark-unread target))
      (should (eq (agent-shell-dashboard--category target) 'waiting))
      (should (equal (map-nested-elt (buffer-local-value 'agent-shell--state target)
                                    '(:tool-calls "tool" :permission-request-id)) 1))
      (should (= (agent-shell-dashboard-test--row-count dashboard target) 2)))))

;;; agent-shell-dashboard-test.el ends here
