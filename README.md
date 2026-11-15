# Fugon

A text editor

## Frontends

The editor core (`src/core.zig`) has no window system or terminal in it. Two frontends sit on it:

- the desktop GUI, on [gris](https://code.nukli.dev/fugon-dev/fugon-gris) (`src/desktop/`, and `src/proposal.zig` as a runnable skeleton: `zig build proposal`);
- a TUI on [libvaxis](https://github.com/rockorager/libvaxis) (`src/tui_proposal.zig`: `zig build tui_proposal`). It is not the main focus; it is kept working to check that the core does not depend on either frontend.
