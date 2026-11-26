const std = @import("std");
const term = @import("term");
const select = @import("term_select.zig");

const testing = std.testing;
const gpa = testing.allocator;
const Selection = select.Selection;

fn screen(cols: u16, rows: u16, output: []const u8) !term.term.Term {
    if (!term.available) return error.SkipZigTest;
    const t = try term.createTerm(gpa, testing.io, .{ .cols = cols, .rows = rows });
    t.feed(output);
    try t.refresh();
    return t;
}

fn at(col: u16, row: u32) select.Point {
    return .{ .col = col, .row = row };
}

fn expectText(t: term.term.Term, s: Selection, want: ?[]const u8) !void {
    const got = try s.text(gpa, t);
    defer if (got) |g| gpa.free(g);
    if (want) |w| return testing.expectEqualStrings(w, got orelse return error.NothingSelected);
    try testing.expect(got == null);
}

test "by cells: nothing for a click, then from the anchor to the head either way round" {
    const t = try screen(20, 5, "hello world\r\nsecond line\r\n");
    defer t.destroy();
    var s = Selection.begin(at(6, 0), .cell);
    try testing.expect(s.range(t) == null);
    s.extend(at(6, 0));
    try testing.expect(s.range(t) == null); // never left the cell
    s.extend(at(10, 0));
    try expectText(t, s, "world");
    s.extend(at(2, 0)); // backwards
    try expectText(t, s, "llo w");
    s.extend(at(6, 0)); // back on the anchor after moving: that one cell
    try expectText(t, s, "w");
    s.extend(at(5, 1));
    try expectText(t, s, "world\nsecond");
    const r = s.range(t).?;
    try testing.expect(r.contains(19, 0) and r.contains(0, 1) and r.contains(5, 1));
    try testing.expect(!r.contains(5, 0) and !r.contains(6, 1) and !r.contains(0, 2));
}

test "by words: paths whole, delimiters alone, and a drag takes whole words" {
    const t = try screen(40, 5, "cat (src/a-b_c.zig), done\r\n");
    defer t.destroy();
    try expectText(t, Selection.begin(at(8, 0), .word), "src/a-b_c.zig");
    try expectText(t, Selection.begin(at(4, 0), .word), "(");
    var s = Selection.begin(at(1, 0), .word);
    s.extend(at(23, 0));
    try expectText(t, s, "cat (src/a-b_c.zig), done");
}

test "a word of wide characters is selected whole" {
    const t = try screen(20, 3, "x 漢字 y\r\n");
    defer t.destroy();
    try expectText(t, Selection.begin(at(2, 0), .word), "漢字");
    try expectText(t, Selection.begin(at(4, 0), .word), "漢字");
}

test "by lines, and a row wrapped by the width comes back as one line" {
    const t = try screen(10, 5, "abcdefghijKLM\r\nnext\r\n");
    defer t.destroy();
    var s = Selection.begin(at(3, 0), .line);
    try expectText(t, s, "abcdefghij");
    s.extend(at(0, 1));
    try expectText(t, s, "abcdefghijKLM");
    s.extend(at(0, 2));
    try expectText(t, s, "abcdefghijKLM\nnext");
}

test "rows of the history are selectable, and rows that are not there give nothing" {
    const t = try screen(20, 3, "one\r\ntwo\r\nthree\r\nfour\r\nfive");
    defer t.destroy();
    try testing.expect(t.totalRows() >= 5);
    var s = Selection.begin(at(0, 0), .cell);
    s.extend(at(2, 1));
    try expectText(t, s, "one\ntwo");
    var gone = Selection.begin(at(0, 5000), .cell);
    gone.extend(at(2, 5001));
    try expectText(t, gone, null);
}
