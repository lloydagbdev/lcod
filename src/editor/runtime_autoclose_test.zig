//! Auto-closing brackets and quotes, through the runtime on real files (a file with a known extension has a syntax tree, `b.txt` has none). These
//! tests are the specification of `runtime_autoclose.zig` (its module comment has the rules).
const std = @import("std");
const core = @import("root.zig");

const testing = std.testing;

const Fixture = struct {
    tmp: testing.TmpDir,
    root: [:0]u8,
    rt: core.Runtime,
    opened: usize = 0,

    fn init(fx: *Fixture) !void {
        fx.opened = 0;
        fx.tmp = testing.tmpDir(.{ .iterate = true });
        errdefer fx.tmp.cleanup();
        fx.root = try fx.tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
        errdefer testing.allocator.free(fx.root);
        fx.rt = try core.Runtime.init(testing.allocator, testing.io, fx.root, "scratch", "");
    }

    fn deinit(fx: *Fixture) void {
        fx.rt.deinit();
        testing.allocator.free(fx.root);
        fx.tmp.cleanup();
    }

    /// Writes `data` as a new file with the extension of `name` (a fresh file every time: opening a name again would show the old text), opens it
    /// and puts the caret at `at`.
    fn open(fx: *Fixture, name: []const u8, data: []const u8, at: usize) !void {
        fx.opened += 1;
        var buf: [32]u8 = undefined;
        const file = try std.fmt.bufPrint(&buf, "f{d}{s}", .{ fx.opened, name[std.mem.lastIndexOfScalar(u8, name, '.').?..] });
        try fx.tmp.dir.writeFile(testing.io, .{ .sub_path = file, .data = data });
        _ = try fx.rt.open(file);
        try fx.rt.run(.{ .move = .{ .to = at } });
    }

    fn type_(fx: *Fixture, s: []const u8) !void {
        try fx.rt.run(.{ .insert = s });
    }

    /// The document is `want` and the only caret is at `caret`.
    fn expect(fx: *Fixture, want: []const u8, caret: usize) !void {
        const got = try fx.rt.documentText(testing.allocator);
        defer testing.allocator.free(got);
        try testing.expectEqualStrings(want, got);
        const sels = fx.rt.selections();
        try testing.expectEqual(@as(usize, 1), sels.len);
        try testing.expect(sels[0].isEmpty());
        try testing.expectEqual(caret, sels[0].head);
    }

    fn expectDoc(fx: *Fixture, want: []const u8) !void {
        const got = try fx.rt.documentText(testing.allocator);
        defer testing.allocator.free(got);
        try testing.expectEqualStrings(want, got);
    }
};

test "an opening bracket at the end of the text closes itself, and Enter between them is the three-line form" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.open("a.zig", "fn main() void ", 15);
    try fx.type_("{");
    try fx.expect("fn main() void {}", 16);
    try fx.rt.run(.newline);
    try fx.expectDoc("fn main() void {\n    \n}");
}

test "a bracket closes itself before a closer, a space or the end of a line, and not before a word" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.open("a.zig", "f()", 2);
    try fx.type_("(");
    try fx.expect("f(())", 3);
    try fx.open("a.zig", "x = \nb", 4); // before a line break
    try fx.type_("[");
    try fx.expect("x = []\nb", 5);
    try fx.open("a.zig", "x  y", 1); // before a space
    try fx.type_("(");
    try fx.expect("x()  y", 2);
    try fx.open("a.zig", "ab", 0); // before a word: plain
    try fx.type_("(");
    try fx.expect("(ab", 1);
    try fx.open("a.zig", "a, b", 1); // before a comma
    try fx.type_("{");
    try fx.expect("a{}, b", 2);
}

test "a typed closer steps over the one that is there, when its opener is before the caret" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.open("a.zig", "x = ", 4);
    try fx.type_("(");
    try fx.type_("a");
    try fx.expect("x = (a)", 6);
    try fx.type_(")");
    try fx.expect("x = (a)", 7);
    // nothing to close: the closer is typed, and the one after it is left alone
    try fx.open("a.zig", "a)", 1);
    try fx.type_(")");
    try fx.expect("a))", 2);
    // a closer of another kind than the next byte is typed
    try fx.open("a.zig", "f(a)", 3);
    try fx.type_("]");
    try fx.expect("f(a])", 4);
}

test "no pair in a comment or a string; a bracket there is plain" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.open("a.zig", "const s = \"ab \";\n", 13); // inside the string, before a space
    try fx.type_("(");
    try fx.expectDoc("const s = \"ab( \";\n");
    try fx.open("a.zig", "// see \nconst x = 1;\n", 7); // in a comment, at the end of its line
    try fx.type_("(");
    try fx.expectDoc("// see (\nconst x = 1;\n");
}

test "a file with no grammar has no comment or string check, and still pairs" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.open("b.txt", "say ", 4);
    try fx.type_("(");
    try fx.expect("say ()", 5);
}

test "a quote closes itself after a space or an operator, and typing the closing quote steps over it" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.open("a.zig", "x = ", 4);
    try fx.type_("\"");
    try fx.expect("x = \"\"", 5);
    try fx.type_("a");
    try fx.expect("x = \"a\"", 6);
    try fx.type_("\"");
    try fx.expect("x = \"a\"", 7);
    // the same with a single quote, and a backtick
    try fx.open("a.zig", "c = ", 4);
    try fx.type_("'");
    try fx.expect("c = ''", 5);
    try fx.open("b.txt", "x ", 2);
    try fx.type_("`");
    try fx.expect("x ``", 3);
}

test "a quote does not pair after a word byte, after the same quote, or before a word" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.open("b.txt", "don", 3); // an apostrophe in a word
    try fx.type_("'");
    try fx.expect("don'", 4);
    try fx.open("b.txt", "x = \"\"", 6); // after a pair of the same quote
    try fx.type_("\"");
    try fx.expect("x = \"\"\"", 7);
    try fx.open("b.txt", "abc", 0); // before a word
    try fx.type_("\"");
    try fx.expect("\"abc", 1);
    try fx.open("b.txt", "x_", 2); // after an underscore
    try fx.type_("\"");
    try fx.expect("x_\"", 3);
    try fx.open("b.txt", "é", 2); // after a multibyte character
    try fx.type_("'");
    try fx.expect("é'", 3);
}

test "typing over a quote also works inside a string" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.open("a.zig", "const s = \"ab\";\n", 13); // at the closing quote
    try fx.type_("\"");
    try fx.expectDoc("const s = \"ab\";\n");
    try testing.expectEqual(@as(usize, 14), fx.rt.selections()[0].head);
}

test "more than one byte typed, and a closer or other text over a selection, are the plain insert" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.open("a.zig", "x = ", 4);
    try fx.type_("((");
    try fx.expect("x = ((", 6);
    try fx.open("a.zig", "ab", 0);
    try fx.rt.run(.{ .extend = .{ .to = 2 } });
    try fx.type_(")");
    try fx.expect(")", 1);
    try fx.open("a.zig", "ab", 0);
    try fx.rt.run(.{ .extend = .{ .to = 2 } });
    try fx.type_("z");
    try fx.expect("z", 1);
}

test "an opening bracket or a quote over a selection surrounds it, and the selection stays" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.open("a.zig", "x = foo bar", 4);
    try fx.rt.run(.{ .extend = .{ .to = 7 } });
    try fx.type_("(");
    try fx.expectDoc("x = (foo) bar");
    try testing.expectEqual(@as(usize, 5), fx.rt.selections()[0].anchor);
    try testing.expectEqual(@as(usize, 8), fx.rt.selections()[0].head);
    try fx.type_("\""); // again: around the same text
    try fx.expectDoc("x = (\"foo\") bar");
    try fx.rt.run(.undo);
    try fx.expectDoc("x = (foo) bar");
    // inside a string and a comment too, and with quotes and backticks, and over several lines
    try fx.open("a.zig", "const s = \"ab cd\";\n", 14);
    try fx.rt.run(.{ .extend = .{ .to = 16 } });
    try fx.type_("[");
    try fx.expectDoc("const s = \"ab [cd]\";\n");
    try fx.open("b.txt", "one\ntwo", 1);
    try fx.rt.run(.{ .extend = .{ .to = 5 } });
    try fx.type_("`");
    try fx.expectDoc("o`ne\nt`wo");
}

test "every caret decides for itself, and one undo takes the whole typing back" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.open("a.zig", "x\ny", 1);
    try fx.rt.run(.add_cursor_below);
    try fx.rt.run(.{ .move = .line_end });
    try fx.type_("(");
    try fx.expectDoc("x()\ny()");
    const sels = fx.rt.selections();
    try testing.expectEqual(@as(usize, 2), sels.len);
    try testing.expectEqual(@as(usize, 2), sels[0].head);
    try testing.expectEqual(@as(usize, 6), sels[1].head);
    try fx.rt.run(.undo);
    try fx.expectDoc("x\ny");
}

test "the electric closer is still what a closer on a blank line does, even before another closer" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.open("a.zig", "fn f() {\n    }", 13);
    try fx.type_("}");
    try fx.expect("fn f() {\n}}", 10);
}

test "Backspace between an empty pair deletes both halves; anywhere else it deletes one byte" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.open("a.zig", "f()", 2);
    try fx.rt.run(.delete_back);
    try fx.expect("f", 1);
    try fx.open("a.zig", "f(a)", 3); // not empty
    try fx.rt.run(.delete_back);
    try fx.expect("f()", 2);
    try fx.open("a.zig", "x = \"\"", 5);
    try fx.rt.run(.delete_back);
    try fx.expect("x = ", 4);
    try fx.open("a.zig", "g[]", 2);
    try fx.rt.run(.delete_back);
    try fx.expect("g", 1);
    try fx.open("a.zig", "(}", 1); // two different kinds are not a pair
    try fx.rt.run(.delete_back);
    try fx.expect("}", 0);
    try fx.open("b.txt", "a''", 2);
    try fx.rt.run(.delete_back);
    try fx.expect("a", 1);
}

test "typing a pair and Backspace are undone one step each" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.open("a.zig", "x = ", 4);
    try fx.type_("(");
    try fx.rt.run(.delete_back);
    try fx.expect("x = ", 4);
    try fx.rt.run(.undo);
    try fx.expect("x = ()", 5);
    try fx.rt.run(.undo);
    try fx.expect("x = ", 4);
}

test "in a Rust file a single quote after < or & is a lifetime and does not pair; elsewhere it is a char literal and pairs as always" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.open("a.rs", "fn f<", 5);
    try fx.type_("'");
    try fx.expect("fn f<'", 6);
    try fx.open("a.rs", "fn g(x: &", 9);
    try fx.type_("'");
    try fx.expect("fn g(x: &'", 10);
    // a char literal pairs, and typing over it works
    try fx.open("a.rs", "let c = ", 8);
    try fx.type_("'");
    try fx.expect("let c = ''", 9);
    try fx.type_("x");
    try fx.type_("'");
    try fx.expect("let c = 'x'", 11);
    // a comparison before a char literal is the one case that costs a keystroke, and it is the plain insert too
    try fx.open("a.rs", "if a <", 6);
    try fx.type_("'");
    try fx.expect("if a <'", 7);
    // the other quotes and brackets are not touched
    try fx.open("a.rs", "fn f<", 5);
    try fx.type_("\"");
    try fx.expect("fn f<\"\"", 6);
    try fx.open("a.rs", "x = ", 4);
    try fx.type_("(");
    try fx.expect("x = ()", 5);
}

test "the lifetime rule is for Rust files only" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.open("a.zig", "x <", 3);
    try fx.type_("'");
    try fx.expect("x <''", 4);
    try fx.open("b.txt", "a&", 2);
    try fx.type_("'");
    try fx.expect("a&''", 3);
}

test "a backtick pairs only where it is a quote: markdown, scripts and the web, not in code where it is plain" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    for ([_][]const u8{ "a.md", "a.markdown", "a.js", "a.ts", "a.tsx", "a.go", "a.sh", "a.sql" }) |name| {
        try fx.open(name, "x ", 2);
        try fx.type_("`");
        try fx.expect("x ``", 3);
    }
    for ([_][]const u8{ "a.zig", "a.c", "a.h", "a.cpp", "a.rs", "a.java", "a.py", "a.json", "a.toml" }) |name| {
        try fx.open(name, "x ", 2);
        try fx.type_("`");
        try fx.expect("x `", 3);
    }
    // a file of no known kind keeps pairing it (the text file test above), and so does a selection: wrapping is asked for
    try fx.open("a.zig", "one", 0);
    try fx.rt.run(.{ .extend = .{ .to = 3 } });
    try fx.type_("`");
    try fx.expectDoc("`one`");
}

test "in prose and in languages where a single quote is not a string, it does not pair" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    for ([_][]const u8{ "a.md", "a.markdown", "a.el", "a.lisp", "a.scm", "a.clj", "a.ml", "a.hs" }) |name| {
        try fx.open(name, "x ", 2);
        try fx.type_("'");
        try fx.expect("x '", 3);
    }
    // the double quote is still a pair there, and the single quote still pairs in code and in files of no known kind
    try fx.open("a.md", "x ", 2);
    try fx.type_("\"");
    try fx.expect("x \"\"", 3);
    try fx.open("a.py", "x ", 2);
    try fx.type_("'");
    try fx.expect("x ''", 3);
    try fx.open("a.txt", "x ", 2);
    try fx.type_("'");
    try fx.expect("x ''", 3);
    // a quote that is already there is still stepped over, and wrapping a selection still wraps, in markdown too
    try fx.open("a.md", "x ''", 3);
    try fx.type_("'");
    try fx.expect("x ''", 4);
    try fx.open("a.md", "one", 0);
    try fx.rt.run(.{ .extend = .{ .to = 3 } });
    try fx.type_("'");
    try fx.expectDoc("'one'");
}
