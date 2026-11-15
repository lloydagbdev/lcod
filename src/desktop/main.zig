//! The desktop editor, on gris: `main` owns the loop. The text and editing are the `editor` module, shared with the
//! terminal editor in `src/tui/`; this file is the gris side: mapping its events in, layout, painting, and a loop that
//! `Window.nextFrame` keeps asleep until something changed.
//!
//! Keys: arrows, Home/End, PageUp/PageDown, Backspace, Delete, Enter, Tab, Ctrl+Q quits. Type to insert
//! (including non-ASCII). Click to place the cursor, scroll wheel to scroll. No selection, undo or files yet.
const std = @import("std");
const gris = @import("gris");

const editor = @import("editor");

const colors = struct {
    const bg = gris.Color.rgb(28, 30, 38);
    const gutter = gris.Color.rgb(24, 26, 33);
    const status = gris.Color.rgb(34, 36, 44);
    const current_line = gris.Color.rgb(36, 39, 49);
    const text = gris.Color.rgb(200, 205, 215);
    const dim = gris.Color.rgb(110, 115, 128);
    const caret = gris.Color.rgb(86, 156, 214);
};

/// The keymap: the editor core's command for a gris key. The interface owns it (and the shortcuts, like Ctrl+Q); a
/// pages and the scroll are the editor's, which knows the view.
fn command(k: gris.Key) ?editor.Command {
    return switch (k) {
        .left => .move_left,
        .right => .move_right,
        .up => .{ .move_lines = -1 },
        .down => .{ .move_lines = 1 },
        .page_up => .page_up,
        .page_down => .page_down,
        .home => .line_start,
        .end => .line_end,
        .backspace => .delete_back,
        .delete => .delete_forward,
        .enter => .newline,
        .tab => .tab,
        else => null,
    };
}

// ---- layout and painting ----

/// Where things go, from the window size and the font. Logical pixels.
const Layout = struct {
    gutter_w: f32,
    status: gris.Rect,
    text: gris.Rect,
    line_h: f32,

    fn compute(win_w: f32, win_h: f32, font: gris.Font, lines: usize) Layout {
        const m = font.metrics();
        const line_h = m.line_height;
        const digits: f32 = @floatFromInt(@max(3, std.fmt.count("{d}", .{lines})));
        const gutter_w = m.cell_width * (digits + 2);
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

/// One line of text in `r`, centered vertically, aligned to its left or right edge.
fn drawText(canvas: *gris.Canvas, font: gris.Font, s: []const u8, r: gris.Rect, right: bool, color: gris.Color) void {
    const m = font.metrics();
    const baseline = r.y + (r.h - (m.ascent + m.descent)) / 2 + m.ascent;
    const x = if (right) r.x + r.w - font.measure(s) else r.x;
    _ = canvas.text(font, s, .{ .x = x, .y = baseline }, color);
}

fn draw(canvas: *gris.Canvas, font: gris.Font, ed: *editor.Editor, w: f32, h: f32) void {
    const lay = Layout.compute(w, h, font, ed.text().lineCount());
    const pos = ed.position();
    const cur_line = pos.line;
    ed.setViewSize(@intFromFloat(@max(1, @floor(lay.text.h / lay.line_h))));
    const view = ed.viewport();

    canvas.rect(.{ .w = w, .h = h }, .{ .fill = colors.bg });
    canvas.rect(.{ .w = lay.gutter_w, .h = lay.text.h }, .{ .fill = colors.gutter });

    const rows = @min(view.visible + 1, ed.text().lineCount() -| view.top);
    var num: [16]u8 = undefined;
    for (0..rows) |row| {
        const n = view.top + row;
        const r = lay.lineRect(row);
        if (n == cur_line) canvas.rect(.{ .x = lay.gutter_w, .y = r.y, .w = w - lay.gutter_w, .h = r.h }, .{ .fill = colors.current_line });
        const label = std.fmt.bufPrint(&num, "{d}", .{n + 1}) catch "";
        drawText(canvas, font, label, .{ .y = r.y, .w = lay.gutter_w - font.metrics().cell_width, .h = r.h }, true, if (n == cur_line) colors.text else colors.dim);
        drawText(canvas, font, ed.text().line(n), r, false, colors.text);
    }

    // the caret, when its line is on screen
    if (cur_line >= view.top and cur_line - view.top < rows) {
        const r = lay.lineRect(cur_line - view.top);
        const line = ed.text().line(cur_line);
        canvas.rect(.{ .x = r.x + font.measure(line[0..pos.byte_in_line]), .y = r.y + 1, .w = 2, .h = r.h - 2 }, .{ .fill = colors.caret });
    }

    // drawn last: it covers a line cut off at the bottom
    canvas.rect(lay.status, .{ .fill = colors.status });
    var buf: [64]u8 = undefined;
    const info = std.fmt.bufPrint(&buf, "Ln {d}, Col {d}    {d} lines", .{ pos.line + 1, pos.col + 1, ed.text().lineCount() }) catch "";
    drawText(canvas, font, info, .{ .x = 12, .y = lay.status.y, .w = w - 24, .h = lay.status.h }, false, colors.dim);
}

/// The line and codepoint column a click at `(x, y)` lands on.
fn hit(ed: *const editor.Editor, font: gris.Font, w: f32, h: f32, x: f32, y: f32) ?struct { line: usize, col: usize } {
    const lay = Layout.compute(w, h, font, ed.text().lineCount());
    if (y >= lay.text.h or y < 0) return null;
    const n = @min(ed.viewport().top + @as(usize, @intFromFloat(y / lay.line_h)), ed.text().lineCount() - 1);
    const line = ed.text().line(n);
    // the first column whose right edge is past the click
    var col: usize = 0;
    var i: usize = 0;
    while (i < line.len) : (col += 1) {
        var j = i + 1;
        while (j < line.len and line[j] & 0xC0 == 0x80) j += 1;
        if (lay.text.x + font.measure(line[0..j]) > x) break;
        i = j;
    }
    return .{ .line = n, .col = col };
}

// ---- the loop ----

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;

    var window = try gris.Window.init(gpa, .{ .title = "gris editor", .size = .{ .w = 800, .h = 520 } });
    defer window.deinit();
    var gpu = try gris.Gpu.init(gpa, &window);
    defer gpu.deinit();
    var fonts = try gris.Fonts.init(gpa);
    defer fonts.deinit();
    const font = try fonts.load(.{ .family = "monospace", .size = 13 });

    var ed = editor.Editor.init(gpa);
    defer ed.deinit();
    try ed.load("const std = @import(\"std\");\n\npub fn main() void {\n    std.debug.print(\"héllo, gris\\n\", .{});\n}\n");

    while (window.nextFrame()) |frame| {
        const w = frame.bounds.w;
        const h = frame.bounds.h;
        for (frame.events) |ev| switch (ev) {
            .close => window.close(),
            .key => |k| if (k.action != .release) {
                if (k.mods.ctrl) {
                    if (k.key == .q) window.close();
                } else if (command(k.key)) |cmd| ed.run(cmd);
            },
            .text => |cp| {
                var utf8: [4]u8 = undefined;
                const n = std.unicode.utf8Encode(cp, &utf8) catch continue;
                ed.run(.{ .insert = utf8[0..n] });
            },
            .scroll => |s| ed.run(.{ .scroll_lines = @intFromFloat(-@round(s.delta.y * 3)) }),
            .button => |b| if (b.pressed and b.button == .left) {
                if (hit(&ed, font, w, h, b.pos.x, b.pos.y)) |at| {
                    ed.run(.{ .move_to_line_col = .{ .line = at.line, .col = at.col } });
                }
            },
            .preedit, .focus => {},
        };

        var canvas = gpu.begin(&window) orelse continue;
        defer canvas.end();
        draw(&canvas, font, &ed, w, h);
    }
}

test "typing arrives as events in a headless window, and what is drawn can be read back" {
    var window = gris.Window.init(std.testing.allocator, .{ .headless = true, .size = .{ .w = 64, .h = 48 } }) catch return error.SkipZigTest;
    defer window.deinit();
    var gpu = gris.Gpu.init(std.testing.allocator, &window) catch return error.SkipZigTest;
    defer gpu.deinit();

    window.inject(.{ .text = 'a' });
    const frame = window.nextFrame() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u21, 'a'), frame.events[0].text);

    var canvas = gpu.begin(&window) orelse return error.TestUnexpectedResult;
    canvas.rect(frame.bounds, .{ .fill = gris.Color.rgb(1, 2, 3) });
    canvas.end();

    var pixels: [64 * 48 * 4]u8 = undefined;
    try gpu.readPixels(&window, &pixels);
    try std.testing.expectEqualSlices(u8, &.{ 1, 2, 3, 255 }, pixels[0..4]);
}
