//! Pairs, expanding the selection and Enter's indentation, through the runtime on real files (a buffer with no path is never parsed). These tests are the
//! specification of `runtime_pairs.zig`, `runtime_expand.zig` and `runtime_indent.zig`.
const std = @import("std");
const core = @import("root.zig");

const testing = std.testing;

const Fixture = struct {
    tmp: testing.TmpDir,
    root: [:0]u8,
    rt: core.Runtime,
    snap: core.Snapshot,

    fn init(fx: *Fixture) !void {
        fx.tmp = testing.tmpDir(.{ .iterate = true });
        errdefer fx.tmp.cleanup();
        fx.root = try fx.tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
        errdefer testing.allocator.free(fx.root);
        fx.rt = try core.Runtime.init(testing.allocator, testing.io, fx.root, "scratch", "");
        errdefer fx.rt.deinit();
        fx.snap = core.Snapshot.init(testing.allocator);
    }

    fn deinit(fx: *Fixture) void {
        fx.snap.deinit();
        fx.rt.deinit();
        testing.allocator.free(fx.root);
        fx.tmp.cleanup();
    }

    /// Writes `data` as `name` and opens it (a small file is parsed before `open` returns).
    fn open(fx: *Fixture, name: []const u8, data: []const u8) !void {
        try fx.tmp.dir.writeFile(testing.io, .{ .sub_path = name, .data = data });
        _ = try fx.rt.open(name);
    }

    fn caret(fx: *Fixture, at: usize) !void {
        try fx.rt.run(.{ .move = .{ .to = at } });
    }

    /// The byte offsets (from the start of the first line) of every `pair` mark on the first line of the view, in order.
    fn marks(fx: *Fixture) ![]usize {
        _ = try fx.rt.snapshot(&fx.snap, 8, 0);
        var out: std.ArrayList(usize) = .empty;
        errdefer out.deinit(testing.allocator);
        for (fx.snap.rows()) |row| {
            if (row.line != 0) continue;
            for (row.decorations) |d| if (d.kind == .pair) try out.append(testing.allocator, d.start);
        }
        return out.toOwnedSlice(testing.allocator);
    }

    fn expectMarks(fx: *Fixture, want: []const usize) !void {
        const got = try fx.marks();
        defer testing.allocator.free(got);
        try testing.expectEqualSlices(usize, want, got);
    }

    fn sels(fx: *Fixture) []const core.Selection {
        return fx.rt.ws.current().selections();
    }

    fn expectSel(fx: *Fixture, i: usize, anchor: usize, head: usize) !void {
        try testing.expect(i < fx.sels().len);
        try testing.expectEqual(anchor, fx.sels()[i].anchor);
        try testing.expectEqual(head, fx.sels()[i].head);
    }

    fn text(fx: *Fixture) ![]u8 {
        _ = try fx.rt.snapshot(&fx.snap, 16, 0);
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(testing.allocator);
        for (fx.snap.rows(), 0..) |row, i| {
            if (i > 0) try out.append(testing.allocator, '\n');
            try out.appendSlice(testing.allocator, row.text);
        }
        return out.toOwnedSlice(testing.allocator);
    }

    fn expectText(fx: *Fixture, want: []const u8) !void {
        const got = try fx.text();
        defer testing.allocator.free(got);
        try testing.expectEqualStrings(want, got);
    }
};

// ------------------------------------------------------------------ the marks

test "the caret next to a bracket marks both delimiters; a bracket in a string is not one, and nothing is marked elsewhere" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.open("a.zig", "const x = f(a, \"b)\");\n");
    try fx.expectMarks(&.{}); // the caret is at 0
    try fx.caret(11); // before the `(`
    try fx.expectMarks(&.{ 11, 19 });
    try fx.caret(12); // after it
    try fx.expectMarks(&.{ 11, 19 });
    try fx.caret(20); // after the `)`
    try fx.expectMarks(&.{ 11, 19 });
    try fx.caret(17); // before the `)` that is inside the string
    try fx.expectMarks(&.{});
    try fx.caret(15); // before the opening quote
    try fx.expectMarks(&.{ 15, 18 });
    try fx.caret(13); // next to the comma
    try fx.expectMarks(&.{});
}

test "a file with no grammar is read as text: quotes and brackets pair, and a stale mark does not stay" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.open("b.txt", "say (hi) \"x\" (open\n");
    try fx.caret(4);
    try fx.expectMarks(&.{ 4, 7 });
    try fx.caret(9);
    try fx.expectMarks(&.{ 9, 11 }); // the quotes: `"x"`
    try fx.caret(13);
    try fx.expectMarks(&.{}); // `(` with no partner
    try fx.caret(4);
    try fx.expectMarks(&.{ 4, 7 });
    try fx.rt.run(.{ .insert = "zz" }); // the text changes before the caret's pair: the marks follow the new text
    try fx.expectMarks(&.{ 6, 9 }); // `say zz(hi)`: the caret is after `zz`, next to the `(`
}

test "the marks follow an edit and an undo" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.open("a.zig", "const x = f(a);\n");
    try fx.caret(12); // `(|a)`
    try fx.expectMarks(&.{ 11, 13 });
    try fx.rt.run(.delete_forward); // `f()`: the caret is between the brackets
    try fx.expectMarks(&.{ 11, 12 });
    try fx.rt.run(.undo);
    try fx.expectMarks(&.{ 11, 13 });
}

// ------------------------------------------------------------------ go to the partner, select the pair

test "goto_pair keeps the side of the delimiter, and goes back and forth" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.open("a.zig", "const x = f(a, b);\n");
    try testing.expect(!fx.rt.available(.goto_pair)); // the caret is at 0, next to nothing
    try fx.caret(11); // `|(`: outside the opener
    try testing.expect(fx.rt.available(.goto_pair));
    try fx.rt.run(.goto_pair);
    try fx.expectSel(0, 17, 17); // `)|`: outside the closer
    try fx.rt.run(.goto_pair);
    try fx.expectSel(0, 11, 11);
    try fx.caret(12); // `(|`: inside the opener
    try fx.rt.run(.goto_pair);
    try fx.expectSel(0, 16, 16); // `|)`
    try fx.rt.run(.goto_pair);
    try fx.expectSel(0, 12, 12);
    try fx.caret(14); // next to nothing: stays
    try fx.rt.run(.goto_pair);
    try fx.expectSel(0, 14, 14);
}

test "goto_pair and select_pair work for every caret, and leave the ones with no pair" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.open("a.zig", "const a = f(1);\nconst b = g(2);\nconst c = 3;\n");
    try fx.rt.ws.current().setSelections(&.{
        .{ .anchor = 11, .head = 11 }, // |( of f
        .{ .anchor = 27, .head = 27 }, // |( of g (line 2 starts at 16)
        .{ .anchor = 40, .head = 40 }, // next to nothing
    }, 0);
    try fx.rt.run(.goto_pair);
    try testing.expectEqual(@as(usize, 3), fx.sels().len);
    try fx.expectSel(0, 14, 14);
    try fx.expectSel(1, 30, 30);
    try fx.expectSel(2, 40, 40);
    try fx.rt.ws.current().setSelections(&.{
        .{ .anchor = 11, .head = 11 },
        .{ .anchor = 27, .head = 27 },
    }, 0);
    try fx.rt.run(.select_pair);
    try fx.expectSel(0, 11, 14);
    try fx.expectSel(1, 27, 30);
}

test "select_pair selects from the opener to the closer, quotes included, from either side" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.open("a.zig", "const s = \"hi\";\n");
    try fx.caret(14); // after the closing quote, before the `;`
    try fx.rt.run(.select_pair);
    try fx.expectSel(0, 10, 14); // `"hi"`
    try fx.caret(10);
    try fx.rt.run(.select_pair);
    try fx.expectSel(0, 10, 14);
}

// ------------------------------------------------------------------ expand and shrink

test "expand_selection grows by the tree and shrink_selection goes back down, step by step" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.open("a.zig", "const x = f(a, b);\n");
    try fx.caret(12); // in the name `a`
    try testing.expect(fx.rt.available(.expand_selection));
    try testing.expect(!fx.rt.available(.shrink_selection));
    try fx.rt.run(.expand_selection);
    try fx.expectSel(0, 12, 13); // a
    try fx.rt.run(.expand_selection);
    try fx.expectSel(0, 12, 16); // a, b
    try fx.rt.run(.expand_selection);
    try fx.expectSel(0, 11, 17); // (a, b)
    try fx.rt.run(.expand_selection);
    try fx.expectSel(0, 10, 17); // f(a, b)
    try testing.expect(fx.rt.available(.shrink_selection));
    try fx.rt.run(.shrink_selection);
    try fx.expectSel(0, 11, 17);
    try fx.rt.run(.shrink_selection);
    try fx.expectSel(0, 12, 16);
    try fx.rt.run(.shrink_selection);
    try fx.expectSel(0, 12, 13);
    try fx.rt.run(.shrink_selection);
    try fx.expectSel(0, 12, 12); // the caret it started from
    try testing.expect(!fx.rt.available(.shrink_selection));
    try fx.rt.run(.shrink_selection); // nothing more to go back to
    try fx.expectSel(0, 12, 12);
}

test "after any other command shrink has nothing to go back to" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.open("a.zig", "const x = f(a, b);\n");
    try fx.caret(12);
    try fx.rt.run(.expand_selection);
    try fx.rt.run(.expand_selection);
    try fx.rt.run(.{ .move = .right }); // the selection collapses and moves
    try testing.expect(!fx.rt.available(.shrink_selection));
    const before = fx.sels()[0];
    try fx.rt.run(.shrink_selection);
    try testing.expectEqual(before.head, fx.sels()[0].head);
    try testing.expectEqual(before.anchor, fx.sels()[0].anchor);

    // and so does an edit
    try fx.caret(12);
    try fx.rt.run(.expand_selection);
    try fx.rt.run(.{ .insert = "q" });
    try testing.expect(!fx.rt.available(.shrink_selection));
}

test "expansion works per caret, merges what grows into each other, and shrink restores every caret" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.open("a.zig", "const x = f(a, b);\n");
    try fx.rt.ws.current().setSelections(&.{ .{ .anchor = 12, .head = 12 }, .{ .anchor = 15, .head = 15 } }, 0);
    try fx.rt.run(.expand_selection);
    try testing.expectEqual(@as(usize, 2), fx.sels().len);
    try fx.expectSel(0, 12, 13); // a
    try fx.expectSel(1, 15, 16); // b
    try fx.rt.run(.expand_selection); // both become `a, b`: one selection
    try testing.expectEqual(@as(usize, 1), fx.sels().len);
    try fx.expectSel(0, 12, 16);
    try fx.rt.run(.shrink_selection);
    try testing.expectEqual(@as(usize, 2), fx.sels().len);
    try fx.expectSel(0, 12, 13);
    try fx.expectSel(1, 15, 16);
}

test "with no tree, expansion does nothing and is not available" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.open("b.txt", "f(a, b)\n");
    try fx.caret(2);
    try testing.expect(!fx.rt.available(.expand_selection));
    try fx.rt.run(.expand_selection);
    try fx.expectSel(0, 2, 2);
}

test "a selection at the top of the tree stays, and nothing is remembered for it" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.open("a.zig", "const x = 1;");
    try fx.rt.run(.select_all);
    try fx.rt.run(.expand_selection);
    try fx.expectSel(0, 0, 12);
    try testing.expect(!fx.rt.available(.shrink_selection));
}

// ------------------------------------------------------------------ Enter

test "Enter after a statement that went over several lines is indented as the block, not as its last line" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    const src = "fn f() void {\n    const x = g(\n        a,\n        b);\n}\n";
    try fx.open("a.zig", src);
    try fx.caret(std.mem.indexOf(u8, src, "b);").? + 3);
    try fx.rt.run(.newline);
    try fx.expectText("fn f() void {\n    const x = g(\n        a,\n        b);\n    \n}\n");
}

test "Enter inside a call is indented from the line where the call opens, even if the line above was indented otherwise" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    const src = "fn f() void {\n    g(\n            a,\n    );\n}\n";
    try fx.open("a.zig", src);
    try fx.caret(std.mem.indexOf(u8, src, "a,").? + 2);
    try fx.rt.run(.newline);
    try fx.expectText("fn f() void {\n    g(\n            a,\n        \n    );\n}\n");
}

test "Enter between braces opens the block, and at the top level after a closed statement there is no indentation" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.open("a.zig", "fn f() void {}\n");
    try fx.caret(13);
    try fx.rt.run(.newline);
    try fx.expectText("fn f() void {\n    \n}\n");

    var top: Fixture = undefined;
    try top.init();
    defer top.deinit();
    const src = "const x = foo(\n        a);\n";
    try top.open("b.zig", src);
    try top.caret(std.mem.indexOf(u8, src, ");").? + 2);
    try top.rt.run(.newline);
    try top.expectText("const x = foo(\n        a);\n\n");
}

test "Enter after a bracket in a comment does not indent further" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    const src = "fn f() void {\n    // see (\n}\n";
    try fx.open("a.zig", src);
    try fx.caret(std.mem.indexOf(u8, src, "(\n").? + 1);
    try fx.rt.run(.newline);
    try fx.expectText("fn f() void {\n    // see (\n    \n}\n");
}

test "Enter in a file with no grammar is the text rule, as before" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.open("a.txt", "  a (\n");
    try fx.caret(5);
    try fx.rt.run(.newline);
    try fx.expectText("  a (\n      \n");
}

test "Enter is one undo step with the tree as without" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    const src = "fn f() void {\n    g(a);\n}\n";
    try fx.open("a.zig", src);
    try fx.caret(std.mem.indexOf(u8, src, ";").? + 1);
    try fx.rt.run(.newline);
    try fx.rt.run(.undo);
    try fx.expectText("fn f() void {\n    g(a);\n}\n");
}

// ------------------------------------------------------------------ the electric closer

test "typing } on a blank line goes back to the indentation of the line where its block opens" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    const src = "fn f() void {\n    if (x) {\n        foo();\n        ";
    try fx.open("a.zig", src);
    try fx.caret(src.len);
    try fx.rt.run(.{ .insert = "}" });
    try fx.expectText("fn f() void {\n    if (x) {\n        foo();\n    }");
    try fx.expectSel(0, 47, 47);
}

test "typing ) and ] close their own kind, from the line where it opened" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    const src = "fn f() void {\n    g(\n        [\n            1,\n            ";
    try fx.open("a.zig", src);
    try fx.caret(src.len);
    try fx.rt.run(.{ .insert = "]" });
    try fx.expectText("fn f() void {\n    g(\n        [\n            1,\n        ]");
    try fx.rt.run(.newline);
    try fx.rt.run(.{ .insert = ")" });
    try fx.expectText("fn f() void {\n    g(\n        [\n            1,\n        ]\n    )");
}

test "typing a closer after text on the line, or on a line with no opener, does not move it" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    const src = "fn f() void {\n    g(a";
    try fx.open("a.zig", src);
    try fx.caret(src.len);
    try fx.rt.run(.{ .insert = ")" });
    try fx.expectText("fn f() void {\n    g(a)");

    var none: Fixture = undefined;
    try none.init();
    defer none.deinit();
    try none.open("b.zig", "const x = 1;\n    ");
    try none.caret(17);
    try none.rt.run(.{ .insert = "}" });
    try none.expectText("const x = 1;\n    }");
}

test "typing a closer in a comment does not move it" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    const src = "int f() {\n    /* a\n       \n    */\n}\n";
    try fx.open("a.c", src);
    try fx.caret(std.mem.indexOf(u8, src, "\n    */").?);
    try fx.rt.run(.{ .insert = "}" });
    try fx.expectText("int f() {\n    /* a\n       }\n    */\n}\n");
}

test "a file with no grammar, a paste and a longer text leave the text as typed" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.open("a.txt", "  {\n      ");
    try fx.caret(10);
    try fx.rt.run(.{ .insert = "}" });
    try fx.expectText("  {\n      }");

    var z: Fixture = undefined;
    try z.init();
    defer z.deinit();
    const src = "fn f() void {\n    if (x) {\n        ";
    try z.open("a.zig", src);
    try z.caret(src.len);
    try z.rt.run(.{ .paste = "}" });
    try z.expectText("fn f() void {\n    if (x) {\n        }");
    try z.rt.run(.{ .insert = "x" });
    try z.expectText("fn f() void {\n    if (x) {\n        }x");
}

test "the electric closer is one undo step, and works with tabs" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    const src = "fn f() void {\n\tif (x) {\n\t\tfoo();\n\t\t";
    try fx.open("a.zig", src);
    try fx.caret(src.len);
    try fx.rt.run(.{ .insert = "}" });
    try fx.expectText("fn f() void {\n\tif (x) {\n\t\tfoo();\n\t}");
    try fx.rt.run(.undo);
    try fx.expectText(src);
}

test "every caret gets its own closer" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    const src = "fn f() void {\n    if (a) {\n        if (c) {\n            \n            ";
    try fx.open("a.zig", src);
    try fx.caret(std.mem.indexOf(u8, src, "\n            \n").? + 13);
    try fx.rt.run(.add_cursor_below);
    try testing.expectEqual(@as(usize, 2), fx.sels().len);
    try fx.rt.run(.{ .insert = "}" });
    try fx.expectText("fn f() void {\n    if (a) {\n        if (c) {\n        }\n        }");
}
