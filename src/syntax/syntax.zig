//! Tree-sitter for one document: parse it, keep the tree up to date through edits, and say which byte ranges are which colour
//! group. Ported from the author's zcod, with the text read through a `Source` (a few contiguous
//! chunks, whatever the storage) instead of a line-based `Text`, edits and spans in byte ranges, and no editor types:
//! the editor's runtime is what connects this to a buffer and its decorations.
//!
//! The parser is *time-sliced*: `work` parses for at most a budget and, if the file is not done, returns true; the caller
//! calls it again soon. While it is unfinished the previous tree (moved through the edits by `ts_tree_edit`) still answers
//! `highlights`, so colours stay roughly right instead of flashing off. Everything runs on the caller's thread.
const std = @import("std");
const highlight = @import("highlight.zig");
const pred = @import("pred.zig");

const c = @import("ts_c");

pub const Lang = highlight.Lang;
pub const Span = highlight.Span;
pub const Group = highlight.Group;
pub const langForPath = highlight.langForPath;

extern fn tree_sitter_zig() *const c.TSLanguage;
extern fn tree_sitter_c() *const c.TSLanguage;
extern fn tree_sitter_json() *const c.TSLanguage;

fn languageOf(l: Lang) *const c.TSLanguage {
    return switch (l) {
        .zig => tree_sitter_zig(),
        .c => tree_sitter_c(),
        .json => tree_sitter_json(),
        .markdown => @panic("TODO"),
        .python => @panic("TODO"),
        .c_sharp => @panic("TODO"),
        .sql => @panic("TODO"),
        .javascript => @panic("TODO"),
        .typescript => @panic("TODO"),
        .tsx => @panic("TODO"),
        .html => @panic("TODO"),
        .css => @panic("TODO"),
        .yaml => @panic("TODO"),
        .toml => @panic("TODO"),
        .bash => @panic("TODO"),
    };
}

/// Each grammar's own `queries/highlights.scm`, attached by build.zig.
fn querySources(l: Lang) []const []const u8 {
    return switch (l) {
        .zig => &.{@embedFile("q_zig")},
        .c => &.{@embedFile("q_c")},
        .json => &.{@embedFile("q_json")},
        .markdown => @panic("TODO"),
        .python => @panic("TODO"),
        .c_sharp => @panic("TODO"),
        .sql => @panic("TODO"),
        .javascript => @panic("TODO"),
        .typescript => @panic("TODO"),
        .tsx => @panic("TODO"),
        .html => @panic("TODO"),
        .css => @panic("TODO"),
        .yaml => @panic("TODO"),
        .toml => @panic("TODO"),
        .bash => @panic("TODO"),
    };
}

/// Files bigger than this are not highlighted (the parse and the tree cost memory and time in proportion). A bound, and the
/// caller says so.
pub const max_bytes: usize = 2 << 20;

pub const Error = error{ OutOfMemory, BadLanguage, BadQuery };

/// The text, as the parser reads it: pieces, not one slice, so any storage can be read in place.
pub const Source = struct {
    ctx: *const anyopaque,
    /// The longest contiguous piece of the text that starts at byte `at`; empty at or past the end.
    chunkFn: *const fn (ctx: *const anyopaque, at: usize) []const u8,

    fn chunk(s: Source, at: usize) []const u8 {
        return s.chunkFn(s.ctx, at);
    }
};

/// One change to the text, as tree-sitter takes it: the old range `[start, old_end)` became `[start, new_end)`. Points are a
/// line and the byte offset into it.
pub const Edit = struct {
    start_byte: usize,
    old_end_byte: usize,
    new_end_byte: usize,
    start_row: usize,
    start_col: usize,
    old_end_row: usize,
    old_end_col: usize,
    new_end_row: usize,
    new_end_col: usize,
};

// ------------------------------------------------------------ predicates

const Op = enum { eq, not_eq, any_of, not_any_of, match, not_match };

/// One text predicate of a query pattern (`#eq?`, `#match?`, ...), compiled
/// once. tree-sitter leaves these to the client.
const Pred = struct {
    op: Op,
    capture: u32,
    other: ?u32 = null,
    strings: []const []const u8 = &.{},
    re: ?pred.Pattern = null,
};

/// A pattern's predicates, and whether the pattern is switched off because it
/// has a `#match?` this matcher cannot run (better to colour nothing than to
/// colour wrongly).
const PatternPreds = struct {
    list: []Pred = &.{},
    disabled: bool = false,
};

// ------------------------------------------------------------ the document

pub const Syntax = struct {
    gpa: std.mem.Allocator,
    lang: Lang,
    parser: *c.TSParser,
    query: *c.TSQuery,
    cursor: *c.TSQueryCursor,
    /// One entry per query pattern.
    preds: []PatternPreds,
    /// Where `highlights` reads from; null until the first parse finishes.
    tree: ?*c.TSTree = null,
    /// The text differs from what `tree` describes: `work` has parsing to do.
    stale: bool = true,
    /// Bumped whenever `tree` is replaced, so a cache of spans can tell.
    gen: u64 = 0,
    /// Where a node's text is joined when it lies in two chunks (for the predicates).
    scratch: std.ArrayList(u8) = .empty,

    pub fn init(gpa: std.mem.Allocator, lang: Lang) Error!Syntax {
        const parser = c.ts_parser_new() orelse return error.OutOfMemory;
        errdefer c.ts_parser_delete(parser);
        if (!c.ts_parser_set_language(parser, languageOf(lang))) return error.BadLanguage;

        const joined = std.mem.join(gpa, "\n", querySources(lang)) catch return error.OutOfMemory;
        defer gpa.free(joined);
        var err_off: u32 = 0;
        var err_type: c.TSQueryError = c.TSQueryErrorNone;
        const query = c.ts_query_new(languageOf(lang), joined.ptr, @intCast(joined.len), &err_off, &err_type) orelse return error.BadQuery;
        errdefer c.ts_query_delete(query);

        const cursor = c.ts_query_cursor_new() orelse return error.OutOfMemory;
        errdefer c.ts_query_cursor_delete(cursor);

        const preds = try compilePreds(gpa, query);
        return .{ .gpa = gpa, .lang = lang, .parser = parser, .query = query, .cursor = cursor, .preds = preds };
    }

    pub fn deinit(self: *Syntax) void {
        for (self.preds) |pp| {
            for (pp.list) |p| self.gpa.free(p.strings);
            self.gpa.free(pp.list);
        }
        self.gpa.free(self.preds);
        self.scratch.deinit(self.gpa);
        if (self.tree) |t| c.ts_tree_delete(t);
        c.ts_query_cursor_delete(self.cursor);
        c.ts_query_delete(self.query);
        c.ts_parser_delete(self.parser);
    }

    /// Gives the tree back (a buffer nobody is looking at): about forty bytes of memory per byte of source. The next `work`
    /// parses from scratch.
    pub fn dropTree(self: *Syntax) void {
        c.ts_parser_reset(self.parser);
        if (self.tree) |t| c.ts_tree_delete(t);
        self.tree = null;
        self.stale = true;
        self.gen += 1;
    }

    /// Brings the tree in step with edits: each moves the old tree so the next parse can reuse most of it. With `lost`, or no
    /// tree to move, the next parse starts from scratch.
    pub fn sync(self: *Syntax, edits: []const Edit, lost: bool) void {
        if (!lost and edits.len == 0) return;
        c.ts_parser_reset(self.parser); // a halted parse no longer matches the text
        self.stale = true;
        if (lost or self.tree == null) {
            if (self.tree) |t| c.ts_tree_delete(t);
            self.tree = null;
            return;
        }
        for (edits) |n| {
            const edit: c.TSInputEdit = .{
                .start_byte = @intCast(n.start_byte),
                .old_end_byte = @intCast(n.old_end_byte),
                .new_end_byte = @intCast(n.new_end_byte),
                .start_point = .{ .row = @intCast(n.start_row), .column = @intCast(n.start_col) },
                .old_end_point = .{ .row = @intCast(n.old_end_row), .column = @intCast(n.old_end_col) },
                .new_end_point = .{ .row = @intCast(n.new_end_row), .column = @intCast(n.new_end_col) },
            };
            c.ts_tree_edit(self.tree.?, &edit);
        }
    }

    /// Parses for at most `budget` steps (tree-sitter calls the progress callback once per chunk of work; the core reads no
    /// clock, so the host chooses how many steps fit in a frame). True: not finished, call again (the text must not change in
    /// between without a `sync`).
    pub fn work(self: *Syntax, src: Source, budget: u32) bool {
        if (!self.stale) return false;
        var limit: Limit = .{ .steps_left = budget };
        var source = src;
        const input: c.TSInput = .{
            .payload = @ptrCast(&source),
            .read = readText,
            .encoding = c.TSInputEncodingUTF8,
            .decode = null,
        };
        const opts: c.TSParseOptions = .{ .payload = &limit, .progress_callback = progress };
        const fresh = c.ts_parser_parse_with_options(self.parser, self.tree, input, opts);
        if (fresh == null) {
            // halted by the budget: the parser keeps its place for the next call
            if (limit.halted) return true;
            self.stale = false; // it cannot parse this; stop trying
            return false;
        }
        if (self.tree) |old| c.ts_tree_delete(old);
        self.tree = fresh;
        self.stale = false;
        self.gen += 1;
        return false;
    }

    /// Appends the coloured spans that touch the bytes `[first, last)`, in the order they should be painted (later ones win).
    pub fn highlights(self: *Syntax, src: Source, first: usize, last: usize, out: *std.ArrayList(Span)) !void {
        const tree = self.tree orelse return;
        _ = c.ts_query_cursor_set_byte_range(self.cursor, @intCast(first), @intCast(last));
        c.ts_query_cursor_exec(self.cursor, self.query, c.ts_tree_root_node(tree));

        var match: c.TSQueryMatch = undefined;
        var cap_index: u32 = 0;
        while (c.ts_query_cursor_next_capture(self.cursor, &match, &cap_index)) {
            if (!try self.matchPasses(src, &match)) continue;
            const cap = match.captures[cap_index];
            var name_len: u32 = 0;
            const name = c.ts_query_capture_name_for_id(self.query, cap.index, &name_len)[0..name_len];
            const group = highlight.groupOf(name) orelse continue;
            const s = c.ts_node_start_byte(cap.node);
            const e = c.ts_node_end_byte(cap.node);
            if (e <= s) continue;
            try out.append(self.gpa, .{ .start = s, .end = e, .group = group });
        }
    }

    fn matchPasses(self: *Syntax, src: Source, m: *const c.TSQueryMatch) !bool {
        const pp = self.preds[m.pattern_index];
        if (pp.disabled) return false;
        for (pp.list) |p| {
            const a = (try self.nodeText(src, m, p.capture)) orelse return p.op == .not_eq or p.op == .not_any_of or p.op == .not_match;
            const ok = switch (p.op) {
                .eq, .not_eq => blk: {
                    const same = if (p.other) |o| other: {
                        // `a` may live in the scratch buffer, which the second text would overwrite: copy it out
                        var mine: [256]u8 = undefined;
                        @memcpy(mine[0..a.len], a);
                        const b = (try self.nodeText(src, m, o)) orelse break :other false;
                        break :other std.mem.eql(u8, mine[0..a.len], b);
                    } else (p.strings.len > 0 and std.mem.eql(u8, a, p.strings[0]));
                    break :blk same == (p.op == .eq);
                },
                .any_of, .not_any_of => blk: {
                    var found = false;
                    for (p.strings) |s| {
                        if (std.mem.eql(u8, a, s)) found = true;
                    }
                    break :blk found == (p.op == .any_of);
                },
                .match, .not_match => blk: {
                    const re = p.re orelse break :blk true; // `not-match?` of something unrunnable: let it through
                    break :blk re.matches(a) == (p.op == .match);
                },
            };
            if (!ok) return false;
        }
        return true;
    }

    /// The text of capture `id` in a match, if it is short (predicates test identifiers and tokens). In the text itself when it
    /// lies in one chunk, else joined in `scratch`; valid until the next call.
    fn nodeText(self: *Syntax, src: Source, m: *const c.TSQueryMatch, id: u32) !?[]const u8 {
        var i: usize = 0;
        while (i < m.capture_count) : (i += 1) {
            const cap = m.captures[i];
            if (cap.index != id) continue;
            const s: usize = c.ts_node_start_byte(cap.node);
            const e: usize = c.ts_node_end_byte(cap.node);
            if (e < s or e - s > 256) return null;
            const first = src.chunk(s);
            if (first.len >= e - s) return first[0 .. e - s];
            self.scratch.clearRetainingCapacity();
            var at = s;
            while (at < e) {
                const piece = src.chunk(at);
                if (piece.len == 0) return null;
                const take = @min(piece.len, e - at);
                try self.scratch.appendSlice(self.gpa, piece[0..take]);
                at += take;
            }
            return self.scratch.items;
        }
        return null;
    }
};

fn compilePreds(gpa: std.mem.Allocator, q: *c.TSQuery) ![]PatternPreds {
    const n = c.ts_query_pattern_count(q);
    const out = try gpa.alloc(PatternPreds, n);
    for (out) |*pp| pp.* = .{};
    errdefer {
        for (out) |pp| {
            for (pp.list) |p| gpa.free(p.strings);
            gpa.free(pp.list);
        }
        gpa.free(out);
    }
    for (out, 0..) |*pp, pi| {
        var list: std.ArrayListUnmanaged(Pred) = .empty;
        errdefer {
            for (list.items) |p| gpa.free(p.strings);
            list.deinit(gpa);
        }
        var count: u32 = 0;
        const steps = c.ts_query_predicates_for_pattern(q, @intCast(pi), &count);
        var i: usize = 0;
        while (i < count) {
            var j = i;
            while (j < count and steps[j].type != c.TSQueryPredicateStepTypeDone) j += 1;
            const one = steps[i..j];
            i = j + 1;
            if (one.len < 2 or one[0].type != c.TSQueryPredicateStepTypeString) continue;
            var nlen: u32 = 0;
            const opname = c.ts_query_string_value_for_id(q, one[0].value_id, &nlen)[0..nlen];
            const op = opFor(opname) orelse continue; // directives (#set!, #is-not?) change nothing here
            if (one[1].type != c.TSQueryPredicateStepTypeCapture) continue;
            var p: Pred = .{ .op = op, .capture = one[1].value_id };
            var strs: std.ArrayListUnmanaged([]const u8) = .empty;
            errdefer strs.deinit(gpa);
            for (one[2..]) |st| {
                if (st.type == c.TSQueryPredicateStepTypeCapture) {
                    p.other = st.value_id;
                } else {
                    var slen: u32 = 0;
                    const s = c.ts_query_string_value_for_id(q, st.value_id, &slen)[0..slen];
                    try strs.append(gpa, s); // owned by the query, which outlives this
                }
            }
            if (op == .match or op == .not_match) {
                if (strs.items.len == 0) {
                    strs.deinit(gpa);
                    continue;
                }
                if (pred.Pattern.compile(strs.items[0])) |re| {
                    p.re = re;
                } else |_| {
                    // can't run this test: a positive match is switched off
                    // altogether, a negative one is simply not applied
                    if (op == .match) pp.disabled = true;
                    strs.deinit(gpa);
                    continue;
                }
            }
            p.strings = try strs.toOwnedSlice(gpa);
            try list.append(gpa, p);
        }
        pp.list = try list.toOwnedSlice(gpa);
    }
    return out;
}

fn opFor(name: []const u8) ?Op {
    const eq = std.mem.eql;
    if (eq(u8, name, "eq?")) return .eq;
    if (eq(u8, name, "not-eq?")) return .not_eq;
    if (eq(u8, name, "any-of?")) return .any_of;
    if (eq(u8, name, "not-any-of?")) return .not_any_of;
    if (eq(u8, name, "match?") or eq(u8, name, "lua-match?")) return .match;
    if (eq(u8, name, "not-match?") or eq(u8, name, "not-lua-match?")) return .not_match;
    return null;
}

// ------------------------------------------------------------ callbacks

/// The text as tree-sitter reads it: the piece that starts at the byte it asks for.
fn readText(payload: ?*anyopaque, byte_index: u32, pos: c.TSPoint, bytes_read: [*c]u32) callconv(.c) [*c]const u8 {
    _ = pos;
    const src: *const Source = @ptrCast(@alignCast(payload.?));
    const piece = src.chunk(byte_index);
    bytes_read.* = @intCast(piece.len);
    return if (piece.len == 0) "" else piece.ptr;
}

const Limit = struct {
    steps_left: u32,
    halted: bool = false,
};

fn progress(state: [*c]c.TSParseState) callconv(.c) bool {
    const limit: *Limit = @ptrCast(@alignCast(state.*.payload));
    if (limit.steps_left == 0) {
        limit.halted = true;
        return true;
    }
    limit.steps_left -= 1;
    return false;
}

/// Resolves overlapping spans into non-overlapping ones, the way painting them in order would: where several cover a byte, the
/// last in `spans` wins. Adjacent pieces of the same group are joined. The result is in order of position, appended to `out`.
/// (Queries capture a node and then something more specific inside it; the editor wants what is visible, not the layers.)
pub fn flatten(gpa: std.mem.Allocator, spans: []const Span, out: *std.ArrayList(Span)) !void {
    const Event = struct { at: usize, index: usize, begin: bool };
    var events: std.ArrayList(Event) = .empty;
    defer events.deinit(gpa);
    try events.ensureTotalCapacity(gpa, spans.len * 2);
    for (spans, 0..) |sp, i| {
        events.appendAssumeCapacity(.{ .at = sp.start, .index = i, .begin = true });
        events.appendAssumeCapacity(.{ .at = sp.end, .index = i, .begin = false });
    }
    std.mem.sort(Event, events.items, {}, struct {
        fn less(_: void, x: Event, y: Event) bool {
            return x.at < y.at;
        }
    }.less);

    var active: std.ArrayList(usize) = .empty; // indices into `spans`, in no particular order
    defer active.deinit(gpa);
    var i: usize = 0;
    var from: usize = 0;
    while (i < events.items.len) {
        const at = events.items[i].at;
        if (active.items.len > 0 and at > from) {
            var top = active.items[0];
            for (active.items) |k| top = @max(top, k);
            const group = spans[top].group;
            // join with the piece before when it touches and is the same colour
            if (out.items.len > 0 and out.items[out.items.len - 1].end == from and out.items[out.items.len - 1].group == group) {
                out.items[out.items.len - 1].end = at;
            } else {
                try out.append(gpa, .{ .start = from, .end = at, .group = group });
            }
        }
        while (i < events.items.len and events.items[i].at == at) : (i += 1) {
            const e = events.items[i];
            if (e.begin) {
                try active.append(gpa, e.index);
            } else if (std.mem.indexOfScalar(usize, active.items, e.index)) |pos| {
                _ = active.swapRemove(pos);
            }
        }
        from = at;
    }
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

/// A `Source` over a slice, optionally cut into two chunks at `split`, to be sure nothing assumes one contiguous slice.
pub const Slice = struct {
    bytes: []const u8,
    split: ?usize = null,

    pub fn source(s: *const Slice) Source {
        return .{ .ctx = s, .chunkFn = chunkAt };
    }

    fn chunkAt(ctx: *const anyopaque, at: usize) []const u8 {
        const s: *const Slice = @ptrCast(@alignCast(ctx));
        if (at >= s.bytes.len) return &.{};
        if (s.split) |cut| {
            if (at < cut) return s.bytes[at..cut];
        }
        return s.bytes[at..];
    }
};

pub fn parseAll(sx: *Syntax, src: Source) void {
    // a tiny budget: the parse is cut many times and resumed
    var guard: usize = 0;
    while (sx.work(src, 8)) : (guard += 1) {
        if (guard > 1_000_000) @panic("the parse never finished");
    }
}

fn spansOf(sx: *Syntax, src: Source, len: usize) !std.ArrayList(Span) {
    var out: std.ArrayList(Span) = .empty;
    errdefer out.deinit(testing.allocator);
    try sx.highlights(src, 0, len, &out);
    return out;
}

fn hasSpan(spans: []const Span, start: usize, len: usize, g: Group) bool {
    for (spans) |s| {
        if (s.group == g and s.start == start and s.end == start + len) return true;
    }
    return false;
}

test "every grammar loads and its highlight query compiles against it" {
    for (std.enums.values(Lang)) |lang| {
        var sx = try Syntax.init(testing.allocator, lang);
        sx.deinit();
    }
}

test "zig: keywords, numbers and comments are found, in bytes" {
    const text: Slice = .{ .bytes = "const x = 42; // hi\n" };
    var sx = try Syntax.init(testing.allocator, .zig);
    defer sx.deinit();
    sx.sync(&.{}, true);
    parseAll(&sx, text.source());
    var spans = try spansOf(&sx, text.source(), text.bytes.len);
    defer spans.deinit(testing.allocator);
    try testing.expect(hasSpan(spans.items, 0, 5, .keyword)); // const
    try testing.expect(hasSpan(spans.items, 10, 2, .number)); // 42
    try testing.expect(hasSpan(spans.items, 14, 5, .comment)); // // hi
}

test "the text read in two pieces gives the same colours as in one" {
    const bytes = "pub fn main() void {\n    const s = \"a string\"; // note\n}\n";
    var one = try Syntax.init(testing.allocator, .zig);
    defer one.deinit();
    var two = try Syntax.init(testing.allocator, .zig);
    defer two.deinit();
    const whole: Slice = .{ .bytes = bytes };
    const cut: Slice = .{ .bytes = bytes, .split = 27 }; // in the middle of the string literal's line
    parseAll(&one, whole.source());
    parseAll(&two, cut.source());
    var a = try spansOf(&one, whole.source(), bytes.len);
    defer a.deinit(testing.allocator);
    var b = try spansOf(&two, cut.source(), bytes.len);
    defer b.deinit(testing.allocator);
    try testing.expect(a.items.len > 5);
    try testing.expectEqual(a.items.len, b.items.len);
    for (a.items, b.items) |x, y| try testing.expect(x.start == y.start and x.end == y.end and x.group == y.group);
}

test "an incremental edit gives the same colours as a fresh parse" {
    const before: Slice = .{ .bytes = "const a = 1;\nconst b = 2;\n" };
    var sx = try Syntax.init(testing.allocator, .zig);
    defer sx.deinit();
    sx.sync(&.{}, true);
    parseAll(&sx, before.source());

    // type "pub " before the second const
    const after: Slice = .{ .bytes = "const a = 1;\npub const b = 2;\n" };
    sx.sync(&.{.{
        .start_byte = 13,
        .old_end_byte = 13,
        .new_end_byte = 17,
        .start_row = 1,
        .start_col = 0,
        .old_end_row = 1,
        .old_end_col = 0,
        .new_end_row = 1,
        .new_end_col = 4,
    }}, false);
    parseAll(&sx, after.source());
    var inc = try spansOf(&sx, after.source(), after.bytes.len);
    defer inc.deinit(testing.allocator);

    var fresh = try Syntax.init(testing.allocator, .zig);
    defer fresh.deinit();
    parseAll(&fresh, after.source());
    var full = try spansOf(&fresh, after.source(), after.bytes.len);
    defer full.deinit(testing.allocator);

    try testing.expectEqual(full.items.len, inc.items.len);
    for (full.items, inc.items) |a, b| try testing.expect(a.start == b.start and a.end == b.end and a.group == b.group);
    try testing.expect(hasSpan(inc.items, 13, 3, .keyword)); // pub
    try testing.expect(hasSpan(inc.items, 17, 5, .keyword)); // const
}

test "json and c have colours too" {
    {
        const t: Slice = .{ .bytes = "{\"a\": [1, true, null]}" };
        var sx = try Syntax.init(testing.allocator, .json);
        defer sx.deinit();
        parseAll(&sx, t.source());
        var spans = try spansOf(&sx, t.source(), t.bytes.len);
        defer spans.deinit(testing.allocator);
        try testing.expect(spans.items.len > 0);
    }
    {
        const t: Slice = .{ .bytes = "int main(void) { return 0; } // end\n" };
        var sx = try Syntax.init(testing.allocator, .c);
        defer sx.deinit();
        parseAll(&sx, t.source());
        var spans = try spansOf(&sx, t.source(), t.bytes.len);
        defer spans.deinit(testing.allocator);
        try testing.expect(hasSpan(spans.items, 17, 6, .keyword)); // return
        try testing.expect(hasSpan(spans.items, 29, 6, .comment));
    }
}

test "overlapping spans are resolved the way painting them in order would" {
    const gpa = testing.allocator;
    // a string over bytes 0..10, then a keyword over 2..4 inside it (later, so it shows), and a comment elsewhere
    const spans = [_]Span{
        .{ .start = 0, .end = 10, .group = .string },
        .{ .start = 2, .end = 4, .group = .keyword },
        .{ .start = 12, .end = 15, .group = .comment },
    };
    var out: std.ArrayList(Span) = .empty;
    defer out.deinit(gpa);
    try flatten(gpa, &spans, &out);
    try testing.expectEqual(@as(usize, 4), out.items.len);
    try testing.expect(hasSpan(out.items, 0, 2, .string));
    try testing.expect(hasSpan(out.items, 2, 2, .keyword));
    try testing.expect(hasSpan(out.items, 4, 6, .string));
    try testing.expect(hasSpan(out.items, 12, 3, .comment));
    // touching spans of one colour are one
    out.clearRetainingCapacity();
    try flatten(gpa, &.{ .{ .start = 0, .end = 3, .group = .number }, .{ .start = 3, .end = 5, .group = .number } }, &out);
    try testing.expectEqual(@as(usize, 1), out.items.len);
    try testing.expect(hasSpan(out.items, 0, 5, .number));
    // nothing in, nothing out
    out.clearRetainingCapacity();
    try flatten(gpa, &.{}, &out);
    try testing.expectEqual(@as(usize, 0), out.items.len);
}

/// Parses `text` as `lang` and expects the first `needle` in it to be a whole span of `group`.
fn expectSpan(lang: Lang, text: []const u8, needle: []const u8, group: Group) !void {
    const slice: Slice = .{ .bytes = text };
    var sx = try Syntax.init(testing.allocator, lang);
    defer sx.deinit();
    sx.sync(&.{}, true);
    parseAll(&sx, slice.source());
    var spans = try spansOf(&sx, slice.source(), text.len);
    defer spans.deinit(testing.allocator);
    const start = std.mem.indexOf(u8, text, needle) orelse return error.NeedleNotInText;
    if (!hasSpan(spans.items, start, needle.len, group)) {
        std.debug.print("{s}: no {s} span for \"{s}\" at {d}; the spans:\n", .{ @tagName(lang), @tagName(group), needle, start });
        for (spans.items) |s| std.debug.print("  {d}..{d} {s} \"{s}\"\n", .{ s.start, s.end, @tagName(s.group), text[s.start..@min(s.end, text.len)] });
        return error.SpanNotFound;
    }
}

test "python: keywords, numbers and comments" {
    const t = "def f(x):  # hi\n    return 42\n";
    try expectSpan(.python, t, "def", .keyword);
    try expectSpan(.python, t, "return", .keyword);
    try expectSpan(.python, t, "42", .number);
    try expectSpan(.python, t, "# hi", .comment);
}

test "c#: keywords, numbers and comments" {
    const t = "class A { int x = 42; // hi\n}\n";
    try expectSpan(.c_sharp, t, "class", .keyword);
    try expectSpan(.c_sharp, t, "42", .number);
    try expectSpan(.c_sharp, t, "// hi", .comment);
}

test "sql: keywords, numbers and comments" {
    const t = "SELECT a FROM t WHERE x = 1; -- hi\n";
    try expectSpan(.sql, t, "SELECT", .keyword);
    try expectSpan(.sql, t, "1", .number);
    try expectSpan(.sql, t, "-- hi", .comment);
}

test "javascript: keywords, numbers, strings and comments" {
    const t = "function f() { return 42; } // hi\nconst s = 'a';\n";
    try expectSpan(.javascript, t, "function", .keyword);
    try expectSpan(.javascript, t, "return", .keyword);
    try expectSpan(.javascript, t, "42", .number);
    try expectSpan(.javascript, t, "// hi", .comment);
    try expectSpan(.javascript, t, "'a'", .string);
}

test "typescript: the JavaScript colours and its own keywords" {
    const t = "interface A { x: number }\nconst y: string = \"s\"; // hi\n";
    try expectSpan(.typescript, t, "interface", .keyword);
    try expectSpan(.typescript, t, "const", .keyword);
    try expectSpan(.typescript, t, "\"s\"", .string);
    try expectSpan(.typescript, t, "// hi", .comment);
}

test "tsx: the TypeScript colours in a file with JSX" {
    const t = "const a = <div>{\"s\"}</div>; // hi\n";
    try expectSpan(.tsx, t, "const", .keyword);
    try expectSpan(.tsx, t, "\"s\"", .string);
    try expectSpan(.tsx, t, "// hi", .comment);
}

test "html: comments, tags and attribute values" {
    const t = "<!-- hi -->\n<div class=\"a\">text</div>\n";
    try expectSpan(.html, t, "<!-- hi -->", .comment);
    try expectSpan(.html, t, "div", .keyword);
    try expectSpan(.html, t, "\"a\"", .string);
}

test "css: comments, properties and numbers" {
    const t = "a { margin: 10px; } /* hi */\n";
    try expectSpan(.css, t, "/* hi */", .comment);
    try expectSpan(.css, t, "margin", .property);
    try expectSpan(.css, t, "10", .number);
}

test "yaml: comments, keys, strings and numbers" {
    const t = "# hi\nkey: \"v\"\nn: 42\n";
    try expectSpan(.yaml, t, "# hi", .comment);
    try expectSpan(.yaml, t, "key", .property);
    try expectSpan(.yaml, t, "\"v\"", .string);
    try expectSpan(.yaml, t, "42", .number);
}

test "toml: comments, keys, strings and numbers" {
    const t = "# hi\n[table]\nkey = \"v\"\nn = 42\n";
    try expectSpan(.toml, t, "# hi", .comment);
    try expectSpan(.toml, t, "key", .property);
    try expectSpan(.toml, t, "\"v\"", .string);
    try expectSpan(.toml, t, "42", .number);
}

test "bash: comments, keywords and strings" {
    const t = "# hi\nif [ -f x ]; then echo \"a\"; fi\n";
    try expectSpan(.bash, t, "# hi", .comment);
    try expectSpan(.bash, t, "if", .keyword);
    try expectSpan(.bash, t, "\"a\"", .string);
}

test "markdown: headings, list markers and fences" {
    const t = "# Title\n\n- item\n\n```zig\nconst x = 1;\n```\n";
    try expectSpan(.markdown, t, "Title", .keyword);
    try expectSpan(.markdown, t, "```", .punctuation);
}

test "the languages share one parse path: a second language in the same process does not disturb the first" {
    const a = "const x = 42;\n";
    try expectSpan(.zig, a, "const", .keyword);
    try expectSpan(.python, "x = 42\n", "42", .number);
    try expectSpan(.zig, a, "42", .number);
}
