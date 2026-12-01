;;; agent-shell-dashboard-test.el --- Transcript regression tests -*- lexical-binding: t; -*-

(require 'ert)
(require 'agent-shell-dashboard)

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
