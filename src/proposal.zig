//! The GUI frontend of the editor skeleton, written against gris's public interface: `main` owns the loop. A
//! runnable example (`zig build proposal`). The text and editing are the `editor` module (shared with the TUI in
//! `tui_proposal.zig`); this file is the gris side: mapping its events in, layout, painting, and a loop that
//! `Window.nextFrame` keeps asleep until something changed.
//!
//! Keys: arrows, Home/End, PageUp/PageDown, Backspace, Delete, Enter, Tab, Ctrl+Q quits. Type to insert
//! (including non-ASCII). Click to place the cursor, scroll wheel to scroll. No selection, undo or files yet.
const std = @import("std");
const gris = @import("gris");

const editor = @import("editor");
const viewport = @import("viewport.zig");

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
/// page is as many lines as this view shows.
fn command(k: gris.Key, page: isize) ?editor.Command {
    return switch (k) {
        .left => .move_left,
        .right => .move_right,
        .up => .{ .move_lines = -1 },
        .down => .{ .move_lines = 1 },
        .page_up => .{ .move_lines = -page },
        .page_down => .{ .move_lines = page },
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

fn draw(canvas: *gris.Canvas, font: gris.Font, ed: *const editor.Editor, view: *viewport.Viewport, w: f32, h: f32) void {
    const lay = Layout.compute(w, h, font, ed.buf.lineCount());
    const cur_line = ed.buf.lineOf(ed.cursor);
    view.update(@intFromFloat(@max(1, @floor(lay.text.h / lay.line_h))), cur_line, ed.buf.lineCount());

    canvas.rect(.{ .w = w, .h = h }, .{ .fill = colors.bg });
    canvas.rect(.{ .w = lay.gutter_w, .h = lay.text.h }, .{ .fill = colors.gutter });

    const rows = @min(view.visible + 1, ed.buf.lineCount() -| view.top);
    var num: [16]u8 = undefined;
    for (0..rows) |row| {
        const n = view.top + row;
        const r = lay.lineRect(row);
        if (n == cur_line) canvas.rect(.{ .x = lay.gutter_w, .y = r.y, .w = w - lay.gutter_w, .h = r.h }, .{ .fill = colors.current_line });
        const label = std.fmt.bufPrint(&num, "{d}", .{n + 1}) catch "";
        drawText(canvas, font, label, .{ .y = r.y, .w = lay.gutter_w - font.metrics().cell_width, .h = r.h }, true, if (n == cur_line) colors.text else colors.dim);
        drawText(canvas, font, ed.buf.line(n), r, false, colors.text);
    }

    // the caret, when its line is on screen
    if (cur_line >= view.top and cur_line - view.top < rows) {
        const r = lay.lineRect(cur_line - view.top);
        const line = ed.buf.line(cur_line);
        const upto = ed.cursor - ed.buf.lineStart(cur_line);
        canvas.rect(.{ .x = r.x + font.measure(line[0..upto]), .y = r.y + 1, .w = 2, .h = r.h - 2 }, .{ .fill = colors.caret });
    }

    // drawn last: it covers a line cut off at the bottom
    canvas.rect(lay.status, .{ .fill = colors.status });
    var buf: [64]u8 = undefined;
    const info = std.fmt.bufPrint(&buf, "Ln {d}, Col {d}    {d} lines", .{ cur_line + 1, ed.buf.column(ed.cursor) + 1, ed.buf.lineCount() }) catch "";
    drawText(canvas, font, info, .{ .x = 12, .y = lay.status.y, .w = w - 24, .h = lay.status.h }, false, colors.dim);
}

/// The offset a click at `(x, y)` lands on.
fn hit(ed: *const editor.Editor, view: *const viewport.Viewport, font: gris.Font, w: f32, h: f32, x: f32, y: f32) ?usize {
    const lay = Layout.compute(w, h, font, ed.buf.lineCount());
    if (y >= lay.text.h or y < 0) return null;
    const n = @min(view.top + @as(usize, @intFromFloat(y / lay.line_h)), ed.buf.lineCount() - 1);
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

    var window = try gris.Window.init(gpa, .{ .title = "gris editor", .size = .{ .w = 800, .h = 520 } });
    defer window.deinit();
    var gpu = try gris.Gpu.init(gpa, &window);
    defer gpu.deinit();
    var fonts = try gris.Fonts.init(gpa);
    defer fonts.deinit();
    const font = try fonts.load(.{ .family = "monospace", .size = 13 });

    var view: viewport.Viewport = .{};
    var ed: editor.Editor = .{ .buf = .{ .gpa = gpa } };
    defer ed.buf.deinit();
    try ed.buf.insert(0, "const std = @import(\"std\");\n\npub fn main() void {\n    std.debug.print(\"héllo, gris\\n\", .{});\n}\n");

    while (window.nextFrame()) |frame| {
        const w = frame.bounds.w;
        const h = frame.bounds.h;
        for (frame.events) |ev| switch (ev) {
            .close => window.close(),
            .key => |k| if (k.action != .release) {
                if (k.mods.ctrl) {
                    if (k.key == .q) window.close();
                } else if (command(k.key, view.page())) |cmd| {
                    ed.run(cmd);
                    view.reveal();
                }
            },
            .text => |cp| {
                var utf8: [4]u8 = undefined;
                const n = std.unicode.utf8Encode(cp, &utf8) catch continue;
                ed.run(.{ .insert = utf8[0..n] });
                view.reveal();
            },
            .scroll => |s| view.scrollBy(@intFromFloat(-@round(s.delta.y * 3)), ed.buf.lineCount()),
            .button => |b| if (b.pressed and b.button == .left) {
                if (hit(&ed, &view, font, w, h, b.pos.x, b.pos.y)) |at| {
                    ed.run(.{ .move_to = at });
                    view.reveal();
                }
            },
            .preedit, .focus => {},
        };

        var canvas = gpu.begin(&window) orelse continue;
        defer canvas.end();
        draw(&canvas, font, &ed, &view, w, h);
    }
}
