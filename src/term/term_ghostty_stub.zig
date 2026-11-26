//! term_ghostty (disabled): the terminal emulator is not built.
//!
//! `-Dterminal=false` compiles this file in place of `term_ghostty.zig`, for
//! toolchains that libghostty-vt does not support yet. Opening a terminal pane
//! reports `error.TerminalUnavailable`; the editor and everything else work.
const std = @import("std");
const term = @import("term.zig");

pub fn create(gpa: std.mem.Allocator, io: std.Io, opts: term.Options) !term.Term {
    _ = gpa;
    _ = io;
    _ = opts;
    return error.TerminalUnavailable;
}
