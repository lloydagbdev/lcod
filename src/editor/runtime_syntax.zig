//! Syntax highlighting: the parser of every buffer whose file has a language, kept up to date from the buffer's change log and
//! turned into `syntax` decorations once a tree is done. This holds that concern's state (`Runtime.syn`) and its functions;
//! `runtime.zig` keeps an alias for each one it still calls, and its comments and tests.
const std = @import("std");
const core = @import("root.zig");
const Runtime = @import("runtime.zig").Runtime;
const syntax = @import("syntax");

/// The parser of one buffer, and how far into the buffer's change log it has been told.
const SyntaxEntry = struct {
    id: core.BufferId,
    lang: syntax.Lang,
    sx: syntax.Syntax,
    /// The change-log sequence number the parser is up to date with; null until it has seen the buffer.
    seq: ?u64,
    /// The tree generation whose colours were last set.
    gen: u64 = 0,
    too_big: bool = false,
};

/// The syntax highlighting of the buffers whose file has a language: one parser each, kept up to date from the buffer's
/// change log. Off when `enabled` is false (a host or a test that does not want it).
pub const State = struct {
    entries: std.ArrayList(SyntaxEntry) = .empty,
    enabled: bool = true,
    /// A parse was left unfinished: call `poll` again soon (see `Runtime.busy`).
    busy: bool = false,
    /// How many times a `Syntax` was created (or tried: `init` can fail). A language whose parser or query cannot load is tried once, not on every round.
    init_attempts: usize = 0,
    /// The languages whose parser could not be made this session: a grammar or query that does not load is a fact of the build, not of the
    /// file, so it is never cleared and the language is not tried again (an out-of-memory failure is not remembered).
    failed: std.EnumSet(syntax.Lang) = .empty,
    /// A test seam: while set to a language, making a parser for it fails as a broken query would (`error.BadQuery`), and counts as an attempt.
    fail_init: ?syntax.Lang = null,

    pub fn deinit(self: *State, gpa: std.mem.Allocator) void {
        for (self.entries.items) |*e| e.sx.deinit();
        self.entries.deinit(gpa);
    }
};

/// The text from byte `at` as one piece, for the parser (whatever the storage keeps it in).
fn chunkOf(ctx: *const anyopaque, at: usize) []const u8 {
    const ed: *const core.Buffer = @ptrCast(@alignCast(ctx));
    const text = ed.text();
    if (at >= text.len()) return &.{};
    var parts = text.chunks(at, text.len());
    return parts.next() orelse &.{};
}

/// How much of a buffer's start is looked at for a `#!` line. A shebang is short (`#!/usr/bin/env python3` is 24 bytes, and no real
/// interpreter name comes near this), and the limit keeps a file whose first line is 200 kB, or has no newline at all, from being scanned
/// on every service round.
const shebang_bytes = 256;

/// The first line of a buffer, as far as `syntax.langFor` needs it: at most `shebang_bytes` from its start, without the line ending. The text
/// is read in chunks; a line that crosses one is copied into `buf` (a stack buffer the caller owns), so nothing is allocated. The returned
/// slice is borrowed from the text or from `buf`, and is valid until the text is changed or `buf` goes out of scope.
fn firstLine(ed: *const core.Buffer, buf: *[shebang_bytes]u8) []const u8 {
    const text = ed.text();
    const end = @min(text.len(), shebang_bytes);
    if (end == 0) return &.{};
    var parts = text.chunks(0, end);
    const first = parts.next() orelse return &.{};
    const line_end = std.mem.indexOfAny(u8, first, "\r\n");
    // the first chunk holds the line's end, or all that is looked at: it is the first line as it is
    if (first.len == end or line_end != null) return first[0 .. line_end orelse first.len];
    // the line (or the limit) goes on in the next chunk: copy the part that is looked at
    var n: usize = 0;
    var it = text.chunks(0, end);
    while (it.next()) |part| {
        for (part) |b| {
            if (b == '\r' or b == '\n') return buf[0..n];
            buf[n] = b;
            n += 1;
            if (n == buf.len) return buf[0..n];
        }
    }
    return buf[0..n];
}

/// The language of a buffer, by its path and, when the name has no extension, its `#!` line (`syntax.langFor`).
pub fn langOf(path: []const u8, ed: *const core.Buffer) ?syntax.Lang {
    var buf: [shebang_bytes]u8 = undefined;
    return syntax.langFor(path, firstLine(ed, &buf));
}

/// A colour group of the grammar's queries, as one of the few classes a theme knows.
fn classOf(group: syntax.Group) core.SyntaxClass {
    return switch (group) {
        .comment => .comment,
        .string => .string,
        .number, .constant => .number,
        .keyword => .keyword,
        .function => .function,
        .type => .type,
        .property => .variable,
        .operator => .operator,
        .punctuation => .punctuation,
    };
}

/// The steps of parsing a buffer gets per call before it yields: a slice small enough to keep typing smooth, so a big file
/// is coloured over several calls.
const syntax_budget = 60_000;

/// Keeps the highlighting of every buffer that has a language up to date: tells its parser what changed (from the buffer's
/// change log), parses a slice, and when a tree is done sets the colours as `syntax` decorations.
pub fn serviceSyntax(rt: *Runtime) Runtime.Error!void {
    rt.syn.busy = false;
    if (!rt.syn.enabled) return;
    // parsers whose buffer is gone, or no longer has that language (it was saved under another name), go
    var k = rt.syn.entries.items.len;
    while (k > 0) {
        k -= 1;
        const e = &rt.syn.entries.items[k];
        const keep = if (rt.ws.bufferOf(e.id)) |ed| blk: {
            const path = rt.ws.pathOf(e.id) orelse break :blk false;
            break :blk langOf(path, ed) == e.lang;
        } else false;
        if (keep) continue;
        if (rt.ws.bufferOf(e.id)) |ed| ed.setDecorations(.syntax, &.{}) catch {};
        e.sx.deinit();
        _ = rt.syn.entries.orderedRemove(k);
    }
    var i: usize = 0;
    while (i < rt.ws.count()) : (i += 1) {
        const id = rt.ws.idAt(i);
        const path = rt.ws.pathAtIndex(i) orelse continue;
        const ed = rt.ws.bufferOf(id) orelse continue;
        const lang = langOf(path, ed) orelse continue;
        try syntaxFor(rt, id, lang, ed);
    }
}

fn syntaxFor(rt: *Runtime, id: core.BufferId, lang: syntax.Lang, ed: *core.Buffer) Runtime.Error!void {
    var entry: *SyntaxEntry = undefined;
    for (rt.syn.entries.items) |*e| {
        if (e.id == id) {
            entry = e;
            break;
        }
    } else {
        if (rt.syn.failed.contains(lang)) return; // the language's parser could not be made earlier this session
        rt.syn.init_attempts += 1;
        const made: ?syntax.Syntax = if (rt.syn.fail_init == lang) null else syntax.Syntax.init(rt.gpa, lang) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => null, // a grammar that does not load: the buffer stays plain
        };
        const sx = made orelse {
            rt.syn.failed.insert(lang); // tried once; the cause is the build, not this file
            return;
        };
        try rt.syn.entries.append(rt.gpa, .{ .id = id, .lang = lang, .sx = sx, .seq = null });
        entry = &rt.syn.entries.items[rt.syn.entries.items.len - 1];
    }
    if (ed.text().len() > syntax.max_bytes) {
        // too big to colour: whatever was is gone
        if (!entry.too_big) {
            entry.too_big = true;
            entry.sx.dropTree();
            try ed.setDecorations(.syntax, &.{});
        }
        return;
    }
    entry.too_big = false;

    const src: syntax.Source = .{ .ctx = ed, .chunkFn = chunkOf };
    // tell the parser what changed since it last looked
    const now = ed.changeSeq();
    if (entry.seq == null) {
        entry.sx.sync(&.{}, true);
    } else if (entry.seq.? != now) {
        if (ed.changesSince(entry.seq.?)) |changes| {
            const edits = try rt.gpa.alloc(syntax.Edit, changes.len);
            defer rt.gpa.free(edits);
            for (changes, edits) |c, *e| e.* = .{
                .start_byte = c.start,
                .old_end_byte = c.old_end,
                .new_end_byte = c.new_end,
                .start_row = c.start_pt.row,
                .start_col = c.start_pt.col,
                .old_end_row = c.old_end_pt.row,
                .old_end_col = c.old_end_pt.col,
                .new_end_row = c.new_end_pt.row,
                .new_end_col = c.new_end_pt.col,
            };
            entry.sx.sync(edits, false);
        } else {
            entry.sx.sync(&.{}, true); // the log does not reach back that far, or the text was loaded again
        }
    }
    entry.seq = now;

    if (entry.sx.work(src, syntax_budget)) rt.syn.busy = true;
    if (entry.gen == entry.sx.gen) return; // no new tree: the colours are the ones moved through the edits
    entry.gen = entry.sx.gen;
    try publishSyntax(rt, entry, src, ed);
}

fn publishSyntax(rt: *Runtime, entry: *SyntaxEntry, src: syntax.Source, ed: *core.Buffer) Runtime.Error!void {
    var spans: std.ArrayList(syntax.Span) = .empty;
    defer spans.deinit(rt.gpa);
    try entry.sx.highlights(src, 0, ed.text().len(), &spans);
    var flat: std.ArrayList(syntax.Span) = .empty;
    defer flat.deinit(rt.gpa);
    try syntax.flatten(rt.gpa, spans.items, &flat);
    const decos = try rt.gpa.alloc(core.Decoration, flat.items.len);
    defer rt.gpa.free(decos);
    for (flat.items, decos) |sp, *d| d.* = .{ .start = sp.start, .end = sp.end, .kind = .syntax, .class = classOf(sp.group) };
    try ed.setDecorations(.syntax, decos);
    rt.redraw = true;
}

/// What a buffer's tree-sitter parser can be asked: the parser, and a `Source` over the buffer's text. Null when the buffer has no parser, no tree yet, or
/// is too big for one: the callers then read the text instead. While a parse is unfinished the tree is the previous one, moved through the edits.
pub const Tree = struct {
    sx: *const syntax.Syntax,
    src: syntax.Source,
    /// The tree's generation (`Syntax.gen`): a caller that remembers it can tell a new tree from the one it saw.
    gen: u64,
};

pub fn treeOf(rt: *const Runtime, id: core.BufferId, ed: *const core.Buffer) ?Tree {
    for (rt.syn.entries.items) |*e| {
        if (e.id != id) continue;
        if (e.too_big or e.sx.tree == null) return null;
        return .{ .sx = &e.sx, .src = .{ .ctx = ed, .chunkFn = chunkOf }, .gen = e.sx.gen };
    }
    return null;
}
