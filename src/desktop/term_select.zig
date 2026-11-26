//! A selection in a terminal: which cells, by character, word or line, and their text. Pure over the emulator's handle; nothing here draws or
//! reads the mouse. Rows are rows of the whole history (0 the oldest), so a selection stays with its text while the view scrolls. The tests
//! (`term_select_test.zig`) are the specification.
const std = @import("std");
const term = @import("term");

pub const Point = struct { col: u16, row: u32 };
pub const Unit = enum { cell, word, line };
/// The first and the last selected cell, in reading order, both included.
pub const Range = struct {
    first: Point,
    last: Point,

    pub fn contains(r: Range, col: u16, row: u32) bool {
        _ = r;
        _ = col;
        _ = row;
        @panic("TODO");
    }
};

/// What ends a word besides an empty cell. Everything else belongs to one, so that a path or a URL is selected whole.
pub const delimiters = " \t\"'`()[]{}<>,;|";

pub const Selection = struct {
    unit: Unit,
    anchor: Point,
    head: Point,
    /// The pointer has left the anchor's cell at least once: until then a selection by cells is empty (a plain click).
    moved: bool = false,

    pub fn begin(at: Point, unit: Unit) Selection {
        return .{ .unit = unit, .anchor = at, .head = at };
    }

    pub fn extend(s: *Selection, to: Point) void {
        _ = s;
        _ = to;
        @panic("TODO");
    }

    /// The cells selected: by `unit`, from the anchor's to the head's, whichever comes first. Null for a plain click. A word is the run of
    /// cells around a point that are not delimiters (a delimiter alone is its own cell); the right half of a wide character (an empty cell
    /// between two that are not) belongs to the word. A line is a whole row.
    pub fn range(s: Selection, t: term.term.Term) ?Range {
        _ = s;
        _ = t;
        @panic("TODO");
    }

    /// The selected text as the emulator gives it (wrapped rows joined, trailing blanks gone); null when nothing is selected or its rows are
    /// no longer there. Caller frees.
    pub fn text(s: Selection, gpa: std.mem.Allocator, t: term.term.Term) !?[]u8 {
        _ = s;
        _ = gpa;
        _ = t;
        @panic("TODO");
    }
};
