//! pty_posix: `pty.Pty` over forkpty(3). The child gets the slave side as its
//! controlling terminal; this side keeps the master, non-blocking. Linux (and
//! the other POSIX systems with `forkpty` in libc).
const std = @import("std");
const pty = @import("pty.zig");

const c = std.c;

const Winsize = extern struct { row: u16, col: u16, xpixel: u16 = 0, ypixel: u16 = 0 };
extern "c" fn forkpty(master: *c_int, name: ?[*]u8, termios: ?*const anyopaque, ws: ?*const Winsize) c_int;
extern "c" fn execvpe(file: [*:0]const u8, argv: [*:null]const ?[*:0]const u8, envp: [*:null]const ?[*:0]const u8) c_int;
extern "c" fn chdir(path: [*:0]const u8) c_int;
extern "c" fn _exit(status: c_int) noreturn;
extern "c" fn tcgetpgrp(fd: c_int) c_int;

// The system's own values, not Linux's written out: they differ between operating systems (and
// between Linux architectures: the ioctl numbers on PowerPC and MIPS are not x86's).
const TIOCSWINSZ: c_ulong = @intCast(c.T.IOCSWINSZ);
const O_NONBLOCK: c_int = @bitCast(c.O{ .NONBLOCK = true });
const F_GETFL: c_int = c.F.GETFL;
const F_SETFL: c_int = c.F.SETFL;
const F_SETFD: c_int = c.F.SETFD;
const FD_CLOEXEC: c_int = c.FD_CLOEXEC;
const WNOHANG: c_int = c.W.NOHANG;

const Posix = struct {
    gpa: std.mem.Allocator,
    master: c_int,
    pid: c_int,
    done: ?pty.Exit = null,

    const table: pty.VTable = .{
        .destroy = destroy,
        .read = read,
        .write = write,
        .resize = resize,
        .fd = fd,
        .exit = exit,
        .kill = kill,
        .busy = busy,
    };

    fn me(ctx: *anyopaque) *Posix {
        return @ptrCast(@alignCast(ctx));
    }

    fn destroy(ctx: *anyopaque) void {
        const self = me(ctx);
        _ = c.close(self.master);
        if (self.done == null) {
            // Closing the master hangs the child up; make sure, then reap it so
            // no zombie is left behind.
            _ = c.kill(self.pid, .HUP);
            var status: c_int = 0;
            if (c.waitpid(self.pid, &status, WNOHANG) == 0) {
                _ = c.kill(self.pid, .KILL);
                _ = c.waitpid(self.pid, &status, 0);
            }
        }
        self.gpa.destroy(self);
    }

    fn read(ctx: *anyopaque, buf: []u8) pty.ReadError!usize {
        const self = me(ctx);
        while (true) {
            const n = c.read(self.master, buf.ptr, buf.len);
            if (n > 0) return @intCast(n);
            if (n == 0) return error.Closed;
            switch (std.posix.errno(n)) {
                .INTR => continue,
                .AGAIN => return 0,
                // Linux reports a closed slave as EIO, after the output is drained.
                .IO => return error.Closed,
                else => return error.ReadFailed,
            }
        }
    }

    fn write(ctx: *anyopaque, bytes: []const u8) anyerror!usize {
        const self = me(ctx);
        var done: usize = 0;
        while (done < bytes.len) {
            const n = c.write(self.master, bytes[done..].ptr, bytes.len - done);
            if (n > 0) {
                done += @intCast(n);
                continue;
            }
            switch (std.posix.errno(n)) {
                .INTR => continue,
                .AGAIN => break,
                else => return if (done > 0) done else error.WriteFailed,
            }
        }
        return done;
    }

    fn resize(ctx: *anyopaque, cols: u16, rows: u16) anyerror!void {
        const ws: Winsize = .{ .row = rows, .col = cols };
        if (c.ioctl(me(ctx).master, TIOCSWINSZ, @intFromPtr(&ws)) != 0) return error.ResizeFailed;
    }

    fn fd(ctx: *anyopaque) ?i32 {
        return me(ctx).master;
    }

    fn exit(ctx: *anyopaque) ?pty.Exit {
        const self = me(ctx);
        if (self.done) |d| return d;
        var status: c_int = 0;
        const r = c.waitpid(self.pid, &status, WNOHANG);
        if (r != self.pid) return null;
        const u: u32 = @bitCast(status);
        self.done = if (u & 0x7f == 0)
            .{ .code = @intCast((u >> 8) & 0xff) }
        else
            .{ .signal = @intCast(u & 0x7f) };
        return self.done;
    }

    fn kill(ctx: *anyopaque) void {
        const self = me(ctx);
        if (self.done == null) _ = c.kill(self.pid, .HUP);
    }

    /// The child leads its own process group (forkpty made it a session leader), so the shell is in the foreground while
    /// it waits at a prompt; a job it starts takes the foreground into its own group.
    fn busy(ctx: *anyopaque) bool {
        const self = me(ctx);
        if (self.done != null) return false;
        const fg = tcgetpgrp(self.master);
        return fg > 0 and fg != self.pid;
    }
};

/// Starts `opts.argv` on a new pty. Free it with `Pty.destroy`. Fails when the
/// pty cannot be made; a program that cannot be started shows as exit code 127.
pub fn spawn(gpa: std.mem.Allocator, opts: pty.SpawnOptions) !pty.Pty {
    if (opts.argv.len == 0) return error.NoProgram;

    // Everything the child needs is built here: after fork it must not allocate.
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const argv = try arena.allocSentinel(?[*:0]const u8, opts.argv.len, null);
    for (opts.argv, 0..) |a, i| argv[i] = (try arena.dupeSentinel(u8, a, 0)).ptr;

    var env: std.ArrayList(?[*:0]const u8) = .empty;
    if (opts.env) |entries| {
        for (entries) |e| try addEnv(arena, &env, e);
    } else {
        var p = c.environ;
        while (p[0]) |entry| : (p += 1) try addEnv(arena, &env, std.mem.span(entry));
    }
    try env.append(arena, "TERM=xterm-256color");
    try env.append(arena, "COLORTERM=truecolor");
    try env.append(arena, null);
    const envp: [*:null]const ?[*:0]const u8 = @ptrCast(env.items.ptr);

    const cwd: ?[:0]const u8 = if (opts.cwd) |d| try arena.dupeSentinel(u8, d, 0) else null;

    const self = try gpa.create(Posix);
    errdefer gpa.destroy(self);

    const ws: Winsize = .{ .row = opts.rows, .col = opts.cols };
    var master: c_int = -1;
    const pid = forkpty(&master, null, null, &ws);
    if (pid < 0) return error.ForkptyFailed;
    if (pid == 0) {
        if (cwd) |d| _ = chdir(d.ptr);
        _ = execvpe(argv[0].?, argv, envp);
        _exit(127);
    }

    const flags = c.fcntl(master, F_GETFL);
    _ = c.fcntl(master, F_SETFL, flags | O_NONBLOCK);
    _ = c.fcntl(master, F_SETFD, FD_CLOEXEC);

    self.* = .{ .gpa = gpa, .master = master, .pid = pid };
    return .{ .ctx = self, .vtable = &Posix.table };
}

// Entries for TERM and COLORTERM are dropped: `spawn` sets them last.
fn addEnv(arena: std.mem.Allocator, list: *std.ArrayList(?[*:0]const u8), entry: []const u8) !void {
    if (std.mem.startsWith(u8, entry, "TERM=") or std.mem.startsWith(u8, entry, "COLORTERM=")) return;
    try list.append(arena, (try arena.dupeSentinel(u8, entry, 0)).ptr);
}

fn sleepMs(ms: u32) void {
    var ts: c.timespec = .{ .sec = 0, .nsec = @as(isize, ms) * 1_000_000 };
    _ = c.nanosleep(&ts, null);
}

/// Reads until `needle` shows up or about two seconds pass.
fn readUntil(p: pty.Pty, out: *std.ArrayList(u8), needle: []const u8) !bool {
    var buf: [256]u8 = undefined;
    var tries: u32 = 0;
    while (tries < 400) : (tries += 1) {
        const n = p.read(&buf) catch |e| switch (e) {
            error.Closed => return std.mem.indexOf(u8, out.items, needle) != null,
            else => return e,
        };
        if (n > 0) try out.appendSlice(std.testing.allocator, buf[0..n]);
        if (std.mem.indexOf(u8, out.items, needle) != null) return true;
        if (n == 0) sleepMs(5);
    }
    return false;
}

test "output, exit code and a closed pty" {
    const p = try spawn(std.testing.allocator, .{ .argv = &.{ "/bin/sh", "-c", "printf hello; exit 3" } });
    defer p.destroy();
    var got: std.ArrayList(u8) = .empty;
    defer got.deinit(std.testing.allocator);
    try std.testing.expect(try readUntil(p, &got, "hello"));
    var tries: u32 = 0;
    while (p.exit() == null and tries < 400) : (tries += 1) sleepMs(5);
    try std.testing.expectEqual(pty.Exit{ .code = 3 }, p.exit().?);
}

test "keys go in, the terminal echoes them back, and the size is the pane's" {
    const p = try spawn(std.testing.allocator, .{
        .argv = &.{ "/bin/sh", "-c", "stty size; cat" },
        .cols = 100,
        .rows = 30,
    });
    defer p.destroy();
    var got: std.ArrayList(u8) = .empty;
    defer got.deinit(std.testing.allocator);
    try std.testing.expect(try readUntil(p, &got, "30 100"));

    try std.testing.expectEqual(@as(usize, 4), try p.write("abc\n"));
    try std.testing.expect(try readUntil(p, &got, "abc\r\nabc"));

    try p.resize(60, 10);
}

test "TERM is set and the working directory is honoured" {
    const p = try spawn(std.testing.allocator, .{
        .argv = &.{ "/bin/sh", "-c", "echo $TERM $COLORTERM; pwd" },
        .cwd = "/tmp",
        .env = &.{ "TERM=dumb", "PATH=/usr/bin:/bin" },
    });
    defer p.destroy();
    var got: std.ArrayList(u8) = .empty;
    defer got.deinit(std.testing.allocator);
    try std.testing.expect(try readUntil(p, &got, "/tmp"));
    try std.testing.expect(std.mem.indexOf(u8, got.items, "xterm-256color truecolor") != null);
}

test "a job the interactive shell runs makes the pty busy; the prompt does not" {
    // interactive, as a terminal pane's shell is: it keeps each job in a group of its own (job control)
    const p = try spawn(std.testing.allocator, .{
        .argv = &.{ "/bin/sh", "-i" },
        .env = &.{ "PS1=$ ", "PATH=/usr/bin:/bin", "TERM=dumb" },
    });
    defer p.destroy();
    var got: std.ArrayList(u8) = .empty;
    defer got.deinit(std.testing.allocator);
    try std.testing.expect(try readUntil(p, &got, "$ "));
    try std.testing.expect(!p.busy());

    _ = try p.write("sleep 30\n");
    var tries: u32 = 0;
    while (!p.busy() and tries < 400) : (tries += 1) sleepMs(5);
    try std.testing.expect(p.busy());

    // Ctrl-C ends the job; the shell has the foreground again
    _ = try p.write("\x03");
    tries = 0;
    while (p.busy() and tries < 400) : (tries += 1) sleepMs(5);
    try std.testing.expect(!p.busy());
}

test "a program that is not there exits 127" {
    const p = try spawn(std.testing.allocator, .{ .argv = &.{"/no/such/program"} });
    defer p.destroy();
    var tries: u32 = 0;
    while (p.exit() == null and tries < 400) : (tries += 1) sleepMs(5);
    try std.testing.expectEqual(pty.Exit{ .code = 127 }, p.exit().?);
}
