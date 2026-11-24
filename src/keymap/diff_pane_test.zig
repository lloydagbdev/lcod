//! `diff_pane.zig`: the diff pane's model. These tests are the specification.
const std = @import("std");
const editor = @import("editor");
const pane = @import("diff_pane.zig");

const testing = std.testing;

const L = editor.DiffLine;

/// Two hunks: lines 2 (one changed line: two → TWO, with context one/three) and 10 (an added line, context nine/ten).
const hunk_a = [_]L{
    .{ .kind = .context, .old_line = 1, .new_line = 1, .text = "one" },
    .{ .kind = .removed, .old_line = 2, .new_line = 0, .text = "two" },
    .{ .kind = .added, .old_line = 0, .new_line = 2, .text = "TWO" },
    .{ .kind = .context, .old_line = 3, .new_line = 3, .text = "three" },
};
const hunk_b = [_]L{
    .{ .kind = .context, .old_line = 9, .new_line = 9, .text = "nine" },
    .{ .kind = .added, .old_line = 0, .new_line = 10, .text = "new" },
    .{ .kind = .context, .old_line = 10, .new_line = 11, .text = "ten" },
};
const hunks = [_]editor.DiffHunk{
    .{ .header = "@@ -1,3 +1,3 @@", .goto_line = 2, .lines = &hunk_a },
    .{ .header = "@@ -9,2 +9,3 @@", .goto_line = 10, .lines = &hunk_b },
};
const changed: editor.DiffView = .{ .status = .changed, .hunks = &hunks };

test "rows: a header per hunk and then its lines" {
    var p: pane.Pane = .{};
    try testing.expectEqual(@as(usize, 9), p.rowCount(changed)); // 1+4 + 1+3
    var cut = changed;
    cut.truncated = true;
    try testing.expectEqual(@as(usize, 10), p.rowCount(cut)); // and a note that more was cut
}

test "a status that is not a diff has no rows and says why" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var p: pane.Pane = .{};
    const cases = [_]struct { s: editor.DiffStatus, note: []const u8 }{
        .{ .s = .unchanged, .note = "no changes" },
        .{ .s = .untracked, .note = "not tracked by git" },
        .{ .s = .unavailable, .note = "no comparison here" },
        .{ .s = .too_large, .note = "too large to compare" },
    };
    for (cases) |c| {
        const v = try p.view(arena.allocator(), .{ .status = c.s, .hunks = &.{} }, 10);
        try testing.expectEqual(@as(usize, 0), v.lines.len);
        try testing.expectEqualStrings(c.note, v.note);
    }
}

test "the view shows the lines with their signs, numbers, tones and the cursor" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var p: pane.Pane = .{};
    const v = try p.view(arena.allocator(), changed, 20);
    try testing.expectEqual(@as(usize, 9), v.lines.len);
    try testing.expectEqual(@as(u8, '@'), v.lines[0].sign);
    try testing.expectEqualStrings("@@ -1,3 +1,3 @@", v.lines[0].text);
    try testing.expectEqual(pane.Tone.header, v.lines[0].tone);
    try testing.expect(v.lines[0].cursor);
    try testing.expect(!v.lines[1].cursor);
    try testing.expectEqual(@as(u8, ' '), v.lines[1].sign);
    try testing.expectEqual(pane.Tone.normal, v.lines[1].tone);
    try testing.expectEqual(@as(usize, 1), v.lines[1].old_line);
    try testing.expectEqual(@as(usize, 1), v.lines[1].new_line);
    try testing.expectEqual(@as(u8, '-'), v.lines[2].sign);
    try testing.expectEqual(pane.Tone.removed, v.lines[2].tone);
    try testing.expectEqual(@as(usize, 2), v.lines[2].old_line);
    try testing.expectEqual(@as(usize, 0), v.lines[2].new_line);
    try testing.expectEqualStrings("two", v.lines[2].text);
    try testing.expectEqual(@as(u8, '+'), v.lines[3].sign);
    try testing.expectEqual(pane.Tone.added, v.lines[3].tone);
    try testing.expectEqual(@as(usize, 2), v.lines[3].new_line);
    try testing.expectEqualStrings("@@ -9,2 +9,3 @@", v.lines[5].text);
}

test "a cut-short diff ends with a dim note" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var p: pane.Pane = .{};
    var cut = changed;
    cut.truncated = true;
    const v = try p.view(arena.allocator(), cut, 20);
    try testing.expectEqual(@as(usize, 10), v.lines.len);
    try testing.expectEqual(pane.Tone.dim, v.lines[9].tone);
    try testing.expectEqualStrings("more changes are not shown", v.lines[9].text);
    // Enter on the note does nothing
    p.cursor = 9;
    try testing.expectEqual(pane.Effect.none, p.key(cut, .enter, 20));
}

test "up and down move the cursor and stop at the ends; home and end go to the first and last row" {
    var p: pane.Pane = .{};
    try testing.expectEqual(pane.Effect.none, p.key(changed, .up, 20));
    try testing.expectEqual(@as(usize, 0), p.cursor);
    _ = p.key(changed, .down, 20);
    _ = p.key(changed, .down, 20);
    try testing.expectEqual(@as(usize, 2), p.cursor);
    _ = p.key(changed, .end, 20);
    try testing.expectEqual(@as(usize, 8), p.cursor);
    _ = p.key(changed, .down, 20);
    try testing.expectEqual(@as(usize, 8), p.cursor);
    _ = p.key(changed, .home, 20);
    try testing.expectEqual(@as(usize, 0), p.cursor);
}

test "the page keys move by the rows the host can show, and the scroll keeps the cursor in view" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var p: pane.Pane = .{};
    _ = p.key(changed, .page_down, 4);
    try testing.expectEqual(@as(usize, 4), p.cursor);
    var v = try p.view(arena.allocator(), changed, 4);
    try testing.expectEqual(@as(usize, 4), v.lines.len);
    var seen = false;
    for (v.lines) |l| if (l.cursor) {
        seen = true;
    };
    try testing.expect(seen);
    _ = p.key(changed, .end, 4);
    v = try p.view(arena.allocator(), changed, 4);
    try testing.expect(v.lines[v.lines.len - 1].cursor);
    _ = p.key(changed, .page_up, 4);
    try testing.expectEqual(@as(usize, 4), p.cursor);
}

test "next and previous hunk go to the headers" {
    var p: pane.Pane = .{};
    _ = p.key(changed, .down, 20);
    _ = p.key(changed, .next_hunk, 20);
    try testing.expectEqual(@as(usize, 5), p.cursor); // the second header
    _ = p.key(changed, .next_hunk, 20);
    try testing.expectEqual(@as(usize, 5), p.cursor); // no more
    _ = p.key(changed, .prev_hunk, 20);
    try testing.expectEqual(@as(usize, 0), p.cursor);
    _ = p.key(changed, .down, 20);
    _ = p.key(changed, .down, 20);
    _ = p.key(changed, .prev_hunk, 20); // from inside the first hunk: its own header
    try testing.expectEqual(@as(usize, 0), p.cursor);
}

test "Enter goes to the line: an added or context line's own, a removed line's hunk start, a header's" {
    var p: pane.Pane = .{};
    try testing.expectEqual(pane.Effect{ .goto = 2 }, p.key(changed, .enter, 20)); // header of the first hunk
    p.cursor = 1; // context "one": its buffer line
    try testing.expectEqual(pane.Effect{ .goto = 1 }, p.key(changed, .enter, 20));
    p.cursor = 2; // removed "two": no buffer line, the hunk's goto_line
    try testing.expectEqual(pane.Effect{ .goto = 2 }, p.key(changed, .enter, 20));
    p.cursor = 3; // added "TWO"
    try testing.expectEqual(pane.Effect{ .goto = 2 }, p.key(changed, .enter, 20));
    p.cursor = 7; // added "new" in the second hunk
    try testing.expectEqual(pane.Effect{ .goto = 10 }, p.key(changed, .enter, 20));
}

test "r reverts the hunk the cursor is in, at the hunk's own line" {
    var p: pane.Pane = .{};
    p.cursor = 7;
    try testing.expectEqual(pane.Effect{ .revert = 10 }, p.key(changed, .revert, 20));
    p.cursor = 1;
    try testing.expectEqual(pane.Effect{ .revert = 2 }, p.key(changed, .revert, 20));
    var none: pane.Pane = .{};
    try testing.expectEqual(pane.Effect.none, none.key(.{ .status = .unchanged, .hunks = &.{} }, .revert, 20));
    try testing.expectEqual(pane.Effect.none, none.key(.{ .status = .unchanged, .hunks = &.{} }, .enter, 20));
}

test "a cursor past the end after the diff shrank is clamped" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var p: pane.Pane = .{ .cursor = 50, .top = 40 };
    const v = try p.view(arena.allocator(), changed, 20);
    try testing.expectEqual(@as(usize, 9), v.lines.len);
    try testing.expectEqual(@as(usize, 8), p.cursor);
    try testing.expect(v.lines[8].cursor);
    p.reset();
    try testing.expectEqual(@as(usize, 0), p.cursor);
}

test "typed characters: n, p and r" {
    try testing.expectEqual(@as(?pane.Key, .next_hunk), pane.charKey('n'));
    try testing.expectEqual(@as(?pane.Key, .prev_hunk), pane.charKey('p'));
    try testing.expectEqual(@as(?pane.Key, .revert), pane.charKey('r'));
    try testing.expectEqual(@as(?pane.Key, null), pane.charKey('x'));
}
