//! The words of the status bar for a line's blame (`Runtime.blameText`): `Ada Lovelace, 3 days ago: first commit`. Pure: the clock is an argument, so the
//! tests do not depend on today. The runtime that finds the blame and when to ask is `runtime_vcs.zig`. `format` writes only what fits in the buffer it
//! is given (the bar cuts to its own width) and never allocates.
const std = @import("std");
const vcs = @import("vcs");

/// The longest text `format` makes, in bytes (an author and a summary are each cut at `vcs.git.max_blame_field`; the bar cuts to its own width anyway).
pub const text_max = 160;

/// What the line says in the bar, written into `out` (at least `text_max` bytes) and returned as a slice of it:
/// - a line not committed: `Not committed yet`;
/// - otherwise `{author}, {age}: {summary}`, and `{author}, {age}` when the summary is empty.
/// `age` is `now` minus `b.time`, in seconds (a time in the future, or equal to now, counts as 0): under a minute `just now`; then `{n} minute(s) ago`
/// up to 59, `{n} hour(s) ago` up to 23, `{n} day(s) ago` up to 29, `{n} month(s) ago` (30 days each) up to 364 days (12 months), then `{n} year(s) ago` (365 days
/// each). `1` is singular (`1 day ago`). The result is cut at `out.len` on a codepoint boundary (bytes that are not UTF-8 are cut like any other).
pub fn format(out: []u8, b: vcs.git.Blame, now: i64) []const u8 {
    if (out.len == 0) return out[0..0];
    var n: usize = 0;
    if (!b.committed()) {
        n = append(out, n, "Not committed yet");
        return cut(out, n);
    }
    n = append(out, n, b.author);
    n = append(out, n, ", ");
    var age_buf: [48]u8 = undefined;
    n = append(out, n, ageText(&age_buf, now, b.time));
    if (b.summary.len > 0) {
        n = append(out, n, ": ");
        n = append(out, n, b.summary);
    }
    return cut(out, n);
}

/// Copies as much of `s` as fits after `at` and returns the new length (never past `out.len`).
fn append(out: []u8, at: usize, s: []const u8) usize {
    const n = @min(out.len - at, s.len);
    @memcpy(out[at..][0..n], s[0..n]);
    return at + n;
}

/// `seconds` before `now` in words (`just now`, `3 days ago`), in `buf` (at least 48 bytes).
fn ageText(buf: []u8, now: i64, time: i64) []const u8 {
    const delta = now -| time;
    const ago: u64 = if (delta > 0) @intCast(delta) else 0;
    if (ago < 60) return "just now";
    const minutes = ago / 60;
    if (minutes < 60) return spelled(buf, minutes, "minute");
    const hours = ago / 3600;
    if (hours < 24) return spelled(buf, hours, "hour");
    const days = ago / 86400;
    if (days < 30) return spelled(buf, days, "day");
    if (days < 365) return spelled(buf, days / 30, "month");
    return spelled(buf, days / 365, "year");
}

fn spelled(buf: []u8, n: u64, unit: []const u8) []const u8 {
    return std.fmt.bufPrint(buf, "{d} {s}{s} ago", .{ n, unit, if (n == 1) "" else "s" }) catch buf[0..0];
}

/// `out[0..n]`, without a codepoint that the end of the buffer cut in two (an invalid lead byte is kept: bytes that are not UTF-8 are cut like any other).
fn cut(out: []u8, n: usize) []const u8 {
    if (n == 0) return out[0..0];
    var start = n - 1;
    var back: usize = 0;
    while (start > 0 and (out[start] & 0xC0) == 0x80 and back < 3) : (back += 1) start -= 1;
    const lead = out[start];
    const need: usize = if (lead < 0x80) 1 else if (lead & 0xE0 == 0xC0) 2 else if (lead & 0xF0 == 0xE0) 3 else if (lead & 0xF8 == 0xF0) 4 else 0;
    if (need != 0 and start + need > n) return out[0..start];
    return out[0..n];
}

const testing = std.testing;

fn blame(author: []const u8, summary: []const u8, time: i64, commit: [8]u8) vcs.git.Blame {
    return .{ .commit = commit, .author = @constCast(author), .summary = @constCast(summary), .time = time };
}

fn say(b: vcs.git.Blame, now: i64) ![]const u8 {
    const buf = try testing.allocator.alloc(u8, text_max);
    defer testing.allocator.free(buf);
    return try testing.allocator.dupe(u8, format(buf, b, now));
}

test "format: the author, the age and the summary; an uncommitted line says so" {
    const c = "a1b2c3d4".*;
    const now: i64 = 1_700_000_000;
    const a = try say(blame("Ada", "first", now - 3 * 86400, c), now);
    defer testing.allocator.free(a);
    try testing.expectEqualStrings("Ada, 3 days ago: first", a);
    const b = try say(blame("Not Committed Yet", "Version of a.txt from a.txt", now, vcs.git.Blame.not_committed), now);
    defer testing.allocator.free(b);
    try testing.expectEqualStrings("Not committed yet", b);
    const e = try say(blame("Ada", "", now - 120, c), now);
    defer testing.allocator.free(e);
    try testing.expectEqualStrings("Ada, 2 minutes ago", e); // no summary: no colon
}

test "format: the age steps and the singular" {
    const c = "a1b2c3d4".*;
    const now: i64 = 2_000_000_000;
    const cases = [_]struct { ago: i64, want: []const u8 }{
        .{ .ago = 0, .want = "A, just now: s" },
        .{ .ago = -500, .want = "A, just now: s" }, // a time in the future
        .{ .ago = 59, .want = "A, just now: s" },
        .{ .ago = 60, .want = "A, 1 minute ago: s" },
        .{ .ago = 59 * 60 + 59, .want = "A, 59 minutes ago: s" },
        .{ .ago = 3600, .want = "A, 1 hour ago: s" },
        .{ .ago = 23 * 3600 + 3599, .want = "A, 23 hours ago: s" },
        .{ .ago = 86400, .want = "A, 1 day ago: s" },
        .{ .ago = 29 * 86400 + 5, .want = "A, 29 days ago: s" },
        .{ .ago = 30 * 86400, .want = "A, 1 month ago: s" },
        .{ .ago = 364 * 86400, .want = "A, 12 months ago: s" },
        .{ .ago = 365 * 86400, .want = "A, 1 year ago: s" },
        .{ .ago = 800 * 86400, .want = "A, 2 years ago: s" },
    };
    for (cases) |case| {
        const got = try say(blame("A", "s", now - case.ago, c), now);
        defer testing.allocator.free(got);
        try testing.expectEqualStrings(case.want, got);
    }
}

test "format: a long text is cut to the buffer on a codepoint boundary" {
    const c = "a1b2c3d4".*;
    var small: [20]u8 = undefined;
    const long = try testing.allocator.alloc(u8, 80);
    defer testing.allocator.free(long);
    for (0..40) |i| @memcpy(long[i * 2 ..][0..2], "\u{e9}");
    const got = format(&small, blame("Ada", long, 0, c), 86400);
    try testing.expect(got.len <= small.len);
    try testing.expect(std.mem.startsWith(u8, got, "Ada, 1 day ago: "));
    try testing.expect(std.unicode.utf8ValidateSlice(got));
    var none: [0]u8 = .{};
    try testing.expectEqual(@as(usize, 0), format(&none, blame("Ada", "x", 0, c), 5).len); // no room: nothing, no panic
}
