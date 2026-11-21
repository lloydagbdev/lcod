# Fugon 0.0.2a

Split views, in both editors. Still an alpha, for **Linux and Windows (x86_64)**, written for its author's daily use; not open source (all rights reserved, see
`LICENSE`). Everything below is in `docs/USER_GUIDE.md`.

## What is new since 0.0.1ab

- **Split views.** A document can be shown in several panes, each with its own carets, scroll and search; an edit in one moves the carets of the others, and undo
  restores the carets of the pane that made the edit. The core only provides views (`docs/design-views.md`); the layout is each editor's.
- **Keys.** `Alt+W` then an arrow splits, `w` closes, `s` resizes with the arrows, `Shift+arrow` moves the pane, `Esc` cancels; `Alt+arrows` move the focus; the same
  commands are under `Alt+K w`. Whatever works on a buffer goes to the focused pane.
- **Terminal editor.** A status bar per pane, seams in the status bar's colour (brighter next to the focused pane), seams dragged with the mouse, one list and
  prompt for the whole window.
- **Window editor.** On the reworked `gris` (published `fugon-gris`, pinned by URL). Panes with a gap, rounded corners and a border, the panes without the focus
  dimmed, a status bar per pane, dividers dragged with the mouse, a bar at a pane's top to grab and drop it beside or over another pane, and resize and move cursors.
  Settings: `pane_gap`, `pane_radius`, `pane_border`, `pane_grab`, `pane_dim`, `pane_focus_border`.
- **Fixes.** A key that a pane mode takes (`Alt+W s`) is no longer also typed into the buffer in the window editor; macro replay refreshes search and completion.

Not done: at most 8 panes in the window (16 in the terminal), no tabs, no file tree. The text storage is still a placeholder (`docs/ROADMAP.md`, "Before 0.1.0").
