//! Decorations: what services say about ranges of text, as data. Tree-sitter says what is a keyword, the language server
//! says where the errors are, search says where the matches are; the editor holds those ranges per owner and the
//! snapshot hands them to the hosts row by row, so a host draws them with no knowledge of where they came from. A host
//! maps a `Kind` (and for syntax a `Class`) to its own colors and underlines: the theme is the host's.
//!
//! In the buffer the ranges are in bytes from the start of the text; in a snapshot row they are in bytes from the start of
//! the row's line, clipped to it.
//!
//! When the text changes, the decorations are moved through the edit (a range after it shifts, one that spans it stretches or
//! shrinks, one that was replaced away is dropped), so highlighting and diagnostics stay on what they covered while the
//! service that set them catches up. The service finds out what changed from the buffer's change log (`Buffer.changesSince`)
//! and sets them again. Loading new text clears them.
const std = @import("std");

/// Who set a group of decorations. Setting a group replaces what that owner set before.
pub const Owner = enum { syntax, diagnostics, search, debug, pair, mark, proposal };

pub const Kind = enum {
    /// Coloring from the grammar: see `Class`.
    syntax,
    diagnostic_error,
    diagnostic_warning,
    diagnostic_info,
    diagnostic_hint,
    /// The two delimiters of the bracket pair or the quote pair the caret is next to (one byte each): see `runtime_pairs.zig`.
    pair,
    /// A search match, and the one the user is on.
    match,
    match_current,
    /// Debugging: a breakpoint on a line, and the line the program is stopped at. Line marks, not text: each covers the first byte of its
    /// line (so it moves with the line as the text changes) and the snapshot turns them into flags on the row (`Row.breakpoint`,
    /// `Row.execution`) instead of putting them in `Row.decorations`.
    breakpoint,
    execution,
    /// A user's mark on a line (`runtime_marks.zig`): the same kind of line mark as a breakpoint, but its own owner (`mark`), so a
    /// breakpoint and a mark on one line are two things. Like them it covers the first byte of its line and the snapshot turns it
    /// into `Row.user_mark` instead of putting it in `Row.decorations`.
    user_mark,
    /// A range a proposal from a peer wants to replace (`Runtime.setAnchors`): it follows the text as it is edited and is not drawn yet, so it never
    /// reaches a row (`Buffer.decorationsBetween` leaves it out). `Decoration.id` says which proposal edit it is for; the listener keeps that list.
    proposal,
};

/// What a `.syntax` decoration says a range is. A fixed small set the themes know; a grammar maps its captures onto it.
pub const Class = enum(u8) {
    plain,
    keyword,
    string,
    number,
    comment,
    function,
    type,
    variable,
    operator,
    punctuation,
};

pub const Decoration = struct {
    start: usize,
    end: usize,
    kind: Kind,
    /// Only for `.syntax`.
    class: Class = .plain,
    /// Which of its owner's messages this is about (a diagnostic's text): the owner keeps the list and sets the ids, and the
    /// decoration carries its id through edits, so what is under the caret can be told in words.
    id: u32 = 0,
};

pub fn lessThan(_: void, a: Decoration, b: Decoration) bool {
    return a.start < b.start;
}
