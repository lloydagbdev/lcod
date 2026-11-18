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

/// A pair found next to a caret: the byte offsets of the opener and the closer, and which of the two the caret is next to.
pub const Hit = struct {
    open: usize,
    close: usize,
    /// The delimiter the caret is next to: the opener or the closer.
    used: enum { opener, closer },
};

/// The pair the caret at byte `caret` of `ed` is next to, from the tree when the buffer has one and from the text when not. With a tree, a
/// delimiter the tree does not pair (inside a string or a comment, part of an operator) has no partner and the text is not consulted.
pub fn hitAt(rt: *const Runtime, id: core.BufferId, ed: *const core.Buffer, caret: usize) ?Hit {
    _ = rt;
    _ = id;
    _ = ed;
    _ = caret;
    @panic("TODO");
}

/// Sets the `pair` decorations of the current buffer from the primary caret: the two delimiter bytes when the caret is next to a pair, none
/// otherwise. Cheap when nothing moved since the last call. Called after every command and after a file is opened.
pub fn updateMarks(rt: *Runtime) Runtime.Error!void {
    _ = rt;
    // TODO: see the tests in runtime_structure_test.zig
}

/// `goto_pair`: every selection whose caret (its head) is next to a pair becomes a caret at the partner, on the same side of it: a caret just
/// outside the opener (`|(`) goes just outside the closer (`)|`), one just inside (`(|`) goes just inside (`|)`), and the same from the closer.
/// Carets with no pair stay where they are.
pub fn gotoPair(rt: *Runtime) Runtime.Error!void {
    _ = rt;
    @panic("TODO");
}

/// `select_pair`: every selection whose caret is next to a pair selects from the opener to the closer, delimiters included (anchor at the
/// opener, head after the closer). Others stay.
pub fn selectPair(rt: *Runtime) Runtime.Error!void {
    _ = rt;
    @panic("TODO");
}

/// Whether `goto_pair` and `select_pair` would do something: the primary caret is next to a pair.
pub fn available(rt: *const Runtime) bool {
    _ = rt;
    return false; // TODO
}
