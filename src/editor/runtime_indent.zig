//! The indentation of the line Enter starts, from the syntax tree. The text rule (`Buffer.newlineWith` without hints: the line's own
//! indentation, one more after an opening bracket) is right in tidy code and wrong after a statement that continues over several lines, or when the
//! bracket before the caret is in a comment. With a tree the runtime says better per caret (`core.IndentHint`) and the buffer still does the one edit.
const std = @import("std");
const core = @import("root.zig");
const Runtime = @import("runtime.zig").Runtime;
const runtime_syntax = @import("runtime_syntax.zig");
const syntax = @import("syntax");
const brackets = @import("brackets.zig");

/// `newline` in the current buffer. With a tree, a hint for every selection:
/// - in a comment or a string (`structure.inCommentOrString` for the byte at the caret or the byte before it, so the end of a line comment counts): `.keep`, the line's own indentation and no more;
/// - inside a bracket pair (`structure.containerAt`: `()`, `[]`, `{}`): `.inside` with `base`, the leading blanks of the line where that pair opens;
/// - anywhere else (the top level): `.top`, no indentation.
/// Without a tree, no hints: the text rule.
pub fn newline(rt: *Runtime) Runtime.Error!void {
    const id = rt.ws.currentId();
    const ed = rt.ws.current();
    const tree = runtime_syntax.treeOf(rt, id, ed) orelse {
        try rt.ws.run(.newline);
        return;
    };
    var arena: std.heap.ArenaAllocator = .init(rt.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const sels = ed.selections();
    const hints = try a.alloc(core.IndentHint, sels.len);
    const text = ed.text();
    for (sels, hints) |s, *hint| {
        const caret = s.start();
        if (syntax.structure.inCommentOrString(tree.sx, caret) or
            (caret > 0 and syntax.structure.inCommentOrString(tree.sx, caret - 1)))
        {
            hint.* = .keep;
            continue;
        }
        if (syntax.structure.containerAt(tree.sx, tree.src, caret)) |pair| {
            const lt = text.line(text.lineOf(pair.open.start));
            var n: usize = 0;
            while (n < lt.len and (lt[n] == ' ' or lt[n] == '\t')) n += 1;
            hint.* = .{ .inside = try a.dupe(u8, lt[0..n]) };
            continue;
        }
        hint.* = .top;
    }
    try ed.newlineWith(hints);
}

/// `insert` of typed text in the current buffer. Typing a single `)`, `]` or `}` on a line that is only blanks before the caret (the electric
/// closer) puts the closer at the indentation of the line where its bracket opens, instead of where the caret was: per selection, when there is a
/// tree for the buffer, the caret is not in a comment or a string (`structure.inCommentOrString` at the caret or the byte before it), the selection
/// selects nothing and `brackets.openerBefore` finds the opener (a scan of the text, because while one types the closer the bracket is usually not
/// closed yet and the tree has no pair for it), `base` is the leading spaces and tabs of the line of that opener. Then one call to
/// `Buffer.insertWith`. In every other case (no tree, other text, a longer text) it is the plain `rt.ws.run(.{ .insert = typed })`.
/// Paste is not an insert: it never comes here.
pub fn typed(rt: *Runtime, text: []const u8) Runtime.Error!void {
    if (text.len != 1 or (text[0] != ')' and text[0] != ']' and text[0] != '}')) {
        try rt.ws.run(.{ .insert = text });
        return;
    }
    const id = rt.ws.currentId();
    const ed = rt.ws.current();
    const tree = runtime_syntax.treeOf(rt, id, ed) orelse {
        try rt.ws.run(.{ .insert = text });
        return;
    };
    var arena: std.heap.ArenaAllocator = .init(rt.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const sels = ed.selections();
    const dedents = try a.alloc(?[]const u8, sels.len);
    const b = ed.text();
    var any = false;
    for (sels, dedents) |s, *dedent| {
        dedent.* = null;
        if (!s.isEmpty()) continue;
        const caret = s.start();
        const line = b.lineOf(caret);
        const ls = b.lineStart(line);
        const lt = b.line(line);
        var k: usize = 0;
        while (k < caret - ls and (lt[k] == ' ' or lt[k] == '\t')) k += 1;
        if (k != caret - ls) continue; // text before the caret: the closer stays where it is
        if (syntax.structure.inCommentOrString(tree.sx, caret)) continue;
        if (caret > 0 and syntax.structure.inCommentOrString(tree.sx, caret - 1)) continue;
        // A window of the text before the caret, at most `brackets.scan_limit` bytes, copied as `runtime_pairs` copies one.
        const from = if (caret <= brackets.scan_limit) 0 else caret - brackets.scan_limit;
        const to = caret;
        var window: std.ArrayList(u8) = .empty;
        defer window.deinit(rt.gpa);
        try window.ensureTotalCapacity(rt.gpa, to - from);
        var parts = b.chunks(from, to);
        while (parts.next()) |part| window.appendSliceAssumeCapacity(part);
        const open = brackets.openerBefore(window.items, caret - from, text[0]) orelse continue;
        const olt = b.line(b.lineOf(from + open));
        var n: usize = 0;
        while (n < olt.len and (olt[n] == ' ' or olt[n] == '\t')) n += 1;
        dedent.* = try a.dupe(u8, olt[0..n]);
        any = true;
    }
    if (!any) {
        try rt.ws.run(.{ .insert = text });
        return;
    }
    try ed.insertWith(text, dedents);
}
