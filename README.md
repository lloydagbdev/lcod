# Fugon

A code editor aimed at a gap: non-modal, with the useful parts of modal editors behind a leader chord; multiple carets as a first-class feature; the text tools that usually come from plugins built in; comfortable on non-US keyboards; and the same UX in a terminal and in a window. See [docs/ROADMAP.md](docs/ROADMAP.md).

## Frontends

The editor core (`src/editor/`, the `editor` module) knows nothing about how the text is drawn or driven: no window system, terminal, keys, menus, fonts or pixels. It does keep the view of the text (which lines are shown). It exposes a `Command` and `Editor.run`. Two frontends sit on it, each with its own keymap and painting:

- the desktop GUI, on [gris](https://code.nukli.dev/fugon-dev/fugon-gris) (`src/desktop/`: `zig build run`);
- a TUI on [libvaxis](https://github.com/rockorager/libvaxis) (`src/tui/`: `zig build run-tui`). It may be the first to become usable; both must keep working on the same core.

## Tests

`zig build test` runs everything. The editor core has unit tests (`src/editor/`). The TUI is also tested as a user would use it: `tests/tui_pty.zig` starts the real binary in a pseudo-terminal, sends keys and mouse reports, reads the screen back through a small terminal emulator, and checks it and the exit status (`zig build test-tui` for just those; POSIX only).
