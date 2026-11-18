//! Auto-closing brackets and quotes. Typing `(`, `[`, `{`, `"`, `'` or a backtick where it makes sense also types the closing half, with the
//! caret between; typing a closer or quote that is already right after the caret steps over it; Backspace between an empty pair deletes both.
//! The policy is here (it reads the text around every caret and the syntax tree); the edit is `Buffer.typeWith` and `Buffer.deleteBackWith`.
//! The electric closer (`runtime_indent`) is the same entry for the three closers, and stays.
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
//! - typed `)`, `]`, `}`: `.step` when `next` is that byte, the text before the caret on its line is not only blanks, and `brackets.openerBefore`
//!   finds an opener for it before the caret (an unclosed one, so the closer after the caret is the one this typing would close); else what the
//!   electric closer decides (`.dedent` or plain).
//! - Backspace (`delete_back`): a caret with `prev` and `next` forming `()`, `[]`, `{}`, `""`, `''` or two backticks deletes both; anything else is
//!   the plain `delete_back`.
const std = @import("std");
const core = @import("root.zig");
const Runtime = @import("runtime.zig").Runtime;
const runtime_indent = @import("runtime_indent.zig");

/// `insert` in the current buffer, with the rules above. Stub: the electric closer's behaviour only.
pub fn typed(rt: *Runtime, text: []const u8) Runtime.Error!void {
    try runtime_indent.typed(rt, text);
}

/// `delete_back` in the current buffer, with the rule above. Stub: the plain delete.
pub fn deleteBack(rt: *Runtime) Runtime.Error!void {
    try rt.ws.run(.delete_back);
}
