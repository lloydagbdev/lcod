//! The window's running terminals, by id: start, poll, type, paste, resize, lock, end. Nothing here draws, blocks or knows a pane
//! (`docs/design-terminal.md`). The tests (`terminals_test.zig`) are the specification and use stand-in pty and emulator.
const std = @import("std");
const keymap = @import("keymap");
const term = @import("term");
const term_select = @import("term_select.zig");

/// A terminal's id, never reused while the window runs.
pub const Id = enum(u32) { _ };

/// The most read from one terminal in one `poll`, so a program that floods cannot stall the window; the rest waits for the next turn.
pub const read_budget: usize = 256 * 1024;
/// The most input held for a program that is not reading; more is dropped.
pub const max_pending: usize = 1 << 20;
/// The most one `read` asks for; a pty hands out a buffer at a time, so a bigger request would only wait for more.
const read_chunk: usize = 64 * 1024;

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
    /// The text the mouse selected; typing, pasting and a new size clear it.
    selection: ?term_select.Selection = null,
    /// The click count and drag state of this terminal's mouse selection, kept apart from the file panes' `Mouse`.
    mouse: keymap.Mouse = .{},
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
        const parts = try spawn.open(spawn.ctx, gpa, io, cols, rows);
        errdefer parts.pty.destroy();
        errdefer parts.term.destroy();

        const s = try gpa.create(Session);
        errdefer gpa.destroy(s);
        s.* = .{ .id = @fromBackingInt(@intCast(t.next)), .pty = parts.pty, .term = parts.term, .cols = cols, .rows = rows };
        try t.list.append(gpa, s);
        t.next += 1;
        return s.id;
    }

    /// Ends the program if it runs and frees the terminal. An unknown id is nothing.
    pub fn close(t: *Terminals, gpa: std.mem.Allocator, id: Id) void {
        for (t.list.items, 0..) |s, i| {
            if (s.id != id) continue;
            _ = t.list.orderedRemove(i);
            freeSession(gpa, s);
            return;
        }
    }

    pub fn deinit(t: *Terminals, gpa: std.mem.Allocator) void {
        for (t.list.items) |s| freeSession(gpa, s);
        t.list.deinit(gpa);
        t.list = .empty;
    }

    pub fn get(t: *const Terminals, id: Id) ?*Session {
        for (t.list.items) |s| if (s.id == id) return s;
        return null;
    }

    pub fn count(t: *const Terminals) usize {
        return t.list.items.len;
    }

    /// For every terminal: writes what is pending, reads up to `read_budget`, feeds the emulator and writes its replies back; marks the ended
    /// ones. True when any screen may have changed or a terminal ended. A failing read or write ends that terminal; it is never an error.
    pub fn poll(t: *Terminals, gpa: std.mem.Allocator) bool {
        var changed = false;
        for (t.list.items) |s| {
            if (s.ended) continue;

            var budget = read_budget;
            var buf: [read_chunk]u8 = undefined;
            while (budget > 0) {
                const n = s.pty.read(buf[0..@min(buf.len, budget)]) catch {
                    // Closed: the last bytes are in; anything else: the pty is unusable.
                    s.ended = true;
                    changed = true;
                    break;
                };
                if (n == 0) break;
                s.term.feed(buf[0..n]);
                budget -|= n;
                changed = true;
            }
            if (s.ended) continue;

            const reply = s.term.takeReply();
            if (reply.len > 0) queue(s, gpa, reply) catch |e| switch (e) {
                error.WriteFailed => {
                    s.ended = true;
                    changed = true;
                },
                // A terminal whose reply could not be kept still shows its screen; the reply is lost.
                error.OutOfMemory => {},
            };
            if (s.ended) continue;

            if (!flushPending(s)) {
                s.ended = true;
                changed = true;
            }
        }
        return changed;
    }

    /// Keys or text for the program: written now as far as the pty takes it, the rest kept in order (up to `max_pending`). A view scrolled
    /// into the history returns to the live screen. Unknown or ended id: nothing.
    pub fn send(t: *Terminals, gpa: std.mem.Allocator, id: Id, bytes: []const u8) !void {
        const s = t.get(id) orelse return;
        if (s.ended) return;
        s.selection = null;
        if (bytes.len == 0) return;
        s.term.scroll(std.math.maxInt(i32));
        _ = flushPending(s);
        queue(s, gpa, bytes) catch |e| switch (e) {
            // The program is gone: what it cannot take is dropped.
            error.WriteFailed => {},
            error.OutOfMemory => return error.OutOfMemory,
        };
    }

    /// The clipboard's text. Line ends become `\r`. When the program asked for bracketed paste it is wrapped in `ESC[200~`/`ESC[201~`, and any
    /// `ESC` in the text is dropped so that the text cannot close the bracket and be run as typed.
    pub fn paste(t: *Terminals, gpa: std.mem.Allocator, id: Id, text: []const u8) !void {
        const s = t.get(id) orelse return;
        if (s.ended) return;
        s.selection = null;
        const bracketed = s.term.modes().bracketed_paste;

        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(gpa);
        try out.ensureTotalCapacity(gpa, text.len + 16);
        if (bracketed) try out.appendSlice(gpa, "\x1b[200~");
        var i: usize = 0;
        while (i < text.len) : (i += 1) {
            const c = text[i];
            if (bracketed and c == 0x1b) continue;
            if (c == '\r') {
                try out.append(gpa, '\r');
                if (i + 1 < text.len and text[i + 1] == '\n') i += 1;
            } else if (c == '\n') {
                try out.append(gpa, '\r');
            } else {
                try out.append(gpa, c);
            }
        }
        if (bracketed) try out.appendSlice(gpa, "\x1b[201~");
        try t.send(gpa, id, out.items);
    }

    /// The pane's size in cells. Tells the pty and the emulator only when it changed; a zero is ignored.
    pub fn resize(t: *Terminals, id: Id, cols: u16, rows: u16) void {
        const s = t.get(id) orelse return;
        if (cols == 0 or rows == 0) return;
        if (s.cols == cols and s.rows == rows) return;
        s.selection = null;
        s.cols = cols;
        s.rows = rows;
        s.pty.resize(cols, rows) catch {};
        s.term.resize(cols, rows) catch {};
    }

    /// The descriptors to wake on, into `out`; how many were written.
    pub fn watchFds(t: *const Terminals, out: []i32) usize {
        var n: usize = 0;
        for (t.list.items) |s| {
            if (s.ended) continue;
            const fd = s.pty.fd() orelse continue;
            if (n == out.len) break;
            out[n] = fd;
            n += 1;
        }
        return n;
    }

    /// One terminal that has ended, for the host to close its pane and then `close` it; null when none.
    pub fn ended(t: *const Terminals) ?Id {
        for (t.list.items) |s| if (s.ended) return s.id;
        return null;
    }
};

fn freeSession(gpa: std.mem.Allocator, s: *Session) void {
    s.pending.deinit(gpa);
    s.pty.destroy();
    s.term.destroy();
    gpa.destroy(s);
}

/// Writes as much of the pending input as the pty takes, keeping the rest in order. False when the write failed.
fn flushPending(s: *Session) bool {
    var off: usize = 0;
    var ok = true;
    while (off < s.pending.items.len) {
        const n = s.pty.write(s.pending.items[off..]) catch {
            ok = false;
            break;
        };
        if (n == 0) break;
        off += @min(n, s.pending.items.len - off);
    }
    if (off > 0) {
        const rest = s.pending.items.len - off;
        std.mem.copyForwards(u8, s.pending.items[0..rest], s.pending.items[off..]);
        s.pending.shrinkRetainingCapacity(rest);
    }
    return ok;
}

const QueueError = error{ WriteFailed, OutOfMemory };

/// Writes now when nothing is waiting (the common case for a keystroke), else adds to the queue in order. Never holds more than
/// `max_pending`; what does not fit is dropped.
fn queue(s: *Session, gpa: std.mem.Allocator, bytes: []const u8) QueueError!void {
    var left = bytes;
    if (s.pending.items.len == 0) {
        var off: usize = 0;
        while (off < left.len) {
            const n = s.pty.write(left[off..]) catch return error.WriteFailed;
            if (n == 0) break;
            off += @min(n, left.len - off);
        }
        left = left[off..];
    }
    if (left.len > 0) {
        const room = max_pending -| s.pending.items.len;
        const n = @min(room, left.len);
        if (n > 0) s.pending.appendSlice(gpa, left[0..n]) catch return error.OutOfMemory;
    }
}

/// The real way: the user's shell (`shell_path`) on a new pty in `cwd`, with the built-in emulator.
pub const Shell = struct {
    shell_path: []const u8,
    cwd: []const u8,

    pub fn spawn(s: *Shell) Spawn {
        return .{ .ctx = s, .open = start };
    }

    fn start(ctx: *anyopaque, gpa: std.mem.Allocator, io: std.Io, cols: u16, rows: u16) anyerror!Parts {
        const s: *Shell = @ptrCast(@alignCast(ctx));
        const pty = try term.spawn(gpa, .{ .argv = &.{s.shell_path}, .cwd = s.cwd, .cols = cols, .rows = rows });
        errdefer pty.destroy();
        const emu = try term.createTerm(gpa, io, .{ .cols = cols, .rows = rows });
        return .{ .pty = pty, .term = emu };
    }
};
