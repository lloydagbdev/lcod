//! Line operations (duplicate, delete, move, indent, outdent, comment) and the Enter key's auto-indent. These tests are the specification; the
//! implementation is in `root.zig` (`Buffer`, section `// ---- lines ----`). They run on both storages.
const std = @import("std");
const core = @import("root.zig");

const testing = std.testing;

fn made(comptime B: type, text: []const u8, caret: usize) !B {
    var ed = try B.init(testing.allocator);
    errdefer ed.deinit();
    try ed.load(text);
    ed.comment_prefix = "//";
    try ed.run(.{ .move = .{ .to = caret } });
    return ed;
}

fn select(ed: anytype, from: usize, to: usize) !void {
    try ed.run(.{ .move = .{ .to = from } });
    try ed.run(.{ .extend = .{ .to = to } });
}

fn expectDoc(ed: anytype, want: []const u8) !void {
    try core.expectText(ed.text(), want);
}

fn head(ed: anytype) usize {
    return ed.sels.items[ed.primary].head;
}

pub fn suite(comptime B: type) !void {
    // ---- duplicate ----
    {
        var ed = try made(B, "a\nb\nc\n", 2);
        defer ed.deinit();
        try ed.run(.duplicate_lines);
        try expectDoc(&ed, "a\nb\nb\nc\n");
        try testing.expectEqual(@as(usize, 4), head(&ed)); // on the copy, same column
        try ed.run(.undo);
        try expectDoc(&ed, "a\nb\nc\n"); // one step
    }
    {
        var ed = try made(B, "ab\ncd\n", 4); // `c|d`
        defer ed.deinit();
        try ed.run(.duplicate_lines);
        try expectDoc(&ed, "ab\ncd\ncd\n");
        try testing.expectEqual(@as(usize, 7), head(&ed));
    }
    {
        var ed = try made(B, "a\nb\nc\n", 0);
        defer ed.deinit();
        try select(&ed, 0, 3); // `a\nb`
        try ed.run(.duplicate_lines);
        try expectDoc(&ed, "a\nb\na\nb\nc\n");
        try testing.expectEqual(@as(usize, 4), ed.sels.items[0].anchor); // the selection is on the copy
        try testing.expectEqual(@as(usize, 7), ed.sels.items[0].head);
    }
    {
        var ed = try made(B, "a\nb", 2); // the last line has no newline
        defer ed.deinit();
        try ed.run(.duplicate_lines);
        try expectDoc(&ed, "a\nb\nb");
        try testing.expectEqual(@as(usize, 4), head(&ed));
    }
    {
        var ed = try made(B, "a\nb\n", 0); // carets on two lines: each line is copied below itself
        defer ed.deinit();
        try ed.run(.{ .move = .{ .to = 0 } });
        try ed.run(.add_cursor_below);
        try ed.run(.{ .move = .line_end });
        try ed.run(.duplicate_lines);
        try expectDoc(&ed, "a\na\nb\nb\n");
    }

    // ---- delete ----
    {
        var ed = try made(B, "a\nb\nc\n", 2);
        defer ed.deinit();
        try ed.run(.delete_lines);
        try expectDoc(&ed, "a\nc\n");
        try testing.expectEqual(@as(usize, 2), head(&ed)); // on `c`
        try ed.run(.undo);
        try expectDoc(&ed, "a\nb\nc\n");
    }
    {
        var ed = try made(B, "a\nbbb\nc\n", 5); // at the end of `bbb`
        defer ed.deinit();
        try ed.run(.delete_lines);
        try expectDoc(&ed, "a\nc\n");
        try testing.expectEqual(@as(usize, 3), head(&ed)); // column 3 does not fit `c`: its end
    }
    {
        var ed = try made(B, "a\nb", 2); // the last line
        defer ed.deinit();
        try ed.run(.delete_lines);
        try expectDoc(&ed, "a"); // its own newline goes with it
        try testing.expectEqual(@as(usize, 0), head(&ed)); // same column on the new last line
    }
    {
        var ed = try made(B, "a\nb\nc\n", 0);
        defer ed.deinit();
        try select(&ed, 0, 3);
        try ed.run(.delete_lines);
        try expectDoc(&ed, "c\n");
        try testing.expectEqual(@as(usize, 0), head(&ed));
    }
    {
        var ed = try made(B, "x", 1);
        defer ed.deinit();
        try ed.run(.delete_lines);
        try expectDoc(&ed, "");
    }
    {
        var ed = try made(B, "a\nb\nc\n", 0);
        defer ed.deinit();
        try ed.run(.add_cursor_below); // lines 0 and 1
        try ed.run(.delete_lines);
        try expectDoc(&ed, "c\n");
    }

    // ---- move ----
    {
        var ed = try made(B, "a\nb\nc", 2);
        defer ed.deinit();
        try ed.run(.move_lines_up);
        try expectDoc(&ed, "b\na\nc");
        try testing.expectEqual(@as(usize, 0), head(&ed)); // the caret went along
        try ed.run(.move_lines_up); // at the top: nothing
        try expectDoc(&ed, "b\na\nc");
        try ed.run(.undo);
        try expectDoc(&ed, "a\nb\nc");
    }
    {
        var ed = try made(B, "a\nb\nc", 2);
        defer ed.deinit();
        try ed.run(.move_lines_down);
        try expectDoc(&ed, "a\nc\nb");
        try testing.expectEqual(@as(usize, 4), head(&ed));
        try ed.run(.move_lines_down); // at the bottom: nothing
        try expectDoc(&ed, "a\nc\nb");
    }
    {
        var ed = try made(B, "a\nb\nc\nd", 0);
        defer ed.deinit();
        try select(&ed, 2, 5); // `b\nc`
        try ed.run(.move_lines_up);
        try expectDoc(&ed, "b\nc\na\nd");
        try testing.expectEqual(@as(usize, 0), ed.sels.items[0].anchor);
        try testing.expectEqual(@as(usize, 3), ed.sels.items[0].head);
    }
    {
        var ed = try made(B, "a\nb\nc", 0);
        defer ed.deinit();
        try select(&ed, 0, 4); // `a\nb`, ending at the very start of `c`
        try ed.run(.move_lines_down);
        try expectDoc(&ed, "c\na\nb");
        try testing.expectEqual(@as(usize, 2), ed.sels.items[0].anchor); // `a` went along, below `c`
        try testing.expectEqual(@as(usize, 5), ed.sels.items[0].head); // the end is the end of the text: `a\nb` is still what is selected
    }
    { // the same selection with a line below `c`: the end of the selection goes with the lines
        var ed = try made(B, "a\nb\nc\nd", 0);
        defer ed.deinit();
        try select(&ed, 0, 4);
        try ed.run(.move_lines_down);
        try expectDoc(&ed, "c\na\nb\nd");
        try testing.expectEqual(@as(usize, 2), ed.sels.items[0].anchor);
        try testing.expectEqual(@as(usize, 6), ed.sels.items[0].head);
    }
    {
        var ed = try made(B, "a\nb\n", 0); // the text ends with a newline: it still does
        defer ed.deinit();
        try ed.run(.move_lines_down);
        try expectDoc(&ed, "b\na\n");
    }
    {
        var ed = try made(B, "a\nb", 0); // and one that does not end with one still does not
        defer ed.deinit();
        try ed.run(.move_lines_down);
        try expectDoc(&ed, "b\na");
    }

    // ---- indent and outdent ----
    {
        var ed = try made(B, "a\nb", 0);
        defer ed.deinit();
        try ed.run(.select_all);
        try ed.run(.indent);
        try expectDoc(&ed, "    a\n    b");
        try ed.run(.undo);
        try expectDoc(&ed, "a\nb");
    }
    {
        var ed = try made(B, "a\n\nb", 1); // a caret: its line; blank lines are left alone
        defer ed.deinit();
        try ed.run(.indent);
        try expectDoc(&ed, "    a\n\nb");
        try testing.expectEqual(@as(usize, 5), head(&ed)); // the caret went along
        try ed.run(.select_all);
        try ed.run(.indent);
        try expectDoc(&ed, "        a\n\n    b");
    }
    {
        var ed = try made(B, "a\nb\n", 0);
        defer ed.deinit();
        try select(&ed, 0, 2); // ends at the very start of `b`: that line is not touched
        try ed.run(.indent);
        try expectDoc(&ed, "    a\nb\n");
    }
    {
        var ed = try made(B, "a", 0); // Tab with a caret inserts spaces, as it did
        defer ed.deinit();
        try ed.run(.tab);
        try expectDoc(&ed, "    a");
    }
    {
        var ed = try made(B, "abc", 0); // Tab over a selection inside a line replaces it, as it did
        defer ed.deinit();
        try select(&ed, 1, 2);
        try ed.run(.tab);
        try expectDoc(&ed, "a    c");
    }
    {
        var ed = try made(B, "a\nb", 0); // Tab over lines indents them
        defer ed.deinit();
        try ed.run(.select_all);
        try ed.run(.tab);
        try expectDoc(&ed, "    a\n    b");
    }
    {
        var ed = try made(B, "    a\n  b\n\tc\nd\n      e", 0);
        defer ed.deinit();
        try ed.run(.select_all);
        try ed.run(.outdent);
        try expectDoc(&ed, "a\nb\nc\nd\n  e");
        try ed.run(.undo);
        try expectDoc(&ed, "    a\n  b\n\tc\nd\n      e");
    }
    {
        var ed = try made(B, "        x", 9); // a caret at the end of an indented line
        defer ed.deinit();
        try ed.run(.outdent);
        try expectDoc(&ed, "    x");
        try testing.expectEqual(@as(usize, 5), head(&ed));
        try ed.run(.outdent);
        try ed.run(.outdent);
        try expectDoc(&ed, "x");
        try testing.expectEqual(@as(usize, 1), head(&ed));
    }

    // ---- comments ----
    {
        var ed = try made(B, "a\nb", 0);
        defer ed.deinit();
        ed.comment_prefix = "";
        try testing.expect(!ed.available(.toggle_comment));
        try ed.run(.toggle_comment);
        try expectDoc(&ed, "a\nb");
        ed.comment_prefix = "//";
        try testing.expect(ed.available(.toggle_comment));
    }
    {
        var ed = try made(B, "a\n  b\n\nc", 0);
        defer ed.deinit();
        try ed.run(.select_all);
        try ed.run(.toggle_comment);
        try expectDoc(&ed, "// a\n//   b\n\n// c"); // at the smallest indentation; the blank line is left alone
        try ed.run(.toggle_comment);
        try expectDoc(&ed, "a\n  b\n\nc");
        try ed.run(.undo);
        try expectDoc(&ed, "// a\n//   b\n\n// c");
    }
    {
        var ed = try made(B, "  x", 3);
        defer ed.deinit();
        try ed.run(.toggle_comment);
        try expectDoc(&ed, "  // x");
        try testing.expectEqual(@as(usize, 6), head(&ed));
        try ed.run(.toggle_comment);
        try expectDoc(&ed, "  x");
        try testing.expectEqual(@as(usize, 3), head(&ed));
    }
    {
        var ed = try made(B, "//x", 3); // no space after the prefix: still taken off
        defer ed.deinit();
        try ed.run(.toggle_comment);
        try expectDoc(&ed, "x");
    }
    {
        var ed = try made(B, "// a\nb", 0); // a mix is commented, not uncommented
        defer ed.deinit();
        try ed.run(.select_all);
        try ed.run(.toggle_comment);
        try expectDoc(&ed, "// // a\n// b");
    }

    // ---- Enter keeps the indentation ----
    {
        var ed = try made(B, "    foo", 7);
        defer ed.deinit();
        try ed.run(.newline);
        try expectDoc(&ed, "    foo\n    ");
        try testing.expectEqual(@as(usize, 12), head(&ed));
        try ed.run(.undo);
        try expectDoc(&ed, "    foo"); // one step
    }
    {
        var ed = try made(B, "foo", 3);
        defer ed.deinit();
        try ed.run(.newline);
        try expectDoc(&ed, "foo\n"); // nothing to keep
    }
    {
        var ed = try made(B, "\tfoo", 4);
        defer ed.deinit();
        try ed.run(.newline);
        try expectDoc(&ed, "\tfoo\n\t"); // a tab is kept as a tab
    }
    {
        var ed = try made(B, "fn x() {", 8); // after an opening bracket: one level more
        defer ed.deinit();
        try ed.run(.newline);
        try expectDoc(&ed, "fn x() {\n    ");
        try testing.expectEqual(@as(usize, 13), head(&ed));
    }
    {
        var ed = try made(B, "  if (x) {", 10);
        defer ed.deinit();
        try ed.run(.newline);
        try expectDoc(&ed, "  if (x) {\n      "); // 2 + 4
    }
    {
        var ed = try made(B, "f() {}", 5); // between a bracket and its closer: the closer goes on its own line
        defer ed.deinit();
        try ed.run(.newline);
        try expectDoc(&ed, "f() {\n    \n}");
        try testing.expectEqual(@as(usize, 10), head(&ed)); // on the empty indented line
    }
    {
        var ed = try made(B, "  a(b)", 4); // between a bracket and its closer, indented
        defer ed.deinit();
        try ed.run(.newline);
        try expectDoc(&ed, "  a(\n      b)"); // `(` then `b)`: only an empty pair gets its own line
    }
    {
        var ed = try made(B, "  []", 3);
        defer ed.deinit();
        try ed.run(.newline);
        try expectDoc(&ed, "  [\n      \n  ]");
        try testing.expectEqual(@as(usize, 10), head(&ed));
    }
    {
        var ed = try made(B, "  a\n  b", 3); // two carets, each with its own line's indentation
        defer ed.deinit();
        try ed.run(.add_cursor_below);
        try ed.run(.{ .move = .line_end });
        try ed.run(.newline);
        try expectDoc(&ed, "  a\n  \n  b\n  ");
    }
    {
        var ed = try made(B, "    foo bar", 7); // in the middle of the line: the rest moves down with the indentation
        defer ed.deinit();
        try ed.run(.newline);
        try expectDoc(&ed, "    foo\n     bar");
    }
}

pub fn dedentSuite(comptime B: type) !void {
    // a closer on a line that is only blanks takes the base given
    {
        var ed = try made(B, "    f {\n        ", 16);
        defer ed.deinit();
        try ed.typeWith("}", &.{.{ .dedent = "    " }});
        try expectDoc(&ed, "    f {\n    }");
        try testing.expectEqual(@as(usize, 13), head(&ed));
    }
    // an empty base takes the blanks away
    {
        var ed = try made(B, "f {\n        ", 12);
        defer ed.deinit();
        try ed.typeWith(")", &.{.{ .dedent = "" }});
        try expectDoc(&ed, "f {\n)");
        try testing.expectEqual(@as(usize, 5), head(&ed));
    }
    // a line that has text before the caret is the plain insert, whatever the dedent says
    {
        var ed = try made(B, "    f(a", 7);
        defer ed.deinit();
        try ed.typeWith(")", &.{.{ .dedent = "" }});
        try expectDoc(&ed, "    f(a)");
        try testing.expectEqual(@as(usize, 8), head(&ed));
    }
    // a plain entry is the plain insert; a list of another length is plain everywhere too
    {
        var ed = try made(B, "    ", 4);
        defer ed.deinit();
        try ed.typeWith("}", &.{.plain});
        try expectDoc(&ed, "    }");
        try ed.typeWith("}", &.{ .{ .dedent = "" }, .{ .dedent = "" } });
        try expectDoc(&ed, "    }}");
        try ed.typeWith("x", null);
        try expectDoc(&ed, "    }}x");
    }
    // a selection is replaced as in the plain insert, with no dedent
    {
        var ed = try made(B, "    ab", 0);
        defer ed.deinit();
        try select(&ed, 4, 6);
        try ed.typeWith("}", &.{.{ .dedent = "" }});
        try expectDoc(&ed, "    }");
    }
    // two carets, one of them on a blank line: each gets its own
    {
        var ed = try made(B, "a\n    \nb(", 6);
        defer ed.deinit();
        try ed.run(.add_cursor_below);
        try testing.expectEqual(@as(usize, 2), ed.sels.items.len);
        try ed.typeWith(")", &.{ .{ .dedent = "" }, .plain });
        try expectDoc(&ed, "a\n)\nb()");
    }
    // one undo step
    {
        var ed = try made(B, "    f {\n        ", 16);
        defer ed.deinit();
        try ed.typeWith("}", &.{.{ .dedent = "    " }});
        try ed.run(.undo);
        try expectDoc(&ed, "    f {\n        ");
    }
}

test "the typed closer's dedent, on the flat storage" {
    try dedentSuite(core.BufferOf(core.Text));
}

test "the typed closer's dedent, on the gap buffer" {
    try dedentSuite(core.BufferOf(core.GapText));
}

pub fn hintSuite(comptime B: type) !void {
    // `.keep`: the line's own indentation, and no extra level though a bracket is just before the caret (a comment, a string)
    {
        var ed = try made(B, "    // see (", 12);
        defer ed.deinit();
        try ed.newlineWith(&.{.keep});
        try expectDoc(&ed, "    // see (\n    ");
        try testing.expectEqual(@as(usize, 17), head(&ed));
    }
    // `.top`: no indentation, whatever the line had
    {
        var ed = try made(B, "        a);", 11);
        defer ed.deinit();
        try ed.newlineWith(&.{.top});
        try expectDoc(&ed, "        a);\n");
        try testing.expectEqual(@as(usize, 12), head(&ed));
    }
    // `.inside(base)`: the base and one level, whatever the line the caret is on has
    {
        var ed = try made(B, "    g(\n            a,", 21);
        defer ed.deinit();
        try ed.newlineWith(&.{.{ .inside = "    " }});
        try expectDoc(&ed, "    g(\n            a,\n        ");
        try testing.expectEqual(@as(usize, 30), head(&ed));
    }
    // inside, and the next byte is the closer: the line takes the base only, and the closer stays after it
    {
        var ed = try made(B, "  g(a, )", 7);
        defer ed.deinit();
        try ed.newlineWith(&.{.{ .inside = "  " }});
        try expectDoc(&ed, "  g(a, \n  )");
    }
    // inside, between a bracket and its closer: the three-line form, the closer at the base
    {
        var ed = try made(B, "  g()", 4);
        defer ed.deinit();
        try ed.newlineWith(&.{.{ .inside = "  " }});
        try expectDoc(&ed, "  g(\n      \n  )");
        try testing.expectEqual(@as(usize, 11), head(&ed));
    }
    // a base that is tabs is kept as tabs, and the level is spaces as in the text rule
    {
        var ed = try made(B, "\tg(", 3);
        defer ed.deinit();
        try ed.newlineWith(&.{.{ .inside = "\t" }});
        try expectDoc(&ed, "\tg(\n\t    ");
    }
    // a hint list of another length, or none, is the text rule
    {
        var ed = try made(B, "  a(", 4);
        defer ed.deinit();
        try ed.newlineWith(&.{ .top, .top });
        try expectDoc(&ed, "  a(\n      ");
    }
    {
        var ed = try made(B, "  a(", 4);
        defer ed.deinit();
        try ed.newlineWith(null);
        try expectDoc(&ed, "  a(\n      ");
    }
    // two carets, each with its own hint, and one undo step undoes both
    {
        var ed = try made(B, "  a(\n  b", 4);
        defer ed.deinit();
        try ed.run(.add_cursor_below);
        try ed.run(.{ .move = .line_end });
        try ed.newlineWith(&.{ .{ .inside = "" }, .top });
        try expectDoc(&ed, "  a(\n    \n  b\n");
        try ed.run(.undo);
        try expectDoc(&ed, "  a(\n  b");
    }
    // a selection is replaced, as in the plain newline
    {
        var ed = try made(B, "  f(xyz, 1)", 4);
        defer ed.deinit();
        try select(&ed, 4, 7);
        try ed.newlineWith(&.{.{ .inside = "  " }});
        try expectDoc(&ed, "  f(\n      , 1)");
    }
}

test "line operations on the flat storage" {
    try suite(core.BufferOf(core.Text));
}

test "line operations on the gap buffer" {
    try suite(core.BufferOf(core.GapText));
}

test "the runtime's indent hints, on the flat storage" {
    try hintSuite(core.BufferOf(core.Text));
}

test "the runtime's indent hints, on the gap buffer" {
    try hintSuite(core.BufferOf(core.GapText));
}

pub fn typeSuite(comptime B: type) !void {
    // a bracket pairs: both halves, the caret between
    {
        var ed = try made(B, "x ", 2);
        defer ed.deinit();
        try ed.typeWith("(", &.{.{ .pair = ')' }});
        try expectDoc(&ed, "x ()");
        try testing.expectEqual(@as(usize, 3), head(&ed));
    }
    // a quote pairs the same way
    {
        var ed = try made(B, "x = ", 4);
        defer ed.deinit();
        try ed.typeWith("\"", &.{.{ .pair = '"' }});
        try expectDoc(&ed, "x = \"\"");
        try testing.expectEqual(@as(usize, 5), head(&ed));
    }
    // a step takes the byte after the caret: nothing is inserted
    {
        var ed = try made(B, "f()", 2);
        defer ed.deinit();
        try ed.typeWith(")", &.{.step});
        try expectDoc(&ed, "f()");
        try testing.expectEqual(@as(usize, 3), head(&ed));
        try testing.expect(ed.sels.items[0].isEmpty());
    }
    // a step with nothing after the caret is the plain insert
    {
        var ed = try made(B, "f(", 2);
        defer ed.deinit();
        try ed.typeWith(")", &.{.step});
        try expectDoc(&ed, "f()");
        try testing.expectEqual(@as(usize, 3), head(&ed));
    }
    // a selection that selects something: pair is the plain insert (the typed byte replaces the selection); so is a step
    {
        var ed = try made(B, "ab", 0);
        defer ed.deinit();
        try select(&ed, 0, 2);
        try ed.typeWith("(", &.{.{ .pair = ')' }});
        try expectDoc(&ed, "(");
        try testing.expectEqual(@as(usize, 1), head(&ed));
    }
    {
        var ed = try made(B, "a)b", 0);
        defer ed.deinit();
        try select(&ed, 0, 1);
        try ed.typeWith(")", &.{.step});
        try expectDoc(&ed, "))b"); // replaced `a` by `)`
    }
    // wrap: the selection is surrounded and stays selected, in its direction
    {
        var ed = try made(B, "a bc d", 0);
        defer ed.deinit();
        try select(&ed, 2, 4);
        try ed.typeWith("(", &.{.{ .wrap = ')' }});
        try expectDoc(&ed, "a (bc) d");
        try testing.expectEqual(@as(usize, 3), ed.sels.items[0].anchor);
        try testing.expectEqual(@as(usize, 5), ed.sels.items[0].head);
        try ed.typeWith("\"", &.{.{ .wrap = '"' }}); // wrapping again wraps the same text
        try expectDoc(&ed, "a (\"bc\") d");
        try testing.expectEqual(@as(usize, 4), ed.sels.items[0].anchor);
        try testing.expectEqual(@as(usize, 6), ed.sels.items[0].head);
        try ed.run(.undo); // one step each
        try expectDoc(&ed, "a (bc) d");
    }
    {
        var ed = try made(B, "a bc d", 0);
        defer ed.deinit();
        try ed.run(.{ .move = .{ .to = 4 } });
        try ed.run(.{ .extend = .{ .to = 2 } }); // backwards: head before anchor
        try ed.typeWith("[", &.{.{ .wrap = ']' }});
        try expectDoc(&ed, "a [bc] d");
        try testing.expectEqual(@as(usize, 5), ed.sels.items[0].anchor);
        try testing.expectEqual(@as(usize, 3), ed.sels.items[0].head);
    }
    // wrap over several lines, and with two selections
    {
        var ed = try made(B, "ab\ncd", 0);
        defer ed.deinit();
        try select(&ed, 1, 4);
        try ed.typeWith("{", &.{.{ .wrap = '}' }});
        try expectDoc(&ed, "a{b\nc}d");
    }
    {
        var ed = try made(B, "ab cd", 0);
        defer ed.deinit();
        try ed.setSelections(&.{ .{ .anchor = 0, .head = 2, .goal_col = 2 }, .{ .anchor = 3, .head = 5, .goal_col = 5 } }, 0);
        try testing.expectEqual(@as(usize, 2), ed.sels.items.len);
        try ed.typeWith("'", &.{ .{ .wrap = '\'' }, .{ .wrap = '\'' } });
        try expectDoc(&ed, "'ab' 'cd'");
        try testing.expectEqual(@as(usize, 1), ed.sels.items[0].anchor);
        try testing.expectEqual(@as(usize, 3), ed.sels.items[0].head);
        try testing.expectEqual(@as(usize, 6), ed.sels.items[1].anchor);
        try testing.expectEqual(@as(usize, 8), ed.sels.items[1].head);
    }
    // wrap with a caret that selects nothing is the plain insert
    {
        var ed = try made(B, "ab", 1);
        defer ed.deinit();
        try ed.typeWith("(", &.{.{ .wrap = ')' }});
        try expectDoc(&ed, "a(b");
    }
    // the electric closer through the same method
    {
        var ed = try made(B, "    f {\n        ", 16);
        defer ed.deinit();
        try ed.typeWith("}", &.{.{ .dedent = "    " }});
        try expectDoc(&ed, "    f {\n    }");
        try testing.expectEqual(@as(usize, 13), head(&ed));
    }
    // null and a list of another length are the plain insert
    {
        var ed = try made(B, "", 0);
        defer ed.deinit();
        try ed.typeWith("(", null);
        try expectDoc(&ed, "(");
        try ed.typeWith("[", &.{ .{ .pair = ']' }, .step });
        try expectDoc(&ed, "([");
    }
    // two carets, each its own action: one pairs, one steps
    {
        var ed = try made(B, "a\nb()", 1);
        defer ed.deinit();
        try ed.run(.add_cursor_below);
        try testing.expectEqual(@as(usize, 2), ed.sels.items.len);
        ed.sels.items[1] = .{ .anchor = 4, .head = 4, .goal_col = ed.cellAt(4) }; // between `(` and `)` of line 1
        try ed.typeWith("(", &.{ .{ .pair = ')' }, .step });
        try expectDoc(&ed, "a()\nb()");
        try testing.expectEqual(@as(usize, 2), ed.sels.items[0].head);
        try testing.expectEqual(@as(usize, 7), ed.sels.items[1].head);
    }
    // two carets that both pair: the carets follow their own text
    {
        var ed = try made(B, "a\nb", 1);
        defer ed.deinit();
        try ed.run(.add_cursor_below);
        try ed.run(.{ .move = .line_end });
        try ed.typeWith("(", &.{ .{ .pair = ')' }, .{ .pair = ')' } });
        try expectDoc(&ed, "a()\nb()");
        try testing.expectEqual(@as(usize, 2), ed.sels.items.len);
        try testing.expectEqual(@as(usize, 2), ed.sels.items[0].head);
        try testing.expectEqual(@as(usize, 6), ed.sels.items[1].head);
    }
    // one undo step for a pair
    {
        var ed = try made(B, "x ", 2);
        defer ed.deinit();
        try ed.typeWith("{", &.{.{ .pair = '}' }});
        try ed.run(.undo);
        try expectDoc(&ed, "x ");
    }
    // a step changes no text: one undo undoes the edit before it, not the step
    {
        var ed = try made(B, "", 0);
        defer ed.deinit();
        try ed.typeWith("(", &.{.{ .pair = ')' }});
        try ed.typeWith(")", &.{.step});
        try expectDoc(&ed, "()");
        try testing.expectEqual(@as(usize, 2), head(&ed));
        try ed.run(.undo);
        try expectDoc(&ed, "");
    }
}

test "typing with the runtime's say, on the flat storage" {
    try typeSuite(core.BufferOf(core.Text));
}

test "typing with the runtime's say, on the gap buffer" {
    try typeSuite(core.BufferOf(core.GapText));
}

pub fn deleteBackSuite(comptime B: type) !void {
    // a flagged caret deletes both halves
    {
        var ed = try made(B, "f()", 2);
        defer ed.deinit();
        try ed.deleteBackWith(&.{true});
        try expectDoc(&ed, "f");
        try testing.expectEqual(@as(usize, 1), head(&ed));
    }
    // not flagged, null, a list of another length: the plain delete
    {
        var ed = try made(B, "f()", 2);
        defer ed.deinit();
        try ed.deleteBackWith(&.{false});
        try expectDoc(&ed, "f)");
        try ed.deleteBackWith(null);
        try expectDoc(&ed, ")");
        try ed.deleteBackWith(&.{ true, true }); // two entries for one selection: the plain delete, and at 0 it deletes nothing
        try expectDoc(&ed, ")");
    }
    // a selection is deleted as it is, flagged or not
    {
        var ed = try made(B, "(ab)", 0);
        defer ed.deinit();
        try select(&ed, 1, 3);
        try ed.deleteBackWith(&.{true});
        try expectDoc(&ed, "()");
    }
    // two carets: one in an empty pair, one that is not; one undo step
    {
        var ed = try made(B, "()\nab", 1);
        defer ed.deinit();
        try ed.setSelections(&.{ .{ .anchor = 1, .head = 1, .goal_col = 1 }, .{ .anchor = 5, .head = 5, .goal_col = 2 } }, 0);
        try ed.deleteBackWith(&.{ true, false });
        try expectDoc(&ed, "\na");
        try ed.run(.undo);
        try expectDoc(&ed, "()\nab");
    }
    // at the start of the text there is nothing to delete, flagged or not
    {
        var ed = try made(B, "()", 0);
        defer ed.deinit();
        try ed.deleteBackWith(&.{true});
        try expectDoc(&ed, "()");
    }
}

test "backspace between a pair, on the flat storage" {
    try deleteBackSuite(core.BufferOf(core.Text));
}

test "backspace between a pair, on the gap buffer" {
    try deleteBackSuite(core.BufferOf(core.GapText));
}

pub fn tabWidthSuite(comptime B: type) !void {
    // Tab inserts `tab_width` spaces
    {
        var ed = try made(B, "x", 0);
        defer ed.deinit();
        ed.tab_width = 2;
        try ed.run(.tab);
        try expectDoc(&ed, "  x");
        try testing.expectEqual(@as(usize, 2), head(&ed));
    }
    {
        var ed = try made(B, "x", 0);
        defer ed.deinit();
        ed.tab_width = 8;
        try ed.run(.tab);
        try expectDoc(&ed, "        x");
    }
    // indent and outdent a selection of lines by `tab_width`; an outdent takes up to that many spaces
    {
        var ed = try made(B, "a\nb", 0);
        defer ed.deinit();
        ed.tab_width = 3;
        try select(&ed, 0, 3);
        try ed.run(.indent);
        try expectDoc(&ed, "   a\n   b");
        try ed.run(.outdent);
        try expectDoc(&ed, "a\nb");
        var odd = try made(B, "     a", 6); // five spaces: one outdent of width 3 leaves two
        defer odd.deinit();
        odd.tab_width = 3;
        try odd.run(.outdent);
        try expectDoc(&odd, "  a");
    }
    // Enter after an opening bracket indents one level of `tab_width`: the text rule, a hint and the three-line form
    {
        var ed = try made(B, "f {", 3);
        defer ed.deinit();
        ed.tab_width = 2;
        try ed.run(.newline);
        try expectDoc(&ed, "f {\n  ");
        try testing.expectEqual(@as(usize, 6), head(&ed));
    }
    {
        var ed = try made(B, "f {}", 3);
        defer ed.deinit();
        ed.tab_width = 2;
        try ed.run(.newline);
        try expectDoc(&ed, "f {\n  \n}");
        try testing.expectEqual(@as(usize, 6), head(&ed));
    }
    {
        var ed = try made(B, "g(", 2);
        defer ed.deinit();
        ed.tab_width = 3;
        try ed.newlineWith(&.{.{ .inside = " " }});
        try expectDoc(&ed, "g(\n    "); // the base (one space) and one level (three)
    }
    // display columns: a tab stop is `tab_width` cells
    {
        var ed = try made(B, "\tx", 0);
        defer ed.deinit();
        try testing.expectEqual(@as(usize, 4), ed.cellAt(1)); // the default
        ed.tab_width = 3;
        try testing.expectEqual(@as(usize, 3), ed.cellAt(1));
        ed.tab_width = 8;
        try testing.expectEqual(@as(usize, 8), ed.cellAt(1));
    }
}

test "tab width, on the flat storage" {
    try tabWidthSuite(core.BufferOf(core.Text));
}

test "tab width, on the gap buffer" {
    try tabWidthSuite(core.BufferOf(core.GapText));
}
