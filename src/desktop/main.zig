//! The desktop editor, on gris: `main` owns the loop. The text and editing are the `editor` module, shared with the
//! terminal editor in `src/tui/`; this file is the gris side: mapping its events in, layout, painting, and a loop that
//! `Window.nextFrame` keeps asleep until something changed.
//!
//! Keys: arrows, Home/End, PageUp/PageDown, Backspace, Delete, Enter, Tab, Ctrl+Q quits. Type to insert
//! (including non-ASCII). Click to place the cursor, scroll wheel to scroll. No selection, undo or files yet.
const std = @import("std");
const gris = @import("gris");

const editor = @import("editor");
const keymap = @import("keymap");

const colors = struct {
    const bg = gris.Color.rgb(28, 30, 38);
    const gutter = gris.Color.rgb(24, 26, 33);
    const status = gris.Color.rgb(34, 36, 44);
    const popup = gris.Color.rgb(20, 22, 28);
    const current_line = gris.Color.rgb(36, 39, 49);
    const text = gris.Color.rgb(200, 205, 215);
    const dim = gris.Color.rgb(110, 115, 128);
    const caret = gris.Color.rgb(86, 156, 214);
    const caret_extra = gris.Color.rgb(224, 146, 78);
    const selection = gris.Color.rgb(52, 74, 120);
};

/// The direct bindings: the editor core's command for a gris key. The interface owns them (and the shortcuts, like
/// Ctrl+Q); pages and the scroll are the editor's, which knows the view. Shift extends the selection, Alt+Up and
/// Alt+Down add a caret. Everything else is behind the leader (`src/keymap/`).
fn command(key: gris.Key, mods: gris.Mods) ?editor.Command {
    const motion: ?editor.Motion = switch (key) {
        .left => .left,
        .right => .right,
        .up => .{ .lines = -1 },
        .down => .{ .lines = 1 },
        .page_up => .page_up,
        .page_down => .page_down,
        .home => .line_start,
        .end => .line_end,
        else => null,
    };
    if (mods.alt) switch (key) {
        .up => return .add_cursor_above,
        .down => return .add_cursor_below,
        else => return null,
    };
    if (mods.ctrl) return switch (key) {
        .z => .undo,
        .y => .redo,
        .a => .select_all,
        else => null,
    };
    if (motion) |m| return if (mods.shift) .{ .extend = m } else .{ .move = m };
    return switch (key) {
        .backspace => .delete_back,
        .delete => .delete_forward,
        .enter => .newline,
        .tab => .tab,
        .escape => .collapse,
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

/// A caret at byte `at` of `line`, drawn on the row `r`.
fn drawCaret(canvas: *gris.Canvas, font: gris.Font, line: []const u8, r: gris.Rect, at: usize, color: gris.Color) void {
    canvas.rect(.{ .x = r.x + font.measure(line[0..at]), .y = r.y + 1, .w = 2, .h = r.h - 2 }, .{ .fill = color });
}

/// The leader: Alt+K, or Ctrl+K as a fallback.
fn isLeader(key: gris.Key, mods: gris.Mods) bool {
    return key == .k and (mods.alt or mods.ctrl);
}

/// The letter a key types, for a chord after the leader: what it types on the user's layout (`char`), so a chord means
/// the same on a Spanish or a German keyboard; the key's own name only when the platform reports no character.
fn letterOf(key: gris.Key, char: u21) ?u21 {
    if (char < 128 and std.ascii.isAlphabetic(@intCast(char))) return char;
    const name = @tagName(key);
    return if (name.len == 1 and std.ascii.isAlphabetic(name[0])) name[0] else null;
}

/// Runs what a chord asked for: an editor action if it applies right now, or a shell action.
fn runBinding(ed: *editor.Editor, binding: keymap.Binding, quit: *bool) !void {
    switch (binding) {
        .editor => |id| if (editor.actions.byId(id)) |action| {
            if (ed.available(action.command)) try ed.run(action.command);
        },
        .shell => |s| switch (s) {
            .quit => quit.* = true,
        },
    }
}

/// One key press: Ctrl+Q quits; the leader opens the which-key list; while it is open a letter walks the chord tree
/// (Esc leaves, Backspace goes up a level); otherwise the direct bindings.
fn handleKey(ed: *editor.Editor, chord: *keymap.Chord, key: gris.Key, char: u21, mods: gris.Mods, quit: *bool) !void {
    if (mods.ctrl and key == .q) {
        quit.* = true;
        return;
    }
    if (chord.active()) {
        if (key == .escape) {
            chord.cancel();
        } else if (key == .backspace) {
            chord.back();
        } else if (letterOf(key, char)) |letter| {
            switch (chord.press(letter)) {
                .pending, .cancelled => {},
                .run => |binding| try runBinding(ed, binding, quit),
            }
        } else {
            chord.cancel();
        }
        return;
    }
    if (isLeader(key, mods)) {
        chord.begin();
        return;
    }
    if (command(key, mods)) |cmd| try ed.run(cmd);
}

/// The which-key list: what can follow the leader, at the bottom of the text area. What does not apply right now is dim.
fn drawWhichKey(canvas: *gris.Canvas, font: gris.Font, ed: *const editor.Editor, chord: *const keymap.Chord, lay: Layout, w: f32) void {
    const entries = chord.entries();
    const rows = @min(entries.len + 1, @as(usize, @intFromFloat(@floor(lay.text.h / lay.line_h))));
    const height = @as(f32, @floatFromInt(rows)) * lay.line_h;
    const top = lay.text.h - height;
    canvas.rect(.{ .x = 0, .y = top, .w = w, .h = height }, .{ .fill = colors.popup });

    var header: [48]u8 = undefined;
    var len: usize = 0;
    const lead = " Alt+K";
    @memcpy(header[0..lead.len], lead);
    len = lead.len;
    for (chord.path()) |k| {
        header[len] = ' ';
        header[len + 1] = k;
        len += 2;
    }
    const bar: gris.Rect = .{ .x = 0, .y = top, .w = w, .h = lay.line_h };
    canvas.rect(bar, .{ .fill = colors.status });
    drawText(canvas, font, header[0..len], bar, false, colors.text);

    for (entries, 0..) |e, i| {
        if (i + 1 >= rows) break;
        const applies = if (keymap.actionOf(e)) |a| ed.available(a.command) else true;
        var line: [96]u8 = undefined;
        const text = std.fmt.bufPrint(&line, "  {c}  {s}{s}", .{ e.key, keymap.labelOf(e), if (e.node == .menu) " >" else "" }) catch "";
        const row: gris.Rect = .{ .x = 0, .y = top + @as(f32, @floatFromInt(i + 1)) * lay.line_h, .w = w, .h = lay.line_h };
        drawText(canvas, font, text, row, false, if (applies) colors.text else colors.dim);
    }
}

/// One line of text in `r`, centered vertically, aligned to its left or right edge.
fn drawText(canvas: *gris.Canvas, font: gris.Font, s: []const u8, r: gris.Rect, right: bool, color: gris.Color) void {
    const m = font.metrics();
    const baseline = r.y + (r.h - (m.ascent + m.descent)) / 2 + m.ascent;
    const x = if (right) r.x + r.w - font.measure(s) else r.x;
    _ = canvas.text(font, s, .{ .x = x, .y = baseline }, color);
}

/// Lays the view out for this window and brings the snapshot up to date: the rows that fit, and one more that shows
/// in part. The gutter's width depends on the number of lines, which the snapshot knows, so the rows are counted first.
fn refresh(ed: *editor.Editor, snap: *editor.Snapshot, font: gris.Font, w: f32, h: f32) !Layout {
    const probe = Layout.compute(w, h, font, 1);
    _ = try snap.update(ed, @intFromFloat(@max(1, @floor(probe.text.h / probe.line_h))), 1);
    return Layout.compute(w, h, font, snap.total_lines);
}

fn draw(canvas: *gris.Canvas, font: gris.Font, ed: *editor.Editor, snap: *editor.Snapshot, chord: *const keymap.Chord, w: f32, h: f32) !void {
    const lay = try refresh(ed, snap, font, w, h);
    const pos = snap.position;
    const cur_line = pos.line;

    canvas.rect(.{ .w = w, .h = h }, .{ .fill = colors.bg });
    canvas.rect(.{ .w = lay.gutter_w, .h = lay.text.h }, .{ .fill = colors.gutter });

    var num: [16]u8 = undefined;
    for (snap.rows(), 0..) |snap_row, row| {
        const n = snap_row.line;
        const r = lay.lineRect(row);
        if (n == cur_line) canvas.rect(.{ .x = lay.gutter_w, .y = r.y, .w = w - lay.gutter_w, .h = r.h }, .{ .fill = colors.current_line });
        const label = std.fmt.bufPrint(&num, "{d}", .{n + 1}) catch "";
        drawText(canvas, font, label, .{ .y = r.y, .w = lay.gutter_w - font.metrics().cell_width, .h = r.h }, true, if (n == cur_line) colors.text else colors.dim);
        const line = snap_row.text;
        for (snap_row.ranges) |range| {
            const x0 = r.x + font.measure(line[0..range.start]);
            const x1 = r.x + font.measure(line[0..range.end]);
            canvas.rect(.{ .x = x0, .y = r.y, .w = @max(x1 - x0, 1), .h = r.h }, .{ .fill = colors.selection });
        }
        drawText(canvas, font, line, r, false, colors.text);
        for (snap_row.carets) |at| drawCaret(canvas, font, line, r, at, colors.caret_extra);
        if (snap_row.primary) |at| drawCaret(canvas, font, line, r, at, colors.caret);
    }

    if (chord.active()) drawWhichKey(canvas, font, ed, chord, lay, w);

    // drawn last: it covers a line cut off at the bottom
    canvas.rect(lay.status, .{ .fill = colors.status });
    var carets_buf: [24]u8 = undefined;
    const carets = if (snap.selection_count > 1) std.fmt.bufPrint(&carets_buf, "    {d} carets", .{snap.selection_count}) catch "" else "";
    var buf: [128]u8 = undefined;
    const info = std.fmt.bufPrint(&buf, "Ln {d}, Col {d}    {d} lines{s}{s}{s}{s}", .{
        pos.line + 1,
        pos.col + 1,
        snap.total_lines,
        carets,
        if (snap.selecting) "    SELECT" else "",
        if (snap.recording) "    REC" else "",
        if (chord.active()) "    LEADER" else "",
    }) catch "";
    drawText(canvas, font, info, .{ .x = 12, .y = lay.status.y, .w = w - 24, .h = lay.status.h }, false, colors.dim);
}

/// The line and codepoint column a click at `(x, y)` lands on.
fn hit(snap: *const editor.Snapshot, font: gris.Font, w: f32, h: f32, x: f32, y: f32) ?struct { line: usize, col: usize } {
    const lay = Layout.compute(w, h, font, snap.total_lines);
    if (y >= lay.text.h or y < 0 or snap.rows().len == 0) return null;
    const row = snap.rows()[@min(@as(usize, @intFromFloat(y / lay.line_h)), snap.rows().len - 1)];
    const line = row.text;
    // the first column whose right edge is past the click
    var col: usize = 0;
    var i: usize = 0;
    while (i < line.len) : (col += 1) {
        var j = i + 1;
        while (j < line.len and line[j] & 0xC0 == 0x80) j += 1;
        if (lay.text.x + font.measure(line[0..j]) > x) break;
        i = j;
    }
    return .{ .line = row.line, .col = col };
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

    var ed = try editor.Editor.init(gpa);
    defer ed.deinit();
    var chord: keymap.Chord = .{};
    var snap = editor.Snapshot.init(gpa);
    defer snap.deinit();
    var quit = false;
    try ed.load("const std = @import(\"std\");\n\npub fn main() void {\n    std.debug.print(\"héllo, gris\\n\", .{});\n}\n");

    while (window.nextFrame()) |frame| {
        const w = frame.bounds.w;
        const h = frame.bounds.h;
        var drop_text = false;
        for (frame.events) |ev| switch (ev) {
            .close => window.close(),
            .key => |k| if (k.action != .release) {
                // a chord is not typing: drop the text a platform may also report for it
                const in_chord = chord.active();
                try handleKey(&ed, &chord, k.key, k.char, k.mods, &quit);
                if (in_chord or chord.active() or k.mods.ctrl or k.mods.alt) drop_text = true;
            },
            .text => |cp| {
                if (drop_text or chord.active()) continue;
                var utf8: [4]u8 = undefined;
                const n = std.unicode.utf8Encode(cp, &utf8) catch continue;
                try ed.run(.{ .insert = utf8[0..n] });
            },
            .scroll => |s| try ed.run(.{ .scroll_lines = @intFromFloat(-@round(s.delta.y * 3)) }),
            .button => |b| if (b.pressed and b.button == .left) {
                _ = try refresh(&ed, &snap, font, w, h); // the rows as they are now, after the keys in this batch
                if (hit(&snap, font, w, h, b.pos.x, b.pos.y)) |at| {
                    const to: editor.Motion = .{ .to_line_col = .{ .line = at.line, .col = at.col } };
                    try ed.run(if (b.mods.shift) .{ .extend = to } else .{ .move = to });
                }
            },
            .preedit, .focus => {},
        };

        if (quit) window.close();

        var canvas = gpu.begin(&window) orelse continue;
        defer canvas.end();
        try draw(&canvas, font, &ed, &snap, &chord, w, h);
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

test "a selection and the carets are drawn in their own colors (headless)" {
    const gpa = std.testing.allocator;
    var window = gris.Window.init(gpa, .{ .headless = true, .size = .{ .w = 320, .h = 120 } }) catch return error.SkipZigTest;
    defer window.deinit();
    var gpu = gris.Gpu.init(gpa, &window) catch return error.SkipZigTest;
    defer gpu.deinit();
    var fonts = gris.Fonts.init(gpa) catch return error.SkipZigTest;
    defer fonts.deinit();
    const font = fonts.load(.{ .family = "monospace", .size = 13 }) catch return error.SkipZigTest;

    var ed = try editor.Editor.init(gpa);
    defer ed.deinit();
    try ed.load("abcdef\nabcdef");
    try ed.run(.{ .move = .right });
    try ed.run(.{ .extend = .right });
    try ed.run(.{ .extend = .right }); // "bc" selected on line 1, its head after the c
    try ed.run(.add_cursor_below); // the primary caret goes to line 2, after the c

    const frame = window.nextFrame() orelse return error.TestUnexpectedResult;
    var canvas = gpu.begin(&window) orelse return error.TestUnexpectedResult;
    const idle: keymap.Chord = .{};
    var snap = editor.Snapshot.init(gpa);
    defer snap.deinit();
    try draw(&canvas, font, &ed, &snap, &idle, frame.bounds.w, frame.bounds.h);
    canvas.end();

    var pixels: [320 * 120 * 4]u8 = undefined;
    try gpu.readPixels(&window, &pixels);
    const lay = Layout.compute(frame.bounds.w, frame.bounds.h, font, 2);
    const first = lay.lineRect(0);
    const second = lay.lineRect(1);

    // the middle of the selected "bc", on the row's top edge (no glyph reaches it)
    const mid = first.x + (font.measure("a") + font.measure("abc")) / 2;
    try expectPixel(&pixels, mid, first.y + 1, colors.selection);
    // the extra caret, at the head of the selection, and the primary caret on the next line
    try expectPixel(&pixels, first.x + font.measure("abc") + 1, first.y + first.h / 2, colors.caret_extra);
    try expectPixel(&pixels, second.x + font.measure("abc") + 1, second.y + second.h / 2, colors.caret);
}

fn expectPixel(pixels: []const u8, x: f32, y: f32, want: gris.Color) !void {
    const i = (@as(usize, @intFromFloat(y)) * 320 + @as(usize, @intFromFloat(x))) * 4;
    try std.testing.expectEqualSlices(u8, &.{ want.r, want.g, want.b }, pixels[i..][0..3]);
}

test "the leader walks the chord tree, and an action runs only when it applies" {
    var ed = try editor.Editor.init(std.testing.allocator);
    defer ed.deinit();
    try ed.load("hello");
    var chord: keymap.Chord = .{};
    var quit = false;

    // upper case with nothing selected: the chord completes and nothing happens
    try handleKey(&ed, &chord, .k, 'k', .{ .alt = true }, &quit);
    try std.testing.expect(chord.active());
    try handleKey(&ed, &chord, .c, 'c', .{}, &quit);
    try handleKey(&ed, &chord, .u, 'u', .{}, &quit);
    try std.testing.expect(!chord.active());
    try std.testing.expectEqualStrings("hello", ed.text().bytes.items);

    try ed.run(.select_all);
    try handleKey(&ed, &chord, .k, 'k', .{ .ctrl = true }, &quit); // the fallback leader
    try handleKey(&ed, &chord, .c, 'c', .{}, &quit);
    try handleKey(&ed, &chord, .u, 'u', .{}, &quit);
    try std.testing.expectEqualStrings("HELLO", ed.text().bytes.items);
}

test "a chord goes by the character a key types, so it means the same on another layout" {
    var ed = try editor.Editor.init(std.testing.allocator);
    defer ed.deinit();
    try ed.load("hi");
    var chord: keymap.Chord = .{};
    var quit = false;
    try ed.run(.{ .insert = "x" });
    try ed.run(.undo);

    // a German layout: the key in the Z position types y. The chord is leader, y: redo.
    try handleKey(&ed, &chord, .k, 'k', .{ .alt = true }, &quit);
    try handleKey(&ed, &chord, .z, 'y', .{}, &quit);
    try std.testing.expectEqualStrings("xhi", ed.text().bytes.items);
}

test "Esc leaves the chord without collapsing the carets, and the leader's quit is a shell action" {
    var ed = try editor.Editor.init(std.testing.allocator);
    defer ed.deinit();
    try ed.load("a\nb");
    try ed.run(.add_cursor_below);
    var chord: keymap.Chord = .{};
    var quit = false;

    try handleKey(&ed, &chord, .k, 'k', .{ .alt = true }, &quit);
    try handleKey(&ed, &chord, .escape, 0, .{}, &quit);
    try std.testing.expect(!chord.active());
    try std.testing.expectEqual(@as(usize, 2), ed.selections().len); // Esc was the chord's, not the editor's

    try handleKey(&ed, &chord, .k, 'k', .{ .alt = true }, &quit);
    try handleKey(&ed, &chord, .q, 'q', .{}, &quit);
    try std.testing.expect(quit);
}

test "the which-key list is drawn over the text while the leader is open (headless)" {
    const gpa = std.testing.allocator;
    var window = gris.Window.init(gpa, .{ .headless = true, .size = .{ .w = 320, .h = 420 } }) catch return error.SkipZigTest;
    defer window.deinit();
    var gpu = gris.Gpu.init(gpa, &window) catch return error.SkipZigTest;
    defer gpu.deinit();
    var fonts = gris.Fonts.init(gpa) catch return error.SkipZigTest;
    defer fonts.deinit();
    const font = fonts.load(.{ .family = "monospace", .size = 13 }) catch return error.SkipZigTest;

    var ed = try editor.Editor.init(gpa);
    defer ed.deinit();
    try ed.load("abc");
    var chord: keymap.Chord = .{};
    const frame = window.nextFrame() orelse return error.TestUnexpectedResult;
    const lay = Layout.compute(frame.bounds.w, frame.bounds.h, font, 1);
    // a point at the far right of the second popup row: no glyph reaches it
    const x = frame.bounds.w - 4;
    // the list is a header row and one row per entry, bottom-aligned above the status bar
    const y = lay.text.h - @as(f32, @floatFromInt(keymap.root.len + 1)) * lay.line_h + 1.5 * lay.line_h;

    var pixels: [320 * 420 * 4]u8 = undefined;
    var snap = editor.Snapshot.init(gpa);
    defer snap.deinit();
    for ([_]bool{ false, true }) |open| {
        if (open) chord.begin();
        var canvas = gpu.begin(&window) orelse return error.TestUnexpectedResult;
        try draw(&canvas, font, &ed, &snap, &chord, frame.bounds.w, frame.bounds.h);
        canvas.end();
        try gpu.readPixels(&window, &pixels);
        const i = (@as(usize, @intFromFloat(y)) * 320 + @as(usize, @intFromFloat(x))) * 4;
        const want = if (open) colors.popup else colors.bg;
        try std.testing.expectEqualSlices(u8, &.{ want.r, want.g, want.b }, pixels[i..][0..3]);
    }
}
