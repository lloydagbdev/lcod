//! Waking a window's wait from another thread (`window.wake`).
//!
//! The wait blocks in `poll` on the display connection; a self-pipe puts a
//! second descriptor in that poll. `signal` (any thread) writes a byte,
//! `drain` (the waiting thread) empties the pipe once it woke. Signals that
//! arrive together coalesce: one wake, however many writes. POSIX only; the
//! Windows window waits on an event of its own (`win32.zig`).
const std = @import("std");

var fds: [2]c_int = .{ -1, -1 };

fn setFlags(h: c_int) void {
    const fl = std.c.fcntl(h, std.c.F.GETFL, @as(c_int, 0));
    if (fl >= 0) {
        const nb: c_int = @bitCast(std.c.O{ .NONBLOCK = true });
        _ = std.c.fcntl(h, std.c.F.SETFL, fl | nb);
    }
    _ = std.c.fcntl(h, std.c.F.SETFD, @as(c_int, 1)); // FD_CLOEXEC
}

/// Makes the pipe (once). Call on the thread that creates the window, before
/// any other thread can `signal`.
pub fn init() void {
    if (fds[0] >= 0) return;
    var p: [2]c_int = undefined;
    if (std.c.pipe(&p) != 0) return;
    setFlags(p[0]);
    setFlags(p[1]);
    fds = p;
}

/// The descriptor to add to the wait's `poll` (readable = woken), or -1.
pub fn fd() c_int {
    return fds[0];
}

/// Wakes the waiting thread. Safe from any thread; does nothing before `init`.
pub fn signal() void {
    if (fds[1] < 0) return;
    const b = [1]u8{1};
    // A full pipe already holds a wake-up, so a failed write loses nothing.
    _ = std.c.write(fds[1], &b, 1);
}

/// Empties the pipe; call after `poll` reported it readable.
pub fn drain() void {
    if (fds[0] < 0) return;
    var buf: [64]u8 = undefined;
    while (true) {
        const n = std.c.read(fds[0], &buf, buf.len);
        if (n <= 0) return;
    }
}

test "a signal from another thread wakes a poll, and drains to quiet" {
    init();
    try std.testing.expect(fd() >= 0);
    drain();
    var pfd = [_]std.posix.pollfd{.{ .fd = fd(), .events = std.posix.POLL.IN, .revents = 0 }};
    try std.testing.expectEqual(@as(usize, 0), try std.posix.poll(&pfd, 10)); // quiet

    const t = try std.Thread.spawn(.{}, struct {
        fn run() void {
            for (0..100) |_| signal();
        }
    }.run, .{});
    t.join();
    try std.testing.expectEqual(@as(usize, 1), try std.posix.poll(&pfd, 1000)); // woken
    drain();
    pfd[0].revents = 0;
    try std.testing.expectEqual(@as(usize, 0), try std.posix.poll(&pfd, 10)); // 100 signals, one drain
}
