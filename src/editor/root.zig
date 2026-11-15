//! The editor core: the text, what editing it means, and which part of it a view shows. No window system, no
//! terminal, no drawing, and nothing about how a person drives it or what it looks like: no keys, menus, colors, fonts
//! or pixels. A view is measured in rows of text, not in anything a screen has.
//!
//! The API is `Command` (do: `Editor.run`), `Editor.setViewSize`, the read-only accessors (`text`, `position`,
//! `viewport`), and, later, events. An interface (the desktop editor in `src/desktop/` on gris, the terminal editor in
//! `src/tui/` on libvaxis) maps its own input to commands, tells the editor how big its view is, and draws what it
//! reads. A type from either interface appearing in this file is a leak in the seam.
//!
//! Everything here is pure: no I/O, clock or threads. What needs the host (language servers, debug adapters, files) is a
//! different tier and comes later.
const std = @import("std");

pub const Viewport = @import("viewport.zig").Viewport;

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

// ---- editing ----

/// Spaces a `tab` inserts. A named constant for now; it becomes a setting the interface passes in.
pub const tab_width = 4;

/// What the editor can be told to do. Data, so a keymap or a menu is a table in the interface. After every command but
/// `scroll_lines` the cursor is brought into view.
pub const Command = union(enum) {
    move_left,
    move_right,
    /// By logical lines, keeping the column the cursor aimed for. Asked to go past the first or the last line from
    /// that line, the cursor goes to the very start or the very end of the text.
    move_lines: isize,
    /// By the rows the view shows (see `Editor.setViewSize`), like `move_lines`.
    page_up,
    page_down,
    /// Scrolls the view (the wheel) without moving the cursor, clamped to the text.
    scroll_lines: isize,
    line_start,
    line_end,
    /// To a byte offset (on a codepoint boundary, as the `Buffer` queries return them).
    move_to: usize,
    /// To `line` at `col` codepoints, clamped to the text (a click).
    move_to_line_col: struct { line: usize, col: usize },
    /// Typed or pasted text, at the cursor.
    insert: []const u8,
    newline,
    tab,
    delete_back,
    delete_forward,
};

pub const Editor = struct {
    /// Read the text through `text()`; only the editor changes it (through `run` and `load`).
    buf: Buffer,
    cursor: usize = 0,
    /// The column up/down aim for, so a short line in between does not lose it.
    goal_col: usize = 0,
    /// Which lines are shown. Read it through `viewport()`; the editor keeps it up to date.
    view: Viewport = .{},

    pub fn init(gpa: std.mem.Allocator) Editor {
        return .{ .buf = .{ .gpa = gpa } };
    }

    pub fn deinit(ed: *Editor) void {
        ed.buf.deinit();
    }

    /// Replaces the whole text (opening a document) and puts the cursor at the start.
    pub fn load(ed: *Editor, contents: []const u8) !void {
        ed.buf.bytes.clearRetainingCapacity();
        try ed.buf.insert(0, contents);
        ed.cursor = 0;
        ed.goal_col = 0;
        ed.view = .{};
    }

    /// The text, for reading: lines, positions, columns. It is const, so an interface cannot change it.
    pub fn text(ed: *const Editor) *const Buffer {
        return &ed.buf;
    }

    /// Which lines the view shows: `top` is the first, `visible` how many rows it has. Read-only.
    pub fn viewport(ed: *const Editor) *const Viewport {
        return &ed.view;
    }

    /// Tells the editor how many rows of text the view has (call it when laying out a frame; it is cheap when nothing
    /// changed). A change of size keeps the cursor in view.
    pub fn setViewSize(ed: *Editor, rows: usize) void {
        ed.view.update(rows, ed.buf.lineOf(ed.cursor), ed.buf.lineCount());
    }

    /// Where the cursor is, in the terms every interface needs for a status line and a caret.
    pub const Position = struct {
        /// 0-based.
        line: usize,
        /// Codepoints from the start of the line, 0-based.
        col: usize,
        /// Bytes from the start of the line: the prefix of the line before the cursor is `line[0..byte_in_line]`.
        byte_in_line: usize,
    };

    pub fn position(ed: *const Editor) Position {
        const line = ed.buf.lineOf(ed.cursor);
        return .{ .line = line, .col = ed.buf.column(ed.cursor), .byte_in_line = ed.cursor - ed.buf.lineStart(line) };
    }

    pub fn run(ed: *Editor, cmd: Command) void {
        const b = &ed.buf;
        switch (cmd) {
            .move_left => ed.moveTo(b.prev(ed.cursor)),
            .move_right => ed.moveTo(b.next(ed.cursor)),
            .move_lines => |n| ed.moveLines(n),
            .page_up => ed.moveLines(-ed.view.page()),
            .page_down => ed.moveLines(ed.view.page()),
            .scroll_lines => |n| ed.view.scrollBy(n, b.lineCount()),
            .line_start => ed.moveTo(b.lineStart(b.lineOf(ed.cursor))),
            .line_end => ed.moveTo(b.lineStart(b.lineOf(ed.cursor)) + b.line(b.lineOf(ed.cursor)).len),
            .move_to => |at| ed.moveTo(@min(at, b.len())),
            .move_to_line_col => |p| {
                const l = @min(p.line, b.lineCount() - 1);
                ed.moveTo(b.offsetAt(l, p.col));
            },
            .insert => |typed| ed.insert(typed),
            .newline => ed.insert("\n"),
            .tab => {
                const spaces: [tab_width]u8 = @splat(' ');
                ed.insert(&spaces);
            },
            .delete_back => if (ed.cursor > 0) {
                const from = b.prev(ed.cursor);
                b.remove(from, ed.cursor);
                ed.moveTo(from);
            },
            .delete_forward => if (ed.cursor < b.len()) b.remove(ed.cursor, b.next(ed.cursor)),
        }
        switch (cmd) {
            .scroll_lines => {}, // the wheel leaves the cursor where it is, and the view where the wheel put it
            else => ed.view.reveal(),
        }
    }

    fn insert(ed: *Editor, typed: []const u8) void {
        ed.buf.insert(ed.cursor, typed) catch return;
        ed.cursor += typed.len;
        ed.goal_col = ed.buf.column(ed.cursor);
    }

    fn moveTo(ed: *Editor, at: usize) void {
        ed.cursor = at;
        ed.goal_col = ed.buf.column(at);
    }

    fn moveLines(ed: *Editor, delta: isize) void {
        const cur: isize = @intCast(ed.buf.lineOf(ed.cursor));
        const last: isize = @intCast(ed.buf.lineCount() - 1);
        if (delta < 0 and cur == 0) return ed.moveTo(0);
        if (delta > 0 and cur == last) return ed.moveTo(ed.buf.len());
        const target: usize = @intCast(std.math.clamp(cur + delta, 0, last));
        ed.cursor = ed.buf.offsetAt(target, ed.goal_col);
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
    var ed = Editor.init(std.testing.allocator);
    defer ed.deinit();
    try ed.buf.insert(0, "abcdef\nx\nabcdef");
    ed.run(.{ .move_to_line_col = .{ .line = 0, .col = 4 } });
    ed.run(.{ .move_lines = 1 });
    try std.testing.expectEqual(@as(usize, 1), ed.buf.lineOf(ed.cursor)); // clamped to the short line
    ed.run(.{ .move_lines = 1 });
    try std.testing.expectEqual(@as(usize, 4), ed.buf.column(ed.cursor)); // and the aim is back
}

test "typing, backspace over a multibyte character, and enter" {
    var ed = Editor.init(std.testing.allocator);
    defer ed.deinit();
    ed.run(.{ .insert = "aé" });
    ed.run(.delete_back);
    try std.testing.expectEqualStrings("a", ed.buf.bytes.items);
    ed.run(.newline);
    ed.run(.{ .insert = "b" });
    try std.testing.expectEqualStrings("a\nb", ed.buf.bytes.items);
    ed.run(.line_start);
    try std.testing.expectEqual(@as(usize, 2), ed.cursor);
}

test "going past the first or the last line ends at the very start or the very end" {
    var ed = Editor.init(std.testing.allocator);
    defer ed.deinit();
    try ed.buf.insert(0, "abc\nde\nfghij");
    ed.run(.{ .move_to_line_col = .{ .line = 1, .col = 1 } });

    ed.run(.{ .move_lines = -1 }); // to the first line, same column
    try std.testing.expectEqual(@as(usize, 1), ed.cursor);
    ed.run(.{ .move_lines = -1 }); // nowhere further: the very start
    try std.testing.expectEqual(@as(usize, 0), ed.cursor);
    ed.run(.{ .move_lines = -1 }); // and it stays there
    try std.testing.expectEqual(@as(usize, 0), ed.cursor);

    ed.run(.{ .move_lines = 1 });
    ed.run(.{ .move_lines = 1 });
    try std.testing.expectEqual(@as(usize, 2), ed.buf.lineOf(ed.cursor));
    ed.run(.{ .move_lines = 1 }); // past the last line: the very end
    try std.testing.expectEqual(ed.buf.len(), ed.cursor);
    ed.run(.{ .move_lines = 1 });
    try std.testing.expectEqual(ed.buf.len(), ed.cursor);

    // after the jump the column aim is the new place, so the next move up starts from there
    ed.run(.{ .move_lines = -1 });
    try std.testing.expectEqual(@as(usize, 1), ed.buf.lineOf(ed.cursor));
}

test "a page is the rows the view shows: one that does not fit goes to the line, and the next to the very start or end" {
    var ed = Editor.init(std.testing.allocator);
    defer ed.deinit();
    try ed.load("1\n2\n3");
    ed.setViewSize(10);
    ed.run(.{ .move_to_line_col = .{ .line = 1, .col = 0 } });
    ed.run(.page_up);
    try std.testing.expectEqual(@as(usize, 0), ed.cursor);
    ed.run(.page_down);
    try std.testing.expectEqual(@as(usize, 2), ed.text().lineOf(ed.cursor));
    ed.run(.page_down);
    try std.testing.expectEqual(ed.text().len(), ed.cursor);
}

test "a page moves by as many lines as the view has rows" {
    var ed = Editor.init(std.testing.allocator);
    defer ed.deinit();
    try ed.load("a\nb\nc\nd\ne\nf\ng\nh\ni\nj");
    ed.setViewSize(4);
    ed.run(.page_down);
    try std.testing.expectEqual(@as(usize, 4), ed.position().line);
    ed.run(.page_down);
    try std.testing.expectEqual(@as(usize, 8), ed.position().line);
    ed.setViewSize(2);
    ed.run(.page_up);
    try std.testing.expectEqual(@as(usize, 6), ed.position().line);
}

test "a command brings the cursor into view, and the wheel does not move the cursor or get undone" {
    var ed = Editor.init(std.testing.allocator);
    defer ed.deinit();
    try ed.load("1\n2\n3\n4\n5\n6\n7\n8");
    ed.setViewSize(3);
    try std.testing.expectEqual(@as(usize, 0), ed.viewport().top);

    ed.run(.{ .move_lines = 5 }); // line 6, below a view of 3 rows: the view follows
    ed.setViewSize(3);
    try std.testing.expectEqual(@as(usize, 3), ed.viewport().top);

    ed.run(.{ .scroll_lines = -100 }); // the wheel: to the top, the cursor stays on line 6
    ed.setViewSize(3);
    try std.testing.expectEqual(@as(usize, 0), ed.viewport().top);
    try std.testing.expectEqual(@as(usize, 5), ed.position().line);

    ed.run(.{ .insert = "x" }); // any other command shows the cursor again
    ed.setViewSize(3);
    try std.testing.expectEqual(@as(usize, 3), ed.viewport().top);
}

test "a single line: up goes to the start, down to the end" {
    var ed = Editor.init(std.testing.allocator);
    defer ed.deinit();
    ed.run(.{ .insert = "hello" });
    ed.run(.{ .move_to_line_col = .{ .line = 0, .col = 2 } });
    ed.run(.{ .move_lines = -1 });
    try std.testing.expectEqual(@as(usize, 0), ed.cursor);
    ed.run(.{ .move_lines = 1 });
    try std.testing.expectEqual(@as(usize, 5), ed.cursor);
}

test "loading replaces the text and puts the cursor at the start" {
    var ed = Editor.init(std.testing.allocator);
    defer ed.deinit();
    try ed.load("one\ntwo");
    ed.run(.{ .move_to_line_col = .{ .line = 1, .col = 2 } });
    try ed.load("héllo");
    try std.testing.expectEqual(@as(usize, 0), ed.cursor);
    try std.testing.expectEqualStrings("héllo", ed.text().line(0));
    try std.testing.expectEqual(@as(usize, 1), ed.text().lineCount());
}

test "the position is in lines, codepoints and bytes" {
    var ed = Editor.init(std.testing.allocator);
    defer ed.deinit();
    try ed.load("ab\nhéllo");
    ed.run(.{ .move_to_line_col = .{ .line = 1, .col = 3 } }); // after h, é, l
    const p = ed.position();
    try std.testing.expectEqual(@as(usize, 1), p.line);
    try std.testing.expectEqual(@as(usize, 3), p.col);
    try std.testing.expectEqual(@as(usize, 4), p.byte_in_line); // é is two bytes
    try std.testing.expectEqualStrings("hél", ed.text().line(p.line)[0..p.byte_in_line]);
}

test {
    _ = @import("viewport.zig");
}
