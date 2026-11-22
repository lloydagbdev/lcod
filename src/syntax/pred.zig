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

    /// What `matchesCounted` says: whether it matched, how many steps it took, and whether it gave up at `stepBudget` (a pattern that backtracks without end on a text: it counts as no match).
    pub const Result = struct { matched: bool, steps: usize, exhausted: bool };

    /// `matches` that also reports its cost. A match attempt takes at most `stepBudget(pattern length, text length)` steps (a step is one atom tried at one place of the text, a group
    /// alternative entered, or one start position of an unanchored search); past that it stops and says `exhausted` with `matched == false`, so no pattern can hang the editor. TODO.
    pub fn matchesCounted(self: Pattern, text: []const u8) Result {
        _ = self;
        _ = text;
        @panic("TODO");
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

/// The most steps one match attempt may take: a generous multiple of the sizes (an honest pattern takes about one step per byte of text and per atom), plus a floor for tiny ones.
/// Backtracking patterns that are accepted by `compile` (`a*a*a*b`, a chain of overlapping groups) take polynomial or exponential time on some texts; the budget bounds them.
pub fn stepBudget(pattern_len: usize, text_len: usize) usize {
    return 100 * (pattern_len + text_len) + 10_000;
}

/// How deep groups may nest in a pattern: past it `compile` says `Unsupported` (the matcher must not recurse on a depth a query file chooses).
pub const max_depth: usize = 32;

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

fn repeated(gpa: std.mem.Allocator, unit: []const u8, n: usize, head: []const u8, tail: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, head);
    var i: usize = 0;
    while (i < n) : (i += 1) try out.appendSlice(gpa, unit);
    try out.appendSlice(gpa, tail);
    return out.toOwnedSlice(gpa);
}

test "a class that starts with ] is the same inside a group as outside it" {
    try testing.expect(try m("^([])])$", ")"));
    try testing.expect(try m("^([])])$", "]"));
    try testing.expect(!try m("^([])])$", "a"));
    for ([_][]const u8{ "|", "]", "a" }) |t| try testing.expect(try m("^([]|a])$", t));
    try testing.expect(!try m("^([]|a])$", "b"));
    try testing.expect(try m("^([^]|a])$", "x"));
    try testing.expect(!try m("^([^]|a])$", "]"));
    try testing.expect(!try m("^([^]|a])$", "|"));
    try testing.expect(try m("^[]|a]$", "|")); // outside a group it always worked
    try testing.expect(try m("^(b|[]])c$", "]c"));
}

test "a pattern that would take exponential or polynomial time is cut off by the step budget; honest patterns are not" {
    const gpa = testing.allocator;
    const evil = try repeated(gpa, "(a|aa)", 26, "^", "x$");
    defer gpa.free(evil);
    const forty = try repeated(gpa, "a", 40, "", "");
    defer gpa.free(forty);
    const r1 = (try Pattern.compile(evil)).matchesCounted(forty);
    try testing.expect(r1.exhausted and !r1.matched);
    try testing.expect(r1.steps <= stepBudget(evil.len, forty.len) + 1000);

    const stars = "^a*a*a*a*b$";
    const three_hundred = try repeated(gpa, "a", 300, "", "");
    defer gpa.free(three_hundred);
    const r2 = (try Pattern.compile(stars)).matchesCounted(three_hundred);
    try testing.expect(r2.exhausted and !r2.matched);
    try testing.expect(r2.steps <= stepBudget(stars.len, three_hundred.len) + 1000);
    try testing.expect(!(try Pattern.compile(stars)).matches(three_hundred)); // `matches` is the same call, and false

    // honest ones: found or not found, never exhausted
    const names = try Pattern.compile("^(abs|all|any|bin|bool|bytes|callable|chr)$");
    const ok = names.matchesCounted("callable");
    try testing.expect(ok.matched and !ok.exhausted);
    const no = names.matchesCounted("callables");
    try testing.expect(!no.matched and !no.exhausted);
    const big = try gpa.alloc(u8, 2 << 20);
    defer gpa.free(big);
    @memset(big, 'a');
    const scan = (try Pattern.compile("x")).matchesCounted(big); // an unanchored search of 2 MiB for a letter that is not there
    try testing.expect(!scan.matched and !scan.exhausted);
    const upper = (try Pattern.compile("^[A-Z]")).matchesCounted(big);
    try testing.expect(!upper.matched and !upper.exhausted and upper.steps < 100);
    const ones = try repeated(gpa, "1", 1000, "", ".5");
    defer gpa.free(ones);
    const digits = (try Pattern.compile("^[-+]?[0-9]*\\.[0-9]*$")).matchesCounted(ones);
    try testing.expect(digits.matched and !digits.exhausted);
}

test "groups nest to max_depth and no deeper; a long chain of atoms does not overflow the stack" {
    const gpa = testing.allocator;
    const ok = try repeated(gpa, "(", max_depth, "^", "");
    defer gpa.free(ok);
    var ok2: std.ArrayList(u8) = .empty;
    defer ok2.deinit(gpa);
    try ok2.appendSlice(gpa, ok);
    try ok2.append(gpa, 'a');
    try ok2.appendNTimes(gpa, ')', max_depth);
    try testing.expect(try m(ok2.items, "a"));

    const deep = try repeated(gpa, "(", max_depth + 1, "^", "");
    defer gpa.free(deep);
    var deep2: std.ArrayList(u8) = .empty;
    defer deep2.deinit(gpa);
    try deep2.appendSlice(gpa, deep);
    try deep2.append(gpa, 'a');
    try deep2.appendNTimes(gpa, ')', max_depth + 1);
    try testing.expectError(error.Unsupported, Pattern.compile(deep2.items));

    var huge: std.ArrayList(u8) = .empty;
    defer huge.deinit(gpa);
    try huge.appendNTimes(gpa, '(', 10_000);
    try testing.expectError(error.Unsupported, Pattern.compile(huge.items)); // 10 000 deep: rejected, not a crash

    const chain = try repeated(gpa, "a", 200_000, "^", "$");
    defer gpa.free(chain);
    const text = try gpa.alloc(u8, 200_000);
    defer gpa.free(text);
    @memset(text, 'a');
    try testing.expect((try Pattern.compile(chain)).matches(text));
    text[199_999] = 'b';
    try testing.expect(!(try Pattern.compile(chain)).matches(text));
}

test "patterns that could never match, or mean something else than they say, do not compile" {
    for ([_][]const u8{
        "^abc\\", // a trailing backslash
        "\\",
        "%", // a trailing %
        "abc%",
        "^*", // a quantifier with nothing before it
        "*a",
        "+",
        "a**", // two quantifiers
        "^a??",
        "a+*",
        "%p", // a Lua class this matcher does not have
        "%x",
        "%l",
        "%u",
        "%c",
        "%g",
        "%z",
        "%b",
        "(^a|b)", // an anchor that is not at the start
        "a^b",
    }) |pat| {
        _ = Pattern.compile(pat) catch |err| {
            try testing.expectEqual(error.Unsupported, err);
            continue;
        };
        std.debug.print("compiled, and it must not: \"{s}\"\n", .{pat});
        return error.ShouldNotCompile;
    }
    // what stays supported: the sets, `%.` and its like, a literal ^ in a class, `$` at the end, and a `^` right after `[`
    try testing.expect(try m("^[-+]?%d*%.%d*$", "3.14"));
    try testing.expect(try m("^%a+%-%a+$", "ab-cd"));
    try testing.expect(try m("^[^a]$", "b"));
    try testing.expect(try m("^[a^]$", "^"));
    try testing.expect(try m("^(a|b)c$", "bc"));
}
