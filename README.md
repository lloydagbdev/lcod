# Fugon

A text editor

## Frontends

The editor core (`src/editor/`, the `editor` module) knows nothing about how the text is seen or driven: no window system, terminal, viewport, keys or menus. It exposes a `Command` and `Editor.run`. Two frontends sit on it, each with its own keymap and layout, sharing only `src/viewport.zig` (which lines a view shows):

- the desktop GUI, on [gris](https://code.nukli.dev/fugon-dev/fugon-gris) (`src/desktop/`, and `src/proposal.zig` as a runnable skeleton: `zig build proposal`);
- a TUI on [libvaxis](https://github.com/rockorager/libvaxis) (`src/tui_proposal.zig`: `zig build tui_proposal`). It is not the main focus; it is kept working to check that the core does not depend on either frontend.

## Tests

`zig build test` runs everything. The editor core has unit tests (`src/editor/`). The TUI is also tested as a user would use it: `tests/tui_pty.zig` starts the real binary in a pseudo-terminal, sends keys and mouse reports, reads the screen back through a small terminal emulator, and checks it and the exit status (`zig build test-tui` for just those; POSIX only).
