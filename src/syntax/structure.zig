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
    const tree = sx.tree orelse return null;
    if (byteAt(src, at) == null) return null; // past the end of the text
    const from = offset(at) orelse return null;
    const to = offset(at + 1) orelse return null;

    // The smallest node that covers the byte, then each ancestor that still has it as its first or last byte: the
    // delimiter an editor cares about is the edge of the innermost node whose edges it is.
    var node = c.ts_node_descendant_for_byte_range(c.ts_tree_root_node(tree), from, to);
    while (!c.ts_node_is_null(node)) {
        const s: usize = c.ts_node_start_byte(node);
        const e: usize = c.ts_node_end_byte(node);
        if (s != at and e != at + 1) return null; // this node no longer has `at` at an edge: nothing further up can
        if (pairOfNode(src, node)) |p| return p;
        // A grammar may keep a delimiter pair as two sibling tokens instead of a node of its own: tree-sitter-zig
        // 1.1.2 writes a call's `(` and `)` straight into `call_expression` (an *argument list* the docs call a pair),
        // so the parent that holds both is where they pair.
        if (e == s + 1) {
            const parent = c.ts_node_parent(node);
            if (!c.ts_node_is_null(parent)) {
                if (childPairContaining(src, parent, at, at + 1)) |p| {
                    if (p.open.start == at or p.close.start == at) return p;
                }
            }
        }
        node = c.ts_node_parent(node);
    }
    return null;
}

/// The range one step larger than `[start, end)` that follows the tree, or null at the top (or with no tree). Walking up from the smallest named node
/// that covers the range, each node offers its *inside* first when it is a pair (the text between the delimiters, if that is not empty and differs from
/// what is selected), then the node itself; the first offer that strictly contains `[start, end)` is the answer. So from `a` in `f(a, b)` the steps are
/// `a`, `a, b`, `(a, b)`, `f(a, b)`, and so on up to the whole text.
pub fn expandFrom(sx: *const Syntax, src: Source, start: usize, end: usize) ?Range {
    const tree = sx.tree orelse return null;
    if (start > end) return null;
    _ = offset(start) orelse return null;
    _ = offset(end) orelse return null;

    var node = namedNodeAt(c.ts_tree_root_node(tree), src, start, end) orelse return null;
    while (!c.ts_node_is_null(node)) {
        // inside the delimiters first: from `a` in `f(a, b)` the step is `a, b` before `(a, b)`
        if (pairOfNode(src, node)) |p| {
            const inside = Range{ .start = p.open.end, .end = p.close.start };
            if (inside.end > inside.start and grows(inside, start, end)) return inside;
        } else if (childPairContaining(src, node, start, end)) |p| {
            // a pair written as two sibling tokens: its inside is the *argument list* of a call, its whole range the call's parentheses
            const inside = Range{ .start = p.open.end, .end = p.close.start };
            if (inside.end > inside.start and grows(inside, start, end)) return inside;
            const whole = Range{ .start = p.open.start, .end = p.close.end };
            if (grows(whole, start, end)) return whole;
        }
        const own = Range{ .start = c.ts_node_start_byte(node), .end = c.ts_node_end_byte(node) };
        if (grows(own, start, end)) return own;
        node = c.ts_node_parent(node);
    }
    return null;
}

/// The innermost pair of brackets (`()`, `[]`, `{}`; not quotes, not `<>`) the caret at `at` is inside: the opener ends at or before `at` and the
/// closer starts at or after it. A caret just after the closer is outside. Null at the top level or with no tree.
pub fn containerAt(sx: *const Syntax, src: Source, at: usize) ?Pair {
    const tree = sx.tree orelse return null;
    if (byteAt(src, at) == null) return null; // past the end of the text
    const from = offset(at) orelse return null;
    const to = offset(at + 1) orelse return null;

    var node = c.ts_node_descendant_for_byte_range(c.ts_tree_root_node(tree), from, to);
    while (!c.ts_node_is_null(node)) {
        if (pairOfNode(src, node)) |p| {
            if (isBracketPair(src, p) and encloses(p, at)) return p;
        } else if (childPairContaining(src, node, at, at + 1)) |p| {
            // a call's argument list: the `(` and `)` are sibling tokens of the call, not a node of their own
            if (isBracketPair(src, p) and encloses(p, at)) return p;
        }
        node = c.ts_node_parent(node);
    }
    return null;
}

/// Whether the byte at `at` is inside a comment or a string (or character) literal according to the tree: the node there has a type that mentions
/// `comment`, `string` or `character`. False with no tree.
pub fn inCommentOrString(sx: *const Syntax, at: usize) bool {
    const tree = sx.tree orelse return false;
    const from = offset(at) orelse return false;
    const to = offset(at + 1) orelse return false;

    var node = c.ts_node_descendant_for_byte_range(c.ts_tree_root_node(tree), from, to);
    while (!c.ts_node_is_null(node)) {
        const name = std.mem.span(c.ts_node_type(node));
        if (std.mem.indexOf(u8, name, "comment") != null or
            std.mem.indexOf(u8, name, "string") != null or
            std.mem.indexOf(u8, name, "character") != null) return true;
        node = c.ts_node_parent(node);
    }
    return false;
}

// ---------------------------------------------------------------- the tree, read through `src`

/// `at` as the tree's 32-bit offset, or null when it cannot be one (`u32` is what tree-sitter counts bytes in).
fn offset(at: usize) ?u32 {
    if (at > std.math.maxInt(u32)) return null;
    return @intCast(at);
}

/// The byte at `at`, read through the source however the text is stored, or null at or past the end.
fn byteAt(src: Source, at: usize) ?u8 {
    const piece = src.chunkFn(src.ctx, at);
    if (piece.len == 0) return null;
    return piece[0];
}

/// Whether two bytes are the two halves of a pair: brackets that mirror, and quotes and backticks that close themselves.
fn delimitersMatch(open: u8, close: u8) bool {
    return switch (open) {
        '(' => close == ')',
        '[' => close == ']',
        '{' => close == '}',
        '<' => close == '>',
        '"', '\'', '`' => close == open,
        else => false,
    };
}

/// The pair a node forms, when its own first and last bytes are matching delimiters and it is real text: a node the parser
/// invented (a missing closer) or an error node is no pair, and neither is a one-byte token (`<` in `a < b` belongs to a
/// node that starts at `a`, so it never gets here as a pair).
fn pairOfNode(src: Source, node: c.TSNode) ?Pair {
    if (c.ts_node_is_null(node) or c.ts_node_is_missing(node) or c.ts_node_is_error(node)) return null;
    const s: usize = c.ts_node_start_byte(node);
    const e: usize = c.ts_node_end_byte(node);
    if (e < s + 2) return null; // at least two bytes: a delimiter and its partner
    const open = byteAt(src, s) orelse return null;
    const close = byteAt(src, e - 1) orelse return null;
    if (!delimitersMatch(open, close)) return null;
    return .{ .open = .{ .start = s, .end = s + 1 }, .close = .{ .start = e - 1, .end = e } };
}

/// Whether `b` can open a pair.
fn isOpener(b: u8) bool {
    return switch (b) {
        '(', '[', '{', '<', '"', '\'', '`' => true,
        else => false,
    };
}

/// Whether both delimiters of a pair are brackets an editor nests inside: `()`, `[]` or `{}` (not quotes, not `<>`).
fn isBracketPair(src: Source, p: Pair) bool {
    const open = byteAt(src, p.open.start) orelse return false;
    return open == '(' or open == '[' or open == '{';
}

/// Whether the caret at `at` is between the delimiters, opener and closer included; a caret just after the closer is
/// outside.
fn encloses(p: Pair, at: usize) bool {
    return p.open.end <= at and at <= p.close.start;
}

/// The innermost pair written as two *sibling* tokens of `node` that covers `[start, end)`: some grammars keep a
/// delimiter pair as two anonymous children rather than a node of its own (a call's argument list in tree-sitter-zig),
/// and there the parent is what holds both halves. Null when no such pair is there.
fn childPairContaining(src: Source, node: c.TSNode, start: usize, end: usize) ?Pair {
    const n = c.ts_node_child_count(node);
    var i: u32 = 0;
    while (i < n) : (i += 1) {
        const first = c.ts_node_child(node, i);
        const fs: usize = c.ts_node_start_byte(first);
        const fe: usize = c.ts_node_end_byte(first);
        if (fe != fs + 1) continue; // a delimiter is one byte
        const open = byteAt(src, fs) orelse continue;
        if (!isOpener(open)) continue;
        const close = matchingSibling(src, node, i + 1, open) orelse continue;
        const p: Pair = .{ .open = .{ .start = fs, .end = fs + 1 }, .close = .{ .start = close, .end = close + 1 } };
        if (p.open.start <= start and p.close.end >= end) return p;
    }
    return null;
}

/// The offset of the byte that closes the `open` delimiter among `node`'s children from index `from` on, or null. Only
/// direct child tokens count: a nested pair is a child *node*, so its delimiters are not seen here.
fn matchingSibling(src: Source, node: c.TSNode, from: u32, open: u8) ?usize {
    const quote = open == '"' or open == '\'' or open == '`';
    var depth: usize = 1;
    const n = c.ts_node_child_count(node);
    var j = from;
    while (j < n) : (j += 1) {
        const child = c.ts_node_child(node, j);
        const s: usize = c.ts_node_start_byte(child);
        const e: usize = c.ts_node_end_byte(child);
        if (e != s + 1) continue;
        const b = byteAt(src, s) orelse continue;
        if (quote) {
            if (b == open) return s; // a quote closes the one it repeats
        } else if (b == open) {
            depth += 1;
        } else if (delimitersMatch(open, b)) {
            depth -= 1;
            if (depth == 0) return s;
        }
    }
    return null;
}

/// The named node `expandFrom` walks up from. A range starts at the smallest named node that covers it. A caret (an empty
/// range) starts at the node that covers the byte it is on, except at the end of a node, where it starts at that node:
/// the byte there belongs to whatever comes next, which is not what the caret is meant to grow from.
fn namedNodeAt(root: c.TSNode, src: Source, start: usize, end: usize) ?c.TSNode {
    const from = offset(start) orelse return null;
    if (start < end) {
        const to = offset(end) orelse return null;
        const node = c.ts_node_named_descendant_for_byte_range(root, from, to);
        return if (c.ts_node_is_null(node)) null else node;
    }
    // a caret: the byte under it, unless no node starts there
    if (byteAt(src, start) != null) {
        const to = offset(start + 1) orelse return null;
        const under = c.ts_node_named_descendant_for_byte_range(root, from, to);
        if (!c.ts_node_is_null(under)) {
            if (c.ts_node_start_byte(under) == from) return under; // a node begins here: grow from it
            // the caret is at the end of a node: grow from the node it ends, not from the text after it
            const before = c.ts_node_named_descendant_for_byte_range(root, from -| 1, from);
            if (!c.ts_node_is_null(before) and c.ts_node_end_byte(before) == from) return before;
            return under;
        }
    }
    if (start == 0) return null;
    const before = c.ts_node_named_descendant_for_byte_range(root, from - 1, from);
    return if (c.ts_node_is_null(before)) null else before;
}

/// Whether `offer` covers the selection and is bigger than it: the step an expansion takes. A range equal to the selection
/// is not a step (the caller is already there).
fn grows(offer: Range, start: usize, end: usize) bool {
    return offer.start <= start and offer.end >= end and (offer.start < start or offer.end > end);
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
    try testing.expectEqual(fx.at("(", 2), p.open.start); // f( ... ): the third `(` of the text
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
