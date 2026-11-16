# Fugon 0.0.1a

The first tagged release: an alpha for **Linux (x86_64) only**, made for its author's daily use. It is not open source: all rights reserved (see
`LICENSE`; the bundled third-party components keep their licenses, in `THIRD_PARTY_NOTICES.md`).

Two programs over one editor core, with the same behaviour in both:

- `fugon`: the terminal editor.
- `fugon-desktop`: the window editor.

## What is in

- **Editing:** non-modal; a leader key (`Alt+K`, or `Ctrl+K`) followed by plain letters for everything that is not typing, with a which-key list; a command
  palette (`F1`) and quick open (`Ctrl+P`); multiple carets; word and line movement and deletion; move, duplicate, delete, indent and outdent lines; comment
  toggle; auto-indent; find, replace and replace all; search in files; go to line; undo and redo; recording and replaying a sequence of commands; case
  change, sorting, number sequences, trimming; several buffers; the clipboard (the system one in the window, the terminal's in the terminal).
- **Mouse:** click, Shift+click, drag, double click (word), triple click (line), wheel.
- **Languages:** tree-sitter colours for Zig, C and JSON; language servers (`zls` for Zig, `clangd` for C) with diagnostics, completion (optional
  completion as you type), hover in a scrollable box, go to definition and back.
- **Debugging:** breakpoints, start, continue, step over, in and out through `lldb-dap`, with the stop shown in the gutter and the status line
  (`.fugon/launch.json` names the program).
- **Git:** the gutter shows added, changed and removed lines against the last commit as you type; the branch is in the status bar; `Alt+K h n` and
  `Alt+K h p` walk the changes; a checkout or a commit from another tool is noticed.
- `--version` and `--help` in both programs. The user guide is `docs/USER_GUIDE.md` (installed as `share/doc/fugon/USER_GUIDE.md`).

## Requirements

- **x86_64 Linux with glibc.** Nothing else is needed to run `fugon`.
- **`fugon-desktop`** needs the usual desktop stack at run time: OpenGL and EGL (Mesa), X11 and/or Wayland, xkbcommon, FreeType, Fontconfig and
  HarfBuzz. The tarball's `README.txt` has the exact list, checked against the built binary, with package names for Fedora and Debian/Ubuntu.
- **Optional tools**, found on `PATH`: `zls` (Zig), `clangd` (C), `lldb-dap` (debugging), `git` (version control). Without one, that feature is simply off.
- **To build from source:** Zig 0.17.1 (`zig version` must say so). Installs are built in ReleaseSafe mode; a plain `zig build` is a Debug build.

## Install

From the release tarball (`fugon-0.0.1a-linux-x86_64.tar.gz`, with `SHA256SUMS`):

```sh
sha256sum -c SHA256SUMS
tar xf fugon-0.0.1a-linux-x86_64.tar.gz
cd fugon-0.0.1a-linux-x86_64
./install.sh                       # into ~/.local; --prefix DIR for another place, --no-desktop to skip the window editor
```

From a source checkout (builds in ReleaseSafe): `scripts/install.sh [--prefix DIR] [--no-desktop]`. To remove: `install.sh --uninstall` (the same options)
removes exactly the files it installed. Make sure `~/.local/bin` is on your `PATH`.

## Known gaps

- Not there yet: splits, tabs, a file tree, a settings file and themes, soft wrap, go to symbol, bracket matching, the debugger's variables and call
  stack panels, git staging and committing, blame and a diff view, regular expressions in search, project-wide replace.
- Debugging has been run against the real `lldb-dap` from the terminal editor only; the window editor's debugging, its mouse drag, and the release of
  the button outside the window are covered by headless tests but have not been used with a real window.
- `clangd` support has no automated test against the real program.
- The fuzz tests skip seven of 240 macro-replay cases that fail for reasons not yet understood (`src/editor/fuzz_test.zig` lists them).
- Terminals: `Ctrl+Backspace` and `Ctrl+Shift+letter` cannot be told from the plain keys without a keyboard protocol; use `Alt+Backspace` and the chords.
- Saves are written in place (not atomically).

## Checks this release passed

The unit tests of every module; the terminal editor driven through a pseudo-terminal in Debug and ReleaseSafe; the real `zls` and `lldb-dap` tests; the
Windows cross-compile (it compiles; Windows is not supported yet); the packaging smoke test (`scripts/test-package.sh`); `scripts/check.sh --release`.
