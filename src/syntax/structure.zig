//! What the syntax tree says about the structure of the text, beyond colour: which delimiter pairs with which, what the next larger piece around a
//! selection is, and which bracket pair the caret is inside. All of it reads the tree the parser holds (`Syntax.tree`); while a parse is unfinished
//! that is the previous tree, moved through the edits, and without any tree (none yet, or none for this file) every function says "no answer" and the
//! caller falls back to reading the text.
//!
//! A *pair* is a node of the tree whose first and last bytes are matching delimiters: `()`, `[]`, `{}`, `<>`, `""`, `''` or a pair of backticks
//! (the whole node, so a string literal, a char literal, an argument list, a block, `<stdio.h>` in C). A delimiter that is only part of an operator is
//! not one: in `a < b` the `<` belongs to a node that starts with `a`, so it has no partner, and a bracket inside a string or a comment is part of
//! the text of that string or comment, not a delimiter. A node the parser had to invent (a missing closer while the user is typing) or an error node is
//! not a pair either.
const std = @import("std");
const syntax = @import("syntax.zig");
const c = @import("ts_c");

pub const Syntax = syntax.Syntax;
pub const Source = syntax.Source;

/// A half-open range of bytes.
pub const Range = struct { start: usize, end: usize };

/// The two delimiters of a pair: each is one byte.
pub const Pair = struct { open: Range, close: Range };

/// The pair that has a delimiter at the byte `at` (the opener or the closer), the smallest one if several nodes qualify, or null: no tree, `at` is not
/// a delimiter of a node of the tree, or the node is an error or has a missing closer.
pub fn pairAt(sx: *const Syntax, src: Source, at: usize) ?Pair {
    _ = sx;
    _ = src;
    _ = at;
    @panic("TODO");
}

/// The range one step larger than `[start, end)` that follows the tree, or null at the top (or with no tree). Walking up from the smallest named node
/// that covers the range, each node offers its *inside* first when it is a pair (the text between the delimiters, if that is not empty and differs from
/// what is selected), then the node itself; the first offer that strictly contains `[start, end)` is the answer. So from `a` in `f(a, b)` the steps are
/// `a`, `a, b`, `(a, b)`, `f(a, b)`, and so on up to the whole text.
pub fn expandFrom(sx: *const Syntax, src: Source, start: usize, end: usize) ?Range {
    _ = sx;
    _ = src;
    _ = start;
    _ = end;
    @panic("TODO");
}

/// The innermost pair of brackets (`()`, `[]`, `{}`; not quotes, not `<>`) the caret at `at` is inside: the opener ends at or before `at` and the
/// closer starts at or after it. A caret just after the closer is outside. Null at the top level or with no tree.
pub fn containerAt(sx: *const Syntax, src: Source, at: usize) ?Pair {
    _ = sx;
    _ = src;
    _ = at;
    @panic("TODO");
}

/// Whether the byte at `at` is inside a comment or a string (or character) literal according to the tree: the node there has a type that mentions
/// `comment`, `string` or `character`. False with no tree.
pub fn inCommentOrString(sx: *const Syntax, at: usize) bool {
    _ = sx;
    _ = at;
    @panic("TODO");
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

const Fixture = struct {
    slice: syntax.Slice,
    sx: Syntax,

    fn init(fx: *Fixture, lang: syntax.Lang, bytes: []const u8) !void {
        fx.slice = .{ .bytes = bytes };
        fx.sx = try Syntax.init(testing.allocator, lang);
        fx.sx.sync(&.{}, true);
        syntax.parseAll(&fx.sx, fx.slice.source());
    }

    fn deinit(fx: *Fixture) void {
        fx.sx.deinit();
    }

    fn src(fx: *const Fixture) Source {
        return fx.slice.source();
    }

    fn pair(fx: *Fixture, pos: usize) ?Pair {
        return pairAt(&fx.sx, fx.src(), pos);
    }

    /// The byte offset of the `n`th (0-based) occurrence of `needle`.
    fn at(fx: *const Fixture, needle: []const u8, n: usize) usize {
        var from: usize = 0;
        var k: usize = 0;
        while (std.mem.indexOfPos(u8, fx.slice.bytes, from, needle)) |i| : (k += 1) {
            if (k == n) return i;
            from = i + 1;
        }
        @panic("needle not found");
    }
};

fn expectPair(p: ?Pair, open: usize, close: usize) !void {
    try testing.expect(p != null);
    try testing.expectEqual(Range{ .start = open, .end = open + 1 }, p.?.open);
    try testing.expectEqual(Range{ .start = close, .end = close + 1 }, p.?.close);
}

test "zig: parentheses, braces and brackets pair with their partner from either side, and nest" {
    var fx: Fixture = undefined;
    try fx.init(.zig, "const x = ((a)) + f([1, 2]);\nfn g() void {\n    h();\n}\n");
    defer fx.deinit();
    const o1 = fx.at("((", 0);
    try expectPair(fx.pair(o1), o1, fx.at("))", 0) + 1); // the outer pair
    try expectPair(fx.pair(o1 + 1), o1 + 1, fx.at("))", 0)); // the inner one
    try expectPair(fx.pair(fx.at("))", 0) + 1), o1, fx.at("))", 0) + 1); // asked from the closer
    const br = fx.at("[", 0);
    try expectPair(fx.pair(br), br, fx.at("]", 0));
    const lb = fx.at("{", 0);
    try expectPair(fx.pair(lb), lb, fx.at("}", 0));
    try testing.expect(fx.pair(fx.at("a", 0)) == null); // not a delimiter
}

test "zig: quotes pair, a bracket inside a string or a comment has no partner, and the real one skips them" {
    var fx: Fixture = undefined;
    try fx.init(.zig, "const x = foo(a, \"b)\", 'c'); // )\n");
    defer fx.deinit();
    const open = fx.at("(", 0);
    try expectPair(fx.pair(open), open, fx.at(")", 1)); // the `)` after 'c', not the one in the string
    try testing.expect(fx.pair(fx.at(")", 0)) == null); // in the string
    try testing.expect(fx.pair(fx.at(")", 2)) == null); // in the comment
    const q = fx.at("\"", 0);
    try expectPair(fx.pair(q), q, fx.at("\"", 1));
    try expectPair(fx.pair(fx.at("\"", 1)), q, fx.at("\"", 1));
    const ch = fx.at("'", 0);
    try expectPair(fx.pair(ch), ch, fx.at("'", 1));
}

test "zig: a comparison is not a bracket, and a missing closer is no pair" {
    var fx: Fixture = undefined;
    try fx.init(.zig, "const c = a < b;\nconst d = a > b;\n");
    defer fx.deinit();
    try testing.expect(fx.pair(fx.at("<", 0)) == null);
    try testing.expect(fx.pair(fx.at(">", 0)) == null);

    var half: Fixture = undefined;
    try half.init(.zig, "const x = foo(a, b\nconst y = 1;\n"); // the closer is not there yet: the parser invents one
    defer half.deinit();
    try testing.expect(half.pair(half.at("(", 0)) == null);
}

test "c: angle brackets pair in an include and not in a shift or a comparison" {
    var fx: Fixture = undefined;
    try fx.init(.c, "#include <stdio.h>\nint f(int a) { return a >> 1 < 2; }\n");
    defer fx.deinit();
    const lt = fx.at("<", 0);
    try expectPair(fx.pair(lt), lt, fx.at(">", 0));
    try testing.expect(fx.pair(fx.at(">>", 0)) == null);
    try testing.expect(fx.pair(fx.at("<", 1)) == null);
    const lp = fx.at("{", 0);
    try expectPair(fx.pair(lp), lp, fx.at("}", 0));
}

test "json: objects, arrays and strings pair" {
    var fx: Fixture = undefined;
    try fx.init(.json, "{\"a\": [1, 2], \"b\": \"x\"}");
    defer fx.deinit();
    try expectPair(fx.pair(0), 0, fx.slice.bytes.len - 1);
    const br = fx.at("[", 0);
    try expectPair(fx.pair(br), br, fx.at("]", 0));
    const q = fx.at("\"", 0);
    try expectPair(fx.pair(q), q, fx.at("\"", 1));
}

test "no tree, no answer: nothing is parsed yet" {
    var sx = try Syntax.init(testing.allocator, .zig);
    defer sx.deinit();
    const slice: syntax.Slice = .{ .bytes = "f(x)" };
    try testing.expect(pairAt(&sx, slice.source(), 1) == null);
    try testing.expect(expandFrom(&sx, slice.source(), 2, 2) == null);
    try testing.expect(containerAt(&sx, slice.source(), 2) == null);
    try testing.expect(!inCommentOrString(&sx, 2));
}

test "any offset, even past the end, is answered without a panic" {
    var fx: Fixture = undefined;
    try fx.init(.zig, "const x = f(\"a\");\n");
    defer fx.deinit();
    for (0..fx.slice.bytes.len + 4) |i| {
        _ = fx.pair(i);
        _ = containerAt(&fx.sx, fx.src(), i);
        _ = expandFrom(&fx.sx, fx.src(), i, i);
        _ = inCommentOrString(&fx.sx, i);
    }
}

test "expandFrom: a name, the inside of the call, the call's parentheses, the call, then up to the whole text" {
    var fx: Fixture = undefined;
    try fx.init(.zig, "const x = f(a, b);\n");
    defer fx.deinit();
    const a = fx.at("a", 0);
    var r = expandFrom(&fx.sx, fx.src(), a, a).?; // a caret in the name
    try testing.expectEqual(Range{ .start = a, .end = a + 1 }, r);
    r = expandFrom(&fx.sx, fx.src(), r.start, r.end).?;
    try testing.expectEqual(Range{ .start = a, .end = a + 4 }, r); // `a, b`
    r = expandFrom(&fx.sx, fx.src(), r.start, r.end).?;
    try testing.expectEqual(Range{ .start = a - 1, .end = a + 5 }, r); // `(a, b)`
    r = expandFrom(&fx.sx, fx.src(), r.start, r.end).?;
    try testing.expectEqual(Range{ .start = a - 2, .end = a + 5 }, r); // `f(a, b)`
    // and on up: every step strictly larger and around the one before, ending at the text
    var steps: usize = 0;
    while (expandFrom(&fx.sx, fx.src(), r.start, r.end)) |next| : (steps += 1) {
        try testing.expect(next.start <= r.start and next.end >= r.end);
        try testing.expect(next.start < r.start or next.end > r.end);
        r = next;
        try testing.expect(steps < 20);
    }
    try testing.expect(steps >= 1);
    try testing.expectEqual(@as(usize, 0), r.start);
    try testing.expect(r.end >= fx.slice.bytes.len - 1); // the text (its last newline may or may not be in the root node)
}

test "expandFrom: inside a string, the text between the quotes comes before the string" {
    var fx: Fixture = undefined;
    try fx.init(.zig, "const s = \"hello world\";\n");
    defer fx.deinit();
    const h = fx.at("hello", 0);
    var r = expandFrom(&fx.sx, fx.src(), h + 2, h + 2).?;
    // the caret is in the literal's text: the first step is the text between the quotes (or a smaller piece of it), and the string with its quotes is among the next
    try testing.expect(r.start >= h and r.end <= h + 11);
    var seen_string = false;
    var guard: usize = 0;
    while (guard < 10) : (guard += 1) {
        if (r.start == h - 1 and r.end == h + 12) seen_string = true;
        r = expandFrom(&fx.sx, fx.src(), r.start, r.end) orelse break;
    }
    try testing.expect(seen_string);
}

test "expandFrom: the whole text has no larger step" {
    var fx: Fixture = undefined;
    try fx.init(.zig, "const x = 1;");
    defer fx.deinit();
    try testing.expect(expandFrom(&fx.sx, fx.src(), 0, fx.slice.bytes.len) == null);
}

test "containerAt: the innermost bracket pair around the caret, and none at the top level" {
    var fx: Fixture = undefined;
    try fx.init(.zig, "const y = 1;\nfn g(p: u8) void {\n    h(f(1));\n}\n");
    defer fx.deinit();
    try testing.expect(containerAt(&fx.sx, fx.src(), fx.at("const", 0) + 2) == null); // top level
    const inner = fx.at("1", 1); // the `1` in f(1)
    const p = containerAt(&fx.sx, fx.src(), inner).?;
    try testing.expectEqual(fx.at("(", 3), p.open.start); // f( ... )
    // between `{` and the first statement: the block
    const body = containerAt(&fx.sx, fx.src(), fx.at("h", 0)).?;
    try testing.expectEqual(fx.at("{", 0), body.open.start);
    // the edges: just after the opener and just before the closer are inside, just after the closer is outside
    const lb = fx.at("{", 0);
    try testing.expectEqual(lb, containerAt(&fx.sx, fx.src(), lb + 1).?.open.start);
    const rb = fx.at("}", 0);
    try testing.expectEqual(lb, containerAt(&fx.sx, fx.src(), rb).?.open.start);
    try testing.expect(containerAt(&fx.sx, fx.src(), rb + 1) == null);
    // a quote is not a container, nor are angle brackets
    try testing.expect(containerAt(&fx.sx, fx.src(), fx.at("u8", 0) + 1).?.open.start == fx.at("(", 0));
}

test "inCommentOrString: from the tree" {
    var fx: Fixture = undefined;
    try fx.init(.zig, "const s = \"ab\"; // note\nconst n = 1;\n");
    defer fx.deinit();
    try testing.expect(inCommentOrString(&fx.sx, fx.at("ab", 0)));
    try testing.expect(inCommentOrString(&fx.sx, fx.at("note", 0)));
    try testing.expect(!inCommentOrString(&fx.sx, fx.at("const", 1)));
    try testing.expect(!inCommentOrString(&fx.sx, fx.at("n", 0)));
}
