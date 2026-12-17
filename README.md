# agent-shell-dashboard

A landing page for [`agent-shell`](https://github.com/xenodium/agent-shell) —
one read-only buffer that shows every agent session at a glance, in the spirit
of doom-dashboard.

<img width="771" height="928" alt="Screenshot 2026-07-10 at 09 21 14" src="https://github.com/user-attachments/assets/e824dabf-3b2b-4564-9478-244284d23aa0" />


## Sections

- **The board** — a kanban board with one column per status (`◆ Busy`,
  `▲ Waiting`, `● Done`, `✓ Ready`, plus `✗ Killed` while there are any) and a
  card per live session: title, directory, model, last activity. The title is
  the session's own (what the agent reports, else your first prompt), so
  sessions in the same project are easy to tell apart; `r` replaces it with a
  name of your choosing. A session that has moved on is retitled from its
  transcript, at most every `agent-shell-dashboard-retitle-minutes` (10; `nil`
  to keep the agent's title). Cards move
  between columns by themselves as the agents work, block and finish. Cards
  that need you (Waiting, Done) also carry a **short summary of the agent's
  last reply** (see below) and a hint when it looks like it's asking you
  something. In a window too narrow for every column the board collapses:
  empty columns are dropped and the rest wrap onto further rows, down to a
  single stacked column. Reorder or drop columns with `agent-shell-dashboard-columns`; fix
  the column width with `agent-shell-dashboard-card-width` (default: fit the
  window).
- **Quick actions** — the keybinding menu.
- **Recent sessions** — the latest _previous_ (closed) sessions, read from
  agent-shell transcripts under recent projects. `RET` reopens one. Max
  `agent-shell-dashboard-recent-sessions-count` (default 4).

## The last-reply summarizer

By **default**, each card that needs you shows a short **≤10-word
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

## Mode-line indicator

`M-x agent-shell-dashboard-indicator-mode` puts a badge in the mode line
counting the sessions that need you: `▲` for those waiting on a decision, `●`
for those that finished while you were not looking. It is empty when there are
none; hover for their titles, click to open the dashboard. On macOS the total
also badges Emacs's icon in the Dock and the application switcher
(`agent-shell-dashboard-indicator-dock-badge`); set
`agent-shell-dashboard-indicator-mode-line` to `nil` for the badge alone.

## Keybindings

| Key | Action | Key | Action |
|-----|--------|-----|--------|
| `RET` / `o` | Open (live) / reopen (recent) session | `R` | Reopen a previous session |
| `TAB` / `S-TAB` | Next / prev row | `f` | Fork session at point |
| `c` | New session | `m` | Set model at point |
| `w` | New worktree session | `r` | Rename session at point |
| `a` | Conclusions report (async) | `K` | Kill session at point |
| `g` | Refresh | `X` | Close all |
| `q` / `?` | Quit / Help | | |

Every action delegates to a configurable `agent-shell-dashboard-*-function`, so
you can wire keys to your own commands without editing the package.

Step through every card with `n` / `p` (down a column, then on to the next
one), or move in two dimensions with the arrow keys or `h` `j` `k` `l`
(`TAB` / `S-TAB` also switch columns); the current card — the
target of every "at point" action — is highlighted, with a slim `hbar` cursor
marking exact point. Customize `agent-shell-dashboard-cursor-type` (any
`cursor-type` value, or `nil` to hide the cursor and rely on the card highlight
alone).

## Dependencies

Only hard dependency: **`agent-shell`**. Optional, auto-detected: `modus-themes`
(faces recolor on theme toggle), `projectile` (widens the Recent sessions scan),
`agent-shell-manager` (extra refresh trigger). A visible dashboard
refreshes on demand (`g`), on an idle timer, and (debounced) on agent activity.

## License

MIT — see [LICENSE](LICENSE).
