# agent-shell-dashboard

A landing page for [`agent-shell`](https://github.com/xenodium/agent-shell) —
one read-only buffer that shows every agent session at a glance, in the spirit
of doom-dashboard.

<img width="771" height="928" alt="Screenshot 2026-07-10 at 09 21 14" src="https://github.com/user-attachments/assets/e824dabf-3b2b-4564-9478-244284d23aa0" />


## Sections

- **Needs you** — the triage queue: sessions awaiting a permission decision or
  ready with an unread result reminder, each with a **one-line summary of the agent's last
  reply** (see below) and a hint when it looks like it's asking you something.
- **Sessions** — every live session with a status badge (`● Unread`, `◆ Busy`,
  `⚠ Waiting`, `✓ Ready`, `[WT]` worktree), directory, model, and last activity.
  Sessions and Needs you share aligned **Status**, **Title**, **Project**,
  **Model**, **Context**, **Thought**, and **Activity** columns. Context shows
  used tokens versus capacity; Activity shows time since the last output.
  The shared Title fits the longest title in Sessions, within the window's
  column budget.
  Complete titles, project paths, and clipped values are available on hover.
  Needs you keeps decision hints and reply summaries beneath the Title column.
  Sessions rows follow first-registration order, with killed sessions at the bottom.
  Needs you retains last-activity ordering.
  Streaming output, status changes, visits, and renaming update the contents
  without reordering live rows. New sessions append to the live group.
  Existing sessions are registered in their current access order on the first
  dashboard display; subsequent refreshes and reloads retain those ordinals.
- **Quick actions** — the keybinding menu.
- **Recent sessions** — the latest _previous_ (closed) sessions, read from
  agent-shell transcripts across known projects, supporting both legacy
  Markdown headers and YAML front matter. Displays **Title**, **Project**, and
  **Date** columns: the transcript title when present (otherwise the directory
  name), the project directory name, and last transcript activity in local
  `YYYY-MM-DD HH:mm` format. Full titles and paths are available on hover.
  Title fits the longest title in this section within the available width.
  Columns use absolute display alignment with the dashboard's normal fonts,
  and graphical displays also truncate fields by pixel width. Recency is
  ordered by transcript modification time. `RET` reopens one. Max
  `agent-shell-dashboard-recent-sessions-count` (default 8).

Recent sessions scan all `project.el` known projects, Projectile's known
projects when loaded, and the actual transcript directories of live sessions.
The list is independent of the directory where the dashboard was opened.
Local directory aliases are deduplicated; remote and missing directories are
skipped.  Projects are scanned directly for `.agent-shell/transcripts/*.md`;
unregistered projects and arbitrary archive locations are not searched
recursively.  Register projects through your project manager to include them.
Transcript headers supply the resume working directory.  If it is missing,
the standard `.agent-shell/transcripts/` layout supplies the root; files with
no determinable working directory are skipped.

## The last-reply summarizer

By **default**, the sub-line under each "Needs you" row is a short **≤10-word
summary of the agent's last reply** — built in, no configuration needed. It:

- runs `agent-shell-dashboard-summary-command` (default `claude -p`)
  **asynchronously**, so rendering never blocks;
- **caches** per session keyed by the message, re-summarizing only when the
  reply changes; shows a `summarizing…` placeholder until the first result lands
  (then auto-refreshes);
- **falls back** to a plain last-message tail when the summarizer CLI isn't on
  your `PATH` — so it's safe even with zero setup.

Tune or replace it:

```elisp
;; Faster/cheaper model, or a different summarizer CLI entirely:
(setq agent-shell-dashboard-summary-command '("claude" "-p" "--model" "haiku"
                                              "--allowed-tools" ""))
(setq agent-shell-dashboard-summary-word-limit 8)

;; Prefer the raw last-message tail instead of a summary:
(setq agent-shell-dashboard-excerpt-function #'agent-shell-dashboard-excerpt-tail)

;; Or supply your own: a function of (buffer message) returning a one-line
;; string (see agent-shell-dashboard-excerpt-function).
```

**Conclusions report** (`a`) reuses the same command: one async job over every
live session, rendering a buffer of per-session ≤N-word conclusions. Falls back
to a message when the summarizer CLI isn't available.
Starting another report supersedes the previous request: older completions or
failures cannot replace the current report. Failed starts release their process
and temporary output buffer; unsuccessful exits show a failure message.

## Install (Doom Emacs)

`packages.el`:

```elisp
(package! agent-shell-dashboard
  :recipe (:host github :repo "wandersoncferreira/agent-shell-dashboard"))
```

`config.el`:

```elisp
(use-package! agent-shell-dashboard
  :after agent-shell
  :commands (agent-shell-dashboard)
  :config
  ;; Optional: open it on startup
  (setq initial-buffer-choice #'agent-shell-dashboard))
```

Then `doom sync` and restart. Bind it if you like: `(map! :leader "d" #'agent-shell-dashboard)`.

<details>
<summary>straight.el / vanilla</summary>

```elisp
(use-package agent-shell-dashboard
  :straight (:host github :repo "wandersoncferreira/agent-shell-dashboard")
  :after agent-shell)
```
</details>

## Keybindings

| Key | Action | Key | Action |
|-----|--------|-----|--------|
| `RET` | Open (live) / reopen (recent) session | `R` | Rename session at point |
| `o` | Open / reopen in another window and select it | `C-o` | Preview in another window; keep dashboard focus |
| `r` | Mark current result as read | `u` | Mark current result as unread |
| `n` / `p` (also `TAB` / `S-TAB`) | Next / prev session row | `f` | Fork session at point |
| `c` | New session | `m` | Set model at point |
| `w` | New worktree session | | |
| `a` | Conclusions report (async) | `K` | Kill session at point |
| `g` | Refresh | `X` | Close all |
| `q` / `?` | Quit / Help | | |

Agent actions delegate to configurable `agent-shell-dashboard-*-function`
commands, so you can replace them without editing the package.
The read/unread keys manage dashboard reminders directly.

To resume by Session ID without a Recent sessions row, use
`M-x agent-shell-dashboard-resume-session`. The separate resume command no
longer occupies `R`; row restoration remains available through `RET`, `o`, and
`C-o`.

`o` and `C-o` reuse a window already showing the session, otherwise another
available window, splitting only when needed. `RET` keeps the existing display
policy. For Recent sessions, `C-o` restores without a deferred focus change.
Custom `agent-shell-dashboard-resume-recent-function` implementations must
accept an optional no-focus argument and return a live buffer without selecting
it when that argument is non-nil.

Live session rows in Needs you and Sessions also follow the Emacs link
convention: a quick `mouse-1` click previews the clicked session in another
window without changing focus, just like `C-o` (subject to
`mouse-1-click-follows-link`); `<mouse-2>` does the same. Longer clicks and
drags only move point. A Needs you session row and its hint/excerpt summary
form one mouse target: hovering highlights the whole block and clicking
anywhere in it previews that session, while keyboard navigation still stops
only on the table row. Recent sessions rows are not mouse targets.

Move between session rows with `n` / `p` (or `TAB` / `S-TAB`), skipping headings,
excerpts, and the Quick actions menu. At the first or last row, point stays
in place. The current row — the target of
every "at point" action — is highlighted via `hl-line-mode`, with a slim `hbar`
cursor marking exact point. Customize `agent-shell-dashboard-cursor-type`
(any `cursor-type` value, or `nil` to hide the cursor and rely on the row
highlight alone).
Refresh restores live selections by buffer identity and Recent selections by
session ID while their rows remain present, independently for each window.

## Dependencies

Requires **Emacs 29.1+** and **`agent-shell` 0.88.2+**. The latter provides the
explicit cwd startup API used to restore a session in its recorded directory.
Pixel fitting includes buffer-local face remappings on Emacs 31+.
Built-in `project.el` supplies the known project catalogue.
Optional, auto-detected: `modus-themes`
(faces recolor on theme toggle), `projectile` (widens the Recent sessions scan).

A visible dashboard uses core state as its source of truth. Critical events
such as turn completion, permission requests and responses, input submission,
and errors request a check after `agent-shell-dashboard-event-refresh-delay`
(default 0.2 seconds). Further requests do not postpone that check, so one
streaming session cannot hold back another session's completed status. The
check reads current state rather than assuming the event's final status;
a completed turn may already have started its next queued prompt.

`agent-shell-dashboard-refresh-check-seconds` (default 1 second) provides
periodic checks of session membership, status, names and directories. These
checks read memory and process state, without transcript or history scans.
An unchanged check does not redraw. Models, usage, Thought, Recent sessions,
and relative times refresh on the next full render, or after
`agent-shell-dashboard-idle-refresh-seconds` (default 30 seconds). Despite
its historical name, this interval no longer requires Emacs to be idle.
Setting it to nil disables only these low-priority full refreshes. Setting
the check interval to nil disables periodic checks; turning off
`agent-shell-dashboard-event-refresh` disables event-requested checks.
Manual `g` always refreshes all fields.

Automatic checks skip hidden dashboards, and summary jobs do not redraw them.
Showing the dashboard again,
including by ordinary buffer switching, forces a full refresh. Timers are
cancelled when its buffer is killed. Session content tracking remains active
while the dashboard is hidden, and reconnects when a shell restarts.

`Unread` means a session is ready and has a result reminder awaiting explicit
confirmation. New agent output sets a reminder even while the shell or viewport
is visible. Press **r** on a live session row to mark the current result as read,
or **u** to mark it unread for later review. These actions only affect that
session, preserve its Activity and row order, and immediately update a visible
dashboard even when event and periodic refresh are disabled. Repeating either
action is a no-op.

Opening with `RET` or `o`, previewing with `C-o`, viewport viewing or editing,
scrolling, ordinary buffer switching, and refreshing with `g` do not clear the
reminder. Hiding a session does not create a reminder. Acknowledgment covers
only the current reminder: later output sets it again, including after marking
read while the agent is still busy. Manual marking can return `Ready` to
`Unread` without new output.

Running sessions remain `Busy`; permission-blocked sessions remain `Waiting`
and stay in Needs you. Marking read or unread never answers permission requests
or changes the agent's running state. A retained buffer whose process has died
still displays `Killed`. Reminders survive dashboard hiding and reloading,
and are removed when their session buffer is killed; they are not persisted
for closed sessions or across Emacs restarts.

Messages, tool activity and session errors are tracked from core events.
Thoughts and plans use a small notification adapter because core does not
expose separate public events for them; pending-restore accumulation is
excluded. User input, configuration updates and transcript separators do
not set unseen or update Activity. Activity means the time of the last
meaningful agent activity, rather than the last transcript write.
The commands `agent-shell-dashboard-acknowledge` and
`agent-shell-dashboard-mark-unread` use the dashboard row at point, or accept
a session buffer from Lisp. Neither operation proves that a reply was read.

This replaces the previous visibility-based automatic confirmation and `Done`
badge. Confirmation is now fully manual; the automatic acknowledgment option
and the earlier `A` binding are removed. The existing
`agent-shell-dashboard-badge-done` face name is retained for saved face
customizations, and styles the `Unread` badge.

## Tests

With `agent-shell` installed in your Emacs package directory, run the
transcript parsing, recent-session discovery, display, reminder and content
tracking, refresh scheduling, lifecycle, and resume tests with:

```sh
emacs --batch -Q \
  --eval '(progn (require (quote package)) (package-initialize))' \
  -L . -l test/agent-shell-dashboard-test.el -f ert-run-tests-batch-and-exit
```

For automatic redisplay-hook coverage, load the same test file in an
interactive Emacs and run `M-x ert` with
`agent-shell-dashboard-test-unread-survives-display` and
`agent-shell-dashboard-test-mark-unread-current-session`, as well as
`agent-shell-dashboard-test-hidden-check-and-ordinary-redisplay`. Batch mode
dispatches the installed window-state hook explicitly; interactive mode lets
redisplay invoke it after each display operation. Timer tests also exercise
completion during another session's stream and the periodic fallback.

## License

MIT — see [LICENSE](LICENSE).
