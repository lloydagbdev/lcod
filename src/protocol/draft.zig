//! What a presenter produces: a frame in terms of class *names*, before the sender has numbered them and
//! worked out what changed. A tool's presenter builds one of these per picture and hands it to a `Sender`
//! (`sender.zig`); it never sees `seq`, `have`, class numbers or patches.
const frame = @import("frame.zig");

/// A stretch of text in one class (empty: plain). `col` places it at a cell column (see `frame.Run`).
pub const Run = struct {
    text: []const u8,
    class: []const u8 = "",
    col: ?u16 = null,
};

/// A class that brings its own look: the theme does not decide it.
pub const Style = struct {
    name: []const u8,
    look: frame.ClassDef.Look,
};

/// A picture as a presenter builds it: rows of named-class runs, a cursor, a clock, and what it knows it did
/// not change. The sender borrows it until the next `next`; the presenter may free it after that.
pub const Frame = struct {
    lines: []const []const Run,
    cursor: ?frame.Cursor = null,
    /// The tool will draw again in this many milliseconds with no request, or never.
    wake: ?u32 = null,
    tick: ?u64 = null,
    /// A promise from a presenter that knows what it did not touch: `clean[i]` says row `i` is exactly row
    /// `i` of the frame it returned last for this surface, so the sender need not look at it. Rows past
    /// `clean.len` are compared. A row marked clean that is not leaves the host showing the old one. The rows
    /// must still be in `lines`: a host that holds nothing is sent the whole frame.
    clean: []const bool = &.{},
    /// What some classes look like, when the theme should not decide (a game's colours).
    styles: []const Style = &.{},
};
