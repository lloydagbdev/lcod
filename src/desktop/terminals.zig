//! The window's running terminals, by id: start, poll, type, paste, resize, lock, end. Nothing here draws, blocks or knows a pane
//! (`docs/design-terminal.md`). The tests (`terminals_test.zig`) are the specification and use stand-in pty and emulator.
const std = @import("std");
const term = @import("term");

/// A terminal's id, never reused while the window runs.
pub const Id = enum(u32) { _ };

/// The most read from one terminal in one `poll`, so a program that floods cannot stall the window; the rest waits for the next turn.
pub const read_budget: usize = 256 * 1024;
/// The most input held for a program that is not reading; more is dropped.
pub const max_pending: usize = 1 << 20;

pub const Parts = struct { pty: term.pty.Pty, term: term.term.Term };

/// How a terminal is started: `shell` for real, a stand-in in tests.
pub const Spawn = struct {
    ctx: *anyopaque,
    open: *const fn (ctx: *anyopaque, gpa: std.mem.Allocator, io: std.Io, cols: u16, rows: u16) anyerror!Parts,
};

pub const Session = struct {
    id: Id,
    pty: term.pty.Pty,
    term: term.term.Term,
    locked: bool = false,
    /// Input the pty has not taken yet.
    pending: std.ArrayList(u8) = .empty,
    cols: u16,
    rows: u16,
    /// The program is gone and everything it wrote has been read.
    ended: bool = false,
};

pub const Terminals = struct {
    /// Owned. Pointers, so a `*Session` stays good while others are opened.
    list: std.ArrayList(*Session) = .empty,
    next: u32 = 1,

    /// Starts a terminal. On an error nothing is added and nothing leaks.
    pub fn open(t: *Terminals, gpa: std.mem.Allocator, io: std.Io, spawn: Spawn, cols: u16, rows: u16) !Id {
        _ = t;
        _ = gpa;
        _ = io;
        _ = spawn;
        _ = cols;
        _ = rows;
        @panic("TODO");
    }

    /// Ends the program if it runs and frees the terminal. An unknown id is nothing.
    pub fn close(t: *Terminals, gpa: std.mem.Allocator, id: Id) void {
        _ = t;
        _ = gpa;
        _ = id;
        @panic("TODO");
    }

    pub fn deinit(t: *Terminals, gpa: std.mem.Allocator) void {
        _ = t;
        _ = gpa;
        @panic("TODO");
    }

    pub fn get(t: *const Terminals, id: Id) ?*Session {
        _ = t;
        _ = id;
        @panic("TODO");
    }

    pub fn count(t: *const Terminals) usize {
        return t.list.items.len;
    }

    /// For every terminal: writes what is pending, reads up to `read_budget`, feeds the emulator and writes its replies back; marks the ended
    /// ones. True when any screen may have changed or a terminal ended. A failing read or write ends that terminal; it is never an error.
    pub fn poll(t: *Terminals, gpa: std.mem.Allocator) bool {
        _ = t;
        _ = gpa;
        @panic("TODO");
    }

    /// Keys or text for the program: written now as far as the pty takes it, the rest kept in order (up to `max_pending`). A view scrolled
    /// into the history returns to the live screen. Unknown or ended id: nothing.
    pub fn send(t: *Terminals, gpa: std.mem.Allocator, id: Id, bytes: []const u8) !void {
        _ = t;
        _ = gpa;
        _ = id;
        _ = bytes;
        @panic("TODO");
    }

    /// The clipboard's text. Line ends become `\r`. When the program asked for bracketed paste it is wrapped in `ESC[200~`/`ESC[201~`, and any
    /// `ESC` in the text is dropped so that the text cannot close the bracket and be run as typed.
    pub fn paste(t: *Terminals, gpa: std.mem.Allocator, id: Id, text: []const u8) !void {
        _ = t;
        _ = gpa;
        _ = id;
        _ = text;
        @panic("TODO");
    }

    /// The pane's size in cells. Tells the pty and the emulator only when it changed; a zero is ignored.
    pub fn resize(t: *Terminals, id: Id, cols: u16, rows: u16) void {
        _ = t;
        _ = id;
        _ = cols;
        _ = rows;
        @panic("TODO");
    }

    /// The descriptors to wake on, into `out`; how many were written.
    pub fn watchFds(t: *const Terminals, out: []i32) usize {
        _ = t;
        _ = out;
        @panic("TODO");
    }

    /// One terminal that has ended, for the host to close its pane and then `close` it; null when none.
    pub fn ended(t: *const Terminals) ?Id {
        _ = t;
        @panic("TODO");
    }
};

/// The real way: the user's shell (`shell_path`) on a new pty in `cwd`, with the built-in emulator.
pub const Shell = struct {
    shell_path: []const u8,
    cwd: []const u8,

    pub fn spawn(s: *Shell) Spawn {
        return .{ .ctx = s, .open = start };
    }

    fn start(ctx: *anyopaque, gpa: std.mem.Allocator, io: std.Io, cols: u16, rows: u16) anyerror!Parts {
        _ = ctx;
        _ = gpa;
        _ = io;
        _ = cols;
        _ = rows;
        @panic("TODO");
    }
};
