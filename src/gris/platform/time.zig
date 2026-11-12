//! The one OS timing edge the app loop needs: a monotonic counter and a sleep.
//! Windows is QueryPerformanceCounter (raw counts; the caller divides by the
//! frequency `frequency()` returns). Elsewhere `clock_gettime(CLOCK_MONOTONIC)`
//! in nanoseconds (declared here, not through the moving std time surface), so
//! `frequency()` is `ns_per_s` and the arithmetic is the same shape.
const std = @import("std");
const builtin = @import("builtin");

const is_windows = builtin.os.tag == .windows;

/// Nanoseconds in one second; also the POSIX counter frequency.
pub const ns_per_s: i64 = 1_000_000_000;
/// Nanoseconds in one millisecond.
pub const ns_per_ms: u64 = 1_000_000;

const win = if (is_windows) struct {
    extern "kernel32" fn QueryPerformanceCounter(*i64) callconv(.winapi) i32;
    extern "kernel32" fn QueryPerformanceFrequency(*i64) callconv(.winapi) i32;
    extern "kernel32" fn Sleep(dwMilliseconds: u32) callconv(.winapi) void;
} else struct {};

const posix = if (is_windows) struct {} else struct {
    const timespec = extern struct { sec: isize, nsec: isize };
    extern fn clock_gettime(clk: c_int, tp: *timespec) c_int;
    extern fn nanosleep(req: *const timespec, rem: ?*timespec) c_int;
};

const CLOCK_MONOTONIC: c_int = 1;

/// Counts per second of `counter()`. Windows reads QPF; elsewhere nanoseconds.
pub fn frequency() i64 {
    if (is_windows) {
        var f: i64 = 1;
        _ = win.QueryPerformanceFrequency(&f);
        if (f <= 0) return 1;
        return f;
    }
    return ns_per_s;
}

/// A monotonic tick count. Only differences are meaningful.
pub fn counter() i64 {
    if (is_windows) {
        var c: i64 = 0;
        _ = win.QueryPerformanceCounter(&c);
        return c;
    }
    var ts: posix.timespec = .{ .sec = 0, .nsec = 0 };
    if (posix.clock_gettime(CLOCK_MONOTONIC, &ts) != 0) return 0;
    return @as(i64, @intCast(ts.sec)) * ns_per_s + @as(i64, @intCast(ts.nsec));
}

/// Seconds on the monotonic clock: what every event time is stamped with.
pub fn seconds() f64 {
    return @as(f64, @floatFromInt(counter())) / @as(f64, @floatFromInt(frequency()));
}

/// Monotonic milliseconds.
pub fn nowMs() u64 {
    return @intCast(@max(@divTrunc(counter(), @as(i64, @intCast(ns_per_ms))), 0));
}

/// Sleeps for approximately `ms` milliseconds.
pub fn sleepMs(ms: u32) void {
    if (is_windows) {
        win.Sleep(ms);
        return;
    }
    const ts = posix.timespec{
        .sec = @intCast(ms / 1000),
        .nsec = @intCast((ms % 1000) * ns_per_ms),
    };
    _ = posix.nanosleep(&ts, null);
}
