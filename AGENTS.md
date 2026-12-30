# AGENTS.md

Instructions for coding agents (and a quick orientation for people) working in this repository. Read this first; `docs/ROADMAP.md` says what is next, `docs/ARCHITECTURE.md` has the
design and the reasons (core, interfaces, seams), `docs/STATUS.md` what is built and how it got there, `docs/design-vcs.md` the git awareness, `docs/design-agents.md` the agent decisions (ACP and `--listen`), `docs/design-annotations.md` markers as annotations (author, kind, status),
`docs/USER_GUIDE.md` what the editors do for the user.

## What this is

Lcod is a code editor written in Zig (0.17.1; `build.zig.zon` pins it) for daily work: non-modal, a leader key (`Alt+K`) for everything that is
not typing, multiple carets, built-in text tools, a language-server client, a debug-adapter client, git awareness. One editor core, two
interfaces that behave the same: a terminal editor (libvaxis) and a desktop editor (gris, the author's own windowing layer). The core is meant
to become a separate process later, so the seam between the core and the interfaces is kept clean on purpose.

## Layout

```
src/editor    the core: text, buffers, commands, the action catalog, the snapshot a host paints from, the Runtime (files, syntax,
              language servers, debugging, version control). Knows no interface.
src/keymap    host code both interfaces share: chords, pickers, the command palette and quick open (finder), prompts, the mouse click
              state machine, the hover box layout, the lists drawn at the bottom of the screen (overlay). Depends on `editor` only.
src/listen    host code both interfaces share for programs that are not the user (agents, scripts): sessions, read-only ops by buffer id, the
              sequence of events, the unix socket under them (Linux). Depends on `editor` (through `Runtime` only) and `protocol`. See docs/design-listen.md.
src/mcp       `lcod-mcp`: an MCP server for agents, a client of the listener's socket; imports `protocol` only, no editor code. See docs/design-listen.md.
src/tui       the terminal editor (libvaxis).        src/desktop   the desktop editor (gris).
src/tiles     the desktop editor's tiling model: the split tree, its pixel layout, drop rules (pure; imports only `gris.Rect`).
src/syntax    tree-sitter, for one document.          src/vcs       the line diff, finding a git repository, the committed text, which paths git ignores.
src/protocol  the protocol a host speaks with a tool (messages, codecs, pictures, the service loop); `lcod --embed` speaks it. Imports only std. See docs/PROTOCOL.md.
src/rpc       what language servers and debug adapters share: framing, the process on pipes, one generic client.
src/lsp       the language-server client (protocol as a state machine).     src/dap   the debug-adapter client.
src/acp       the Agent Client Protocol client (a session state machine and a process on pipes; one JSON message per line; imports only `rpc`; the editor does not use it yet).
src/term      the terminal pane's lower layer: a program on a pseudo-terminal and a terminal emulator (ghostty-vt). Knows no
              window, pane or editor; imports only std and the emulator module.
tests/        fake language server and debug adapter, the terminal driven through a pty, real-zls and real-lldb-dap tests, the seam check.
vendor/       the tree-sitter C runtime and grammars' headers.         scripts/   check.sh and the release scripts.
```

Dependencies point one way: `tui`/`desktop` -> `keymap` -> `editor` -> (`lsp`, `dap`, later `acp`) -> `rpc`; `editor` -> `syntax`, `vcs`; `desktop` -> `tiles` -> `gris` (only `gris.Rect`);
`desktop` -> `term` (the terminal pane's lower layer, when the pane lands). Nothing below imports anything above.

## Build, test, check

```
zig build                              # Debug, the default (keep it the default). `zig build -Doptimize=ReleaseSafe` for daily use.
zig build run -- file                  # the terminal editor           zig build run-desktop -- file   # the desktop editor
zig build test --summary none          # unit tests of every module, headless desktop tests (skipped without a GPU/window)
zig build check                        # compile both editors;  zig build check -Dtarget=x86_64-windows-gnu  (Windows must keep compiling)
zig build test-tui --summary none      # the terminal editor in a pseudo-terminal (POSIX only)
zig build test-acp                     # the ACP client alone: a session, and a process on pipes against tests/fake_acp.zig
zig build test-zls / test-dap          # against the real zls / lldb-dap and debugpy (skipped when not installed)
zig build test-clangd                  # against the real clangd (skipped when not installed; never seen green yet: clangd was not on the machine it was written on)
scripts/check.sh                       # fmt, test, check, Windows cross-compile, test-tui: what a change must pass
scripts/bench.py --bin DIR/bin/lcod     # numbers on the real terminal editor in a pty: start, memory, key latency by file size, idle CPU (build with -Doptimize=ReleaseSafe --prefix DIR)
```

- Everything is `zig fmt`-clean, `src/editor/root.zig` included: run `zig fmt` on what you edit; `zig fmt --check src tests build.zig` must pass.
- A zig build **caches test results**: `run test cached` means it did not run. To force a real run use another `-Doptimize=` mode.
- `test-dap` and `test-zls` need the real tools; run them in the main checkout. In a git worktree that shares `.zig-cache` through a symlink
  `test-dap` can fail even on unchanged code (the cached debuggee's debug info names another source path): that is not a regression.
- The pty tests are timing-sensitive: wait for text only the new state shows (what was already on screen proves nothing), not for a sleep.

## Rules of the design (they are tested where they can be)

1. **One way to do each thing.** All text changes go through one `replace`/`transact`; all editor behaviour is a `Command` (data: a union, no callbacks).
   A new command is either in the catalog (`src/editor/actions.zig`: id, label, description, group) or named as an exception there; a test fails otherwise.
2. **The core knows no interface.** No menus, popups, colours, keys, pixels. Palette, pickers, finder, prompts, the hover box, the which-key list are
   host code (`src/keymap`), built from what the core exposes (the catalog, `Buffer.available`, the `Snapshot`).
3. **The seam is `editor.Runtime` and what it hands out.** Hosts and `src/keymap` must not name `Buffer`, `Workspace`, `Text`, `rt.ws`...
   `tests/seam_check.zig` fails the build when they do. The text storage will be swapped; code must not depend on it.
4. **The core owns no execution model.** No threads, no sleeping, no clock of its own: services (language servers, debugger, git, file watching) are polled
   from `Runtime.poll`, never block on a keystroke, and a failing external program is never an error the user sees (the editor keeps working without it).
5. **Any bytes in, no panic out.** Text is bytes: nothing assumes valid UTF-8, a short line or a small file. Every limit is a named constant with its reason.
6. **Both interfaces or neither.** A core capability is done when both interfaces can drive it; the terminal usually gets it first.
7. **A test seen to fail comes with each behaviour.** Never weaken a test to make it pass; if a test is wrong, say why and fix it. Randomized tests
   (`src/editor/fuzz_test.zig`) print their seed; replay by setting `replay_seed`.
8. **Docs are part of the change** (`README.md`, `docs/`).

## Zig 0.17.1 notes

`std.ArrayList(T)` is unmanaged (`var l: std.ArrayList(T) = .empty;`, allocator on each call). `std.meta.fields` is gone for enums: use
`@typeInfo(T).@"enum".field_names`. I/O goes through `std.Io` (`std.Io.Dir`, `std.Io.Timestamp`, `std.process.run(gpa, io, ...)`). Use the testing
allocator: tests report leaks, so everything allocated is freed on every path (including error paths).

## Keyboard facts (check before binding a key)

vaxis maps byte 0x08 to a plain Backspace and `Ctrl+/` (0x1f) arrives as a bare codepoint; Ctrl+Space arrives as `@` with ctrl; Ctrl+Backspace and
Ctrl+Shift+letter cannot be told from the plain key without a keyboard protocol. gris has a partial key set (letters, digits, F1-F12, arrows; no
slash). Anything that needs such a key also gets a leader chord and a palette entry. Chords use plain letters only, so they work on any layout.

## Working here

- Small units: a failing test or a skeleton with `@panic("TODO")` and tests first, then the implementation, then run the whole check.
- Do not commit or push unless asked. Do not run `git checkout`, `git stash` or `git worktree` in a checkout someone else is using.
- Never kill processes by name (`pkill`, `killall`): the developer may be running the same binaries. Kill only a process you started, by its pid.
- Do not read or touch other worktrees (`../fugon-wt-*`) or the contents of `x/` (scratch, git-ignored).
- Report what you did, what you doubt, and the test results; say plainly what you did not verify.
- Commit messages: a short imperative subject, then why. Add the attribution lines your tooling asks for.
