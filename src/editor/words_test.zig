//! Moving and deleting by words, and to the ends of the text. These tests are the specification; the implementation is in `words.zig` (the
//! boundaries) and `root.zig` (`Buffer`). The buffer ones run on both storages.
const std = @import("std");
const core = @import("root.zig");
const words = @import("words.zig");

const testing = std.testing;

// foo bar_baz  (x)\nnext     0 f, 3 space, 4 b, 7 _, 11-12 spaces, 13 (, 14 x, 15 ), 16 newline, 17 n .. 20 t, 21 end
const sample = "foo bar_baz  (x)\nnext";

fn made(comptime B: type, text: []const u8, caret: usize) !B {
    var ed = try B.init(testing.allocator);
    errdefer ed.deinit();
    try ed.load(text);
    try ed.run(.{ .move = .{ .to = caret } });
    return ed;
}

fn expectDoc(ed: anytype, want: []const u8) !void {
    try core.expectText(ed.text(), want);
}

fn head(ed: anytype) usize {
    return ed.sels.items[ed.primary].head;
}

test "word classes: letters, digits, underscore and non-ASCII are a word; blanks; the rest is punctuation; the newline is its own" {
    try testing.expectEqual(words.Class.word, words.classOf('a'));
    try testing.expectEqual(words.Class.word, words.classOf('Z'));
    try testing.expectEqual(words.Class.word, words.classOf('7'));
    try testing.expectEqual(words.Class.word, words.classOf('_'));
    try testing.expectEqual(words.Class.word, words.classOf(0xc3));
    try testing.expectEqual(words.Class.space, words.classOf(' '));
    try testing.expectEqual(words.Class.space, words.classOf('\t'));
    try testing.expectEqual(words.Class.punct, words.classOf('('));
    try testing.expectEqual(words.Class.punct, words.classOf('.'));
    try testing.expectEqual(words.Class.newline, words.classOf('\n'));
}

pub fn suite(comptime B: type) !void {
    // word right: to the end of the next word, over the blanks before it; the end of a line is a stop, and crossing it one step
    {
        var ed = try made(B, sample, 0);
        defer ed.deinit();
        const stops = [_]usize{ 3, 11, 14, 15, 16, 17, 21, 21 };
        for (stops) |want| {
            try ed.run(.{ .move = .word_right });
            try testing.expectEqual(want, head(&ed));
        }
    }
    // word left, the same back
    {
        var ed = try made(B, sample, 21);
        defer ed.deinit();
        const stops = [_]usize{ 17, 16, 15, 14, 13, 4, 0, 0 };
        for (stops) |want| {
            try ed.run(.{ .move = .word_left });
            try testing.expectEqual(want, head(&ed));
        }
    }
    // non-ASCII letters belong to the word: "héllo wörld"
    {
        var ed = try made(B, "héllo wörld", 0);
        defer ed.deinit();
        try ed.run(.{ .move = .word_right });
        try testing.expectEqual(@as(usize, 6), head(&ed)); // é is two bytes
        try ed.run(.{ .move = .word_right });
        try testing.expectEqual(@as(usize, 13), head(&ed));
        try ed.run(.{ .move = .word_left });
        try testing.expectEqual(@as(usize, 7), head(&ed));
    }
    // blanks only before the caret: back to the start of the line
    {
        var ed = try made(B, "a\n   b", 5); // before `b`, after three blanks
        defer ed.deinit();
        try ed.run(.{ .move = .word_left });
        try testing.expectEqual(@as(usize, 2), head(&ed)); // the start of its line, not past the newline
        try ed.run(.{ .move = .word_left });
        try testing.expectEqual(@as(usize, 1), head(&ed)); // then the end of the line before
    }
    // extending, from a selection, and several carets
    {
        var ed = try made(B, sample, 0);
        defer ed.deinit();
        try ed.run(.{ .extend = .word_right });
        try testing.expectEqual(@as(usize, 0), ed.sels.items[0].anchor);
        try testing.expectEqual(@as(usize, 3), ed.sels.items[0].head);
        try ed.run(.{ .extend = .word_right });
        try testing.expectEqual(@as(usize, 11), head(&ed));
        try ed.run(.{ .extend = .word_left });
        try testing.expectEqual(@as(usize, 4), head(&ed));
    }
    {
        var ed = try made(B, "ab cd\nef gh", 0);
        defer ed.deinit();
        try ed.run(.add_cursor_below);
        try ed.run(.{ .move = .word_right });
        try testing.expectEqual(@as(usize, 2), ed.sels.items.len);
        try testing.expectEqual(@as(usize, 2), ed.sels.items[0].head);
        try testing.expectEqual(@as(usize, 8), ed.sels.items[1].head);
    }
    // the ends of the text
    {
        var ed = try made(B, sample, 8);
        defer ed.deinit();
        try ed.run(.{ .move = .doc_end });
        try testing.expectEqual(@as(usize, 21), head(&ed));
        try ed.run(.{ .move = .doc_start });
        try testing.expectEqual(@as(usize, 0), head(&ed));
        try ed.run(.{ .extend = .doc_end });
        try testing.expectEqual(@as(usize, 0), ed.sels.items[0].anchor);
        try testing.expectEqual(@as(usize, 21), ed.sels.items[0].head);
    }
    // delete a word back and forward, in one undo step
    {
        var ed = try made(B, "foo bar_baz", 8);
        defer ed.deinit();
        try ed.run(.delete_word_back);
        try expectDoc(&ed, "foo baz");
        try testing.expectEqual(@as(usize, 4), head(&ed));
        try ed.run(.undo);
        try expectDoc(&ed, "foo bar_baz");
    }
    {
        var ed = try made(B, "foo bar_baz", 0);
        defer ed.deinit();
        try ed.run(.delete_word_forward);
        try expectDoc(&ed, " bar_baz");
        try ed.run(.delete_word_forward); // over the blank to the end of the next word
        try expectDoc(&ed, "");
        try ed.run(.delete_word_forward); // nothing left: nothing happens
        try expectDoc(&ed, "");
    }
    // across a line start: the newline goes
    {
        var ed = try made(B, "ab\ncd", 3);
        defer ed.deinit();
        try ed.run(.delete_word_back);
        try expectDoc(&ed, "abcd");
        try ed.run(.delete_word_back); // `ab`
        try expectDoc(&ed, "cd");
        try ed.run(.delete_word_back); // at the start: nothing
        try expectDoc(&ed, "cd");
    }
    // with a selection the selection goes, whatever the direction
    {
        var ed = try made(B, "foo bar baz", 0);
        defer ed.deinit();
        try ed.run(.{ .extend = .{ .to = 5 } });
        try ed.run(.delete_word_forward);
        try expectDoc(&ed, "ar baz");
    }
    // several carets, each deletes its word
    {
        var ed = try made(B, "ab cd\nef gh", 2);
        defer ed.deinit();
        try ed.run(.add_cursor_below);
        try ed.run(.delete_word_back);
        try expectDoc(&ed, " cd\n gh");
    }
}

test "words on the flat storage" {
    try suite(core.BufferOf(core.Text));
}

test "words on the gap buffer" {
    try suite(core.BufferOf(core.GapText));
}
