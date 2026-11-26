//! pty: a program running on a pseudo-terminal, as far as a terminal pane cares:
//! bytes in, bytes out, a size, an exit. `Pty` is a handle over any
//! implementation (a context pointer and a table of functions, as `term` does for
//! the emulator); this file imports no operating system API. `pty_posix.zig` is
//! the Linux one; a ConPTY one would be a second file of that shape.
//!
//! Nothing here blocks: `read` returns what is waiting (maybe nothing) and
//! `write` returns how much went in. The loop is woken by `fd` becoming
//! readable (see `watch`) and then drains `read`.
const std = @import("std");

pub const SpawnOptions = struct {
    /// The program and its arguments; `argv[0]` is looked up on PATH.
    argv: []const []const u8,
    cwd: ?[]const u8 = null,
    /// "NAME=value" entries; null inherits this process's environment. Either way
    /// TERM and COLORTERM are set for a terminal that does colour.
    env: ?[]const []const u8 = null,
    cols: u16 = 80,
    rows: u16 = 24,
    /// Called from another thread when output arrives, where the platform has no
    /// descriptor to watch (a ConPTY reads on its own thread).
    wake: ?*const fn (ctx: ?*anyopaque) void = null,
    wake_ctx: ?*anyopaque = null,
};

pub const Exit = union(enum) {
    /// The program ended with this status.
    code: u8,
    /// The program was killed by this signal.
    signal: u8,
};

pub const ReadError = error{
    /// The program closed its end and everything it wrote has been read.
    Closed,
    ReadFailed,
};

pub const VTable = struct {
    destroy: *const fn (ctx: *anyopaque) void,
    read: *const fn (ctx: *anyopaque, buf: []u8) ReadError!usize,
    write: *const fn (ctx: *anyopaque, bytes: []const u8) anyerror!usize,
    resize: *const fn (ctx: *anyopaque, cols: u16, rows: u16) anyerror!void,
    fd: *const fn (ctx: *anyopaque) ?i32,
    exit: *const fn (ctx: *anyopaque) ?Exit,
    kill: *const fn (ctx: *anyopaque) void,
    busy: *const fn (ctx: *anyopaque) bool,
};

pub const Pty = struct {
    ctx: *anyopaque,
    vtable: *const VTable,

    /// Ends the program if it still runs, closes the pty and frees the handle.
    pub fn destroy(self: Pty) void {
        self.vtable.destroy(self.ctx);
    }

    /// What the program has written, up to `buf.len` bytes; 0 when there is
    /// nothing right now.
    pub fn read(self: Pty, buf: []u8) ReadError!usize {
        return self.vtable.read(self.ctx, buf);
    }

    /// Keys for the program. Returns how many bytes were taken; fewer than
    /// `bytes.len` means the pty is full, try the rest later.
    pub fn write(self: Pty, bytes: []const u8) !usize {
        return self.vtable.write(self.ctx, bytes);
    }

    /// Whether a program other than the one started runs on the pty now (a job the shell has in the foreground). False
    /// both at a prompt and where the platform cannot tell.
    pub fn busy(self: Pty) bool {
        return self.vtable.busy(self.ctx);
    }

    /// Tells the program its window changed (it gets SIGWINCH). A zero size is ignored.
    pub fn resize(self: Pty, cols: u16, rows: u16) !void {
        if (cols == 0 or rows == 0) return;
        try self.vtable.resize(self.ctx, cols, rows);
    }

    /// The descriptor to give `watch.add`, where the platform has one.
    pub fn fd(self: Pty) ?i32 {
        return self.vtable.fd(self.ctx);
    }

    /// How the program ended; null while it runs. Once known, it stays known.
    pub fn exit(self: Pty) ?Exit {
        return self.vtable.exit(self.ctx);
    }

    /// Asks the program to end (hangup, as closing a terminal window does).
    pub fn kill(self: Pty) void {
        self.vtable.kill(self.ctx);
    }
};

test "a zero size never reaches the implementation" {
    const S = struct {
        var resized: bool = false;
        fn no(_: *anyopaque) void {}
        fn rd(_: *anyopaque, _: []u8) ReadError!usize {
            return 0;
        }
        fn wr(_: *anyopaque, b: []const u8) anyerror!usize {
            return b.len;
        }
        fn rs(_: *anyopaque, _: u16, _: u16) anyerror!void {
            resized = true;
        }
        fn fdf(_: *anyopaque) ?i32 {
            return null;
        }
        fn ex(_: *anyopaque) ?Exit {
            return .{ .code = 0 };
        }
        fn idle(_: *anyopaque) bool {
            return false;
        }
        const table: VTable = .{ .destroy = no, .read = rd, .write = wr, .resize = rs, .fd = fdf, .exit = ex, .kill = no, .busy = idle };
    };
    var x: u8 = 0;
    const p: Pty = .{ .ctx = &x, .vtable = &S.table };
    try p.resize(0, 24);
    try std.testing.expect(!S.resized);
    try p.resize(80, 24);
    try std.testing.expect(S.resized);
    try std.testing.expectEqual(@as(usize, 3), try p.write("abc"));
    try std.testing.expectEqual(Exit{ .code = 0 }, p.exit().?);
}
