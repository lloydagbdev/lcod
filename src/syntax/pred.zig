//! Ported from the author's zcod (`src/core/pred.zig`), itself adapted from fugoncode.
//! (Adapted from fugoncode's `src/syntax/pred.zig`, plus Lua-style `%d` classes.)
//!
//! A tiny regular expression for tree-sitter text predicates (`#match?` and `#lua-match?`, which the
//! queries use interchangeably). Tree-sitter leaves these to the client, so the highlighter must run
//! them itself; this is the smallest matcher that covers what the highlight queries contain.
//!
//! Supported: the anchors `^` `$`, `.`, `[...]` classes (ranges and `\` escapes), the quantifiers
//! `* + ?`, the sets `\d \w \s` and their negations, and any escaped literal. A pattern with a
//! construct it does not know (grouping `( )`, alternation `|`, bounds `{ }`) fails to compile; the
//! caller then drops that predicate rather than let it mis-fire. Positions are bytes: the queries
//! test ASCII identifiers and comment markers, so a byte-at-a-time match is exact for them.
const std = @import("std");

pub const Pattern = struct {
    /// The pattern with a leading `^` removed (the anchor is a property); a trailing `$` stays and
    /// is matched by `matchHere`.
    body: []const u8,
    anchor_start: bool,

    pub const Error = error{Unsupported};

    pub fn compile(src: []const u8) Error!Pattern {
        for (src) |ch| switch (ch) {
            '(', ')', '|', '{', '}' => return error.Unsupported,
            else => {},
        };
        const anchored = src.len > 0 and src[0] == '^';
        return .{ .body = if (anchored) src[1..] else src, .anchor_start = anchored };
    }

    /// Whether `text` contains a match (anchored at the start when the pattern was `^`-prefixed).
    pub fn matches(self: Pattern, text: []const u8) bool {
        if (self.anchor_start) return matchHere(self.body, text);
        var i: usize = 0;
        while (i <= text.len) : (i += 1) if (matchHere(self.body, text[i..])) return true;
        return false;
    }
};

const Kind = enum { lit, any, class, set };

const Atom = struct {
    len: usize,
    kind: Kind,
    ch: u8 = 0,
    class: []const u8 = "",
};

fn parseAtom(pat: []const u8) ?Atom {
    if (pat.len == 0) return null;
    switch (pat[0]) {
        '.' => return .{ .len = 1, .kind = .any },
        '%' => {
            // Lua patterns (`lua-match?`): %d %w %s are the sets, %. a literal dot, ...
            if (pat.len < 2) return null;
            const e = pat[1];
            return switch (e) {
                'd', 'D', 'w', 'W', 's', 'S' => .{ .len = 2, .kind = .set, .ch = e },
                'a' => .{ .len = 2, .kind = .class, .class = "a-zA-Z" },
                else => .{ .len = 2, .kind = .lit, .ch = e },
            };
        },
        '\\' => {
            if (pat.len < 2) return null;
            const e = pat[1];
            return switch (e) {
                'd', 'D', 'w', 'W', 's', 'S' => .{ .len = 2, .kind = .set, .ch = e },
                'n' => .{ .len = 2, .kind = .lit, .ch = '\n' },
                't' => .{ .len = 2, .kind = .lit, .ch = '\t' },
                'r' => .{ .len = 2, .kind = .lit, .ch = '\r' },
                else => .{ .len = 2, .kind = .lit, .ch = e },
            };
        },
        '[' => {
            var i: usize = 1;
            if (i < pat.len and pat[i] == '^') i += 1;
            if (i < pat.len and pat[i] == ']') i += 1; // a leading ']' is a literal
            while (i < pat.len and pat[i] != ']') {
                if (pat[i] == '\\') i += 1;
                i += 1;
            }
            if (i >= pat.len) return null; // unterminated class
            return .{ .len = i + 1, .kind = .class, .class = pat[1..i] };
        },
        '*', '+', '?' => return null, // a quantifier with no atom before it
        else => return .{ .len = 1, .kind = .lit, .ch = pat[0] },
    }
}

fn isDigit(b: u8) bool {
    return b >= '0' and b <= '9';
}
fn isWord(b: u8) bool {
    return b == '_' or (b >= 'a' and b <= 'z') or (b >= 'A' and b <= 'Z') or isDigit(b);
}
fn isSpace(b: u8) bool {
    return b == ' ' or b == '\t' or b == '\n' or b == '\r' or b == 0x0b or b == 0x0c;
}

fn setMatches(set: u8, b: u8) bool {
    return switch (set) {
        'd' => isDigit(b),
        'D' => !isDigit(b),
        'w' => isWord(b),
        'W' => !isWord(b),
        's' => isSpace(b),
        else => !isSpace(b), // 'S'
    };
}

fn classMatches(body: []const u8, b: u8) bool {
    var i: usize = 0;
    var neg = false;
    if (i < body.len and body[i] == '^') {
        neg = true;
        i += 1;
    }
    var hit = false;
    while (i < body.len and !hit) {
        if (body[i] == '\\') {
            if (i + 1 >= body.len) break;
            if (setMatches(body[i + 1], b)) hit = true;
            i += 2;
            continue;
        }
        if (i + 2 < body.len and body[i + 1] == '-' and body[i + 2] != ']') {
            if (body[i] <= b and b <= body[i + 2]) hit = true;
            i += 3;
            continue;
        }
        if (body[i] == b) hit = true;
        i += 1;
    }
    return hit != neg;
}

fn atomMatches(atom: Atom, b: u8) bool {
    return switch (atom.kind) {
        .lit => b == atom.ch,
        .any => b != '\n',
        .class => classMatches(atom.class, b),
        .set => setMatches(atom.ch, b),
    };
}

fn matchHere(pat: []const u8, text: []const u8) bool {
    if (pat.len == 0) return true;
    if (pat.len == 1 and pat[0] == '$') return text.len == 0;
    const atom = parseAtom(pat) orelse return false;
    const rest = pat[atom.len..];
    if (rest.len > 0) switch (rest[0]) {
        '*' => return matchStar(atom, rest[1..], text),
        '+' => {
            if (text.len == 0 or !atomMatches(atom, text[0])) return false;
            return matchStar(atom, rest[1..], text[1..]);
        },
        '?' => {
            if (text.len > 0 and atomMatches(atom, text[0]) and matchHere(rest[1..], text[1..])) return true;
            return matchHere(rest[1..], text);
        },
        else => {},
    };
    if (text.len == 0 or !atomMatches(atom, text[0])) return false;
    return matchHere(rest, text[1..]);
}

fn matchStar(atom: Atom, rest: []const u8, text: []const u8) bool {
    var i: usize = 0;
    while (i < text.len and atomMatches(atom, text[i])) : (i += 1) {}
    while (true) {
        if (matchHere(rest, text[i..])) return true;
        if (i == 0) return false;
        i -= 1;
    }
}

const testing = std.testing;

fn m(pat: []const u8, text: []const u8) !bool {
    return (try Pattern.compile(pat)).matches(text);
}

test "anchored character classes" {
    try testing.expect(try m("^[A-Z_][a-zA-Z0-9_]*", "Foo"));
    try testing.expect(try m("^[A-Z_][a-zA-Z0-9_]*", "_x9"));
    try testing.expect(try m("^[A-Z_][a-zA-Z0-9_]*", "ABCdef"));
    try testing.expect(!try m("^[A-Z_][a-zA-Z0-9_]*", "abc"));
    try testing.expect(!try m("^[A-Z_][a-zA-Z0-9_]*", "9x"));
}

test "anchored end, digits and underscores" {
    try testing.expect(try m("^[A-Z][A-Z_0-9]+$", "MAX_1"));
    try testing.expect(!try m("^[A-Z][A-Z_0-9]+$", "Max"));
    try testing.expect(!try m("^[A-Z][A-Z_0-9]+$", "ABc"));
    try testing.expect(try m("^[A-Z][A-Z\\d_]*$", "A1_"));
    try testing.expect(!try m("^[A-Z][A-Z\\d_]*$", "a1"));
}

test "literal, dot, quantifiers and sets" {
    try testing.expect(try m("^//!", "//! doc"));
    try testing.expect(!try m("^//!", "x //!"));
    try testing.expect(try m("^[-+]?[0-9]+$", "+42"));
    try testing.expect(try m("^[-+]?[0-9]+$", "-7"));
    try testing.expect(try m("^[-+]?[0-9]+$", "42"));
    try testing.expect(try m("a.c", "zabc"));
    try testing.expect(try m("^\\d+$", "123"));
    try testing.expect(!try m("^\\d+$", "12a"));
}

test "unsupported constructs do not compile" {
    try testing.expectError(error.Unsupported, Pattern.compile("^a(b)"));
    try testing.expectError(error.Unsupported, Pattern.compile("a|b"));
    try testing.expectError(error.Unsupported, Pattern.compile("a{2}"));
}

test "lua-style classes" {
    try testing.expect(try m("^[-+]?%d+$", "-12"));
    try testing.expect(!try m("^[-+]?%d+$", "1x"));
    try testing.expect(try m("^[-+]?%d*%.%d*$", "3.14"));
    try testing.expect(!try m("^[-+]?%d*%.%d*$", "314"));
}
