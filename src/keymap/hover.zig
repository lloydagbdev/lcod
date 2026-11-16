//! What a host needs to show the language server's hover text in a box next to the caret instead of in the status line: the text wrapped to
//! a width, where the box goes so that it fits the window (below the caret's line when it can, above it when not), and how far it is scrolled.
//! Pure: the hosts bring cells and rows (a terminal's, or a window's divided by the cell size) and draw what they get back. Lives in the
//! keymap module so the two hosts show the same box.
const std = @import("std");
const editor = @import("editor");

/// `text` (lines separated by `\n`, as the snapshot's `hover_text`) wrapped to at most `max_cells` display cells (`editor.cellWidth`; a tab counts
/// as 4) per line. A line breaks after a space where the next word would not fit (the space is dropped, runs of spaces inside a line are kept
/// unless they are at a break); a word longer than the width is cut at the width (never in the middle of a UTF-8 sequence, never leaving a wide
/// character half in); an empty line stays an empty line (a paragraph break); `\r` is ignored; a trailing empty line is dropped. Empty text, or
/// `max_cells` 0, gives no lines. The lines are slices of `text` or of memory from `frame`.
pub fn wrap(frame: std.mem.Allocator, text: []const u8, max_cells: usize) ![]const []const u8 {
    _ = .{ frame, text, max_cells };
    @panic("TODO");
}

/// The display cells of the widest of `lines`.
pub fn widest(lines: []const []const u8) usize {
    _ = lines;
    @panic("TODO");
}

/// Where a box goes, in the units of the caller (cells and rows of the text area, origin top left).
pub const Spot = struct {
    x: usize,
    y: usize,
    /// The box's size after fitting, at most what was asked.
    w: usize,
    h: usize,
    above: bool,
};

/// Places a box of `box_w` by `box_h` for a caret at (`caret_x`, `caret_y`) in an area of `area_w` by `area_h`: below the caret's row (`y = caret_y + 1`)
/// when it fits there; else above it (`y = caret_y - h`, the box ends on the row before the caret's) when it fits there; else on the side with
/// more room, with `h` cut to that room. `w` is cut to `area_w`; `x` is `caret_x`, moved left as far as needed to keep the box inside (never below 0).
/// A box that has no room at all (`h` would be 0) is placed below with `h` 0.
pub fn place(box_w: usize, box_h: usize, caret_x: usize, caret_y: usize, area_w: usize, area_h: usize) Spot {
    _ = .{ box_w, box_h, caret_x, caret_y, area_w, area_h };
    @panic("TODO");
}

/// `scroll` limited to the last position that still fills the box: `total` lines shown `visible` at a time.
pub fn clampScroll(total: usize, visible: usize, scroll: usize) usize {
    _ = .{ total, visible, scroll };
    @panic("TODO");
}

/// The box as a host draws it.
pub const View = struct {
    /// The lines to draw now (the visible part of the wrapped text), each at most `spot.w - 2` cells wide: the box has a cell of padding on each side.
    lines: []const []const u8,
    spot: Spot,
    /// How many wrapped lines there are in all and which one is the first shown, for a scroll mark.
    total: usize,
    first: usize,
};

const testing = std.testing;

fn expectLines(want: []const []const u8, got: []const []const u8) !void {
    try testing.expectEqual(want.len, got.len);
    for (want, got) |w, g| try testing.expectEqualStrings(w, g);
}

test "wrap breaks after a space where the next word does not fit" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try expectLines(&.{ "alpha beta", "gamma" }, try wrap(a, "alpha beta gamma", 10));
    try expectLines(&.{"alpha beta gamma"}, try wrap(a, "alpha beta gamma", 16));
    try expectLines(&.{ "alpha", "beta", "gamma" }, try wrap(a, "alpha beta gamma", 5));
    try expectLines(&.{ "a  b", "c" }, try wrap(a, "a  b c", 4)); // spaces inside a line are kept, the one at the break is dropped
}

test "wrap cuts a word that is longer than the width, and keeps paragraphs and drops \\r and the trailing empty line" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try expectLines(&.{ "abcd", "efgh", "ij" }, try wrap(a, "abcdefghij", 4));
    try expectLines(&.{ "fn f() void", "", "Doc text." }, try wrap(a, "fn f() void\r\n\r\nDoc text.\n", 40));
    try expectLines(&.{}, try wrap(a, "", 10));
    try expectLines(&.{}, try wrap(a, "text", 0));
    try expectLines(&.{ "one", "", "", "two" }, try wrap(a, "one\n\n\ntwo", 10));
}

test "wrap counts display cells: a wide character is two, and is never cut in half" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try expectLines(&.{ "本本", "本" }, try wrap(a, "本本本", 5)); // 4 cells fit, the third would make 6
    try expectLines(&.{ "本", "本" }, try wrap(a, "本本", 3));
    try expectLines(&.{ "éé", "é" }, try wrap(a, "ééé", 2)); // é is one cell and two bytes
    try testing.expectEqual(@as(usize, 4), widest(&.{ "ab", "本本", "é" }));
    try testing.expectEqual(@as(usize, 0), widest(&.{}));
}

test "place: below the caret when it fits, else above, else where there is more room, kept inside the area" {
    // area 80 x 24, caret at (10, 5): below
    try testing.expectEqual(Spot{ .x = 10, .y = 6, .w = 30, .h = 8, .above = false }, place(30, 8, 10, 5, 80, 24));
    // caret low: not enough room below (rows 21..23 free), room above: the box ends on row 19
    try testing.expectEqual(Spot{ .x = 10, .y = 12, .w = 30, .h = 8, .above = true }, place(30, 8, 10, 20, 80, 24));
    // too far right: moved left to fit
    try testing.expectEqual(Spot{ .x = 50, .y = 6, .w = 30, .h = 8, .above = false }, place(30, 8, 70, 5, 80, 24));
    // wider than the area: cut to it
    try testing.expectEqual(Spot{ .x = 0, .y = 6, .w = 80, .h = 8, .above = false }, place(200, 8, 40, 5, 80, 24));
    // fits neither way: the side with more room, cut (caret at row 10 of 24: 13 rows below, 10 above)
    try testing.expectEqual(Spot{ .x = 0, .y = 11, .w = 20, .h = 13, .above = false }, place(20, 30, 0, 10, 80, 24));
    try testing.expectEqual(Spot{ .x = 0, .y = 0, .w = 20, .h = 14, .above = true }, place(20, 30, 0, 14, 80, 24)); // 9 rows below, 14 above
    // no room at all
    try testing.expectEqual(@as(usize, 0), place(20, 5, 0, 0, 80, 1).h);
}

test "clampScroll keeps the box full" {
    try testing.expectEqual(@as(usize, 0), clampScroll(5, 10, 3)); // fits: no scroll
    try testing.expectEqual(@as(usize, 7), clampScroll(10, 3, 99));
    try testing.expectEqual(@as(usize, 4), clampScroll(10, 3, 4));
    try testing.expectEqual(@as(usize, 0), clampScroll(0, 3, 4));
}
