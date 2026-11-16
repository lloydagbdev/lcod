//! A line diff between the committed text (the base) and the text in the buffer, as the marks a gutter shows: added, modified, and where lines
//! were removed. Pure. Lines are split at `\n`; the empty piece after a final newline is not a line; a `\r` before the `\n` is not part of the
//! line when lines are compared (so a file with CRLF line endings against the same file with LF endings is not all changed).
const std = @import("std");

/// More lines than this on either side and no diff is made (`diffLines` gives null): the gutter shows nothing rather than make a keystroke
/// wait.
pub const max_lines = 20_000;

/// One changed stretch, in lines, 0-based. Hunks come in order and never touch or overlap (between two there is at least one line the same
/// in both). `base_len == 0`: lines were added (`new_len` of them, from `new_start`). `new_len == 0`: lines were removed, and `new_start` is
/// the line of the new text that now follows them (the number of lines of the new text when they were removed at its end). Both non-zero: the
/// `base_len` lines from `base_start` became the `new_len` lines from `new_start`.
pub const Hunk = struct {
    base_start: usize,
    base_len: usize,
    new_start: usize,
    new_len: usize,
};

/// A minimal line diff (as few changed lines as possible: Myers' algorithm, or anything that gives the same counts). Null when either text has
/// more than `max_lines` lines. The caller owns the slice.
pub fn diffLines(gpa: std.mem.Allocator, base: []const u8, new: []const u8) !?[]Hunk {
    _ = .{ gpa, base, new };
    @panic("TODO");
}

/// What the gutter shows for a line of the new text.
pub const Mark = enum(u8) {
    none,
    added,
    modified,
    /// Lines were removed just above this line (the line that now follows the removed ones; for a removal at the end of the text, the last line).
    /// A line that is also added or modified shows that instead.
    removed,
};

/// The mark of each of the `new_line_count` lines of the new text, from the hunks `diffLines` gave. In a hunk with `base_len` and `new_len` both
/// non-zero the first `min(base_len, new_len)` lines are `modified` and the rest of the new lines are `added`; a hunk with only `new_len` is all
/// `added`; a hunk with `base_len > new_len` also puts `removed` on the line that follows its new lines (see `Mark.removed`) when that line is
/// otherwise `none`. The caller owns the slice.
pub fn marks(gpa: std.mem.Allocator, hunks: []const Hunk, new_line_count: usize) ![]Mark {
    _ = .{ gpa, hunks, new_line_count };
    @panic("TODO");
}

/// How many lines the text has, by the rule above (an empty text has none; `"a"` and `"a\n"` have one; `"a\n\n"` has two).
pub fn lineCount(text: []const u8) usize {
    _ = text;
    @panic("TODO");
}

const testing = std.testing;

fn expectHunks(base: []const u8, new: []const u8, want: []const Hunk) !void {
    const got = (try diffLines(testing.allocator, base, new)).?;
    defer testing.allocator.free(got);
    try testing.expectEqualSlices(Hunk, want, got);
}

test "lineCount: no line for an empty text, the piece after a final newline is not a line" {
    try testing.expectEqual(@as(usize, 0), lineCount(""));
    try testing.expectEqual(@as(usize, 1), lineCount("a"));
    try testing.expectEqual(@as(usize, 1), lineCount("a\n"));
    try testing.expectEqual(@as(usize, 2), lineCount("a\nb"));
    try testing.expectEqual(@as(usize, 2), lineCount("a\n\n"));
    try testing.expectEqual(@as(usize, 1), lineCount("\n"));
}

test "identical texts have no hunks; a missing final newline is not a change" {
    try expectHunks("a\nb\nc\n", "a\nb\nc\n", &.{});
    try expectHunks("", "", &.{});
    try expectHunks("a\nb", "a\nb\n", &.{});
    try expectHunks("a\r\nb\r\n", "a\nb\n", &.{}); // CRLF against LF
}

test "added, removed and changed lines" {
    try expectHunks("a\nc\n", "a\nb\nc\n", &.{.{ .base_start = 1, .base_len = 0, .new_start = 1, .new_len = 1 }});
    try expectHunks("a\nb\nc\n", "a\nc\n", &.{.{ .base_start = 1, .base_len = 1, .new_start = 1, .new_len = 0 }});
    try expectHunks("a\nb\nc\n", "a\nB\nc\n", &.{.{ .base_start = 1, .base_len = 1, .new_start = 1, .new_len = 1 }});
    try expectHunks("a\nb\nc\nd\n", "a\nX\nY\nZ\nd\n", &.{.{ .base_start = 1, .base_len = 2, .new_start = 1, .new_len = 3 }});
    // at the ends of the text
    try expectHunks("b\n", "a\nb\n", &.{.{ .base_start = 0, .base_len = 0, .new_start = 0, .new_len = 1 }});
    try expectHunks("a\n", "a\nb\n", &.{.{ .base_start = 1, .base_len = 0, .new_start = 1, .new_len = 1 }});
    try expectHunks("a\nb\n", "a\n", &.{.{ .base_start = 1, .base_len = 1, .new_start = 1, .new_len = 0 }}); // removed at the end: new_start is the line count
    try expectHunks("a\nb\n", "b\n", &.{.{ .base_start = 0, .base_len = 1, .new_start = 0, .new_len = 0 }});
}

test "everything is added against an empty base, everything removed against an empty text" {
    try expectHunks("", "a\nb\n", &.{.{ .base_start = 0, .base_len = 0, .new_start = 0, .new_len = 2 }});
    try expectHunks("a\nb\n", "", &.{.{ .base_start = 0, .base_len = 2, .new_start = 0, .new_len = 0 }});
}

test "separate changes are separate hunks, and a moved line is a removal and an addition" {
    try expectHunks("a\nb\nc\nd\ne\n", "a\nB\nc\nd\nE\n", &.{
        .{ .base_start = 1, .base_len = 1, .new_start = 1, .new_len = 1 },
        .{ .base_start = 4, .base_len = 1, .new_start = 4, .new_len = 1 },
    });
    // the diff is minimal: one line moved costs one removal and one addition, not a rewrite of the lines between
    const got = (try diffLines(testing.allocator, "a\nb\nc\nd\n", "b\nc\nd\na\n")).?;
    defer testing.allocator.free(got);
    var changed: usize = 0;
    for (got) |h| changed += h.base_len + h.new_len;
    try testing.expectEqual(@as(usize, 2), changed);
}

test "too many lines: no diff" {
    var big: std.ArrayList(u8) = .empty;
    defer big.deinit(testing.allocator);
    for (0..max_lines + 1) |_| try big.appendSlice(testing.allocator, "x\n");
    try testing.expect((try diffLines(testing.allocator, big.items, "x\n")) == null);
    try testing.expect((try diffLines(testing.allocator, "x\n", big.items)) == null);
    const ok = (try diffLines(testing.allocator, big.items[0 .. 2 * max_lines], "x\n")).?; // exactly max_lines lines
    testing.allocator.free(ok);
}

test "marks: modified, then added for the extra lines, removed on the line that follows" {
    const gpa = testing.allocator;
    {
        const m = try marks(gpa, &.{.{ .base_start = 1, .base_len = 2, .new_start = 1, .new_len = 3 }}, 5);
        defer gpa.free(m);
        try testing.expectEqualSlices(Mark, &.{ .none, .modified, .modified, .added, .none }, m);
    }
    {
        const m = try marks(gpa, &.{.{ .base_start = 1, .base_len = 1, .new_start = 1, .new_len = 0 }}, 3);
        defer gpa.free(m);
        try testing.expectEqualSlices(Mark, &.{ .none, .removed, .none }, m);
    }
    {
        // fewer lines than before: the new ones are modified and the line after shows the removal
        const m = try marks(gpa, &.{.{ .base_start = 0, .base_len = 3, .new_start = 0, .new_len = 1 }}, 3);
        defer gpa.free(m);
        try testing.expectEqualSlices(Mark, &.{ .modified, .removed, .none }, m);
    }
    {
        // removed at the end of the text: the last line; and a line that is changed shows that, not the removal
        const m = try marks(gpa, &.{.{ .base_start = 2, .base_len = 1, .new_start = 2, .new_len = 0 }}, 2);
        defer gpa.free(m);
        try testing.expectEqualSlices(Mark, &.{ .none, .removed }, m);
        const m2 = try marks(gpa, &.{
            .{ .base_start = 0, .base_len = 1, .new_start = 0, .new_len = 0 },
            .{ .base_start = 1, .base_len = 1, .new_start = 0, .new_len = 1 },
        }, 1);
        defer gpa.free(m2);
        try testing.expectEqualSlices(Mark, &.{.modified}, m2);
    }
    {
        const m = try marks(gpa, &.{}, 0);
        defer gpa.free(m);
        try testing.expectEqual(@as(usize, 0), m.len);
        const none = try marks(gpa, &.{}, 3);
        defer gpa.free(none);
        try testing.expectEqualSlices(Mark, &.{ .none, .none, .none }, none);
    }
}

fn applyHunks(gpa: std.mem.Allocator, base_lines: []const []const u8, new_lines: []const []const u8, hunks: []const Hunk) ![][]const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    errdefer out.deinit(gpa);
    var b: usize = 0;
    for (hunks) |h| {
        try out.appendSlice(gpa, base_lines[b..h.base_start]); // the lines the same in both
        try out.appendSlice(gpa, new_lines[h.new_start .. h.new_start + h.new_len]);
        b = h.base_start + h.base_len;
    }
    try out.appendSlice(gpa, base_lines[b..]);
    return out.toOwnedSlice(gpa);
}

test "random texts: the hunks turn the base into the new text, in order and apart" {
    var prng = std.Random.DefaultPrng.init(0x5eed);
    const r = prng.random();
    const gpa = testing.allocator;
    const words = [_][]const u8{ "a", "b", "c", "d", "e", "same", "x y", "" };
    for (0..300) |case| {
        var base_lines: std.ArrayList([]const u8) = .empty;
        defer base_lines.deinit(gpa);
        var new_lines: std.ArrayList([]const u8) = .empty;
        defer new_lines.deinit(gpa);
        const n = r.uintLessThan(usize, 12);
        for (0..n) |_| try base_lines.append(gpa, words[r.uintLessThan(usize, words.len)]);
        // the new text is the base with some lines changed, removed and inserted
        for (base_lines.items) |l| {
            switch (r.uintLessThan(u8, 6)) {
                0 => {}, // removed
                1 => try new_lines.append(gpa, words[r.uintLessThan(usize, words.len)]),
                2 => {
                    try new_lines.append(gpa, l);
                    try new_lines.append(gpa, words[r.uintLessThan(usize, words.len)]);
                },
                else => try new_lines.append(gpa, l),
            }
        }
        var base_text: std.ArrayList(u8) = .empty;
        defer base_text.deinit(gpa);
        for (base_lines.items) |l| {
            try base_text.appendSlice(gpa, l);
            try base_text.append(gpa, '\n');
        }
        var new_text: std.ArrayList(u8) = .empty;
        defer new_text.deinit(gpa);
        for (new_lines.items) |l| {
            try new_text.appendSlice(gpa, l);
            try new_text.append(gpa, '\n');
        }
        const hunks = (try diffLines(gpa, base_text.items, new_text.items)).?;
        defer gpa.free(hunks);
        const rebuilt = try applyHunks(gpa, base_lines.items, new_lines.items, hunks);
        defer gpa.free(rebuilt);
        errdefer std.debug.print("case {d}: base {any} new {any} hunks {any}\n", .{ case, base_lines.items, new_lines.items, hunks });
        try testing.expectEqual(new_lines.items.len, rebuilt.len);
        for (rebuilt, new_lines.items) |a, e| try testing.expectEqualStrings(e, a);
        // in order, apart, and inside both texts
        var prev_base_end: usize = 0;
        var prev_new_end: usize = 0;
        for (hunks, 0..) |h, i| {
            try testing.expect(h.base_len > 0 or h.new_len > 0);
            if (i > 0) {
                try testing.expect(h.base_start > prev_base_end);
                try testing.expect(h.new_start > prev_new_end);
            }
            try testing.expect(h.base_start + h.base_len <= base_lines.items.len);
            try testing.expect(h.new_start + h.new_len <= new_lines.items.len);
            prev_base_end = h.base_start + h.base_len;
            prev_new_end = h.new_start + h.new_len;
        }
        // the marks cover the new text
        const m = try marks(gpa, hunks, new_lines.items.len);
        defer gpa.free(m);
        try testing.expectEqual(new_lines.items.len, m.len);
    }
}
