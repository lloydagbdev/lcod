//! Ported from the author's zcod, with Lua-style `%d` classes added.
//!
//! A tiny regular expression for tree-sitter text predicates (`#match?` and `#lua-match?`, which the
//! queries use interchangeably). Tree-sitter leaves these to the client, so the highlighter must run
//! them itself; this is the smallest matcher that covers what the highlight queries contain.
//!
//! Supported: the start anchor `^` (a `^` wrapped only in leading groups that hold the whole pattern
//! is the same anchor; any other `^` is rejected), `$` at the end, `.`, `[...]` classes (ranges,
//! `\` escapes, a leading `]` as a literal), the quantifiers `* + ?` on single atoms, the sets
//! `\d \w \s` and their negations, any escaped literal, the Lua classes `%d %D %w %W %s %S %a %A`
//! (`%` before any other non-alphanumeric is an escaped literal), and groups of alternatives
//! (`(a|b)`, which may nest and may be followed by more pattern).
//!
//! Rejected at `compile` time: bounds `{ }`, a top-level `|` outside a group, an unbalanced group,
//! a quantifier with no atom before it or a second quantifier (`*a`, `a**`, `^*`), a quantifier on a
//! group, a trailing `\` or `%`, a Lua class the matcher does not know (`%p`), a `^` that is not the
//! start anchor, and groups nested deeper than `max_depth`. The caller drops the predicate then
//! rather than let it mis-fire.
//!
//! Matching is backtracking, iterative for runs of plain atoms (a long chain costs no stack), with
//! recursion only for groups (bounded by `max_depth`) and a quantifier's backtracking. Every atom
//! tried at a place of the text, every group alternative entered and every start position of an
//! unanchored search is a step, and `matchesCounted` stops at `stepBudget` (about a hundred times
//! the pattern plus text length): an accepted pattern that backtracks badly is abandoned rather
//! than allowed to hang the editor. `matches` is that, without the count.
//!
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
        const anchored = src.len > 0 and src[0] == '^';
        const inner_anchor = try valid(src);
        return .{ .body = if (anchored) src[1..] else src, .anchor_start = anchored or inner_anchor };
    }

    /// What `matchesCounted` says: whether it matched, how many steps it took, and whether it gave up at `stepBudget` (a pattern that backtracks without end on a text: it counts as no match).
    pub const Result = struct { matched: bool, steps: usize, exhausted: bool };

    /// `matches` that also reports its cost. A match attempt takes at most `stepBudget(pattern length, text length)` steps (a step is one atom tried at one place of the text, a group
    /// alternative entered, or one start position of an unanchored search); past that it stops and says `exhausted` with `matched == false`, so no pattern can hang the editor.
    pub fn matchesCounted(self: Pattern, text: []const u8) Result {
        var ctx: Ctx = .{ .budget = stepBudget(self.body.len + @as(usize, @intFromBool(self.anchor_start)), text.len) };
        if (self.anchor_start) {
            const start: Seq = .{ .pat = self.body };
            if (matchSeq(&start, text, &ctx, 0)) return .{ .matched = true, .steps = ctx.steps, .exhausted = false };
        } else {
            var i: usize = 0;
            while (i <= text.len) : (i += 1) {
                if (!ctx.step()) break; // one start position of the unanchored search
                const start: Seq = .{ .pat = self.body };
                if (matchSeq(&start, text[i..], &ctx, 0)) return .{ .matched = true, .steps = ctx.steps, .exhausted = false };
                if (ctx.exhausted) break;
            }
        }
        return .{ .matched = false, .steps = ctx.steps, .exhausted = ctx.exhausted };
    }

    /// Whether `text` contains a match (anchored at the start when the pattern was `^`-prefixed).
    pub fn matches(self: Pattern, text: []const u8) bool {
        return self.matchesCounted(text).matched;
    }
};

/// The most steps one match attempt may take: a generous multiple of the sizes (an honest pattern takes about one step per byte of text and per atom), plus a floor for tiny ones.
/// Backtracking patterns that are accepted by `compile` (`a*a*a*b`, a chain of overlapping groups) take polynomial or exponential time on some texts; the budget bounds them.
pub fn stepBudget(pattern_len: usize, text_len: usize) usize {
    return 100 * (pattern_len + text_len) + 10_000;
}

/// How deep groups may nest in a pattern: past it `compile` says `Unsupported` (the matcher must not recurse on a depth a query file chooses).
pub const max_depth: usize = 32;

/// Whether the pattern uses only what the matcher knows (see the module comment), and, when it
/// does, whether a `^` inside leading groups anchors the whole pattern (`Unsupported` otherwise).
fn valid(pat: []const u8) Pattern.Error!bool {
    var depth: usize = 0;
    var i: usize = 0;
    var inner_anchor = false;
    var has_pipe = false;
    // Only `(` so far: the shape `(((...` that lets an inner `^` be the start anchor.
    var prefix_only_opens = true;
    var target: QuantTarget = .none;
    while (i < pat.len) {
        switch (pat[i]) {
            '\\' => {
                if (i + 1 >= pat.len) return error.Unsupported; // a trailing backslash
                i += 2;
                target = .atom;
                prefix_only_opens = false;
            },
            '%' => {
                // Lua patterns (`lua-match?`): %d %w %s %a and the negations that exist; `%.` and
                // its like are escaped literals. `%p` used to be the literal `p`.
                if (i + 1 >= pat.len) return error.Unsupported; // a trailing %
                const e = pat[i + 1];
                if (isAlnum(e)) switch (e) {
                    'd', 'D', 'w', 'W', 's', 'S', 'a', 'A' => {},
                    else => return error.Unsupported,
                };
                i += 2;
                target = .atom;
                prefix_only_opens = false;
            },
            '[' => {
                i = scanClass(pat, i) orelse return error.Unsupported; // unterminated class
                target = .atom;
                prefix_only_opens = false;
            },
            '(' => {
                depth += 1;
                if (depth > max_depth) return error.Unsupported; // nesting the matcher must not recurse on
                i += 1;
                target = .none;
                // '(' keeps `prefix_only_opens` as it was: `((^a))` is an anchored `^a`.
            },
            ')' => {
                if (depth == 0) return error.Unsupported; // unbalanced
                depth -= 1;
                i += 1;
                target = .group; // a group repeats only as a whole, which this matcher does not do
                prefix_only_opens = false;
            },
            '|' => {
                if (depth == 0) return error.Unsupported; // write a group instead
                has_pipe = true;
                i += 1;
                target = .none;
                prefix_only_opens = false;
            },
            '*', '+', '?' => {
                // nothing before it, two in a row, or a repeated group
                if (target != .atom) return error.Unsupported;
                i += 1;
                target = .quant;
                prefix_only_opens = false;
            },
            '{', '}' => return error.Unsupported, // bounds are not supported
            '^' => {
                // An anchor only as the start of the pattern (or of a run of groups wrapping the
                // whole pattern, as in `((^a))`); anywhere else it says something else.
                if (i != 0) {
                    if (!prefix_only_opens) return error.Unsupported;
                    inner_anchor = true;
                }
                i += 1;
                target = .none;
                prefix_only_opens = false;
            },
            else => {
                i += 1;
                target = .atom;
                prefix_only_opens = false;
            },
        }
    }
    if (depth != 0) return error.Unsupported;
    if (inner_anchor and has_pipe) return error.Unsupported; // a `^` on one alternative only
    return inner_anchor;
}

const QuantTarget = enum { none, atom, group, quant };

/// The most nested matcher frames one attempt may use. Groups are bounded by `max_depth`; a
/// quantifier's backtracking costs one frame per quantified atom it continues into, which the step
/// budget does not bound in depth. A pattern of 100 000 quantified atoms would otherwise overflow
/// the stack, so past this the attempt gives up as if the budget were spent (a false negative on an
/// absurd pattern, never a crash).
const max_frames: usize = 4096;

/// How many steps one match attempt may take, kept in `matchesCounted`'s `Ctx`.
const Ctx = struct {
    steps: usize = 0,
    budget: usize,
    exhausted: bool = false,

    /// Take one step, or say that the attempt is over. Returns false once the budget is spent.
    fn step(self: *Ctx) bool {
        if (self.exhausted or self.steps >= self.budget) {
            self.exhausted = true;
            return false;
        }
        self.steps += 1;
        return true;
    }
};

/// The index just past the `]` that closes the class starting at `pat[start] == '['`, skipping
/// `\` escapes and treating a leading `]` as a literal; null when the class is unterminated. One
/// scanner for `valid`, `parseAtom`, `closingParen` and `Alts`, so they cannot disagree about where
/// a class ends (a `)` or `|` in `[])]` or `[]|a]` is part of the class).
fn scanClass(pat: []const u8, start: usize) ?usize {
    var i = start + 1;
    if (i < pat.len and pat[i] == '^') i += 1; // negation
    if (i < pat.len and pat[i] == ']') i += 1; // a leading ']' is a literal
    while (i < pat.len and pat[i] != ']') {
        if (pat[i] == '\\' and i + 1 < pat.len) i += 1;
        i += 1;
    }
    if (i >= pat.len) return null;
    return i + 1;
}

/// What is left to match: this piece of pattern, then `next`. A group's alternatives push the rest of
/// their pattern this way; the call stack holds the list, so nothing is allocated.
const Seq = struct {
    pat: []const u8,
    next: ?*const Seq = null,
};

fn matchSeq(seq: ?*const Seq, text: []const u8, ctx: *Ctx, depth: usize) bool {
    if (depth > max_frames) {
        ctx.exhausted = true;
        return false;
    }
    var cur = seq;
    var t = text;
    var pending: Seq = undefined;
    // Runs of plain atoms are consumed by this loop, not by recursion: a pattern that is 200 000
    // literal atoms deep must not need 200 000 stack frames. Only groups and a quantifier's
    // backtracking recurse (groups are bounded by max_depth, the rest by the step budget).
    while (true) {
        if (ctx.exhausted) return false;
        const s = cur orelse return true;
        const pat = s.pat;
        if (pat.len == 0) {
            cur = s.next;
            continue;
        }
        if (pat[0] == '(') {
            const close = closingParen(pat) orelse return false;
            const after: Seq = .{ .pat = pat[close + 1 ..], .next = s.next };
            var alts: Alts = .{ .body = pat[1..close] };
            while (alts.next()) |alt| {
                if (!ctx.step()) return false; // one group alternative entered
                const branch: Seq = .{ .pat = alt, .next = &after };
                if (matchSeq(&branch, t, ctx, depth + 1)) return true;
            }
            return false;
        }
        if (pat[0] == '^') {
            // Only an inner anchor, which `compile` accepted only when it anchors the whole
            // pattern; it asserts nothing at this point.
            if (!ctx.step()) return false;
            pending = .{ .pat = pat[1..], .next = s.next };
            cur = &pending;
            continue;
        }
        if (pat.len == 1 and pat[0] == '$') {
            if (t.len != 0) return false;
            cur = s.next;
            continue;
        }
        const atom = parseAtom(pat) orelse return false;
        const rest = pat[atom.len..];
        if (rest.len > 0) switch (rest[0]) {
            '*' => return matchStar(atom, rest[1..], t, s.next, ctx, depth),
            '+' => {
                if (!ctx.step()) return false; // one atom tried at one place
                if (t.len == 0 or !atomMatches(atom, t[0])) return false;
                return matchStar(atom, rest[1..], t[1..], s.next, ctx, depth);
            },
            '?' => {
                if (!ctx.step()) return false; // one atom tried at one place
                if (t.len > 0 and atomMatches(atom, t[0])) {
                    const take: Seq = .{ .pat = rest[1..], .next = s.next };
                    if (matchSeq(&take, t[1..], ctx, depth + 1)) return true;
                    if (ctx.exhausted) return false;
                }
                pending = .{ .pat = rest[1..], .next = s.next };
                cur = &pending;
                continue;
            },
            else => {},
        };
        if (!ctx.step()) return false; // one atom tried at one place
        if (t.len == 0 or !atomMatches(atom, t[0])) return false;
        t = t[1..];
        pending = .{ .pat = rest, .next = s.next };
        cur = &pending;
    }
}

fn matchStar(atom: Atom, rest: []const u8, text: []const u8, next: ?*const Seq, ctx: *Ctx, depth: usize) bool {
    var i: usize = 0;
    while (i < text.len) {
        if (!ctx.step()) return false; // one atom tried at one place
        if (!atomMatches(atom, text[i])) break;
        i += 1;
    }
    while (true) {
        if (ctx.exhausted) return false;
        const seq: Seq = .{ .pat = rest, .next = next };
        if (matchSeq(&seq, text[i..], ctx, depth + 1)) return true;
        if (ctx.exhausted) return false;
        if (i == 0) return false;
        i -= 1;
    }
}

/// The index of the `)` closing the `(` at the start of `pat`, skipping classes and escapes.
fn closingParen(pat: []const u8) ?usize {
    var depth: usize = 0;
    var i: usize = 0;
    while (i < pat.len) {
        switch (pat[i]) {
            '\\', '%' => i += 2, // an escaped character is a literal, even `(` or `|`
            '[' => i = scanClass(pat, i) orelse return null,
            '(' => {
                depth += 1;
                i += 1;
            },
            ')' => {
                if (depth == 0) return null;
                depth -= 1;
                if (depth == 0) return i;
                i += 1;
            },
            else => i += 1,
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
        while (self.at < self.body.len) {
            switch (self.body[self.at]) {
                '\\', '%' => self.at += 2,
                '[' => self.at = scanClass(self.body, self.at) orelse {
                    self.done = true;
                    return self.body[start..];
                },
                '(' => {
                    depth += 1;
                    self.at += 1;
                },
                ')' => {
                    if (depth > 0) depth -= 1;
                    self.at += 1;
                },
                '|' => {
                    if (depth == 0) {
                        const alt = self.body[start..self.at];
                        self.at += 1;
                        return alt;
                    }
                    self.at += 1;
                },
                else => self.at += 1,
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
            // Lua patterns (`lua-match?`): %d %w %s are the sets, %a a class, %. a literal dot, ...
            if (pat.len < 2) return null;
            const e = pat[1];
            return switch (e) {
                'd', 'D', 'w', 'W', 's', 'S' => .{ .len = 2, .kind = .set, .ch = e },
                'a' => .{ .len = 2, .kind = .class, .class = "a-zA-Z" },
                'A' => .{ .len = 2, .kind = .class, .class = "^a-zA-Z" }, // Lua's negation of %a
                else => if (isAlnum(e)) null else .{ .len = 2, .kind = .lit, .ch = e },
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
            const end = scanClass(pat, 0) orelse return null; // unterminated class
            return .{ .len = end, .kind = .class, .class = pat[1 .. end - 1] };
        },
        '*', '+', '?' => return null, // a quantifier with no atom before it
        else => return .{ .len = 1, .kind = .lit, .ch = pat[0] },
    }
}

fn isDigit(b: u8) bool {
    return b >= '0' and b <= '9';
}
fn isAlnum(b: u8) bool {
    return isDigit(b) or (b >= 'a' and b <= 'z') or (b >= 'A' and b <= 'Z');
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
            if (escapeMatches(body[i + 1], b)) hit = true;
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

/// What a `\`-escaped character means: the sets, the C escapes, and any other character literally
/// (`\]` is a `]`, which used to match every non-space byte because it looked like the `\S` set).
fn escapeMatches(e: u8, b: u8) bool {
    return switch (e) {
        'd', 'D', 'w', 'W', 's', 'S' => setMatches(e, b),
        'n' => b == '\n',
        't' => b == '\t',
        'r' => b == '\r',
        else => b == e,
    };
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
