//! The loop of a service program: it speaks the protocol on stdin and stdout and hands every message to the
//! service. A service is a value with the five members below; this file is the only place that knows about
//! the pipes, so a service is written, and tested, with no process (`handle` writes into a buffer, the test
//! decodes it).
//!
//!   codec: Codec                                  what messages are written in now; `hello` changes it
//!   handle(channel, message, *Writer) !void       one message from the host: answers it (and pushes whatever
//!                                                     it causes) into the buffer
//!   unreadable(channel, ?id, err, *Writer) !void  a frame that did not read; answer it when it carried an id
//!   tick(now_ms, *Writer) !?u32                   the clock's turn (milliseconds since start); how long
//!                                                     until the next, or null
//!   nextWake() ?u32                               how long the loop may sleep without the host speaking;
//!                                                     null: until it does
//!   watchFds(*[2]i32) []const i32                 (optional) descriptors to wake for besides stdin: a
//!                                                     foreign program's pipes
//!   done() bool                                   (optional) the service has ended of itself: what it wrote is
//!                                                     sent, then the program ends
//!   pump(*Writer) !void                           (optional) the foreign side's turn: called after every
//!                                                     wake
//!
//! The loop owns the `Reader` (frames cut from what was read, bounded), the output buffer and the clock; a
//! frame over the cap or that does not fit, a write that fails, the host closing stdin and a service that is
//! `done` end the program.
//! Windows has no `poll` on a pipe: there the loop asks `PeekNamedPipe` what waits and sleeps a few
//! milliseconds between looks (a program owns its loop, so it may sleep), so a service's clock runs there
//! too. A service's own descriptors cannot be waited on that way, so with `watchFds` or `pump` the sleep is
//! short and `pump` runs on every pass.
const std = @import("std");
const builtin = @import("builtin");
const protocol = @import("root.zig");

const mp = protocol.msgpack;
const codec = protocol.codec;
const Reader = protocol.reader.Reader;

/// What `Reader.drain` hands each message to: the service, and where it writes.
fn Pipe(comptime Service: type) type {
    return struct {
        service: *Service,
        out: *mp.Writer,
        reader: *Reader,
        failed: bool = false,

        const Self = @This();

        pub fn message(self: *Self, channel: protocol.Channel, m: protocol.Message) void {
            self.service.handle(channel, m, self.out) catch {
                self.failed = true; // out of memory or past the writer's limit: the connection ends
            };
            self.reader.codec = self.service.codec; // what `hello` named is what the next frames are in
        }

        pub fn unreadable(
            self: *Self,
            channel: protocol.Channel,
            id: ?protocol.Id,
            err: codec.DecodeError,
        ) void {
            self.service.unreadable(channel, id, err, self.out) catch {
                self.failed = true;
            };
        }
    };
}

const win = if (builtin.os.tag == .windows) struct {
    extern "kernel32" fn PeekNamedPipe(
        pipe: std.os.windows.HANDLE,
        buf: ?*anyopaque,
        size: u32,
        read: ?*u32,
        avail: ?*u32,
        left: ?*u32,
    ) callconv(.winapi) c_int;
} else struct {};

/// The longest a Windows pass sleeps when the service has descriptors or a `pump` of its own, which cannot be
/// waited on there.
const windows_poll_ms: u64 = 10;
/// The shortest sleep between two looks at stdin on Windows: the delay a message waits at worst, and an idle
/// service's only cost.
const windows_look_ms: u64 = 5;

/// Windows: whether stdin is readable (something waits, or the host has closed it, or it is not a pipe and a
/// read will wait for us), sleeping between looks until `wait_ms` (forever when negative) has passed or
/// `cap_ms` if the service needs a pass sooner.
fn waitInputWindows(io: std.Io, stdin: std.Io.File, wait_ms: i32, cap_ms: ?u64) bool {
    const began = std.Io.Clock.awake.now(io).nanoseconds;
    const limit_ns: ?i96 = if (wait_ms < 0) null else @as(i96, wait_ms) * std.time.ns_per_ms;
    while (true) {
        var avail: u32 = 0;
        if (win.PeekNamedPipe(
            stdin.handle,
            null,
            0,
            null,
            &avail,
            null,
        ) == 0) return true; // closed, or not a pipe: let the read say
        if (avail > 0) return true;
        const spent = std.Io.Clock.awake.now(io).nanoseconds - began;
        var left_ms: u64 = windows_look_ms;
        if (limit_ns) |l| {
            if (spent >= l) return false;
            left_ms = @min(left_ms, @as(u64, @intCast(@divTrunc(l - spent, std.time.ns_per_ms))) + 1);
        }
        if (cap_ms) |c| if (spent >= @as(i96, @intCast(c)) * std.time.ns_per_ms) return false;
        const pause: std.Io.Clock.Duration = .{
            .raw = .{ .nanoseconds = @intCast(left_ms * std.time.ns_per_ms) },
            .clock = .awake,
        };
        pause.sleep(io) catch return true;
    }
}

/// Waits until stdin (or one of `extra`) has something or `wait_ms` passes (forever when negative). Returns
/// whether stdin is readable.
fn waitInput(io: std.Io, stdin: std.Io.File, extra: []const i32, wait_ms: i32, own_loop: bool) !bool {
    if (builtin.os.tag == .windows)
        return waitInputWindows(io, stdin, wait_ms, if (own_loop) windows_poll_ms else null);
    var fds: [3]std.posix.pollfd = undefined;
    fds[0] = .{ .fd = stdin.handle, .events = std.posix.POLL.IN, .revents = 0 };
    var n: usize = 1;
    for (extra[0..@min(extra.len, 2)]) |fd| {
        fds[n] = .{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 };
        n += 1;
    }
    _ = try std.posix.poll(fds[0..n], wait_ms);
    return fds[0].revents != 0;
}

/// Serves `service` on stdin and stdout until the host closes stdin or a frame cannot be carried.
pub fn run(comptime Service: type, init: std.process.Init, service: *Service) void {
    const gpa = init.gpa;
    const io = init.io;
    const stdin = std.Io.File.stdin();
    const stdout = std.Io.File.stdout();
    var storage: [256 * 1024]u8 = undefined;
    var reader: Reader = .init(&storage);
    var out: mp.Writer = .{ .gpa = gpa };
    defer out.deinit();
    var scratch: [64 * 1024]u8 = undefined;
    var pipe: Pipe(Service) = .{ .service = service, .out = &out, .reader = &reader };
    const start = std.Io.Clock.awake.now(io).nanoseconds;

    while (true) {
        const wait_ms: i32 = if (service.nextWake()) |ms| @intCast(ms) else -1;
        var fd_buf: [2]i32 = undefined;
        const extra: []const i32 = if (@hasDecl(Service, "watchFds")) service.watchFds(&fd_buf) else &.{};
        const own_loop = @hasDecl(Service, "watchFds") or @hasDecl(Service, "pump");
        const ready = waitInput(io, stdin, extra, wait_ms, own_loop) catch return;
        const now_ms: u64 = @intCast(
            @divTrunc(std.Io.Clock.awake.now(io).nanoseconds - start, std.time.ns_per_ms),
        );
        if (ready) {
            const room = reader.spare();
            if (room.len == 0) return;
            const n = stdin.readStreaming(io, &.{room}) catch return;
            if (n == 0) return; // the host closed our stdin
            reader.filled(n);
            if (reader.drain(&scratch, &pipe) != null) return;
            if (pipe.failed) return;
        }
        if (@hasDecl(Service, "pump")) service.pump(&out) catch return;
        _ = service.tick(now_ms, &out) catch return;
        if (out.bytes().len > 0) {
            stdout.writeStreamingAll(io, out.bytes()) catch return;
            out.clear();
        }
        if (@hasDecl(Service, "done")) {
            if (service.done()) return;
        }
    }
}
