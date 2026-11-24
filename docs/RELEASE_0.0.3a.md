# Fugon 0.0.3a

Still an alpha, for **Linux and Windows (x86_64)**, written for its author's daily use; not open source (all rights reserved, see `LICENSE`; the third-party
components keep their own licenses, `THIRD_PARTY_NOTICES.md`). Everything below is in `docs/USER_GUIDE.md`.

## What is new since 0.0.2a

- **A real text storage.** The buffer is a B+tree rope (`docs/ROADMAP.md`, "Before 0.1.0"): painting, scattered edits and typing in the middle of a large file no
  longer scan the text.
- **Languages.** Syntax colouring for more than 30 languages, injections (Markdown inline and fences, HTML script and style), shebang detection, and a health report
  (the languages list in the palette) that says which language server runs and why one failed. Optional programs and their install commands: `docs/LANGUAGE_SERVERS.md`.
- **Docks.** Left, right and bottom docks (`Alt+1/2/3`) in both editors.
- **Debugging.** A debug pane in the bottom dock (stack, threads, variables, watches, breakpoints, console, output), conditional breakpoints and logpoints,
  hollow marks for breakpoints the adapter could not place, and `.fugon/launch.zon` with a launch picker.
- **Version control.** The changed-files list, revert a change, a diff view in the right dock (`Alt+K h d`, `r` reverts a hunk). The editor never stages or commits.
- **User markers.** Line marks with notes (`Alt+K m`), kept in `.fugon/marks.zon`, with a list and gutter marks.
- **Sessions.** Started with no file, the editor restores the last session and keeps it at quit; `FUGON_NO_SESSION` turns it off.
- **Themes and fonts.** Built-in dark and light themes, theme files, a switcher (`Alt+K a t`); font sizes in the window (`Ctrl+=`, `Ctrl+-`, `Ctrl+0`).
- **Idle CPU.** The editors sleep on their servers' pipes and on a directory watcher (inotify on Linux): about 0% CPU when idle. Disk checks can be turned off
  (`Alt+K` "Toggle disk checks"; a dot in the status bar shows the state).
- **Lists and bars.** Path suggestions, a status bar with the root folder and branch, lists that keep their places.

Not done: tabs, a file tree, soft wrap, inline and side-by-side diff modes. The first built-in themes will be reworked. A 1 GiB file and a 10 MB single line are
not yet tested against the new storage.
