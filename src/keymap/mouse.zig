//! The left mouse button, for both hosts: what a press, a drag and a release mean. A press places the caret (Shift extends the
//! selection); a second press in the same place soon after selects the word, a third the line, a fourth starts again at one. Dragging
//! with the button down extends the selection to where the pointer is. Pure: the host brings the time and the place (a line and a
//! display cell, which it has from its own layout) and runs the command it gets back.
const std = @import("std");
const editor = @import("editor");

pub const Mouse = struct {
    /// Presses within this many milliseconds of the last, at the same line and cell, count as one more click.
    pub const multi_click_ms: i64 = 400;

    /// How many presses in a row so far: 1, 2 or 3 (a fourth is 1 again). 0 before the first.
    clicks: u8 = 0,
    last_ms: i64 = 0,
    last_line: usize = 0,
    last_cell: usize = 0,
    /// The button is down: drags count.
    down: bool = false,
    /// Where the last drag went, so that the same place twice runs nothing.
    drag_line: usize = 0,
    drag_cell: usize = 0,

    /// A left press at `line`, `cell` at time `now_ms` (any monotonic clock, in milliseconds). Returns what to run: for one click a move to
    /// the place (an extend with `shift`); for two, `select_word_at`; for three, `select_line_at`. Shift does not make a multi-click.
    pub fn press(m: *Mouse, now_ms: i64, line: usize, cell: usize, shift: bool) editor.Command {
        const multi = !shift and m.clicks > 0 and now_ms - m.last_ms <= multi_click_ms and line == m.last_line and cell == m.last_cell;
        m.clicks = if (multi) switch (m.clicks) {
            1 => 2,
            2 => 3,
            else => 1,
        } else 1;
        m.last_ms = now_ms;
        m.last_line = line;
        m.last_cell = cell;
        m.down = true;
        m.drag_line = line;
        m.drag_cell = cell;
        if (shift) {
            const cmd: editor.Command = .{ .extend = .{ .to_line_cell = .{ .line = line, .cell = cell } } };
            m.clicks = 0;
            return cmd;
        }
        return switch (m.clicks) {
            2 => .{ .select_word_at = .{ .line = line, .cell = cell } },
            3 => .{ .select_line_at = line },
            else => .{ .move = .{ .to_line_cell = .{ .line = line, .cell = cell } } },
        };
    }

    /// The pointer is at `line`, `cell` with the button down: extend to there. Null when the button is not down, or the pointer is where the
    /// last drag (or the press) already was.
    pub fn drag(m: *Mouse, line: usize, cell: usize) ?editor.Command {
        if (!m.down) return null;
        if (line == m.drag_line and cell == m.drag_cell) return null;
        m.drag_line = line;
        m.drag_cell = cell;
        return .{ .extend = .{ .to_line_cell = .{ .line = line, .cell = cell } } };
    }

    /// The button went up.
    pub fn release(m: *Mouse) void {
        m.down = false;
    }
};

fn expectMove(cmd: editor.Command, line: usize, cell: usize) !void {
    try std.testing.expectEqual(editor.Command{ .move = .{ .to_line_cell = .{ .line = line, .cell = cell } } }, cmd);
}

test "one click moves, with Shift it extends" {
    var m: Mouse = .{};
    try expectMove(m.press(1000, 3, 7, false), 3, 7);
    m.release();
    const cmd = m.press(5000, 4, 0, true);
    try std.testing.expectEqual(editor.Command{ .extend = .{ .to_line_cell = .{ .line = 4, .cell = 0 } } }, cmd);
}

test "a second and a third click in the same place select the word and the line, a fourth is one again" {
    var m: Mouse = .{};
    try expectMove(m.press(1000, 3, 7, false), 3, 7);
    m.release();
    try std.testing.expectEqual(editor.Command{ .select_word_at = .{ .line = 3, .cell = 7 } }, m.press(1200, 3, 7, false));
    m.release();
    try std.testing.expectEqual(editor.Command{ .select_line_at = 3 }, m.press(1400, 3, 7, false));
    m.release();
    try expectMove(m.press(1600, 3, 7, false), 3, 7);
}

test "a click that is late, or elsewhere, starts over" {
    var m: Mouse = .{};
    _ = m.press(1000, 3, 7, false);
    m.release();
    try expectMove(m.press(1000 + Mouse.multi_click_ms + 1, 3, 7, false), 3, 7); // too late
    m.release();
    try expectMove(m.press(1100, 3, 9, false), 3, 9); // another cell
    m.release();
    try expectMove(m.press(1200, 4, 9, false), 4, 9); // another line
}

test "a click with Shift is never a double click" {
    var m: Mouse = .{};
    _ = m.press(1000, 3, 7, false);
    m.release();
    const cmd = m.press(1100, 3, 7, true);
    try std.testing.expectEqual(editor.Command{ .extend = .{ .to_line_cell = .{ .line = 3, .cell = 7 } } }, cmd);
}

test "dragging extends while the button is down, once per place, and not after the release" {
    var m: Mouse = .{};
    try std.testing.expect(m.drag(1, 1) == null); // never pressed
    _ = m.press(1000, 3, 7, false);
    try std.testing.expect(m.drag(3, 7) == null); // where the press was
    const to = m.drag(3, 9).?;
    try std.testing.expectEqual(editor.Command{ .extend = .{ .to_line_cell = .{ .line = 3, .cell = 9 } } }, to);
    try std.testing.expect(m.drag(3, 9) == null); // the same place again
    try std.testing.expect(m.drag(5, 0) != null);
    m.release();
    try std.testing.expect(m.drag(6, 0) == null);
}

test "dragging after a double click still extends (from the word)" {
    var m: Mouse = .{};
    _ = m.press(1000, 3, 7, false);
    m.release();
    _ = m.press(1100, 3, 7, false);
    try std.testing.expect(m.drag(3, 12) != null);
}
