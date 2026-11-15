//! The desktop editor, on gris: `main` owns the loop. The text and editing are the `editor` module, shared with the
//! terminal editor in `src/tui/`; this file is the gris side: mapping its events in, layout, painting, and a loop that
//! `Window.nextFrame` keeps asleep until something changed.
//!
//! Keys: arrows, Home/End, PageUp/PageDown, Backspace, Delete, Enter, Tab, Ctrl+Q quits. Type to insert
//! (including non-ASCII). Click to place the cursor, scroll wheel to scroll. Ctrl+S saves, Ctrl+O opens the file picker;
//! the rest of the file actions are behind the leader (Alt+K f ...). `fugon [files...]` opens the files given.
//!
//! Files are the core's, as in the terminal editor: this file only asks (`editor.Runtime`) and shows what comes back. The
//! pickers, the prompt, the quit guard and the status message are the shared `keymap.Ui`; the runtime looks at the disk
//! on a timer the window gives (`requestFrameAfter`), with no thread.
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
    const warn = gris.Color.rgb(224, 146, 78);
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

/// One key press, by who has the keys: the prompt or a picker, a chord in progress, or the editor. The pickers, the
/// prompt, the chords and the quit guard are the shared `keymap.Ui`; this translates gris's keys.
fn handleKey(gpa: std.mem.Allocator, rt: *editor.Runtime, ui: *keymap.Ui, key: gris.Key, char: u21, mods: gris.Mods) !void {
    const was_armed = ui.beginKey(isLeader(key, mods));
    const ws = rt.ws;
    if (mods.ctrl and key == .q) {
        try ui.quitKey(gpa, ws, was_armed);
    } else if (ui.modal()) {
        // text reaches a picker or the prompt as `.text` events (`handleText`); these are the keys that are not text
        if (nav(key, mods)) |n| _ = try ui.modalKey(gpa, rt, n);
    } else if (ui.chord.active()) {
        if (key == .escape) {
            ui.chord.cancel();
        } else if (key == .backspace) {
            ui.chord.back();
        } else if (letterOf(key, char)) |letter| {
            try ui.chordLetter(gpa, rt, letter);
        } else {
            ui.chord.cancel();
        }
    } else if (isLeader(key, mods)) {
        ui.chord.begin();
    } else if (mods.ctrl and key == .s) {
        try rt.run(.{ .file = .save });
    } else if (mods.ctrl and key == .o) {
        try ui.openFilePicker(gpa, rt);
    } else if (command(key, mods)) |cmd| {
        try ws.run(cmd);
    }
}

/// The keys a picker or the prompt understands, from gris's.
fn nav(key: gris.Key, mods: gris.Mods) ?keymap.Ui.Nav {
    if (mods.ctrl) return switch (key) {
        .a => .home,
        .e => .end,
        .u => .kill_line,
        else => null,
    };
    return switch (key) {
        .escape => .escape,
        .enter => .enter,
        .backspace => .backspace,
        .delete => .delete,
        .up => .up,
        .down => .down,
        .left => .left,
        .right => .right,
        .home => .home,
        .end => .end,
        .page_up => .page_up,
        .page_down => .page_down,
        else => null,
    };
}

/// Typed text (a `.text` event): into the prompt or the file picker when one is open, else into the buffer. A chord's
/// letters are not typing.
fn handleText(gpa: std.mem.Allocator, rt: *editor.Runtime, ui: *keymap.Ui, cp: u21) !void {
    if (ui.chord.active()) return;
    var utf8: [4]u8 = undefined;
    const n = std.unicode.utf8Encode(cp, &utf8) catch return;
    if (ui.modal()) {
        _ = try ui.modalKey(gpa, rt, .{ .text = utf8[0..n] });
    } else {
        try rt.ws.run(.{ .insert = utf8[0..n] });
    }
}

/// The which-key list: what can follow the leader, at the bottom of the text area. What does not apply right now is dim.
fn drawWhichKey(canvas: *gris.Canvas, font: gris.Font, ws: *const editor.Workspace, chord: *const keymap.Chord, lay: Layout, w: f32) void {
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
        const applies = if (keymap.actionOf(e)) |a| ws.available(a.command) else true;
        var line: [96]u8 = undefined;
        const text = std.fmt.bufPrint(&line, "  {c}  {s}{s}", .{ e.key, keymap.labelOf(e), if (e.node == .menu) " >" else "" }) catch "";
        const row: gris.Rect = .{ .x = 0, .y = top + @as(f32, @floatFromInt(i + 1)) * lay.line_h, .w = w, .h = lay.line_h };
        drawText(canvas, font, text, row, false, if (applies) colors.text else colors.dim);
    }
}

/// The buffer picker: the host's own list over what the workspace reports, at the bottom of the text area. The selected
/// row is highlighted; `*` marks a modified buffer.
fn drawPicker(canvas: *gris.Canvas, font: gris.Font, picker: *const keymap.Picker, lay: Layout, w: f32) void {
    const rows = @min(picker.items.len + 1, @as(usize, @intFromFloat(@floor(lay.text.h / lay.line_h))));
    const height = @as(f32, @floatFromInt(rows)) * lay.line_h;
    const top = lay.text.h - height;
    canvas.rect(.{ .x = 0, .y = top, .w = w, .h = height }, .{ .fill = colors.popup });
    const bar: gris.Rect = .{ .x = 0, .y = top, .w = w, .h = lay.line_h };
    canvas.rect(bar, .{ .fill = colors.status });
    drawText(canvas, font, " Buffers   Up/Down, Enter, Esc", bar, false, colors.text);
    for (picker.items, 0..) |item, i| {
        if (i + 1 >= rows) break;
        const row: gris.Rect = .{ .x = 0, .y = top + @as(f32, @floatFromInt(i + 1)) * lay.line_h, .w = w, .h = lay.line_h };
        if (i == picker.selected) canvas.rect(row, .{ .fill = colors.selection });
        var line: [128]u8 = undefined;
        const text = std.fmt.bufPrint(&line, " {s}{s}  {d} lines{s}", .{
            item.name,
            if (item.dirty) " *" else "",
            item.lines,
            if (item.current) "  (current)" else "",
        }) catch "";
        drawText(canvas, font, text, row, false, colors.text);
    }
}

/// The file picker: the directory (relative to the root when inside it), what has been typed, then the entries with the
/// selected one highlighted. Directories end in `/`.
fn drawFilePicker(canvas: *gris.Canvas, font: gris.Font, rt: *const editor.Runtime, fp: *const keymap.FilePicker, lay: Layout, w: f32) void {
    const fit: usize = @intFromFloat(@floor(lay.text.h / lay.line_h));
    const rows = @min(@max(fp.shown.items.len, 1) + 1, fit);
    const height = @as(f32, @floatFromInt(rows)) * lay.line_h;
    const top = lay.text.h - height;
    canvas.rect(.{ .x = 0, .y = top, .w = w, .h = height }, .{ .fill = colors.popup });
    const bar: gris.Rect = .{ .x = 0, .y = top, .w = w, .h = lay.line_h };
    canvas.rect(bar, .{ .fill = colors.status });
    var head: [512]u8 = undefined;
    const shown_dir = if (std.mem.eql(u8, fp.dir, rt.root)) "." else rt.nameFor(fp.dir);
    drawText(canvas, font, std.fmt.bufPrint(&head, " Open  {s}/  {s}", .{ shown_dir, fp.filter.items }) catch "", bar, false, colors.text);
    const visible = rows - 1;
    if (fp.shown.items.len == 0) {
        const note = if (fp.filter.items.len > 0) " nothing matches: Enter makes a new file with this name" else " empty";
        drawText(canvas, font, note, .{ .x = 0, .y = top + lay.line_h, .w = w, .h = lay.line_h }, false, colors.dim);
        return;
    }
    const first = if (fp.selected >= visible) fp.selected + 1 - visible else 0;
    for (fp.shown.items[first..], first..) |item, i| {
        const r = i - first;
        if (r >= visible) break;
        const row: gris.Rect = .{ .x = 0, .y = top + @as(f32, @floatFromInt(r + 1)) * lay.line_h, .w = w, .h = lay.line_h };
        if (i == fp.selected) canvas.rect(row, .{ .fill = colors.selection });
        var line: [512]u8 = undefined;
        const text = std.fmt.bufPrint(&line, " {s}{s}", .{ item.name, if (item.kind == .directory) "/" else "" }) catch "";
        drawText(canvas, font, text, row, false, if (item.kind == .directory) colors.caret else colors.text);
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
fn refresh(ed: *editor.Buffer, snap: *editor.Snapshot, font: gris.Font, w: f32, h: f32) !Layout {
    const probe = Layout.compute(w, h, font, 1);
    _ = try snap.update(ed, @intFromFloat(@max(1, @floor(probe.text.h / probe.line_h))), 1);
    return Layout.compute(w, h, font, snap.total_lines);
}

fn draw(canvas: *gris.Canvas, font: gris.Font, rt: *const editor.Runtime, ws: *editor.Workspace, snap: *editor.Snapshot, ui: *const keymap.Ui, w: f32, h: f32) !void {
    const chord = &ui.chord;
    const picker = &ui.picker;
    const lay = try refresh(ws.current(), snap, font, w, h);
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

    if (ui.files.open) {
        drawFilePicker(canvas, font, rt, &ui.files, lay, w);
    } else if (ui.picker.open) {
        drawPicker(canvas, font, picker, lay, w);
    } else if (ui.chord.active()) {
        drawWhichKey(canvas, font, ws, chord, lay, w);
    }

    // drawn last: it covers a line cut off at the bottom
    canvas.rect(lay.status, .{ .fill = colors.status });
    var carets_buf: [24]u8 = undefined;
    const carets = if (snap.selection_count > 1) std.fmt.bufPrint(&carets_buf, "    {d} carets", .{snap.selection_count}) catch "" else "";
    var which_buf: [96]u8 = undefined;
    var index_buf: [24]u8 = undefined;
    const which = std.fmt.bufPrint(&which_buf, " {s}{s}{s}{s}  ", .{
        ws.currentName(),
        if (ws.current().isDirty()) "*" else "",
        if (ws.conflictOf(ws.currentId())) " [CHANGED ON DISK]" else "",
        if (ws.count() > 1) std.fmt.bufPrint(&index_buf, "  [{d}/{d}]", .{ ws.currentIndex() + 1, ws.count() }) catch "" else "",
    }) catch "";
    var buf: [192]u8 = undefined;
    const info = std.fmt.bufPrint(&buf, "{s}Ln {d}, Col {d}    {d} lines{s}{s}{s}{s}", .{
        which,
        pos.line + 1,
        pos.col + 1,
        snap.total_lines,
        carets,
        if (snap.selecting) "    SELECT" else "",
        if (snap.recording) "    REC" else "",
        if (ui.chord.active()) "    LEADER" else "",
    }) catch "";
    const row: gris.Rect = .{ .x = 12, .y = lay.status.y, .w = w - 24, .h = lay.status.h };
    if (ui.prompt.open) {
        // the prompt takes the status row; the caret is drawn in it
        var head_buf: [64]u8 = undefined;
        const head = std.fmt.bufPrint(&head_buf, "{s}: ", .{ui.prompt.title()}) catch "";
        drawText(canvas, font, head, row, false, colors.dim);
        const text_rect: gris.Rect = .{ .x = row.x + font.measure(head), .y = row.y, .w = row.w, .h = row.h };
        drawText(canvas, font, ui.prompt.text(), text_rect, false, colors.text);
        const cx = text_rect.x + font.measure(ui.prompt.text()[0..ui.prompt.caret]);
        canvas.rect(.{ .x = cx, .y = row.y + 4, .w = 2, .h = row.h - 8 }, .{ .fill = colors.caret });
    } else if (ui.message.items.len > 0) {
        var msg_buf: [512]u8 = undefined;
        const msg = std.fmt.bufPrint(&msg_buf, "{s}{s}", .{ which, ui.message.items }) catch "";
        drawText(canvas, font, msg, row, false, colors.warn);
    } else {
        drawText(canvas, font, info, row, false, if (ws.conflictOf(ws.currentId())) colors.warn else colors.dim);
    }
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
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const files = if (args.len > 1) args[1..] else args[0..0];

    var window = try gris.Window.init(gpa, .{ .title = "gris editor", .size = .{ .w = 800, .h = 520 } });
    defer window.deinit();
    var gpu = try gris.Gpu.init(gpa, &window);
    defer gpu.deinit();
    var fonts = try gris.Fonts.init(gpa);
    defer fonts.deinit();
    const font = try fonts.load(.{ .family = "monospace", .size = 13 });

    // with files on the command line the first buffer is empty and gives way to the first file; with none, the sample
    var ws = if (files.len > 0)
        try editor.Workspace.init(gpa, "untitled", "")
    else
        try editor.Workspace.init(gpa, "sample.zig", "const std = @import(\"std\");\n\npub fn main() void {\n    std.debug.print(\"héllo, gris\\n\", .{});\n}\n");
    defer ws.deinit();
    var rt = try editor.Runtime.init(gpa, init.io, &ws, ".");
    defer rt.deinit();
    var ui: keymap.Ui = .{};
    defer ui.deinit(gpa);
    var snap = editor.Snapshot.init(gpa);
    defer snap.deinit();

    for (files) |path| _ = try rt.open(path);
    try ui.reportEvents(gpa, &rt);

    while (window.nextFrame()) |frame| {
        window.requestFrameAfter(0.25); // the runtime looks at the disk now and then, with the window idle
        const w = frame.bounds.w;
        const h = frame.bounds.h;
        var drop_text = false;
        for (frame.events) |ev| switch (ev) {
            .close => window.close(),
            .key => |k| if (k.action != .release) {
                // a chord is not typing: drop the text a platform may also report for it
                const in_chord = ui.chord.active();
                try handleKey(gpa, &rt, &ui, k.key, k.char, k.mods);
                if (in_chord or ui.chord.active() or k.mods.ctrl or k.mods.alt) drop_text = true;
            },
            .text => |cp| if (!drop_text) try handleText(gpa, &rt, &ui, cp),
            .scroll => |s| if (!ui.modal()) try ws.run(.{ .scroll_lines = @intFromFloat(-@round(s.delta.y * 3)) }),
            .button => |b| if (b.pressed and b.button == .left and !ui.modal()) {
                _ = try refresh(ws.current(), &snap, font, w, h); // the rows as they are now, after the keys in this batch
                if (hit(&snap, font, w, h, b.pos.x, b.pos.y)) |at| {
                    const to: editor.Motion = .{ .to_line_col = .{ .line = at.line, .col = at.col } };
                    try ws.run(if (b.mods.shift) .{ .extend = to } else .{ .move = to });
                }
            },
            .preedit, .focus => {},
        };

        try rt.poll();
        try ui.reportEvents(gpa, &rt);
        if (!ui.running) window.close();

        // a timer tick with nothing new: nothing to draw
        const r = frame.reason;
        if (r.timer and !r.input and !r.expose and !r.resize and !r.requested and !r.woken) continue;

        var canvas = gpu.begin(&window) orelse continue;
        defer canvas.end();
        try draw(&canvas, font, &rt, &ws, &snap, &ui, w, h);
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

    var ws = try editor.Workspace.init(gpa, "t", "abcdef\nabcdef");
    defer ws.deinit();
    try ws.run(.{ .move = .right });
    try ws.run(.{ .extend = .right });
    try ws.run(.{ .extend = .right }); // "bc" selected on line 1, its head after the c
    try ws.run(.add_cursor_below); // the primary caret goes to line 2, after the c

    const frame = window.nextFrame() orelse return error.TestUnexpectedResult;
    var canvas = gpu.begin(&window) orelse return error.TestUnexpectedResult;
    var rt = try editor.Runtime.init(gpa, std.testing.io, &ws, ".");
    defer rt.deinit();
    const idle: keymap.Ui = .{};
    var snap = editor.Snapshot.init(gpa);
    defer snap.deinit();
    try draw(&canvas, font, &rt, &ws, &snap, &idle, frame.bounds.w, frame.bounds.h);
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
    var ws = try editor.Workspace.init(std.testing.allocator, "t", "hello");
    defer ws.deinit();
    const gpa = std.testing.allocator;
    var rt = try editor.Runtime.init(gpa, std.testing.io, &ws, ".");
    defer rt.deinit();
    var ui: keymap.Ui = .{};
    defer ui.deinit(gpa);

    // upper case with nothing selected: the chord completes and nothing happens
    try handleKey(gpa, &rt, &ui, .k, 'k', .{ .alt = true });
    try std.testing.expect(ui.chord.active());
    try handleKey(gpa, &rt, &ui, .c, 'c', .{});
    try handleKey(gpa, &rt, &ui, .u, 'u', .{});
    try std.testing.expect(!ui.chord.active());
    try std.testing.expectEqualStrings("hello", ws.current().text().bytes.items);

    try ws.run(.select_all);
    try handleKey(gpa, &rt, &ui, .k, 'k', .{ .ctrl = true }); // the fallback leader
    try handleKey(gpa, &rt, &ui, .c, 'c', .{});
    try handleKey(gpa, &rt, &ui, .u, 'u', .{});
    try std.testing.expectEqualStrings("HELLO", ws.current().text().bytes.items);
}

test "a chord goes by the character a key types, so it means the same on another layout" {
    var ws = try editor.Workspace.init(std.testing.allocator, "t", "hi");
    defer ws.deinit();
    const gpa = std.testing.allocator;
    var rt = try editor.Runtime.init(gpa, std.testing.io, &ws, ".");
    defer rt.deinit();
    var ui: keymap.Ui = .{};
    defer ui.deinit(gpa);
    try ws.run(.{ .insert = "x" });
    try ws.run(.undo);

    // a German layout: the key in the Z position types y. The chord is leader, y: redo.
    try handleKey(gpa, &rt, &ui, .k, 'k', .{ .alt = true });
    try handleKey(gpa, &rt, &ui, .z, 'y', .{});
    try std.testing.expectEqualStrings("xhi", ws.current().text().bytes.items);
}

test "Esc leaves the chord without collapsing the carets, and the leader's quit is a shell action" {
    var ws = try editor.Workspace.init(std.testing.allocator, "t", "a\nb");
    defer ws.deinit();
    try ws.run(.add_cursor_below);
    const gpa = std.testing.allocator;
    var rt = try editor.Runtime.init(gpa, std.testing.io, &ws, ".");
    defer rt.deinit();
    var ui: keymap.Ui = .{};
    defer ui.deinit(gpa);

    try handleKey(gpa, &rt, &ui, .k, 'k', .{ .alt = true });
    try handleKey(gpa, &rt, &ui, .escape, 0, .{});
    try std.testing.expect(!ui.chord.active());
    try std.testing.expectEqual(@as(usize, 2), ws.current().selections().len); // Esc was the chord's, not the editor's

    try handleKey(gpa, &rt, &ui, .k, 'k', .{ .alt = true });
    try handleKey(gpa, &rt, &ui, .q, 'q', .{});
    try std.testing.expect(!ui.running);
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

    var ws = try editor.Workspace.init(gpa, "t", "abc");
    defer ws.deinit();
    var rt = try editor.Runtime.init(gpa, std.testing.io, &ws, ".");
    defer rt.deinit();
    var ui: keymap.Ui = .{};
    defer ui.deinit(gpa);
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
        if (open) ui.chord.begin();
        var canvas = gpu.begin(&window) orelse return error.TestUnexpectedResult;
        try draw(&canvas, font, &rt, &ws, &snap, &ui, frame.bounds.w, frame.bounds.h);
        canvas.end();
        try gpu.readPixels(&window, &pixels);
        const i = (@as(usize, @intFromFloat(y)) * 320 + @as(usize, @intFromFloat(x))) * 4;
        const want = if (open) colors.popup else colors.bg;
        try std.testing.expectEqualSlices(u8, &.{ want.r, want.g, want.b }, pixels[i..][0..3]);
    }
}

test "the leader's buffers menu opens, switches and closes buffers" {
    const gpa = std.testing.allocator;
    var ws = try editor.Workspace.init(gpa, "one", "first");
    defer ws.deinit();
    var rt = try editor.Runtime.init(gpa, std.testing.io, &ws, ".");
    defer rt.deinit();
    var ui: keymap.Ui = .{};
    defer ui.deinit(gpa);

    // leader, b, c: a new buffer
    try handleKey(gpa, &rt, &ui, .k, 'k', .{ .alt = true });
    try handleKey(gpa, &rt, &ui, .b, 'b', .{});
    try handleKey(gpa, &rt, &ui, .c, 'c', .{});
    try std.testing.expectEqual(@as(usize, 2), ws.count());
    try std.testing.expectEqualStrings("untitled", ws.currentName());

    // leader, b, p: back to the first
    try handleKey(gpa, &rt, &ui, .k, 'k', .{ .alt = true });
    try handleKey(gpa, &rt, &ui, .b, 'b', .{});
    try handleKey(gpa, &rt, &ui, .p, 'p', .{});
    try std.testing.expectEqualStrings("one", ws.currentName());

    // leader, b, d: closes it, and the other one is current
    try handleKey(gpa, &rt, &ui, .k, 'k', .{ .alt = true });
    try handleKey(gpa, &rt, &ui, .b, 'b', .{});
    try handleKey(gpa, &rt, &ui, .d, 'd', .{});
    try std.testing.expectEqual(@as(usize, 1), ws.count());
    try std.testing.expectEqualStrings("untitled", ws.currentName());
}

test "the buffer picker is the host's: it lists, moves, and runs the core's switch command" {
    const gpa = std.testing.allocator;
    var ws = try editor.Workspace.init(gpa, "one", "");
    defer ws.deinit();
    _ = try ws.open("two", "");
    _ = try ws.open("three", ""); // the order of use: one, two, three
    var rt = try editor.Runtime.init(gpa, std.testing.io, &ws, ".");
    defer rt.deinit();
    var ui: keymap.Ui = .{};
    defer ui.deinit(gpa);

    try handleKey(gpa, &rt, &ui, .k, 'k', .{ .alt = true });
    try handleKey(gpa, &rt, &ui, .b, 'b', .{});
    try handleKey(gpa, &rt, &ui, .l, 'l', .{});
    try std.testing.expect(ui.picker.open);
    try std.testing.expectEqualStrings("three", ui.picker.items[0].name); // most recently used first
    try std.testing.expectEqual(@as(usize, 1), ui.picker.selected); // and the previous one selected

    // while it is open, keys are the picker's: a letter does nothing, Down moves, Esc leaves without switching
    try handleKey(gpa, &rt, &ui, .x, 'x', .{});
    try handleKey(gpa, &rt, &ui, .down, 0, .{});
    try std.testing.expectEqual(@as(usize, 2), ui.picker.selected);
    try handleKey(gpa, &rt, &ui, .escape, 0, .{});
    try std.testing.expect(!ui.picker.open);
    try std.testing.expectEqualStrings("three", ws.currentName());

    // open again and take the previous one with Enter
    try handleKey(gpa, &rt, &ui, .k, 'k', .{ .alt = true });
    try handleKey(gpa, &rt, &ui, .b, 'b', .{});
    try handleKey(gpa, &rt, &ui, .l, 'l', .{});
    try handleKey(gpa, &rt, &ui, .enter, 0, .{});
    try std.testing.expect(!ui.picker.open);
    try std.testing.expectEqualStrings("two", ws.currentName());
}

const FileFixture = struct {
    tmp: std.testing.TmpDir,
    root: [:0]u8,
    ws: editor.Workspace,
    rt: editor.Runtime,
    ui: keymap.Ui = .{},

    fn init(fx: *FileFixture, files: []const [2][]const u8) !void {
        const gpa = std.testing.allocator;
        fx.tmp = std.testing.tmpDir(.{ .iterate = true });
        errdefer fx.tmp.cleanup();
        for (files) |f| try fx.tmp.dir.writeFile(std.testing.io, .{ .sub_path = f[0], .data = f[1] });
        fx.root = try fx.tmp.dir.realPathFileAlloc(std.testing.io, ".", gpa);
        errdefer gpa.free(fx.root);
        fx.ws = try editor.Workspace.init(gpa, "untitled", "");
        errdefer fx.ws.deinit();
        fx.rt = try editor.Runtime.init(gpa, std.testing.io, &fx.ws, fx.root);
        fx.ui = .{};
    }

    fn deinit(fx: *FileFixture) void {
        const gpa = std.testing.allocator;
        fx.ui.deinit(gpa);
        fx.rt.deinit();
        fx.ws.deinit();
        gpa.free(fx.root);
        fx.tmp.cleanup();
    }

    fn press(fx: *FileFixture, key: gris.Key, mods: gris.Mods) !void {
        try handleKey(std.testing.allocator, &fx.rt, &fx.ui, key, 0, mods);
    }

    fn type_(fx: *FileFixture, s: []const u8) !void {
        for (s) |c| try handleText(std.testing.allocator, &fx.rt, &fx.ui, c);
    }

    fn expectFile(fx: *FileFixture, name: []const u8, want: []const u8) !void {
        const got = try fx.tmp.dir.readFileAlloc(std.testing.io, name, std.testing.allocator, .limited(1 << 20));
        defer std.testing.allocator.free(got);
        try std.testing.expectEqualStrings(want, got);
    }

    fn text(fx: *FileFixture) []const u8 {
        return fx.ws.current().text().bytes.items;
    }
};

test "Ctrl+O opens the file picker, typing filters, Enter opens the file, and Ctrl+S saves it" {
    var fx: FileFixture = undefined;
    try fx.init(&.{ .{ "alpha.txt", "ALPHA" }, .{ "beta.txt", "BETA" } });
    defer fx.deinit();

    try fx.press(.o, .{ .ctrl = true });
    try std.testing.expect(fx.ui.files.open);
    try fx.type_("bet"); // the keys the picker has are its own: nothing reached the buffer
    try std.testing.expectEqual(@as(usize, 1), fx.ui.files.shown.items.len);
    try fx.press(.enter, .{});
    try std.testing.expect(!fx.ui.files.open);
    try std.testing.expectEqualStrings("beta.txt", fx.ws.currentName());
    try std.testing.expectEqualStrings("BETA", fx.text());

    try fx.type_("x");
    try fx.press(.s, .{ .ctrl = true });
    try fx.expectFile("beta.txt", "xBETA");
    try fx.rt.poll();
    try fx.ui.reportEvents(std.testing.allocator, &fx.rt);
    try std.testing.expectEqualStrings("saved beta.txt", fx.ui.message.items);
}

test "Save as takes its name from the prompt, and Esc leaves the prompt alone" {
    var fx: FileFixture = undefined;
    try fx.init(&.{});
    defer fx.deinit();
    try fx.type_("hello");

    // leader, f, a
    try fx.press(.k, .{ .alt = true });
    try handleKey(std.testing.allocator, &fx.rt, &fx.ui, .f, 'f', .{});
    try handleKey(std.testing.allocator, &fx.rt, &fx.ui, .a, 'a', .{});
    try std.testing.expect(fx.ui.prompt.open);
    try fx.type_("n.txt");
    try fx.press(.escape, .{});
    try std.testing.expect(!fx.ui.prompt.open);
    try std.testing.expectEqualStrings("untitled", fx.ws.currentName());

    try fx.press(.k, .{ .alt = true });
    try handleKey(std.testing.allocator, &fx.rt, &fx.ui, .f, 'f', .{});
    try handleKey(std.testing.allocator, &fx.rt, &fx.ui, .a, 'a', .{});
    try fx.type_("n.txt");
    try fx.press(.enter, .{});
    try std.testing.expectEqualStrings("n.txt", fx.ws.currentName());
    try fx.expectFile("n.txt", "hello");
}

test "a change on disk under unsaved edits is a conflict that the leader's save over resolves" {
    var fx: FileFixture = undefined;
    try fx.init(&.{.{ "a.txt", "one" }});
    defer fx.deinit();
    _ = try fx.rt.open("a.txt");
    try fx.type_("mine ");
    try fx.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "a.txt", .data = "someone else's" });
    try fx.rt.check();
    try std.testing.expect(fx.ws.conflictOf(fx.ws.currentId()));

    try fx.press(.s, .{ .ctrl = true }); // refused
    try fx.expectFile("a.txt", "someone else's");
    try fx.ui.reportEvents(std.testing.allocator, &fx.rt);
    try std.testing.expect(std.mem.indexOf(u8, fx.ui.message.items, "changed on disk") != null);

    try fx.press(.k, .{ .alt = true });
    try handleKey(std.testing.allocator, &fx.rt, &fx.ui, .f, 'f', .{});
    try handleKey(std.testing.allocator, &fx.rt, &fx.ui, .o, 'o', .{});
    try fx.expectFile("a.txt", "mine one");
    try std.testing.expect(!fx.ws.conflictOf(fx.ws.currentId()));
}

test "quitting with unsaved changes asks twice, with Ctrl+Q or through the leader" {
    var fx: FileFixture = undefined;
    try fx.init(&.{});
    defer fx.deinit();
    try fx.type_("x");
    try fx.press(.q, .{ .ctrl = true });
    try std.testing.expect(fx.ui.running);
    try fx.press(.q, .{ .ctrl = true });
    try std.testing.expect(!fx.ui.running);

    fx.ui.running = true;
    fx.ui.quit_armed = false;
    try fx.press(.k, .{ .alt = true });
    try handleKey(std.testing.allocator, &fx.rt, &fx.ui, .q, 'q', .{});
    try std.testing.expect(fx.ui.running); // asked
    try fx.press(.k, .{ .alt = true });
    try handleKey(std.testing.allocator, &fx.rt, &fx.ui, .q, 'q', .{});
    try std.testing.expect(!fx.ui.running);
}

test "the file picker and the prompt are drawn (headless)" {
    const gpa = std.testing.allocator;
    var window = gris.Window.init(gpa, .{ .headless = true, .size = .{ .w = 320, .h = 220 } }) catch return error.SkipZigTest;
    defer window.deinit();
    var gpu = gris.Gpu.init(gpa, &window) catch return error.SkipZigTest;
    defer gpu.deinit();
    var fonts = gris.Fonts.init(gpa) catch return error.SkipZigTest;
    defer fonts.deinit();
    const font = fonts.load(.{ .family = "monospace", .size = 13 }) catch return error.SkipZigTest;

    var fx: FileFixture = undefined;
    try fx.init(&.{.{ "a.txt", "" }});
    defer fx.deinit();
    var snap = editor.Snapshot.init(gpa);
    defer snap.deinit();
    const frame = window.nextFrame() orelse return error.TestUnexpectedResult;
    const lay = Layout.compute(frame.bounds.w, frame.bounds.h, font, 1);

    var pixels: [320 * 220 * 4]u8 = undefined;
    // the far right of the picker's `..` row (no glyph reaches it): the selection color while the picker is open
    const x = frame.bounds.w - 4;
    for ([_]bool{ false, true }) |open| {
        if (open) try fx.press(.o, .{ .ctrl = true });
        var canvas = gpu.begin(&window) orelse return error.TestUnexpectedResult;
        try draw(&canvas, font, &fx.rt, &fx.ws, &snap, &fx.ui, frame.bounds.w, frame.bounds.h);
        canvas.end();
        try gpu.readPixels(&window, &pixels);
        const row_y = lay.text.h - 3 * lay.line_h + 1.5 * lay.line_h; // header, `..`, a.txt: the `..` row
        const i = (@as(usize, @intFromFloat(row_y)) * 320 + @as(usize, @intFromFloat(x))) * 4;
        const want = if (open) colors.selection else colors.bg; // `..` is the selected row
        try std.testing.expectEqualSlices(u8, &.{ want.r, want.g, want.b }, pixels[i..][0..3]);
    }
}
