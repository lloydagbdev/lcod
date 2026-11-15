//! The editor core: the text and what editing it means. No window system, no terminal, no drawing.
//!
//! Frontends (the GUI in `proposal.zig` on gris, the TUI in `tui_proposal.zig` on libvaxis) map their own events
//! into `Editor.key`, `Editor.insert`, `Editor.moveToLineCol` and `Editor.scrollBy`, and draw their own layout. A
//! type from either frontend appearing in this file is a leak in the seam.
const std = @import("std");

// ---- text ----

/// The text and nothing else. Offsets are bytes; every offset that leaves this type is on a codepoint boundary.
/// A real buffer wants a line index and a gap buffer or rope; this scans, which is fine for a skeleton.
pub const Buffer = struct {
    gpa: std.mem.Allocator,
    bytes: std.ArrayList(u8) = .empty,

    pub fn deinit(b: *Buffer) void {
        b.bytes.deinit(b.gpa);
    }

    pub fn insert(b: *Buffer, at: usize, text: []const u8) !void {
        try b.bytes.insertSlice(b.gpa, at, text);
    }

    pub fn remove(b: *Buffer, start: usize, end: usize) void {
        b.bytes.replaceRange(b.gpa, start, end - start, &.{}) catch unreachable; // shrinking cannot fail
    }

    pub fn len(b: *const Buffer) usize {
        return b.bytes.items.len;
    }

    pub fn prev(b: *const Buffer, at: usize) usize {
        var i = at;
        while (i > 0) {
            i -= 1;
            if (b.bytes.items[i] & 0xC0 != 0x80) break;
        }
        return i;
    }

    pub fn next(b: *const Buffer, at: usize) usize {
        var i = at;
        if (i >= b.len()) return i;
        i += 1;
        while (i < b.len() and b.bytes.items[i] & 0xC0 == 0x80) i += 1;
        return i;
    }

    pub fn lineCount(b: *const Buffer) usize {
        return std.mem.count(u8, b.bytes.items, "\n") + 1;
    }

    /// Offset of the first byte of line `n` (0-based), or the end of the text past the last line.
    pub fn lineStart(b: *const Buffer, n: usize) usize {
        var at: usize = 0;
        var passed: usize = 0;
        while (passed < n) : (passed += 1) {
            at = std.mem.indexOfScalarPos(u8, b.bytes.items, at, '\n') orelse return b.len();
            at += 1;
        }
        return at;
    }

    /// The line without its newline.
    pub fn line(b: *const Buffer, n: usize) []const u8 {
        const start = b.lineStart(n);
        const end = std.mem.indexOfScalarPos(u8, b.bytes.items, start, '\n') orelse b.len();
        return b.bytes.items[start..end];
    }

    pub fn lineOf(b: *const Buffer, at: usize) usize {
        return std.mem.count(u8, b.bytes.items[0..at], "\n");
    }

    /// Codepoints between the start of the line `at` is on and `at`.
    pub fn column(b: *const Buffer, at: usize) usize {
        const start = b.lineStart(b.lineOf(at));
        return std.unicode.utf8CountCodepoints(b.bytes.items[start..at]) catch at - start;
    }

    /// The offset `col` codepoints into line `n`, or the end of that line when it is shorter.
    pub fn offsetAt(b: *const Buffer, n: usize, col: usize) usize {
        const start = b.lineStart(n);
        const text = b.line(n);
        var i: usize = 0;
        var c: usize = 0;
        while (c < col and i < text.len) : (c += 1) {
            i += 1;
            while (i < text.len and text[i] & 0xC0 == 0x80) i += 1;
        }
        return start + i;
    }
};

// ---- editing state ----

pub const Editor = struct {
    buf: Buffer,
    cursor: usize = 0,
    /// The column up/down aim for, so a short line in between does not lose it.
    goal_col: usize = 0,
    /// First visible line.
    top: usize = 0,
    /// Lines the text area shows; set by `draw`.
    visible: usize = 20,
    quit: bool = false,

    pub fn insert(ed: *Editor, text: []const u8) void {
        ed.buf.insert(ed.cursor, text) catch return;
        ed.cursor += text.len;
        ed.goal_col = ed.buf.column(ed.cursor);
    }

    pub fn moveTo(ed: *Editor, at: usize) void {
        ed.cursor = at;
        ed.goal_col = ed.buf.column(at);
    }

    /// Moves `delta` lines, keeping the column the cursor aimed for. Asked to go past the first or the last line
    /// from that line, the cursor goes to the very start or the very end of the text.
    pub fn moveLines(ed: *Editor, delta: isize) void {
        const cur: isize = @intCast(ed.buf.lineOf(ed.cursor));
        const last: isize = @intCast(ed.buf.lineCount() - 1);
        if (delta < 0 and cur == 0) return ed.moveTo(0);
        if (delta > 0 and cur == last) return ed.moveTo(ed.buf.len());
        const target: usize = @intCast(std.math.clamp(cur + delta, 0, last));
        ed.cursor = ed.buf.offsetAt(target, ed.goal_col);
    }

    /// A navigation or editing key. Shortcuts (quit, copy, ...) belong to the frontend, which maps its own key
    /// events: the editor core knows nothing about a window system or a terminal.
    pub const Key = enum { left, right, up, down, page_up, page_down, home, end, backspace, delete, enter, tab };

    pub fn key(ed: *Editor, k: Key) void {
        const b = &ed.buf;
        switch (k) {
            .left => ed.moveTo(b.prev(ed.cursor)),
            .right => ed.moveTo(b.next(ed.cursor)),
            .up => ed.moveLines(-1),
            .down => ed.moveLines(1),
            .page_up => ed.moveLines(-@as(isize, @intCast(ed.visible))),
            .page_down => ed.moveLines(@intCast(ed.visible)),
            .home => ed.moveTo(b.lineStart(b.lineOf(ed.cursor))),
            .end => ed.moveTo(b.lineStart(b.lineOf(ed.cursor)) + b.line(b.lineOf(ed.cursor)).len),
            .backspace => if (ed.cursor > 0) {
                const from = b.prev(ed.cursor);
                b.remove(from, ed.cursor);
                ed.moveTo(from);
            },
            .delete => if (ed.cursor < b.len()) b.remove(ed.cursor, b.next(ed.cursor)),
            .enter => ed.insert("\n"),
            .tab => ed.insert("    "),
        }
    }

    /// Puts the cursor on `line` at `col` codepoints (clamped to the text), e.g. for a click.
    pub fn moveToLineCol(ed: *Editor, line: usize, col: usize) void {
        const l = @min(line, ed.buf.lineCount() - 1);
        ed.moveTo(ed.buf.offsetAt(l, col));
    }

    pub fn scrollBy(ed: *Editor, lines: isize) void {
        const last: isize = @intCast(ed.buf.lineCount() - 1);
        ed.top = @intCast(std.math.clamp(@as(isize, @intCast(ed.top)) + lines, 0, last));
    }

    /// Scrolls the least that puts the cursor's line on screen.
    pub fn followCursor(ed: *Editor) void {
        const l = ed.buf.lineOf(ed.cursor);
        if (l < ed.top) ed.top = l;
        if (ed.visible > 0 and l >= ed.top + ed.visible) ed.top = l + 1 - ed.visible;
    }
};

test "inserting and removing keeps offsets on codepoint boundaries" {
    var b: Buffer = .{ .gpa = std.testing.allocator };
    defer b.deinit();
    try b.insert(0, "héllo\nworld");
    try std.testing.expectEqual(@as(usize, 2), b.lineCount());
    try std.testing.expectEqualStrings("héllo", b.line(0));
    try std.testing.expectEqual(@as(usize, 1), b.prev(3)); // back over the two bytes of é, to its start
    try std.testing.expectEqual(@as(usize, 3), b.next(1));
    try std.testing.expectEqual(@as(usize, 2), b.column(3)); // h, é: codepoints, not bytes
    b.remove(1, 3);
    try std.testing.expectEqualStrings("hllo", b.line(0));
}

test "up and down keep the column the cursor aimed for across a short line" {
    var ed: Editor = .{ .buf = .{ .gpa = std.testing.allocator } };
    defer ed.buf.deinit();
    try ed.buf.insert(0, "abcdef\nx\nabcdef");
    ed.moveToLineCol(0, 4);
    ed.key(.down);
    try std.testing.expectEqual(@as(usize, 1), ed.buf.lineOf(ed.cursor)); // clamped to the short line
    ed.key(.down);
    try std.testing.expectEqual(@as(usize, 4), ed.buf.column(ed.cursor)); // and the aim is back
}

test "typing, backspace over a multibyte character, and enter" {
    var ed: Editor = .{ .buf = .{ .gpa = std.testing.allocator } };
    defer ed.buf.deinit();
    ed.insert("aé");
    ed.key(.backspace);
    try std.testing.expectEqualStrings("a", ed.buf.bytes.items);
    ed.key(.enter);
    ed.insert("b");
    try std.testing.expectEqualStrings("a\nb", ed.buf.bytes.items);
    ed.key(.home);
    try std.testing.expectEqual(@as(usize, 2), ed.cursor);
}

test "the view follows the cursor and scrolling is clamped" {
    var ed: Editor = .{ .buf = .{ .gpa = std.testing.allocator }, .visible = 2 };
    defer ed.buf.deinit();
    try ed.buf.insert(0, "1\n2\n3\n4\n5");
    ed.moveToLineCol(4, 0);
    ed.followCursor();
    try std.testing.expectEqual(@as(usize, 3), ed.top);
    ed.scrollBy(-100);
    try std.testing.expectEqual(@as(usize, 0), ed.top);
    ed.scrollBy(100);
    try std.testing.expectEqual(@as(usize, 4), ed.top);
}

test "going past the first or the last line ends at the very start or the very end" {
    var ed: Editor = .{ .buf = .{ .gpa = std.testing.allocator }, .visible = 2 };
    defer ed.buf.deinit();
    try ed.buf.insert(0, "abc\nde\nfghij");
    ed.moveToLineCol(1, 1);

    ed.key(.up); // to the first line, same column
    try std.testing.expectEqual(@as(usize, 1), ed.cursor);
    ed.key(.up); // nowhere further: the very start
    try std.testing.expectEqual(@as(usize, 0), ed.cursor);
    ed.key(.up); // and it stays there
    try std.testing.expectEqual(@as(usize, 0), ed.cursor);

    ed.key(.down);
    ed.key(.down);
    try std.testing.expectEqual(@as(usize, 2), ed.buf.lineOf(ed.cursor));
    ed.key(.down); // past the last line: the very end
    try std.testing.expectEqual(ed.buf.len(), ed.cursor);
    ed.key(.down);
    try std.testing.expectEqual(ed.buf.len(), ed.cursor);

    // after the jump the column aim is the new place, so the next move up starts from there
    ed.key(.up);
    try std.testing.expectEqual(@as(usize, 1), ed.buf.lineOf(ed.cursor));
}

test "a page that does not fit goes to the line, and the next one to the very start or end" {
    var ed: Editor = .{ .buf = .{ .gpa = std.testing.allocator }, .visible = 10 };
    defer ed.buf.deinit();
    try ed.buf.insert(0, "1\n2\n3");
    ed.moveToLineCol(1, 0);
    ed.key(.page_up);
    try std.testing.expectEqual(@as(usize, 0), ed.buf.lineOf(ed.cursor));
    try std.testing.expectEqual(@as(usize, 0), ed.cursor);
    ed.key(.page_down);
    try std.testing.expectEqual(@as(usize, 2), ed.buf.lineOf(ed.cursor));
    ed.key(.page_down);
    try std.testing.expectEqual(ed.buf.len(), ed.cursor);
}

test "a single line: up goes to the start, down to the end" {
    var ed: Editor = .{ .buf = .{ .gpa = std.testing.allocator } };
    defer ed.buf.deinit();
    ed.insert("hello");
    ed.moveToLineCol(0, 2);
    ed.key(.up);
    try std.testing.expectEqual(@as(usize, 0), ed.cursor);
    ed.key(.down);
    try std.testing.expectEqual(@as(usize, 5), ed.cursor);
}
