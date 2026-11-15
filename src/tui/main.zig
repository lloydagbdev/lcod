//! The terminal editor, on libvaxis: `main` owns the loop. Run with `zig build run-tui`. The text and editing are the
//! `editor` module, shared with the desktop editor in `src/desktop/`: this file is the terminal side, mapping libvaxis
//! events in and drawing cells.
//!
//! Keys: arrows, Home/End, PageUp/PageDown, Backspace, Delete, Enter, Tab, Ctrl+Q quits. Type to insert
//! (including non-ASCII). Click to place the cursor, wheel to scroll. No selection, undo or files yet.
const std = @import("std");
const vaxis = @import("vaxis");
const editor = @import("editor");
const keymap = @import("keymap.zig");

/// Restores the terminal before the default panic handler runs.
pub const panic = vaxis.Panic;

/// Logging goes to the terminal the editor is drawing on: keep libvaxis quiet except for warnings.
pub const std_options: std.Options = .{
    .log_scope_levels = &.{.{ .scope = .vaxis, .level = .warn }},
};

const sample = "const std = @import(\"std\");\n\npub fn main() void {\n    std.debug.print(\"héllo, tui\\n\", .{});\n}\n";

/// The direct bindings: the editor core's command for a libvaxis key. The interface owns them (and the shortcuts, like
/// Ctrl+Q); pages and the scroll are the editor's, which knows the view. Shift extends the selection, Alt+Up and
/// Alt+Down add a caret. Everything else is behind the leader (`keymap.zig`).
fn command(key: vaxis.Key) ?editor.Command {
    const none: vaxis.Key.Modifiers = .{};
    const shift: vaxis.Key.Modifiers = .{ .shift = true };
    const alt: vaxis.Key.Modifiers = .{ .alt = true };
    const ctrl: vaxis.Key.Modifiers = .{ .ctrl = true };
    const motions = [_]struct { cp: u21, motion: editor.Motion }{
        .{ .cp = vaxis.Key.left, .motion = .left },
        .{ .cp = vaxis.Key.right, .motion = .right },
        .{ .cp = vaxis.Key.up, .motion = .{ .lines = -1 } },
        .{ .cp = vaxis.Key.down, .motion = .{ .lines = 1 } },
        .{ .cp = vaxis.Key.page_up, .motion = .page_up },
        .{ .cp = vaxis.Key.page_down, .motion = .page_down },
        .{ .cp = vaxis.Key.home, .motion = .line_start },
        .{ .cp = vaxis.Key.end, .motion = .line_end },
    };
    for (motions) |m| {
        if (key.matches(m.cp, none)) return .{ .move = m.motion };
        if (key.matches(m.cp, shift)) return .{ .extend = m.motion };
    }
    if (key.matches(vaxis.Key.up, alt)) return .add_cursor_above;
    if (key.matches(vaxis.Key.down, alt)) return .add_cursor_below;
    if (key.matches('z', ctrl)) return .undo;
    if (key.matches('y', ctrl)) return .redo;
    if (key.matches('a', ctrl)) return .select_all;
    if (key.matches(vaxis.Key.backspace, none)) return .delete_back;
    if (key.matches(vaxis.Key.delete, none)) return .delete_forward;
    if (key.matches(vaxis.Key.enter, none)) return .newline;
    if (key.matches(vaxis.Key.tab, none)) return .tab;
    if (key.matches(vaxis.Key.escape, none)) return .collapse;
    return null;
}

/// Where the text starts: a gutter wide enough for the line numbers.
fn gutterWidth(ed: *const editor.Editor) u16 {
    const digits = @max(3, std.fmt.count("{d}", .{ed.text().lineCount()}));
    return @intCast(digits + 2);
}

/// Cells and slices of text are kept by reference until the next render: anything formatted for a frame
/// is allocated from `frame`, which is reset after the render.
fn draw(win: vaxis.Window, ed: *editor.Editor, chord: *const keymap.Chord, frame: std.mem.Allocator) !void {
    win.clear();
    if (win.width < 8 or win.height < 3) return;

    const text_h: u16 = win.height - 1; // the last row is the status bar
    const pos = ed.position();
    const cur_line = pos.line;
    ed.setViewSize(text_h);
    const view = ed.viewport();
    const gutter = gutterWidth(ed);
    const rows: u16 = @intCast(@min(@as(usize, text_h), ed.text().lineCount() -| view.top));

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
        const content = ed.text().line(n);
        const marks = ed.marks(n);
        // the line in pieces: plain text, and the selected ranges in reverse video
        var pieces: std.ArrayList(vaxis.Segment) = .empty;
        var at: usize = 0;
        for (marks.selected()) |range| {
            if (range.start > at) try pieces.append(frame, .{ .text = content[at..range.start] });
            if (range.end > range.start) try pieces.append(frame, .{ .text = content[range.start..range.end], .style = .{ .reverse = true } });
            at = range.end;
        }
        if (at < content.len or pieces.items.len == 0) try pieces.append(frame, .{ .text = content[at..] });
        _ = line.print(pieces.items, .{ .wrap = .none });
        // the extra carets are cells of their own (the terminal has one real cursor, which the primary caret uses)
        for (marks.extraCarets()) |caret| {
            const next = if (caret < content.len) nextBoundary(content, caret) else caret;
            const cell: []const u8 = if (next > caret) content[caret..next] else " ";
            line.writeCell(win.gwidth(content[0..caret]), 0, .{
                .char = .{ .grapheme = cell, .width = 1 },
                .style = .{ .bg = .{ .index = 3 }, .fg = .{ .index = 0 } },
            });
        }
    }

    const status = win.child(.{ .y_off = text_h, .height = 1 });
    const reverse: vaxis.Style = .{ .reverse = true };
    status.fill(.{ .style = reverse });
    const carets = if (ed.selections().len > 1) try std.fmt.allocPrint(frame, "    {d} carets", .{ed.selections().len}) else "";
    const info = try std.fmt.allocPrint(frame, " Ln {d}, Col {d}    {d} lines{s}{s}{s}", .{
        cur_line + 1,
        pos.col + 1,
        ed.text().lineCount(),
        carets,
        if (ed.isSelecting()) "    SELECT" else "",
        if (ed.isRecording()) "    REC" else "",
    });
    const shown = if (chord.active()) try std.fmt.allocPrint(frame, "{s}    LEADER", .{info}) else info;
    _ = status.print(&.{.{ .text = shown, .style = reverse }}, .{ .wrap = .none });

    if (chord.active()) {
        try drawWhichKey(win, ed, chord, text_h, frame);
        win.hideCursor();
    } else if (cur_line >= view.top and cur_line - view.top < rows) {
        const line = ed.text().line(cur_line);
        win.showCursor(gutter + win.gwidth(line[0..pos.byte_in_line]), @intCast(cur_line - view.top));
    }
}

/// The leader: Alt+K, or Ctrl+K where Alt is awkward in a terminal.
fn isLeader(key: vaxis.Key) bool {
    return key.matches('k', .{ .alt = true }) or key.matches('k', .{ .ctrl = true });
}

/// The letter a key types, for a chord after the leader.
fn typedLetter(key: vaxis.Key) ?u21 {
    const cp: u21 = if (key.text) |t| (if (t.len == 1) t[0] else return null) else key.codepoint;
    return if (cp < 128 and std.ascii.isAlphabetic(@intCast(cp))) cp else null;
}

/// Runs what a chord asked for: an editor action if it applies right now, or a shell action.
fn runBinding(ed: *editor.Editor, binding: keymap.Binding, running: *bool) !void {
    switch (binding) {
        .editor => |id| if (editor.actions.byId(id)) |action| {
            if (ed.available(action.command)) try ed.run(action.command);
        },
        .shell => |s| switch (s) {
            .quit => running.* = false,
        },
    }
}

/// The which-key list: what can follow, at the bottom of the text area. What does not apply right now is dim.
fn drawWhichKey(win: vaxis.Window, ed: *const editor.Editor, chord: *const keymap.Chord, text_h: u16, frame: std.mem.Allocator) !void {
    const entries = chord.entries();
    const height: u16 = @intCast(@min(entries.len + 1, text_h));
    const pop = win.child(.{ .y_off = text_h - height, .height = height });
    pop.clear();
    const reverse: vaxis.Style = .{ .reverse = true };
    var header: std.ArrayList(u8) = .empty;
    try header.appendSlice(frame, " Alt+K");
    for (chord.path()) |k| {
        try header.append(frame, ' ');
        try header.append(frame, k);
    }
    pop.child(.{ .height = 1 }).fill(.{ .style = reverse });
    _ = pop.print(&.{.{ .text = header.items, .style = reverse }}, .{ .wrap = .none });
    for (entries, 0..) |e, i| {
        if (i + 1 >= height) break;
        const applies = if (keymap.actionOf(e)) |a| ed.available(a.command) else true;
        const style: vaxis.Style = .{ .dim = !applies };
        const arrow = if (e.node == .menu) " >" else "";
        const line = try std.fmt.allocPrint(frame, "  {c}  {s}{s}", .{ e.key, keymap.labelOf(e), arrow });
        _ = pop.child(.{ .y_off = @intCast(i + 1), .height = 1 }).print(&.{.{ .text = line, .style = style }}, .{ .wrap = .none });
    }
}

/// The offset just after the codepoint that starts at `at`.
fn nextBoundary(line: []const u8, at: usize) usize {
    var i = at + 1;
    while (i < line.len and line[i] & 0xC0 == 0x80) i += 1;
    return i;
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

    var ed = try editor.Editor.init(gpa);
    defer ed.deinit();
    try ed.load(sample);

    var chord: keymap.Chord = .{};

    var frame_arena: std.heap.ArenaAllocator = .init(gpa);
    defer frame_arena.deinit();

    var running = true;
    while (running) {
        const event = loop.nextEvent() catch break;
        switch (event) {
            .key_press => |key| {
                if (key.matches('q', .{ .ctrl = true })) {
                    running = false;
                } else if (chord.active()) {
                    // after the leader: Esc leaves, Backspace goes up a level, a letter walks the tree
                    if (key.matches(vaxis.Key.escape, .{})) {
                        chord.cancel();
                    } else if (key.matches(vaxis.Key.backspace, .{})) {
                        chord.back();
                    } else if (typedLetter(key)) |letter| {
                        switch (chord.press(letter)) {
                            .pending, .cancelled => {},
                            .run => |binding| try runBinding(&ed, binding, &running),
                        }
                    } else {
                        chord.cancel();
                    }
                } else if (isLeader(key)) {
                    chord.begin();
                } else if (command(key)) |cmd| {
                    try ed.run(cmd);
                } else if (key.text) |text| {
                    // a printable key with no shortcut modifier: the text it types
                    if (!key.mods.ctrl and !key.mods.alt and !key.mods.super and text.len > 0 and text[0] >= 0x20 and text[0] != 0x7f) {
                        try ed.run(.{ .insert = text });
                    }
                }
            },
            .mouse => |mouse| switch (mouse.button) {
                .wheel_up => try ed.run(.{ .scroll_lines = -3 }),
                .wheel_down => try ed.run(.{ .scroll_lines = 3 }),
                .left => if (mouse.type == .press and mouse.row >= 0 and mouse.col >= 0) {
                    const win = vx.window();
                    const row: usize = @intCast(mouse.row);
                    if (row < win.height -| 1) {
                        const gutter = gutterWidth(&ed);
                        const l = @min(ed.viewport().top + row, ed.text().lineCount() - 1);
                        const x: u16 = @intCast(mouse.col);
                        const col = if (x >= gutter) columnAt(win, ed.text().line(l), x - gutter) else 0;
                        const to: editor.Motion = .{ .to_line_col = .{ .line = l, .col = col } };
                        try ed.run(if (mouse.mods.shift) .{ .extend = to } else .{ .move = to });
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
        try draw(vx.window(), &ed, &chord, frame_arena.allocator());
        try vx.render(tty.writer());
    }
}

test {
    _ = @import("keymap.zig");
}
