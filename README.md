# Lcod

A code editor aimed at a gap: non-modal, with the useful parts of modal editors behind a leader chord; multiple carets as a first-class feature; the text tools that usually come from plugins built in; comfortable on non-US keyboards; and the same behaviour in a terminal and in a window. It has tree-sitter colours for Zig, C, JSON, Markdown, Python, C#, SQL, JavaScript, TypeScript, TSX, HTML, CSS, YAML, TOML, shell, Rust, Go, C++, Java, Kotlin, Dockerfile, Makefile, XML, Lua, PHP, Ruby, Swift, Haskell, OCaml, Elixir, Protocol Buffers, Nix, PowerShell, GLSL and SCSS files, a terminal chrome (status bar, selection, matches, line numbers) that follows the terminal's own colours and theme, language-server support (diagnostics, completion, hover, go to definition, find references, rename), a debugger, git awareness (change marks and the branch), and terminal panes in the window.

**Status:** version 0.0.3a, an alpha for **Linux and Windows (x86_64)**, written for its author's daily use. **Not open source: all rights reserved** (see `LICENSE`; the bundled third-party components keep their own licenses, in `THIRD_PARTY_NOTICES.md`).

Two programs over one editor core:

- `lcod`: the terminal editor, on [libvaxis](https://github.com/rockorager/libvaxis).
- `lcod-desktop`: the window editor, on [gris](https://code.nukli.dev/fugon-dev/fugon-gris), the author's own windowing layer.

## Install

From a release tarball (`lcod-0.0.3a-linux-x86_64.tar.gz`, with `SHA256SUMS`; no compiler needed):

```sh
sha256sum -c SHA256SUMS
tar xf lcod-0.0.3a-linux-x86_64.tar.gz
cd lcod-0.0.3a-linux-x86_64
./install.sh                       # into ~/.local; --prefix DIR for another place, --no-desktop to skip the window editor
```

From a source checkout, with Zig 0.17.1 on `PATH` (builds in ReleaseSafe mode):

```sh
scripts/install.sh                 # under ~/.local;  --prefix DIR, --no-desktop, --zig PATH
scripts/install.sh --uninstall     # removes exactly what it installed
```

Make sure `~/.local/bin` is on your `PATH`. `scripts/package-linux.sh` builds the tarball into `dist/`.

**Windows** (PowerShell; no administrator needed). From a release zip (`lcod-0.0.3a-windows-x86_64.zip`, with `SHA256SUMS`), or from a checkout:

```
powershell -ExecutionPolicy Bypass -File .\install.ps1     # in the unpacked zip: into %LOCALAPPDATA%\Programs\Lcod, on your user PATH, with a Start Menu shortcut
powershell -ExecutionPolicy Bypass -File .\uninstall.ps1   # removes exactly what it installed
scripts\install.ps1                                        # from a checkout (builds first); -Prefix DIR, -NoDesktop, -NoPath, -NoShortcut, -Zig PATH
scripts\package-windows.ps1                                # builds the zip into dist\ 
```


**Requirements.** The terminal editor needs only glibc. The window editor needs the GL/EGL, X11 or Wayland, xkbcommon, FreeType, Fontconfig and HarfBuzz runtime libraries (the tarball's `README.txt` has the list, checked with `ldd`, with Fedora and Debian/Ubuntu package names). Optional, found on `PATH`: a language server for each language that has one (`zls` for Zig, `clangd` for C, `pyright-langserver` for Python, and the rest in section 8 of the [user guide](docs/USER_GUIDE.md)), `lldb-dap`, `netcoredbg` for C# or the `debugpy` Python module (debugging), `git`. Without one of them that feature is off and the editor works. Building needs Zig 0.17.1 (and, for the window editor, `wayland-scanner`, wayland-protocols and the development headers of that stack).

## Using it

`lcod file.zig` or `lcod-desktop file.zig`. Typing is typing; everything else is behind the leader, `Alt+K` (or `Ctrl+K`), followed by plain letters, with a list showing what can follow. `F1` opens the command palette (every action, with its keys), `Ctrl+P` quick open, `Ctrl+G` go to line, `Ctrl+F` find, `Ctrl+S` save, `Ctrl+Q` quit; in the window `Ctrl+=` and `Ctrl+-` change the buffer's text size and `Ctrl+0` returns it to the setting. In both editors `Alt+1`, `Alt+2` and `Alt+3` show or hide the left, right and bottom docks (empty for now; the leader's `Alt+K w d` and `Alt+K w o` work on every layout), and `Alt+arrows` move the focus between panes and docks. In the window `Alt+K w t` opens a terminal pane and `Alt+K w i` locks it so every key goes to the program. Both programs take `--version` and `--help`.

The **[user guide](docs/USER_GUIDE.md)** has everything: all the keys and chords, the mouse, search and replace, multiple carets, the language servers, debugging, git, the environment variables, what is not there yet, and troubleshooting. What is specific to the terminal editor (what it asks of the terminal, how its look follows the terminal's theme, which terminals have been tried) is in [docs/TUI.md](docs/TUI.md). The [release notes](docs/RELEASE_0.0.1a.md) say what 0.0.1a contains and what is known to be missing.

## For development

```sh
zig build run -- file               # the terminal editor (Debug: the default, for development)
zig build run-desktop -- file       # the window editor
zig build -Doptimize=ReleaseSafe    # what installs use (several times faster per frame in the terminal)
scripts/check.sh                    # what a change must pass: fmt, tests, both editors compile, Windows cross-compile, the terminal tests
scripts/check.sh --release          # also the tests in ReleaseSafe and the packaging smoke test
```

The editor core (`src/editor/`, the `editor` module) knows nothing about how text is drawn or driven: no window system, terminal, keys, menus, fonts or pixels. The two programs sit on it, each with its own painting; the chords, pickers, palette, mouse handling and the lists at the bottom of the screen are shared host code (`src/keymap/`) so the two cannot drift. `tests/seam_check.zig` fails the build if a host reaches below the `Runtime`.

Tests: `zig build test` runs the unit tests of every module (the core is also held to a conformance suite that runs on each text storage, and to randomized tests in `src/editor/fuzz_test.zig`); `zig build test-tui` drives the real terminal editor through a pseudo-terminal (POSIX only); `zig build test-zls` and `zig build test-dap` run against the real `zls` and `lldb-dap` when they are installed.

Read [AGENTS.md](AGENTS.md) before changing anything (the layout, the rules and the pitfalls), [docs/ROADMAP.md](docs/ROADMAP.md) for what is next, [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) for the design, [docs/STATUS.md](docs/STATUS.md) for what is done, and [docs/design-vcs.md](docs/design-vcs.md) for the git awareness.
