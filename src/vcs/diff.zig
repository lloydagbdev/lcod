//! A line diff between the committed text (the base) and the text in the buffer, as the marks a gutter shows: added, modified, and where lines
//! were removed. Pure. Lines are split at `\n`; the empty piece after a final newline is not a line; a `\r` before the `\n` is not part of the
//! line when lines are compared (so a file with CRLF line endings against the same file with LF endings is not all changed).
const std = @import("std");

/// More lines than this on either side and no diff is made (`diffLines` gives null): the gutter shows nothing rather than make a keystroke
/// wait.
pub const max_lines = 20_000;

/// The largest edit distance the search follows. Two texts that differ by more than this (two 20 000-line files with nothing in common, say) are
/// not compared line by line: the region between the common prefix and the common suffix is reported as one hunk, which is correct (it turns the
/// base into the new text) but no longer minimal. This is what keeps the worst case to a few tens of milliseconds instead of seconds.
pub const max_edit_distance = 3000;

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
    const base_count = lineCount(base);
    const new_count = lineCount(new);
    if (base_count > max_lines or new_count > max_lines) return null;
    if (base_count == 0 and new_count == 0) return try gpa.alloc(Hunk, 0);

    const base_lines = try splitLines(gpa, base, base_count);
    defer gpa.free(base_lines);
    const new_lines = try splitLines(gpa, new, new_count);
    defer gpa.free(new_lines);

    // Two scratch arrays for the furthest-reaching D-paths of Myers' middle-snake search; one set is enough because the search of a
    // region finishes before the two halves are searched.
    const scratch_len = base_count + new_count + 3;
    const v1 = try gpa.alloc(i64, scratch_len);
    defer gpa.free(v1);
    const v2 = try gpa.alloc(i64, scratch_len);
    defer gpa.free(v2);

    var out: std.ArrayList(Hunk) = .empty;
    errdefer out.deinit(gpa);
    try solve(gpa, base_lines, new_lines, 0, base_count, 0, new_count, &out, .{ .v1 = v1, .v2 = v2 });
    return try out.toOwnedSlice(gpa);
}

/// The lines of `text` as slices of it: `count` of them, the piece after a final newline left out.
fn splitLines(gpa: std.mem.Allocator, text: []const u8, count: usize) ![]const []const u8 {
    const lines = try gpa.alloc([]const u8, count);
    errdefer gpa.free(lines);
    var start: usize = 0;
    for (lines) |*line| {
        const end = std.mem.indexOfScalarPos(u8, text, start, '\n') orelse text.len;
        line.* = text[start..end];
        start = end + 1;
    }
    return lines;
}

/// Lines are equal when they are equal but for a `\r` before the `\n`.
fn lineEql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, withoutCr(a), withoutCr(b));
}

fn withoutCr(line: []const u8) []const u8 {
    if (line.len > 0 and line[line.len - 1] == '\r') return line[0 .. line.len - 1];
    return line;
}

/// The furthest-reaching D-paths of the forward and backward searches, in local coordinates.
const Scratch = struct { v1: []i64, v2: []i64 };

/// Records the change from `base[base_start..base_end]` to `new[new_start..new_end]`: the same lines at the two ends are left out, then
/// either one side is empty (all the rest was added or removed) or the region is split at the middle snake of Myers' linear-space search
/// and the two halves are done the same way. Between two recorded hunks there is at least one equal line, so the result is already in order
/// and apart.
fn solve(
    gpa: std.mem.Allocator,
    base: []const []const u8,
    new: []const []const u8,
    base_start_in: usize,
    base_end_in: usize,
    new_start_in: usize,
    new_end_in: usize,
    out: *std.ArrayList(Hunk),
    scratch: Scratch,
) !void {
    var base_start = base_start_in;
    var new_start = new_start_in;
    while (base_start < base_end_in and new_start < new_end_in and lineEql(base[base_start], new[new_start])) {
        base_start += 1;
        new_start += 1;
    }
    var base_end = base_end_in;
    var new_end = new_end_in;
    while (base_end > base_start and new_end > new_start and lineEql(base[base_end - 1], new[new_end - 1])) {
        base_end -= 1;
        new_end -= 1;
    }
    if (base_start == base_end or new_start == new_end) {
        if (base_start < base_end or new_start < new_end)
            try appendMerged(gpa, out, .{
                .base_start = base_start,
                .base_len = base_end - base_start,
                .new_start = new_start,
                .new_len = new_end - new_start,
            });
        return;
    }
    const split = middleSnake(base, new, base_start, base_end, new_start, new_end, scratch);
    // A split at one of the ends would leave the same region to do again; it cannot happen with both sides non-empty and no line the same
    // at the ends, but if the search gives nothing usable the region is recorded as one change rather than looping.
    if (split) |p| {
        const x = p[0];
        const y = p[1];
        if (x >= base_start and x <= base_end and y >= new_start and y <= new_end and
            (x > base_start or y > new_start) and (x < base_end or y < new_end))
        {
            try solve(gpa, base, new, base_start, x, new_start, y, out, scratch);
            try solve(gpa, base, new, x, base_end, y, new_end, out, scratch);
            return;
        }
    }
    try appendMerged(gpa, out, .{
        .base_start = base_start,
        .base_len = base_end - base_start,
        .new_start = new_start,
        .new_len = new_end - new_start,
    });
}

/// Appends a hunk, merging it into the last one when nothing separates them in either text (the end of the last is the start of this).
fn appendMerged(gpa: std.mem.Allocator, out: *std.ArrayList(Hunk), h: Hunk) !void {
    if (out.items.len > 0) {
        const last = &out.items[out.items.len - 1];
        if (last.base_start + last.base_len == h.base_start and last.new_start + last.new_len == h.new_start) {
            last.base_len += h.base_len;
            last.new_len += h.new_len;
            return;
        }
    }
    try out.append(gpa, h);
}

/// The middle snake of the region: the point where a forward D-path and a backward D-path meet (Myers, "An O(ND) Difference Algorithm and
/// Its Variations", the linear-space refinement). Coordinates are absolute; null when the two paths do not meet before the search ends, or
/// when they are still apart past `max_edit_distance` (the caller then reports the whole region as one change).
fn middleSnake(
    base: []const []const u8,
    new: []const []const u8,
    base_start: usize,
    base_end: usize,
    new_start: usize,
    new_end: usize,
    scratch: Scratch,
) ?[2]usize {
    const n: i64 = @intCast(base_end - base_start);
    const m: i64 = @intCast(new_end - new_start);
    const max_d: i64 = @divTrunc(n + m + 1, 2);
    const v_offset = max_d;
    const v_len: usize = @intCast(2 * max_d + 2);
    std.debug.assert(v_len <= scratch.v1.len and v_len <= scratch.v2.len);
    const v1 = scratch.v1[0..v_len];
    const v2 = scratch.v2[0..v_len];
    @memset(v1, -1);
    @memset(v2, -1);
    v1[@intCast(v_offset + 1)] = 0;
    v2[@intCast(v_offset + 1)] = 0;
    const delta = n - m;
    const front = @mod(delta, 2) != 0;
    const v_len_signed: i64 = @intCast(v_len);
    var k1_start: i64 = 0;
    var k1_end: i64 = 0;
    var k2_start: i64 = 0;
    var k2_end: i64 = 0;
    var d: i64 = 0;
    // The depth `d` is about half the edit distance of the two paths: past this, the diff would cost more than it is worth, and the
    // region is reported as one change instead (correct, not minimal).
    const depth_limit: i64 = @intCast(max_edit_distance / 2 + 1);
    while (d < max_d) : (d += 1) {
        if (d >= depth_limit) return null;
        // The forward path, one step further.
        var k1 = -d + k1_start;
        while (k1 <= d - k1_end) : (k1 += 2) {
            const k1_offset = v_offset + k1;
            var x1: i64 = if (k1 == -d or (k1 != d and v1[@intCast(k1_offset - 1)] < v1[@intCast(k1_offset + 1)]))
                v1[@intCast(k1_offset + 1)]
            else
                v1[@intCast(k1_offset - 1)] + 1;
            var y1 = x1 - k1;
            while (x1 < n and y1 < m and
                lineEql(base[base_start + @as(usize, @intCast(x1))], new[new_start + @as(usize, @intCast(y1))]))
            {
                x1 += 1;
                y1 += 1;
            }
            v1[@intCast(k1_offset)] = x1;
            if (x1 > n) {
                k1_end += 2;
            } else if (y1 > m) {
                k1_start += 2;
            } else if (front) {
                const k2_offset = v_offset + delta - k1;
                if (k2_offset >= 0 and k2_offset < v_len_signed and v2[@intCast(k2_offset)] != -1) {
                    const x2 = n - v2[@intCast(k2_offset)];
                    if (x1 >= x2) return .{
                        base_start + @as(usize, @intCast(x1)),
                        new_start + @as(usize, @intCast(y1)),
                    };
                }
            }
        }
        // The backward path, one step further.
        var k2 = -d + k2_start;
        while (k2 <= d - k2_end) : (k2 += 2) {
            const k2_offset = v_offset + k2;
            var x2: i64 = if (k2 == -d or (k2 != d and v2[@intCast(k2_offset - 1)] < v2[@intCast(k2_offset + 1)]))
                v2[@intCast(k2_offset + 1)]
            else
                v2[@intCast(k2_offset - 1)] + 1;
            var y2 = x2 - k2;
            while (x2 < n and y2 < m and
                lineEql(base[base_end - 1 - @as(usize, @intCast(x2))], new[new_end - 1 - @as(usize, @intCast(y2))]))
            {
                x2 += 1;
                y2 += 1;
            }
            v2[@intCast(k2_offset)] = x2;
            if (x2 > n) {
                k2_end += 2;
            } else if (y2 > m) {
                k2_start += 2;
            } else if (!front) {
                const k1_offset = v_offset + delta - k2;
                if (k1_offset >= 0 and k1_offset < v_len_signed and v1[@intCast(k1_offset)] != -1) {
                    const x1 = v1[@intCast(k1_offset)];
                    const y1 = v_offset + x1 - k1_offset;
                    const x2_absolute = n - x2;
                    if (x1 >= x2_absolute) return .{
                        base_start + @as(usize, @intCast(x1)),
                        new_start + @as(usize, @intCast(y1)),
                    };
                }
            }
        }
    }
    return null;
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
    const m = try gpa.alloc(Mark, new_line_count);
    @memset(m, .none);
    for (hunks) |h| {
        const changed = @min(h.base_len, h.new_len);
        for (0..changed) |i| m[h.new_start + i] = .modified;
        for (changed..h.new_len) |i| m[h.new_start + i] = .added;
        if (h.base_len > h.new_len and new_line_count > 0) {
            // The line that now follows the removed ones; a removal at the end of the text sits on the last line.
            const follow = @min(h.new_start + h.new_len, new_line_count - 1);
            if (m[follow] == .none) m[follow] = .removed;
        }
    }
    return m;
}

/// How many lines the text has, by the rule above (an empty text has none; `"a"` and `"a\n"` have one; `"a\n\n"` has two).
pub fn lineCount(text: []const u8) usize {
    if (text.len == 0) return 0;
    var count = std.mem.count(u8, text, "\n");
    if (text[text.len - 1] != '\n') count += 1;
    return count;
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

test "a diff past max_edit_distance is one hunk between the common ends that turns the base into the new text" {
    const gpa = testing.allocator;
    var base: std.ArrayList(u8) = .empty;
    defer base.deinit(gpa);
    var new: std.ArrayList(u8) = .empty;
    defer new.deinit(gpa);
    // nothing in common, so the minimal diff would be 6000 edits: past the bound, one hunk instead
    for (0..3000) |i| try base.print(gpa, "old {d}\n", .{i});
    for (0..3000) |i| try new.print(gpa, "new {d}\n", .{i});
    {
        const hunks = (try diffLines(gpa, base.items, new.items)).?;
        defer gpa.free(hunks);
        try testing.expectEqualSlices(Hunk, &.{.{ .base_start = 0, .base_len = 3000, .new_start = 0, .new_len = 3000 }}, hunks);
    }
    // the common prefix and suffix are still left out of the one hunk
    var with_ends_base: std.ArrayList(u8) = .empty;
    defer with_ends_base.deinit(gpa);
    var with_ends_new: std.ArrayList(u8) = .empty;
    defer with_ends_new.deinit(gpa);
    try with_ends_base.appendSlice(gpa, "same first\n");
    try with_ends_new.appendSlice(gpa, "same first\n");
    try with_ends_base.appendSlice(gpa, base.items);
    try with_ends_new.appendSlice(gpa, new.items);
    try with_ends_base.appendSlice(gpa, "same last\n");
    try with_ends_new.appendSlice(gpa, "same last\n");
    {
        const hunks = (try diffLines(gpa, with_ends_base.items, with_ends_new.items)).?;
        defer gpa.free(hunks);
        try testing.expectEqualSlices(Hunk, &.{.{ .base_start = 1, .base_len = 3000, .new_start = 1, .new_len = 3000 }}, hunks);
    }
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
