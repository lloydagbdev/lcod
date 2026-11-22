//! Ported from the author's zcod, with Lua-style `%d` classes added.
//!
//! A tiny regular expression for tree-sitter text predicates (`#match?` and `#lua-match?`, which the
//! queries use interchangeably). Tree-sitter leaves these to the client, so the highlighter must run
//! them itself; this is the smallest matcher that covers what the highlight queries contain.
//!
//! Supported: the anchors `^` `$`, `.`, `[...]` classes (ranges and `\` escapes), the quantifiers
//! `* + ?`, the sets `\d \w \s` and their negations, any escaped literal, and groups of alternatives
//! (`(a|b)`, which may nest and may be followed by more pattern). A pattern with a construct it does
//! not know (bounds `{ }`, a top-level `|` outside a group, an unbalanced group, a quantifier on a
//! group) fails to compile; the caller then drops that predicate rather than let it mis-fire.
//! Positions are bytes: the queries test ASCII identifiers and comment markers, so a byte-at-a-time
//! match is exact for them.
const std = @import("std");

pub const Pattern = struct {
    /// The pattern with a leading `^` removed (the anchor is a property); a trailing `$` stays and
    /// is matched by `matchSeq`.
    body: []const u8,
    anchor_start: bool,

    pub const Error = error{Unsupported};

    pub fn compile(src: []const u8) Error!Pattern {
        if (!valid(src)) return error.Unsupported;
        const anchored = src.len > 0 and src[0] == '^';
        return .{ .body = if (anchored) src[1..] else src, .anchor_start = anchored };
    }

    /// Whether `text` contains a match (anchored at the start when the pattern was `^`-prefixed).
    pub fn matches(self: Pattern, text: []const u8) bool {
        if (self.anchor_start) {
            const start: Seq = .{ .pat = self.body };
            return matchSeq(&start, text);
        }
        var i: usize = 0;
        while (i <= text.len) : (i += 1) {
            const start: Seq = .{ .pat = self.body };
            if (matchSeq(&start, text[i..])) return true;
        }
        return false;
    }
};

/// Whether the pattern uses only what the matcher knows (see the module comment).
fn valid(pat: []const u8) bool {
    var depth: usize = 0;
    var i: usize = 0;
    while (i < pat.len) : (i += 1) {
        switch (pat[i]) {
            '\\' => i += 1, // an escaped character is a literal, even `(` or `|`
            '[' => {
                i += 1;
                if (i < pat.len and pat[i] == '^') i += 1;
                if (i < pat.len and pat[i] == ']') i += 1; // a leading ']' is a literal
                while (i < pat.len and pat[i] != ']') {
                    if (pat[i] == '\\') i += 1;
                    i += 1;
                }
                if (i >= pat.len) return false; // unterminated class
            },
            '{', '}' => return false, // bounds are not supported
            '(' => depth += 1,
            ')' => {
                if (depth == 0) return false; // unbalanced
                depth -= 1;
                // a group repeats only as a whole, which this matcher does not do
                if (i + 1 < pat.len and (pat[i + 1] == '*' or pat[i + 1] == '+' or pat[i + 1] == '?')) return false;
            },
            '|' => if (depth == 0) return false, // write a group instead
            else => {},
        }
    }
    return depth == 0;
}

/// What is left to match: this piece of pattern, then `next`. A group's alternatives push the rest of
/// their pattern this way; the call stack holds the list, so nothing is allocated.
const Seq = struct {
    pat: []const u8,
    next: ?*const Seq = null,
};

fn matchSeq(seq: ?*const Seq, text: []const u8) bool {
    const s = seq orelse return true;
    const pat = s.pat;
    if (pat.len == 0) return matchSeq(s.next, text);
    if (pat.len == 1 and pat[0] == '$') return text.len == 0 and matchSeq(s.next, text);
    if (pat[0] == '(') {
        const close = closingParen(pat) orelse return false;
        const after: Seq = .{ .pat = pat[close + 1 ..], .next = s.next };
        var alts: Alts = .{ .body = pat[1..close] };
        while (alts.next()) |alt| {
            const branch: Seq = .{ .pat = alt, .next = &after };
            if (matchSeq(&branch, text)) return true;
        }
        return false;
    }
    const atom = parseAtom(pat) orelse return false;
    const rest = pat[atom.len..];
    if (rest.len > 0) switch (rest[0]) {
        '*' => return matchStar(atom, rest[1..], text, s.next),
        '+' => {
            if (text.len == 0 or !atomMatches(atom, text[0])) return false;
            return matchStar(atom, rest[1..], text[1..], s.next);
        },
        '?' => {
            if (text.len > 0 and atomMatches(atom, text[0])) {
                const take: Seq = .{ .pat = rest[1..], .next = s.next };
                if (matchSeq(&take, text[1..])) return true;
            }
            const skip: Seq = .{ .pat = rest[1..], .next = s.next };
            return matchSeq(&skip, text);
        },
        else => {},
    };
    if (text.len == 0 or !atomMatches(atom, text[0])) return false;
    const next: Seq = .{ .pat = rest, .next = s.next };
    return matchSeq(&next, text[1..]);
}

fn matchStar(atom: Atom, rest: []const u8, text: []const u8, next: ?*const Seq) bool {
    var i: usize = 0;
    while (i < text.len and atomMatches(atom, text[i])) : (i += 1) {}
    while (true) {
        const seq: Seq = .{ .pat = rest, .next = next };
        if (matchSeq(&seq, text[i..])) return true;
        if (i == 0) return false;
        i -= 1;
    }
}

/// The index of the `)` closing the `(` at the start of `pat`, skipping classes and escapes.
fn closingParen(pat: []const u8) ?usize {
    var depth: usize = 0;
    var i: usize = 0;
    while (i < pat.len) : (i += 1) {
        switch (pat[i]) {
            '\\' => i += 1,
            '[' => {
                i += 1;
                while (i < pat.len and pat[i] != ']') {
                    if (pat[i] == '\\') i += 1;
                    i += 1;
                }
            },
            '(' => depth += 1,
            ')' => {
                depth -= 1;
                if (depth == 0) return i;
            },
            else => {},
        }
    }
    return null;
}

/// The top-level alternatives of a group's body, one at a time, as slices of it (nothing is allocated).
const Alts = struct {
    body: []const u8,
    at: usize = 0,
    done: bool = false,

    fn next(self: *Alts) ?[]const u8 {
        if (self.done) return null;
        const start = self.at;
        var depth: usize = 0;
        while (self.at < self.body.len) : (self.at += 1) {
            switch (self.body[self.at]) {
                '\\' => self.at += 1,
                '[' => {
                    self.at += 1;
                    while (self.at < self.body.len and self.body[self.at] != ']') {
                        if (self.body[self.at] == '\\') self.at += 1;
                        self.at += 1;
                    }
                },
                '(' => depth += 1,
                ')' => if (depth > 0) {
                    depth -= 1;
                },
                '|' => if (depth == 0) {
                    const alt = self.body[start..self.at];
                    self.at += 1;
                    return alt;
                },
                else => {},
            }
        }
        self.done = true;
        return self.body[start..self.at];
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

test "groups of alternatives, as the highlight queries write them" {
    const names = "^(arguments|module|console|window|document)$";
    for ([_][]const u8{ "arguments", "module", "console", "window", "document" }) |t| try testing.expect(try m(names, t));
    for ([_][]const u8{ "argument", "modules", "window1", "" }) |t| try testing.expect(!try m(names, t));
    // a group with more pattern before and after it
    try testing.expect(try m("^x(a|bc)d$", "xad"));
    try testing.expect(try m("^x(a|bc)d$", "xbcd"));
    try testing.expect(!try m("^x(a|bc)d$", "xabcd"));
    // alternatives that are themselves patterns, and nested groups
    try testing.expect(try m("^((a|b)c|d)$", "ac"));
    try testing.expect(try m("^((a|b)c|d)$", "bc"));
    try testing.expect(try m("^((a|b)c|d)$", "d"));
    try testing.expect(!try m("^((a|b)c|d)$", "c"));
    try testing.expect(try m("^(a|b[0-9]|c+)$", "c"));
    try testing.expect(try m("^(a|b[0-9]|c+)$", "b7"));
    try testing.expect(!try m("^(a|b[0-9]|c+)$", "cc7"));
    // a `|` inside a class is a literal, and an escaped parenthesis is one too
    try testing.expect(try m("^[|]$", "|"));
    try testing.expect(try m("^\\(a\\)$", "(a)"));
    try testing.expect(try m("^(a)$", "a")); // a group with one alternative is just the pattern
}

test "unsupported constructs do not compile" {
    try testing.expectError(error.Unsupported, Pattern.compile("a|b")); // top level: write a group
    try testing.expectError(error.Unsupported, Pattern.compile("a{2}"));
    try testing.expectError(error.Unsupported, Pattern.compile("^a)b")); // unbalanced
    try testing.expectError(error.Unsupported, Pattern.compile("^a(b")); // unbalanced
    try testing.expectError(error.Unsupported, Pattern.compile("^(a|b)*$")); // a repeated group
    try testing.expectError(error.Unsupported, Pattern.compile("^[ab$")); // unterminated class
}

test "lua-style classes" {
    try testing.expect(try m("^[-+]?%d+$", "-12"));
    try testing.expect(!try m("^[-+]?%d+$", "1x"));
    try testing.expect(try m("^[-+]?%d*%.%d*$", "3.14"));
    try testing.expect(!try m("^[-+]?%d*%.%d*$", "314"));
}
