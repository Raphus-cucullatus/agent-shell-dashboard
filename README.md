# agent-shell-dashboard

A landing page for [`agent-shell`](https://github.com/xenodium/agent-shell) —
one read-only buffer that shows every agent session at a glance, in the spirit
of doom-dashboard.

<img width="771" height="928" alt="Screenshot 2026-07-10 at 09 21 14" src="https://github.com/user-attachments/assets/e824dabf-3b2b-4564-9478-244284d23aa0" />


## Sections

- **Needs you** — the triage queue: sessions awaiting a permission decision or
  finished-but-unreviewed, each with a **one-line summary of the agent's last
  reply** (see below) and a hint when it looks like it's asking you something.
- **Sessions** — every live session with a status badge (`● Done`, `⏳ Working`,
  `⚠ Waiting`, `✓ Ready`, `[WT]` worktree), directory, model, and last activity.
  Sessions and Needs you share aligned **Status**, **Title**, **Project**,
  **Model**, **Context**, **Thought**, and **Activity** columns. Context shows
  used tokens versus capacity; Activity shows time since the last output.
  Complete titles, project paths, and clipped values are available on hover.
  Needs you keeps decision hints and reply summaries beneath the Title column.
  Rows follow first-registration order, with killed sessions at the bottom.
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
  `YYYY-MM-DD HH:mm` format. Full titles and paths are available on hover;
  column widths adapt to the window. Columns use absolute display alignment
  with the dashboard's normal fonts; graphical displays also truncate fields
  by pixel width. Recency is ordered by transcript
  modification time. `RET` reopens one. Max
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
| `RET` | Open (live) / reopen (recent) session | `R` | Reopen a previous session |
| `o` | Open / reopen in another window and select it | `C-o` | Preview in another window; keep dashboard focus |
| `n` / `p` (also `TAB` / `S-TAB`) | Next / prev session row | `f` | Fork session at point |
| `c` | New session | `m` | Set model at point |
| `w` | New worktree session | `r` | Rename session at point |
| `a` | Conclusions report (async) | `K` | Kill session at point |
| `g` | Refresh | `X` | Close all |
| `q` / `?` | Quit / Help | | |

Every action delegates to a configurable `agent-shell-dashboard-*-function`, so
you can wire keys to your own commands without editing the package.

`o` and `C-o` reuse a window already showing the session, otherwise another
available window, splitting only when needed. `RET` keeps the existing display
policy. For Recent sessions, `C-o` restores without a deferred focus change.
Custom `agent-shell-dashboard-resume-recent-function` implementations must
accept an optional no-focus argument and return a live buffer without selecting
it when that argument is non-nil.

Move between session rows with `n` / `p` (or `TAB` / `S-TAB`), skipping headings,
excerpts, and the Quick actions menu. At the first or last row, point stays
in place. The current row — the target of
every "at point" action — is highlighted via `hl-line-mode`, with a slim `hbar`
cursor marking exact point. Customize `agent-shell-dashboard-cursor-type`
(any `cursor-type` value, or `nil` to hide the cursor and rely on the row
highlight alone).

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

`Done` means a session is ready and has output produced while both its shell
and viewport buffers were hidden. Displaying either buffer in any window on
a visible frame clears its unseen flag and immediately updates a visible
dashboard. This includes same-window opening, other-window opening,
previewing, ordinary Emacs buffer switching, and viewport viewing or editing;
focus is not required.
Content received while either buffer is visible also counts as seen.
Messages, tool activity and session errors are tracked from core events.
Thoughts and plans use a small notification adapter because core does not
expose separate public events for them; pending-restore accumulation is
excluded. User input, configuration updates and transcript separators do
not set unseen or update Activity. Activity means the time of the last
meaningful agent activity, rather than the last transcript write.
Visibility checks only inspect existing viewports and never create one.
Hiding a session does not make it unseen again unless it receives new output.
This is a visibility convention, not proof that the latest reply was read:
a window scrolled to older content still counts. Permission requests remain
in Needs you until the session is no longer blocked. Clearing an unseen
flag updates a visible dashboard even when event or periodic refreshing is
disabled.

## Tests

With `agent-shell` installed in your Emacs package directory, run the
transcript parsing, recent-session discovery, display, visibility and content
tracking, refresh scheduling, lifecycle, and resume tests with:

```sh
emacs --batch -Q \
  --eval '(progn (require (quote package)) (package-initialize))' \
  -L . -l test/agent-shell-dashboard-test.el -f ert-run-tests-batch-and-exit
```

For automatic redisplay-hook coverage, load the same test file in an
interactive Emacs and run `M-x ert` with
`agent-shell-dashboard-test-seen-after-display` and
`agent-shell-dashboard-test-hidden-check-and-ordinary-redisplay`. Batch mode
dispatches the installed window-state hook explicitly; interactive mode lets
redisplay invoke it after each display operation. Timer tests also exercise
completion during another session's stream and the periodic fallback.

## License

MIT — see [LICENSE](LICENSE).
