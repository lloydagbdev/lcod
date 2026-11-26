//! A terminal's lower layer: a program on a pseudo-terminal (`pty`) and the emulator that keeps the screen its bytes describe (`term`). Imports only std,
//! one build option and the emulator; it knows no window, pane or editor. Nothing here blocks and nothing here is drawn. The tests in `term_test.zig` are the specification.
const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");

pub const pty = @import("pty.zig");
pub const term = @import("term.zig");

/// Whether this build has an emulator: `-Dterminal=false` compiles the stub, and `createTerm` then
/// fails with `error.TerminalUnavailable`.
pub const available = build_options.terminal;

/// The emulator this build has: libghostty-vt, or the stub that says it was left out.
const emulator = if (build_options.terminal) @import("term_ghostty.zig") else @import("term_ghostty_stub.zig");

/// The platform's pseudo-terminal: forkpty(3) on POSIX, a ConPTY on Windows.
const pty_impl = if (builtin.os.tag == .windows) @import("pty_windows.zig") else @import("pty_posix.zig");

/// Starts `opts.argv` on a new pseudo-terminal (forkpty on POSIX, ConPTY on Windows).
pub fn spawn(gpa: std.mem.Allocator, opts: pty.SpawnOptions) !pty.Pty {
    return pty_impl.spawn(gpa, opts);
}

/// A new emulator with an empty screen.
pub fn createTerm(gpa: std.mem.Allocator, io: std.Io, opts: term.Options) !term.Term {
    return emulator.create(gpa, io, opts);
}

test {
    _ = pty;
    _ = term;
    _ = pty_impl;
    _ = emulator;
    _ = @import("term_test.zig");
}
