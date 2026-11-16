# Fugon

A code editor aimed at a gap: non-modal, with the useful parts of modal editors behind a leader chord; multiple carets as a first-class feature; the text tools that usually come from plugins built in; comfortable on non-US keyboards; and the same UX in a terminal and in a window. See [docs/ROADMAP.md](docs/ROADMAP.md) and the [user guide](docs/USER_GUIDE.md).

## Install

Linux is the only packaged platform so far.

From a source checkout, with Zig 0.17.1 on `PATH`:

```
scripts/install.sh                 # builds ReleaseSafe, installs under ~/.local
scripts/install.sh --prefix DIR    # installs under DIR instead
scripts/install.sh --no-desktop    # skips the desktop editor (no GUI stack needed)
scripts/install.sh --uninstall     # removes what it installed
```

A release tarball (`fugon-<version>-linux-<arch>.tar.gz`) needs no compiler: unpack it, then run `./install.sh` with the same options, or `./uninstall.sh`. `scripts/package-linux.sh` builds that tarball into `dist/` with a `SHA256SUMS`, and `scripts/test-package.sh` smoke-tests it.

The terminal editor needs only glibc. The desktop editor needs the GL/EGL, X11 or Wayland, xkbcommon, freetype, fontconfig and harfbuzz runtime libraries; the tarball's `README.txt` lists the libraries found with `ldd`, with Fedora and Debian/Ubuntu package names. Building needs Zig 0.17.1, `wayland-scanner`, wayland-protocols and the development headers for that stack.

## Frontends

The editor core (`src/editor/`, the `editor` module) knows nothing about how the text is drawn or driven: no window system, terminal, keys, menus, fonts or pixels. It does keep the view of the text (which lines are shown). It exposes a `Command` and `Buffer.run`. Two frontends sit on it, each with its own keymap and painting:

- the desktop GUI, on [gris](https://code.nukli.dev/fugon-dev/fugon-gris) (`src/desktop/`: `fugon-desktop`, `zig build run-desktop`);
- a TUI on [libvaxis](https://github.com/rockorager/libvaxis) (`src/tui/`: `fugon`, `zig build run`). It may be the first to become usable; both must keep working on the same core.

## Tests

`zig build test` runs everything. The editor core has unit tests (`src/editor/`), and a conformance suite (`src/editor/conformance.zig`) that runs the same checks on every text storage (a flat array and a gap buffer today) and on the editor over each, so a new storage is right when it passes them. `tests/seam_check.zig` fails the build if a host or the keymap module reaches below the `Runtime`. The language-server code is tested with a small fake server (`tests/fake_lsp.zig`), so `zig build test` never starts a real one. The TUI is also tested as a user would use it: `tests/tui_pty.zig` starts the real binary in a pseudo-terminal, sends keys and mouse reports, reads the screen back through a small terminal emulator, and checks it and the exit status (`zig build test-tui` for just those; POSIX only).

## Checks

`scripts/check.sh` runs what a change must pass, in order, stopping at the first failure: `zig fmt --check`, `zig build test`, `zig build check` (for this machine and for `x86_64-windows`), and `zig build test-tui` (saying so and skipping when `uname -s` is not Linux).

## Languages

Files are coloured by tree-sitter (Zig, C and JSON for now; the grammar follows the file name) in both editors, and the colours follow your typing while the parser catches up. For Zig, the editor starts [`zls`](https://github.com/zigtools/zls) when you open a `.zig` file and shows what it reports: the error or warning is underlined, and the message is in the status line while the caret is on it. A language server that is not installed, or that stops, leaves the editor working without it. `FUGON_NO_LSP=1` keeps servers off, and `FUGON_LSP_ZIG="command args"` runs another server for Zig. `zig build test-zls` checks the editor against the real `zls`. `FUGON_TUI_TRACE=<file>` appends a line per loop iteration of the terminal editor to that file, for diagnosis: the time, the events in the batch, the wheel turns and the draw.

## Keys

`zig build run` is the terminal editor (`fugon`), `zig build run-desktop` the window (`fugon-desktop`); `zig build run -- a.txt src/b.zig` and `zig build run-desktop -- a.txt` open those files. Both take `--version` (`-V`) and `--help` (`-h`), and `--` ends the options, so a file called `-x` is reachable as `fugon -- -x`. Ctrl+Q quits; with unsaved changes it asks once more first.

Both: arrows, Home, End, PageUp, PageDown move, and Shift extends the selection. Esc goes back to one caret. Alt+Up and Alt+Down add a caret above or below. Typing, Backspace, Delete, Enter and Tab act on every caret, and a command is one undo step: Ctrl+Z, Ctrl+Y. Ctrl+A selects all. Ctrl+C, Ctrl+X and Ctrl+V copy, cut and paste (also under the leader, `e`).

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
| `g` then `f` `n` `p` `r` `a` `c` | search: find, next, previous, replace, replace all, clear (see below) |
| `e` then `c` `x` `v` `d` | copy, cut, paste, delete the selection |
| `e` `s` then `c` `x` `v` | the same on the system clipboard (see below) |
| `f` then `f` | file picker (see below) |
| `f` then `p` `a` `d` | open a path, save as, change the root directory: each asks in a prompt on the status row |
| `f` then `s` `o` `r` `v` | save, save over a changed file, reload, discard changes and reload |
| `q` | quit |

Several buffers can be open: the status line shows the current one's name (`*` when modified) and `[2/3]`. The buffer picker lists them most recently used first with the previous one selected, so Leader, `b`, `l`, Enter goes back to it; Up and Down move, Esc leaves.

**Files, in both editors.** Ctrl+S saves and Ctrl+O opens the file picker, the same as Alt+K `f` `s` and `f` `f`. The picker lists a directory (the current file's, or the root): type to filter, Up and Down move, Enter opens a file or goes into a directory, Backspace on an empty filter goes up, Esc leaves; when nothing matches, Enter makes a new file with the name you typed. Save asks nothing for a file that has a name, and the prompt (`f` `a`) names one that does not. The files are watched: one that changes on disk is loaded by itself if the buffer has no unsaved changes; with unsaved changes it is left alone and the status bar says `[CHANGED ON DISK]`, saving then refuses until you choose `f` `o` (save over it) or `f` `v` (discard your changes and reload). Names are relative to the root, which is where you started the editor.

**Search and replace.** Ctrl+F opens the find bar on the status row (on the selected text if it is short, else on the last search): the matches are found and highlighted as you type, the current one is selected, and the bar shows where you are (`Find 2/7`). Enter steps to the next match, Esc closes the bar and keeps the highlights, F3 and Shift+F3 step on, and Esc once more (or `Alt+K g c`) clears the search. Case is smart (ignored until the query has a capital); Alt+C turns on matching case and Alt+W whole words only, in the bar. Ctrl+R asks what to replace the current match with, replaces it and goes to the next; `Alt+K g a` replaces every match, in one undo step. The query is a literal for now: no regular expressions, and case folding is ASCII only.

**Clipboard.** With several carets, a copy takes each selection (one per line), and a paste with as many lines as carets gives each caret its own line; any other paste puts the whole text at every caret. A paste is one undo step, and `\r\n` becomes `\n`. On the desktop the clipboard is the system's. In the terminal Ctrl+C also writes the terminal's clipboard (OSC 52, where the terminal allows it) and keeps a register in the editor, which Ctrl+V pastes; the terminal's own paste shortcut (usually Ctrl+Shift+V) pastes the system clipboard, and arrives as one paste, not as typing. To use the system clipboard from the editor itself, `Alt+K e s`: `c` and `x` copy and cut to it (and to the register), `v` asks the terminal for its clipboard and pastes the answer. That asks the terminal through OSC 52, so it needs a terminal that supports and allows it (many only allow writing, or ask first); if it does not answer, nothing happens. On the desktop the ordinary clipboard already is the system's, so these are the same as `e` `c` `x` `v`.

**Columns.** The caret, the selection and a click are placed by display cell: a tab goes to the next multiple of four, a wide character (CJK, emoji) takes two cells, a combining mark none, and moving up or down keeps the cell. The status line's `Col` still counts characters. (The width table is a placeholder with the common ranges only.)

An action that does not apply right now (upper case with nothing selected) is dim in the list and does nothing. The chords, the pickers, the prompt and the quit guard are shared host code (`src/keymap/`), so the two editors cannot drift; each host translates its keys, detects the leader and draws. The editor core only provides the commands and their catalog.
