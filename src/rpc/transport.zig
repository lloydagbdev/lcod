//! Ported from the author's fcod.
//! transport: one protocol process and its pipes, driven from the
//! caller's thread. There is no reader thread: `pump` asks the OS whether the
//! server has written anything (`poll`, zero timeout), reads what is there and
//! writes what the pipe will take, and returns at once. The frame loop calls it
//! every frame.
//!
//! Reads and writes never block because each only happens after `poll` said it
//! would not (a write is cut to PIPE_BUF so a nearly full pipe cannot stall it).
//! Windows has no `poll` for pipes; there `PeekNamedPipe` says how many bytes
//! wait in the server's pipe, which is the same question ("is a read going to
//! block?"). Writes are chopped small for the same reason. One difference: a
//! Windows write cannot ask first whether the pipe has room, so a server that
//! stopped reading can stall a write; the server reads continuously, and the
//! chunk is small.
const std = @import("std");
const builtin = @import("builtin");
const frame = @import("frame.zig");
const program = @import("program.zig");

/// The one Win32 call the transport needs (only referenced on Windows).
const win = struct {
    extern "kernel32" fn PeekNamedPipe(
        pipe: std.os.windows.HANDLE,
        buffer: ?*anyopaque,
        buffer_size: u32,
        bytes_read: ?*u32,
        total_avail: ?*u32,
        left_this_message: ?*u32,
    ) callconv(.winapi) i32;

    /// How many bytes the pipe behind `handle` takes right now without blocking the writer (the Windows answer to POLLOUT),
    /// or null when the system cannot say (then the caller writes a small chunk as before).
    fn writeRoom(handle: std.os.windows.HANDLE) ?usize {
        var iosb: std.os.windows.IO_STATUS_BLOCK = undefined;
        var info: std.os.windows.FILE.PIPE.LOCAL_INFORMATION = undefined;
        const rc = std.os.windows.ntdll.NtQueryInformationFile(handle, &iosb, &info, @sizeOf(@TypeOf(info)), .PipeLocal);
        if (rc != .SUCCESS) return null;
        return info.WriteQuotaAvailable;
    }
};

pub const Transport = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    child: std.process.Child,
    framer: frame.Framer,
    mode: frame.Mode = .content_length,
    /// Framed bytes not yet written; `out_off` of them are.
    out: std.ArrayListUnmanaged(u8) = .empty,
    out_off: usize = 0,
    /// The server closed its end or a pipe broke: nothing more will come.
    eof: bool = false,
    /// The first bytes of the program's standard error (`stderr_keep` of them at most), and how many they are.
    /// POSIX only: Windows opens no pipe for it yet, and these stay empty.
    err: [stderr_keep]u8 = undefined,
    err_len: usize = 0,
    /// The standard error pipe reached its end (or cannot be read): nothing more will come.
    err_eof: bool = false,

    /// How many bytes of the program's standard error are kept (the first ones: the first line is what says why a program died). The rest is read and dropped so the program never
    /// blocks on a full pipe.
    pub const stderr_keep: usize = 4096;

    /// Writes of at most this many bytes are atomic and cannot block after POLLOUT.
    const write_chunk = 4096;
    /// What is written to a Windows pipe that reports no room while the server has nothing waiting for us.
    const small_write = 512;

    /// Spawns `argv` in `cwd` with pipes on stdin, stdout and (POSIX) stderr; Windows leaves stderr ignored.
    /// `environ` is the environment snapshot taken at process start (see
    /// `main.zig`): the windowing libraries edit the live one.
    pub fn start(
        gpa: std.mem.Allocator,
        io: std.Io,
        argv: []const []const u8,
        cwd: []const u8,
        environ: ?*const std.process.Environ.Map,
    ) !Transport {
        return startWith(gpa, io, argv, cwd, environ, .content_length);
    }

    /// `start` for a protocol that cuts its messages another way (`frame.Mode`).
    pub fn startWith(
        gpa: std.mem.Allocator,
        io: std.Io,
        argv: []const []const u8,
        cwd: []const u8,
        environ: ?*const std.process.Environ.Map,
        mode: frame.Mode,
    ) !Transport {
        // a server that is not installed is refused here: spawning it would leave a zombie (see program.zig)
        if (argv.len == 0 or !program.available(io, argv[0], environ)) return error.FileNotFound;
        const child = try std.process.spawn(io, .{
            .argv = argv,
            .cwd = .{ .path = cwd },
            .environ_map = environ,
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = if (builtin.os.tag == .windows) .ignore else .pipe,
            // Windows: no console window flashing up (and taking the focus) behind a GUI program
            .create_no_window = true,
        });
        return .{ .gpa = gpa, .io = io, .child = child, .framer = frame.Framer.initMode(gpa, mode), .mode = mode };
    }

    pub fn deinit(self: *Transport) void {
        self.child.kill(self.io);
        self.framer.deinit();
        self.out.deinit(self.gpa);
    }

    /// Frames `body` and queues it; `pump` writes it.
    pub fn send(self: *Transport, body: []const u8) !void {
        if (self.eof) return error.ServerGone;
        const framed = try frame.encode(self.gpa, self.mode, body);
        defer self.gpa.free(framed);
        try self.out.appendSlice(self.gpa, framed);
    }

    /// What the program has written on its standard error so far: at most `stderr_keep` bytes, the first ones, any bytes. Valid until the next `pump`. Empty on Windows (not read there yet).
    pub fn stderrText(self: *const Transport) []const u8 {
        return self.err[0..self.err_len];
    }

    /// The next complete message from the server (valid until the next `pump`
    /// or `next`), null when none is waiting.
    pub fn next(self: *Transport) !?[]const u8 {
        return self.framer.next();
    }

    /// The descriptors a host may sleep on until the program has something to say: its standard output, and its standard error while
    /// that is open. Empty on Windows and once the program is gone (a closed pipe stays readable and would keep a host awake).
    /// `out` holds them; the slice is the used part.
    pub fn watchFds(self: *const Transport, out: *[2]i32) []const i32 {
        if (builtin.os.tag == .windows or self.eof) return out[0..0];
        var n: usize = 0;
        if (self.child.stdout) |f| {
            out[n] = f.handle;
            n += 1;
        }
        if (!self.err_eof) if (self.child.stderr) |f| {
            out[n] = f.handle;
            n += 1;
        };
        return out[0..n];
    }

    /// Whether anything is still queued to go out.
    pub fn sending(self: *const Transport) bool {
        return self.out_off < self.out.items.len;
    }

    /// One non-blocking round of I/O: write what the pipe takes, read what is
    /// there. Cheap when idle (one `poll`).
    pub fn pump(self: *Transport) void {
        if (self.eof) return;
        if (builtin.os.tag == .windows) return self.pumpWindows();
        const in_f = self.child.stdin orelse return self.fail();
        const out_f = self.child.stdout orelse return self.fail();
        const POLL = std.posix.POLL;

        var rounds: usize = 0;
        while (rounds < 64) : (rounds += 1) {
            const want_write = self.sending();
            const err_f = if (self.err_eof) null else self.child.stderr;
            var fds = [3]std.posix.pollfd{
                .{ .fd = out_f.handle, .events = POLL.IN, .revents = 0 },
                .{ .fd = in_f.handle, .events = if (want_write) POLL.OUT else 0, .revents = 0 },
                .{ .fd = if (err_f) |f| f.handle else -1, .events = POLL.IN, .revents = 0 },
            };
            const n = std.posix.poll(fds[0..if (err_f != null) 3 else 2], 0) catch return self.fail();
            if (n == 0) return;
            var progressed = false;

            if (fds[0].revents & (POLL.IN | POLL.HUP | POLL.ERR) != 0) {
                var buf: [16 * 1024]u8 = undefined;
                const got = out_f.readStreaming(self.io, &.{&buf}) catch 0;
                if (got == 0) {
                    // The program is gone: the last of what it said on standard error is still in its pipe, and this is the
                    // last chance to read it (`pump` returns for good after `fail`).
                    self.drainErr();
                    return self.fail();
                }
                self.framer.push(buf[0..got]) catch return self.fail();
                progressed = true;
            }
            if (err_f) |f| {
                if (fds[2].revents & (POLL.IN | POLL.HUP | POLL.ERR) != 0) {
                    _ = self.readErr(f);
                    progressed = true;
                }
            }
            if (want_write) {
                if (fds[1].revents & (POLL.ERR | POLL.HUP) != 0) return self.fail();
                if (fds[1].revents & POLL.OUT != 0) {
                    const rest = self.out.items[self.out_off..];
                    const chunk = rest[0..@min(rest.len, write_chunk)];
                    in_f.writeStreamingAll(self.io, chunk) catch return self.fail();
                    self.out_off += chunk.len;
                    if (self.out_off == self.out.items.len) {
                        self.out.clearRetainingCapacity();
                        self.out_off = 0;
                    }
                    progressed = true;
                }
            }
            if (!progressed) return;
        }
    }

    /// Reads what the standard error pipe has now, keeping the first `stderr_keep` bytes and dropping the rest, so a program
    /// that writes more than the pipe holds never blocks on it. False when there was nothing (or the pipe ended).
    fn readErr(self: *Transport, f: std.Io.File) bool {
        if (self.err_eof) return false;
        var buf: [16 * 1024]u8 = undefined;
        const got = f.readStreaming(self.io, &.{&buf}) catch {
            self.err_eof = true;
            return false;
        };
        if (got == 0) {
            self.err_eof = true;
            return false;
        }
        const room = stderr_keep - self.err_len;
        const keep = @min(room, got);
        @memcpy(self.err[self.err_len..][0..keep], buf[0..keep]);
        self.err_len += keep;
        return true;
    }

    /// Reads the standard error pipe until it is empty when the program has gone (stdout reached its end): what is left in it
    /// is the last thing it said, and nothing will read it again. Bounded, so a descendant that keeps the pipe open cannot
    /// hold the editor.
    fn drainErr(self: *Transport) void {
        const POLL = std.posix.POLL;
        var rounds: usize = 0;
        while (!self.err_eof and rounds < 64) : (rounds += 1) {
            const f = self.child.stderr orelse {
                self.err_eof = true;
                return;
            };
            var fds = [1]std.posix.pollfd{.{ .fd = f.handle, .events = POLL.IN, .revents = 0 }};
            const n = std.posix.poll(&fds, 0) catch {
                self.err_eof = true;
                return;
            };
            if (n == 0) return;
            if (fds[0].revents & (POLL.IN | POLL.HUP | POLL.ERR) == 0) return;
            if (!self.readErr(f)) return;
        }
    }

    /// The Windows round: read what `PeekNamedPipe` says is waiting, write a chunk.
    fn pumpWindows(self: *Transport) void {
        const in_f = self.child.stdin orelse return self.fail();
        const out_f = self.child.stdout orelse return self.fail();
        var rounds: usize = 0;
        while (rounds < 64) : (rounds += 1) {
            var progressed = false;
            var avail: u32 = 0;
            if (win.PeekNamedPipe(out_f.handle, null, 0, null, &avail, null) == 0) return self.fail();
            if (avail > 0) {
                var buf: [16 * 1024]u8 = undefined;
                const got = out_f.readStreaming(self.io, &.{&buf}) catch 0;
                if (got == 0) return self.fail();
                self.framer.push(buf[0..got]) catch return self.fail();
                progressed = true;
            }
            if (self.sending()) {
                const rest = self.out.items[self.out_off..];
                // A write into a full pipe blocks until the server reads, and a server stuck writing its own full pipe to us
                // never does: both would wait on each other. The pipe's free room is the answer when it says there is some. It
                // also says 0 for a pipe nobody has filled (the quota is not given back), so then the other side decides: a
                // server with nothing waiting for us is not stuck writing, so it will read what we write; one with output
                // waiting may be, and we read that first.
                var room = win.writeRoom(in_f.handle) orelse write_chunk;
                if (room == 0) {
                    var waiting: u32 = 0;
                    if (win.PeekNamedPipe(out_f.handle, null, 0, null, &waiting, null) == 0) return self.fail();
                    room = if (waiting == 0) small_write else 0;
                }
                const chunk = rest[0..@min(rest.len, @min(room, write_chunk))];
                if (chunk.len > 0) {
                    in_f.writeStreamingAll(self.io, chunk) catch return self.fail();
                    self.out_off += chunk.len;
                    if (self.out_off == self.out.items.len) {
                        self.out.clearRetainingCapacity();
                        self.out_off = 0;
                    }
                    progressed = true;
                }
            }
            if (!progressed) return;
        }
    }

    fn fail(self: *Transport) void {
        self.eof = true;
    }
};

// ---------------------------------------------------------------- tests

const testing = std.testing;

fn sleepMs(io: std.Io, ms: u64) void {
    const d: std.Io.Clock.Duration = .{ .raw = .{ .nanoseconds = @intCast(ms * std.time.ns_per_ms) }, .clock = .awake };
    d.sleep(io) catch {};
}

test "a message sent to `cat` comes straight back, framed and reassembled" {
    var t = Transport.start(testing.allocator, testing.io, &.{"cat"}, ".", null) catch return error.SkipZigTest;
    defer t.deinit();
    try t.send("{\"a\":1}");
    try t.send("{\"bb\":22}");
    var got: usize = 0;
    var tries: usize = 0;
    while (got < 2 and tries < 400) : (tries += 1) {
        t.pump();
        while (try t.next()) |body| {
            if (got == 0) try testing.expectEqualStrings("{\"a\":1}", body) else try testing.expectEqualStrings("{\"bb\":22}", body);
            got += 1;
        }
        if (got < 2) sleepMs(testing.io, 5);
    }
    try testing.expectEqual(@as(usize, 2), got);
    try testing.expect(!t.sending());
    try testing.expect(!t.eof);
}

test "pump returns at once when there is nothing to do" {
    var t = Transport.start(testing.allocator, testing.io, &.{"cat"}, ".", null) catch return error.SkipZigTest;
    defer t.deinit();
    for (0..1000) |_| t.pump(); // would hang if any of it blocked
    try testing.expect((try t.next()) == null);
}

test "a large message goes through in chunks without blocking" {
    var t = Transport.start(testing.allocator, testing.io, &.{"cat"}, ".", null) catch return error.SkipZigTest;
    defer t.deinit();
    const big = try testing.allocator.alloc(u8, 1 << 20);
    defer testing.allocator.free(big);
    @memset(big, 'x');
    try t.send(big);
    var done = false;
    var tries: usize = 0;
    while (!done and tries < 4000) : (tries += 1) {
        t.pump();
        if (try t.next()) |body| {
            try testing.expectEqual(big.len, body.len);
            done = true;
        } else sleepMs(testing.io, 1);
    }
    try testing.expect(done);
}

test "a server that exits is noticed" {
    var t = Transport.start(testing.allocator, testing.io, if (builtin.os.tag == .windows) &.{ "cmd", "/c", "exit 0" } else &.{"true"}, ".", null) catch return error.SkipZigTest;
    defer t.deinit();
    var tries: usize = 0;
    while (!t.eof and tries < 400) : (tries += 1) {
        t.pump();
        sleepMs(testing.io, 5);
    }
    try testing.expect(t.eof);
}

test "a program that is not there fails to start" {
    try testing.expect(std.meta.isError(Transport.start(testing.allocator, testing.io, &.{"definitely-not-a-language-server-xyz"}, ".", null)));
}

fn pumpUntilEof(t: *Transport) !void {
    var tries: usize = 0;
    while (!t.eof and tries < 600) : (tries += 1) {
        t.pump();
        sleepMs(testing.io, 5);
    }
    try testing.expect(t.eof);
}

test "what a program says on its standard error is kept, and its first line is there when it dies" {
    if (builtin.os.tag == .windows) return error.SkipZigTest; // standard error is not read on Windows yet
    var t = Transport.start(testing.allocator, testing.io, &.{ "sh", "-c", "echo 'boom: it broke' >&2; echo second >&2; exit 3" }, ".", null) catch return error.SkipZigTest;
    defer t.deinit();
    try pumpUntilEof(&t);
    try testing.expectEqualStrings("boom: it broke\nsecond\n", t.stderrText());
}

test "a program that writes a lot on standard error is neither blocked nor allowed to fill the memory, and its output still comes through" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    // a megabyte of standard error first, then `cat` for the protocol
    var t = Transport.start(testing.allocator, testing.io, &.{ "sh", "-c", "head -c 1000000 /dev/zero | tr '\\0' 'e' >&2; cat" }, ".", null) catch return error.SkipZigTest;
    defer t.deinit();
    try t.send("{\"a\":1}");
    var got = false;
    var tries: usize = 0;
    while (!got and tries < 1000) : (tries += 1) {
        t.pump();
        if (try t.next()) |msg| {
            try testing.expectEqualStrings("{\"a\":1}", msg);
            got = true;
        }
        sleepMs(testing.io, 5);
    }
    try testing.expect(got);
    try testing.expectEqual(Transport.stderr_keep, t.stderrText().len); // the first bytes, no more
    try testing.expect(t.stderrText()[0] == 'e');
}

test "a program that says nothing on standard error has nothing" {
    var t = Transport.start(testing.allocator, testing.io, if (builtin.os.tag == .windows) &.{ "cmd", "/c", "exit 0" } else &.{"true"}, ".", null) catch return error.SkipZigTest;
    defer t.deinit();
    try pumpUntilEof(&t);
    try testing.expectEqualStrings("", t.stderrText());
}

test "a running program has descriptors to sleep on and a finished one has none" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var t = Transport.start(testing.allocator, testing.io, &.{"cat"}, ".", null) catch return error.SkipZigTest;
    defer t.deinit();
    var buf: [2]i32 = undefined;
    const fds = t.watchFds(&buf);
    try testing.expect(fds.len >= 1);
    for (fds) |fd| try testing.expect(fd >= 0);
    t.eof = true;
    try testing.expectEqual(@as(usize, 0), t.watchFds(&buf).len);
}
