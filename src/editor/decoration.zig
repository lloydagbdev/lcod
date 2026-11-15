//! Decorations: what services say about ranges of text, as data. Tree-sitter says what is a keyword, the language server
//! says where the errors are, search says where the matches are; the editor holds those ranges per owner and the
//! snapshot hands them to the hosts row by row, so a host draws them with no knowledge of where they came from. A host
//! maps a `Kind` (and for syntax a `Class`) to its own colors and underlines: the theme is the host's.
//!
//! In the buffer the ranges are in bytes from the start of the text; in a snapshot row they are in bytes from the start of
//! the row's line, clipped to it.
//!
//! Placeholder behaviour that the real services will replace: every text change clears all decorations (an owner sets them
//! again for the new text, and can ask `Buffer.textVersion` when). The final editor maps them through the edits instead, so
//! highlighting does not flicker while a parse or a server catches up.
const std = @import("std");

/// Who set a group of decorations. Setting a group replaces what that owner set before.
pub const Owner = enum { syntax, diagnostics, search };

pub const Kind = enum {
    /// Coloring from the grammar: see `Class`.
    syntax,
    diagnostic_error,
    diagnostic_warning,
    diagnostic_info,
    diagnostic_hint,
    /// A search match, and the one the user is on.
    match,
    match_current,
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
};

pub fn lessThan(_: void, a: Decoration, b: Decoration) bool {
    return a.start < b.start;
}
