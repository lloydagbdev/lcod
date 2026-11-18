//! Bracket and quote pairs: what the caret is next to and where its partner is. The syntax tree answers when the buffer has one
//! (`syntax.structure.pairAt`: a bracket inside a string or a comment is not a bracket, `a < b` has no pair); otherwise the text is read
//! (`brackets.zig`), which is also what answers over the parser's size limit and before the first parse is done. Three things use it: the
//! `pair` marks the snapshot carries for the primary caret (the host draws them), and the commands `goto_pair` and `select_pair`.
//!
//! Which delimiter "the caret is next to": the byte at the caret is tried first, then the byte before it, as in `brackets.find`.
const std = @import("std");
const core = @import("root.zig");
const Runtime = @import("runtime.zig").Runtime;
const runtime_syntax = @import("runtime_syntax.zig");
const syntax = @import("syntax");
const brackets = @import("brackets.zig");

/// What was last marked, so a frame in which nothing moved does no work: the buffer, its change number, the caret, and whether the tree had
/// changed (`gen`).
pub const State = struct {
    last: ?struct { id: core.BufferId, seq: u64, caret: usize, gen: u64 } = null,
};

/// The delimiter the caret is next to in a `Hit`.
pub const Side = enum { opener, closer };

/// A pair found next to a caret: the byte offsets of the opener and the closer, and which of the two the caret is next to.
pub const Hit = struct {
    open: usize,
    close: usize,
    /// The delimiter the caret is next to: the opener or the closer.
    used: Side,
};

/// The bytes that can be a delimiter. The cheap check before any work: a caret next to none of these has no marks, whatever the
/// tree or the text scan would say.
const delimiters = "()[]{}<>\"'`";

fn isDelimiterByte(b: u8) bool {
    return std.mem.indexOfScalar(u8, delimiters, b) != null;
}

/// Whether the byte at `at` of `ed` is one of the delimiters (false past the end).
fn delimiterAt(ed: *const core.Buffer, at: usize) bool {
    const text = ed.text();
    if (at >= text.len()) return false;
    return isDelimiterByte(text.byteAt(at));
}

/// The hit a tree pair gives, asked from the byte `at` (the opener's or the closer's start).
fn hitOf(at: usize, p: syntax.structure.Pair) Hit {
    return .{
        .open = p.open.start,
        .close = p.close.start,
        .used = if (at == p.open.start) .opener else .closer,
    };
}

/// The pair the caret at byte `caret` of `ed` is next to, from the tree when the buffer has one and from the text when not. With a tree, a
/// delimiter the tree does not pair (inside a string or a comment, part of an operator) has no partner and the text is not consulted.
pub fn hitAt(rt: *const Runtime, id: core.BufferId, ed: *const core.Buffer, caret: usize) ?Hit {
    if (runtime_syntax.treeOf(rt, id, ed)) |tree| {
        // The byte at the caret first, then the one before it, as `brackets.find` does.
        if (syntax.structure.pairAt(tree.sx, tree.src, caret)) |p| return hitOf(caret, p);
        if (caret > 0) {
            if (syntax.structure.pairAt(tree.sx, tree.src, caret - 1)) |p| return hitOf(caret - 1, p);
        }
        return null;
    }

    const text = ed.text();
    const n = text.len();
    if (caret > n) return null;

    // A window around the caret, at most `brackets.scan_limit` bytes each side, starting at the beginning of the caret's line when
    // that is near enough so a quote's parity is counted the way `brackets.find` counts it.
    const line_start = text.lineStart(text.lineOf(caret));
    const from = if (caret - line_start <= brackets.scan_limit) line_start else caret - brackets.scan_limit;
    const to = @min(n, caret + brackets.scan_limit + 1);
    const len = to - from;

    var window: std.ArrayList(u8) = .empty;
    defer window.deinit(rt.gpa);
    window.ensureTotalCapacity(rt.gpa, len) catch return null;
    var parts = text.chunks(from, to);
    while (parts.next()) |part| window.appendSliceAssumeCapacity(part);

    const m = brackets.find(window.items, caret - from) orelse return null;
    const local = caret - from;
    // The first byte that is a boundary of the pair is the one the caret is next to.
    const used: Side = if (m.open == local)
        .opener
    else if (m.close == local)
        .closer
    else if (local > 0 and m.open == local - 1)
        .opener
    else
        .closer;
    return .{
        .open = from + m.open,
        .close = from + m.close,
        .used = used,
    };
}

/// Whether the two `pair` decorations already say exactly what `hit` says.
fn marksAre(ed: *const core.Buffer, hit: Hit) bool {
    const items = ed.decos.get(.pair).items;
    if (items.len != 2) return false;
    return items[0].start == hit.open and items[0].end == hit.open + 1 and items[0].kind == .pair and
        items[1].start == hit.close and items[1].end == hit.close + 1 and items[1].kind == .pair;
}

/// Drops the `pair` decorations when there are any, and asks for a redraw only for that.
fn clearMarks(rt: *Runtime, ed: *core.Buffer) Runtime.Error!void {
    if (ed.decos.get(.pair).items.len == 0) return;
    try ed.setDecorations(.pair, &.{});
    rt.redraw = true;
}

/// Sets the `pair` decorations of the current buffer from the primary caret: the two delimiter bytes when the caret is next to a pair, none
/// otherwise. Cheap when nothing moved since the last call. Called after every command and after a file is opened.
pub fn updateMarks(rt: *Runtime) Runtime.Error!void {
    const id = rt.ws.currentId();
    const ed = rt.ws.current();
    const caret = ed.sels.items[ed.primary].head;

    // The cheap exit, before the tree or the text window: neither byte next to the caret is a delimiter.
    if (!delimiterAt(ed, caret) and !(caret > 0 and delimiterAt(ed, caret - 1))) {
        rt.pairs.last = null; // the marks are about to be empty: the cache must not say otherwise later
        return clearMarks(rt, ed);
    }

    const gen: u64 = if (runtime_syntax.treeOf(rt, id, ed)) |tree| tree.gen else 0;
    if (rt.pairs.last) |last| {
        if (last.id == id and last.seq == ed.changeSeq() and last.caret == caret and last.gen == gen) return;
    }

    if (hitAt(rt, id, ed, caret)) |hit| {
        if (!marksAre(ed, hit)) {
            const items = [_]core.Decoration{
                .{ .start = hit.open, .end = hit.open + 1, .kind = .pair },
                .{ .start = hit.close, .end = hit.close + 1, .kind = .pair },
            };
            try ed.setDecorations(.pair, &items);
            rt.redraw = true;
        }
    } else {
        try clearMarks(rt, ed);
    }
    rt.pairs.last = .{ .id = id, .seq = ed.changeSeq(), .caret = caret, .gen = gen };
}

/// Where the caret on the `side` of a pair goes: the same side of the other delimiter.
fn partnerOf(hit: Hit, caret: usize) ?usize {
    // A caret outside the opener (`|(`) goes outside the closer (`)|`); one inside (`(|`) goes inside (`|)`), and
    // the same from the closer.
    if (caret == hit.open) return hit.close + 1;
    if (caret == hit.open + 1) return hit.close;
    if (caret == hit.close + 1) return hit.open;
    if (caret == hit.close) return hit.open + 1;
    return null;
}

/// `goto_pair`: every selection whose caret (its head) is next to a pair becomes a caret at the partner, on the same side of it: a caret just
/// outside the opener (`|(`) goes just outside the closer (`)|`), one just inside (`(|`) goes just inside (`|)`), and the same from the closer.
/// Carets with no pair stay where they are.
pub fn gotoPair(rt: *Runtime) Runtime.Error!void {
    const id = rt.ws.currentId();
    const ed = rt.ws.current();
    const sels = ed.selections();
    var list: std.ArrayList(core.Selection) = .empty;
    defer list.deinit(rt.gpa);
    try list.ensureTotalCapacity(rt.gpa, sels.len);
    for (sels) |s| {
        var out = s;
        if (hitAt(rt, id, ed, s.head)) |hit| {
            if (partnerOf(hit, s.head)) |at| out = .{ .anchor = at, .head = at };
        }
        list.appendAssumeCapacity(out);
    }
    try ed.setSelections(list.items, ed.primary);
}

/// `select_pair`: every selection whose caret is next to a pair selects from the opener to the closer, delimiters included (anchor at the
/// opener, head after the closer). Others stay.
pub fn selectPair(rt: *Runtime) Runtime.Error!void {
    const id = rt.ws.currentId();
    const ed = rt.ws.current();
    const sels = ed.selections();
    var list: std.ArrayList(core.Selection) = .empty;
    defer list.deinit(rt.gpa);
    try list.ensureTotalCapacity(rt.gpa, sels.len);
    for (sels) |s| {
        var out = s;
        if (hitAt(rt, id, ed, s.head)) |hit| out = .{ .anchor = hit.open, .head = hit.close + 1 };
        list.appendAssumeCapacity(out);
    }
    try ed.setSelections(list.items, ed.primary);
}

/// Whether `goto_pair` and `select_pair` would do something: the primary caret is next to a pair.
pub fn available(rt: *const Runtime) bool {
    const id = rt.ws.currentId();
    const ed = rt.ws.current();
    const caret = ed.sels.items[ed.primary].head;
    return hitAt(rt, id, ed, caret) != null;
}
