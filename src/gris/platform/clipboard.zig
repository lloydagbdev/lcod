//! The parts of the clipboard that do not need a display: which of the offered
//! formats to take, reading a whole pipe, writing one without blocking or being
//! killed, and the Latin-1 <-> UTF-8 conversion for the old `STRING` format.
//! Wayland (`wayland.zig`) and X11 (`x11.zig`) share it; both are tested here
//! without a compositor.
const std = @import("std");
const builtin = @import("builtin");

/// Pasting more than this is refused (a clipboard is text a person copied, not a file).
pub const max_bytes: usize = 64 * 1024 * 1024;

/// The text formats we take or give, best first. The first two are UTF-8; `STRING` is Latin-1.
pub const mime_utf8 = "text/plain;charset=utf-8";
/// X11 UTF-8 text MIME name.
pub const mime_utf8_x = "UTF8_STRING";
/// The standard plain-text MIME name.
pub const mime_plain = "text/plain";
/// X11 Latin-1 text MIME name.
pub const mime_latin1 = "STRING";
/// X11 legacy text MIME name.
pub const mime_text = "TEXT";

/// What we offer when we own the clipboard.
pub const offered = [_][:0]const u8{ mime_utf8, mime_utf8_x, mime_plain, mime_latin1, mime_text };

/// The text encoding a clipboard offer carries.
pub const Kind = enum { utf8, latin1 };

/// How to read a format, or null when it is not text.
pub fn kindOf(mime: []const u8) ?Kind {
    if (std.ascii.eqlIgnoreCase(mime, mime_utf8)) return .utf8;
    if (std.ascii.eqlIgnoreCase(mime, mime_utf8_x)) return .utf8;
    // "text/plain" without a charset is, in practice, UTF-8 on Wayland.
    if (std.ascii.eqlIgnoreCase(mime, mime_plain)) return .utf8;
    if (std.ascii.eqlIgnoreCase(mime, mime_text)) return .utf8;
    if (std.ascii.eqlIgnoreCase(mime, mime_latin1)) return .latin1;
    if (std.ascii.eqlIgnoreCase(mime, "text/plain;charset=us-ascii")) return .utf8;
    return null;
}

/// The best offered text format (UTF-8 before Latin-1), or null when none is text.
pub fn pick(mimes: []const []const u8) ?[]const u8 {
    var best: ?[]const u8 = null;
    var best_rank: usize = std.math.maxInt(usize);
    for (mimes) |m| {
        const k = kindOf(m) orelse continue;
        const rank: usize = rankOf(m, k);
        if (rank < best_rank) {
            best = m;
            best_rank = rank;
        }
    }
    return best;
}

fn rankOf(m: []const u8, k: Kind) usize {
    if (std.ascii.eqlIgnoreCase(m, mime_utf8)) return 0;
    if (std.ascii.eqlIgnoreCase(m, mime_utf8_x)) return 1;
    if (k == .latin1) return 10;
    return 2;
}

/// Latin-1 bytes as UTF-8, appended to `out`.
pub fn appendLatin1(out: *std.ArrayList(u8), alloc: std.mem.Allocator, bytes: []const u8) !void {
    for (bytes) |b| {
        if (b < 0x80) {
            try out.append(alloc, b);
        } else {
            try out.append(alloc, 0xC0 | (b >> 6));
            try out.append(alloc, 0x80 | (b & 0x3F));
        }
    }
}

/// UTF-8 as Latin-1 into `out`: what `STRING` can carry; anything above U+00FF becomes '?'.
pub fn toLatin1(out: *std.ArrayList(u8), alloc: std.mem.Allocator, text: []const u8) !void {
    var it = (std.unicode.Utf8View.init(text) catch {
        try out.appendSlice(alloc, text); // not UTF-8 to begin with: send as it is
        return;
    }).iterator();
    while (it.nextCodepoint()) |cp| try out.append(alloc, if (cp <= 0xFF) @intCast(cp) else '?');
}

/// Ignores SIGPIPE so a closed clipboard pipe becomes an error, not a process exit.
pub fn ignoreSigpipe() void {
    if (comptime builtin.os.tag == .windows) return;
    const act = std.posix.Sigaction{
        .handler = .{ .handler = std.posix.SIG.IGN },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    std.posix.sigaction(.PIPE, &act, null);
}

fn nowMs() i64 {
    var ts: std.posix.timespec = undefined;
    _ = std.posix.system.clock_gettime(.MONOTONIC, &ts);
    return @as(i64, ts.sec) * 1000 + @divTrunc(@as(i64, ts.nsec), 1_000_000);
}

/// Why reading a clipboard stream failed.
pub const ReadError = error{ TooLarge, OutOfMemory };

/// Reads `fd` until the writer closes it. Gives up when nothing arrives for
/// `idle_ms` or the whole read takes more than `total_ms`; what was read until
/// then is kept (a half paste is better than none, the caller decides). Larger
/// than `max_bytes` is `TooLarge`.
pub fn readAll(
    alloc: std.mem.Allocator,
    fd: c_int,
    out: *std.ArrayList(u8),
    idle_ms: i32,
    total_ms: i64,
) ReadError!void {
    const deadline = nowMs() + total_ms;
    var chunk: [16 * 1024]u8 = undefined;
    while (true) {
        const left = deadline - nowMs();
        if (left <= 0) return;
        var pfd = [_]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 }};
        const n_ready = std.posix.poll(&pfd, @intCast(@min(@as(i64, idle_ms), left))) catch return;
        if (n_ready == 0) return; // idle: the source went quiet
        const rc = std.posix.system.read(fd, &chunk, chunk.len);
        if (rc <= 0) return; // closed (0) or an error
        const n: usize = @intCast(rc);
        if (out.items.len + n > max_bytes) return error.TooLarge;
        try out.appendSlice(alloc, chunk[0..n]);
    }
}

fn setNonblock(fd: c_int) void {
    const fl = std.c.fcntl(fd, std.c.F.GETFL, @as(c_int, 0));
    if (fl < 0) return;
    const nb: c_int = @bitCast(std.c.O{ .NONBLOCK = true });
    _ = std.c.fcntl(fd, std.c.F.SETFL, fl | nb);
}

/// Writes all of `data` to `fd`, which may be a pipe whose reader is slow or
/// gone: waits at most `idle_ms` for room, and returns false on a closed pipe
/// or a stall instead of blocking the app (or killing it with SIGPIPE: call
/// `ignoreSigpipe` once).
pub fn writeAll(fd: c_int, data: []const u8, idle_ms: i32) bool {
    setNonblock(fd);
    var off: usize = 0;
    while (off < data.len) {
        const rc = std.posix.system.write(fd, data[off..].ptr, data.len - off);
        if (rc >= 0) {
            off += @intCast(rc);
            continue;
        }
        switch (std.posix.errno(rc)) {
            .INTR => continue,
            .AGAIN => {
                var pfd = [_]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.OUT, .revents = 0 }};
                const r = std.posix.poll(&pfd, idle_ms) catch return false;
                if (r == 0) return false; // the reader stopped taking data
            },
            else => return false, // EPIPE: the reader left
        }
    }
    return true;
}

// ---- tests ------------------------------------------------------------------

test "pick prefers UTF-8, then plain text, then Latin-1, and ignores non-text" {
    try std.testing.expectEqualStrings(
        "text/plain;charset=utf-8",
        pick(&.{ "STRING", "text/plain", "text/plain;charset=utf-8" }).?,
    );
    try std.testing.expectEqualStrings("UTF8_STRING", pick(&.{ "STRING", "UTF8_STRING", "text/plain" }).?);
    try std.testing.expectEqualStrings("text/plain", pick(&.{ "image/png", "text/plain", "STRING" }).?);
    try std.testing.expectEqualStrings("STRING", pick(&.{ "image/png", "STRING" }).?);
    try std.testing.expect(pick(&.{ "image/png", "text/html", "text/uri-list" }) == null);
    try std.testing.expect(pick(&.{}) == null);
    // case does not matter (some clients write charset=UTF-8)
    try std.testing.expectEqualStrings("text/plain;charset=UTF-8", pick(&.{"text/plain;charset=UTF-8"}).?);
}

test "latin-1 and utf-8 round trip" {
    const alloc = std.testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    try appendLatin1(&out, alloc, "caf\xe9 \xff");
    try std.testing.expectEqualStrings("caf\u{e9} \u{ff}", out.items);
    var back: std.ArrayList(u8) = .empty;
    defer back.deinit(alloc);
    try toLatin1(&back, alloc, "caf\u{e9} \u{ff} \u{4e2d}");
    try std.testing.expectEqualStrings("caf\xe9 \xff ?", back.items);
}

fn makePipe() ![2]c_int {
    var fds: [2]c_int = undefined;
    if (std.posix.system.pipe(&fds) != 0) return error.PipeFailed;
    return fds;
}

const Writer = struct {
    fd: c_int,
    data: []const u8,
    ok: bool = false,
    fn run(self: *Writer) void {
        self.ok = writeAll(self.fd, self.data, 2000);
        _ = std.posix.system.close(self.fd);
    }
};

test "a large text goes through a pipe whole (no 64 KB limit)" {
    const alloc = std.testing.allocator;
    const data = try alloc.alloc(u8, 3 * 1024 * 1024 + 17);
    defer alloc.free(data);
    for (data, 0..) |*b, i| b.* = @intCast('a' + i % 26);

    const fds = try makePipe();
    var w = Writer{ .fd = fds[1], .data = data };
    const t = try std.Thread.spawn(.{}, Writer.run, .{&w});
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    try readAll(alloc, fds[0], &out, 1000, 10_000);
    t.join();
    _ = std.posix.system.close(fds[0]);
    try std.testing.expect(w.ok);
    try std.testing.expectEqual(data.len, out.items.len);
    try std.testing.expect(std.mem.eql(u8, data, out.items));
}

test "writing to a reader that left fails instead of killing the process" {
    ignoreSigpipe();
    const fds = try makePipe();
    _ = std.posix.system.close(fds[0]); // the reader is gone
    try std.testing.expect(!writeAll(fds[1], "hello", 100));
    _ = std.posix.system.close(fds[1]);
}

test "writing to a reader that stalls gives up after the idle time" {
    const alloc = std.testing.allocator;
    const big = try alloc.alloc(u8, 1024 * 1024); // more than a pipe holds
    defer alloc.free(big);
    @memset(big, 'x');
    const fds = try makePipe();
    defer {
        _ = std.posix.system.close(fds[0]);
        _ = std.posix.system.close(fds[1]);
    }
    const t0 = nowMs();
    try std.testing.expect(!writeAll(fds[1], big, 150));
    try std.testing.expect(nowMs() - t0 < 2000);
}

test "reading a source that goes quiet returns what arrived" {
    const alloc = std.testing.allocator;
    const fds = try makePipe();
    defer {
        _ = std.posix.system.close(fds[0]);
        _ = std.posix.system.close(fds[1]);
    }
    _ = std.posix.system.write(fds[1], "partial", 7);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    try readAll(alloc, fds[0], &out, 100, 5000); // the write end stays open and silent
    try std.testing.expectEqualStrings("partial", out.items);
}
