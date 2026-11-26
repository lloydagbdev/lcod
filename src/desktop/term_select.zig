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
        if (row < r.first.row or row > r.last.row) return false;
        if (row == r.first.row and col < r.first.col) return false;
        if (row == r.last.row and col > r.last.col) return false;
        return true;
    }
};

/// What ends a word besides an empty cell. Everything else belongs to one, so that a path or a URL is selected whole.
pub const delimiters = " \t\"'`()[]{}<>,;|";

/// The widest row word scanning reads at once. A terminal wider than this is far outside what a window shows; the scan stops at the
/// constant rather than asking for an allocation (`range` has no allocator), so a word there is found in its first columns only.
const max_scan_cols: usize = 4096;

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
        if (to.col != s.anchor.col or to.row != s.anchor.row) s.moved = true;
        s.head = to;
    }

    /// The cells selected: by `unit`, from the anchor's to the head's, whichever comes first. Null for a plain click. A word is the run of
    /// cells around a point that are not delimiters (a delimiter alone is its own cell); the right half of a wide character (an empty cell
    /// between two that are not) belongs to the word. A line is a whole row.
    pub fn range(s: Selection, t: term.term.Term) ?Range {
        switch (s.unit) {
            .cell => {
                if (!s.moved) return null;
                return .{ .first = earlier(s.anchor, s.head), .last = later(s.anchor, s.head) };
            },
            .word => {
                if (same(s.anchor, s.head)) {
                    const b = wordBounds(t, s.anchor.row, s.anchor.col);
                    return .{ .first = .{ .col = b.start, .row = s.anchor.row }, .last = .{ .col = b.end, .row = s.anchor.row } };
                }
                const first = earlier(s.anchor, s.head);
                const last = later(s.anchor, s.head);
                return .{
                    .first = .{ .col = wordStart(t, first.row, first.col), .row = first.row },
                    .last = .{ .col = wordEnd(t, last.row, last.col), .row = last.row },
                };
            },
            .line => {
                const first = earlier(s.anchor, s.head);
                const last = later(s.anchor, s.head);
                const last_col: u16 = if (t.cols() > 0) t.cols() - 1 else 0;
                return .{
                    .first = .{ .col = 0, .row = first.row },
                    .last = .{ .col = last_col, .row = last.row },
                };
            },
        }
    }

    /// The selected text as the emulator gives it (wrapped rows joined, trailing blanks gone); null when nothing is selected or its rows are
    /// no longer there. Caller frees.
    pub fn text(s: Selection, gpa: std.mem.Allocator, t: term.term.Term) !?[]u8 {
        const r = s.range(t) orelse return null;
        const total = t.totalRows();
        if (r.first.row >= total or r.last.row >= total) return null;
        return try t.selectionText(gpa, .{ r.first.col, r.first.row }, .{ r.last.col, r.last.row });
    }
};

fn same(a: Point, b: Point) bool {
    return a.col == b.col and a.row == b.row;
}

fn earlier(a: Point, b: Point) Point {
    if (a.row < b.row or (a.row == b.row and a.col <= b.col)) return a;
    return b;
}

fn later(a: Point, b: Point) Point {
    if (a.row > b.row or (a.row == b.row and a.col >= b.col)) return a;
    return b;
}

fn isDelimiter(cp: u21) bool {
    if (cp >= 128) return false;
    for (delimiters) |d| if (cp == d) return true;
    return false;
}

/// A cell that is part of a word on its own: not empty, not a delimiter.
fn wordCore(cp: u21) bool {
    return cp != 0 and !isDelimiter(cp);
}

/// Whether column `i` of `cells` belongs to a word: a glyph that is not a delimiter, or the right half of a wide character (empty, with
/// word cells on both sides).
fn isWordCell(cells: []const u21, i: usize) bool {
    const cp = cells[i];
    if (cp != 0) return !isDelimiter(cp);
    if (i == 0 or i + 1 >= cells.len) return false;
    return wordCore(cells[i - 1]) and wordCore(cells[i + 1]);
}

const Bounds = struct { start: u16, end: u16 };

/// The run of word cells around `col` on `row`; when the point is not in a word (a delimiter or a blank), that cell alone.
fn wordBounds(t: term.term.Term, row: u32, col: u16) Bounds {
    var buf: [max_scan_cols]u21 = undefined;
    const n = t.rowCodepoints(row, &buf);
    if (n == 0 or col >= n) return .{ .start = col, .end = col };
    const cells = buf[0..n];
    if (!isWordCell(cells, col)) return .{ .start = col, .end = col };
    return .{ .start = scanStart(cells, col), .end = scanEnd(cells, col) };
}

fn wordStart(t: term.term.Term, row: u32, col: u16) u16 {
    return wordBounds(t, row, col).start;
}

fn wordEnd(t: term.term.Term, row: u32, col: u16) u16 {
    return wordBounds(t, row, col).end;
}

fn scanStart(cells: []const u21, col: u16) u16 {
    var i: usize = col;
    while (i > 0 and isWordCell(cells, i - 1)) i -= 1;
    return @intCast(i);
}

fn scanEnd(cells: []const u21, col: u16) u16 {
    var i: usize = col;
    while (i + 1 < cells.len and isWordCell(cells, i + 1)) i += 1;
    return @intCast(i);
}
