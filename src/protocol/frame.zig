//! The picture a tool sends, as typed data: rows of runs, a class table, a cursor, a clock. This is what
//! crosses the seam; a codec only turns it into bytes and back. The presenter-side builder (classes by name)
//! and the diff that makes patches are above the codec and not here.
//!
//! **Lifetimes.** Every `[]const` in these types is a borrow. A decoded message points into the buffer it was
//! read from and into storage the caller gave the decoder (runs, lines and class entries are slices of
//! caller-provided arrays), so it is valid until that buffer is read into again or that storage is reused,
//! whichever comes first. A tool that must keep a frame copies it.
//!
//! A frame is the whole screen of a tool, **rows of runs**. A run is a stretch of text in one class; a row is
//! its runs one after another, or placed at cell columns for a sparse row (a game's sprite). A class is a
//! *role*, never a colour: the host's theme styles it, a class it does not know is drawn plain, and a tool
//! that must have a colour (a game) brings a `ClassDef` with its own look.

/// An index into the picture stream's class table. `plain` is 0 and is never in the table. A number is never
/// reused in a stream.
pub const Class = u16;
/// The class that is never in the table: a run in it is drawn with the theme's ordinary text.
pub const plain: Class = 0;

/// A stretch of text in one class.
pub const Run = struct {
    /// UTF-8, borrowed.
    text: []const u8,
    class: Class = plain,
    /// The cell column it starts at. Without it the run follows the one before it on its row. Only a tool
    /// that is itself a grid counts cells; a sparse row is then one run (`" "` at column 40), not forty
    /// spaces and the run.
    col: ?u16 = null,
};

/// One row of a picture: its runs, in drawing order.
pub const Row = []const Run;

/// A colour, `0xRRGGBB`.
pub const Rgb = u24;

/// What a class in the table is: a role the theme styles (just a name), or a name with a look of its own.
pub const ClassDef = struct {
    /// The role's name (`keyword`, `dim`, `status`, a tool's own `ghost`), borrowed.
    name: []const u8,
    /// Set when the theme should not decide (a game's colours).
    look: ?Look = null,

    /// The colours and weights a class brings instead of leaving them to the theme.
    pub const Look = struct {
        fg: ?Rgb = null,
        bg: ?Rgb = null,
        bold: bool = false,
        italic: bool = false,
        /// The line under the text. A terminal editor draws diagnostics with `curly` and `dotted`.
        underline: Underline = .none,
        /// Foreground and background swapped (the status bar and the selection of a terminal with no colours of its own).
        reverse: bool = false,
        /// Fainter than ordinary text.
        dim: bool = false,
        /// A colour of the host's own palette by number (0-255) instead of an `Rgb`, for a tool that follows the theme of a terminal:
        /// the host looks the number up in its theme. When both a `fg` and a `fg_index` are present `fg` wins.
        fg_index: ?u8 = null,
        bg_index: ?u8 = null,
    };

    /// The line under text.
    pub const Underline = enum { none, single, curly, dotted };
};

/// What the cursor is drawn as: a bar, a block, or an underline.
pub const Shape = enum { bar, block, underline };

/// Where the cursor is: a row, and a byte offset into that row's text (the runs joined; the gaps a `col`
/// leaves are not text).
pub const Cursor = struct {
    row: u16,
    offset: u32,
    shape: Shape = .bar,
};

/// A value in a patch that may be left as it was. In a whole frame an absent value means none; in a patch
/// `.same` means "as before" and `.set(null)` means "none now".
pub fn Change(comptime T: type) type {
    return union(enum) {
        same,
        set: T,
    };
}

/// The whole picture: the host replaces what it holds, class table included.
pub const Whole = struct {
    /// 1, 2, ... in the stream; a patch's `base` names one.
    seq: u64,
    /// The whole table, entry `i` being class `i + 1`.
    classes: []const ClassDef = &.{},
    /// Rows from the top. Blank rows at the end are not sent; a row shorter than the grid is blank to its
    /// end.
    lines: []const Row,
    cursor: ?Cursor = null,
    /// The tool will draw again in this many milliseconds with no request (it pushes the frame), or never.
    wake: ?u32 = null,
    /// How many steps the tool has made, for a host that wants to know what it looks at (a game's).
    tick: ?u64 = null,
};

/// A row of a patch.
pub const RowPatch = struct {
    row: u16,
    runs: Row,
    /// The row is made only of placed runs, and each run replaces the one that starts at its column (or joins
    /// the row there), instead of the row being replaced whole. A game that gives every moving cell a run
    /// sends only the cells that moved.
    placed: bool = false,
};

/// Only what differs from the frame the host holds. It applies only on top of `base`; a host that does not
/// hold `base` asks again with no `have` and gets a `Whole`. A patch with no rows and nothing changed says
/// nothing changed.
pub const Patch = struct {
    seq: u64,
    /// The `seq` this is a patch against: the frame the tool sent last.
    base: u64,
    /// The rows after the frame's trailing blank ones; rows past it are dropped.
    count: u16,
    rows: []const RowPatch = &.{},
    /// The entries that are new: the host appends them.
    new_classes: []const ClassDef = &.{},
    cursor: Change(?Cursor) = .same,
    wake: Change(?u32) = .same,
    tick: ?u64 = null,
};

/// What a reply or a push carries about a surface.
pub const Picture = union(enum) {
    whole: Whole,
    patch: Patch,
};

test "a run is plain and follows the previous one unless placed" {
    const std = @import("std");
    const r: Run = .{ .text = "x" };
    try std.testing.expectEqual(plain, r.class);
    try std.testing.expect(r.col == null);
}

test "a patch changes nothing it does not name" {
    const std = @import("std");
    const p: Patch = .{ .seq = 2, .base = 1, .count = 24 };
    try std.testing.expectEqual(@as(usize, 0), p.rows.len);
    try std.testing.expect(p.cursor == .same);
    try std.testing.expect(p.wake == .same);
}
