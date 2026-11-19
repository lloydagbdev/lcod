//! Auto-closing brackets and quotes. Typing `(`, `[`, `{`, `"`, `'` or a backtick where it makes sense also types the closing half, with the
//! caret between; typing a closer or quote that is already right after the caret steps over it; Backspace between an empty pair deletes both.
//! The policy is here (it reads the text around every caret and the syntax tree); the edit is `Buffer.typeWith` and `Buffer.deleteBackWith`.
//! The electric closer (a closer typed on a line that is only blanks before the caret goes back to the indentation of its opener) is decided here
//! too, since a closer can also be a step. With `settings.auto_close` off, none of the pairing happens (a bracket or quote is the plain insert, and
//! Backspace deletes one byte); only the electric closer stays, since it is indentation.
//!
//! The rules, per selection (an `insert` of one byte; any other text, and a paste, are the plain insert):
//! - a selection that selects something: typed `(`, `[`, `{`, `"`, `'` or backtick is `.wrap` (it surrounds the selection, which stays selected, so
//!   typing another one wraps again); any other typed byte replaces it as always (the rules below are for carets that select nothing).
//! - `next` is the byte after the caret (none at the end of the text), `prev` the one before it. "Open after" means `next` is none, a space, a tab,
//!   a line break, or one of `) ] } , ;`.
//! - typed `(`, `[`, `{`: `.pair` when open after and the caret is not in a comment or a string (`structure.inCommentOrString` at the caret
//!   or the byte before it, when there is a tree; without a tree there is no such check); else plain.
//! - typed `"`, `'`, backtick: `.step` when `next` is the same byte (whatever the tree says); else `.pair` when open after, not in a comment or a
//!   string, `prev` is not a word byte (ASCII letter, digit, `_`, or any byte >= 0x80: so `don't` and `a'` stay single) and `prev` is not the same quote
//!   (no pair after a pair: `""` then `"` is plain); else plain.
//! - typed `'` in a Rust file (its path ends in `.rs`): plain when `prev` is `<` or `&`, where it opens a lifetime (`fn f<'a>`, `&'static str`) and a
//!   char literal cannot be meant; the other rules apply as written (`<'` then `'` still steps over, and a char literal still pairs).
//! - typed `)`, `]`, `}`: `.step` when `next` is that byte, the text before the caret on its line is not only blanks, and `brackets.openerBefore`
//!   finds an opener for it before the caret (an unclosed one, so the closer after the caret is the one this typing would close); else what the
//!   electric closer decides (`.dedent` or plain).
//! - Backspace (`delete_back`): a caret with `prev` and `next` forming `()`, `[]`, `{}`, `""`, `''` or two backticks deletes both; anything else is
//!   the plain `delete_back`.
const std = @import("std");
const core = @import("root.zig");
const Runtime = @import("runtime.zig").Runtime;
const runtime_syntax = @import("runtime_syntax.zig");
const syntax = @import("syntax");
const brackets = @import("brackets.zig");

/// How far back the text before a caret is read to find the opener of a typed closer: the bound `brackets.openerBefore` itself works within, so a
/// huge file does not copy more than that per caret.
const scan_window = brackets.scan_limit;

/// `insert` in the current buffer, with the rules above.
pub fn typed(rt: *Runtime, text: []const u8) Runtime.Error!void {
    const ch = if (text.len == 1) text[0] else {
        try rt.ws.run(.{ .insert = text });
        return;
    };
    const is_open = ch == '(' or ch == '[' or ch == '{';
    const is_quote = ch == '"' or ch == '\'' or ch == '`';
    const is_close = ch == ')' or ch == ']' or ch == '}';
    if (!is_open and !is_quote and !is_close) {
        try rt.ws.run(.{ .insert = text });
        return;
    }
    const auto_close = rt.settings.auto_close;
    const id = rt.ws.currentId();
    const rust = is_quote and isRustPath(rt.ws.pathOf(id));
    const ed = rt.ws.current();
    const tree = runtime_syntax.treeOf(rt, id, ed);
    var arena: std.heap.ArenaAllocator = .init(rt.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const sels = ed.selections();
    const acts = try a.alloc(core.TypedAction, sels.len);
    const b = ed.text();
    var any = false;
    for (sels, acts) |s, *act| {
        act.* = .plain;
        const caret = s.start();
        const next: ?u8 = if (caret < b.len()) b.byteAt(caret) else null;
        const prev: ?u8 = if (caret > 0) b.byteAt(caret - 1) else null;
        const quoted = if (tree) |t|
            syntax.structure.inCommentOrString(t.sx, caret) or
                (caret > 0 and syntax.structure.inCommentOrString(t.sx, caret - 1))
        else
            false;
        if (is_open) {
            if (auto_close) {
                if (!s.isEmpty()) {
                    act.* = .{ .wrap = closerOf(ch).? };
                } else if (openAfter(next) and !quoted) {
                    act.* = .{ .pair = closerOf(ch).? };
                }
            }
        } else if (is_quote) {
            if (auto_close) {
                if (!s.isEmpty()) {
                    act.* = .{ .wrap = ch };
                } else if (next != null and next.? == ch) {
                    act.* = .step;
                } else if (ch == '\'' and rust and isLifetimePrefix(prev)) {
                    // a lifetime, not a char literal: the plain insert
                } else if (openAfter(next) and !quoted and !isWordByte(prev) and prev != ch) {
                    act.* = .{ .pair = ch };
                }
            }
        } else if (s.isEmpty()) { // a closer
            if (auto_close and next != null and next.? == ch and textBeforeCaret(b, caret) and
                try openerBeforeCaret(rt, b, caret, ch) != null)
            {
                act.* = .step;
            } else if (try electricDedent(rt, a, b, tree, caret, ch)) |base| {
                // the electric closer stays even with auto-close off: it is indentation, not a pair
                act.* = .{ .dedent = base };
            }
        }
        switch (act.*) {
            .plain => {},
            else => any = true,
        }
    }
    if (!any) {
        try rt.ws.run(.{ .insert = text });
        return;
    }
    try ed.typeWith(text, acts);
}

/// `delete_back` in the current buffer, with the rule above.
pub fn deleteBack(rt: *Runtime) Runtime.Error!void {
    if (!rt.settings.auto_close) {
        try rt.ws.run(.delete_back);
        return;
    }
    const ed = rt.ws.current();
    const b = ed.text();
    const sels = ed.selections();
    const pairs = try rt.gpa.alloc(bool, sels.len);
    defer rt.gpa.free(pairs);
    var any = false;
    for (sels, pairs) |s, *pair| {
        pair.* = false;
        if (!s.isEmpty()) continue;
        const caret = s.start();
        if (caret == 0 or caret >= b.len()) continue;
        if (!isPair(b.byteAt(caret - 1), b.byteAt(caret))) continue;
        pair.* = true;
        any = true;
    }
    if (!any) {
        try rt.ws.run(.delete_back);
        return;
    }
    try ed.deleteBackWith(pairs);
}

/// The closing byte of an opening bracket, or null when `open` is not one.
fn closerOf(open: u8) ?u8 {
    return switch (open) {
        '(' => ')',
        '[' => ']',
        '{' => '}',
        else => null,
    };
}

/// Whether the byte after a caret leaves room for a pair: none (the end of the text), a space, a tab, a line break, or a closer or a separator.
fn openAfter(next: ?u8) bool {
    const c = next orelse return true;
    return switch (c) {
        ' ', '\t', '\n', '\r', ')', ']', '}', ',', ';' => true,
        else => false,
    };
}

/// Whether a byte is part of a word, so a quote typed after it is not the start of one: an ASCII letter or digit, `_`, or any byte of a non-ASCII
/// character (`0x80` and up, so `don't` and `é'` stay as typed).
fn isWordByte(byte: ?u8) bool {
    const c = byte orelse return false;
    return std.ascii.isAlphanumeric(c) or c == '_' or c >= 0x80;
}

/// Whether a buffer's file is Rust by its extension (as `Runtime.commentPrefixFor` reads a name), where a single quote can open a lifetime.
fn isRustPath(path: ?[]const u8) bool {
    const p = path orelse return false;
    const ext = std.fs.path.extension(std.fs.path.basename(p));
    return std.ascii.eqlIgnoreCase(ext, ".rs");
}

/// Whether a byte before a typed `'` in Rust starts a lifetime: `<` (`fn f<'a>`) or `&` (`&'static str`).
fn isLifetimePrefix(prev: ?u8) bool {
    const c = prev orelse return false;
    return c == '<' or c == '&';
}

/// Whether the line the caret is on has anything but spaces and tabs before it.
fn textBeforeCaret(b: anytype, caret: usize) bool {
    const line = b.lineOf(caret);
    const ls = b.lineStart(line);
    const lt = b.line(line);
    var k: usize = 0;
    while (k < caret - ls and (lt[k] == ' ' or lt[k] == '\t')) k += 1;
    return k < caret - ls;
}

/// The two halves of an auto-closed pair, back to back.
fn isPair(prev: u8, next: u8) bool {
    return switch (prev) {
        '(' => next == ')',
        '[' => next == ']',
        '{' => next == '}',
        '"' => next == '"',
        '\'' => next == '\'',
        '`' => next == '`',
        else => false,
    };
}

/// Where the opener that the closer at `caret` would close is, reading at most `scan_window` bytes of the text before the caret (as `runtime_pairs`
/// reads a window, since the storage may not give one slice); null when nothing is open.
fn openerBeforeCaret(rt: *Runtime, b: anytype, caret: usize, closer: u8) Runtime.Error!?usize {
    const from = if (caret <= scan_window) 0 else caret - scan_window;
    var window: std.ArrayList(u8) = .empty;
    defer window.deinit(rt.gpa);
    try window.ensureTotalCapacity(rt.gpa, caret - from);
    var parts = b.chunks(from, caret);
    while (parts.next()) |part| window.appendSliceAssumeCapacity(part);
    return brackets.openerBefore(window.items, caret - from, closer);
}

/// The electric closer for one selection: a closer typed on a line that is only blanks before the caret goes back, with the caret, to the
/// indentation of the line where its opener is (`brackets.openerBefore`, a scan of the text, because while one types the closer the bracket is usually
/// not closed yet and the tree has no pair for it). Null when there is no tree, the caret is in a comment or a string, or the line has text before
/// the caret: the plain insert. The base is allocated in `a`.
fn electricDedent(
    rt: *Runtime,
    a: std.mem.Allocator,
    b: anytype,
    tree: ?runtime_syntax.Tree,
    caret: usize,
    closer: u8,
) Runtime.Error!?[]const u8 {
    const t = tree orelse return null;
    const line = b.lineOf(caret);
    const ls = b.lineStart(line);
    const lt = b.line(line);
    const off = caret - ls;
    var k: usize = 0;
    while (k < off and (lt[k] == ' ' or lt[k] == '\t')) k += 1;
    if (k != off) return null; // text before the caret: the closer stays where it is
    if (syntax.structure.inCommentOrString(t.sx, caret)) return null;
    if (caret > 0 and syntax.structure.inCommentOrString(t.sx, caret - 1)) return null;
    const open = try openerBeforeCaret(rt, b, caret, closer) orelse return null;
    const olt = b.line(b.lineOf(open));
    var n: usize = 0;
    while (n < olt.len and (olt[n] == ' ' or olt[n] == '\t')) n += 1;
    return try a.dupe(u8, olt[0..n]);
}
