//! A terminal's lower layer: a program on a pseudo-terminal (`pty`) and the emulator that keeps the screen its bytes describe (`term`). Imports only std
//! and the vendored emulator; it knows no window, pane or editor. Nothing here blocks and nothing here is drawn. The tests in `term_test.zig` are the specification.
const std = @import("std");

pub const pty = @import("pty.zig");
pub const term = @import("term.zig");

/// Whether this build has an emulator (false on a target with no vendored archive: `createTerm` then fails with `error.TerminalUnavailable`).
pub const available = true;

/// Starts `opts.argv` on a new pseudo-terminal (forkpty on POSIX, ConPTY on Windows).
pub fn spawn(gpa: std.mem.Allocator, opts: pty.SpawnOptions) !pty.Pty {
    _ = gpa;
    _ = opts;
    @panic("TODO");
}

/// A new emulator with an empty screen.
pub fn createTerm(gpa: std.mem.Allocator, io: std.Io, opts: term.Options) !term.Term {
    _ = gpa;
    _ = io;
    _ = opts;
    @panic("TODO");
}

test {
    _ = pty;
    _ = term;
    _ = @import("term_test.zig");
}
