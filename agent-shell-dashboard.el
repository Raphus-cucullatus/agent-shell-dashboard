;;; agent-shell-dashboard.el --- A landing page for agent-shell -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Wanderson Ferreira

;; Author: Wanderson Ferreira
;; Maintainer: Wanderson Ferreira
;; URL: https://github.com/wandersoncferreira/agent-shell-dashboard
;; Version: 0.1.0
;; Package-Requires: ((emacs "29.1") (agent-shell "0.88.2"))
;; Keywords: convenience, tools

;; This file is not part of GNU Emacs.

;; Released under the MIT License; see the LICENSE file for details.

;;; Commentary:

;; A dashboard / landing page for `agent-shell', modelled after
;; doom-dashboard but focused on live agent sessions.  It surfaces, in a
;; single read-only buffer:
;;
;;   - an ASCII banner + a one-line heartbeat (session counts)
;;   - "Needs you": the triage queue (permission requests + ready sessions
;;     with unread results, with a one-line excerpt of the last message)
;;   - "Sessions": every live agent-shell buffer with a status badge,
;;     working directory, model and relative activity time
;;   - "Quick actions": a keybinding menu
;;   - "Recent sessions": the latest previous (closed) agent-shell sessions,
;;     discovered from transcript files; RET on one resumes it
;;   - a stats footer line
;;
;; All state is read from `agent-shell' *core* only (`agent-shell-buffers',
;; `agent-shell-status', `agent-shell-get-model-name', the buffer's
;; `default-directory').  The "Unread" result reminder distinction and
;; activity-recency come from this package's own lightweight tracker — there is
;; no dependency on `agent-shell-manager' or any personal configuration.
;;
;; Agent action keys delegate to configurable commands
;; (`agent-shell-dashboard-*-function'), defaulting to agent-shell core
;; commands.  Point them at your own commands to customise behaviour without
;; touching this file.  See the Customization section.
;;
;; Refresh: on-demand (`g'), coalesced critical events, and cheap periodic
;; checks while visible.  Low-priority fields refresh less often.
;;
;; Colors are pulled from the live modus palette (via
;; `modus-themes-with-colors') and re-applied on `enable-theme-functions',
;; so the light/dark toggle keeps working — matching the approach in the
;; author's `my-theme-overrides.el'.  Without modus, the static face
;; defaults below are used.
;;
;; Landing page:
;;   (setq initial-buffer-choice #'agent-shell-dashboard)

;;; Code:

(require 'agent-shell)
(require 'subr-x)
(require 'seq)
(require 'map)
(require 'cl-lib)
(require 'json)
(require 'project)
(require 'modus-themes nil t)

(defvar projectile-known-projects)

(declare-function evil-set-initial-state "evil-core" (mode state))
(declare-function evil-define-key* "evil-core" (state keymap key def &rest bindings))

;;;; Customization

(defgroup agent-shell-dashboard nil
  "A landing page for `agent-shell'."
  :group 'agent-shell
  :prefix "agent-shell-dashboard-")

(defcustom agent-shell-dashboard-buffer-name "*agent-shell-dashboard*"
  "Name of the dashboard buffer."
  :type 'string)

(defcustom agent-shell-dashboard-banner
  '("   __ _  __ _  ___ _ __ | |_   ___| |__   ___| | |"
    "  / _` |/ _` |/ _ \\ '_ \\| __| / __| '_ \\ / _ \\ | |"
    " | (_| | (_| |  __/ | | | |_  \\__ \\ | | |  __/ | |"
    "  \\__,_|\\__, |\\___|_| |_|\\__| |___/_| |_|\\___|_|_|"
    "        |___/")
  "ASCII banner shown at the top of the dashboard, as a list of lines."
  :type '(repeat string))

(defcustom agent-shell-dashboard-idle-refresh-seconds 30
  "Seconds between full refreshes of an otherwise unchanged visible dashboard.
Updates low-priority fields such as models, usage, recent sessions and
relative times.  This no longer requires Emacs to be idle.  Set to nil
to disable these full refreshes; state changes and manual refresh still work."
  :type '(choice (const :tag "Disabled" nil) (integer :tag "Seconds")))

(defcustom agent-shell-dashboard-event-refresh t
  "When non-nil, check a visible dashboard shortly after critical events.
Events request a check of current core state rather than assigning a
dashboard status.  Periodic state checks remain available when nil."
  :type 'boolean)

(defcustom agent-shell-dashboard-event-refresh-delay 0.2
  "Delay in seconds before an event-requested state check.
Requests are coalesced without postponing an already scheduled check."
  :type 'number)

(defcustom agent-shell-dashboard-refresh-check-seconds 1
  "Seconds between cheap state checks while the dashboard is visible.
Checks session membership, badges, names and working directories without
reading transcripts.  Render only on change or when a full refresh is due.
Set to nil to disable periodic checks.  Reload the dashboard to change an
already running timer's interval."
  :type '(choice (const :tag "Disabled" nil) number))

(defcustom agent-shell-dashboard-recent-sessions-count 8
  "Maximum number of recent (previous) agent-shell sessions to list.
Sessions are discovered from agent-shell transcript files under each
known project's `.agent-shell/transcripts/' directory and live transcript
directories, newest first, excluding sessions that are already open."
  :type 'integer)

(defcustom agent-shell-dashboard-recent-sessions-function
  #'agent-shell-dashboard--recent-sessions-default
  "Function returning recent resumable sessions, newest first.
Called with no arguments; must return a list of plists, each with
`:id' (session id string), `:cwd' (working directory), `:agent'
\(display name), `:opened' (a `float-time' for when the session was
started) and `:time' (a `float-time' for recency ordering and display).  An
optional `:name' overrides the displayed buffer name.  The default
scans transcript files written by agent-shell; override to source
sessions differently."
  :type 'function)

(defcustom agent-shell-dashboard-session-name-function nil
  "Function mapping a recent-session plist to its buffer name, or nil.
Called with the session plist; should return the buffer/session name
string to show in the first column of the Recent sessions section, or
nil to fall back.  A closed session's buffer name is not recorded in the
transcript, so set this to look it up in your own session-name store
\(keyed by the plist's `:id').  When nil or it returns nil, the column
falls back to the plist's `:name' (the transcript title when present),
then the working-directory name."
  :type '(choice function (const :tag "Unset" nil)))

(defcustom agent-shell-dashboard-resume-recent-function
  #'agent-shell-dashboard--resume-recent-default
  "Function invoked to reopen a recent session chosen with RET.
Called with one argument: the session plist (see
`agent-shell-dashboard-recent-sessions-function').  Preview with C-o passes
a second argument NO-FOCUS: the function must then return the restored
buffer without selecting it, including in deferred callbacks.
The default binds `default-directory' to the session's `:cwd' and starts
a shell that resumes its `:id', honoring NO-FOCUS."
  :type 'function)

(defcustom agent-shell-dashboard-excerpt-width 90
  "Maximum width of the last-message excerpt in the \"Needs you\" section."
  :type 'integer)

(defcustom agent-shell-dashboard-path-width 30
  "Maximum width of the Project column in Sessions and Needs you.
The column can shrink in narrower windows; full paths are available on hover."
  :type 'integer)

(defcustom agent-shell-dashboard-cursor-type 'hbar
  "`cursor-type' used in the dashboard buffer.
The current row is always shown by `hl-line-mode'; this controls whether
a cursor is drawn on top of it as well.  Use nil to hide the cursor
entirely, or any valid `cursor-type' value (t, `box', `bar', `hbar',
...) to keep it visible."
  :type '(choice (const :tag "No cursor" nil)
                 (const :tag "Frame default" t)
                 (const :tag "Box" box)
                 (const :tag "Bar" bar)
                 (const :tag "Horizontal bar" hbar)
                 (sexp :tag "Other cursor-type value")))

(defcustom agent-shell-dashboard-badge-family nil
  "Monospace font family for status badges, or nil to use `fixed-pitch'.
Badges are padded to a fixed character width, which only yields equal
sizes if drawn in a monospace font.  Set this to a real monospace family
\(e.g. \"JetBrainsMono Nerd Font\") when your `fixed-pitch' face has been
remapped to a proportional font."
  :type '(choice (const :tag "Use fixed-pitch face" nil)
                 (string :tag "Font family")))

;; Action commands.  Each key in the dashboard delegates to the command named
;; here, so the UI stays decoupled from any particular workflow.  Defaults are
;; `agent-shell' *core* commands; a nil value means the action is unconfigured
;; and its key reports how to enable it.  Override these to wire in your own
;; richer commands (e.g. a manager that prompts for a directory + name).

(defcustom agent-shell-dashboard-new-session-function #'agent-shell-new-shell
  "Command invoked by `c' to start a new session."
  :type '(choice function (const :tag "Unconfigured" nil)))

(defcustom agent-shell-dashboard-new-worktree-function #'agent-shell-new-worktree-shell
  "Command invoked by `w' to start a new session in a git worktree."
  :type '(choice function (const :tag "Unconfigured" nil)))

(defcustom agent-shell-dashboard-set-model-function
  #'agent-shell-dashboard--set-model-default
  "Command invoked by `m' to set the model of the session at point.
Called with that session's buffer current.  Defaults to a built-in that
pops up the models the session advertises and applies the choice."
  :type '(choice function (const :tag "Unconfigured" nil)))

(defcustom agent-shell-dashboard-rename-function
  #'agent-shell-dashboard--rename-default
  "Command invoked by `R' to rename the session on the row at point.
Called with that session's buffer current.  Defaults to a built-in that
renames the buffer; override with a command that also persists the name
so it survives resume."
  :type '(choice function (const :tag "Unconfigured" nil)))

(defcustom agent-shell-dashboard-conclusions-function
  #'agent-shell-dashboard-conclusions-default
  "Command invoked by `a' to summarise session conclusions.
Defaults to a built-in that runs one async summarizer job (via
`agent-shell-dashboard-summary-command') over all live sessions and
shows a report buffer of per-session <=N-word conclusions.  Falls back
to a message when the summarizer CLI is unavailable.  Override to plug
in your own summariser."
  :type '(choice function (const :tag "Unconfigured" nil)))

(defcustom agent-shell-dashboard-close-all-function
  #'agent-shell-dashboard--close-all-default
  "Command invoked by `X' to close all sessions.
Defaults to a built-in that kills every agent-shell buffer after
confirmation.  Override to add pre-close checks."
  :type '(choice function (const :tag "Unconfigured" nil)))

(defcustom agent-shell-dashboard-fork-session-function #'agent-shell-fork
  "Command invoked by `f' to fork the session on the row at point.
Called with the session buffer at point current, so core
`agent-shell-fork' (the default) forks that row's conversation into a
new shell, leaving the original intact.  The agent must advertise
session-fork support, else forking reports it is unavailable."
  :type '(choice function (const :tag "Unconfigured" nil)))

(defcustom agent-shell-dashboard-resume-session-function
  #'agent-shell-resume-session
  "Command used by `agent-shell-dashboard-resume-session' to resume by id.
No session row is required — this reopens a session that has no live
buffer.  Defaults to core `agent-shell-resume-session', which prompts
for a session id; override with a command that presents a session
picker (e.g. one that starts a shell with the `prompt' strategy)."
  :type '(choice function (const :tag "Unconfigured" nil)))

;;;; Faces
;;
;; Every colored face carries a light-background variant so the dashboard
;; stays readable on the default Emacs theme (and any light theme); the
;; `t' fallback is tuned for dark backgrounds.  When a modus theme is
;; active the faces are instead recolored from the live palette (see the
;; theme layer at the bottom of this file).

(defface agent-shell-dashboard-banner
  '((((background light)) :foreground "#3548cf" :weight bold)
    (t :foreground "#79a8ff" :weight bold))
  "Face for the ASCII banner.")

(defface agent-shell-dashboard-subtitle
  '((t :inherit shadow))
  "Face for the heartbeat/subtitle line.")

(defface agent-shell-dashboard-attention
  '((((background light)) :foreground "#a0132f" :weight bold)
    (t :foreground "#ff7f86" :weight bold))
  "Face for the \"Needs you\" heading and decision hints (rust/red).")

(defface agent-shell-dashboard-heading-sessions
  '((((background light)) :foreground "#3548cf" :weight bold)
    (t :foreground "#79a8ff" :weight bold))
  "Face for the Sessions heading (blue).")

(defface agent-shell-dashboard-heading-actions
  '((((background light)) :foreground "#005e8b" :weight bold)
    (t :foreground "#4ae2f0" :weight bold))
  "Face for the Quick actions heading (teal/cyan).")

(defface agent-shell-dashboard-heading-projects
  '((((background light)) :foreground "#884900" :weight bold)
    (t :foreground "#fec43f" :weight bold))
  "Face for the Recent sessions heading (amber/yellow).")

(defface agent-shell-dashboard-key
  '((((background light)) :foreground "#3548cf" :weight bold)
    (t :foreground "#79a8ff" :weight bold))
  "Face for keybinding hints like [c].")

(defface agent-shell-dashboard-model
  '((((background light)) :foreground "#531ab6")
    (t :foreground "#b6a0ff"))
  "Face for the model column (plum/magenta).")

(defface agent-shell-dashboard-dim
  '((t :inherit shadow))
  "Face for dim secondary text (paths, times).")

(defface agent-shell-dashboard-quote
  '((t :inherit shadow :slant italic))
  "Face for the excerpt/quote sub-line.")

(defface agent-shell-dashboard-badge-done
  '((((background light)) :foreground "#00663f" :background "#ccf0d8"
     :box (:line-width (1 . -1) :color "#00663f") :weight bold)
    (t :foreground "#00c06f" :background "#00422a"
       :box (:line-width (1 . -1) :color "#00c06f") :weight bold))
  "Badge face for ready sessions with an unread result reminder (green).")

(defface agent-shell-dashboard-badge-working
  '((((background light)) :foreground "#884900" :background "#f8e6b8"
     :box (:line-width (1 . -1) :color "#884900") :weight bold)
    (t :foreground "#fec43f" :background "#4a4000"
       :box (:line-width (1 . -1) :color "#fec43f") :weight bold))
  "Badge face for in-progress sessions (amber).")

(defface agent-shell-dashboard-badge-waiting
  '((((background light)) :foreground "#a0132f" :background "#ffd4d8"
     :box (:line-width (1 . -1) :color "#a0132f") :weight bold)
    (t :foreground "#ff7f86" :background "#620f2a"
       :box (:line-width (1 . -1) :color "#ff7f86") :weight bold))
  "Badge face for sessions awaiting a permission decision (rust).")

(defface agent-shell-dashboard-badge-ready
  '((((background light)) :foreground "#2f7a52"
     :box (:line-width (1 . -1) :color "#a8aeb8"))
    (t :foreground "#88ca9f"
       :box (:line-width (1 . -1) :color "#61677f")))
  "Badge face for ready sessions without a result reminder.")

(defface agent-shell-dashboard-badge-killed
  '((((background light)) :foreground "#c00014" :background "#ffd4d8"
     :box (:line-width (1 . -1) :color "#c00014") :weight bold)
    (t :foreground "#ff5d62" :background "#620f2a"
       :box (:line-width (1 . -1) :color "#ff5d62") :weight bold))
  "Badge face for killed sessions (dead process).
Red, matching how `agent-shell-manager' colors its \"Killed\" status.")

(defface agent-shell-dashboard-badge-wt
  '((((background light)) :foreground "#005e8b" :background "#c6e7f5"
     :box (:line-width (1 . -1) :color "#005e8b") :weight bold)
    (t :foreground "#4ae2f0" :background "#004065"
       :box (:line-width (1 . -1) :color "#4ae2f0") :weight bold))
  "Badge face for the worktree tag.")

;;;; Data layer — read agent-shell state
;;
;; Session state comes from `agent-shell' core:
;;   - `agent-shell-buffers'      — the live shells
;;   - `agent-shell-status'       — `busy' / `blocked' / `ready'
;;   - `agent-shell-get-model-name' — model display name from state
;;   - the buffer's `default-directory' — its working directory
;; No dependency on `agent-shell-manager' or any personal config.  The
;; "Unread" result reminder distinction is provided by this
;; package's own lightweight tracker (see the hooks section below).

(defun agent-shell-dashboard--buffers ()
  "Return the list of live agent-shell buffers."
  (seq-filter #'buffer-live-p (agent-shell-buffers)))

(defun agent-shell-dashboard--cwd (buffer)
  "Return BUFFER's working directory."
  (buffer-local-value 'default-directory buffer))

(defun agent-shell-dashboard--humanize-tokens (n)
  "Format token count N compactly: 1500->2k, 500303->500k, 1000000->1M."
  (cond
   ((null n) "?")
   ((>= n 1000000) (let ((m (/ n 1000000.0)))
                     (if (or (>= m 10) (= m (ftruncate m)))
                         (format "%dM" (round m))
                       (format "%.1fM" m))))
   ((>= n 1000) (format "%dk" (round (/ n 1000.0))))
   (t (format "%d" n))))

(defun agent-shell-dashboard--slim-model-name (name)
  "Strip a trailing \" (… context)\" parenthetical from model NAME."
  (if name
      (string-trim (replace-regexp-in-string " *([^)]*)\\'" "" name))
    "—"))

(defun agent-shell-dashboard--model-columns (buffer)
  "Return BUFFER's model, context usage, and thought-level column values.
Missing values are displayed as \"—\"."
  (or (ignore-errors
        (with-current-buffer buffer
          (let* ((state (agent-shell--state))
                 (name (agent-shell-dashboard--slim-model-name
                        (agent-shell-get-model-name state)))
                 (usage (map-elt state :usage))
                 (used (map-elt usage :context-used))
                 (size (map-elt usage :context-size))
                 (ctx (when (and used size (> size 0) (> used 0))
                        (format "%s/%s"
                                (agent-shell-dashboard--humanize-tokens used)
                                (agent-shell-dashboard--humanize-tokens size))))
                 (thought (agent-shell-get-thought-level-name state)))
            (list name (or ctx "—")
                  (if (and thought (not (string-empty-p thought))) thought "—")))))
      '("—" "—" "—")))

;; --- unseen / activity tracker (in-package; installed in the hooks section) ---

(defvar agent-shell-dashboard--activity (make-hash-table :test 'eq)
  "Hash of shell buffer -> `float-time' of its last meaningful agent activity.
Messages, thoughts, plans, tool activity and errors count; user input,
transcript separators and configuration changes do not.")

(defvar-local agent-shell-dashboard--subscription nil
  "Core (STATE . TOKEN) for this shell's dashboard event subscription.
Remember STATE so restarting a shell reattaches to its new state.")

(defvar agent-shell-dashboard--unseen (make-hash-table :test 'eq)
  "Hash of session buffers with an unread result reminder.
New agent output and explicit mark-unread actions set the reminder.
Only acknowledgment or buffer cleanup clears it; display does not.")

(defvar agent-shell-dashboard--session-order (make-hash-table :test 'eq)
  "Hash of session buffers to their immutable first-registration ordinal.")

(defvar agent-shell-dashboard--next-session-order 0
  "Last assigned session ordinal; preserved when the dashboard is reloaded.")

(defun agent-shell-dashboard--register-session (buffer)
  "Register BUFFER once and install its buffer-local cleanup hook.
Also covers sessions already open when the dashboard is first loaded."
  (unless (gethash buffer agent-shell-dashboard--session-order)
    (puthash buffer (cl-incf agent-shell-dashboard--next-session-order)
             agent-shell-dashboard--session-order))
  (with-current-buffer buffer
    (add-hook 'kill-buffer-hook #'agent-shell-dashboard--forget-buffer nil t)
    (when (and (derived-mode-p 'agent-shell-mode)
               (bound-and-true-p agent-shell--state)
               (not (eq (car agent-shell-dashboard--subscription) agent-shell--state)))
      (setq agent-shell-dashboard--subscription
            (cons agent-shell--state
                  (agent-shell-subscribe-to
                   :shell-buffer buffer :on-event #'agent-shell-dashboard--on-event)))
      (agent-shell-dashboard--schedule-refresh))))

(defun agent-shell-dashboard--activity-of (buffer)
  "Return BUFFER's last-activity `float-time', or 0 when unknown."
  (gethash buffer agent-shell-dashboard--activity 0))

(defun agent-shell-dashboard--unseen-p (buffer)
  "Return non-nil when BUFFER has an unread result reminder."
  (gethash buffer agent-shell-dashboard--unseen))

(defun agent-shell-dashboard--set-unseen (buffer unseen)
  "Set BUFFER's result reminder to boolean UNSEEN; return non-nil on change."
  (unless (eq (not (null (agent-shell-dashboard--unseen-p buffer))) unseen)
    (if unseen
        (puthash buffer t agent-shell-dashboard--unseen)
      (remhash buffer agent-shell-dashboard--unseen))
    t))

(defun agent-shell-dashboard--process-live-p (proc)
  "Return non-nil when PROC is a live process in a runnable state.
Mirrors the liveness test agent-shell-manager uses: the process must
exist, be live, and be in a running/open status (not `exit'/`signal')."
  (and proc
       (processp proc)
       (process-live-p proc)
       (memq (process-status proc) '(run open listen connect stop))))

(defun agent-shell-dashboard--killed-p (buffer)
  "Return non-nil when BUFFER is a killed session (its process is dead).
A killed session keeps its live buffer, so `agent-shell-status' still
reports `ready' — the death is in the underlying process(es).  This
mirrors agent-shell-manager's own \"killed\" detection using core state
only (no manager dependency): the comint shell process, and — when the
session has an ACP client — the client process in `agent-shell--state'."
  (with-current-buffer buffer
    (let* ((state (and (boundp 'agent-shell--state) agent-shell--state))
           (comint-proc (get-buffer-process buffer))
           (acp-proc (map-nested-elt state '(:client :process))))
      (or
       ;; The comint shell process is missing or dead.
       (not (agent-shell-dashboard--process-live-p comint-proc))
       ;; A client exists but its ACP process is missing or dead.
       (and (map-elt state :client)
            (not (agent-shell-dashboard--process-live-p acp-proc)))))))

(defun agent-shell-dashboard--category (buffer)
  "Return a display category symbol for BUFFER.
One of `waiting', `working', `unread' (ready with a result reminder),
`ready' (ready without a reminder), `killed', or `other'."
  (cond
   ((not (buffer-live-p buffer)) 'killed)
   ;; A killed session keeps a live buffer but a dead process, so this must
   ;; run before `agent-shell-status' (which would still report `ready').
   ((ignore-errors (agent-shell-dashboard--killed-p buffer)) 'killed)
   (t (pcase (ignore-errors (agent-shell-status :shell-buffer buffer))
        ('busy 'working)
        ('blocked 'waiting)
        ('ready (if (agent-shell-dashboard--unseen-p buffer) 'unread 'ready))
        (_ 'other)))))

(defun agent-shell-dashboard--sorted-buffers (&optional buffers)
  "Return BUFFERS (default all) newest-first, with killed sessions last.
Killed sessions always sink below the live ones; within each group the
order is recency alone.  Recency-within-group keeps rows stable as
statuses change — a status flip (other than to/from killed) no longer
reorders the list the way a full category sort did."
  (let ((bufs (or buffers (agent-shell-dashboard--buffers))))
    (sort (copy-sequence bufs)
          (lambda (a b)
            (let ((ka (eq (agent-shell-dashboard--category a) 'killed))
                  (kb (eq (agent-shell-dashboard--category b) 'killed)))
              (if (eq ka kb)
                  (> (agent-shell-dashboard--activity-of a)
                     (agent-shell-dashboard--activity-of b))
                ;; Different groups: the non-killed one sorts first.
                (not ka)))))))

(defun agent-shell-dashboard--sorted-sessions (buffers)
  "Return BUFFERS in first-registration order, with killed sessions last.
Output, access, renaming, and ordinary status changes do not reorder rows."
  ;; Register before sorting, so comparator call order cannot assign ordinals.
  (dolist (buffer buffers)
    (agent-shell-dashboard--register-session buffer))
  (sort (copy-sequence buffers)
        (lambda (a b)
          (let ((ka (eq (agent-shell-dashboard--category a) 'killed))
                (kb (eq (agent-shell-dashboard--category b) 'killed)))
            (if (eq ka kb)
                (< (gethash a agent-shell-dashboard--session-order)
                   (gethash b agent-shell-dashboard--session-order))
              (not ka))))))

;;;; Last-message analysis (generic; mirrors my-ai.el, reimplemented here)

(defun agent-shell-dashboard--last-agent-message (buffer)
  "Return the last agent message prose in BUFFER's transcript, or nil."
  (let ((tf (buffer-local-value 'agent-shell--transcript-file buffer)))
    (when (and tf (file-readable-p tf))
      (with-temp-buffer
        (insert-file-contents tf)
        (goto-char (point-max))
        (when (re-search-backward "^## Agent (" nil t)
          (forward-line 1)
          (let ((start (point))
                (end (if (re-search-forward "^\\(## \\|### \\)" nil t)
                         (match-beginning 0)
                       (point-max))))
            (let ((msg (string-trim (buffer-substring-no-properties start end))))
              (unless (string-empty-p msg) msg))))))))

(defun agent-shell-dashboard--decision-hint (text)
  "Return a short hint when TEXT looks like it awaits a user decision, else nil."
  (when text
    (let ((s (downcase text)))
      (cond
       ((string-suffix-p "?" (string-trim text)) "ends with a question")
       ((string-match-p
         (concat "\\b\\(should i\\|shall i\\|do you want\\|would you like\\|"
                 "let me know\\|which \\|option [0-9a-z]\\|proceed\\|"
                 "confirm\\|approve\\|prefer\\|choose\\)\\b")
         s)
        "asks for input")
       (t nil)))))

(defun agent-shell-dashboard--excerpt (text &optional width)
  "Return a single-line tail excerpt of TEXT (default WIDTH), or nil.
The tail is shown because prompts/questions tend to land at the end."
  (when (and text (not (string-empty-p (string-trim text))))
    (let* ((w (or width agent-shell-dashboard-excerpt-width))
           (clean (replace-regexp-in-string "[ \t\n]+" " " (string-trim text))))
      (if (> (length clean) w)
          (concat "…" (substring clean (- (length clean) w)))
        clean))))

(defun agent-shell-dashboard-excerpt-tail (_buffer message)
  "Sub-line variant: a truncated tail of MESSAGE (BUFFER is ignored).
Opt in by setting `agent-shell-dashboard-excerpt-function' to this if
you prefer the raw last-message tail over the default summary."
  (agent-shell-dashboard--excerpt message))

;;;; Last-reply summary (the default sub-line)
;;
;; The "Needs you" sub-line defaults to a short (<= N words) summary of the
;; agent's last reply, produced by an external CLI (Claude by default) run
;; ASYNCHRONOUSLY and cached per buffer.  Rendering never blocks: on a cache
;; miss it kicks off one background job and shows a head-of-message
;; placeholder, then refreshes the dashboard when the job finishes.  If the
;; summarizer is unavailable or fails, show the plain tail excerpt.

(defcustom agent-shell-dashboard-summary-command
  '("claude" "-p" "--allowed-tools" "")
  "Command (program + args) run to summarize an agent's last reply.
The prompt is written to the process's stdin and the summary read from
its stdout.  The default uses the `claude' CLI in headless print mode.
When the program is not found on `exec-path', the sub-line falls back to
a plain tail excerpt.  Add e.g. \"--model\" \"haiku\" for a faster model."
  :type '(repeat string))

(defcustom agent-shell-dashboard-summary-word-limit 10
  "Maximum number of words requested for a last-reply summary."
  :type 'integer)

(defcustom agent-shell-dashboard-summary-input-chars 1500
  "Trailing characters of the last reply sent to the summarizer."
  :type 'integer)

(defvar agent-shell-dashboard--summary-cache
  (make-hash-table :test 'eq :weakness 'key)
  "Cache of agent-shell BUFFER -> (MSG-HASH . SUMMARY).")

(defvar agent-shell-dashboard--summary-failures
  (make-hash-table :test 'eq :weakness 'key)
  "Last failed summary per buffer, as (MSG-HASH . RETRY-TIME).")

(defconst agent-shell-dashboard--summary-retry-delay 60
  "Seconds before a dashboard render may retry a failed summary.")

(defvar agent-shell-dashboard--summary-inflight
  (make-hash-table :test 'eq :weakness 'key)
  "Agent-shell BUFFER -> request token whose car is the current message hash.
The token identifies the job allowed to release the guard and cache a result.")

(defun agent-shell-dashboard--summary-placeholder (message)
  "Return a head-of-MESSAGE placeholder shown while a summary is pending."
  (let* ((clean (replace-regexp-in-string "[ \t\n]+" " " (string-trim message)))
         (head (if (> (length clean) 60) (concat (substring clean 0 60) "…") clean)))
    (concat "summarizing… " head)))

(defun agent-shell-dashboard--finish-summary (buffer request summary)
  "Record SUMMARY, or a failure, if REQUEST still owns BUFFER's job."
  (when (eq (gethash buffer agent-shell-dashboard--summary-inflight) request)
    (remhash buffer agent-shell-dashboard--summary-inflight)
    (when (buffer-live-p buffer)
      (if summary
          (progn
            (remhash buffer agent-shell-dashboard--summary-failures)
            (puthash buffer (cons (car request) summary)
                     agent-shell-dashboard--summary-cache))
        (puthash buffer
                 (cons (car request)
                       (+ (float-time) agent-shell-dashboard--summary-retry-delay))
                 agent-shell-dashboard--summary-failures))
      t)))

(defun agent-shell-dashboard--summarize-async (buffer msg-hash text)
  "Summarize TEXT for BUFFER via `agent-shell-dashboard-summary-command'.
MSG-HASH identifies the message for caching results and failures."
  (let ((request (list msg-hash)) output proc)
    (puthash buffer request agent-shell-dashboard--summary-inflight)
    (condition-case _err
        (let* ((tail (let ((len (length text))
                           (n agent-shell-dashboard-summary-input-chars))
                       (if (> len n) (substring text (- len n)) text)))
               (prompt (format (concat "In AT MOST %d words, summarize what this "
                                       "agent message says or asks. Output only the "
                                       "summary — no quotes, no preamble, no trailing "
                                       "period.\n\n%s")
                               agent-shell-dashboard-summary-word-limit tail)))
          (setq output (generate-new-buffer " *asd-summary*"))
          (setq proc (make-process
                      :name "agent-shell-dashboard-summary"
                      :buffer output
                      :command agent-shell-dashboard-summary-command
                      :connection-type 'pipe
                      :noquery t
                      :sentinel
                      (lambda (p _event)
                        (when (memq (process-status p) '(exit signal))
                          (let ((out (when (buffer-live-p output)
                                       (with-current-buffer output
                                         (string-trim (buffer-string))))))
                            (when (buffer-live-p output) (kill-buffer output))
                            (when (agent-shell-dashboard--finish-summary
                                   buffer request
                                   (and (eq (process-status p) 'exit)
                                        (zerop (process-exit-status p))
                                        out (car (split-string out "\n" t))))
                              (agent-shell-dashboard--maybe-refresh)))))))
          (process-send-string proc prompt)
          (process-send-eof proc))
      (error
       ;; Release the guard before deleting the process, which can run its sentinel.
       (agent-shell-dashboard--finish-summary buffer request nil)
       (when (and proc (process-live-p proc)) (delete-process proc))
       (when (buffer-live-p output) (kill-buffer output))))))

(defun agent-shell-dashboard-excerpt-summary (buffer message)
  "Default sub-line: a cached <=N-word summary of MESSAGE for BUFFER.
On a cache miss for the current MESSAGE, launch one async summarizer job
and return a placeholder; the dashboard refreshes when it lands.
Falls back to the tail excerpt when the summarizer is unavailable or
fails.  A failed summary is eligible for retry after a delay."
  (when (and message (not (string-empty-p (string-trim message))))
    (if (not (executable-find (car agent-shell-dashboard-summary-command)))
        (agent-shell-dashboard--excerpt message)
      (let ((hash (sxhash-equal message))
            (cached (gethash buffer agent-shell-dashboard--summary-cache))
            (failure (gethash buffer agent-shell-dashboard--summary-failures)))
        (if (and cached (eql (car cached) hash))
            (cdr cached)
          (unless (or (and (eql (car-safe failure) hash)
                           (< (float-time) (cdr failure)))
                      (eql (car-safe (gethash buffer agent-shell-dashboard--summary-inflight)) hash))
            (agent-shell-dashboard--summarize-async buffer hash message))
          (if (eql (car-safe (gethash buffer agent-shell-dashboard--summary-failures))
                   hash)
              (agent-shell-dashboard--excerpt message)
            (agent-shell-dashboard--summary-placeholder message)))))))

(defcustom agent-shell-dashboard-excerpt-function
  #'agent-shell-dashboard-excerpt-summary
  "Function producing the sub-line shown under a \"Needs you\" row.
Called with (BUFFER MESSAGE): BUFFER is the agent-shell buffer and
MESSAGE its last agent message (a string, possibly nil).  Should return
a one-line string to display verbatim, or nil for no sub-line.

The default, `agent-shell-dashboard-excerpt-summary', shows a short
async, cached LLM summary of the last reply (falling back to the tail
when the summarizer is unavailable or fails).  Set this to
`agent-shell-dashboard-excerpt-tail' for the raw last-message tail
instead, or to your own function.  It runs during render on every
refresh, so any expensive work must be cached and asynchronous."
  :type '(choice (const :tag "Async LLM summary (default)"
                        agent-shell-dashboard-excerpt-summary)
                 (const :tag "Raw last-message tail"
                        agent-shell-dashboard-excerpt-tail)
                 (function :tag "Custom function")))

;;;; Conclusions — a per-session <=N-word "what did we conclude?" report
;;
;; One async batch job (via `agent-shell-dashboard-summary-command', the same
;; CLI the sub-line summary uses) over every live session, rendered into a
;; report buffer.  Reuses the summary word-limit and input-chars knobs.

(defun agent-shell-dashboard--transcript-tail (buffer chars)
  "Return the last CHARS characters of BUFFER's transcript, trimmed, or nil."
  (let ((tf (buffer-local-value 'agent-shell--transcript-file buffer)))
    (when (and tf (file-readable-p tf))
      (with-temp-buffer
        (insert-file-contents tf)
        (let* ((s (string-trim (buffer-string)))
               (len (length s)))
          (if (> len chars) (substring s (- len chars)) s))))))

(defun agent-shell-dashboard--conclusions-prompt (indexed)
  "Build the batch conclusions prompt from INDEXED, a list of (N . BUFFER)."
  (concat
   (format (concat "For each session below, state in AT MOST %d words the "
                   "conclusion reached in its last messages. If there is no "
                   "clear conclusion, say \"no clear conclusion\". Output "
                   "exactly one line per session in the form `N| conclusion` "
                   "where N is the session number. Output nothing else.\n\n")
           agent-shell-dashboard-summary-word-limit)
   (mapconcat
    (lambda (pair)
      (let ((tail (or (agent-shell-dashboard--transcript-tail
                       (cdr pair) agent-shell-dashboard-summary-input-chars)
                      "(no transcript)")))
        (format "=== Session %d: %s ===\n%s\n"
                (car pair) (buffer-name (cdr pair)) tail)))
    indexed "\n")))

(defun agent-shell-dashboard--conclusions-render (indexed output out-buffer)
  "Parse OUTPUT lines `N| text' and render INDEXED conclusions into OUT-BUFFER."
  (let ((table (make-hash-table :test 'eql)))
    (dolist (line (split-string output "\n" t))
      (when (string-match
             "^[ \t]*\\[?\\([0-9]+\\)\\]?[ \t]*[|:.)-][ \t]*\\(.+\\)$" line)
        (puthash (string-to-number (match-string 1 line))
                 (string-trim (match-string 2 line))
                 table)))
    (with-current-buffer out-buffer
      (let ((inhibit-read-only t))
        (erase-buffer)
        (insert "Agent-Shell — Conclusions\n"
                "=========================\n\n")
        (dolist (pair indexed)
          (insert (format "%-34s %s\n"
                          (buffer-name (cdr pair))
                          (or (gethash (car pair) table) "—"))))))))

(defvar-local agent-shell-dashboard--conclusions-request nil
  "Current report request token; only its callback may replace the report.")

(defun agent-shell-dashboard-conclusions-default ()
  "Summarize, in <=N words each, every live session's last-message conclusion.
Runs one async job via `agent-shell-dashboard-summary-command' over all
live agent-shell buffers and shows the results in a report buffer.
Default for `agent-shell-dashboard-conclusions-function'; degrades to a
message when the summarizer program is unavailable."
  (interactive)
  (let ((program (car agent-shell-dashboard-summary-command))
        (buffers (agent-shell-dashboard--buffers)))
    (cond
     ((null buffers) (message "No agent-shell sessions to analyze"))
     ((not (and program (executable-find program)))
      (message "Conclusions need `%s' on PATH (see `agent-shell-dashboard-summary-command')"
               (or program "a summarizer")))
     (t
      (let* ((indexed (seq-map-indexed (lambda (b i) (cons (1+ i) b)) buffers))
             (prompt (agent-shell-dashboard--conclusions-prompt indexed))
             (out (get-buffer-create "*agent-shell-conclusions*"))
             (request (list t)) proc output-buffer)
        (with-current-buffer out
          (special-mode)
          (setq agent-shell-dashboard--conclusions-request request)
          (let ((inhibit-read-only t))
            (erase-buffer)
            (insert (format "Analyzing %d session(s)…\n" (length buffers)))))
        (display-buffer out)
        (condition-case _err
            (progn
              (setq output-buffer (generate-new-buffer " *asd-conclusions*"))
              (setq proc (make-process
                          :name "agent-shell-dashboard-conclusions"
                          :buffer output-buffer
                          :command agent-shell-dashboard-summary-command
                          :connection-type 'pipe
                          :noquery t
                          :sentinel
                          (lambda (p _event)
                            (when (memq (process-status p) '(exit signal))
                              (let ((output (when (buffer-live-p output-buffer)
                                              (with-current-buffer output-buffer
                                                (buffer-string)))))
                                (when (buffer-live-p output-buffer) (kill-buffer output-buffer))
                                (when (buffer-live-p out)
                                  (with-current-buffer out
                                    (when (eq agent-shell-dashboard--conclusions-request request)
                                      (setq agent-shell-dashboard--conclusions-request nil)
                                      (if (and (zerop (process-exit-status p)) output
                                               (not (string-empty-p (string-trim output))))
                                          (agent-shell-dashboard--conclusions-render indexed output out)
                                        (let ((inhibit-read-only t))
                                          (erase-buffer)
                                          (insert (if (zerop (process-exit-status p))
                                                      "No output from the summarizer CLI.\n"
                                                    "Summarizer process failed.\n"))))))))))))
              (process-send-string proc prompt)
              (process-send-eof proc))
          (error
           (when (buffer-live-p out)
             (with-current-buffer out
               (when (eq agent-shell-dashboard--conclusions-request request)
                 (setq agent-shell-dashboard--conclusions-request nil)
                 (let ((inhibit-read-only t))
                   (erase-buffer)
                   (insert "Failed to start the summarizer process.\n")))))
           (when (and proc (process-live-p proc)) (delete-process proc))
           (when (buffer-live-p output-buffer) (kill-buffer output-buffer)))))))))

;;;; Worktree awareness (generic; mirrors my-ai.el)

(defun agent-shell-dashboard--linked-worktree-p (dir)
  "Return non-nil if DIR is a linked git worktree (not the main tree)."
  (let ((dotgit (expand-file-name ".git" dir)))
    (and (file-exists-p dotgit) (file-regular-p dotgit))))

;;;; Formatting helpers

(defun agent-shell-dashboard--relative-time (secs)
  "Return a compact relative time for the epoch SECS, or \"—\"."
  (if (or (null secs) (<= secs 0))
      "—"
    (let ((d (- (float-time) secs)))
      (cond
       ((< d 10) "now")
       ((< d 60) (format "%ds ago" (round d)))
       ((< d 3600) (format "%dm ago" (round (/ d 60))))
       ((< d 86400) (format "%dh ago" (round (/ d 3600))))
       (t (format "%dd ago" (round (/ d 86400))))))))

(defun agent-shell-dashboard--clean-name (buffer)
  "Return BUFFER's name with surrounding asterisks stripped."
  (replace-regexp-in-string "\\`\\*\\|\\*\\'" "" (buffer-name buffer)))

(defun agent-shell-dashboard--fit (str width)
  "Fit STR to exactly WIDTH: pad with spaces, or truncate with a trailing ellipsis."
  (cond
   ((= (length str) width) str)
   ((< (length str) width) (concat str (make-string (- width (length str)) ?\s)))
   (t (concat (substring str 0 (max 0 (1- width))) "…"))))

;;;; Rendering

(defun agent-shell-dashboard--insert (str &rest props)
  "Insert STR, applying text PROPS (a plist) to it."
  (let ((start (point)))
    (insert str)
    (when props
      (add-text-properties start (point) props))))

(defun agent-shell-dashboard--insert-heading (label face &optional suffix)
  "Insert a section heading LABEL in FACE with an optional dim SUFFIX."
  (insert "\n")
  (agent-shell-dashboard--insert "▌ " 'face face)
  (agent-shell-dashboard--insert label 'face face)
  (when suffix
    (agent-shell-dashboard--insert (concat "   " suffix) 'face 'agent-shell-dashboard-dim))
  (insert "\n\n"))

;; Absolute column stops (in default-face character units).  Fields are placed
;; with `:align-to' stretch spaces so every column starts at the same x on
;; every row — independent of the badge glyph/label widths and of the
;; proportional prose font.  This is what keeps the table from jittering.
(defun agent-shell-dashboard--align-to (col)
  "Return a space whose display stretches point to COL (char units)."
  (propertize " " 'display `(space :align-to ,col)))

(defun agent-shell-dashboard--pixel-width (text)
  "Measure TEXT, using current buffer face remappings when supported."
  ;; The optional buffer argument was introduced in Emacs 31.
  (apply #'string-pixel-width text
         (when (>= emacs-major-version 31) (list (current-buffer)))))

(defun agent-shell-dashboard--title-column-width (titles minimum limit)
  "Fit TITLES in canonical columns, from MINIMUM to LIMIT.
Account for both character columns and graphical font widths, as
`agent-shell-dashboard--column-field' does when truncating."
  (let ((width minimum))
    (dolist (title titles (min width limit))
      (when (< width limit)
        (setq width (max width (string-width title)))
        (when (and (< width limit) (display-graphic-p))
          (setq width
                (max width
                     (ceiling (agent-shell-dashboard--pixel-width
                               (propertize title 'face 'default))
                              (default-font-width)))))))))

(defun agent-shell-dashboard--badge (category worktree)
  "Return a propertized status badge for CATEGORY (WORKTREE tag optional).
Rendered in a monospace family (`agent-shell-dashboard-badge-family',
falling back to the `fixed-pitch' face) and padded to a fixed character
width, so every badge is exactly the same size under a proportional prose
font; a leading and trailing space keep glyph and label off the border."
  ;; All glyphs are single-width, text-presentation symbols (no emoji): the
  ;; hourglass/warning emoji render double-width and colored, which made
  ;; badges different sizes.  These are uniform.
  (let* ((spec (pcase category
                 ('unread  '("●" "Unread"  agent-shell-dashboard-badge-done))
                 ('working '("◆" "Busy"    agent-shell-dashboard-badge-working))
                 ('waiting '("▲" "Waiting" agent-shell-dashboard-badge-waiting))
                 ('ready   '("✓" "Ready"   agent-shell-dashboard-badge-ready))
                 ('killed  '("✗" "Killed"  agent-shell-dashboard-badge-killed))
                 (_        '("•" "…"       agent-shell-dashboard-dim))))
         ;; Monospace after the badge face: equal width, badge colors kept.
         (mono (if agent-shell-dashboard-badge-family
                   (list :family agent-shell-dashboard-badge-family)
                 'fixed-pitch))
         (base (propertize (format " %s %-8s" (nth 0 spec) (nth 1 spec))
                           'face (list (nth 2 spec) mono))))
    (if worktree
        (concat (propertize "[WT]" 'face (list 'agent-shell-dashboard-badge-wt mono))
                " " base)
      base)))

(defun agent-shell-dashboard--session-column-widths (buffers)
  "Return widths for Status, Title, Project, Model, Context, Thought, Activity.
Use one layout for all BUFFERS in both Sessions and Needs you."
  (let ((status 12) (project 7) (model 5)
        (width (window-body-width
                (or (get-buffer-window (current-buffer) t) (selected-window)))))
    (dolist (buffer buffers)
      (let* ((cwd (agent-shell-dashboard--cwd buffer))
             (badge (agent-shell-dashboard--badge
                     (agent-shell-dashboard--category buffer)
                     (agent-shell-dashboard--linked-worktree-p cwd)))
             (badge-width (if (display-graphic-p)
                              (ceiling (/ (float (agent-shell-dashboard--pixel-width badge))
                                          (default-font-width)))
                            (string-width badge))))
        ;; Include space for badge borders and optional [WT], preserving its font.
        (setq status (max status (1+ badge-width))
              project (max project (string-width (agent-shell-dashboard--project-name cwd)))
              model (max model (string-width (car (agent-shell-dashboard--model-columns buffer)))))))
    ;; Prefix and six gaps use 14 columns; Context/Thought/Activity use 27.
    (let* ((fixed (+ status 41))
           (project (min agent-shell-dashboard-path-width project
                         (max 7 (/ (- width fixed 15) 3))))
           (model (min 18 model (max 5 (/ (- width fixed project 10) 2))))
           (title-limit (max 5 (min 40 (- width fixed project model))))
           (title (agent-shell-dashboard--title-column-width
                   (mapcar #'agent-shell-dashboard--clean-name buffers) 5 title-limit)))
      (list status title project model 11 7 9))))

(defun agent-shell-dashboard--insert-session-header (widths)
  "Insert a session table header aligned using WIDTHS."
  (let ((column 2))
    (cl-mapc
     (lambda (label width)
       (when (> column 2) (insert "  "))
       (insert (agent-shell-dashboard--align-to column))
       (agent-shell-dashboard--insert
        (agent-shell-dashboard--column-field label width 'agent-shell-dashboard-dim))
       (setq column (+ column width 2)))
     '("Status" "Title" "Project" "Model" "Context" "Thought" "Activity") widths)
    (insert "\n")))

(defvar-keymap agent-shell-dashboard-session-row-mouse-map
  :doc "Mouse map for live session rows.
`<mouse-2>` previews the clicked session in another window without
changing focus.  The row overlay also carries `follow-link' `mouse-face',
so a quick `mouse-1' click follows it according to
`mouse-1-click-follows-link', matching Emacs link conventions."
  "<mouse-2>" #'agent-shell-dashboard-mouse-preview)

(defun agent-shell-dashboard--insert-session-row (buffer &optional widths)
  "Insert a Sessions/Needs-you row for BUFFER using shared column WIDTHS.
The whole row carries BUFFER for navigation and a mouse map for previewing it
in another window; complete field values are available on hover.  Return the
row's interactive overlay so callers can extend it over attached sub-lines."
  (let* ((cat (agent-shell-dashboard--category buffer))
         (widths (or widths (agent-shell-dashboard--session-column-widths (list buffer))))
         (path (agent-shell-dashboard--cwd buffer))
         (wt (agent-shell-dashboard--linked-worktree-p
              path))
         (badge (agent-shell-dashboard--badge cat wt))
         (name (agent-shell-dashboard--clean-name buffer))
         (project (agent-shell-dashboard--project-name path))
         (model (agent-shell-dashboard--model-columns buffer))
         (time (agent-shell-dashboard--relative-time
                (agent-shell-dashboard--activity-of buffer)))
         (column (+ 4 (car widths)))
         (start (point)))
    (insert "  " (agent-shell-dashboard--align-to 2) badge)
    (cl-mapc
     (lambda (cell width)
       (insert "  " (agent-shell-dashboard--align-to column))
       (agent-shell-dashboard--insert
        (agent-shell-dashboard--column-field (nth 0 cell) width (nth 1 cell))
        'help-echo (nth 2 cell))
       (setq column (+ column width 2)))
     (list (list name 'default name)
           (list project 'agent-shell-dashboard-dim path)
           (list (nth 0 model) 'agent-shell-dashboard-model (nth 0 model))
           (list (nth 1 model) 'agent-shell-dashboard-model (nth 1 model))
           (list (nth 2 model) 'agent-shell-dashboard-model (nth 2 model))
           (list time 'agent-shell-dashboard-dim time))
     (cdr widths))
    (insert "\n")
    ;; Whole row carries its buffer object so RET/o/K/m act on it.  Rows are
    ;; distinguished for navigation by this per-row value (a boolean marker
    ;; would merge adjacent rows into one text-property run).  The row's
    ;; interactive region is a per-row overlay, matching Emacs's button
    ;; convention (see `outline.el', `wid-edit.el'): a `mouse-face' text
    ;; property highlights the whole run of adjacent characters with the same
    ;; value, which would merge neighboring rows, while an overlay highlights
    ;; only its own range.  The overlay also carries the mouse map,
    ;; `follow-link' condition and buffer identity so clicks anywhere in the
    ;; row (or an extended block) preview the session like `C-o'.  End the
    ;; overlay before the trailing newline: highlighting a line terminator
    ;; bleeds the highlight into the first glyphs of the next line.
    (add-text-properties start (point)
                         (list 'agent-shell-dashboard-buffer buffer))
    (let ((ov (make-overlay start (1- (point)))))
      (overlay-put ov 'mouse-face 'highlight)
      (overlay-put ov 'keymap agent-shell-dashboard-session-row-mouse-map)
      (overlay-put ov 'follow-link 'mouse-face)
      (overlay-put ov 'agent-shell-dashboard-buffer buffer)
      ;; `erase-buffer' during dashboard redraws shrinks non-evaporating
      ;; overlays instead of deleting them; evaporate keeps them from piling up.
      (overlay-put ov 'evaporate t)
      ov)))

(defun agent-shell-dashboard--insert-needs-you (buffers &optional widths)
  "Insert the \"Needs you\" section for the needy subset of BUFFERS."
  (let ((widths (or widths (agent-shell-dashboard--session-column-widths buffers)))
        (needy (seq-filter
                (lambda (b) (memq (agent-shell-dashboard--category b) '(waiting unread)))
                buffers)))
    (agent-shell-dashboard--insert-heading
     "Needs you" 'agent-shell-dashboard-attention
     (if needy "— triage first" "— all clear"))
    (if (null needy)
        (agent-shell-dashboard--insert
         "  Nothing waiting on you. \n" 'face 'agent-shell-dashboard-dim)
      (agent-shell-dashboard--insert-session-header widths)
      (dolist (b needy)
        (let ((ov (agent-shell-dashboard--insert-session-row b widths)))
          (let* ((msg (agent-shell-dashboard--last-agent-message b))
                 (hint (or (agent-shell-dashboard--decision-hint msg)
                           (and (eq (agent-shell-dashboard--category b) 'waiting)
                                "permission request")))
                 (excerpt (ignore-errors
                            (funcall agent-shell-dashboard-excerpt-function b msg))))
            (when hint
              (insert (agent-shell-dashboard--align-to (+ 4 (car widths))))
              (agent-shell-dashboard--insert (concat "↳ " hint "\n")
                                             'face 'agent-shell-dashboard-attention))
            (when excerpt
              (insert (agent-shell-dashboard--align-to (+ 4 (car widths))))
              (agent-shell-dashboard--insert (concat "│ " excerpt "\n")
                                             'face 'agent-shell-dashboard-quote))
            ;; The hint/excerpt summary belongs to the same session block:
            ;; extend the row overlay so hover and mouse clicks cover it as
            ;; one unit, while keyboard row navigation still stops at the row.
            ;; Stop before the block's trailing newline so the highlight does
            ;; not bleed into the next row or section heading.
            (move-overlay ov (overlay-start ov) (1- (point)))))))))

(defun agent-shell-dashboard--insert-sessions (buffers &optional widths)
  "Insert the Sessions section listing all BUFFERS."
  (agent-shell-dashboard--insert-heading
   "Sessions" 'agent-shell-dashboard-heading-sessions "— RET open · g refresh")
  (if (null buffers)
      (agent-shell-dashboard--insert
       "  No agent-shell sessions. Press c to start one.\n"
       'face 'agent-shell-dashboard-dim)
    (let ((widths (or widths (agent-shell-dashboard--session-column-widths buffers))))
      (agent-shell-dashboard--insert-session-header widths)
      (dolist (b buffers)
        (agent-shell-dashboard--insert-session-row b widths)))))

(defconst agent-shell-dashboard--bindings
  '(("n" agent-shell-dashboard-next-row "Next session row" navigation)
    ("p" agent-shell-dashboard-prev-row "Previous session row" navigation)
    ("TAB" agent-shell-dashboard-next-row "Next session row" navigation)
    ("<backtab>" agent-shell-dashboard-prev-row "Previous session row" navigation)
    ("RET" agent-shell-dashboard-open "Open / restore session at point" navigation)
    ("o" agent-shell-dashboard-open-other-window "Open / restore in another window" navigation)
    ("C-o" agent-shell-dashboard-preview "Preview / restore; keep dashboard focus" navigation)
    ("r" agent-shell-dashboard-acknowledge "Mark as read" sessions)
    ("u" agent-shell-dashboard-mark-unread "Mark as unread" sessions)
    ("c" agent-shell-dashboard-new-session "New session" sessions)
    ("w" agent-shell-dashboard-new-worktree "New worktree session" sessions)
    ("R" agent-shell-dashboard-rename-at-point "Rename session at point" sessions)
    ("f" agent-shell-dashboard-fork-at-point "Fork session at point" sessions)
    ("m" agent-shell-dashboard-set-model "Set model" sessions)
    ("K" agent-shell-dashboard-kill-at-point "Kill session at point" sessions)
    ("X" agent-shell-dashboard-close-all "Close all sessions" sessions)
    ("a" agent-shell-dashboard-conclusions "Conclusions report" insight)
    ("g" agent-shell-dashboard-refresh "Refresh" misc)
    ("q" quit-window "Quit window" misc)
    ("?" agent-shell-dashboard-help "This help" misc))
  "Dashboard bindings as (KEY COMMAND LABEL GROUP), shared by maps and menus.")

(defun agent-shell-dashboard--insert-action (spec)
  "Insert one `[key] label' cell for SPEC, a (KEY . LABEL) cons, padded."
  (agent-shell-dashboard--insert (format "  [%s] " (car spec))
                                 'face 'agent-shell-dashboard-key)
  (agent-shell-dashboard--insert (agent-shell-dashboard--fit (cdr spec) 26)
                                 'face 'default))

(defun agent-shell-dashboard--insert-actions ()
  "Insert the Quick actions keybinding menu in two columns."
  (agent-shell-dashboard--insert-heading
   "Quick actions" 'agent-shell-dashboard-heading-actions)
  (let ((specs (mapcar (lambda (binding) (cons (car binding) (nth 2 binding)))
                       (seq-filter (lambda (binding)
                                     (memq (nth 3 binding) '(sessions insight)))
                                   agent-shell-dashboard--bindings))))
    (while specs
      (agent-shell-dashboard--insert-action (pop specs))
      (when specs (agent-shell-dashboard--insert-action (pop specs)))
      (insert "\n"))))

;;;; Recent sessions — previous (closed) sessions, resumable via RET
;;
;; Sourced from agent-shell's own transcript files
;; (`<project>/.agent-shell/transcripts/*.md'), whose header records the
;; resumable Session ID, the Working Directory and the agent.  We scan the
;; transcript dirs of all known projects (project.el and loaded Projectile),
;; plus the actual transcript directories of live sessions.  Scan files newest
;; first, parse only their headers, drop sessions already open, and keep the
;; newest N.  No dependency on any particular agent's on-disk session store.

(defun agent-shell-dashboard--transcript-dirs ()
  "Return canonical local transcript directories across known projects.
Use `project-known-project-roots', loaded Projectile's known projects,
and actual live transcript locations.  Independent of `default-directory'."
  (let* ((roots (append (project-known-project-roots)
                        (when (boundp 'projectile-known-projects)
                          projectile-known-projects)))
         (dirs (mapcar (lambda (root)
                         (expand-file-name ".agent-shell/transcripts/" root))
                       (seq-remove #'file-remote-p roots))))
    (dolist (b (agent-shell-dashboard--buffers))
      (when-let* ((file (buffer-local-value 'agent-shell--transcript-file b)))
        (push (file-name-directory file) dirs)))
    (thread-last
      dirs
      (seq-filter (lambda (dir)
                    (and (not (file-remote-p dir)) (file-directory-p dir))))
      (mapcar (lambda (dir) (file-name-as-directory (file-truename dir))))
      (delete-dups))))

(defun agent-shell-dashboard--transcript-files (dirs)
  "Return (FILE . MTIME) pairs for transcript .md files in DIRS, newest first."
  (let ((files '()))
    (dolist (dir dirs)
      (dolist (f (ignore-errors (directory-files dir t "\\.md\\'")))
        (when (file-regular-p f)
          (push (cons f (float-time (file-attribute-modification-time
                                     (file-attributes f))))
                files))))
    (sort files (lambda (a b) (> (cdr a) (cdr b))))))

(defun agent-shell-dashboard--header-field (name &optional frontmatter-key)
  "Return header field NAME, optionally read from FRONTMATTER-KEY.
Support legacy `**NAME:** value' lines and agent-shell's YAML front matter.
Quoted front matter values are JSON strings as written by agent-shell."
  (save-excursion
    (goto-char (point-min))
    (or (when (and frontmatter-key (looking-at "---$"))
          (forward-line 1)
          (let ((start (point)))
            (when (re-search-forward "^---$" nil t)
              (let ((end (match-beginning 0)))
                (goto-char start)
                (when (re-search-forward
                       (format "^%s: +\\(.+\\)$"
                               (regexp-quote frontmatter-key)) end t)
                  (let ((value (string-trim (match-string 1))))
                    (if (string-prefix-p "\"" value)
                        (ignore-errors
                          (with-temp-buffer
                            (insert value)
                            (goto-char (point-min))
                            (let ((decoded (json-read)))
                              (skip-chars-forward " \t\r\n")
                              (and (eobp) (stringp decoded) decoded))))
                      value)))))))
        (progn
          (goto-char (point-min))
          (when (re-search-forward
                 (format "^\\*\\*%s:\\*\\* +\\(.+\\)$" (regexp-quote name)) nil t)
            (string-trim (match-string 1)))))))

(defun agent-shell-dashboard--parse-time (s)
  "Parse header timestamp S (e.g. \"2026-07-09 22:38:46\") to `float-time', or nil."
  (when (and s (not (string-empty-p s)))
    (ignore-errors (float-time (date-to-time s)))))

(defun agent-shell-dashboard--parse-transcript (file)
  "Parse FILE's transcript header into a session plist, or nil.
Reads only the header region (not the whole transcript).  `:opened' is
when the session was started (from the header); `:name' is the transcript
title when present.  A missing working directory is inferred only from
the standard `.agent-shell/transcripts/' layout; otherwise skip FILE."
  (with-temp-buffer
    (insert-file-contents file nil 0 8192)
    ;; Metadata precedes the first turn; never read fields from user/tool text.
    (goto-char (point-min))
    (when (re-search-forward "^## " nil t)
      (narrow-to-region (point-min) (match-beginning 0)))
    (let ((id (agent-shell-dashboard--header-field "Session ID" "session_id"))
          (cwd (agent-shell-dashboard--header-field "Working Directory" "working_directory"))
          (agent (agent-shell-dashboard--header-field "Agent" "agent"))
          (started (agent-shell-dashboard--header-field "Started" "started"))
          (title (agent-shell-dashboard--header-field "Title" "title")))
      (unless (and (stringp cwd) (file-name-absolute-p cwd))
        (let ((dir (file-name-directory (expand-file-name file))))
          (setq cwd (when (string-match "\\`\\(.*/\\)\\.agent-shell/transcripts/\\'" dir)
                      (match-string 1 dir)))))
      (when (and (stringp id) (not (string-empty-p (string-trim id))) cwd)
        (list :id id
              :cwd cwd
              :agent (or agent "Agent")
              :name (and title (not (string-empty-p title)) title)
              :opened (agent-shell-dashboard--parse-time started)
              :file file)))))

(defun agent-shell-dashboard--live-session-ids ()
  "Return a hash set of session ids for currently live shells."
  (let ((ids (make-hash-table :test 'equal)))
    (dolist (b (agent-shell-dashboard--buffers))
      (when-let* ((id (ignore-errors
                        (map-nested-elt (buffer-local-value 'agent-shell--state b)
                                        '(:session :id)))))
        (puthash id t ids)))
    ids))

(defun agent-shell-dashboard--recent-sessions-default ()
  "Default source: recent resumable sessions from transcript headers.
Newest first, excluding sessions that are already open, capped at
`agent-shell-dashboard-recent-sessions-count'."
  (let ((n agent-shell-dashboard-recent-sessions-count)
        (live (agent-shell-dashboard--live-session-ids))
        (seen (make-hash-table :test 'equal))
        (out '()))
    (catch 'done
      (dolist (fm (agent-shell-dashboard--transcript-files
                   (agent-shell-dashboard--transcript-dirs)))
        (when-let* ((s (ignore-errors
                         (agent-shell-dashboard--parse-transcript (car fm))))
                    (id (plist-get s :id)))
          (unless (or (gethash id live) (gethash id seen))
            (puthash id t seen)
            (push (plist-put s :time (cdr fm)) out)
            (when (>= (length out) n) (throw 'done nil))))))
    (nreverse out)))

(defun agent-shell-dashboard--resume-recent-default (session &optional no-focus)
  "Reopen SESSION by resuming its id in its working directory.
Binds `default-directory' to SESSION's `:cwd' and calls the core startup
function.  NO-FOCUS suppresses immediate and deferred selection, allowing
the dashboard to display the restored buffer itself."
  (let ((default-directory (plist-get session :cwd))
        (id (plist-get session :id)))
    (unless (and (stringp id) (not (string-empty-p (string-trim id))))
      (user-error "Session has no id to resume"))
    (unless (and (stringp default-directory) (file-name-absolute-p default-directory))
      (user-error "Session has no absolute working directory"))
    ;; The public resume command has no no-focus argument; previews must
    ;; suppress the core's deferred display as well as its immediate display.
    (agent-shell--start
     :config (or (agent-shell--auto-preferred-config)
                 (agent-shell-select-config :prompt "Resume with agent: ")
                 (error "No agent config found"))
     :session-id id :new-session t :no-focus no-focus :cwd default-directory)))

(defun agent-shell-dashboard--session-label (session)
  "Return the buffer-name label to display for SESSION.
Prefers `agent-shell-dashboard-session-name-function', then the plist's
`:name', then the working-directory name."
  (or (and agent-shell-dashboard-session-name-function
           (ignore-errors
             (funcall agent-shell-dashboard-session-name-function session)))
      (plist-get session :name)
      (let ((cwd (plist-get session :cwd)))
        (and cwd (file-name-nondirectory (directory-file-name cwd))))
      "session"))

(defun agent-shell-dashboard--project-name (cwd)
  "Return the project directory name for CWD."
  (let ((name (file-name-nondirectory
               (directory-file-name (or cwd "")))))
    (if (string-empty-p name) "—" name)))

(defun agent-shell-dashboard--recent-column-widths (sessions titles)
  "Return (TITLE-WIDTH . PROJECT-WIDTH) for SESSIONS with TITLES."
  (let* ((width (window-body-width
                 (or (get-buffer-window (current-buffer) t) (selected-window))))
         ;; Prefix, two gaps, and the date use 24 columns.  Keep at least
         ;; twelve for the title and seven for the project in narrow windows.
         (project-width (min 24 (max 7 (- width 36))
                             (apply #'max 7
                                    (mapcar (lambda (s)
                                              (string-width
                                               (agent-shell-dashboard--project-name (plist-get s :cwd))))
                                            sessions))))
         (title-limit (max 12 (min 48 (- width project-width 24))))
         (title-width (agent-shell-dashboard--title-column-width titles 12 title-limit)))
    (cons title-width project-width)))

(defun agent-shell-dashboard--column-field (text width face)
  "Fit TEXT with FACE inside WIDTH default-font columns.
On graphical displays, also check pixels for font fallback.  Emacs 31+
additionally accounts for buffer-local face remappings."
  (let ((limit width) field)
    (while
        (progn
          (setq field (propertize (truncate-string-to-width text limit nil nil "…")
                                  'face face))
          (and (display-graphic-p) (> limit 1)
               (> (agent-shell-dashboard--pixel-width field)
                  (* width (default-font-width)))))
      (setq limit (1- limit)))
    field))

(defun agent-shell-dashboard--insert-recent-session-row (session &optional widths title)
  "Insert one Recent-sessions row for SESSION plist, propertized for RET.
Columns are Title, Project, and Date.  WIDTHS is (TITLE-WIDTH . PROJECT-WIDTH);
when omitted, compute widths for this session in the current window.
TITLE defaults to the display label of SESSION."
  (let* ((title (or title (agent-shell-dashboard--session-label session)))
         (widths (or widths (agent-shell-dashboard--recent-column-widths
                             (list session) (list title))))
         (cwd (or (plist-get session :cwd) ""))
         (time (or (plist-get session :time) (plist-get session :opened)))
         (date (if time (format-time-string "%Y-%m-%d %H:%M" (seconds-to-time time)) "—"))
         (project-column (+ 6 (car widths)))
         (date-column (+ project-column 2 (cdr widths)))
         (start (point)))
    (agent-shell-dashboard--insert "  ↻ " 'face 'agent-shell-dashboard-key)
    (insert (agent-shell-dashboard--align-to 4))
    (agent-shell-dashboard--insert
     (agent-shell-dashboard--column-field title (car widths) 'default)
     'help-echo title)
    (insert "  " (agent-shell-dashboard--align-to project-column))
    (agent-shell-dashboard--insert
     (agent-shell-dashboard--column-field
      (agent-shell-dashboard--project-name (plist-get session :cwd)) (cdr widths) 'agent-shell-dashboard-dim)
     'help-echo cwd)
    (insert "  " (agent-shell-dashboard--align-to date-column))
    (agent-shell-dashboard--insert date 'face 'agent-shell-dashboard-dim)
    (insert "\n")
    ;; Whole row carries its session plist so RET/o resumes it.
    (add-text-properties start (point)
                         (list 'agent-shell-dashboard-session session))))

(defun agent-shell-dashboard--insert-recent-sessions ()
  "Insert the Recent sessions section (previous, resumable sessions)."
  (when-let* ((sessions (ignore-errors
                          (funcall agent-shell-dashboard-recent-sessions-function))))
    (agent-shell-dashboard--insert-heading
     "Recent sessions" 'agent-shell-dashboard-heading-projects "— RET reopens")
    (let* ((titles (mapcar #'agent-shell-dashboard--session-label sessions))
           (widths (agent-shell-dashboard--recent-column-widths sessions titles))
           (project-column (+ 6 (car widths)))
           (date-column (+ project-column 2 (cdr widths))))
      (insert (agent-shell-dashboard--align-to 4))
      (agent-shell-dashboard--insert
       (agent-shell-dashboard--column-field "Title" (car widths) 'agent-shell-dashboard-dim))
      (insert "  " (agent-shell-dashboard--align-to project-column))
      (agent-shell-dashboard--insert
       (agent-shell-dashboard--column-field "Project" (cdr widths) 'agent-shell-dashboard-dim))
      (insert "  " (agent-shell-dashboard--align-to date-column))
      (agent-shell-dashboard--insert "Date\n" 'face 'agent-shell-dashboard-dim)
      (cl-mapc (lambda (session title)
                 (agent-shell-dashboard--insert-recent-session-row session widths title))
               sessions titles))))

(defun agent-shell-dashboard--insert-banner ()
  "Insert the ASCII banner and heartbeat subtitle."
  (insert "\n")
  (dolist (line agent-shell-dashboard-banner)
    (agent-shell-dashboard--insert (concat " " line "\n")
                                   'face 'agent-shell-dashboard-banner)))

(defun agent-shell-dashboard--counts (buffers)
  "Return an alist of category -> count for BUFFERS.
The accumulator is built with `list'/`cons' (not a quoted literal): a
quoted list is a shared constant, and the `setf' below mutates it in
place, so a literal would accumulate across every call and refresh."
  (let ((counts (list (cons 'unread 0) (cons 'working 0) (cons 'waiting 0)
                      (cons 'ready 0) (cons 'killed 0) (cons 'other 0))))
    (dolist (b buffers counts)
      (let ((cat (agent-shell-dashboard--category b)))
        (setf (alist-get cat counts) (1+ (alist-get cat counts 0)))))))

(defun agent-shell-dashboard--insert-subtitle (buffers)
  "Insert the heartbeat line summarising BUFFERS."
  (let* ((counts (agent-shell-dashboard--counts buffers))
         (needy (+ (alist-get 'waiting counts 0) (alist-get 'unread counts 0)))
         (live (seq-count (lambda (b) (not (eq (agent-shell-dashboard--category b)
                                               'killed)))
                          buffers)))
    (insert " ")
    (agent-shell-dashboard--insert
     (format-time-string "%A, %-d %B %Y")
     'face 'agent-shell-dashboard-subtitle)
    (agent-shell-dashboard--insert "  ·  " 'face 'agent-shell-dashboard-dim)
    (agent-shell-dashboard--insert (format "%d session%s"
                                           live (if (= live 1) "" "s"))
                                   'face 'agent-shell-dashboard-subtitle)
    (agent-shell-dashboard--insert "  ·  " 'face 'agent-shell-dashboard-dim)
    (if (zerop needy)
        (agent-shell-dashboard--insert "all clear" 'face 'agent-shell-dashboard-dim)
      (agent-shell-dashboard--insert (format "%d need%s you"
                                             needy (if (= needy 1) "s" ""))
                                     'face 'agent-shell-dashboard-attention))
    (insert "\n")))

(defun agent-shell-dashboard--insert-footer (buffers)
  "Insert the stats footer line for BUFFERS."
  (let ((counts (agent-shell-dashboard--counts buffers)))
    (insert "\n")
    (agent-shell-dashboard--insert
     (format "  ● %d unread · ◆ %d busy · ▲ %d waiting · ✓ %d ready"
             (alist-get 'unread counts 0)
             (alist-get 'working counts 0)
             (alist-get 'waiting counts 0)
             (alist-get 'ready counts 0))
     'face 'agent-shell-dashboard-dim)
    (insert "\n")
    (agent-shell-dashboard--insert
     "  n / p next / prev row · RET open · o other window · C-o preview · ? help"
     'face 'agent-shell-dashboard-dim)
    (insert "\n")))

(defun agent-shell-dashboard--render ()
  "Render the whole dashboard into the current buffer.
Assumes the buffer is current and writable."
  (let* ((buffers (agent-shell-dashboard--buffers))
         (widths (agent-shell-dashboard--session-column-widths buffers))
         (sessions (agent-shell-dashboard--sorted-sessions buffers))
         (live (seq-remove (lambda (b) (eq (agent-shell-dashboard--category b) 'killed))
                           (agent-shell-dashboard--sorted-buffers buffers))))
    (erase-buffer)
    (agent-shell-dashboard--insert-banner)
    (agent-shell-dashboard--insert-subtitle buffers)
    (agent-shell-dashboard--insert-needs-you live widths)
    (agent-shell-dashboard--insert-sessions sessions widths)
    (agent-shell-dashboard--insert-actions)
    (agent-shell-dashboard--insert-recent-sessions)
    (agent-shell-dashboard--insert-footer buffers)
    (goto-char (point-min))))

;;;; Refresh

(defun agent-shell-dashboard--get-buffer ()
  "Return the dashboard buffer if it exists and is live, else nil."
  (let ((buf (get-buffer agent-shell-dashboard-buffer-name)))
    (and (buffer-live-p buf) buf)))

(defun agent-shell-dashboard--goto-buffer-row (buffer)
  "Put point on the row whose live session is BUFFER.  Return non-nil if found.
Restores position by session identity (robust to re-sorting), unlike a
raw line number."
  (when (buffer-live-p buffer)
    (let (found)
      (goto-char (point-min))
      (while (and (not found) (not (eobp)))
        (if (eq (get-text-property (line-beginning-position)
                                   'agent-shell-dashboard-buffer)
                buffer)
            (setq found (goto-char (line-beginning-position)))
          (forward-line 1)))
      found)))

(defun agent-shell-dashboard--point-snapshot (pos)
  "Return a restore snapshot for buffer position POS.
Record live sessions by buffer identity and recent sessions by session id,
so both survive re-sorting.  Keep the line number as a fallback."
  (let ((pos (min pos (point-max))))
    (list :target (get-text-property pos 'agent-shell-dashboard-buffer)
          :session-id (plist-get (get-text-property pos 'agent-shell-dashboard-session) :id)
          :line (line-number-at-pos pos))))

(defun agent-shell-dashboard--goto-recent-row (session-id)
  "Put point on the recent row with SESSION-ID; return non-nil if found."
  (when session-id
    (goto-char (point-min))
    (let (found)
      (while (and (not found) (not (eobp)))
        (if (equal session-id
                   (plist-get (get-text-property (point) 'agent-shell-dashboard-session) :id))
            (setq found (point))
          (forward-line 1)))
      found)))

(defun agent-shell-dashboard--restore-point (snapshot)
  "Move point to SNAPSHOT's buffer or recent-session row, or its saved line."
  (or (when-let* ((target (plist-get snapshot :target)))
        (agent-shell-dashboard--goto-buffer-row target))
      (when-let* ((session-id (plist-get snapshot :session-id)))
        (agent-shell-dashboard--goto-recent-row session-id))
      (progn (goto-char (point-min))
             (forward-line (1- (plist-get snapshot :line)))
             (point))))

(defvar-local agent-shell-dashboard--render-snapshot nil
  "Cheap session state represented by the last completed render.")

(defvar-local agent-shell-dashboard--last-refresh-time nil
  "Time of the last completed full render, or nil before the first render.")

(defvar-local agent-shell-dashboard--was-visible nil
  "Whether the dashboard was visible at its last check or window notification.")

(defvar agent-shell-dashboard--check-timer nil
  "Periodic timer for cheap state checks, including slow refresh deadlines.")

(defvar agent-shell-dashboard--debounce-timer nil
  "Pending event-requested check; further events leave its deadline intact.")

(defvar agent-shell-dashboard--idle-timer)

(defun agent-shell-dashboard-refresh ()
  "Rebuild the dashboard, keeping point on the same session when possible.
Point is preserved per *window*, not just for the buffer: `erase-buffer'
during a re-render resets the window-point of every window showing the
dashboard back to the top, so we snapshot each window's row before
rendering and restore it with `set-window-point' after.  Without this, a
background refresh — e.g. while another session streams output — bounces
your cursor to line 1 the moment you switch back to the dashboard.
Restoration prefers the session row at point by identity (survives
re-sorting), falling back to the previous line number."
  (interactive)
  (when-let* ((buf (agent-shell-dashboard--get-buffer)))
    (with-current-buffer buf
      (let* ((inhibit-read-only t)
             (windows (get-buffer-window-list buf nil 'visible))
             (snapshot (agent-shell-dashboard--fast-snapshot))
             (buf-snap (agent-shell-dashboard--point-snapshot (point)))
             (win-snaps (mapcar (lambda (w)
                                  (cons w (agent-shell-dashboard--point-snapshot
                                           (window-point w))))
                                windows)))
        (agent-shell-dashboard--render)
        ;; Keep the pre-render state: if filesystem work yields to a core
        ;; update during rendering, the next check must still notice it.
        (setq agent-shell-dashboard--render-snapshot snapshot
              agent-shell-dashboard--last-refresh-time (float-time)
              agent-shell-dashboard--was-visible (not (null windows)))
        ;; Restore each window's point independently, then the buffer's own
        ;; point last (covers the no-window case and the selected window).
        (dolist (ws win-snaps)
          (set-window-point (car ws)
                            (agent-shell-dashboard--restore-point (cdr ws))))
        (goto-char (agent-shell-dashboard--restore-point buf-snap))
        ;; Timer-driven refreshes run outside the command loop, where
        ;; `erase-buffer' strands the hl-line overlay and no post-command
        ;; hook fires to fix it — re-highlight explicitly.
        (when (bound-and-true-p hl-line-mode)
          (hl-line-highlight))))))

(defun agent-shell-dashboard--maybe-refresh ()
  "Refresh the dashboard only when it is displayed in some window."
  (when-let* ((buf (agent-shell-dashboard--get-buffer)))
    (when (get-buffer-window buf 'visible)
      (agent-shell-dashboard-refresh))))

(defun agent-shell-dashboard--fast-snapshot ()
  "Return current cheap state, in stable session order.
No transcript, history or model reads belong in this check."
  (mapcar (lambda (buffer)
            (list buffer (agent-shell-dashboard--category buffer)
                  (buffer-name buffer) (agent-shell-dashboard--cwd buffer)))
          (agent-shell-dashboard--sorted-sessions (agent-shell-dashboard--buffers))))

(defun agent-shell-dashboard--check (&optional force)
  "Reconcile a visible dashboard with current core state.
FORCE requests a full render even when cheap state is unchanged."
  (when-let* ((buffer (agent-shell-dashboard--get-buffer)))
    (with-current-buffer buffer
      (if (not (get-buffer-window buffer 'visible))
          (setq agent-shell-dashboard--was-visible nil)
        (let ((snapshot (agent-shell-dashboard--fast-snapshot)))
          (when (or force
                    (not agent-shell-dashboard--was-visible)
                    (null agent-shell-dashboard--last-refresh-time)
                    (not (equal snapshot agent-shell-dashboard--render-snapshot))
                    (and agent-shell-dashboard-idle-refresh-seconds
                         (>= (- (float-time) agent-shell-dashboard--last-refresh-time)
                             agent-shell-dashboard-idle-refresh-seconds)))
            (agent-shell-dashboard-refresh)))))))

(defun agent-shell-dashboard--ensure-check-timer ()
  "Install owner cleanup and start the periodic timer when configured."
  (when-let* ((buffer (agent-shell-dashboard--get-buffer)))
    ;; Reloading does not rerun the major mode of an existing dashboard.
    (with-current-buffer buffer
      (add-hook 'kill-buffer-hook #'agent-shell-dashboard--cancel-refresh-timers nil t))
    (when (and agent-shell-dashboard-refresh-check-seconds
               (not (timerp agent-shell-dashboard--check-timer)))
      (setq agent-shell-dashboard--check-timer
            (run-with-timer agent-shell-dashboard-refresh-check-seconds
                            agent-shell-dashboard-refresh-check-seconds
                            #'agent-shell-dashboard--check)))))

(defun agent-shell-dashboard--cancel-refresh-timers ()
  "Cancel dashboard timers, including the idle timer from older versions."
  (dolist (timer (list agent-shell-dashboard--check-timer
                       agent-shell-dashboard--debounce-timer
                       (bound-and-true-p agent-shell-dashboard--idle-timer)))
    (when (timerp timer) (cancel-timer timer)))
  (setq agent-shell-dashboard--check-timer nil
        agent-shell-dashboard--debounce-timer nil
        agent-shell-dashboard--idle-timer nil))

(defun agent-shell-dashboard--run-scheduled-check ()
  "Release the pending request before checking the current dashboard state."
  (setq agent-shell-dashboard--debounce-timer nil)
  (agent-shell-dashboard--check))

(defun agent-shell-dashboard--schedule-refresh (&rest _)
  "Request one state check without moving an existing request's deadline."
  (when (and agent-shell-dashboard-event-refresh
             (agent-shell-dashboard--get-buffer)
             (not (timerp agent-shell-dashboard--debounce-timer)))
    (setq agent-shell-dashboard--debounce-timer
          (run-with-timer agent-shell-dashboard-event-refresh-delay nil
                          #'agent-shell-dashboard--run-scheduled-check))))

(defun agent-shell-dashboard--on-event (event)
  "Track content and request a check for relevant core EVENTs.
The callback runs in the shell buffer.  Critical events are hints to read
current state after the callback; queued prompts may already be running."
  (let ((type (map-elt event :event)))
    (when (memq type '(agent-message-chunk tool-call-update error))
      (agent-shell-dashboard--record-activity))
    ;; Restored history replays through the same content handlers as live
    ;; output, so drop the reminder it leaves behind once restore settles.
    (when (eq type 'session-restored)
      (agent-shell-dashboard--set-unseen (current-buffer) nil))
    (when (memq type '(input-submitted permission-request permission-response
                       turn-complete error init-finished session-restored clean-up))
      (agent-shell-dashboard--schedule-refresh))))

(defun agent-shell-dashboard--track-notification (original &rest args)
  "Supply content signals absent from core's public events.
Track rendered thought and plan notifications after ORIGINAL returns.
Pending-restore accumulation does not present content and must not count."
  (let* ((state (plist-get args :state))
         (notification (plist-get args :acp-notification))
         (content (and (not (map-elt state :pending-restore))
                       (equal (map-elt notification 'method) "session/update")
                       (member (map-nested-elt notification '(params update sessionUpdate))
                               '("agent_thought_chunk" "plan")))))
    (prog1 (apply original args)
      (when (and content (buffer-live-p (map-elt state :buffer)))
        (with-current-buffer (map-elt state :buffer)
          (agent-shell-dashboard--record-activity))))))

;; --- activity / unseen tracker ---
;; Output sets reminders; only explicit acknowledgment clears them.
;; Window notifications keep the dashboard fresh without inspecting sessions.

(defun agent-shell-dashboard--record-activity (&rest _)
  "Stamp the current session's activity and set its unread result reminder."
  (let ((buffer (current-buffer)))
    (puthash buffer (float-time) agent-shell-dashboard--activity)
    (when (agent-shell-dashboard--set-unseen buffer t)
      (agent-shell-dashboard--schedule-refresh))))

(defun agent-shell-dashboard--track-dashboard-display (&optional _frame)
  "Refresh the dashboard when it becomes visible through any buffer switch."
  (when-let* ((dashboard (agent-shell-dashboard--get-buffer)))
    (with-current-buffer dashboard
      (let ((visible (get-buffer-window dashboard 'visible)))
        (when visible (agent-shell-dashboard--ensure-check-timer))
        (when (and visible (not agent-shell-dashboard--was-visible))
          (agent-shell-dashboard-refresh))
        (setq agent-shell-dashboard--was-visible (not (null visible)))))))

(defun agent-shell-dashboard--forget-buffer ()
  "Drop the current buffer from the tracker hashes (on kill)."
  (when (and agent-shell-dashboard--subscription
             (eq (car agent-shell-dashboard--subscription)
                 (bound-and-true-p agent-shell--state)))
    (agent-shell-unsubscribe :subscription (cdr agent-shell-dashboard--subscription)))
  (setq agent-shell-dashboard--subscription nil)
  (remhash (current-buffer) agent-shell-dashboard--unseen)
  (remhash (current-buffer) agent-shell-dashboard--activity)
  (remhash (current-buffer) agent-shell-dashboard--session-order)
  (agent-shell-dashboard--schedule-refresh))

(defun agent-shell-dashboard--register-tracker ()
  "Register buffer-local kill cleanup for the current agent-shell buffer."
  (agent-shell-dashboard--register-session (current-buffer)))

(defun agent-shell-dashboard--install-hooks ()
  "Install event and content tracking, removing obsolete refresh advice.
Idempotent — `advice-add'/`add-hook' dedup by symbol, so re-evaluating this
file does not stack anything."
  (when (fboundp 'agent-shell--append-transcript)
    (advice-remove 'agent-shell--append-transcript #'agent-shell-dashboard--record-activity)
    (advice-remove 'agent-shell--append-transcript #'agent-shell-dashboard--schedule-refresh))
  (when (fboundp 'agent-shell-manager-refresh)
    (advice-remove 'agent-shell-manager-refresh #'agent-shell-dashboard--schedule-refresh))
  (advice-add 'agent-shell--on-notification :around #'agent-shell-dashboard--track-notification)
  ;; Remove the old registration when reloading an existing dashboard.
  (remove-hook 'window-selection-change-functions 'agent-shell-dashboard--track-seen)
  (remove-hook 'window-state-change-functions 'agent-shell-dashboard--track-seen)
  (add-hook 'window-state-change-functions #'agent-shell-dashboard--track-dashboard-display)
  (add-hook 'agent-shell-mode-hook #'agent-shell-dashboard--register-tracker)
  (dolist (buffer (agent-shell-dashboard--buffers))
    (agent-shell-dashboard--register-session buffer)))

(agent-shell-dashboard--install-hooks)
(agent-shell-dashboard--cancel-refresh-timers)
(agent-shell-dashboard--ensure-check-timer)

;;;; Navigation & actions

(defun agent-shell-dashboard--buffer-at-point ()
  "Return the agent-shell buffer described by the row or block at point, or nil."
  (get-char-property (point) 'agent-shell-dashboard-buffer))

(defun agent-shell-dashboard--session-at-point ()
  "Return the recent-session plist described by the row at point, or nil."
  (get-text-property (point) 'agent-shell-dashboard-session))

(defun agent-shell-dashboard--reminder-target (buffer)
  "Return BUFFER or the session at point, rejecting non-session buffers."
  (let ((target (or buffer (agent-shell-dashboard--buffer-at-point))))
    (unless (and (buffer-live-p target)
                 (with-current-buffer target (derived-mode-p 'agent-shell-mode)))
      (user-error "Point is not on a live session row"))
    (agent-shell-dashboard--register-session target)
    target))

;;;###autoload
(defun agent-shell-dashboard-acknowledge (&optional buffer)
  "Acknowledge the current result reminder for BUFFER.
Interactively, use the live session row at point in the dashboard.
Clear only its unseen flag, preserving any permission or other blocked
state.  Later output can create a new reminder.  Refresh a visible
dashboard immediately when the flag changes, even if automatic refresh
is disabled.  Return non-nil when a reminder was acknowledged."
  (interactive)
  (let ((target (agent-shell-dashboard--reminder-target buffer)))
    (let ((changed (agent-shell-dashboard--set-unseen target nil)))
      (when changed (agent-shell-dashboard--maybe-refresh))
      (when (called-interactively-p 'interactive)
        (message (if changed "Acknowledged output for %s" "No unseen output for %s")
                 (buffer-name target)))
      changed)))

;;;###autoload
(defun agent-shell-dashboard-mark-unread (&optional buffer)
  "Mark BUFFER's current result unread so it can be reviewed later.
Interactively, use the live session row at point in the dashboard.
Opening or previewing the session does not clear the reminder.  Preserve
its actual running or blocked state, activity time and registration order.
Refresh a visible dashboard immediately on change, even when automatic
refresh is disabled.  Return non-nil when a reminder was set."
  (interactive)
  (let* ((target (agent-shell-dashboard--reminder-target buffer))
         (changed (agent-shell-dashboard--set-unseen target t)))
    (when changed (agent-shell-dashboard--maybe-refresh))
    (when (called-interactively-p 'interactive)
      (message (if changed "Marked unread for %s" "Already unread for %s")
               (buffer-name target)))
    changed))

(defun agent-shell-dashboard--row-at-point-p (&optional pos)
  "Return non-nil when POS (or point) is on a navigable row.
Navigable rows are live-session rows (`agent-shell-dashboard-buffer')
and recent-session rows (`agent-shell-dashboard-session')."
  (let ((p (or pos (point))))
    (or (get-text-property p 'agent-shell-dashboard-buffer)
        (get-text-property p 'agent-shell-dashboard-session))))

(defun agent-shell-dashboard--other-window-action ()
  "Return a display action that preserves the current window.
Capture it now: deferred restoration may run after the user selects
another window."
  (let ((origin (selected-window)))
    (list
     (list (lambda (buffer alist)
             (with-selected-window (if (window-live-p origin) origin (selected-window))
               (or (display-buffer-reuse-window buffer alist)
                   (display-buffer-use-some-window buffer alist)
                   (display-buffer-pop-up-window buffer alist)
                   (user-error "Cannot display session in another window")))))
     '(inhibit-same-window . t))))

(defun agent-shell-dashboard--open-session (&optional other-window preview)
  "Open the session at point, optionally in OTHER-WINDOW or as a PREVIEW.
PREVIEW leaves focus in the dashboard and requests no-focus restoration."
  (let ((buf (agent-shell-dashboard--buffer-at-point))
        (session (agent-shell-dashboard--session-at-point))
        (display-buffer-overriding-action
         (if other-window
             (agent-shell-dashboard--other-window-action)
           display-buffer-overriding-action)))
    (cond
     (buf (if (buffer-live-p buf)
              (if preview
                  (or (display-buffer buf)
                      (user-error "Cannot display session in another window"))
                (pop-to-buffer buf))
            (user-error "That session's buffer is gone — press g to refresh")))
     (session
      (if preview
          (save-selected-window
            (let ((restored (funcall agent-shell-dashboard-resume-recent-function session t)))
              (unless (buffer-live-p restored)
                (user-error "Resume function must return a live buffer for preview"))
              (or (display-buffer restored)
                  (user-error "Cannot display session in another window"))))
        (funcall agent-shell-dashboard-resume-recent-function session)))
     (t (user-error "Point is not on a session row")))))

(defun agent-shell-dashboard-open ()
  "Open or reopen the session at point using the existing display policy."
  (interactive)
  (agent-shell-dashboard--open-session))

(defun agent-shell-dashboard-open-other-window ()
  "Open or reopen the session at point in another window and select it."
  (interactive)
  (agent-shell-dashboard--open-session t))

(defun agent-shell-dashboard-mouse-preview (event)
  "Preview the live session row clicked by EVENT in another window.
Keep focus in the dashboard, matching `agent-shell-dashboard-preview'
\(`C-o')."
  (interactive "e")
  (let* ((posn (event-end event))
         (window (posn-window posn))
         (pos (posn-point posn)))
    (unless (and (window-live-p window)
                 (integer-or-marker-p pos))
      (user-error "Click was not on a session row"))
    ;; Validate before selecting the clicked window so an invalid click does
    ;; not disturb the selected window or its point (cf. the manual's Dired
    ;; mouse command example).
    (with-current-buffer (window-buffer window)
      (save-excursion
        (goto-char pos)
        (unless (agent-shell-dashboard--buffer-at-point)
          (user-error "Click was not on a live session row"))))
    (select-window window)
    (goto-char pos)
    (agent-shell-dashboard--open-session t t)))

(defun agent-shell-dashboard-preview ()
  "Display or restore the session at point in another window without selecting it."
  (interactive)
  (agent-shell-dashboard--open-session t t))

(defun agent-shell-dashboard--goto-first-row ()
  "Move point to the first navigable row, if any."
  (goto-char (point-min))
  (while (and (not (eobp))
              (not (agent-shell-dashboard--row-at-point-p (line-beginning-position))))
    (forward-line 1)))

(defun agent-shell-dashboard-next-row ()
  "Move point to the next navigable row."
  (interactive)
  (let ((start (point)) found)
    (save-excursion
      (forward-line 1)
      (while (and (not (eobp)) (not found))
        (if (agent-shell-dashboard--row-at-point-p (line-beginning-position))
            (setq found (line-beginning-position))
          (forward-line 1))))
    (if found (goto-char found) (goto-char start) (message "No more sessions"))))

(defun agent-shell-dashboard-prev-row ()
  "Move point to the previous navigable row."
  (interactive)
  (let ((start (point)) found)
    (save-excursion
      (while (and (not (bobp)) (not found))
        (forward-line -1)
        (when (agent-shell-dashboard--row-at-point-p (line-beginning-position))
          (setq found (line-beginning-position)))))
    (if found (goto-char found) (goto-char start) (message "No previous sessions"))))

(defun agent-shell-dashboard--invoke (fn var-symbol &optional buffer)
  "Call command FN interactively, in BUFFER when given.
FN is the value of the customization variable VAR-SYMBOL; when FN is nil or
not a defined command, report how to enable the action instead of erroring."
  (cond
   ((null fn)
    (message "Unconfigured — set `%s' to a command to enable this action"
             var-symbol))
   ((not (commandp fn))
    (message "`%s' is set to `%s', which is not an interactive command" var-symbol fn))
   ((and buffer (buffer-live-p buffer))
    (with-current-buffer buffer (call-interactively fn)))
   (t (call-interactively fn))))

(defun agent-shell-dashboard--close-all-default ()
  "Kill every live agent-shell buffer after confirmation.
Built-in default for `agent-shell-dashboard-close-all-function'."
  (interactive)
  (let ((buffers (agent-shell-dashboard--buffers)))
    (if (null buffers)
        (message "No agent-shell sessions to close")
      (when (yes-or-no-p (format "Kill all %d agent-shell session(s)? "
                                 (length buffers)))
        (let ((kill-buffer-query-functions nil))
          (dolist (b buffers) (when (buffer-live-p b) (kill-buffer b))))
        (message "Closed %d session(s)" (length buffers))))))

(defun agent-shell-dashboard-new-session ()
  "Start a new agent-shell session.
Delegates to `agent-shell-dashboard-new-session-function'."
  (interactive)
  (agent-shell-dashboard--invoke agent-shell-dashboard-new-session-function
                                 'agent-shell-dashboard-new-session-function))

(defun agent-shell-dashboard-new-worktree ()
  "Start a new agent-shell session in a git worktree.
Delegates to `agent-shell-dashboard-new-worktree-function'."
  (interactive)
  (agent-shell-dashboard--invoke agent-shell-dashboard-new-worktree-function
                                 'agent-shell-dashboard-new-worktree-function))

(defun agent-shell-dashboard-conclusions ()
  "Summarise every session's conclusion.
Delegates to `agent-shell-dashboard-conclusions-function'."
  (interactive)
  (agent-shell-dashboard--invoke agent-shell-dashboard-conclusions-function
                                 'agent-shell-dashboard-conclusions-function))

(defun agent-shell-dashboard--set-model-default ()
  "Pick a model for the current session from its advertised options.
Default for `agent-shell-dashboard-set-model-function'.  Prompts with
completion over the models the session advertises and applies the choice;
messages (does not error) when the chosen model is already active."
  (interactive)
  (unless (derived-mode-p 'agent-shell-mode)
    (user-error "Not in an agent-shell session"))
  (let* ((state (agent-shell--state))
         (models (agent-shell--get-available-models state)))
    (unless models
      (user-error "This session advertises no models"))
    (let* ((current (agent-shell--current-model-id state))
           (choices (mapcar (lambda (m)
                              (cons (format "%s  (%s)"
                                            (map-elt m :name) (map-elt m :model-id))
                                    (map-elt m :model-id)))
                            models))
           (pick (completing-read "Model: " (mapcar #'car choices) nil t))
           (id (cdr (assoc pick choices)))
           (name (map-elt (seq-find (lambda (m) (equal (map-elt m :model-id) id))
                                    models)
                          :name)))
      (cond
       ((null id) (user-error "No model selected"))
       ((and current (string= id current)) (message "Model already set: %s" name))
       (t (agent-shell--config-option-set-model-id
           :model-id id
           :on-success (lambda () (message "Set model: %s" name))
           :on-failure (lambda (err _raw) (message "Failed to set model: %s" err))))))))

(defun agent-shell-dashboard-set-model ()
  "Set the model of the session on the row at point.
Only acts when point is on a live session row; delegates to
`agent-shell-dashboard-set-model-function' with that buffer current."
  (interactive)
  (let ((buf (agent-shell-dashboard--buffer-at-point)))
    (unless (and buf (buffer-live-p buf))
      (user-error "Point is not on a live session row"))
    (agent-shell-dashboard--invoke agent-shell-dashboard-set-model-function
                                   'agent-shell-dashboard-set-model-function
                                   buf)))

(defun agent-shell-dashboard--rename-default ()
  "Default rename action: rename the current agent-shell buffer.
Run with the row's buffer current by `agent-shell-dashboard-rename-at-point'."
  (interactive)
  (let ((new (string-trim (read-string "New session name: "))))
    (unless (string-empty-p new)
      (if (fboundp 'shell-maker-set-buffer-name)
          (shell-maker-set-buffer-name (current-buffer) (format "*%s*" new))
        (rename-buffer (format "*%s*" new) t)))))

(defun agent-shell-dashboard-rename-at-point ()
  "Rename the agent-shell session on the row at point.
Delegates to `agent-shell-dashboard-rename-function', run with that
session's buffer current, then refreshes."
  (interactive)
  (let ((buf (agent-shell-dashboard--buffer-at-point)))
    (unless (and buf (buffer-live-p buf))
      (user-error "Point is not on a live session row"))
    (agent-shell-dashboard--invoke agent-shell-dashboard-rename-function
                                   'agent-shell-dashboard-rename-function
                                   buf)
    (agent-shell-dashboard-refresh)))

(defun agent-shell-dashboard-close-all ()
  "Close all agent-shell sessions, then refresh.
Delegates to `agent-shell-dashboard-close-all-function'."
  (interactive)
  (agent-shell-dashboard--invoke agent-shell-dashboard-close-all-function
                                 'agent-shell-dashboard-close-all-function)
  (agent-shell-dashboard-refresh))

(defun agent-shell-dashboard-kill-at-point ()
  "Kill the agent-shell session on the row at point."
  (interactive)
  (if-let* ((buf (agent-shell-dashboard--buffer-at-point)))
      (when (and (buffer-live-p buf)
                 (yes-or-no-p (format "Kill %s? " (buffer-name buf))))
        (let ((kill-buffer-query-functions nil))
          (kill-buffer buf))
        (agent-shell-dashboard-refresh))
    (user-error "Point is not on a session row")))

(defun agent-shell-dashboard-fork-at-point ()
  "Fork the agent-shell session on the row at point into a new shell.
Delegates to `agent-shell-dashboard-fork-session-function', run with the
session buffer at point current.  Refreshes afterwards so the forked
session appears."
  (interactive)
  (let ((buf (agent-shell-dashboard--buffer-at-point)))
    (unless (and buf (buffer-live-p buf))
      (user-error "Point is not on a live session row"))
    (agent-shell-dashboard--invoke agent-shell-dashboard-fork-session-function
                                   'agent-shell-dashboard-fork-session-function
                                   buf)
    (agent-shell-dashboard-refresh)))

(defun agent-shell-dashboard-resume-session ()
  "Resume a session by id without requiring a dashboard row.
Delegate to `agent-shell-dashboard-resume-session-function', which prompts
for an id by default.  To restore a Recent sessions row, use RET, o or C-o.
Refresh afterwards so the resumed session appears."
  (interactive)
  (agent-shell-dashboard--invoke agent-shell-dashboard-resume-session-function
                                 'agent-shell-dashboard-resume-session-function)
  (agent-shell-dashboard-refresh))

(defun agent-shell-dashboard-help ()
  "Show the dashboard keybindings."
  (interactive)
  (with-help-window "*agent-shell-dashboard help*"
    (princ "agent-shell-dashboard — keybindings\n")
    (princ "===================================\n\n")
    (dolist (group '((navigation . "Navigation") (sessions . "Sessions")
                     (insight . "Insight") (misc . "Misc")))
      (princ (concat (cdr group) "\n"))
      (dolist (binding agent-shell-dashboard--bindings)
        (when (eq (nth 3 binding) (car group))
          (princ (format "  %-12s%s\n" (car binding) (nth 2 binding)))))
      (princ "\n"))
    (princ "Result reminders require explicit confirmation; opening does not mark read.\n")
    (princ "Marking read or unread never answers permission requests.\n")
    (princ "Use M-x agent-shell-dashboard-resume-session to resume by Session ID.\n")))

;;;; Mode

(defvar agent-shell-dashboard-mode-map (make-sparse-keymap)
  "Keymap for `agent-shell-dashboard-mode' (Emacs state).")

;; Update existing keymaps too, so reloading enables these keys in open buffers.
(keymap-unset agent-shell-dashboard-mode-map "A" t)
(dolist (binding agent-shell-dashboard--bindings)
  (keymap-set agent-shell-dashboard-mode-map (car binding) (cadr binding)))

(define-derived-mode agent-shell-dashboard-mode special-mode "Agent-Dashboard"
  "Major mode for the agent-shell landing page."
  (setq-local truncate-lines t
              cursor-type agent-shell-dashboard-cursor-type
              buffer-read-only t)
  ;; "At point" actions target whole rows, so the row cue is a full-line
  ;; highlight; the cursor (customizable, discreet hbar) marks exact point.
  (hl-line-mode 1)
  (setq-local revert-buffer-function
              (lambda (&rest _) (agent-shell-dashboard-refresh)))
  (add-hook 'kill-buffer-hook #'agent-shell-dashboard--cancel-refresh-timers nil t))

;; Evil normal state shadows the ordinary map; install the same bindings there.
(with-eval-after-load 'evil
  (evil-set-initial-state 'agent-shell-dashboard-mode 'normal)
  (evil-define-key* 'normal agent-shell-dashboard-mode-map (kbd "A") nil)
  (dolist (binding agent-shell-dashboard--bindings)
    (evil-define-key* 'normal agent-shell-dashboard-mode-map
      (kbd (car binding)) (cadr binding))))

;;;; Entry point

;;;###autoload
(defun agent-shell-dashboard ()
  "Open (creating if needed) the agent-shell dashboard.
Suitable as an `initial-buffer-choice'."
  (interactive)
  (let* ((existing (agent-shell-dashboard--get-buffer))
         (buf (get-buffer-create agent-shell-dashboard-buffer-name)))
    (with-current-buffer buf
      (unless (derived-mode-p 'agent-shell-dashboard-mode)
        (agent-shell-dashboard-mode)))
    ;; Display first so rendering uses the actual window width and records
    ;; its visible state.  All full renders update the comparison snapshot.
    (when (called-interactively-p 'interactive)
      (pop-to-buffer-same-window buf))
    (agent-shell-dashboard-refresh)
    (unless existing
      (with-current-buffer buf
        ;; Land on the first session row so the row highlight starts
        ;; somewhere useful rather than on the banner.
        (agent-shell-dashboard--goto-first-row)))
    (agent-shell-dashboard--ensure-check-timer)
    buf))

;;;; Theme layer — recolor faces from the live modus palette

(defconst agent-shell-dashboard--faces
  '(agent-shell-dashboard-banner
    agent-shell-dashboard-subtitle
    agent-shell-dashboard-attention
    agent-shell-dashboard-heading-sessions
    agent-shell-dashboard-heading-actions
    agent-shell-dashboard-heading-projects
    agent-shell-dashboard-key
    agent-shell-dashboard-model
    agent-shell-dashboard-dim
    agent-shell-dashboard-quote
    agent-shell-dashboard-badge-done
    agent-shell-dashboard-badge-working
    agent-shell-dashboard-badge-waiting
    agent-shell-dashboard-badge-ready
    agent-shell-dashboard-badge-killed
    agent-shell-dashboard-badge-wt)
  "All dashboard faces the theme layer may recolor.")

(defun agent-shell-dashboard--modus-active-p ()
  "Return non-nil when a modus theme is currently enabled."
  (and (featurep 'modus-themes)
       (seq-some (lambda (th) (string-prefix-p "modus-" (symbol-name th)))
                 custom-enabled-themes)))

(defun agent-shell-dashboard--reset-theme-faces ()
  "Drop any modus recolor, restoring each face's own defface spec.
The defface specs carry light and dark variants, so outside modus they
are already correct on their own."
  (dolist (face agent-shell-dashboard--faces)
    (face-spec-set face nil)))

(defun agent-shell-dashboard--apply-theme-faces (&rest _)
  "Recolor dashboard faces from the active modus palette.
Outside modus, reset the faces to their defface specs (which include
light-background variants).  Registered on `enable-theme-functions' and
`disable-theme-functions' so it tracks any theme change.

Uses `face-spec-set' override specs — unlike `custom-set-faces', these
never touch the user's saved customizations and are fully cleared by
the reset path."
  ;; Guarded: a half-loaded modus (stale daemon, or palette not yet realized
  ;; during load-theme) can leave palette names void; never abort the
  ;; enable-theme-functions hook and strand startup.
  (if (not (agent-shell-dashboard--modus-active-p))
      (agent-shell-dashboard--reset-theme-faces)
    (ignore-errors
      ;; Modus is optional at compile time.  Expand its macro only when loaded.
      (eval
       '(modus-themes-with-colors
          (dolist (fs `((agent-shell-dashboard-banner :foreground ,blue-warmer :weight bold)
                        (agent-shell-dashboard-subtitle :foreground ,fg-dim)
                        (agent-shell-dashboard-attention :foreground ,red-warmer :weight bold)
                        (agent-shell-dashboard-heading-sessions :foreground ,blue-warmer :weight bold)
                        (agent-shell-dashboard-heading-actions :foreground ,cyan-cooler :weight bold)
                        (agent-shell-dashboard-heading-projects :foreground ,yellow-warmer :weight bold)
                        (agent-shell-dashboard-key :foreground ,blue-warmer :weight bold)
                        (agent-shell-dashboard-model :foreground ,magenta-cooler)
                        (agent-shell-dashboard-dim :foreground ,fg-dim)
                        (agent-shell-dashboard-quote :foreground ,fg-dim :slant italic)
                        (agent-shell-dashboard-badge-done
                         :foreground ,green-cooler :background ,bg-green-subtle
                         :box (:line-width (1 . -1) :color ,green-cooler) :weight bold)
                        (agent-shell-dashboard-badge-working
                         :foreground ,yellow-warmer :background ,bg-yellow-subtle
                         :box (:line-width (1 . -1) :color ,yellow-warmer) :weight bold)
                        (agent-shell-dashboard-badge-waiting
                         :foreground ,red-warmer :background ,bg-red-subtle
                         :box (:line-width (1 . -1) :color ,red-warmer) :weight bold)
                        (agent-shell-dashboard-badge-ready
                         :foreground ,green-faint
                         :box (:line-width (1 . -1) :color ,border))
                        (agent-shell-dashboard-badge-killed
                         :foreground ,red :background ,bg-red-subtle
                         :box (:line-width (1 . -1) :color ,red) :weight bold)
                        (agent-shell-dashboard-badge-wt
                         :foreground ,cyan-cooler :background ,bg-cyan-subtle
                         :box (:line-width (1 . -1) :color ,cyan-cooler) :weight bold)))
            (face-spec-set (car fs) `((t ,@(cdr fs))))))
       t))))

(add-hook 'enable-theme-functions #'agent-shell-dashboard--apply-theme-faces)
(add-hook 'disable-theme-functions #'agent-shell-dashboard--apply-theme-faces)
(agent-shell-dashboard--apply-theme-faces)

(provide 'agent-shell-dashboard)
;;; agent-shell-dashboard.el ends here
