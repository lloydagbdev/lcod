//! Extra file descriptors the blocking wait also wakes for (a child process's
//! output, a socket): `window.setWatchFds` replaces the set, the X11 and
//! Wayland `waitForMessage` poll them next to the display connection. The
//! wake only ends the wait; reading the descriptor is the app's business, and
//! a descriptor that stays readable (or hung up) keeps the loop awake, so the
//! app must drop it from the set once it has read to the end.
const std = @import("std");

/// How many descriptors can be watched; more are not watched.
pub const max = 128;
var set: [max]i32 = undefined;
var count: usize = 0;

/// Set by a wait that ended because a watched descriptor was ready; `take` reads and clears it.
var fired: bool = false;

/// Records whether any of the watched descriptors in `polled` (the tail of the array
/// `appendTo` filled) is ready.
pub fn note(polled: []const std.posix.pollfd) void {
    for (polled) |p| if (p.revents != 0) {
        fired = true;
        return;
    };
}

/// Returns whether a wait ended because a watched descriptor was ready, and clears the flag.
pub fn take() bool {
    const r = fired;
    fired = false;
    return r;
}

/// Replaces the watched descriptor set (up to `max`).
pub fn replace(fds: []const i32) void {
    count = @min(fds.len, max);
    @memcpy(set[0..count], fds[0..count]);
}

/// Appends the watched descriptors to `out` from index `start`; returns the new length.
pub fn appendTo(out: []std.posix.pollfd, start: usize) usize {
    var n = start;
    for (set[0..count]) |fd| {
        if (n == out.len) break;
        out[n] = .{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 };
        n += 1;
    }
    return n;
}
