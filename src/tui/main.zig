//! The terminal editor, on libvaxis: `main` owns the loop. Run with `zig build run-tui`. The text and editing are the
//! `editor` module, shared with the desktop editor in `src/desktop/`: this file is the terminal side, mapping libvaxis
//! events in and drawing cells.
//!
//! Keys: arrows, Home/End, PageUp/PageDown, Backspace, Delete, Enter, Tab, Ctrl+Q quits. Type to insert
//! (including non-ASCII). Click to place the cursor, wheel to scroll. No selection, undo or files yet.
const std = @import("std");
const vaxis = @import("vaxis");
const editor = @import("editor");
const keymap = @import("keymap");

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
fn gutterWidth(total_lines: usize) u16 {
    const digits = @max(3, std.fmt.count("{d}", .{total_lines}));
    return @intCast(digits + 2);
}

/// Brings the snapshot up to date for a terminal of this height: all rows but the status bar.
fn refresh(ed: *editor.Buffer, snap: *editor.Snapshot, win_height: u16) !void {
    _ = try snap.update(ed, win_height -| 1, 0);
}

/// Cells and slices of text are kept by reference until the next render: anything formatted for a frame
/// is allocated from `frame`, which is reset after the render.
fn draw(win: vaxis.Window, ws: *editor.Workspace, snap: *editor.Snapshot, chord: *const keymap.Chord, picker: *const keymap.Picker, frame: std.mem.Allocator) !void {
    win.clear();
    if (win.width < 8 or win.height < 3) return;

    const text_h: u16 = win.height - 1; // the last row is the status bar
    try refresh(ws.current(), snap, win.height);
    const pos = snap.position;
    const cur_line = pos.line;
    const gutter = gutterWidth(snap.total_lines);

    for (snap.rows(), 0..) |snap_row, row_i| {
        const row: i17 = @intCast(row_i);
        const n = snap_row.line;
        const label = try std.fmt.allocPrint(frame, "{d}", .{n + 1});
        const numbers = win.child(.{ .y_off = row, .width = gutter - 1, .height = 1 });
        _ = numbers.print(
            &.{.{ .text = label, .style = .{ .dim = n != cur_line, .bold = n == cur_line } }},
            .{ .col_offset = gutter - 1 - @as(u16, @intCast(label.len)), .wrap = .none },
        );
        const line = win.child(.{ .x_off = gutter, .y_off = row, .height = 1 });
        const content = snap_row.text;
        // the line in pieces: plain text, and the selected ranges in reverse video
        var pieces: std.ArrayList(vaxis.Segment) = .empty;
        var at: usize = 0;
        for (snap_row.ranges) |range| {
            if (range.start > at) try pieces.append(frame, .{ .text = content[at..range.start] });
            if (range.end > range.start) try pieces.append(frame, .{ .text = content[range.start..range.end], .style = .{ .reverse = true } });
            at = range.end;
        }
        if (at < content.len or pieces.items.len == 0) try pieces.append(frame, .{ .text = content[at..] });
        _ = line.print(pieces.items, .{ .wrap = .none });
        // the extra carets are cells of their own (the terminal has one real cursor, which the primary caret uses)
        for (snap_row.carets) |caret| {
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
    const carets = if (snap.selection_count > 1) try std.fmt.allocPrint(frame, "    {d} carets", .{snap.selection_count}) else "";
    const which = try std.fmt.allocPrint(frame, " {s}{s}{s}  ", .{
        ws.currentName(),
        if (ws.current().isDirty()) "*" else "",
        if (ws.count() > 1) try std.fmt.allocPrint(frame, "  [{d}/{d}]", .{ ws.currentIndex() + 1, ws.count() }) else "",
    });
    const info = try std.fmt.allocPrint(frame, "{s}Ln {d}, Col {d}    {d} lines{s}{s}{s}", .{
        which,
        cur_line + 1,
        pos.col + 1,
        snap.total_lines,
        carets,
        if (snap.selecting) "    SELECT" else "",
        if (snap.recording) "    REC" else "",
    });
    const shown = if (chord.active()) try std.fmt.allocPrint(frame, "{s}    LEADER", .{info}) else info;
    _ = status.print(&.{.{ .text = shown, .style = reverse }}, .{ .wrap = .none });

    if (picker.open) {
        try drawPicker(win, picker, text_h, frame);
        win.hideCursor();
    } else if (chord.active()) {
        try drawWhichKey(win, ws, chord, text_h, frame);
        win.hideCursor();
    } else for (snap.rows(), 0..) |snap_row, row_i| {
        if (snap_row.primary) |at| {
            win.showCursor(gutter + win.gwidth(snap_row.text[0..at]), @intCast(row_i));
            break;
        }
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
fn runBinding(gpa: std.mem.Allocator, ws: *editor.Workspace, picker: *keymap.Picker, binding: keymap.Binding, running: *bool) !void {
    switch (binding) {
        .editor => |id| if (editor.actions.byId(id)) |action| {
            if (ws.available(action.command)) try ws.run(action.command);
        },
        .shell => |s| switch (s) {
            .quit => running.* = false,
            .buffer_list => try picker.show(gpa, ws),
        },
    }
}

/// The which-key list: what can follow, at the bottom of the text area. What does not apply right now is dim.
fn drawWhichKey(win: vaxis.Window, ws: *const editor.Workspace, chord: *const keymap.Chord, text_h: u16, frame: std.mem.Allocator) !void {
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
        const applies = if (keymap.actionOf(e)) |a| ws.available(a.command) else true;
        const style: vaxis.Style = .{ .dim = !applies };
        const arrow = if (e.node == .menu) " >" else "";
        const line = try std.fmt.allocPrint(frame, "  {c}  {s}{s}", .{ e.key, keymap.labelOf(e), arrow });
        _ = pop.child(.{ .y_off = @intCast(i + 1), .height = 1 }).print(&.{.{ .text = line, .style = style }}, .{ .wrap = .none });
    }
}

/// The buffer picker: the host's own list over what the workspace reports, at the bottom of the text area. The selected
/// row is in reverse video; `*` marks a modified buffer.
fn drawPicker(win: vaxis.Window, picker: *const keymap.Picker, text_h: u16, frame: std.mem.Allocator) !void {
    const height: u16 = @intCast(@min(picker.items.len + 1, text_h));
    const pop = win.child(.{ .y_off = text_h - height, .height = height });
    pop.clear();
    const reverse: vaxis.Style = .{ .reverse = true };
    pop.child(.{ .height = 1 }).fill(.{ .style = reverse });
    _ = pop.print(&.{.{ .text = " Buffers   Up/Down, Enter, Esc", .style = reverse }}, .{ .wrap = .none });
    for (picker.items, 0..) |item, i| {
        if (i + 1 >= height) break;
        const here = if (item.current) "  (current)" else "";
        const line = try std.fmt.allocPrint(frame, " {s}{s}  {d} lines{s}", .{ item.name, if (item.dirty) " *" else "", item.lines, here });
        const style: vaxis.Style = if (i == picker.selected) reverse else .{};
        const row = pop.child(.{ .y_off = @intCast(i + 1), .height = 1 });
        if (i == picker.selected) row.fill(.{ .style = reverse });
        _ = row.print(&.{.{ .text = line, .style = style }}, .{ .wrap = .none });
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

    var ws = try editor.Workspace.init(gpa, "sample.zig", sample);
    defer ws.deinit();

    var picker: keymap.Picker = .{};
    defer picker.hide(gpa);
    var chord: keymap.Chord = .{};
    var snap = editor.Snapshot.init(gpa);
    defer snap.deinit();

    var frame_arena: std.heap.ArenaAllocator = .init(gpa);
    defer frame_arena.deinit();

    var running = true;
    while (running) {
        const event = loop.nextEvent() catch break;
        switch (event) {
            .key_press => |key| {
                if (key.matches('q', .{ .ctrl = true })) {
                    running = false;
                } else if (picker.open) {
                    // the buffer picker: Up and Down move, Enter switches to the selected buffer, Esc leaves
                    if (key.matches(vaxis.Key.escape, .{})) {
                        picker.hide(gpa);
                    } else if (key.matches(vaxis.Key.up, .{})) {
                        picker.move(-1);
                    } else if (key.matches(vaxis.Key.down, .{})) {
                        picker.move(1);
                    } else if (key.matches(vaxis.Key.enter, .{})) {
                        if (picker.chosen()) |id| try ws.run(.{ .buffer = .{ .switch_to = id } });
                        picker.hide(gpa);
                    }
                } else if (chord.active()) {
                    // after the leader: Esc leaves, Backspace goes up a level, a letter walks the tree
                    if (key.matches(vaxis.Key.escape, .{})) {
                        chord.cancel();
                    } else if (key.matches(vaxis.Key.backspace, .{})) {
                        chord.back();
                    } else if (typedLetter(key)) |letter| {
                        switch (chord.press(letter)) {
                            .pending, .cancelled => {},
                            .run => |binding| try runBinding(gpa, &ws, &picker, binding, &running),
                        }
                    } else {
                        chord.cancel();
                    }
                } else if (isLeader(key)) {
                    chord.begin();
                } else if (command(key)) |cmd| {
                    try ws.run(cmd);
                } else if (key.text) |text| {
                    // a printable key with no shortcut modifier: the text it types
                    if (!key.mods.ctrl and !key.mods.alt and !key.mods.super and text.len > 0 and text[0] >= 0x20 and text[0] != 0x7f) {
                        try ws.run(.{ .insert = text });
                    }
                }
            },
            .mouse => |mouse| switch (mouse.button) {
                .wheel_up => try ws.run(.{ .scroll_lines = -3 }),
                .wheel_down => try ws.run(.{ .scroll_lines = 3 }),
                .left => if (mouse.type == .press and mouse.row >= 0 and mouse.col >= 0) {
                    const win = vx.window();
                    const row: usize = @intCast(mouse.row);
                    try refresh(ws.current(), &snap, win.height); // the rows as they are now, after the keys in this batch
                    if (row < win.height -| 1 and snap.rows().len > 0) {
                        const gutter = gutterWidth(snap.total_lines);
                        const clicked = snap.rows()[@min(row, snap.rows().len - 1)];
                        const x: u16 = @intCast(mouse.col);
                        const col = if (x >= gutter) columnAt(win, clicked.text, x - gutter) else 0;
                        const to: editor.Motion = .{ .to_line_col = .{ .line = clicked.line, .col = col } };
                        try ws.run(if (mouse.mods.shift) .{ .extend = to } else .{ .move = to });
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
        try draw(vx.window(), &ws, &snap, &chord, &picker, frame_arena.allocator());
        try vx.render(tty.writer());
    }
}
