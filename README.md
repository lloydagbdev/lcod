# Fugon

A code editor aimed at a gap: non-modal, with the useful parts of modal editors behind a leader chord; multiple carets as a first-class feature; the text tools that usually come from plugins built in; comfortable on non-US keyboards; and the same UX in a terminal and in a window. See [docs/ROADMAP.md](docs/ROADMAP.md).

## Frontends

The editor core (`src/editor/`, the `editor` module) knows nothing about how the text is drawn or driven: no window system, terminal, keys, menus, fonts or pixels. It does keep the view of the text (which lines are shown). It exposes a `Command` and `Buffer.run`. Two frontends sit on it, each with its own keymap and painting:

- the desktop GUI, on [gris](https://code.nukli.dev/fugon-dev/fugon-gris) (`src/desktop/`: `zig build run`);
- a TUI on [libvaxis](https://github.com/rockorager/libvaxis) (`src/tui/`: `zig build run-tui`). It may be the first to become usable; both must keep working on the same core.

## Tests

`zig build test` runs everything. The editor core has unit tests (`src/editor/`), and a conformance suite (`src/editor/conformance.zig`) that runs the same checks on every text storage (a flat array and a gap buffer today) and on the editor over each, so a new storage is right when it passes them. `tests/seam_check.zig` fails the build if a host or the keymap module reaches below the `Runtime`. The TUI is also tested as a user would use it: `tests/tui_pty.zig` starts the real binary in a pseudo-terminal, sends keys and mouse reports, reads the screen back through a small terminal emulator, and checks it and the exit status (`zig build test-tui` for just those; POSIX only).

## Keys

`zig build run` is the desktop editor, `zig build run-tui` the terminal one (`zig build run-tui -- a.txt src/b.zig` and `zig build run -- a.txt` open those files). Ctrl+Q quits; with unsaved changes it asks once more first.

Both: arrows, Home, End, PageUp, PageDown move, and Shift extends the selection. Esc goes back to one caret. Alt+Up and Alt+Down add a caret above or below. Typing, Backspace, Delete, Enter and Tab act on every caret, and a command is one undo step: Ctrl+Z, Ctrl+Y. Ctrl+A selects all.

**The leader, in both editors.** Alt+K (or Ctrl+K) opens a which-key list at the bottom; then plain letters walk it, Backspace goes up a level, Esc leaves. Letters mean what the key types on your layout, so the same chords work on a Spanish or a German keyboard:

| after the leader | |
|---|---|
| `v` | selection mode |
| `c` then `u` `l` `t` | upper, lower, title case |
| `s` then `a` `d` | sort lines ascending, descending |
| `n` then `n` `l` | insert 1, 2, 3 or A, B, C at the carets |
| `t` | trim trailing spaces |
| `r` then `r` `s` `p` | start, stop, play a recording |
| `u` `y` | undo, redo |
| `a` `x` | select all, collapse to one caret |
| `b` then `l` `n` `p` `c` `d` | list buffers (a picker), next, previous, new, close |
| `f` then `f` | file picker (see below) |
| `f` then `p` `a` `d` | open a path, save as, change the root directory: each asks in a prompt on the status row |
| `f` then `s` `o` `r` `v` | save, save over a changed file, reload, discard changes and reload |
| `q` | quit |

Several buffers can be open: the status line shows the current one's name (`*` when modified) and `[2/3]`. The buffer picker lists them most recently used first with the previous one selected, so Leader, `b`, `l`, Enter goes back to it; Up and Down move, Esc leaves.

**Files, in both editors.** Ctrl+S saves and Ctrl+O opens the file picker, the same as Alt+K `f` `s` and `f` `f`. The picker lists a directory (the current file's, or the root): type to filter, Up and Down move, Enter opens a file or goes into a directory, Backspace on an empty filter goes up, Esc leaves; when nothing matches, Enter makes a new file with the name you typed. Save asks nothing for a file that has a name, and the prompt (`f` `a`) names one that does not. The files are watched: one that changes on disk is loaded by itself if the buffer has no unsaved changes; with unsaved changes it is left alone and the status bar says `[CHANGED ON DISK]`, saving then refuses until you choose `f` `o` (save over it) or `f` `v` (discard your changes and reload). Names are relative to the root, which is where you started the editor.

An action that does not apply right now (upper case with nothing selected) is dim in the list and does nothing. The chords, the pickers, the prompt and the quit guard are shared host code (`src/keymap/`), so the two editors cannot drift; each host translates its keys, detects the leader and draws. The editor core only provides the commands and their catalog.
