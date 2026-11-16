//! A double click selects the word, a triple click the line. These tests are the specification; `words.wordAt` and
//! `Buffer.selectWordAt` / `selectLineAt` in `root.zig` are to be written to pass them. The buffer ones run on both storages.
const std = @import("std");
const core = @import("root.zig");
const words = @import("words.zig");

const testing = std.testing;

// foo bar_baz  (x)\nnext\n\nend   0 f, 3 space, 4 b, 7 _, 11-12 spaces, 13 (, 14 x, 15 ), 16 newline, 17 n .. 20 t, 21 newline, 22 newline, 23 e .. 25 d
const sample = "foo bar_baz  (x)\nnext\n\nend";

fn made(comptime B: type, text: []const u8) !B {
    var ed = try B.init(testing.allocator);
    errdefer ed.deinit();
    try ed.load(text);
    return ed;
}

fn expectSel(ed: anytype, anchor: usize, head: usize) !void {
    try testing.expectEqual(@as(usize, 1), ed.sels.items.len);
    const s = ed.sels.items[ed.primary];
    try testing.expectEqual(anchor, s.anchor);
    try testing.expectEqual(head, s.head);
}

fn span(text: anytype, at: usize) [2]usize {
    const r = words.wordAt(text, at);
    return .{ r.start, r.end };
}

test "wordAt: the run of the same class around a byte" {
    var t: core.Text = .{ .gpa = testing.allocator };
    defer t.deinit();
    try t.setAll(sample);
    try testing.expectEqual([2]usize{ 0, 3 }, span(&t, 0)); // start of "foo"
    try testing.expectEqual([2]usize{ 0, 3 }, span(&t, 2));
    try testing.expectEqual([2]usize{ 4, 11 }, span(&t, 8)); // "bar_baz": the underscore is part of a word
    try testing.expectEqual([2]usize{ 3, 4 }, span(&t, 3)); // one blank
    try testing.expectEqual([2]usize{ 11, 13 }, span(&t, 12)); // two blanks
    try testing.expectEqual([2]usize{ 13, 14 }, span(&t, 13)); // "(" alone: "x" is a word
    try testing.expectEqual([2]usize{ 15, 16 }, span(&t, 15));
    try testing.expectEqual([2]usize{ 14, 15 }, span(&t, 14));
    try testing.expectEqual([2]usize{ 17, 21 }, span(&t, 21)); // at the newline: the run that ends there
    try testing.expectEqual([2]usize{ 22, 22 }, span(&t, 22)); // an empty line
    try testing.expectEqual([2]usize{ 23, 26 }, span(&t, 26)); // at the end of the text
    try testing.expectEqual([2]usize{ 23, 26 }, span(&t, 99)); // past the end counts as the end
}

fn suite(comptime B: type) !void {
    { // a word: the head ends up at its end, whichever cell of it was hit
        var ed = try made(B, sample);
        defer ed.deinit();
        try ed.run(.{ .select_word_at = .{ .line = 0, .cell = 5 } });
        try expectSel(&ed, 4, 11);
        try ed.run(.{ .select_word_at = .{ .line = 0, .cell = 0 } });
        try expectSel(&ed, 0, 3);
    }
    { // blanks and punctuation are runs too
        var ed = try made(B, sample);
        defer ed.deinit();
        try ed.run(.{ .select_word_at = .{ .line = 0, .cell = 11 } });
        try expectSel(&ed, 11, 13);
        try ed.run(.{ .select_word_at = .{ .line = 0, .cell = 13 } });
        try expectSel(&ed, 13, 14);
    }
    { // past the end of a line: the last run of it; an empty line selects nothing
        var ed = try made(B, sample);
        defer ed.deinit();
        try ed.run(.{ .select_word_at = .{ .line = 1, .cell = 40 } });
        try expectSel(&ed, 17, 21);
        try ed.run(.{ .select_word_at = .{ .line = 2, .cell = 3 } });
        try expectSel(&ed, 22, 22);
    }
    { // it leaves one caret, however many there were, and is not a text change
        var ed = try made(B, sample);
        defer ed.deinit();
        try ed.run(.add_cursor_below);
        try ed.run(.add_cursor_below);
        try ed.run(.{ .select_word_at = .{ .line = 3, .cell = 1 } });
        try expectSel(&ed, 23, 26);
        try core.expectText(ed.text(), sample);
    }
    { // a triple click: the line with its newline; the last line has none
        var ed = try made(B, sample);
        defer ed.deinit();
        try ed.run(.{ .select_line_at = 0 });
        try expectSel(&ed, 0, 17);
        try ed.run(.{ .select_line_at = 2 });
        try expectSel(&ed, 22, 23);
        try ed.run(.{ .select_line_at = 3 });
        try expectSel(&ed, 23, 26);
        try ed.run(.{ .select_line_at = 99 }); // clamped to the last line
        try expectSel(&ed, 23, 26);
    }
    { // dragging on from a double click keeps the anchor at the start of the word
        var ed = try made(B, sample);
        defer ed.deinit();
        try ed.run(.{ .select_word_at = .{ .line = 0, .cell = 5 } });
        try ed.run(.{ .extend = .{ .to_line_cell = .{ .line = 1, .cell = 2 } } });
        try expectSel(&ed, 4, 19);
    }
}

test "selecting by word and by line on the flat storage" {
    try suite(core.BufferOf(core.Text));
}

test "selecting by word and by line on the gap buffer" {
    try suite(core.BufferOf(core.GapText));
}
