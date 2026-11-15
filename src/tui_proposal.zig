//! The TUI frontend of the editor skeleton, written against libvaxis: `main` owns the loop. Run with
//! `zig build tui_proposal`. The text and editing are the `editor` module, shared with the GUI in `proposal.zig`: this file is
//! the terminal side, mapping libvaxis events in and drawing cells. Not the main focus; it is kept working to check that the
//! editor core does not depend on either frontend.
//!
//! Keys: arrows, Home/End, PageUp/PageDown, Backspace, Delete, Enter, Tab, Ctrl+Q quits. Type to insert
//! (including non-ASCII). Click to place the cursor, wheel to scroll. No selection, undo or files yet.
const std = @import("std");
const vaxis = @import("vaxis");
const editor = @import("editor");
const viewport = @import("viewport.zig");

/// Restores the terminal before the default panic handler runs.
pub const panic = vaxis.Panic;

/// Logging goes to the terminal the editor is drawing on: keep libvaxis quiet except for warnings.
pub const std_options: std.Options = .{
    .log_scope_levels = &.{.{ .scope = .vaxis, .level = .warn }},
};

const sample = "const std = @import(\"std\");\n\npub fn main() void {\n    std.debug.print(\"héllo, tui\\n\", .{});\n}\n";

/// The keymap: the editor core's command for a libvaxis key. The interface owns it (and the shortcuts, like Ctrl+Q);
/// a page is as many lines as this view shows.
fn command(key: vaxis.Key, page: isize) ?editor.Command {
    const none: vaxis.Key.Modifiers = .{};
    if (key.matches(vaxis.Key.left, none)) return .move_left;
    if (key.matches(vaxis.Key.right, none)) return .move_right;
    if (key.matches(vaxis.Key.up, none)) return .{ .move_lines = -1 };
    if (key.matches(vaxis.Key.down, none)) return .{ .move_lines = 1 };
    if (key.matches(vaxis.Key.page_up, none)) return .{ .move_lines = -page };
    if (key.matches(vaxis.Key.page_down, none)) return .{ .move_lines = page };
    if (key.matches(vaxis.Key.home, none)) return .line_start;
    if (key.matches(vaxis.Key.end, none)) return .line_end;
    if (key.matches(vaxis.Key.backspace, none)) return .delete_back;
    if (key.matches(vaxis.Key.delete, none)) return .delete_forward;
    if (key.matches(vaxis.Key.enter, none)) return .newline;
    if (key.matches(vaxis.Key.tab, none)) return .tab;
    return null;
}

/// Where the text starts: a gutter wide enough for the line numbers.
fn gutterWidth(ed: *const editor.Editor) u16 {
    const digits = @max(3, std.fmt.count("{d}", .{ed.buf.lineCount()}));
    return @intCast(digits + 2);
}

/// Cells and slices of text are kept by reference until the next render: anything formatted for a frame
/// is allocated from `frame`, which is reset after the render.
fn draw(win: vaxis.Window, ed: *const editor.Editor, view: *viewport.Viewport, frame: std.mem.Allocator) !void {
    win.clear();
    if (win.width < 8 or win.height < 3) return;

    const text_h: u16 = win.height - 1; // the last row is the status bar
    const cur_line = ed.buf.lineOf(ed.cursor);
    view.update(text_h, cur_line, ed.buf.lineCount());
    const gutter = gutterWidth(ed);
    const rows: u16 = @intCast(@min(@as(usize, text_h), ed.buf.lineCount() -| view.top));

    for (0..rows) |row_i| {
        const row: i17 = @intCast(row_i);
        const n = view.top + row_i;
        const label = try std.fmt.allocPrint(frame, "{d}", .{n + 1});
        const numbers = win.child(.{ .y_off = row, .width = gutter - 1, .height = 1 });
        _ = numbers.print(
            &.{.{ .text = label, .style = .{ .dim = n != cur_line, .bold = n == cur_line } }},
            .{ .col_offset = gutter - 1 - @as(u16, @intCast(label.len)), .wrap = .none },
        );
        const line = win.child(.{ .x_off = gutter, .y_off = row, .height = 1 });
        _ = line.print(&.{.{ .text = ed.buf.line(n) }}, .{ .wrap = .none });
    }

    const status = win.child(.{ .y_off = text_h, .height = 1 });
    const reverse: vaxis.Style = .{ .reverse = true };
    status.fill(.{ .style = reverse });
    const info = try std.fmt.allocPrint(frame, " Ln {d}, Col {d}    {d} lines", .{
        cur_line + 1,
        ed.buf.column(ed.cursor) + 1,
        ed.buf.lineCount(),
    });
    _ = status.print(&.{.{ .text = info, .style = reverse }}, .{ .wrap = .none });

    if (cur_line >= view.top and cur_line - view.top < rows) {
        const line = ed.buf.line(cur_line);
        const upto = ed.cursor - ed.buf.lineStart(cur_line);
        win.showCursor(gutter + win.gwidth(line[0..upto]), @intCast(cur_line - view.top));
    }
}

/// The codepoint column a click at cell `x` lands on, in `line`.
fn columnAt(win: vaxis.Window, line: []const u8, x: u16) usize {
    var col: usize = 0;
    var i: usize = 0;
    while (i < line.len) {
        var j = i + 1;
        while (j < line.len and line[j] & 0xC0 == 0x80) j += 1;
        if (win.gwidth(line[0..j]) > x) break;
        i = j;
        col += 1;
    }
    return col;
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;

    var tty_buffer: [4096]u8 = undefined;
    var tty = try vaxis.Tty.init(io, &tty_buffer);
    defer tty.deinit();
    var vx = try vaxis.init(io, gpa, init.environ_map, .{});
    defer vx.deinit(gpa, tty.writer());

    var loop: vaxis.Loop(vaxis.Event) = .init(io, &tty, &vx);
    try loop.installResizeHandler();
    defer loop.uninstallResizeHandler();
    try loop.start();
    defer loop.stop();

    try vx.enterAltScreen(tty.writer());
    try vx.queryTerminal(tty.writer(), .fromSeconds(1));
    try vx.setMouseMode(tty.writer(), true);

    var ed: editor.Editor = .{ .buf = .{ .gpa = gpa } };
    defer ed.buf.deinit();
    try ed.buf.insert(0, sample);

    var view: viewport.Viewport = .{};

    var frame_arena: std.heap.ArenaAllocator = .init(gpa);
    defer frame_arena.deinit();

    var running = true;
    while (running) {
        const event = loop.nextEvent() catch break;
        switch (event) {
            .key_press => |key| {
                if (key.matches('q', .{ .ctrl = true })) {
                    running = false;
                } else if (command(key, view.page())) |cmd| {
                    ed.run(cmd);
                    view.reveal();
                } else if (key.text) |text| {
                    // a printable key with no shortcut modifier: the text it types
                    if (!key.mods.ctrl and !key.mods.alt and !key.mods.super and text.len > 0 and text[0] >= 0x20 and text[0] != 0x7f) {
                        ed.run(.{ .insert = text });
                        view.reveal();
                    }
                }
            },
            .mouse => |mouse| switch (mouse.button) {
                .wheel_up => view.scrollBy(-3, ed.buf.lineCount()),
                .wheel_down => view.scrollBy(3, ed.buf.lineCount()),
                .left => if (mouse.type == .press and mouse.row >= 0 and mouse.col >= 0) {
                    const win = vx.window();
                    const row: usize = @intCast(mouse.row);
                    if (row < win.height -| 1) {
                        const gutter = gutterWidth(&ed);
                        const l = @min(view.top + row, ed.buf.lineCount() - 1);
                        const x: u16 = @intCast(mouse.col);
                        const col = if (x >= gutter) columnAt(win, ed.buf.line(l), x - gutter) else 0;
                        ed.run(.{ .move_to_line_col = .{ .line = l, .col = col } });
                        view.reveal();
                    }
                },
                else => {},
            },
            .winsize => |size| try vx.resize(gpa, tty.writer(), size),
            else => {},
        }
        if (!running) break;

        // nothing to draw on until the first window size has arrived
        if (vx.screen.width == 0) continue;
        _ = frame_arena.reset(.retain_capacity);
        try draw(vx.window(), &ed, &view, frame_arena.allocator());
        try vx.render(tty.writer());
    }
}
