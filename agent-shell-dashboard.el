;;; agent-shell-dashboard.el --- A landing page for agent-shell -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Wanderson Ferreira

;; Author: Wanderson Ferreira
;; Maintainer: Wanderson Ferreira
;; URL: https://github.com/wandersoncferreira/agent-shell-dashboard
;; Version: 0.1.0
;; Package-Requires: ((emacs "28.1") (agent-shell "0.1"))
;; Keywords: convenience, tools

;; This file is not part of GNU Emacs.

;; Released under the MIT License; see the LICENSE file for details.

;;; Commentary:

;; A dashboard / landing page for `agent-shell', modelled after
;; doom-dashboard but focused on live agent sessions.  It surfaces, in a
;; single read-only buffer:
;;
;;   - a one-line heartbeat (session counts)
;;   - a kanban board: one column per status (Busy, Waiting, Done, Ready,
;;     Killed) holding a card for every live agent-shell buffer, with its
;;     working directory, model and relative activity time; cards that
;;     need you (permission requests + finished-but-unreviewed sessions)
;;     also show a short summary of the last message.  Cards move between
;;     columns by themselves as the agents' status changes.
;;   - "Quick actions": a keybinding menu
;;   - "Recent sessions": the latest previous (closed) agent-shell sessions,
;;     discovered from transcript files; RET on one resumes it
;;   - a stats footer line
;;
;; All state is read from `agent-shell' *core* only (`agent-shell-buffers',
;; `agent-shell-status', `agent-shell-get-model-name', the buffer's
;; `default-directory').  The "Done" (finished-but-unreviewed) distinction and
;; activity-recency come from this package's own lightweight tracker — there is
;; no dependency on `agent-shell-manager' or any personal configuration.
;;
;; Every action key delegates to a configurable command
;; (`agent-shell-dashboard-*-function'), defaulting to agent-shell core
;; commands.  Point them at your own commands to customise behaviour without
;; touching this file.  See the Customization section.
;;
;; Refresh: on-demand (`g'), a single idle timer, and a debounced
;; event refresh driven by agent output.  No animation.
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
(require 'modus-themes nil t)

;; Optional: helm and `consult' preview the session under the cursor in the
;; picker.
(declare-function ns-badge "nsfns.m")
(declare-function helm "ext:helm-core")
(declare-function helm-make-source "ext:helm-source")
(declare-function consult--read "ext:consult")
(declare-function consult--buffer-preview "ext:consult")

;;;; Customization

(defgroup agent-shell-dashboard nil
  "A landing page for `agent-shell'."
  :group 'agent-shell
  :prefix "agent-shell-dashboard-")

(defcustom agent-shell-dashboard-buffer-name "*agent-shell-dashboard*"
  "Name of the dashboard buffer."
  :type 'string)

(defcustom agent-shell-dashboard-idle-refresh-seconds 30
  "Idle seconds after which a *visible* dashboard is refreshed.
Set to nil to disable idle refreshing (use `g'/`r' to refresh manually)."
  :type '(choice (const :tag "Disabled" nil) (integer :tag "Seconds")))

(defcustom agent-shell-dashboard-event-refresh t
  "When non-nil, refresh a visible dashboard shortly after agent activity.
Hooks `agent-shell' transcript/manager updates so status transitions
\(Working -> Done, a new Waiting permission) appear without waiting for the
idle timer.  Refreshes are debounced by
`agent-shell-dashboard-event-refresh-delay' so a burst of streaming output
collapses into a single refresh."
  :type 'boolean)

(defcustom agent-shell-dashboard-event-refresh-delay 0.4
  "Debounce delay, in seconds, for event-driven refreshes.
A burst of activity within this window triggers a single refresh once it
settles, so continuous streaming does not re-render on every chunk."
  :type 'number)

(defcustom agent-shell-dashboard-recent-sessions-count 4
  "Maximum number of recent (previous) agent-shell sessions to list.
Sessions are discovered from agent-shell transcript files under each
recent project's `.agent-shell/transcripts/' directory, newest first,
excluding sessions that are already open."
  :type 'integer)

(defcustom agent-shell-dashboard-recent-sessions-function
  #'agent-shell-dashboard--recent-sessions-default
  "Function returning recent resumable sessions, newest first.
Called with no arguments; must return a list of plists, each with
`:id' (session id string), `:cwd' (working directory), `:agent'
\(display name), `:opened' (a `float-time' for when the session was
started) and `:time' (a `float-time' for recency ordering).  An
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
falls back to the plist's `:name', then the working-directory name."
  :type '(choice function (const :tag "Unset" nil)))

(defcustom agent-shell-dashboard-resume-recent-function
  #'agent-shell-dashboard--resume-recent-default
  "Function invoked to reopen a recent session chosen with RET.
Called with one argument: the session plist (see
`agent-shell-dashboard-recent-sessions-function').  The default binds
`default-directory' to the session's `:cwd' and calls the core
`agent-shell-resume-session' with its `:id'."
  :type 'function)

(defcustom agent-shell-dashboard-excerpt-width 90
  "Maximum width of the raw last-message excerpt, before a card wraps it."
  :type 'integer)

(defcustom agent-shell-dashboard-path-width 30
  "Column width for the working-directory path in the Recent sessions table."
  :type 'integer)

(defcustom agent-shell-dashboard-columns '(working waiting done ready killed)
  "Board columns, left to right, as a list of session categories.
Each of `working' (Busy), `waiting' (awaiting a permission decision),
`done' (finished, not yet looked at), `ready' (finished and seen) and
`killed' (dead process) gets a column of session cards.  The `killed'
column only appears while it has cards.  Sessions in a category left
out of the list are shown in the `ready' column."
  :type '(repeat (choice (const working) (const waiting) (const done)
                         (const ready) (const killed))))

(defcustom agent-shell-dashboard-card-width nil
  "Width of a board column, in characters, or nil to fit the window.
When nil the columns share the dashboard window's width (between 22 and
44 characters each) and re-flow when the window is resized.  Either
way, a window too narrow for every column collapses the board: empty
columns are dropped and the rest wrap onto further rows, down to a
single stacked column."
  :type '(choice (const :tag "Fit the window" nil) (integer :tag "Characters")))

(defcustom agent-shell-dashboard-cursor-type 'hbar
  "`cursor-type' used in the dashboard buffer.
The card at point is always highlighted; this controls whether a cursor
is drawn on top of it as well.  Use nil to hide the cursor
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
  "Command invoked by `r' to rename the session on the row at point.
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

(defcustom agent-shell-dashboard-display-action nil
  "Display action used when `RET'/`o' opens a live session.
nil (the default) means use agent-shell's own
`agent-shell-display-action', so a session opened from the dashboard
shows up exactly where agent-shell would put it (by default, in place
of the dashboard).  Otherwise a `display-buffer' action.  A session
already visible in some window is selected there instead."
  :type '(choice (const :tag "Same as agent-shell" nil)
                 (cons (repeat function) alist)))

(defcustom agent-shell-dashboard-quit-on-open t
  "What `RET'/`o' does with the dashboard after opening a session.
t (the default) kills the dashboard buffer, so it no longer shows up in
buffer lists; the next `agent-shell-dashboard' renders a fresh one.
`bury' keeps the buffer (and its row position) but moves it to the end
of the buffer list.  Either way, a dashboard window left on screen
because the session opened in a different window is deleted.  nil
leaves the dashboard alone, e.g. to keep it as a persistent panel."
  :type '(choice (const :tag "Kill the dashboard buffer" t)
                 (const :tag "Bury the dashboard buffer" bury)
                 (const :tag "Leave the dashboard alone" nil)))

(defcustom agent-shell-dashboard-send-function #'agent-shell-send-dwim
  "Command invoked by `s' to send context to a session you pick.
Called interactively from the buffer you were last working in (see
`agent-shell-dashboard-context-directory'), so the default,
`agent-shell-send-dwim', picks up that buffer's region, error at point
or file as usual, but delivers it to the session chosen in the picker
rather than to the project's last-accessed shell."
  :type '(choice function (const :tag "Unconfigured" nil)))

(defcustom agent-shell-dashboard-session-picker 'auto
  "Interface `s' uses to pick the session to send context to.
`helm' and `consult' preview the session under the cursor as you move
through the list; `completing-read' is the plain minibuffer prompt.
`auto' takes helm when it is loaded, else consult when it is loaded,
else `completing-read'.  An interface that is not available falls back
to `completing-read'."
  :type '(choice (const :tag "Helm, else consult, else plain" auto)
                 (const :tag "Helm" helm)
                 (const :tag "Consult" consult)
                 (const :tag "Plain completing-read" completing-read)))

(defcustom agent-shell-dashboard-fork-session-function #'agent-shell-fork
  "Command invoked by `f' to fork the session on the row at point.
Called with the session buffer at point current, so core
`agent-shell-fork' (the default) forks that row's conversation into a
new shell, leaving the original intact.  The agent must advertise
session-fork support, else forking reports it is unavailable."
  :type '(choice function (const :tag "Unconfigured" nil)))

(defcustom agent-shell-dashboard-resume-session-function
  #'agent-shell-resume-session
  "Command invoked by `R' to reopen a previous (closed) session.
No session row is required — this reopens a session that has no live
buffer.  Defaults to core `agent-shell-resume-session', which prompts
for a session id; override with a command that presents a session
picker (e.g. one that starts a shell with the `prompt' strategy)."
  :type '(choice function (const :tag "Unconfigured" nil)))

(defcustom agent-shell-dashboard-context-modes
  '(dired-mode magit-mode vc-dir-mode agent-shell-mode
    eshell-mode shell-mode term-mode vterm-mode)
  "Major modes that, besides file-visiting buffers, mark where you are working.
`c' and `w' start the new session from the directory of the most
recently selected buffer that visits a file or derives from one of these
modes, instead of wherever the dashboard buffer happened to be created.
See `agent-shell-dashboard-context-directory'."
  :type '(repeat symbol))

(defcustom agent-shell-dashboard-new-session-directory-function
  #'agent-shell-dashboard-context-directory
  "Function returning the directory `c' and `w' start new sessions from.
Called with no arguments.  A nil function, or a nil return value, falls
back to the dashboard buffer's own `default-directory'.  agent-shell
still resolves the project root (or worktree root) from it as usual."
  :type '(choice function (const :tag "Dashboard's own directory" nil)))

;;;; Faces
;;
;; Every colored face carries a light-background variant so the dashboard
;; stays readable on the default Emacs theme (and any light theme); the
;; `t' fallback is tuned for dark backgrounds.  When a modus theme is
;; active the faces are instead recolored from the live palette (see the
;; theme layer at the bottom of this file).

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
  "Badge face for finished, unreviewed sessions (green).")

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
  "Badge face for finished, already-reviewed sessions.")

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

(defface agent-shell-dashboard-card
  '((((background light)) :background "#ececf0")
    (t :background "#262a33"))
  "Face for the body of a session card on the board.")

(defface agent-shell-dashboard-card-selected
  '((((background light)) :background "#cdd6ec")
    (t :background "#3b4358"))
  "Face for the card (or recent-session row) at point.")

;;;; Data layer — read agent-shell state
;;
;; Everything here uses `agent-shell' *core* public API only:
;;   - `agent-shell-buffers'      — the live shells
;;   - `agent-shell-status'       — `busy' / `blocked' / `ready'
;;   - `agent-shell-get-model-name' — model display name from state
;;   - the buffer's `default-directory' — its working directory
;; No dependency on `agent-shell-manager' or any personal config.  The
;; "Done" (finished-but-unreviewed) distinction is provided by this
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

(defun agent-shell-dashboard--model (buffer)
  "Return BUFFER's slim model cell: \"Model [used/ctx] Thought\".
Context is the tokens used vs the session's context window; Thought is
the reasoning level (omitted when unavailable).  Falls back to \"—\"."
  (or (ignore-errors
        (with-current-buffer buffer
          (let* ((state (agent-shell--state))
                 (name (agent-shell-dashboard--slim-model-name
                        (agent-shell-get-model-name state)))
                 (usage (map-elt state :usage))
                 (used (map-elt usage :context-used))
                 (size (map-elt usage :context-size))
                 (ctx (when (and used size (> size 0) (> used 0))
                        (format " [%s/%s]"
                                (agent-shell-dashboard--humanize-tokens used)
                                (agent-shell-dashboard--humanize-tokens size))))
                 (thought (agent-shell-get-thought-level-name state))
                 (thl (when (and thought (not (string-empty-p thought)))
                        (concat " " thought))))
            (concat name (or ctx "") (or thl "")))))
      "—"))

;; --- unseen / activity tracker (in-package; installed in the hooks section) ---

(defvar agent-shell-dashboard--activity (make-hash-table :test 'eq)
  "Hash of agent-shell buffer -> `float-time' of its last agent output.")

(defvar agent-shell-dashboard--unseen (make-hash-table :test 'eq)
  "Hash of agent-shell buffers with agent output the user has not yet seen.")

(defun agent-shell-dashboard--activity-of (buffer)
  "Return BUFFER's last-activity `float-time', or 0 when unknown."
  (gethash buffer agent-shell-dashboard--activity 0))

(defun agent-shell-dashboard--unseen-p (buffer)
  "Return non-nil when BUFFER finished with output the user has not seen."
  (gethash buffer agent-shell-dashboard--unseen))

(defun agent-shell-dashboard--mark-seen (buffer)
  "Clear BUFFER's unseen flag."
  (remhash buffer agent-shell-dashboard--unseen))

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
One of `waiting', `working', `done' (finished, unseen), `ready'
\(finished, seen), `killed', or `other'."
  (cond
   ((not (buffer-live-p buffer)) 'killed)
   ;; A killed session keeps a live buffer but a dead process, so this must
   ;; run before `agent-shell-status' (which would still report `ready').
   ((ignore-errors (agent-shell-dashboard--killed-p buffer)) 'killed)
   (t (pcase (ignore-errors (agent-shell-status :shell-buffer buffer))
        ('busy 'working)
        ('blocked 'waiting)
        ('ready (if (agent-shell-dashboard--unseen-p buffer) 'done 'ready))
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
;; placeholder, then refreshes the dashboard when the summary lands.  When the
;; summarizer program is not installed, it degrades to the plain tail excerpt,
;; so the default is safe with zero configuration.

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

(defvar agent-shell-dashboard--summary-inflight
  (make-hash-table :test 'eq :weakness 'key)
  "Agent-shell BUFFER -> MSG-HASH of an in-flight summary job (dedup guard).")

(defun agent-shell-dashboard--summary-placeholder (message)
  "Return a head-of-MESSAGE placeholder shown while a summary is pending."
  (let* ((clean (replace-regexp-in-string "[ \t\n]+" " " (string-trim message)))
         (head (if (> (length clean) 60) (concat (substring clean 0 60) "…") clean)))
    (concat "summarizing… " head)))

(defun agent-shell-dashboard--summary-line (output)
  "Return the summary in the summarizer's OUTPUT, or nil when there is none.
That is its last non-empty line that is not a CLI notice: a tool may
print warnings (such as a sign-in about to expire) before its answer."
  (car (last (seq-remove
              (lambda (line)
                (string-match-p "\\`[^[:alpha:]]*\\(warning\\|notice\\|error\\):"
                                (downcase line)))
              (mapcar #'string-trim (split-string output "\n" t "[ \t\r]+"))))))

(defun agent-shell-dashboard--run-summarizer (prompt callback)
  "Run `agent-shell-dashboard-summary-command' on PROMPT, asynchronously.
CALLBACK is called with the command's answer (see
`agent-shell-dashboard--summary-line'), or nil when it gave none.
Return non-nil when the command was started; CALLBACK is never called
otherwise."
  (condition-case _err
      ;; The CLI's own notices (e.g. a sign-in expiry warning) go to
      ;; stderr; keep them out of the answer.
      (let* ((errbuf (generate-new-buffer " *asd-summary-stderr*"))
             (proc (make-process
                    :name "agent-shell-dashboard-summary"
                    :buffer (generate-new-buffer " *asd-summary*")
                    :stderr errbuf
                    :command agent-shell-dashboard-summary-command
                    :connection-type 'pipe
                    :noquery t
                    :sentinel
                    (lambda (p _event)
                      (when (memq (process-status p) '(exit signal))
                        (let ((answer (agent-shell-dashboard--summary-line
                                       (with-current-buffer (process-buffer p)
                                         (buffer-string)))))
                          (kill-buffer (process-buffer p))
                          (when (buffer-live-p errbuf) (kill-buffer errbuf))
                          (funcall callback answer)))))))
        (when-let* ((errproc (get-buffer-process errbuf)))
          (set-process-query-on-exit-flag errproc nil))
        (process-send-string proc prompt)
        (process-send-eof proc)
        t)
    (error nil)))

(defun agent-shell-dashboard--summarize-async (buffer msg-hash text)
  "Summarize TEXT for BUFFER via `agent-shell-dashboard-summary-command'.
Stores (MSG-HASH . SUMMARY) in the cache and refreshes the dashboard on
success.  MSG-HASH tags the request so a result is cached under the
message it actually describes."
  (puthash buffer msg-hash agent-shell-dashboard--summary-inflight)
  (let* ((tail (let ((len (length text))
                     (n agent-shell-dashboard-summary-input-chars))
                 (if (> len n) (substring text (- len n)) text)))
         (prompt (format (concat "In AT MOST %d words, summarize what this "
                                 "agent message says or asks. Output only the "
                                 "summary — no quotes, no preamble, no trailing "
                                 "period.\n\n%s")
                         agent-shell-dashboard-summary-word-limit tail)))
    (unless (agent-shell-dashboard--run-summarizer
             prompt
             (lambda (summary)
               (when (buffer-live-p buffer)
                 (remhash buffer agent-shell-dashboard--summary-inflight)
                 (when summary
                   (puthash buffer (cons msg-hash summary)
                            agent-shell-dashboard--summary-cache)
                   (agent-shell-dashboard-refresh)))))
      ;; make-process (or the pipe) failed — don't leave the guard stuck.
      (remhash buffer agent-shell-dashboard--summary-inflight))))

(defun agent-shell-dashboard-excerpt-summary (buffer message)
  "Default sub-line: a cached <=N-word summary of MESSAGE for BUFFER.
On a cache miss for the current MESSAGE, launch one async summarizer job
and return a placeholder; the dashboard refreshes when it lands.
Re-summarizes only when MESSAGE changes.  Falls back to the tail excerpt
when `agent-shell-dashboard-summary-command's program is unavailable."
  (when (and message (not (string-empty-p (string-trim message))))
    (if (not (executable-find (car agent-shell-dashboard-summary-command)))
        (agent-shell-dashboard--excerpt message)
      (let ((hash (sxhash-equal message))
            (cached (gethash buffer agent-shell-dashboard--summary-cache)))
        (if (and cached (eql (car cached) hash))
            (cdr cached)
          (unless (eql (gethash buffer agent-shell-dashboard--summary-inflight) hash)
            (agent-shell-dashboard--summarize-async buffer hash message))
          (agent-shell-dashboard--summary-placeholder message))))))

(defcustom agent-shell-dashboard-excerpt-function
  #'agent-shell-dashboard-excerpt-summary
  "Function producing the summary shown on a card that needs you.
Called with (BUFFER MESSAGE): BUFFER is the agent-shell buffer and
MESSAGE its last agent message (a string, possibly nil).  Should return
a one-line string to display verbatim, or nil for no sub-line.

The default, `agent-shell-dashboard-excerpt-summary', shows a short
async, cached LLM summary of the last reply (falling back to the tail
when no summarizer CLI is present).  Set this to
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
             (out (get-buffer-create "*agent-shell-conclusions*")))
        (with-current-buffer out
          (special-mode)
          (let ((inhibit-read-only t))
            (erase-buffer)
            (insert (format "Analyzing %d session(s)…\n" (length buffers)))))
        (display-buffer out)
        (condition-case _err
            (let ((proc (make-process
                         :name "agent-shell-dashboard-conclusions"
                         :buffer (generate-new-buffer " *asd-conclusions*")
                         :command agent-shell-dashboard-summary-command
                         :connection-type 'pipe
                         :noquery t
                         :sentinel
                         (lambda (p _event)
                           (when (memq (process-status p) '(exit signal))
                             (let ((output (with-current-buffer (process-buffer p)
                                             (buffer-string))))
                               (kill-buffer (process-buffer p))
                               (when (buffer-live-p out)
                                 (if (string-empty-p (string-trim output))
                                     (with-current-buffer out
                                       (let ((inhibit-read-only t))
                                         (erase-buffer)
                                         (insert "No output from the summarizer CLI.\n")))
                                   (agent-shell-dashboard--conclusions-render
                                    indexed output out)))))))))
              (process-send-string proc prompt)
              (process-send-eof proc))
          (error
           (when (buffer-live-p out)
             (with-current-buffer out
               (let ((inhibit-read-only t))
                 (erase-buffer)
                 (insert "Failed to start the summarizer process.\n")))))))))))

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

(defvar-local agent-shell-dashboard--custom-name nil
  "The buffer name a session was given from the dashboard, or nil.
While the buffer still carries that name, it was chosen by hand, so it
is what titles the session's card.")

(defcustom agent-shell-dashboard-retitle-minutes 10
  "Minutes after which a session that moved on gets a fresh title, or nil.
An agent tends to title a session once, early on, so a long session
drifts away from its title.  With a number here, a session that has been
active since its title was last settled is given a new one, at most once
per that many minutes, written by `agent-shell-dashboard-summary-command'
from the tail of its transcript.  nil keeps the agent's title for good."
  :type '(choice (number :tag "Minutes") (const :tag "Never retitle" nil)))

(defcustom agent-shell-dashboard-retitle-input-chars 4000
  "Trailing characters of a session's transcript sent to title it."
  :type 'integer)

(defvar agent-shell-dashboard--retitles
  (make-hash-table :test 'eq :weakness 'key)
  "Agent-shell BUFFER -> (TIME . TITLE) of its last retitling.
TIME is when the title was settled (or the session first seen); TITLE is
nil until a first one is written.")

(defvar agent-shell-dashboard--retitle-inflight
  (make-hash-table :test 'eq :weakness 'key)
  "Agent-shell buffers with a retitling job in flight.")

(defun agent-shell-dashboard--retitle-async (buffer current)
  "Write a fresh title for BUFFER's session, whose title is now CURRENT.
Stores it in `agent-shell-dashboard--retitles' and refreshes the
dashboard when it lands."
  (let ((settle
         (lambda (title)
           (when (buffer-live-p buffer)
             (remhash buffer agent-shell-dashboard--retitle-inflight)
             ;; No answer: keep the title, and wait a full interval again.
             (puthash buffer
                      (cons (float-time)
                            (or (and title
                                     (string-trim title "[ \t\"'`*#]+"
                                                  "[ \t\"'`*.]+"))
                                (cdr (gethash buffer
                                              agent-shell-dashboard--retitles))))
                      agent-shell-dashboard--retitles)
             (when title (agent-shell-dashboard-refresh)))))
        (tail (ignore-errors
                (agent-shell-dashboard--transcript-tail
                 buffer agent-shell-dashboard-retitle-input-chars))))
    (puthash buffer t agent-shell-dashboard--retitle-inflight)
    (unless (and tail
                 (not (string-empty-p tail))
                 (agent-shell-dashboard--run-summarizer
                  (format (concat "Below is the latest part of a coding-agent "
                                  "session. Give a title of AT MOST 6 words for "
                                  "what the session is working on now. Its "
                                  "current title is \"%s\": repeat that exactly "
                                  "if it still fits. Output only the title — no "
                                  "quotes, no preamble, no trailing period."
                                  "\n\n%s")
                          (or current "") tail)
                  settle))
      (funcall settle nil))))

(defun agent-shell-dashboard--retitle (buffer current)
  "Return the title last written for BUFFER's session, or nil.
CURRENT is the title it would otherwise show.  Starts a retitling job
when one is due (see `agent-shell-dashboard-retitle-minutes')."
  (when (and agent-shell-dashboard-retitle-minutes
             (executable-find (car agent-shell-dashboard-summary-command)))
    (let ((entry (gethash buffer agent-shell-dashboard--retitles))
          (now (float-time)))
      (cond
       ;; First sight: the agent's own title is fresh enough for now.
       ((null entry)
        (puthash buffer (list now) agent-shell-dashboard--retitles))
       ((and (not (gethash buffer agent-shell-dashboard--retitle-inflight))
             (> (- now (car entry))
                (* 60 agent-shell-dashboard-retitle-minutes))
             (> (agent-shell-dashboard--activity-of buffer) (car entry)))
        (agent-shell-dashboard--retitle-async buffer (or (cdr entry) current))))
      (cdr entry))))

(defun agent-shell-dashboard--session-title (buffer)
  "Return the title of BUFFER's session on one line, or nil.
That is the one last written for it by the dashboard (see
`agent-shell-dashboard-retitle-minutes'), else agent-shell's."
  (let ((title (agent-shell-dashboard--agent-title buffer)))
    (or (agent-shell-dashboard--retitle buffer title) title)))

(defun agent-shell-dashboard--agent-title (buffer)
  "Return agent-shell's title for BUFFER's session on one line, or nil.
That is the title the agent reports, or else the session's first prompt."
  (when-let* ((title (ignore-errors
                       (map-nested-elt
                        (buffer-local-value 'agent-shell--state buffer)
                        '(:session :title))))
              ((stringp title))
              (title (string-trim
                      (replace-regexp-in-string "[ \t\n\r]+" " " title)))
              ((not (string-empty-p title))))
    title))

(defun agent-shell-dashboard-title-default (buffer)
  "Return the title of the session in BUFFER, for its card.
A name given with `agent-shell-dashboard-rename-at-point' wins; failing
that the session's own title (see `agent-shell-dashboard--session-title'),
which tells apart sessions whose buffers are all named after the same
agent and project; failing that the buffer name."
  (or (and (not (equal (buffer-local-value 'agent-shell-dashboard--custom-name
                                           buffer)
                       (buffer-name buffer)))
           (agent-shell-dashboard--session-title buffer))
      (agent-shell-dashboard--clean-name buffer)))

(defcustom agent-shell-dashboard-title-function
  #'agent-shell-dashboard-title-default
  "Function returning the title shown on a session's card.
Called with the session's agent-shell buffer; should return a string,
which the card wraps over at most `agent-shell-dashboard-title-lines'
lines.  Set it to `agent-shell-dashboard--clean-name' for plain buffer
names.  It runs during render on every refresh, so keep it cheap."
  :type 'function)

(defcustom agent-shell-dashboard-title-lines 2
  "Maximum number of lines a card's title may take."
  :type 'integer)

(defun agent-shell-dashboard--title (buffer)
  "Return the title to show for the session in BUFFER."
  (let ((title (ignore-errors
                 (funcall agent-shell-dashboard-title-function buffer))))
    (if (and (stringp title) (not (string-empty-p title)))
        title
      (agent-shell-dashboard--clean-name buffer))))

(defun agent-shell-dashboard--truncate-left (str width)
  "Truncate STR to WIDTH, keeping the tail and prefixing \"…\" when cut."
  (if (<= (length str) width)
      (concat str (make-string (- width (length str)) ?\s))
    (concat "…" (substring str (- (length str) (1- width))))))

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
(defconst agent-shell-dashboard--col-model 70 "Column where the model field starts.")
(defconst agent-shell-dashboard--col-time 100 "Column where the time field starts.")

(defun agent-shell-dashboard--align-to (col)
  "Return a space whose display stretches point to COL (char units)."
  (propertize " " 'display `(space :align-to ,col)))

;;;; Kanban board
;;
;; Live sessions are laid out as cards in one column per status.  A session's
;; status comes from agent-shell, so cards move between columns on their own
;; as agents work, block and finish.  Columns are pinned with `:align-to'
;; stretch spaces (like the tables), so they line up under any font.

(defconst agent-shell-dashboard--categories
  ;; All glyphs are single-width, text-presentation symbols (no emoji).
  '((working "◆" "Busy"    agent-shell-dashboard-badge-working)
    (waiting "▲" "Waiting" agent-shell-dashboard-badge-waiting)
    (done    "●" "Done"    agent-shell-dashboard-badge-done)
    (ready   "✓" "Ready"   agent-shell-dashboard-badge-ready)
    (killed  "✗" "Killed"  agent-shell-dashboard-badge-killed))
  "Alist of session category -> (GLYPH LABEL FACE).")

(defconst agent-shell-dashboard--column-gap 2
  "Blank columns between two board columns.")

(defvar-local agent-shell-dashboard--board nil
  "The board as last rendered: a list of (CATEGORY . BUFFERS) columns.")

(defvar-local agent-shell-dashboard--card-regions nil
  "Hash of session buffer -> list of (BEG . END) for its card, top line first.")

(defvar-local agent-shell-dashboard--per-row 1
  "Number of board columns side by side in one band, as last rendered.
Fewer than the board has columns when it is collapsed to fit the window.")

(defvar-local agent-shell-dashboard--rendered-width nil
  "Window body width the board was last laid out for.")

(defvar-local agent-shell-dashboard--last-column 0
  "Index of the board column point was last in.")

(defvar-local agent-shell-dashboard--selection-overlays nil
  "Overlays highlighting the card or row at point.")

(defun agent-shell-dashboard--category-spec (category)
  "Return (GLYPH LABEL FACE) for CATEGORY."
  (or (cdr (assq category agent-shell-dashboard--categories))
      '("•" "…" agent-shell-dashboard-dim)))

(defun agent-shell-dashboard--clip (str width)
  "Truncate STR to WIDTH with a trailing ellipsis; never pads."
  (if (> (length str) width)
      (concat (substring str 0 (max 0 (1- width))) "…")
    str))

(defun agent-shell-dashboard--wrap (text width max-lines)
  "Split TEXT into at most MAX-LINES lines of about WIDTH characters.
Words that do not fit pile up on the last line, for the caller to clip."
  (let ((lines '())
        (cur ""))
    (dolist (word (split-string (or text "") "[ \t\n]+" t))
      (cond
       ((string-empty-p cur) (setq cur word))
       ((or (<= (+ (length cur) 1 (length word)) width)
            (= (length lines) (1- max-lines)))
        (setq cur (concat cur " " word)))
       (t (push cur lines)
          (setq cur word))))
    (unless (string-empty-p cur) (push cur lines))
    (nreverse lines)))

(defun agent-shell-dashboard--board-columns (buffers)
  "Group BUFFERS into board columns: a list of (CATEGORY . BUFFERS).
Columns follow `agent-shell-dashboard-columns'; cards keep the order of
BUFFERS.  A session whose category has no column lands in the `ready'
column (or the last one).  The `killed' column is dropped while empty."
  (let ((cols (mapcar #'list (or agent-shell-dashboard-columns
                                 '(working waiting done ready killed)))))
    (dolist (b buffers)
      (let ((cell (or (assq (agent-shell-dashboard--category b) cols)
                      (assq 'ready cols)
                      (car (last cols)))))
        (setcdr cell (cons b (cdr cell)))))
    (dolist (col cols)
      (setcdr col (nreverse (cdr col))))
    (seq-remove (lambda (col) (and (eq (car col) 'killed) (null (cdr col))))
                cols)))

(defun agent-shell-dashboard--window-width ()
  "Return the width, in characters, of the window the board is laid out for.
Counted in the dashboard's own character size, so a scaled font (see
`text-scale-adjust') gets a board that still fits."
  (if-let* ((win (get-buffer-window (current-buffer) 'visible)))
      (window-max-chars-per-line win)
    (window-body-width (selected-window))))

(defun agent-shell-dashboard--layout (board)
  "Fit BOARD to the dashboard's window; return (COLUMNS PER-ROW WIDTH).
Normally every column sits side by side, sharing the window's width.
When the window is too narrow for that the board collapses: empty
columns are dropped and the remaining COLUMNS wrap, PER-ROW to a band,
down to a single stacked column in a very narrow window.  WIDTH is the
card width: `agent-shell-dashboard-card-width' when set, else the widest
that fits PER-ROW columns, within sane bounds."
  (let* ((gap agent-shell-dashboard--column-gap)
         (avail (- (agent-shell-dashboard--window-width) 2))
         (min-width (or agent-shell-dashboard-card-width 22))
         (fit (max 1 (/ (+ avail gap) (+ min-width gap))))
         (columns (if (< fit (length board))
                      (or (seq-filter #'cdr board) board)
                    board))
         (per-row (max 1 (min fit (length columns)))))
    (list columns
          per-row
          (or agent-shell-dashboard-card-width
              (max 12 (min 44 (/ (- avail (* gap (1- per-row))) per-row)))))))

(defun agent-shell-dashboard--card-line (text face accent buffer end-col width)
  "Return one line of BUFFER's card: TEXT in FACE behind an ACCENT edge.
The line is WIDTH columns wide and stretches to END-COL."
  (propertize
   (concat
    (propertize "▌" 'face (list (if accent (list :foreground accent) 'default)
                                'agent-shell-dashboard-card))
    (propertize (concat " " (agent-shell-dashboard--clip text (- width 3)))
                'face (list face 'agent-shell-dashboard-card))
    (propertize " " 'face 'agent-shell-dashboard-card
                'display `(space :align-to ,end-col)))
   ;; Every line of the card carries its buffer so RET/K/m/... act on it.
   'agent-shell-dashboard-buffer buffer))

(defun agent-shell-dashboard--card-lines (buffer column-category end-col width)
  "Return the propertized lines of BUFFER's card.
The card sits in the COLUMN-CATEGORY column, is WIDTH columns wide and
ends at END-COL.  Title, directory, model and activity time; a card that
needs you (waiting or done) adds what it is asking and a summary of the
agent's last reply."
  (let* ((cat (agent-shell-dashboard--category buffer))
         (spec (agent-shell-dashboard--category-spec cat))
         (accent (face-foreground (nth 2 spec) nil t))
         (inner (- width 3))
         (cwd (agent-shell-dashboard--cwd buffer))
         (needy (memq cat '(waiting done)))
         (msg (and needy (agent-shell-dashboard--last-agent-message buffer)))
         (hint (and needy
                    (or (agent-shell-dashboard--decision-hint msg)
                        (and (eq cat 'waiting) "permission request"))))
         (excerpt (and needy
                       (ignore-errors
                         (funcall agent-shell-dashboard-excerpt-function
                                  buffer msg))))
         (status (concat
                  ;; Only worth saying when the column does not already.
                  (unless (eq cat column-category)
                    (format "%s %s · " (nth 0 spec) (nth 1 spec)))
                  (agent-shell-dashboard--relative-time
                   (agent-shell-dashboard--activity-of buffer))
                  (when (agent-shell-dashboard--linked-worktree-p cwd)
                    " · worktree"))))
    (mapcar
     (lambda (line)
       (agent-shell-dashboard--card-line (car line) (cdr line)
                                         accent buffer end-col width))
     (append
      (mapcar (lambda (l) (cons l 'bold))
              (agent-shell-dashboard--wrap
               (agent-shell-dashboard--title buffer) inner
               (max 1 agent-shell-dashboard-title-lines)))
      (list (cons (string-trim-right
                   (agent-shell-dashboard--truncate-left
                    (abbreviate-file-name cwd) inner))
                  'agent-shell-dashboard-dim)
            (cons (agent-shell-dashboard--model buffer)
                  'agent-shell-dashboard-model)
            (cons status 'agent-shell-dashboard-dim))
      (when hint
        (list (cons (concat "↳ " hint) 'agent-shell-dashboard-attention)))
      (mapcar (lambda (l) (cons l 'agent-shell-dashboard-quote))
              (agent-shell-dashboard--wrap excerpt inner 2))))))

(defun agent-shell-dashboard--column-header (category count end-col)
  "Return the header band for the CATEGORY column holding COUNT cards.
The band stretches to END-COL."
  (let ((spec (agent-shell-dashboard--category-spec category)))
    ;; One face run over label and stretch, so the box is drawn unbroken.
    (propertize
     (concat (format " %s %s  %d" (nth 0 spec) (nth 1 spec) count)
             (propertize " " 'display `(space :align-to ,end-col)))
     'face (list (nth 2 spec)
                 (if agent-shell-dashboard-badge-family
                     (list :family agent-shell-dashboard-badge-family)
                   'fixed-pitch)))))

(defun agent-shell-dashboard--column-lines (column start-col width)
  "Return COLUMN's lines, top to bottom: header, then its cards.
COLUMN is (CATEGORY . BUFFERS), drawn WIDTH columns wide from START-COL.
A nil element is a blank line."
  (let ((end-col (+ start-col width))
        (lines '()))
    (push (agent-shell-dashboard--column-header
           (car column) (length (cdr column)) end-col)
          lines)
    (push nil lines)
    (if (null (cdr column))
        (push (propertize "  —" 'face 'agent-shell-dashboard-dim) lines)
      (dolist (b (cdr column))
        (dolist (line (agent-shell-dashboard--card-lines
                       b (car column) end-col width))
          (push line lines))
        (push nil lines))
      (pop lines))
    (nreverse lines)))

(defun agent-shell-dashboard--insert-board (buffers)
  "Insert the kanban board for BUFFERS, one column per status."
  (pcase-let* ((`(,board ,per-row ,width)
                (agent-shell-dashboard--layout
                 (agent-shell-dashboard--board-columns buffers)))
               (step (+ width agent-shell-dashboard--column-gap))
               (regions (make-hash-table :test 'eq)))
    (setq agent-shell-dashboard--board board
          agent-shell-dashboard--per-row per-row
          agent-shell-dashboard--rendered-width
          (agent-shell-dashboard--window-width)
          agent-shell-dashboard--card-regions regions)
    ;; One band of PER-ROW columns after another; a board that fits its
    ;; window is a single band.
    (dolist (band (seq-partition board per-row))
      (let ((columns (seq-map-indexed
                      (lambda (col i)
                        (agent-shell-dashboard--column-lines
                         col (1+ (* i step)) width))
                      band)))
        (insert "\n")
        (dotimes (row (apply #'max 0 (mapcar #'length columns)))
          (seq-do-indexed
           (lambda (lines i)
             (when-let* ((segment (nth row lines)))
               (insert (agent-shell-dashboard--align-to (1+ (* i step))))
               (let ((start (point)))
                 (insert segment)
                 (when-let* ((b (get-text-property
                                 start 'agent-shell-dashboard-buffer)))
                   (push (cons start (point)) (gethash b regions))))))
           columns)
          (insert "\n"))))
    ;; Regions were pushed bottom line first.
    (maphash (lambda (b rs) (puthash b (nreverse rs) regions)) regions)
    (unless buffers
      (agent-shell-dashboard--insert
       "\n  No agent-shell sessions. Press c to start one.\n"
       'face 'agent-shell-dashboard-dim))))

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
  (let ((specs '(("c" . "New session")
                 ("w" . "New worktree session")
                 ("s" . "Send context to session")
                 ("R" . "Reopen a previous session")
                 ("f" . "Fork session at point")
                 ("a" . "Conclusions report")
                 ("m" . "Set model")
                 ("r" . "Rename session at point")
                 ("K" . "Kill session at point")
                 ("X" . "Close all"))))
    (while specs
      (agent-shell-dashboard--insert-action (pop specs))
      (when specs (agent-shell-dashboard--insert-action (pop specs)))
      (insert "\n"))))

;;;; Recent sessions — previous (closed) sessions, resumable via RET
;;
;; Sourced from agent-shell's own transcript files
;; (`<project>/.agent-shell/transcripts/*.md'), whose header records the
;; resumable Session ID, the Working Directory and the agent.  We scan the
;; transcript dirs of recent projects (projectile when available, plus the
;; working directories of live sessions), take the most-recently-modified
;; files, parse only their headers, drop sessions already open, and keep the
;; newest N.  No dependency on any particular agent's on-disk session store.

(defun agent-shell-dashboard--transcript-dirs ()
  "Return existing `.agent-shell/transcripts' directories to scan.
Drawn from recent projectile projects (when available), the working
directories of live sessions, and `default-directory' — deduplicated."
  (let ((roots '()))
    (when (fboundp 'projectile-relevant-known-projects)
      (setq roots (append roots
                          (ignore-errors (projectile-relevant-known-projects)))))
    (dolist (b (agent-shell-dashboard--buffers))
      (push (agent-shell-dashboard--cwd b) roots))
    (push default-directory roots)
    (thread-last
      roots
      (delq nil)
      (mapcar (lambda (r) (expand-file-name ".agent-shell/transcripts/" r)))
      (seq-filter #'file-directory-p)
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

(defun agent-shell-dashboard--header-field (name)
  "Return the value of a `**NAME:** value' header line in the current buffer."
  (save-excursion
    (goto-char (point-min))
    (when (re-search-forward
           (format "^\\*\\*%s:\\*\\* +\\(.+\\)$" (regexp-quote name)) nil t)
      (string-trim (match-string 1)))))

(defun agent-shell-dashboard--parse-time (s)
  "Parse header timestamp S (e.g. \"2026-07-09 22:38:46\") to `float-time', or nil."
  (when (and s (not (string-empty-p s)))
    (ignore-errors (float-time (date-to-time s)))))

(defun agent-shell-dashboard--parse-transcript (file)
  "Parse FILE's transcript header into a session plist, or nil.
Reads only the header region (not the whole transcript).  `:opened' is
when the session was started (from the header); `:name' is left nil here
and resolved for display via `agent-shell-dashboard-session-name-function'."
  (with-temp-buffer
    (insert-file-contents file nil 0 8192)
    (let ((id (agent-shell-dashboard--header-field "Session ID"))
          (cwd (agent-shell-dashboard--header-field "Working Directory"))
          (agent (agent-shell-dashboard--header-field "Agent"))
          (started (agent-shell-dashboard--header-field "Started")))
      (when (and id (not (string-empty-p id)))
        (list :id id
              :cwd (or cwd default-directory)
              :agent (or agent "Agent")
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

(defun agent-shell-dashboard--resume-recent-default (session)
  "Reopen SESSION by resuming its id in its working directory.
Binds `default-directory' to SESSION's `:cwd' and calls the core
`agent-shell-resume-session'."
  (let ((default-directory (or (plist-get session :cwd) default-directory))
        (id (plist-get session :id)))
    (unless id (user-error "Session has no id to resume"))
    (agent-shell-resume-session id)))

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

(defun agent-shell-dashboard--insert-recent-session-row (session)
  "Insert one Recent-sessions row for SESSION plist, propertized for RET.
Columns: buffer name, working directory, and when the session was opened."
  (let* ((name (agent-shell-dashboard--fit
                (agent-shell-dashboard--session-label session) 34))
         (cwd (agent-shell-dashboard--truncate-left
               (abbreviate-file-name
                (directory-file-name (or (plist-get session :cwd) "")))
               agent-shell-dashboard-path-width))
         (time (agent-shell-dashboard--relative-time
                (or (plist-get session :opened) (plist-get session :time))))
         (start (point)))
    ;; Same absolute column stops as the session rows so both tables line up.
    (agent-shell-dashboard--insert "  ↻ " 'face 'agent-shell-dashboard-key)
    (agent-shell-dashboard--insert (agent-shell-dashboard--fit name 34) 'face 'default)
    (insert (agent-shell-dashboard--align-to agent-shell-dashboard--col-model))
    (agent-shell-dashboard--insert cwd 'face 'agent-shell-dashboard-dim)
    (insert (agent-shell-dashboard--align-to agent-shell-dashboard--col-time))
    (agent-shell-dashboard--insert time 'face 'agent-shell-dashboard-dim)
    (insert "\n")
    ;; Whole row carries its session plist so RET/o resumes it.
    (add-text-properties start (point)
                         (list 'agent-shell-dashboard-session session
                               'agent-shell-dashboard-section 'recent))))

(defun agent-shell-dashboard--insert-recent-sessions ()
  "Insert the Recent sessions section (previous, resumable sessions)."
  (when-let* ((sessions (ignore-errors
                          (funcall agent-shell-dashboard-recent-sessions-function))))
    (agent-shell-dashboard--insert-heading
     "Recent sessions" 'agent-shell-dashboard-heading-projects "— RET reopens")
    (dolist (s sessions)
      (agent-shell-dashboard--insert-recent-session-row s))))

(defun agent-shell-dashboard--counts (buffers)
  "Return an alist of category -> count for BUFFERS.
The accumulator is built with `list'/`cons' (not a quoted literal): a
quoted list is a shared constant, and the `setf' below mutates it in
place, so a literal would accumulate across every call and refresh."
  (let ((counts (list (cons 'done 0) (cons 'working 0) (cons 'waiting 0)
                      (cons 'ready 0) (cons 'killed 0) (cons 'other 0))))
    (dolist (b buffers counts)
      (let ((cat (agent-shell-dashboard--category b)))
        (setf (alist-get cat counts) (1+ (alist-get cat counts 0)))))))

(defun agent-shell-dashboard--insert-subtitle (buffers)
  "Insert the heartbeat line summarising BUFFERS."
  (let* ((counts (agent-shell-dashboard--counts buffers))
         (needy (+ (alist-get 'waiting counts 0) (alist-get 'done counts 0)))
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

(defun agent-shell-dashboard--insert-footer ()
  "Insert the key-hint footer line."
  (insert "\n")
  (agent-shell-dashboard--insert
   "  n / p next / prev card · ← ↓ ↑ → / h j k l move · RET open · ? help"
   'face 'agent-shell-dashboard-dim)
  (insert "\n"))

(defun agent-shell-dashboard--render ()
  "Render the whole dashboard into the current buffer.
Assumes the buffer is current and writable."
  (let ((buffers (agent-shell-dashboard--sorted-buffers)))
    ;; The board is a grid: a line that wraps, or a line-number gutter the
    ;; layout does not know about, breaks it.  Global modes switch these on
    ;; after the major mode has run, so they are undone here.
    (when (bound-and-true-p visual-line-mode) (visual-line-mode -1))
    (when (bound-and-true-p display-line-numbers-mode)
      (display-line-numbers-mode -1))
    (setq truncate-lines t
          word-wrap nil
          display-line-numbers nil)
    (erase-buffer)
    (insert "\n")
    (agent-shell-dashboard--insert-subtitle buffers)
    (agent-shell-dashboard--insert-board buffers)
    (agent-shell-dashboard--insert-actions)
    (agent-shell-dashboard--insert-recent-sessions)
    (agent-shell-dashboard--insert-footer)
    (goto-char (point-min))))

;;;; Refresh

(defun agent-shell-dashboard--get-buffer ()
  "Return the dashboard buffer if it exists and is live, else nil."
  (let ((buf (get-buffer agent-shell-dashboard-buffer-name)))
    (and (buffer-live-p buf) buf)))

(defun agent-shell-dashboard--goto-row-if (pred)
  "Put point on the first row line satisfying PRED; return point or nil.
PRED is called with the position of each line's start."
  (let (found)
    (goto-char (point-min))
    (while (and (not found) (not (eobp)))
      (if (funcall pred (line-beginning-position))
          (setq found (goto-char (line-beginning-position)))
        (forward-line 1)))
    found))

(defun agent-shell-dashboard--card-home (buffer)
  "Return the position of the top-left of session BUFFER's card, or nil."
  (and buffer agent-shell-dashboard--card-regions
       (car (car (gethash buffer agent-shell-dashboard--card-regions)))))

(defun agent-shell-dashboard--goto-buffer-card (buffer)
  "Put point on session BUFFER's card.  Return point, or nil if it has none.
Restores position by session identity, so it survives the card moving to
another column."
  (when-let* ((home (agent-shell-dashboard--card-home buffer)))
    (goto-char home)))

(defun agent-shell-dashboard--goto-recent-row (id)
  "Put point on the Recent-sessions row whose session id is ID."
  (when id
    (agent-shell-dashboard--goto-row-if
     (lambda (pos)
       (equal (plist-get (get-text-property pos 'agent-shell-dashboard-session)
                         :id)
              id)))))

(defun agent-shell-dashboard--point-snapshot (pos)
  "Return a restore snapshot for buffer position POS.
Records which item point is on — the live session whose card it is
\(buffer identity) or the recent session id — plus the line number as a
last resort."
  (let ((pos (min pos (point-max))))
    (list :buffer (get-text-property pos 'agent-shell-dashboard-buffer)
          :session-id (plist-get (get-text-property
                                  pos 'agent-shell-dashboard-session)
                                 :id)
          :line (line-number-at-pos pos))))

(defun agent-shell-dashboard--restore-point (snapshot)
  "Move point to SNAPSHOT's item and return point.
Point follows a session's card to whichever column it is now in.  Falls
back to the recent session id, then to the old line number."
  (or (agent-shell-dashboard--goto-buffer-card (plist-get snapshot :buffer))
      (agent-shell-dashboard--goto-recent-row (plist-get snapshot :session-id))
      (progn (goto-char (point-min))
             (forward-line (1- (plist-get snapshot :line)))
             (point))))

(defun agent-shell-dashboard--highlight ()
  "Highlight the card, or the recent-session row, at point.
A card spans several lines of one column, so `hl-line-mode' cannot mark
it; overlays over the card's own text do."
  (mapc #'delete-overlay agent-shell-dashboard--selection-overlays)
  (setq agent-shell-dashboard--selection-overlays nil)
  (let ((buffer (get-text-property (point) 'agent-shell-dashboard-buffer)))
    (dolist (region
             (cond
              (buffer (and agent-shell-dashboard--card-regions
                           (gethash buffer agent-shell-dashboard--card-regions)))
              ((get-text-property (point) 'agent-shell-dashboard-session)
               (list (cons (line-beginning-position)
                           (min (point-max) (1+ (line-end-position))))))))
      (let ((ov (make-overlay (car region) (cdr region))))
        (overlay-put ov 'face 'agent-shell-dashboard-card-selected)
        (push ov agent-shell-dashboard--selection-overlays)))))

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
             (buf-snap (agent-shell-dashboard--point-snapshot (point)))
             (win-snaps (mapcar (lambda (w)
                                  (cons w (agent-shell-dashboard--point-snapshot
                                           (window-point w))))
                                windows)))
        (agent-shell-dashboard--render)
        ;; Restore each window's point independently, then the buffer's own
        ;; point last (covers the no-window case and the selected window).
        (dolist (ws win-snaps)
          (set-window-point (car ws)
                            (agent-shell-dashboard--restore-point (cdr ws))))
        (goto-char (agent-shell-dashboard--restore-point buf-snap))
        ;; Timer-driven refreshes run outside the command loop, where
        ;; `erase-buffer' strands the selection overlays and no post-command
        ;; hook fires to fix them — re-highlight explicitly.
        (agent-shell-dashboard--highlight)))))

(defun agent-shell-dashboard--on-window-size-change (window)
  "Re-lay out the board when WINDOW's width changed."
  (let ((buf (window-buffer window)))
    (when (eq buf (agent-shell-dashboard--get-buffer))
      ;; Deferred: this hook runs during redisplay.
      (run-with-timer
       0 nil
       (lambda ()
         (when (buffer-live-p buf)
           (with-current-buffer buf
             (unless (eql agent-shell-dashboard--rendered-width
                          (agent-shell-dashboard--window-width))
               (agent-shell-dashboard-refresh)))))))))

(defun agent-shell-dashboard--maybe-refresh ()
  "Refresh the dashboard only when it is displayed in some window."
  (when-let* ((buf (agent-shell-dashboard--get-buffer)))
    (when (get-buffer-window buf 'visible)
      (agent-shell-dashboard-refresh))))

(defvar agent-shell-dashboard--idle-timer nil
  "The single idle timer used to refresh a visible dashboard.")

(defun agent-shell-dashboard--ensure-idle-timer ()
  "Start the idle refresh timer if configured and not already running."
  (when (and agent-shell-dashboard-idle-refresh-seconds
             (null agent-shell-dashboard--idle-timer))
    (setq agent-shell-dashboard--idle-timer
          (run-with-idle-timer agent-shell-dashboard-idle-refresh-seconds t
                               #'agent-shell-dashboard--maybe-refresh))))

(defun agent-shell-dashboard--cancel-idle-timer ()
  "Cancel the idle refresh timer."
  (when agent-shell-dashboard--idle-timer
    (cancel-timer agent-shell-dashboard--idle-timer)
    (setq agent-shell-dashboard--idle-timer nil)))

;;;; Mode-line indicator
;;
;; A badge in the mode line of every window counting the sessions that need
;; you, so you notice them without the dashboard open.

(defcustom agent-shell-dashboard-indicator-seconds 3
  "Seconds between updates of the mode-line indicator.
See `agent-shell-dashboard-indicator-mode'."
  :type 'number)

(defvar agent-shell-dashboard--indicator ""
  "The mode-line indicator, as last computed.")
(put 'agent-shell-dashboard--indicator 'risky-local-variable t)

(defvar agent-shell-dashboard--indicator-timer nil
  "Timer keeping `agent-shell-dashboard--indicator' current.")

(defvar agent-shell-dashboard--indicator-map
  (let ((map (make-sparse-keymap)))
    (define-key map [mode-line mouse-1] #'agent-shell-dashboard)
    map)
  "Keymap of the mode-line indicator: a click opens the dashboard.")

(defun agent-shell-dashboard--indicator-string ()
  "Return the mode-line indicator: counts of the sessions that need you.
Those waiting on a decision, then those that finished unseen; empty when
there are none."
  (let ((groups '()))
    (dolist (b (agent-shell-dashboard--buffers))
      (let ((cat (agent-shell-dashboard--category b)))
        (when (memq cat '(waiting done))
          (push b (alist-get cat groups)))))
    (if (null groups)
        ""
      (concat
       " "
       (mapconcat
        (lambda (cat)
          (let ((buffers (reverse (alist-get cat groups)))
                (spec (agent-shell-dashboard--category-spec cat)))
            (propertize
             (format "%s%d" (nth 0 spec) (length buffers))
             'face (list :foreground (face-foreground (nth 2 spec) nil t)
                         :weight 'bold)
             'mouse-face 'mode-line-highlight
             'local-map agent-shell-dashboard--indicator-map
             'help-echo (format "%s:\n%s\nmouse-1: open the dashboard"
                                (nth 1 spec)
                                (mapconcat
                                 (lambda (b)
                                   (concat "  " (agent-shell-dashboard--title b)))
                                 buffers "\n")))))
        (seq-filter (lambda (cat) (alist-get cat groups)) '(waiting done))
        " ")
       " "))))

(defcustom agent-shell-dashboard-indicator-dock-badge t
  "Whether the indicator also badges Emacs's icon on macOS.
When non-nil, `agent-shell-dashboard-indicator-mode' puts the number of
sessions that need you on the app icon, in the Dock and the application
switcher.  Needs an Emacs with `ns-badge'; ignored elsewhere."
  :type 'boolean)

(defcustom agent-shell-dashboard-indicator-mode-line t
  "Whether the indicator shows in the mode line.
See `agent-shell-dashboard-indicator-mode'."
  :type 'boolean)

(defvar agent-shell-dashboard--dock-badge nil
  "The app icon badge as last set by the indicator, or nil for none.")

(defun agent-shell-dashboard--set-dock-badge (badge)
  "Set the app icon badge to the string BADGE, or clear it when nil.
Does nothing when it is already that, or where there is no `ns-badge'."
  (when (and (fboundp 'ns-badge)
             (not (equal badge agent-shell-dashboard--dock-badge)))
    (setq agent-shell-dashboard--dock-badge badge)
    (ignore-errors (ns-badge badge))))

(defun agent-shell-dashboard--update-indicator ()
  "Recompute the indicator; redraw mode lines and the app badge on change."
  (let ((new (or (and agent-shell-dashboard-indicator-mode-line
                      (ignore-errors (agent-shell-dashboard--indicator-string)))
                 ""))
        (count (seq-count
                (lambda (b)
                  (memq (agent-shell-dashboard--category b) '(waiting done)))
                (agent-shell-dashboard--buffers))))
    (unless (equal-including-properties new agent-shell-dashboard--indicator)
      (setq agent-shell-dashboard--indicator new)
      (force-mode-line-update t))
    (agent-shell-dashboard--set-dock-badge
     (and agent-shell-dashboard-indicator-dock-badge
          (> count 0)
          (number-to-string count)))))

;;;###autoload
(define-minor-mode agent-shell-dashboard-indicator-mode
  "Show in the mode line how many agent-shell sessions need you.
A count of the sessions waiting on a decision (▲) and of those that
finished while you were not looking (●), in the colors of the board's
columns; nothing while there are none.  Hover for their titles, click
to open the dashboard.

On macOS their total is also put on Emacs's icon, in the Dock and the
application switcher (see `agent-shell-dashboard-indicator-dock-badge')."
  :global t
  (when agent-shell-dashboard--indicator-timer
    (cancel-timer agent-shell-dashboard--indicator-timer)
    (setq agent-shell-dashboard--indicator-timer nil))
  (setq global-mode-string
        (delq 'agent-shell-dashboard--indicator
              (or global-mode-string (list ""))))
  (if (not agent-shell-dashboard-indicator-mode)
      (progn (agent-shell-dashboard--set-dock-badge nil)
             (force-mode-line-update t))
    (setq global-mode-string
          (append global-mode-string '(agent-shell-dashboard--indicator)))
    (setq agent-shell-dashboard--indicator-timer
          (run-with-timer 0 agent-shell-dashboard-indicator-seconds
                          #'agent-shell-dashboard--update-indicator))))

;;;; Event-driven refresh (debounced)
;;
;; `agent-shell' calls `agent-shell--append-transcript' on every agent output
;; chunk and `agent-shell-manager-refresh' on status transitions.  We advise
;; both to schedule a debounced refresh, so a *visible* dashboard tracks live
;; activity without polling.  The debounce means a stream of chunks collapses
;; into one refresh once output settles (typically when the turn ends or a
;; permission request appears), avoiding per-token re-renders and flicker.

(defvar agent-shell-dashboard--debounce-timer nil
  "One-shot timer coalescing event-driven refreshes.")

(defun agent-shell-dashboard--schedule-refresh (&rest _)
  "Schedule a debounced dashboard refresh in response to agent activity.
No-op unless `agent-shell-dashboard-event-refresh' is enabled and a
dashboard buffer exists.  Accepts and ignores any advice arguments."
  (when (and agent-shell-dashboard-event-refresh
             (agent-shell-dashboard--get-buffer))
    (when (timerp agent-shell-dashboard--debounce-timer)
      (cancel-timer agent-shell-dashboard--debounce-timer))
    (setq agent-shell-dashboard--debounce-timer
          (run-with-timer agent-shell-dashboard-event-refresh-delay nil
                          #'agent-shell-dashboard--maybe-refresh))))

;; --- activity / unseen tracker ---
;; `agent-shell--append-transcript' is called with the shell buffer current on
;; every agent output chunk (the only activity signal agent-shell exposes).  We
;; stamp the buffer's activity time and, unless it is on screen in a frame that
;; has the focus, flag it unseen so a finished session the user has not looked
;; at shows as "Done".  Selecting the session's window, switching to it in the
;; selected window or coming back to Emacs with it selected marks it seen.

(defun agent-shell-dashboard--watched-p (buffer)
  "Return non-nil when BUFFER is on screen in a frame that has the focus."
  (seq-some (lambda (win) (frame-focus-state (window-frame win)))
            (get-buffer-window-list buffer nil 'visible)))

(defun agent-shell-dashboard--record-activity (&rest _)
  "Stamp the current agent-shell buffer's activity time; flag unseen if hidden."
  (let ((buf (current-buffer)))
    (when (buffer-live-p buf)
      (puthash buf (float-time) agent-shell-dashboard--activity)
      (unless (agent-shell-dashboard--watched-p buf)
        (puthash buf t agent-shell-dashboard--unseen)))))

(defun agent-shell-dashboard--track-seen (&optional frame-or-window)
  "Mark seen the agent-shell session in the selected window, if any.
That is the selected window of FRAME-OR-WINDOW's frame (default the
selected frame), and only while that frame has the focus."
  (let* ((frame (cond ((framep frame-or-window) frame-or-window)
                      ((windowp frame-or-window) (window-frame frame-or-window))
                      (t (selected-frame))))
         (buf (and (frame-live-p frame)
                   (frame-focus-state frame)
                   (window-buffer (frame-selected-window frame)))))
    (when (and buf
               (agent-shell-dashboard--unseen-p buf)
               (provided-mode-derived-p (buffer-local-value 'major-mode buf)
                                        'agent-shell-mode))
      (agent-shell-dashboard--mark-seen buf)
      (agent-shell-dashboard--schedule-refresh))))

(defun agent-shell-dashboard--forget-buffer ()
  "Drop the current buffer from the tracker hashes (on kill)."
  (agent-shell-dashboard--mark-seen (current-buffer))
  (remhash (current-buffer) agent-shell-dashboard--activity))

(defun agent-shell-dashboard--register-tracker ()
  "Register buffer-local kill cleanup for the current agent-shell buffer."
  (add-hook 'kill-buffer-hook #'agent-shell-dashboard--forget-buffer nil t))

(defun agent-shell-dashboard--install-hooks ()
  "Advise `agent-shell' activity functions and install the tracker.
Idempotent — `advice-add'/`add-hook' dedup by symbol, so re-evaluating this
file does not stack anything."
  (when (fboundp 'agent-shell--append-transcript)
    (advice-add 'agent-shell--append-transcript :after
                #'agent-shell-dashboard--record-activity)
    (advice-add 'agent-shell--append-transcript :after
                #'agent-shell-dashboard--schedule-refresh))
  ;; Optional: if the third-party manager is present, its refresh also marks
  ;; status transitions (e.g. a new permission prompt) worth reflecting.
  (when (fboundp 'agent-shell-manager-refresh)
    (advice-add 'agent-shell-manager-refresh :after
                #'agent-shell-dashboard--schedule-refresh))
  (add-hook 'window-selection-change-functions #'agent-shell-dashboard--track-seen)
  ;; Switching to a session in the selected window selects no new window.
  (add-hook 'window-buffer-change-functions #'agent-shell-dashboard--track-seen)
  (add-function :after after-focus-change-function
                #'agent-shell-dashboard--track-seen)
  (add-hook 'agent-shell-mode-hook #'agent-shell-dashboard--register-tracker))

;; agent-shell is a hard `require' at the top, so it is already loaded here;
;; the `with-eval-after-load' is belt-and-suspenders for lazy load orders.
(with-eval-after-load 'agent-shell
  (agent-shell-dashboard--install-hooks))
(agent-shell-dashboard--install-hooks)

;;;; Navigation & actions

(defun agent-shell-dashboard--buffer-at-point ()
  "Return the agent-shell buffer whose card is at point, or nil."
  (get-text-property (point) 'agent-shell-dashboard-buffer))

(defun agent-shell-dashboard--session-at-point ()
  "Return the recent-session plist described by the row at point, or nil."
  (get-text-property (point) 'agent-shell-dashboard-session))

(defun agent-shell-dashboard--card-position (buffer)
  "Return (COLUMN . ROW), the board indices of session BUFFER's card, or nil."
  (let ((ci 0) found)
    (dolist (col agent-shell-dashboard--board)
      (unless found
        (when-let* ((ri (seq-position (cdr col) buffer #'eq)))
          (setq found (cons ci ri))))
      (setq ci (1+ ci)))
    found))

(defun agent-shell-dashboard--goto-card (column row)
  "Put point on the card at ROW of board COLUMN; return point or nil.
ROW is clamped to the column's last card."
  (when-let* ((cards (cdr (nth column agent-shell-dashboard--board)))
              (home (agent-shell-dashboard--card-home
                     (nth (min row (1- (length cards))) cards))))
    (setq agent-shell-dashboard--last-column column)
    (goto-char home)))

(defun agent-shell-dashboard--goto-column (start dir row)
  "Put point on ROW of the nearest column with cards, DIR from START.
Wraps around the board.  Return point, or nil when the board is empty."
  (let ((n (length agent-shell-dashboard--board))
        (i start)
        (tries 0)
        found)
    (while (and (not found) (< tries n))
      (setq i (mod (+ i dir) n)
            tries (1+ tries)
            found (agent-shell-dashboard--goto-card i row)))
    found))

(defun agent-shell-dashboard--goto-recent (dir)
  "Put point on the nearest recent-session row in direction DIR (1 or -1).
Return point, or nil (leaving point alone) when there is none."
  (let (found)
    (save-excursion
      (while (and (not found) (zerop (forward-line dir)) (not (eobp)))
        (when (get-text-property (point) 'agent-shell-dashboard-session)
          (setq found (point)))))
    (when found (goto-char found))))

(defun agent-shell-dashboard--display (buffer)
  "Select BUFFER's window if visible, else display it and select it.
Uses `agent-shell-dashboard-display-action', falling back to
`agent-shell-display-action'.  A bare `pop-to-buffer' splits the frame
when the dashboard is the only window, which is what made sessions open
in a new side window."
  (if-let* ((win (get-buffer-window buffer)))
      (select-window win)
    (pop-to-buffer buffer
                   (or agent-shell-dashboard-display-action
                       (bound-and-true-p agent-shell-display-action)
                       '(display-buffer-same-window)))))

(defun agent-shell-dashboard-open ()
  "Open or reopen the session on the row at point.
A live-session row is switched to; a recent-session row is resumed via
`agent-shell-dashboard-resume-recent-function'."
  (interactive)
  (let ((buf (agent-shell-dashboard--buffer-at-point))
        (session (agent-shell-dashboard--session-at-point))
        (dash-win (selected-window))
        (dash-buf (current-buffer)))
    (cond
     (buf (if (buffer-live-p buf)
              (agent-shell-dashboard--display buf)
            (user-error "That session's buffer is gone — press g to refresh")))
     (session (funcall agent-shell-dashboard-resume-recent-function session))
     (t (user-error "Point is not on a session row")))
    (agent-shell-dashboard--dismiss dash-win dash-buf)))

(defun agent-shell-dashboard--dismiss (dash-win dash-buf)
  "Dismiss the dashboard DASH-BUF, shown in DASH-WIN, after leaving it.
Picking a session dismisses the dashboard, like a picker, as directed by
`agent-shell-dashboard-quit-on-open'.  Does nothing when the dashboard
is still what the selected window shows (nothing was displayed yet,
e.g. an asynchronous resume)."
  (when (and agent-shell-dashboard-quit-on-open
             (buffer-live-p dash-buf)
             (not (eq (window-buffer (selected-window)) dash-buf)))
    ;; The session opened in another window, leaving the dashboard on
    ;; screen.  Delete that window outright: `quit-window' only does so
    ;; for a window created for the dashboard, and otherwise leaves the
    ;; split in place showing whatever was there before (often the very
    ;; session just selected), which does not read as closing.
    (when (and (window-live-p dash-win)
               (eq (window-buffer dash-win) dash-buf))
      (if (eq (window-deletable-p dash-win) t)
          (delete-window dash-win)
        (quit-window nil dash-win)))
    (if (eq agent-shell-dashboard-quit-on-open 'bury)
        (bury-buffer dash-buf)
      (kill-buffer dash-buf))))

(defun agent-shell-dashboard--goto-first-row ()
  "Move point to the first card, else the first recent-session row."
  (or (agent-shell-dashboard--goto-column -1 1 0)
      (progn (goto-char (point-min))
             (agent-shell-dashboard--goto-recent 1))))

(defun agent-shell-dashboard-next-row ()
  "Move down: to the next card in this column, then the recent sessions."
  (interactive)
  (let ((pos (agent-shell-dashboard--card-position
              (agent-shell-dashboard--buffer-at-point))))
    (cond
     ((and pos
           (< (1+ (cdr pos))
              (length (cdr (nth (car pos) agent-shell-dashboard--board)))))
      (agent-shell-dashboard--goto-card (car pos) (1+ (cdr pos))))
     ;; A collapsed board wraps: carry on into the column underneath.
     ((and pos (agent-shell-dashboard--goto-card
                (+ (car pos) agent-shell-dashboard--per-row) 0)))
     ((or pos (agent-shell-dashboard--session-at-point))
      (or (agent-shell-dashboard--goto-recent 1)
          (message "No more sessions")))
     (t (agent-shell-dashboard--goto-first-row)))))

(defun agent-shell-dashboard-prev-row ()
  "Move up: to the previous card in this column, or back onto the board."
  (interactive)
  (let ((pos (agent-shell-dashboard--card-position
              (agent-shell-dashboard--buffer-at-point))))
    (cond
     (pos (cond
           ((> (cdr pos) 0)
            (agent-shell-dashboard--goto-card (car pos) (1- (cdr pos))))
           ;; A collapsed board wraps: up into the column above.
           ((and (>= (car pos) agent-shell-dashboard--per-row)
                 (agent-shell-dashboard--goto-card
                  (- (car pos) agent-shell-dashboard--per-row)
                  most-positive-fixnum)))
           (t (message "No previous sessions"))))
     ((agent-shell-dashboard--session-at-point)
      (or (agent-shell-dashboard--goto-recent -1)
          ;; Off the top of the recent sessions: back to the bottom of the
          ;; column point came from (or the nearest one with cards).
          (agent-shell-dashboard--goto-column
           (1- agent-shell-dashboard--last-column) 1 most-positive-fixnum)
          (message "No previous sessions")))
     (t (agent-shell-dashboard--goto-first-row)))))

(defun agent-shell-dashboard--move-column (dir)
  "Move point to the same row of the next column with cards, DIR away."
  (let ((pos (agent-shell-dashboard--card-position
              (agent-shell-dashboard--buffer-at-point))))
    (or (if pos
            (agent-shell-dashboard--goto-column (car pos) dir (cdr pos))
          (agent-shell-dashboard--goto-column
           (- agent-shell-dashboard--last-column dir) dir 0))
        (message "No sessions on the board"))))

(defun agent-shell-dashboard--goto-column-nowrap (start dir row)
  "Put point on ROW of the first column with cards strictly DIR of START.
Unlike `agent-shell-dashboard--goto-column' this stops at the board's
edge.  Return point, or nil when there is no such column."
  (let ((n (length agent-shell-dashboard--board))
        (i (+ start dir))
        found)
    (while (and (not found) (>= i 0) (< i n))
      (setq found (agent-shell-dashboard--goto-card i row)
            i (+ i dir)))
    found))

(defun agent-shell-dashboard-next-item ()
  "Move to the next card, walking the whole board.
Goes down the column, then on to the top of the next column with cards,
and after the last card into the recent sessions."
  (interactive)
  (let ((pos (agent-shell-dashboard--card-position
              (agent-shell-dashboard--buffer-at-point))))
    (cond
     ((and pos
           (< (1+ (cdr pos))
              (length (cdr (nth (car pos) agent-shell-dashboard--board)))))
      (agent-shell-dashboard--goto-card (car pos) (1+ (cdr pos))))
     (pos (or (agent-shell-dashboard--goto-column-nowrap (car pos) 1 0)
              (agent-shell-dashboard--goto-recent 1)
              (message "No more sessions")))
     ((agent-shell-dashboard--session-at-point)
      (or (agent-shell-dashboard--goto-recent 1)
          (message "No more sessions")))
     (t (agent-shell-dashboard--goto-first-row)))))

(defun agent-shell-dashboard-prev-item ()
  "Move to the previous card, walking the whole board.
Goes up the column, then to the bottom of the previous column with
cards; from the first recent session, back to the board's last card."
  (interactive)
  (let ((pos (agent-shell-dashboard--card-position
              (agent-shell-dashboard--buffer-at-point))))
    (cond
     ((and pos (> (cdr pos) 0))
      (agent-shell-dashboard--goto-card (car pos) (1- (cdr pos))))
     (pos (or (agent-shell-dashboard--goto-column-nowrap
               (car pos) -1 most-positive-fixnum)
              (message "No previous sessions")))
     ((agent-shell-dashboard--session-at-point)
      (or (agent-shell-dashboard--goto-recent -1)
          (agent-shell-dashboard--goto-column-nowrap
           (length agent-shell-dashboard--board) -1 most-positive-fixnum)
          (message "No previous sessions")))
     (t (agent-shell-dashboard--goto-first-row)))))

(defun agent-shell-dashboard-next-column ()
  "Move point to the next board column that has cards."
  (interactive)
  (agent-shell-dashboard--move-column 1))

(defun agent-shell-dashboard-prev-column ()
  "Move point to the previous board column that has cards."
  (interactive)
  (agent-shell-dashboard--move-column -1))

(defun agent-shell-dashboard--invoke (fn var-symbol &optional buffer)
  "Call command FN interactively, in BUFFER when given.
FN is the value of the customization variable VAR-SYMBOL; when FN is nil or
not a defined command, report how to enable the action instead of erroring."
  (cond
   ((null fn)
    (message "Unconfigured — set `%s' to a command to enable this action"
             var-symbol))
   ((not (fboundp fn))
    (message "`%s' is set to `%s', which is not defined" var-symbol fn))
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

(defun agent-shell-dashboard--context-buffer-p (buffer)
  "Return non-nil when BUFFER says where the user is working.
That is a file-visiting buffer, or one whose major mode derives from
one of `agent-shell-dashboard-context-modes'."
  (and (buffer-live-p buffer)
       (not (string-prefix-p " " (buffer-name buffer)))
       (not (minibufferp buffer))
       (with-current-buffer buffer
         (and (not (derived-mode-p 'agent-shell-dashboard-mode))
              (or buffer-file-name
                  (apply #'derived-mode-p agent-shell-dashboard-context-modes))))))

(defun agent-shell-dashboard--context-buffer (&optional exclude-shells)
  "Return the buffer you were most recently working in, or nil.
Walks `buffer-list' (most recently selected first) for the first buffer
satisfying `agent-shell-dashboard--context-buffer-p'.  With
EXCLUDE-SHELLS, skip agent-shell buffers (whose context is not worth
sending to another shell)."
  (seq-find (lambda (b)
              (and (agent-shell-dashboard--context-buffer-p b)
                   (not (and exclude-shells
                             (with-current-buffer b
                               (derived-mode-p 'agent-shell-mode))))))
            (buffer-list (selected-frame))))

(defun agent-shell-dashboard-context-directory ()
  "Return the directory of the buffer you were most recently working in.
So after visiting another repo or worktree and coming back to the
dashboard, `c' starts the session there.  Returns nil when there is no
such buffer.  Default value of
`agent-shell-dashboard-new-session-directory-function'."
  (when-let* ((buf (agent-shell-dashboard--context-buffer)))
    (buffer-local-value 'default-directory buf)))

(defun agent-shell-dashboard--new-session-directory ()
  "Return the `default-directory' to start a new session from."
  (or (when agent-shell-dashboard-new-session-directory-function
        (ignore-errors
          (funcall agent-shell-dashboard-new-session-directory-function)))
      default-directory))

(defun agent-shell-dashboard-new-session ()
  "Start a new agent-shell session where you were last working.
The directory comes from
`agent-shell-dashboard-new-session-directory-function'.  Delegates to
`agent-shell-dashboard-new-session-function'."
  (interactive)
  (let ((default-directory (agent-shell-dashboard--new-session-directory)))
    ;; Name the buffer the directory was taken from, so a surprising one
    ;; can be traced.
    (message "New session from %s%s"
             (abbreviate-file-name default-directory)
             (if-let* (((eq agent-shell-dashboard-new-session-directory-function
                            #'agent-shell-dashboard-context-directory))
                       (buf (agent-shell-dashboard--context-buffer)))
                 (format " (going by %s)" (buffer-name buf))
               " (the dashboard's own directory)"))
    (agent-shell-dashboard--invoke agent-shell-dashboard-new-session-function
                                   'agent-shell-dashboard-new-session-function)))

(defun agent-shell-dashboard-new-worktree ()
  "Start a new agent-shell session in a git worktree of the repo you were in.
The repo is found from
`agent-shell-dashboard-new-session-directory-function'.  Delegates to
`agent-shell-dashboard-new-worktree-function'."
  (interactive)
  (let ((default-directory (agent-shell-dashboard--new-session-directory)))
    (agent-shell-dashboard--invoke agent-shell-dashboard-new-worktree-function
                                   'agent-shell-dashboard-new-worktree-function)))

(defun agent-shell-dashboard--last-shown (buffer)
  "Return the `float-time' BUFFER was last shown in a window.
Falls back to its last agent activity when it was never displayed."
  (if-let* ((time (buffer-local-value 'buffer-display-time buffer)))
      (float-time time)
    (agent-shell-dashboard--activity-of buffer)))

(defun agent-shell-dashboard--read-session (prompt &optional default)
  "Read a live session with PROMPT and return its buffer, or nil if none.
Candidates are the sessions that are not killed, most recently shown
first (see `agent-shell-dashboard--last-shown'), except that DEFAULT, a
session buffer, leads the list when it is one of them.  A lone candidate
is returned without prompting.

Sessions are listed by their card titles, annotated with status, when
they were last shown, directory and buffer name.  Under helm or consult
\(see `agent-shell-dashboard-session-picker') the session under the
cursor is previewed in the selected window."
  (let* ((buffers (sort (seq-remove
                         (lambda (b)
                           (eq (agent-shell-dashboard--category b) 'killed))
                         (agent-shell-dashboard--buffers))
                        (lambda (a b)
                          (> (agent-shell-dashboard--last-shown a)
                             (agent-shell-dashboard--last-shown b)))))
         (buffers (if (memq default buffers)
                      (cons default (remq default buffers))
                    buffers))
         ;; (TITLE . BUFFER), the titles made unique.
         (sessions '()))
    (dolist (b buffers)
      (let* ((title (agent-shell-dashboard--clip
                     (agent-shell-dashboard--title b) 70))
             (cand title)
             (n 1))
        (while (assoc cand sessions)
          (setq cand (format "%s <%d>" title (setq n (1+ n)))))
        (push (cons cand b) sessions)))
    (setq sessions (nreverse sessions))
    (cond
     ((null (cdr buffers)) (car buffers))
     (t
      (let* ((names (mapcar #'car sessions))
             (annotate
              (lambda (cand)
                (when-let* ((b (cdr (assoc cand sessions))))
                  (format "  %-8s %-8s %s  %s"
                          (agent-shell-dashboard--category b)
                          (agent-shell-dashboard--relative-time
                           (agent-shell-dashboard--last-shown b))
                          (abbreviate-file-name
                           (agent-shell-dashboard--cwd b))
                          (agent-shell-dashboard--clean-name b)))))
             (table
              (lambda (string pred action)
                (if (eq action 'metadata)
                    ;; Keep our recency order rather than the completion
                    ;; UI's own sorting.  A category of our own, as
                    ;; annotators keyed on `buffer' (marginalia) would
                    ;; replace ours, and the candidates are not buffer names.
                    `(metadata (category . agent-shell-session)
                               (display-sort-function . identity)
                               (cycle-sort-function . identity)
                               (annotation-function . ,annotate))
                  (complete-with-action action names string pred))))
             (picker
              (pcase agent-shell-dashboard-session-picker
                ('auto (cond ((featurep 'helm) 'helm)
                             ((featurep 'consult) 'consult)))
                (picker picker))))
        (cond
         ((and (eq picker 'helm) (fboundp 'helm) (fboundp 'helm-make-source))
          (let ((width (apply #'max (mapcar #'length names))))
            (helm
             :prompt prompt
             :buffer "*helm agent-shell sessions*"
             :sources
             (helm-make-source "Agent sessions" 'helm-source-sync
               :candidates
               (mapcar
                (lambda (s)
                  (cons (concat
                         (car s)
                         (make-string (- width (length (car s))) ?\s)
                         (propertize (funcall annotate (car s))
                                     'face 'agent-shell-dashboard-dim))
                        (cdr s)))
                sessions)
               ;; Preview: follow the selection in the window helm was
               ;; called from; helm puts the window back on exit.
               :follow 1
               :persistent-action
               (lambda (b)
                 (when (buffer-live-p b)
                   (switch-to-buffer b t t)))
               :action (lambda (b) b)))))
         ((and (eq picker 'consult)
               (fboundp 'consult--read)
               (fboundp 'consult--buffer-preview))
          (let ((preview (consult--buffer-preview)))
            (cdr (assoc
                  (consult--read
                   table
                   :prompt prompt
                   :require-match t
                   :sort nil
                   :default (car names)
                   :category 'agent-shell-session
                   :annotate annotate
                   :state
                   (lambda (action cand)
                     (funcall preview action
                              (when-let* ((b (cdr (assoc cand sessions))))
                                (buffer-name b)))))
                  sessions))))
         (t
          (cdr (assoc (completing-read prompt table nil t nil nil (car names))
                      sessions)))))))))

(defun agent-shell-dashboard-send-dwim (&optional arg)
  "Send context from where you were working to a session you pick.
Prompts for the session, most recently shown first, with the session on
the row at point (if any) as the default.  Then runs
`agent-shell-dashboard-send-function' (default `agent-shell-send-dwim')
from the buffer you were last working in, so it picks up that buffer's
region, error at point, or file, and sends it to the chosen session.
Afterwards the dashboard is dismissed as when opening a session (see
`agent-shell-dashboard-quit-on-open').

With no session to pick, agent-shell chooses the shell as it normally
would.  A prefix ARG skips the picker and is passed through:
\\[universal-argument] starts a new shell,
\\[universal-argument] \\[universal-argument] prompts for one."
  (interactive "P")
  (let* ((dash-win (selected-window))
         (dash-buf (current-buffer))
         (source (or (agent-shell-dashboard--context-buffer t)
                     (user-error
                      "No file or project buffer to take context from")))
         (fn agent-shell-dashboard-send-function)
         (target (and (null arg)
                      (fboundp 'agent-shell--shell-buffer)
                      (agent-shell-dashboard--read-session
                       "Send context to session: "
                       (agent-shell-dashboard--buffer-at-point)))))
    (with-current-buffer source
      (let ((current-prefix-arg arg))
        (if target
            ;; `agent-shell-send-dwim' targets the project's last-accessed
            ;; shell; point it at the chosen session instead.
            (cl-letf (((symbol-function 'agent-shell--shell-buffer)
                       (lambda (&rest _) target)))
              (agent-shell-dashboard--invoke
               fn 'agent-shell-dashboard-send-function))
          (agent-shell-dashboard--invoke
           fn 'agent-shell-dashboard-send-function))))
    (agent-shell-dashboard--dismiss dash-win dash-buf)))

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
The new name then titles its card, in place of the session's own title.
Delegates to `agent-shell-dashboard-rename-function', run with that
session's buffer current, then refreshes."
  (interactive)
  (let ((buf (agent-shell-dashboard--buffer-at-point)))
    (unless (and buf (buffer-live-p buf))
      (user-error "Point is not on a live session row"))
    (let ((old (buffer-name buf)))
      (agent-shell-dashboard--invoke agent-shell-dashboard-rename-function
                                     'agent-shell-dashboard-rename-function
                                     buf)
      ;; A name picked by hand outranks the session's own title on the card.
      (when (and (buffer-live-p buf) (not (equal old (buffer-name buf))))
        (with-current-buffer buf
          (setq-local agent-shell-dashboard--custom-name (buffer-name)))))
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
  "Reopen a previous (closed) agent-shell session.
Delegates to `agent-shell-dashboard-resume-session-function'.  Unlike
`RET' (which opens a live session), this reopens a session that has no
live buffer.  Refreshes afterwards so the reopened session appears."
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
    (princ "Navigation\n")
    (princ "  n / p         Next / previous card, across the whole board\n")
    (princ "  j / k         Next / previous card in the column (also up / down)\n")
    (princ "  l / h         Next / previous column (also TAB / S-TAB, left / right)\n")
    (princ "  RET / o       Open live session / reopen recent session at point\n\n")
    (princ "Sessions\n")
    (princ "  c   New session (in the project you were last working in)\n")
    (princ "  w   New worktree session (of that project)\n")
    (princ "  s   Send region/error/file from that buffer to a session you pick\n")
    (princ "  R   Reopen a previous (closed) session\n")
    (princ "  f   Fork session at point into a new shell\n")
    (princ "  m   Set model of session at point\n")
    (princ "  r   Rename session at point\n")
    (princ "  K   Kill session at point\n")
    (princ "  X   Close all sessions\n\n")
    (princ "Insight\n")
    (princ "  a   Conclusions report (async summary of every session)\n\n")
    (princ "Misc\n")
    (princ "  g   Refresh\n")
    (princ "  q   Quit window\n")
    (princ "  ?   This help\n")))

;;;; Mode

(defvar-keymap agent-shell-dashboard-mode-map
  :doc "Keymap for `agent-shell-dashboard-mode' (Emacs state)."
  "TAB"       #'agent-shell-dashboard-next-column
  "<backtab>" #'agent-shell-dashboard-prev-column
  "n"         #'agent-shell-dashboard-next-item
  "p"         #'agent-shell-dashboard-prev-item
  "j"        #'agent-shell-dashboard-next-row
  "k"         #'agent-shell-dashboard-prev-row
  "l"         #'agent-shell-dashboard-next-column
  "h"         #'agent-shell-dashboard-prev-column
  ;; Arrows and C-n/C-p/C-f/C-b move card to card, not char to char.
  "<remap> <next-line>"     #'agent-shell-dashboard-next-row
  "<remap> <previous-line>" #'agent-shell-dashboard-prev-row
  "<remap> <forward-char>"  #'agent-shell-dashboard-next-column
  "<remap> <backward-char>" #'agent-shell-dashboard-prev-column
  "<remap> <right-char>"    #'agent-shell-dashboard-next-column
  "<remap> <left-char>"     #'agent-shell-dashboard-prev-column
  "RET"       #'agent-shell-dashboard-open
  "o"         #'agent-shell-dashboard-open
  "c"         #'agent-shell-dashboard-new-session
  "s"         #'agent-shell-dashboard-send-dwim
  "w"         #'agent-shell-dashboard-new-worktree
  "R"         #'agent-shell-dashboard-resume-session
  "f"         #'agent-shell-dashboard-fork-at-point
  "a"         #'agent-shell-dashboard-conclusions
  "m"         #'agent-shell-dashboard-set-model
  "r"         #'agent-shell-dashboard-rename-at-point
  "K"         #'agent-shell-dashboard-kill-at-point
  "X"         #'agent-shell-dashboard-close-all
  "g"         #'agent-shell-dashboard-refresh
  "?"         #'agent-shell-dashboard-help
  "q"         #'quit-window)

(define-derived-mode agent-shell-dashboard-mode special-mode "Agent-Dashboard"
  "Major mode for the agent-shell landing page."
  (setq-local truncate-lines t
              cursor-type agent-shell-dashboard-cursor-type
              buffer-read-only t)
  ;; "At point" actions target whole cards, so the cue is a highlight over
  ;; the card; the cursor (customizable, discreet hbar) marks exact point.
  (add-hook 'post-command-hook #'agent-shell-dashboard--highlight nil t)
  (add-hook 'window-size-change-functions
            #'agent-shell-dashboard--on-window-size-change nil t)
  ;; Scaling the font changes how many characters fit, not the window.
  (add-hook 'text-scale-mode-hook #'agent-shell-dashboard-refresh nil t)
  (setq-local revert-buffer-function
              (lambda (&rest _) (agent-shell-dashboard-refresh))))

;; `define-derived-mode' + `defvar-keymap' only wire Emacs-state bindings.
;; Doom runs Evil, whose normal state shadows most of these letters, so the
;; bindings MUST be duplicated into evil normal state explicitly — the single
;; most common Doom regression for list-style modes.
(with-eval-after-load 'evil
  (evil-set-initial-state 'agent-shell-dashboard-mode 'normal)
  (evil-define-key* 'normal agent-shell-dashboard-mode-map
    (kbd "TAB")       #'agent-shell-dashboard-next-column
    (kbd "<backtab>") #'agent-shell-dashboard-prev-column
    "n" #'agent-shell-dashboard-next-item
    "p" #'agent-shell-dashboard-prev-item
    "j"#'agent-shell-dashboard-next-row
    "k" #'agent-shell-dashboard-prev-row
    "l" #'agent-shell-dashboard-next-column
    "h" #'agent-shell-dashboard-prev-column
    (kbd "<down>")    #'agent-shell-dashboard-next-row
    (kbd "<up>")      #'agent-shell-dashboard-prev-row
    (kbd "<right>")   #'agent-shell-dashboard-next-column
    (kbd "<left>")    #'agent-shell-dashboard-prev-column
    (kbd "RET")       #'agent-shell-dashboard-open
    "o" #'agent-shell-dashboard-open
    "c" #'agent-shell-dashboard-new-session
    "s" #'agent-shell-dashboard-send-dwim
    "w" #'agent-shell-dashboard-new-worktree
    "R" #'agent-shell-dashboard-resume-session
    "f" #'agent-shell-dashboard-fork-at-point
    "a" #'agent-shell-dashboard-conclusions
    "m" #'agent-shell-dashboard-set-model
    "r" #'agent-shell-dashboard-rename-at-point
    "K" #'agent-shell-dashboard-kill-at-point
    "X" #'agent-shell-dashboard-close-all
    "g" #'agent-shell-dashboard-refresh
    "?" #'agent-shell-dashboard-help
    "q" #'quit-window))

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
    ;; Returning to an existing dashboard: re-render but keep point on the
    ;; same session row (via refresh's identity restore).  Only a freshly
    ;; created dashboard renders from scratch and jumps to the first row.
    (if existing
        (agent-shell-dashboard-refresh)
      (with-current-buffer buf
        (let ((inhibit-read-only t))
          (agent-shell-dashboard--render))
        ;; Land on the first card so the highlight starts somewhere useful
        ;; rather than on the heartbeat line.
        (agent-shell-dashboard--goto-first-row)
        (agent-shell-dashboard--highlight)))
    (agent-shell-dashboard--ensure-idle-timer)
    (when (called-interactively-p 'interactive)
      (pop-to-buffer-same-window buf))
    buf))

;;;; Theme layer — recolor faces from the live modus palette

(defconst agent-shell-dashboard--faces
  '(agent-shell-dashboard-subtitle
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
    agent-shell-dashboard-badge-wt
    agent-shell-dashboard-card
    agent-shell-dashboard-card-selected)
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
      (modus-themes-with-colors
        (dolist (fs `((agent-shell-dashboard-subtitle :foreground ,fg-dim)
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
                       :box (:line-width (1 . -1) :color ,cyan-cooler) :weight bold)
                      (agent-shell-dashboard-card :background ,bg-dim)
                      (agent-shell-dashboard-card-selected :background ,bg-hl-line)))
          (face-spec-set (car fs) `((t ,@(cdr fs)))))))))

(add-hook 'enable-theme-functions #'agent-shell-dashboard--apply-theme-faces)
(add-hook 'disable-theme-functions #'agent-shell-dashboard--apply-theme-faces)
(agent-shell-dashboard--apply-theme-faces)

(provide 'agent-shell-dashboard)
;;; agent-shell-dashboard.el ends here
