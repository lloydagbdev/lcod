//! Regular expressions for search: a small engine, pure (text and pattern in, spans out), with no backtracking: the time is proportional to the text
//! times the size of the pattern whatever the pattern is (a Pike VM: all the ways to match advance together), so `(a*)*b` on a long line of `a` is not a hang.
//! `search.zig` uses it for a search that is a pattern (`Spec.regex`, a later unit); this file knows nothing about buffers.
//!
//! The syntax (what most editors and Rust's `regex` crate agree on; anything else is `error.Invalid`, never a silent literal):
//! - `.` any one character except a line break (`\n`), unless `s` is on (see the flags below); `[abc]`, `[a-z]`, `[^...]` a set; inside a set `\d \w \s` and escapes
//!   work, `-` is a literal first or last, `]` is a literal when escaped (`\]`); an empty or unterminated set is `Invalid`.
//! - `\d` `\D` (ASCII digit), `\w` `\W` (ASCII letter, digit, `_`), `\s` `\S` (space, tab, `\n`, `\r`, form feed, vertical tab), `\b` `\B` (word boundary and its
//!   opposite, by the same word bytes: a byte >= 0x80 is NOT a word byte here), `\n` `\t` `\r`, and `\` before any ASCII punctuation is that character (`\.`, `\\`, `\(`).
//!   `\` before a letter or digit that is not listed, or at the end of the pattern, is `Invalid`.
//! - `^` and `$` match at the start and the end of a LINE (after / before a `\n`, and at the start / end of the text): an editor searches lines. With `m` off they
//!   match only at the start and the end of the whole text (position 0 is the start of the text even when `find` is given a `from` past it).
//! - `*` `+` `?` and `{n}` `{n,}` `{n,m}` repeat the previous item, greedy; a `?` after one makes it lazy (`*?`, `+?`, `??`, `{n,m}?`). Repeating nothing (`*a`, `(*a)`, `a**`)
//!   is `Invalid`; so is `{` that does not start a valid repeat, and `{n,m}` with m < n. A repeat count over `max_repeat` is `error.TooBig`.
//! - `|` alternation (lowest precedence; an empty side matches the empty text), `(...)` a capturing group (numbered by its opening parenthesis, from 1), `(?:...)` a
//!   group that does not capture. Unbalanced parentheses are `Invalid`. More than `max_groups` capturing groups is `error.TooBig`.
//! - Inline flags: `(?i)` `(?s)` `(?m)` turn ASCII case folding, "the dot matches a line break" and "anchors are per line" on; `(?-i)` `(?-s)` `(?-m)` turn them off;
//!   `(?is)` and `(?i-s)` combine them; `(?i:...)` and `(?-m:...)` scope them to a group that does not capture. A flag holds from where it is written to the end of
//!   the enclosing group (the pattern itself at the top): when a group ends, the flags that were in force where it opened hold again. `i` starts at
//!   `Options.ignore_case`, `s` starts off and `m` starts on. Those three letters are the whole set: an unknown letter, `(?)`, `(?-)`, a letter twice or on both
//!   sides of the `-`, a quantifier after `(?i)`, lookaround (`(?=`, `(?!`, `(?<=`, `(?<!`) and backreferences (`\1`) are `Invalid`.
//! - Matching is leftmost, and among the matches starting there the first the pattern prefers (greedy before lazy, left alternative before right): `a|ab` on "ab" is "a".
//! - Text is bytes. A character is one UTF-8 sequence; a byte that is not part of a valid sequence is one character of its own that `.`, a negated set, `\D`, `\W`, `\S`
//!   match and nothing else does (so no input panics and none loops). A pattern that is not valid UTF-8 is `Invalid`.
//! - `i` (from `Options.ignore_case` or `(?i)`) folds ASCII letters only (as `search.zig` does: `É` does not match `é`), in literals and in sets.
//! - A match can be empty (`a*` on "b"): `find` reports it, and `search.findAll` is the one that decides empty matches are not worth showing.
//!
//! Limits, each with its reason: a pattern is at most `max_pattern` bytes (it is typed by a person), a repeat count at most `max_repeat`, the compiled program at most
//! `max_program` instructions (so `(a{1000}){1000}` is refused instead of eating memory), at most `max_groups` capturing groups (a replacement names them `$1`..`$9`).
const std = @import("std");

pub const Error = error{
    OutOfMemory,
    /// Not a pattern this syntax has: the message of what is wrong is not carried, the editor says "invalid pattern".
    Invalid,
    /// A limit below was passed.
    TooBig,
};

pub const max_pattern = 1024;
pub const max_repeat = 1000;
pub const max_program = 8192;
pub const max_groups = 9;

pub const Options = struct {
    ignore_case: bool = false,
};

/// A range of bytes of the text, `end` exclusive.
pub const Span = struct { start: usize, end: usize };

/// The largest codepoint of UTF-8 text. A set's ranges are over codepoints plus the "not part of a valid sequence" case.
const max_cp = 0x10FFFF;

/// One inclusive codepoint range of a set. `u32` so `hi + 1` (merging neighbours) cannot overflow.
pub const Range = struct { lo: u32, hi: u32 };

/// One instruction of the compiled program. A thread at one of these either consumes one character (the first three) or
/// is handled as an epsilon step by `Vm.add` (the rest).
pub const Inst = union(enum) {
    /// One character, exactly. Case folding is compiled into a set, so this is always exact.
    char: u21,
    /// Any one character but a line break.
    any,
    /// Any one character at all, the line break included (`.` with the `s` flag on).
    any_all,
    /// A codepoint set: `ranges` are the positive ranges (sorted), `negated` complements them, and `invalid` says whether a
    /// byte that is not part of a valid UTF-8 sequence is in the set (a negated set matches it, `\D` does, `[^a]` does).
    set: struct { index: u32, len: u32, negated: bool, invalid: bool },
    /// Try `first`; if that thread dies, the same position may still be tried at `second`. The order is the priority order.
    split: struct { first: u32, second: u32 },
    jmp: u32,
    /// Record the current text position in capture slot `save` (2*group for its start, 2*group+1 for its end).
    save: u16,
    /// Assertions, evaluated at a text position (they never consume).
    line_start,
    line_end,
    /// The start and the end of the whole text, not of a line (`^` and `$` with the `m` flag off).
    text_start,
    text_end,
    word_boundary,
    not_word_boundary,
    /// The whole match ends here.
    match,
};

pub const Regex = struct {
    /// The compiled program, owned (the representation is the implementation's).
    prog: []Inst = &.{},
    /// All sets' ranges, flattened: `Inst.set` indexes into this. Owned.
    ranges: []Range = &.{},
    groups: usize = 0,

    /// Compiles `pattern`. `error.Invalid` for anything outside the syntax above, `error.TooBig` for a limit.
    pub fn compile(gpa: std.mem.Allocator, pattern: []const u8, opts: Options) Error!Regex {
        if (pattern.len > max_pattern) return error.TooBig;
        if (!std.unicode.utf8ValidateSlice(pattern)) return error.Invalid;

        // The syntax tree and the sets live only while compiling: an arena makes every error path free them at once.
        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        var parser = Parser{ .pattern = pattern, .arena = arena, .flags = .{ .ignore_case = opts.ignore_case } };
        const root = try parser.parseAlternation();
        if (parser.at != pattern.len) return error.Invalid; // a stray ')', say

        // Flatten every set's ranges into one owned array, with a reference for each instruction.
        var total: usize = 0;
        for (parser.sets.items) |s| total += s.ranges.len;
        const ranges = try gpa.alloc(Range, total);
        errdefer gpa.free(ranges);
        const refs = try arena.alloc(SetRef, parser.sets.items.len);
        var off: usize = 0;
        for (parser.sets.items, 0..) |s, i| {
            @memcpy(ranges[off..][0..s.ranges.len], s.ranges);
            refs[i] = .{
                .index = @intCast(off),
                .len = @intCast(s.ranges.len),
                .negated = s.negated,
                .invalid = s.invalid,
            };
            off += s.ranges.len;
        }

        var compiler = Compiler{ .gpa = gpa, .refs = refs };
        defer compiler.prog.deinit(gpa);
        _ = try compiler.emit(.{ .save = 0 });
        try compiler.node(root);
        _ = try compiler.emit(.{ .save = 1 });
        _ = try compiler.emit(.match);

        return .{
            .prog = try compiler.prog.toOwnedSlice(gpa),
            .ranges = ranges,
            .groups = parser.groups,
        };
    }

    pub fn deinit(re: *Regex, gpa: std.mem.Allocator) void {
        gpa.free(re.prog);
        gpa.free(re.ranges);
        re.* = .{};
    }

    /// How many capturing groups the pattern has (0 to `max_groups`).
    pub fn groupCount(re: *const Regex) usize {
        return re.groups;
    }

    /// The first match that starts at `from` or later, as the rules above choose it. `spans[0]` is the whole match and `spans[k]` the text of group k (null when the group
    /// did not take part, or when k >= `spans.len`: a caller that wants no groups passes one slot). `from` past the end of the text is no match. `^`, `$` and `\b` look
    /// at the whole `hay`, so text before `from` counts. The only failure is memory.
    pub fn find(re: *const Regex, gpa: std.mem.Allocator, hay: []const u8, from: usize, spans: []?Span) error{OutOfMemory}!bool {
        for (spans) |*s| s.* = null;
        if (from > hay.len or re.prog.len == 0) return false;

        // Every position gets two thread lists (this position's and the next one's); a thread is one instruction plus its
        // captures. Each list is at most one thread per instruction: the sparse set of `seen` pcs keeps it so.
        const max_threads = re.prog.len + 1;
        const threads_a = try gpa.alloc(Thread, max_threads);
        defer gpa.free(threads_a);
        const seen_a = try gpa.alloc(u32, re.prog.len);
        defer gpa.free(seen_a);
        const threads_b = try gpa.alloc(Thread, max_threads);
        defer gpa.free(threads_b);
        const seen_b = try gpa.alloc(u32, re.prog.len);
        defer gpa.free(seen_b);
        @memset(seen_a, 0);
        @memset(seen_b, 0);

        var clist = List{ .threads = threads_a, .seen = seen_a };
        var nlist = List{ .threads = threads_b, .seen = seen_b };
        var vm = Vm{ .prog = re.prog, .ranges = re.ranges, .hay = hay };

        var pos = from;
        while (true) {
            // Nothing left at this position, and one of: a match is already recorded (no later start may be tried) or the
            // text is exhausted.
            if (clist.len == 0 and (vm.matched or pos > hay.len)) break;
            // A start that begins here is lower priority than everything already alive: appended last, and only while no
            // match has been found (an earlier start always wins over a later one).
            if (!vm.matched and pos <= hay.len) {
                var initial: Slots = @splat(no_pos);
                vm.add(&clist, 0, pos, &initial);
            }

            nlist.reset();
            var step: usize = 1;
            if (pos < hay.len) {
                const d = decodeAt(hay, pos);
                step = d.len;
                var j: usize = 0;
                while (j < clist.len) : (j += 1) {
                    const t = &clist.threads[j];
                    if (vm.consumes(t.pc, d)) {
                        vm.add(&nlist, t.pc + 1, pos + step, &t.slots);
                        // A match found here cuts every lower-priority thread, in this list and the rest of `clist`.
                        if (nlist.stop) break;
                    }
                }
            }

            clist.reset();
            const tmp = clist;
            clist = nlist;
            nlist = tmp;
            pos += step;
        }

        if (!vm.matched) return false;
        const n = @min(spans.len, re.groups + 1);
        for (0..n) |k| {
            const start = vm.best[2 * k];
            const end = vm.best[2 * k + 1];
            if (start != no_pos and end != no_pos) spans[k] = .{ .start = start, .end = end };
        }
        return true;
    }
};

// ---- parsing: pattern -> syntax tree ----

/// How many capture slots a match can have: the whole match plus `max_groups` groups.
const slot_count = 2 * (max_groups + 1);
/// The capture slots of one thread; `no_pos` means "this group did not take part".
const Slots = [slot_count]usize;
const no_pos = std.math.maxInt(usize);

/// A set as the parser produces it: its codepoint ranges (sorted, merged) and how it treats the outside of them.
const Set = struct {
    ranges: []const Range,
    negated: bool = false,
    /// Whether a byte that is not part of a valid UTF-8 sequence belongs to the set.
    invalid: bool = false,
};

/// One set as the compiler refers to it, after the ranges were flattened.
const SetRef = struct { index: u32, len: u32, negated: bool, invalid: bool };

/// `\d` and its friends, as the kind of set to add (a set may hold several of these).
const ClassKind = enum { digit, not_digit, word, not_word, space, not_space };

const digit_ranges = [_]Range{
    .{ .lo = '0', .hi = '9' },
};
const word_ranges = [_]Range{
    .{ .lo = '0', .hi = '9' },
    .{ .lo = 'A', .hi = 'Z' },
    .{ .lo = '_', .hi = '_' },
    .{ .lo = 'a', .hi = 'z' },
};
const space_ranges = [_]Range{
    .{ .lo = 0x09, .hi = 0x0D }, // tab, newline, vertical tab, form feed, carriage return
    .{ .lo = ' ', .hi = ' ' },
};

/// Builds one set: items are appended as ranges (never merged or sorted until `finish`), then sorted and merged.
const SetBuilder = struct {
    gpa: std.mem.Allocator,
    ranges: std.ArrayList(Range) = .empty,
    /// Set by a class whose complement is in the set (`\D`, `\W`, `\S`): such a set matches a byte that is not valid UTF-8.
    invalid: bool = false,

    fn add(self: *SetBuilder, lo: u32, hi: u32) Error!void {
        try self.ranges.append(self.gpa, .{ .lo = lo, .hi = hi });
    }

    /// Add everything outside `spans` (which must be sorted and disjoint).
    fn complement(self: *SetBuilder, spans: []const Range) Error!void {
        var next: u32 = 0;
        for (spans) |r| {
            if (r.lo > next) try self.add(next, r.lo - 1);
            next = r.hi + 1;
        }
        if (next <= max_cp) try self.add(next, max_cp);
    }

    fn addClass(self: *SetBuilder, kind: ClassKind) Error!void {
        switch (kind) {
            .digit => {
                for (digit_ranges) |r| try self.add(r.lo, r.hi);
            },
            .word => {
                for (word_ranges) |r| try self.add(r.lo, r.hi);
            },
            .space => {
                for (space_ranges) |r| try self.add(r.lo, r.hi);
            },
            .not_digit => {
                try self.complement(&digit_ranges);
                self.invalid = true;
            },
            .not_word => {
                try self.complement(&word_ranges);
                self.invalid = true;
            },
            .not_space => {
                try self.complement(&space_ranges);
                self.invalid = true;
            },
        }
    }

    /// ASCII-only case folding: add the other case of every ASCII letter in the set (before a negation is applied).
    fn foldAscii(self: *SetBuilder) Error!void {
        const n = self.ranges.items.len;
        var i: usize = 0;
        while (i < n) : (i += 1) {
            const r = self.ranges.items[i];
            const up_lo = @max(r.lo, @as(u32, 'A'));
            const up_hi = @min(r.hi, @as(u32, 'Z'));
            if (up_lo <= up_hi) try self.add(up_lo + 32, up_hi + 32);
            const low_lo = @max(r.lo, @as(u32, 'a'));
            const low_hi = @min(r.hi, @as(u32, 'z'));
            if (low_lo <= low_hi) try self.add(low_lo - 32, low_hi - 32);
        }
    }

    fn finish(self: *SetBuilder, negated: bool, fold: bool) Error!Set {
        if (fold) try self.foldAscii();
        std.mem.sort(Range, self.ranges.items, {}, rangeLess);
        var out: usize = 0;
        for (self.ranges.items) |r| {
            if (out > 0 and r.lo <= self.ranges.items[out - 1].hi + 1) {
                if (r.hi > self.ranges.items[out - 1].hi) self.ranges.items[out - 1].hi = r.hi;
            } else {
                self.ranges.items[out] = r;
                out += 1;
            }
        }
        self.ranges.shrinkRetainingCapacity(out);
        return .{
            .ranges = try self.ranges.toOwnedSlice(self.gpa),
            .negated = negated,
            .invalid = if (negated) !self.invalid else self.invalid,
        };
    }
};

fn rangeLess(_: void, a: Range, b: Range) bool {
    return a.lo < b.lo;
}

/// A node of the syntax tree. It exists only while compiling; repeats are expanded when it is turned into instructions.
const Node = union(enum) {
    empty,
    char: u21,
    any,
    /// `.` with `s` on: a line break is a character like any other.
    any_all,
    set: u32,
    line_start,
    line_end,
    /// `^` and `$` with `m` off.
    text_start,
    text_end,
    word_boundary,
    not_word_boundary,
    cat: []const *const Node,
    alt: []const *const Node,
    repeat: Rep,
    group: Group,
};

const Rep = struct { child: *const Node, min: u32, max: ?u32, greedy: bool };
const Group = struct { child: *const Node, index: u8 }; // 0: not capturing

const Count = struct { min: u32, max: ?u32 };

/// The inline flags in force at one point of the pattern. They are decided while parsing (a literal, a set, the dot and the
/// anchors are already a node when the flag that shapes them is known), so the compiler does not see them.
const Flags = struct {
    /// `i`: ASCII case folding. Starts at `Options.ignore_case`.
    ignore_case: bool = false,
    /// `s`: the dot matches a line break too. Starts off.
    dot_all: bool = false,
    /// `m`: `^` and `$` match at lines. Starts on: an editor searches lines.
    multiline: bool = true,
};

/// One flag letter; the value is the bit that says "already named" while a `(?...)` is read.
const Flag = enum(u3) { i = 1, s = 2, m = 4 };

fn flagOf(c: u8) ?Flag {
    return switch (c) {
        'i' => .i,
        's' => .s,
        'm' => .m,
        else => null,
    };
}

const Parser = struct {
    pattern: []const u8,
    at: usize = 0,
    arena: std.mem.Allocator,
    /// The flags in force right here; a group puts them back where it found them.
    flags: Flags,
    groups: usize = 0,
    sets: std.ArrayList(Set) = .empty,

    fn newNode(self: *Parser, n: Node) Error!*const Node {
        const p = try self.arena.create(Node);
        p.* = n;
        return p;
    }

    /// `alternation = concat ('|' concat)*`
    fn parseAlternation(self: *Parser) Error!*const Node {
        var branches: std.ArrayList(*const Node) = .empty;
        try branches.append(self.arena, try self.parseConcat());
        while (self.at < self.pattern.len and self.pattern[self.at] == '|') {
            self.at += 1;
            try branches.append(self.arena, try self.parseConcat());
        }
        if (branches.items.len == 1) return branches.items[0];
        return self.newNode(.{ .alt = try branches.toOwnedSlice(self.arena) });
    }

    /// `concat = (atom quantifier?)*`, stopping at `|`, `)` and the end (a stray `)` is caught by the caller).
    fn parseConcat(self: *Parser) Error!*const Node {
        var items: std.ArrayList(*const Node) = .empty;
        while (self.at < self.pattern.len) {
            const c = self.pattern[self.at];
            if (c == '|' or c == ')') break;
            const atom = try self.parseAtom();
            try items.append(self.arena, try self.parseQuantified(atom));
        }
        if (items.items.len == 0) return self.newNode(.empty);
        if (items.items.len == 1) return items.items[0];
        return self.newNode(.{ .cat = try items.toOwnedSlice(self.arena) });
    }

    fn parseAtom(self: *Parser) Error!*const Node {
        const c = self.pattern[self.at];
        switch (c) {
            '(' => return self.parseGroup(),
            '[' => {
                const s = try self.parseSet();
                try self.sets.append(self.arena, s);
                return self.newNode(.{ .set = @intCast(self.sets.items.len - 1) });
            },
            '.' => {
                self.at += 1;
                return self.newNode(if (self.flags.dot_all) .any_all else .any);
            },
            '^' => {
                self.at += 1;
                return self.newNode(if (self.flags.multiline) .line_start else .text_start);
            },
            '$' => {
                self.at += 1;
                return self.newNode(if (self.flags.multiline) .line_end else .text_end);
            },
            '\\' => return self.parseEscape(),
            // A repeat with nothing in front of it, and a '{' that does not repeat the previous item.
            '*', '+', '?', '{' => return error.Invalid,
            else => {},
        }
        // A literal character; the pattern is valid UTF-8, so this only fails on a bug.
        const cp = self.nextChar() orelse return error.Invalid;
        return self.literal(cp);
    }

    fn nextChar(self: *Parser) ?u21 {
        const b = self.pattern[self.at];
        const n = std.unicode.utf8ByteSequenceLength(b) catch return null;
        if (self.at + n > self.pattern.len) return null;
        const cp = std.unicode.utf8Decode(self.pattern[self.at..][0..n]) catch return null;
        self.at += n;
        return cp;
    }

    /// A literal character, folded at compile time when `i` is on (an ASCII letter becomes a two-codepoint set).
    fn literal(self: *Parser, cp: u21) Error!*const Node {
        if (self.flags.ignore_case and cp < 0x80 and std.ascii.isAlphabetic(@intCast(cp))) {
            var b = SetBuilder{ .gpa = self.arena };
            try b.add(cp, cp);
            try self.sets.append(self.arena, try b.finish(false, true));
            return self.newNode(.{ .set = @intCast(self.sets.items.len - 1) });
        }
        return self.newNode(.{ .char = cp });
    }

    /// A group: `(...)` captures (its number is the count of capturing groups so far), `(?:...)` and `(?flags:...)` do not;
    /// `(?flags)` only changes the flags of what follows. The flags in force where a group opens are put back after it.
    fn parseGroup(self: *Parser) Error!*const Node {
        self.at += 1; // '('
        const outer = self.flags;
        var index: u8 = 0;
        if (self.at < self.pattern.len and self.pattern[self.at] == '?') {
            self.at += 1;
            if (try self.parseFlags() == .hold) {
                // `(?i)` and its friends: zero width, and nothing to repeat.
                if (self.at < self.pattern.len) {
                    switch (self.pattern[self.at]) {
                        '*', '+', '?', '{' => return error.Invalid,
                        else => {},
                    }
                }
                return self.newNode(.empty);
            }
        } else {
            if (self.groups >= max_groups) return error.TooBig;
            self.groups += 1;
            index = @intCast(self.groups);
        }
        const child = try self.parseAlternation();
        if (self.at >= self.pattern.len or self.pattern[self.at] != ')') return error.Invalid;
        self.at += 1;
        self.flags = outer;
        return self.newNode(.{ .group = .{ .child = child, .index = index } });
    }

    /// What a `(?...)` written before a group's body is.
    const FlagScope = enum { hold, scoped };

    /// Reads the body of `(?`: the flag letters, an optional `-` and more letters, then `:` (`(?i:...)`: the flags hold inside
    /// the group) or `)` (`(?i)`: the flags hold from here on). `(?:` is the bare `:`. Everything else is `Invalid`: a letter the
    /// syntax has not got (`x`, lookaround, ...), no letter at all (`(?)`, `(?-)`), a `-` with nothing after it, a letter twice or
    /// on both sides of the `-`. The flags are applied as they are read, so a repeat is refused rather than applied twice.
    fn parseFlags(self: *Parser) Error!FlagScope {
        var named: u3 = 0; // the letters named so far, on either side of the '-'
        var negated = false;
        var side_empty = true; // no letter since the `(?` or since the '-'
        while (true) {
            if (self.at >= self.pattern.len) return error.Invalid; // `(?i` at the end
            const c = self.pattern[self.at];
            switch (c) {
                ')' => {
                    if (side_empty) return error.Invalid; // `(?)` and `(?-)`
                    self.at += 1;
                    return .hold;
                },
                ':' => {
                    if (negated and side_empty) return error.Invalid; // `(?-:...)` takes nothing back
                    self.at += 1;
                    return .scoped;
                },
                '-' => {
                    if (negated) return error.Invalid; // `(?--i)`
                    negated = true;
                    side_empty = true;
                    self.at += 1;
                },
                else => {
                    const f = flagOf(c) orelse return error.Invalid; // `x` and friends, lookaround
                    const bit: u3 = @backingInt(f);
                    if (named & bit != 0) return error.Invalid; // `(?ii)` and `(?i-i)`
                    named |= bit;
                    side_empty = false;
                    self.at += 1;
                    switch (f) {
                        .i => self.flags.ignore_case = !negated,
                        .s => self.flags.dot_all = !negated,
                        .m => self.flags.multiline = !negated,
                    }
                },
            }
        }
    }

    fn parseEscape(self: *Parser) Error!*const Node {
        self.at += 1; // '\'
        if (self.at >= self.pattern.len) return error.Invalid;
        const c = self.pattern[self.at];
        switch (c) {
            'd' => {
                self.at += 1;
                return self.classNode(.digit);
            },
            'D' => {
                self.at += 1;
                return self.classNode(.not_digit);
            },
            'w' => {
                self.at += 1;
                return self.classNode(.word);
            },
            'W' => {
                self.at += 1;
                return self.classNode(.not_word);
            },
            's' => {
                self.at += 1;
                return self.classNode(.space);
            },
            'S' => {
                self.at += 1;
                return self.classNode(.not_space);
            },
            'b' => {
                self.at += 1;
                return self.newNode(.word_boundary);
            },
            'B' => {
                self.at += 1;
                return self.newNode(.not_word_boundary);
            },
            'n' => {
                self.at += 1;
                return self.newNode(.{ .char = '\n' });
            },
            't' => {
                self.at += 1;
                return self.newNode(.{ .char = '\t' });
            },
            'r' => {
                self.at += 1;
                return self.newNode(.{ .char = '\r' });
            },
            else => {
                // escaped punctuation is itself; any other escape (\q, \1, \ at the end) is not this syntax
                if (!std.ascii.isPunctuation(c)) return error.Invalid;
                self.at += 1;
                return self.literal(c);
            },
        }
    }

    fn classNode(self: *Parser, kind: ClassKind) Error!*const Node {
        var b = SetBuilder{ .gpa = self.arena };
        try b.addClass(kind);
        // classes contain no ASCII letters that folding would add, so folding is a no-op for them
        try self.sets.append(self.arena, try b.finish(false, self.flags.ignore_case));
        return self.newNode(.{ .set = @intCast(self.sets.items.len - 1) });
    }

    /// A quantified atom: `*`, `+`, `?`, `{n}`, `{n,}`, `{n,m}`, each with an optional `?` for lazy.
    fn parseQuantified(self: *Parser, atom: *const Node) Error!*const Node {
        if (self.at >= self.pattern.len) return atom;
        var min: u32 = 0;
        var max: ?u32 = null;
        switch (self.pattern[self.at]) {
            '*' => {
                min = 0;
                max = null;
                self.at += 1;
            },
            '+' => {
                min = 1;
                max = null;
                self.at += 1;
            },
            '?' => {
                min = 0;
                max = 1;
                self.at += 1;
            },
            '{' => {
                const count = try self.parseCount();
                min = count.min;
                max = count.max;
            },
            else => return atom,
        }
        var greedy = true;
        if (self.at < self.pattern.len and self.pattern[self.at] == '?') {
            greedy = false;
            self.at += 1;
        }
        // a second quantifier repeats nothing: `a**`, `a{2}{3}`
        if (self.at < self.pattern.len) switch (self.pattern[self.at]) {
            '*', '+', '?', '{' => return error.Invalid,
            else => {},
        };
        return self.newNode(.{ .repeat = .{ .child = atom, .min = min, .max = max, .greedy = greedy } });
    }

    fn parseCount(self: *Parser) Error!Count {
        self.at += 1; // '{'
        const min = try self.parseDigits();
        var max: ?u32 = min;
        if (self.at < self.pattern.len and self.pattern[self.at] == ',') {
            self.at += 1;
            if (self.at < self.pattern.len and self.pattern[self.at] == '}') {
                max = null;
            } else {
                max = try self.parseDigits();
            }
        }
        if (self.at >= self.pattern.len or self.pattern[self.at] != '}') return error.Invalid;
        self.at += 1;
        if (min > max_repeat or (max != null and max.? > max_repeat)) return error.TooBig;
        if (max) |m| if (m < min) return error.Invalid;
        return .{ .min = min, .max = max };
    }

    /// At least one decimal digit, saturating rather than overflowing on a long run of them.
    fn parseDigits(self: *Parser) Error!u32 {
        const start = self.at;
        var v: u64 = 0;
        var huge = false;
        while (self.at < self.pattern.len and std.ascii.isDigit(self.pattern[self.at])) : (self.at += 1) {
            if (!huge) {
                v = v * 10 + (self.pattern[self.at] - '0');
                if (v > max_repeat) huge = true;
            }
        }
        if (self.at == start) return error.Invalid;
        if (huge) return error.TooBig;
        return @intCast(v);
    }

    /// `[abc]`, `[a-z]`, `[^...]`; a `-` first or last is literal, `]` ends the set unless escaped.
    fn parseSet(self: *Parser) Error!Set {
        self.at += 1; // '['
        var negated = false;
        if (self.at < self.pattern.len and self.pattern[self.at] == '^') {
            negated = true;
            self.at += 1;
        }
        var b = SetBuilder{ .gpa = self.arena };
        var items: usize = 0;
        while (true) {
            if (self.at >= self.pattern.len) return error.Invalid; // unterminated
            if (self.pattern[self.at] == ']') {
                if (items == 0) return error.Invalid; // an empty set
                self.at += 1;
                break;
            }
            items += 1;
            const lo = try self.parseSetElem(&b);
            if (lo) |lo_cp| {
                var is_range = false;
                if (lo_cp != '-' and
                    self.at + 1 < self.pattern.len and
                    self.pattern[self.at] == '-' and
                    self.pattern[self.at + 1] != ']')
                {
                    self.at += 1; // '-'
                    const hi = try self.parseSetElem(&b) orelse return error.Invalid; // a class is not a range end
                    if (lo_cp > hi) return error.Invalid;
                    try b.add(lo_cp, hi);
                    is_range = true;
                }
                if (!is_range) try b.add(lo_cp, lo_cp);
            }
        }
        return b.finish(negated, self.flags.ignore_case);
    }

    /// One element of a set: a single codepoint, or nothing when it was a class (`\d` and friends, already added).
    fn parseSetElem(self: *Parser, b: *SetBuilder) Error!?u32 {
        if (self.at >= self.pattern.len) return error.Invalid;
        const c = self.pattern[self.at];
        if (c == '\\') {
            self.at += 1;
            if (self.at >= self.pattern.len) return error.Invalid;
            const e = self.pattern[self.at];
            switch (e) {
                'd' => {
                    self.at += 1;
                    try b.addClass(.digit);
                    return null;
                },
                'D' => {
                    self.at += 1;
                    try b.addClass(.not_digit);
                    return null;
                },
                'w' => {
                    self.at += 1;
                    try b.addClass(.word);
                    return null;
                },
                'W' => {
                    self.at += 1;
                    try b.addClass(.not_word);
                    return null;
                },
                's' => {
                    self.at += 1;
                    try b.addClass(.space);
                    return null;
                },
                'S' => {
                    self.at += 1;
                    try b.addClass(.not_space);
                    return null;
                },
                'n' => {
                    self.at += 1;
                    return '\n';
                },
                't' => {
                    self.at += 1;
                    return '\t';
                },
                'r' => {
                    self.at += 1;
                    return '\r';
                },
                else => {
                    if (!std.ascii.isPunctuation(e)) return error.Invalid;
                    self.at += 1;
                    return e;
                },
            }
        }
        return self.nextChar() orelse error.Invalid;
    }
};

// ---- compiling: syntax tree -> instructions ----

const Compiler = struct {
    gpa: std.mem.Allocator,
    prog: std.ArrayList(Inst) = .empty,
    refs: []const SetRef,

    /// Append one instruction; the program never grows past `max_program` (`TooBig` before it would).
    fn emit(self: *Compiler, inst: Inst) Error!u32 {
        if (self.prog.items.len >= max_program) return error.TooBig;
        try self.prog.append(self.gpa, inst);
        return @intCast(self.prog.items.len - 1);
    }

    fn node(self: *Compiler, n: *const Node) Error!void {
        switch (n.*) {
            .empty => {},
            .char => |cp| _ = try self.emit(.{ .char = cp }),
            .any => _ = try self.emit(.any),
            .any_all => _ = try self.emit(.any_all),
            .line_start => _ = try self.emit(.line_start),
            .line_end => _ = try self.emit(.line_end),
            .text_start => _ = try self.emit(.text_start),
            .text_end => _ = try self.emit(.text_end),
            .word_boundary => _ = try self.emit(.word_boundary),
            .not_word_boundary => _ = try self.emit(.not_word_boundary),
            .set => |i| {
                const r = self.refs[i];
                _ = try self.emit(.{ .set = .{
                    .index = r.index,
                    .len = r.len,
                    .negated = r.negated,
                    .invalid = r.invalid,
                } });
            },
            .cat => |items| for (items) |child| try self.node(child),
            .alt => |branches| try self.alternation(branches),
            .repeat => |rep| try self.repeat(rep),
            .group => |g| {
                const base: u16 = 2 * @as(u16, g.index);
                if (g.index != 0) _ = try self.emit(.{ .save = base });
                try self.node(g.child);
                if (g.index != 0) _ = try self.emit(.{ .save = base + 1 });
            },
        }
    }

    /// Each branch is tried in order; the jmps are chained while compiling and pointed past the whole alternation at the end.
    fn alternation(self: *Compiler, branches: []const *const Node) Error!void {
        const sentinel = std.math.maxInt(u32);
        var previous: u32 = sentinel;
        var i: usize = 0;
        while (i + 1 < branches.len) : (i += 1) {
            const split = try self.emit(.{ .split = .{ .first = 0, .second = 0 } });
            self.prog.items[split].split.first = @intCast(self.prog.items.len);
            try self.node(branches[i]);
            const jump = try self.emit(.{ .jmp = previous });
            self.prog.items[split].split.second = @intCast(self.prog.items.len);
            previous = jump;
        }
        try self.node(branches[i]);

        const end: u32 = @intCast(self.prog.items.len);
        var cur = previous;
        while (cur != sentinel) {
            const next = self.prog.items[cur].jmp;
            self.prog.items[cur] = .{ .jmp = end };
            cur = next;
        }
    }

    /// Counted repeats are expanded (that is what `max_program` bounds): `min` copies, then either a star or the optional
    /// copies up to `max`. Each optional copy is a split that prefers the copy when greedy and the continuation when lazy.
    fn repeat(self: *Compiler, rep: Rep) Error!void {
        var k: u32 = 0;
        while (k < rep.min) : (k += 1) try self.node(rep.child);
        if (rep.max) |max| {
            var left = max - rep.min;
            while (left > 0) : (left -= 1) {
                const split = try self.emit(.{ .split = .{ .first = 0, .second = 0 } });
                const body: u32 = @intCast(self.prog.items.len);
                try self.node(rep.child);
                const after: u32 = @intCast(self.prog.items.len);
                self.prog.items[split].split = if (rep.greedy)
                    .{ .first = body, .second = after }
                else
                    .{ .first = after, .second = body };
            }
        } else {
            const split = try self.emit(.{ .split = .{ .first = 0, .second = 0 } });
            const body: u32 = @intCast(self.prog.items.len);
            try self.node(rep.child);
            _ = try self.emit(.{ .jmp = split });
            const after: u32 = @intCast(self.prog.items.len);
            self.prog.items[split].split = if (rep.greedy)
                .{ .first = body, .second = after }
            else
                .{ .first = after, .second = body };
        }
    }
};

// ---- running: the Pike VM ----

/// One character of the text, decoded the way the module comment says: a byte that is not part of a valid sequence (or a
/// cut one) is one character of its own, `valid == false`, and it is matched only by `.`, a negated set and `\D \W \S`.
const Decoded = struct { cp: u21, len: usize, valid: bool };

fn decodeAt(hay: []const u8, pos: usize) Decoded {
    const b = hay[pos];
    if (b < 0x80) return .{ .cp = b, .len = 1, .valid = true };
    const n: usize = std.unicode.utf8ByteSequenceLength(b) catch
        return .{ .cp = 0, .len = 1, .valid = false };
    if (pos + n > hay.len) return .{ .cp = 0, .len = 1, .valid = false };
    const cp = std.unicode.utf8Decode(hay[pos..][0..n]) catch
        return .{ .cp = 0, .len = 1, .valid = false };
    return .{ .cp = cp, .len = n, .valid = true };
}

fn isWordByte(b: u8) bool {
    return (b >= '0' and b <= '9') or (b >= 'A' and b <= 'Z') or (b >= 'a' and b <= 'z') or b == '_';
}

fn isBoundary(hay: []const u8, pos: usize) bool {
    const before = pos > 0 and isWordByte(hay[pos - 1]);
    const after = pos < hay.len and isWordByte(hay[pos]);
    return before != after;
}

fn setMatches(ranges: []const Range, negated: bool, invalid: bool, d: Decoded) bool {
    if (!d.valid) return invalid;
    const cp: u32 = d.cp;
    var in = false;
    for (ranges) |r| {
        if (cp < r.lo) break; // sorted: nothing later can hold it either
        if (cp <= r.hi) {
            in = true;
            break;
        }
    }
    return in != negated;
}

/// One thread: where in the program it is, and the capture slots it has seen. The slots are copied per thread, so a match
/// carries the captures of the path that reached it.
const Thread = struct { pc: u32, slots: Slots };

/// A thread list at one text position, in priority order (highest first). `seen` is the sparse set that keeps it bounded by
/// the program size, and is what stops an empty-width loop from spinning: an instruction already visited at this position by
/// a higher-priority thread is not visited again. `gen` stamps the visit, so putting the list back in use costs nothing.
const List = struct {
    threads: []Thread,
    seen: []u32,
    gen: u32 = 1,
    len: usize = 0,
    /// A match was found while this list was being built: no lower-priority thread may be added to it any more.
    stop: bool = false,

    fn reset(self: *List) void {
        self.gen +%= 1;
        if (self.gen == 0) {
            @memset(self.seen, 0);
            self.gen = 1;
        }
        self.len = 0;
        self.stop = false;
    }
};

const Vm = struct {
    prog: []const Inst,
    ranges: []const Range,
    hay: []const u8,
    /// The slots of the best (highest-priority) match found so far.
    best: Slots = @splat(no_pos),
    matched: bool = false,

    /// Follow every epsilon instruction from `pc` at `pos`, appending the consuming ones (and the match) to `list`.
    /// Recursion is depth-first in priority order; `slots` is read-only, a save copies it so the sibling branch is unaffected.
    fn add(self: *Vm, list: *List, pc_in: u32, pos: usize, slots_in: *const Slots) void {
        var pc = pc_in;
        const slots = slots_in;
        while (true) {
            if (list.stop) return;
            if (list.seen[pc] == list.gen) return;
            list.seen[pc] = list.gen;
            switch (self.prog[pc]) {
                .split => |s| {
                    self.add(list, s.first, pos, slots);
                    if (list.stop) return;
                    pc = s.second;
                },
                .jmp => |target| pc = target,
                .save => |slot| {
                    var copy = slots.*;
                    copy[slot] = pos;
                    self.add(list, pc + 1, pos, &copy);
                    return;
                },
                .line_start => {
                    if (!(pos == 0 or self.hay[pos - 1] == '\n')) return;
                    pc += 1;
                },
                .line_end => {
                    if (!(pos == self.hay.len or self.hay[pos] == '\n')) return;
                    pc += 1;
                },
                .text_start => {
                    if (pos != 0) return; // the start of the text, not of the search
                    pc += 1;
                },
                .text_end => {
                    if (pos != self.hay.len) return;
                    pc += 1;
                },
                .word_boundary => {
                    if (!isBoundary(self.hay, pos)) return;
                    pc += 1;
                },
                .not_word_boundary => {
                    if (isBoundary(self.hay, pos)) return;
                    pc += 1;
                },
                .match => {
                    self.best = slots.*;
                    self.matched = true;
                    list.stop = true;
                    return;
                },
                else => {
                    if (list.len >= list.threads.len) return;
                    list.threads[list.len] = .{ .pc = pc, .slots = slots.* };
                    list.len += 1;
                    return;
                },
            }
        }
    }

    /// Whether the instruction at `pc` consumes the character `d`.
    fn consumes(self: *const Vm, pc: u32, d: Decoded) bool {
        return switch (self.prog[pc]) {
            .char => |cp| d.valid and d.cp == cp,
            .any => !d.valid or d.cp != '\n',
            .any_all => true,
            .set => |s| setMatches(self.ranges[s.index..][0..s.len], s.negated, s.invalid, d),
            else => false,
        };
    }
};

// ---- tests: the specification ----

const testing = std.testing;

/// Compiles `pattern`, finds in `hay` from `from`, and expects the whole match to be `want` (null: no match).
fn expectSpan(pattern: []const u8, opts: Options, hay: []const u8, from: usize, want: ?[2]usize) !void {
    var re = try Regex.compile(testing.allocator, pattern, opts);
    defer re.deinit(testing.allocator);
    var spans: [1]?Span = .{null};
    const got = try re.find(testing.allocator, hay, from, &spans);
    if (want) |w| {
        try testing.expect(got);
        try testing.expectEqual(w[0], spans[0].?.start);
        try testing.expectEqual(w[1], spans[0].?.end);
    } else try testing.expect(!got);
}

fn expectFind(pattern: []const u8, hay: []const u8, want: ?[2]usize) !void {
    try expectSpan(pattern, .{}, hay, 0, want);
}

fn expectErr(pattern: []const u8, want: Error) !void {
    try testing.expectError(want, Regex.compile(testing.allocator, pattern, .{}));
}

test "literals, and the dot: one character, not a line break, bytes that are not UTF-8 included" {
    try expectFind("abc", "xxabcx", .{ 2, 5 });
    try expectFind("abc", "xxabx", null);
    try expectFind("a.c", "a\xc3\xa9c", .{ 0, 4 }); // é is one character of two bytes
    try expectFind("a.c", "a\ncb", null);
    try expectFind("a.c", "a\xffc", .{ 0, 3 }); // an invalid byte is one character
    try expectFind("a.c", "a\xc3c", .{ 0, 3 }); // so is a cut sequence
    try expectFind("\xc3\xa9", "caf\xc3\xa9", .{ 3, 5 }); // a literal non-ASCII character
}

test "sets" {
    try expectFind("[a-c]+", "xxabcabd", .{ 2, 7 });
    try expectFind("[^a-c]+", "abxyc", .{ 2, 4 });
    try expectFind("[-a]+", "x-a-y", .{ 1, 4 }); // a dash first is a literal
    try expectFind("[a-]+", "x-a-y", .{ 1, 4 }); // and last
    try expectFind("[a\\]]+", "x]a]y", .{ 1, 4 });
    try expectFind("[\\d_]+", "ab_12c", .{ 2, 5 });
    try expectFind("[\\w.]+", "-- a.b --", .{ 3, 6 });
    try expectFind("[\xce\xb1-\xcf\x89]+", "xx\xce\xb1\xce\xb2\xcf\x89y", .{ 2, 8 }); // [α-ω] ranges over characters
    try expectFind("[^a]", "a\xffa", .{ 1, 2 }); // a negated set matches an invalid byte
    try expectFind("[^a]", "a\na", .{ 1, 2 }); // and a line break (unlike the dot)
    try expectErr("[]", error.Invalid);
    try expectErr("[a", error.Invalid);
    try expectErr("[z-a]", error.Invalid);
}

test "escapes and the classes \\d \\w \\s" {
    try expectFind("\\d+", "ab 123 c", .{ 3, 6 });
    try expectFind("\\D+", "12ab34", .{ 2, 4 });
    try expectFind("\\w+", "-- ab_1 --", .{ 3, 7 });
    try expectFind("\\W+", "ab, cd", .{ 2, 4 });
    try expectFind("\\s+", "a \t\nb", .{ 1, 4 });
    try expectFind("\\S+", "  ab  ", .{ 2, 4 });
    try expectFind("a\\.b", "axb a.b", .{ 4, 7 });
    try expectFind("\\(x\\)", "f(x)", .{ 1, 4 });
    try expectFind("a\\\\b", "a\\b", .{ 0, 3 });
    try expectFind("a\\tb", "a\tb", .{ 0, 3 });
    try expectFind("a\\nb", "a\nb", .{ 0, 3 });
    try expectFind("\\w", "\xc3\xa9", null); // \w is ASCII
    try expectErr("\\q", error.Invalid);
    try expectErr("a\\", error.Invalid);
    try expectErr("\\1", error.Invalid); // no backreferences
}

test "anchors are per line; word boundaries" {
    try expectFind("^b", "a\nb", .{ 2, 3 });
    try expectFind("^a", "ba", null);
    try expectFind("a$", "a\nb", .{ 0, 1 });
    try expectFind("b$", "a\nb", .{ 2, 3 });
    try expectFind("a$", "ab", null);
    try expectFind("^$", "a\n\nb", .{ 2, 2 }); // an empty line
    try expectFind("\\bcat\\b", "concat cat", .{ 7, 10 });
    try expectFind("\\bcat\\b", "concat", null);
    try expectFind("\\Bcat", "concat", .{ 3, 6 });
    try expectFind("\\b", "  ab", .{ 2, 2 });
}

test "repeats: greedy, lazy and counted" {
    try expectFind("a*", "aaab", .{ 0, 3 });
    try expectFind("a*", "b", .{ 0, 0 }); // empty matches are found; search.findAll drops them
    try expectFind("a+", "baaab", .{ 1, 4 });
    try expectFind("a*?", "aaa", .{ 0, 0 });
    try expectFind("a+?", "aaa", .{ 0, 1 });
    try expectFind("<.*>", "<a><b>", .{ 0, 6 });
    try expectFind("<.*?>", "<a><b>", .{ 0, 3 });
    try expectFind("ab?c", "ac abc", .{ 0, 2 });
    try expectFind("a??", "a", .{ 0, 0 });
    try expectFind("a{2}", "aaaa", .{ 0, 2 });
    try expectFind("a{2,}", "baaaa", .{ 1, 5 });
    try expectFind("a{2,3}", "aaaaa", .{ 0, 3 });
    try expectFind("a{2,3}?", "aaaaa", .{ 0, 2 });
    try expectFind("a{0}b", "ab", .{ 1, 2 });
    try expectFind("(ab){2}", "ababab", .{ 0, 4 });
    try expectErr("*a", error.Invalid);
    try expectErr("(*a)", error.Invalid);
    try expectErr("a**", error.Invalid);
    try expectErr("a{", error.Invalid);
    try expectErr("a{x}", error.Invalid);
    try expectErr("a{2,1}", error.Invalid);
    try expectErr("a{1001}", error.TooBig);
    try expectErr("(a{1000}){1000}", error.TooBig); // the program would be a million instructions
}

test "alternation: leftmost, then the preferred side" {
    try expectFind("cat|dog", "hotdog", .{ 3, 6 });
    try expectFind("a|ab", "ab", .{ 0, 1 });
    try expectFind("ab|a", "ab", .{ 0, 2 });
    try expectFind("x|", "a", .{ 0, 0 }); // an empty side matches the empty text
    try expectFind("(?:ab|cd)+", "xabcdab", .{ 1, 7 });
    try expectFind("gr(a|e)y", "the grey", .{ 4, 8 });
}

test "groups: numbered by their opening parenthesis, the last iteration wins, an untaken group is null" {
    var re = try Regex.compile(testing.allocator, "(a)(b)?(c)", .{});
    defer re.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 3), re.groupCount());
    var spans: [4]?Span = @splat(null);
    try testing.expect(try re.find(testing.allocator, "xac", 0, &spans));
    try testing.expectEqual(@as(usize, 1), spans[0].?.start);
    try testing.expectEqual(@as(usize, 3), spans[0].?.end);
    try testing.expectEqual(Span{ .start = 1, .end = 2 }, spans[1].?);
    try testing.expect(spans[2] == null);
    try testing.expectEqual(Span{ .start = 2, .end = 3 }, spans[3].?);

    var re2 = try Regex.compile(testing.allocator, "((a)|(b))+", .{});
    defer re2.deinit(testing.allocator);
    var s2: [4]?Span = @splat(null);
    try testing.expect(try re2.find(testing.allocator, "abab", 0, &s2));
    try testing.expectEqual(Span{ .start = 0, .end = 4 }, s2[0].?);
    try testing.expectEqual(Span{ .start = 3, .end = 4 }, s2[1].?); // the last iteration
    try testing.expectEqual(Span{ .start = 3, .end = 4 }, s2[3].?);

    var re3 = try Regex.compile(testing.allocator, "(?:a)(b)", .{});
    defer re3.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), re3.groupCount()); // (?:) does not count
    // fewer slots than groups: the extra groups are not written, nothing breaks
    var one: [1]?Span = .{null};
    try testing.expect(try re.find(testing.allocator, "ac", 0, &one));
    try testing.expectEqual(Span{ .start = 0, .end = 2 }, one[0].?);

    try expectErr("(a", error.Invalid);
    try expectErr("a)", error.Invalid);
    try expectErr("(?x)", error.Invalid); // no flags, no lookaround
    try expectErr("()()()()()()()()()()", error.TooBig); // ten groups
}

test "ignore_case folds ASCII only" {
    try expectSpan("AbC", .{ .ignore_case = true }, "xabcx", 0, .{ 1, 4 });
    try expectSpan("AbC", .{}, "xabcx", 0, null);
    try expectSpan("[a-c]+", .{ .ignore_case = true }, "xABCx", 0, .{ 1, 4 });
    try expectSpan("[^a]", .{ .ignore_case = true }, "Ab", 0, .{ 1, 2 });
    try expectSpan("\xc3\x89", .{ .ignore_case = true }, "\xc3\xa9", 0, null); // É is not é
}

test "flags: (?i) turns case folding on from there to the end of the enclosing group" {
    try expectFind("(?i)abc", "xABCx", .{ 1, 4 });
    try expectFind("a(?i)bc", "aBC", .{ 0, 3 });
    try expectFind("a(?i)bc", "ABC", null); // the flag is not retroactive
    try expectFind("(?i)[a-c]+", "xABCx", .{ 1, 4 });
    try expectFind("(a(?i)b)c", "aBc", .{ 0, 3 });
    try expectFind("(a(?i)b)c", "aBC", null); // the flag ends with its group
    try expectFind("(?i)a|b", "B", .{ 0, 1 }); // it covers the alternatives that follow it too
}

test "flags: (?-i) turns it off, even when the option has it on" {
    try expectSpan("(?-i)abc", .{ .ignore_case = true }, "ABC", 0, null);
    try expectSpan("(?-i)abc", .{ .ignore_case = true }, "abc", 0, .{ 0, 3 });
    try expectSpan("a(?-i)b", .{ .ignore_case = true }, "AB", 0, null);
    try expectSpan("a(?-i)b", .{ .ignore_case = true }, "Ab", 0, .{ 0, 2 });
}

test "flags: a scoped group (?i:...) holds the flag only inside it" {
    try expectFind("a(?i:b)c", "aBc", .{ 0, 3 });
    try expectFind("a(?i:b)c", "aBC", null);
    try expectFind("(?i:a)B", "AB", .{ 0, 2 });
    try expectFind("(?i:a)B", "Ab", null);
    try expectSpan("(?-i:a)b", .{ .ignore_case = true }, "aB", 0, .{ 0, 2 });
    try expectSpan("(?-i:a)b", .{ .ignore_case = true }, "AB", 0, null);
    try expectFind("(?i:(a)(b))", "AB", .{ 0, 2 }); // a scoped group does not hide capturing groups inside it
    var re = try Regex.compile(testing.allocator, "(?i:(a)(b))", .{});
    defer re.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 2), re.groupCount()); // and (?i:...) itself is not a capture
}

test "flags: (?s) lets the dot match a line break, (?-s) takes it back" {
    try expectFind("a.b", "a\nb", null);
    try expectFind("(?s)a.b", "a\nb", .{ 0, 3 });
    try expectFind("(?s)a.+b", "a\n\nb", .{ 0, 4 });
    try expectFind("(?s:a.)b", "a\nb", .{ 0, 3 });
    try expectFind("(?s:a.)b.", "a\nb\n", null); // the dot after the group is a plain one
    try expectFind("(?s)(?-s)a.b", "a\nb", null);
    try expectFind("(?s)a.b", "a\xffb", .{ 0, 3 }); // bytes that are not UTF-8 still count as one character
}

test "flags: (?-m) makes ^ and $ the start and the end of the text, (?m) the lines again" {
    try expectFind("^b", "a\nb", .{ 2, 3 });
    try expectFind("(?-m)^b", "a\nb", null);
    try expectFind("(?-m)^a", "a\nb", .{ 0, 1 });
    try expectFind("(?-m)a$", "a\nb", null);
    try expectFind("(?-m)b$", "a\nb", .{ 2, 3 });
    try expectFind("(?-m)(?m)^b", "a\nb", .{ 2, 3 });
    try expectFind("(?-m:^b)|a", "a\nb", .{ 0, 1 });
    // With `from`, the start of the text is still the start of the text, not the start of the search.
    try expectSpan("(?-m)^b", .{}, "ab", 1, null);
}

test "flags: several at once, and the errors" {
    try expectFind("(?is)A.B", "a\nb", .{ 0, 3 });
    try expectFind("(?i-s)A.B", "a\nb", null);
    try expectFind("(?i-s)A.B", "axb", .{ 0, 3 });
    try expectFind("(?s-i)a.b", "a\nb", .{ 0, 3 });
    try expectFind("(?i)(?s)A.B", "a\nb", .{ 0, 3 });
    try expectErr("(?x)", error.Invalid); // other flags stay unsupported
    try expectErr("(?)", error.Invalid);
    try expectErr("(?-)", error.Invalid);
    try expectErr("(?i", error.Invalid);
    try expectErr("(?i:a", error.Invalid);
    try expectErr("(?ii)a", error.Invalid); // a repeated letter is a mistake
    try expectErr("(?i-i)a", error.Invalid);
    try expectErr("(?--i)a", error.Invalid);
    try expectErr("(?i)*", error.Invalid); // a flag group is not something to repeat
    try expectErr("(?i)+a", error.Invalid);
    try expectErr("(?=a)", error.Invalid); // lookaround stays out: it needs backtracking
    try expectErr("(?!a)", error.Invalid);
    try expectErr("(?<=a)b", error.Invalid);
    try expectErr("(a)\\1", error.Invalid); // so do backreferences
}

test "from: the search starts there, but anchors and boundaries see the text before it" {
    try expectSpan("a", .{}, "aXa", 1, .{ 2, 3 });
    try expectSpan("a", .{}, "aXa", 3, null);
    try expectSpan("a", .{}, "aXa", 100, null);
    try expectSpan("^a", .{}, "aa", 1, null);
    try expectSpan("^a", .{}, "a\na", 1, .{ 2, 3 });
    try expectSpan("\\bb", .{}, "ab b", 1, .{ 3, 4 });
    try expectSpan("\\Bb", .{}, "ab", 1, .{ 1, 2 });
}

test "the empty pattern, and a pattern that is not text" {
    try expectFind("", "abc", .{ 0, 0 });
    try expectErr("\xff", error.Invalid);
    try expectErr("a\xc3", error.Invalid);
    const long: [max_pattern + 1]u8 = @splat('a');
    try expectErr(&long, error.TooBig);
    const exact: [max_pattern]u8 = @splat('a');
    var re = try Regex.compile(testing.allocator, &exact, .{});
    re.deinit(testing.allocator);
}

test "no pattern makes the time explode: nested repeats on long text" {
    const hay: [20000]u8 = @splat('a');
    try expectFind("(a*)*b", &hay, null);
    try expectFind("(a|aa)+$b", &hay, null);
    const xs: [5000]u8 = @splat('x');
    try expectFind("(x+x+)+y", &xs, null);
    const thirty: [30]u8 = @splat('a');
    try expectFind("(a?){30}a{30}", &thirty, .{ 0, 30 });
    const ys: [5000]u8 = @splat('y');
    try expectFind("(.*)(.*)(.*)(.*)(.*)x", &ys, null);
}

test "random patterns and texts: never a panic, an invalid pattern is an error" {
    var prng: std.Random.DefaultPrng = .init(0x5eed);
    const r = prng.random();
    const alphabet = "ab()[]{}*+?|\\^$.-,0129^dwsbB:\xc3\xa9";
    var compiled: usize = 0;
    for (0..2000) |_| {
        var pat: [14]u8 = undefined;
        const n = r.intRangeAtMost(usize, 0, pat.len);
        for (pat[0..n]) |*c| c.* = alphabet[r.uintLessThan(usize, alphabet.len)];
        var re = Regex.compile(testing.allocator, pat[0..n], .{ .ignore_case = r.boolean() }) catch |err| switch (err) {
            error.Invalid, error.TooBig => continue,
            error.OutOfMemory => return err,
        };
        defer re.deinit(testing.allocator);
        compiled += 1;
        var hay: [24]u8 = undefined;
        const m = r.intRangeAtMost(usize, 0, hay.len);
        for (hay[0..m]) |*c| c.* = if (r.uintLessThan(u8, 8) == 0) r.int(u8) else "ab \n\xc3\xa9"[r.uintLessThan(usize, 6)];
        var spans: [10]?Span = @splat(null);
        if (try re.find(testing.allocator, hay[0..m], r.uintAtMost(usize, m + 2), &spans)) {
            const s = spans[0].?;
            try testing.expect(s.start <= s.end and s.end <= m);
            for (spans[1..]) |g| if (g) |gs| try testing.expect(gs.start <= gs.end and gs.end <= m);
        }
    }
    try testing.expect(compiled > 200); // the generator must reach the engine, not only the error paths
}

test "out of memory at every allocation: an error and no leak" {
    const Case = struct {
        fn run(gpa: std.mem.Allocator) !void {
            var re = Regex.compile(gpa, "(a|b+)c{2,3}[^x]\\bd", .{ .ignore_case = true }) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => unreachable,
            };
            defer re.deinit(gpa);
            var spans: [3]?Span = @splat(null);
            _ = try re.find(gpa, "xx bccy d", 0, &spans);
        }
    };
    try testing.checkAllAllocationFailures(testing.allocator, Case.run, .{});
}
