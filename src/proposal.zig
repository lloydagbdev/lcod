//! A proposal for the shape of gris's public API, and a starting point for the editor: a text editor skeleton
//! written directly against gris, with no app layer (`main` owns the loop). Shape: `Buffer` (text, no drawing), `Editor` (cursor, scroll, input handling), `draw`
//! (layout and painting), and a loop that redraws only when something changed.
//!
//! Keys: arrows, Home/End, PageUp/PageDown, Backspace, Delete, Enter, Tab, Ctrl+Q quits. Type to insert
//! (including non-ASCII). Click to place the cursor, scroll wheel to scroll. No selection, undo or files yet.
const std = @import("std");
const gris = @import("gris");

const colors = struct {
    const bg = gris.Color.rgb(28, 30, 38);
    const gutter = gris.Color.rgb(24, 26, 33);
    const status = gris.Color.rgb(34, 36, 44);
    const current_line = gris.Color.rgb(36, 39, 49);
    const text = gris.Color.rgb(200, 205, 215);
    const dim = gris.Color.rgb(110, 115, 128);
    const caret = gris.Color.rgb(86, 156, 214);
};

// ---- text ----

/// The text and nothing else. Offsets are bytes; every offset that leaves this type is on a codepoint boundary.
/// A real buffer wants a line index and a gap buffer or rope; this scans, which is fine for a skeleton.
const Buffer = struct {
    gpa: std.mem.Allocator,
    bytes: std.ArrayList(u8) = .empty,

    fn deinit(b: *Buffer) void {
        b.bytes.deinit(b.gpa);
    }

    fn insert(b: *Buffer, at: usize, text: []const u8) !void {
        try b.bytes.insertSlice(b.gpa, at, text);
    }

    fn remove(b: *Buffer, start: usize, end: usize) void {
        b.bytes.replaceRange(b.gpa, start, end - start, &.{}) catch unreachable; // shrinking cannot fail
    }

    fn len(b: *const Buffer) usize {
        return b.bytes.items.len;
    }

    fn prev(b: *const Buffer, at: usize) usize {
        var i = at;
        while (i > 0) {
            i -= 1;
            if (b.bytes.items[i] & 0xC0 != 0x80) break;
        }
        return i;
    }

    fn next(b: *const Buffer, at: usize) usize {
        var i = at;
        if (i >= b.len()) return i;
        i += 1;
        while (i < b.len() and b.bytes.items[i] & 0xC0 == 0x80) i += 1;
        return i;
    }

    fn lineCount(b: *const Buffer) usize {
        return std.mem.count(u8, b.bytes.items, "\n") + 1;
    }

    /// Offset of the first byte of line `n` (0-based), or the end of the text past the last line.
    fn lineStart(b: *const Buffer, n: usize) usize {
        var at: usize = 0;
        var passed: usize = 0;
        while (passed < n) : (passed += 1) {
            at = std.mem.indexOfScalarPos(u8, b.bytes.items, at, '\n') orelse return b.len();
            at += 1;
        }
        return at;
    }

    /// The line without its newline.
    fn line(b: *const Buffer, n: usize) []const u8 {
        const start = b.lineStart(n);
        const end = std.mem.indexOfScalarPos(u8, b.bytes.items, start, '\n') orelse b.len();
        return b.bytes.items[start..end];
    }

    fn lineOf(b: *const Buffer, at: usize) usize {
        return std.mem.count(u8, b.bytes.items[0..at], "\n");
    }

    /// Codepoints between the start of the line `at` is on and `at`.
    fn column(b: *const Buffer, at: usize) usize {
        const start = b.lineStart(b.lineOf(at));
        return std.unicode.utf8CountCodepoints(b.bytes.items[start..at]) catch at - start;
    }

    /// The offset `col` codepoints into line `n`, or the end of that line when it is shorter.
    fn offsetAt(b: *const Buffer, n: usize, col: usize) usize {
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

const Editor = struct {
    buf: Buffer,
    cursor: usize = 0,
    /// The column up/down aim for, so a short line in between does not lose it.
    goal_col: usize = 0,
    /// First visible line.
    top: usize = 0,
    /// Lines the text area shows; set by `draw`.
    visible: usize = 20,
    quit: bool = false,

    fn insert(ed: *Editor, text: []const u8) void {
        ed.buf.insert(ed.cursor, text) catch return;
        ed.cursor += text.len;
        ed.goal_col = ed.buf.column(ed.cursor);
    }

    fn moveTo(ed: *Editor, at: usize) void {
        ed.cursor = at;
        ed.goal_col = ed.buf.column(at);
    }

    fn moveLines(ed: *Editor, delta: isize) void {
        const cur: isize = @intCast(ed.buf.lineOf(ed.cursor));
        const last: isize = @intCast(ed.buf.lineCount() - 1);
        const target: usize = @intCast(std.math.clamp(cur + delta, 0, last));
        ed.cursor = ed.buf.offsetAt(target, ed.goal_col);
    }

    fn key(ed: *Editor, k: gris.KeyEvent) void {
        const b = &ed.buf;
        if (k.mods.ctrl) {
            if (k.key == .q) ed.quit = true;
            return;
        }
        switch (k.key) {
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
            else => {},
        }
    }

    fn scrollBy(ed: *Editor, lines: isize) void {
        const last: isize = @intCast(ed.buf.lineCount() - 1);
        ed.top = @intCast(std.math.clamp(@as(isize, @intCast(ed.top)) + lines, 0, last));
    }

    /// Scrolls the least that puts the cursor's line on screen.
    fn followCursor(ed: *Editor) void {
        const l = ed.buf.lineOf(ed.cursor);
        if (l < ed.top) ed.top = l;
        if (ed.visible > 0 and l >= ed.top + ed.visible) ed.top = l + 1 - ed.visible;
    }
};

// ---- layout and painting ----

/// Where things go, from the window size and the font. Logical pixels.
const Layout = struct {
    gutter_w: f32,
    status: gris.Rect,
    text: gris.Rect,
    line_h: f32,

    fn compute(win_w: f32, win_h: f32, font: *gris.Font, lines: usize) Layout {
        const line_h = font.lineHeight();
        const digits: f32 = @floatFromInt(@max(3, std.fmt.count("{d}", .{lines})));
        const gutter_w = font.cellWidth() * (digits + 2);
        const status_h = line_h + 8;
        return .{
            .gutter_w = gutter_w,
            .status = .{ .y = win_h - status_h, .w = win_w, .h = status_h },
            .text = .{ .x = gutter_w + 8, .w = @max(0, win_w - gutter_w - 8), .h = @max(0, win_h - status_h) },
            .line_h = line_h,
        };
    }

    fn lineRect(l: Layout, row: usize) gris.Rect {
        return .{ .x = l.text.x, .y = @as(f32, @floatFromInt(row)) * l.line_h, .w = l.text.w, .h = l.line_h };
    }
};

fn draw(canvas: *gris.Canvas, font: *gris.Font, ed: *Editor, w: f32, h: f32) void {
    const lay = Layout.compute(w, h, font, ed.buf.lineCount());
    ed.visible = @intFromFloat(@max(1, @floor(lay.text.h / lay.line_h)));
    ed.followCursor();
    const cur_line = ed.buf.lineOf(ed.cursor);

    canvas.rect(.{ .w = w, .h = h }, .{ .fill = colors.bg });
    canvas.rect(.{ .w = lay.gutter_w, .h = lay.text.h }, .{ .fill = colors.gutter });

    const rows = @min(ed.visible + 1, ed.buf.lineCount() -| ed.top);
    var num: [16]u8 = undefined;
    for (0..rows) |row| {
        const n = ed.top + row;
        const r = lay.lineRect(row);
        if (n == cur_line) canvas.rect(.{ .x = lay.gutter_w, .y = r.y, .w = w - lay.gutter_w, .h = r.h }, .{ .fill = colors.current_line });
        const label = std.fmt.bufPrint(&num, "{d}", .{n + 1}) catch "";
        canvas.textIn(font, label, .{ .y = r.y, .w = lay.gutter_w - font.cellWidth(), .h = r.h }, .{ .h = .end }, if (n == cur_line) colors.text else colors.dim);
        canvas.textIn(font, ed.buf.line(n), r, .{}, colors.text);
    }

    // the caret, when its line is on screen
    if (cur_line >= ed.top and cur_line - ed.top < rows) {
        const r = lay.lineRect(cur_line - ed.top);
        const line = ed.buf.line(cur_line);
        const upto = ed.cursor - ed.buf.lineStart(cur_line);
        canvas.rect(.{ .x = r.x + font.measure(line[0..upto]), .y = r.y + 1, .w = 2, .h = r.h - 2 }, .{ .fill = colors.caret });
    }

    // drawn last: it covers a line cut off at the bottom
    canvas.rect(lay.status, .{ .fill = colors.status });
    var buf: [64]u8 = undefined;
    const info = std.fmt.bufPrint(&buf, "Ln {d}, Col {d}    {d} lines", .{ cur_line + 1, ed.buf.column(ed.cursor) + 1, ed.buf.lineCount() }) catch "";
    canvas.textIn(font, info, .{ .x = 12, .y = lay.status.y, .w = w - 24, .h = lay.status.h }, .{}, colors.dim);
}

/// The offset a click at `(x, y)` lands on.
fn hit(ed: *const Editor, font: *gris.Font, w: f32, h: f32, x: f32, y: f32) ?usize {
    const lay = Layout.compute(w, h, font, ed.buf.lineCount());
    if (y >= lay.text.h or y < 0) return null;
    const n = @min(ed.top + @as(usize, @intFromFloat(y / lay.line_h)), ed.buf.lineCount() - 1);
    const line = ed.buf.line(n);
    // the first column whose right edge is past the click
    var col: usize = 0;
    var i: usize = 0;
    while (i < line.len) : (col += 1) {
        var j = i + 1;
        while (j < line.len and line[j] & 0xC0 == 0x80) j += 1;
        if (lay.text.x + font.measure(line[0..j]) > x) break;
        i = j;
    }
    return ed.buf.lineStart(n) + i;
}

// ---- the loop ----

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;

    const win = try gris.Window.create(gpa, .{ .title = "gris editor", .width = 800, .height = 520 });
    defer win.destroy();

    const fb0 = win.framebufferSize();
    const surface = try gris.Surface.create(gpa, win.native(), fb0.w, fb0.h);
    defer surface.destroy();
    const canvas = try gris.Canvas.create(gpa, surface);
    defer canvas.destroy();
    const font = try canvas.loadSystemFont("monospace", false, false, 13);

    var ed: Editor = .{ .buf = .{ .gpa = gpa } };
    defer ed.buf.deinit();
    try ed.buf.insert(0, "const std = @import(\"std\");\n\npub fn main() void {\n    std.debug.print(\"héllo, gris\\n\", .{});\n}\n");

    var first = true;
    var dirty = true; // draw only when something changed, or each swap's own wakeups would redraw forever

    while (!win.shouldClose() and !ed.quit) {
        // the first frame is drawn before waiting: a Wayland window shows only once it has a buffer
        if (first) win.poll() else win.wait();
        first = false;

        if (win.events().len > 0 or win.takeRefreshRequested()) dirty = true;
        const size = win.size();
        const w: f32 = @floatFromInt(size.w);
        const h: f32 = @floatFromInt(size.h);
        for (win.events()) |ev| switch (ev) {
            .key => |k| if (k.action != .release) ed.key(k),
            .text => |cp| {
                var utf8: [4]u8 = undefined;
                const n = std.unicode.utf8Encode(cp, &utf8) catch continue;
                ed.insert(utf8[0..n]);
            },
            .scroll => |s| ed.scrollBy(@intFromFloat(-@round(s.y * 3))),
            .mouse_button => |m| if (m.pressed and m.button == .left) {
                if (hit(&ed, font, w, h, m.x, m.y)) |at| ed.moveTo(at);
            },
            else => {},
        };

        const fb = win.framebufferSize();
        if (surface.w != fb.w or surface.h != fb.h) {
            surface.resize(fb.w, fb.h);
            dirty = true;
        }
        if (!dirty) continue;
        dirty = false;

        const scale: f32 = if (size.w > 0) @as(f32, @floatFromInt(fb.w)) / w else 1;
        if (canvas.begin(scale)) {
            draw(canvas, font, &ed, w, h);
            canvas.end();
        }
    }
}
