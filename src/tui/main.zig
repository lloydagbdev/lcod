//! The terminal editor, on libvaxis: `main` owns the loop. Run with `zig build run-tui`. The text and editing are the
//! `editor` module, shared with the desktop editor in `src/desktop/`: this file is the terminal side, mapping libvaxis
//! events in and drawing cells.
//!
//! Keys: arrows, Home/End, PageUp/PageDown, Backspace, Delete, Enter, Tab, Ctrl+Q quits. Type to insert
//! (including non-ASCII). Click to place the cursor, wheel to scroll. Ctrl+S saves, Ctrl+O opens the file picker; the
//! rest of the file actions are behind the leader (Alt+K f ...). `fugon-tui [files...]` opens the files given.
//!
//! Files are the core's: this file only asks (`editor.Runtime`: open, save, reload, list a directory, watch) and shows
//! what comes back (the file picker, the prompts, a message in the status bar). It does no file I/O of its own.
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

/// What the loop hands us: libvaxis's input, and a tick so the runtime can look at the disk while nothing is pressed.
const Event = union(enum) {
    key_press: vaxis.Key,
    mouse: vaxis.Mouse,
    winsize: vaxis.Winsize,
    /// A bracketed paste: the keys between these two are one piece of text, not typing.
    paste_start,
    paste_end,
    /// The terminal's answer to a request for its clipboard (OSC 52); the text is ours to free.
    paste: []const u8,
    tick,
};

/// The clipboard of a terminal editor: a register in the editor (what Ctrl+V pastes, since a terminal cannot be asked for
/// its clipboard) and, on a copy, the terminal's own clipboard too (OSC 52, when the terminal allows it). Pasting from the
/// system is the terminal's: its paste shortcut sends the text as a bracketed paste.
const TermClipboard = struct {
    gpa: std.mem.Allocator,
    register: keymap.MemoryClipboard,
    vx: *vaxis.Vaxis,
    tty: *vaxis.Tty,

    fn clipboard(c: *TermClipboard) keymap.Clipboard {
        return .{ .ctx = c, .getFn = get, .setFn = set, .setSystemFn = setSystem, .requestSystemFn = requestSystem };
    }

    fn setSystem(ctx: ?*anyopaque, text: []const u8) void {
        const c: *TermClipboard = @ptrCast(@alignCast(ctx.?));
        c.vx.copyToSystemClipboard(c.tty.writer(), text, c.gpa) catch {};
    }

    /// Asks the terminal to send its clipboard; the answer is a `paste` event, if it allows that.
    fn requestSystem(ctx: ?*anyopaque) bool {
        const c: *TermClipboard = @ptrCast(@alignCast(ctx.?));
        c.vx.requestSystemClipboard(c.tty.writer()) catch return false;
        return true;
    }

    fn get(ctx: ?*anyopaque, gpa: std.mem.Allocator) ?[]u8 {
        const c: *TermClipboard = @ptrCast(@alignCast(ctx.?));
        return c.register.copyOut(gpa);
    }

    fn set(ctx: ?*anyopaque, text: []const u8) void {
        const c: *TermClipboard = @ptrCast(@alignCast(ctx.?));
        c.register.put(text);
        c.vx.copyToSystemClipboard(c.tty.writer(), text, c.gpa) catch {}; // a terminal without OSC 52 still has the register
    }
};

fn ticker(io: std.Io, loop: *vaxis.Loop(Event), stop: *std.atomic.Value(bool)) void {
    while (!stop.load(.acquire)) {
        io.sleep(.fromMilliseconds(250), .awake) catch return;
        loop.postEvent(.tick) catch return;
    }
}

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
    // by words and to the ends of the text; with Shift they extend
    const ctrl_shift: vaxis.Key.Modifiers = .{ .ctrl = true, .shift = true };
    const big = [_]struct { cp: u21, motion: editor.Motion }{
        .{ .cp = vaxis.Key.left, .motion = .word_left },
        .{ .cp = vaxis.Key.right, .motion = .word_right },
        .{ .cp = vaxis.Key.home, .motion = .doc_start },
        .{ .cp = vaxis.Key.end, .motion = .doc_end },
    };
    for (big) |m| {
        if (key.matches(m.cp, ctrl)) return .{ .move = m.motion };
        if (key.matches(m.cp, ctrl_shift)) return .{ .extend = m.motion };
    }
    // delete by words: Ctrl+Backspace where the terminal can say it (most send a plain Backspace for it), Alt+Backspace, Ctrl+Delete
    if (key.matches(vaxis.Key.backspace, ctrl) or key.matches(vaxis.Key.backspace, alt)) return .delete_word_back;
    if (key.matches(vaxis.Key.delete, ctrl) or key.matches(vaxis.Key.delete, alt)) return .delete_word_forward;
    if (key.matches(vaxis.Key.tab, shift)) return .outdent;
    if (key.matches(vaxis.Key.up, .{ .alt = true, .shift = true })) return .move_lines_up;
    if (key.matches(vaxis.Key.down, .{ .alt = true, .shift = true })) return .move_lines_down;
    // Ctrl+/: the keyboard protocols say it; an old terminal sends the control byte 0x1f, which vaxis passes on as a bare code
    if (key.matches('/', ctrl) or key.matches(0x1f, .{})) return .toggle_comment;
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

/// The marks in the gutter of screen row `row`, in its first column (the line number is right-aligned and never reaches it): `●` in red
/// (palette index 1) for a breakpoint (`snap_row.breakpoint`), `▶` in yellow (index 3, bold) for the line the debugger is stopped at
/// (`snap_row.execution`), which wins when a line has both. Nothing for other rows.
fn drawLineMarks(win: vaxis.Window, row: i17, snap_row: editor.Row) void {
    const mark: vaxis.Segment = if (snap_row.execution)
        .{ .text = "▶", .style = .{ .fg = .{ .index = 3 }, .bold = true } }
    else if (snap_row.breakpoint)
        .{ .text = "●", .style = .{ .fg = .{ .index = 1 } } }
    else
        return; // no mark on this row
    _ = win.child(.{ .y_off = row, .width = 1, .height = 1 }).print(&.{mark}, .{ .wrap = .none });
}

/// What the language server said about the place under the caret, for the status line: four spaces, `hover: `, the first line of
/// `snap.hover_text`, and ` (+N lines)` when it has more; "" when there is none. Allocated from `frame`.
fn hoverStatus(frame: std.mem.Allocator, snap: *const editor.Snapshot) ![]const u8 {
    if (snap.hover_text.len == 0) return "";
    const more = std.mem.count(u8, snap.hover_text, "\n");
    if (more == 0) return std.fmt.allocPrint(frame, "    hover: {s}", .{snap.hover_text});
    return std.fmt.allocPrint(frame, "    hover: {s} (+{d} lines)", .{ firstLine(snap.hover_text), more });
}

/// The debugger's words for the status line: four spaces and `snap.debug_message` (its first line), or "" when it is empty. Allocated from `frame`.
fn debugStatus(frame: std.mem.Allocator, snap: *const editor.Snapshot) ![]const u8 {
    if (snap.debug_message.len == 0) return "";
    return std.fmt.allocPrint(frame, "    {s}", .{firstLine(snap.debug_message)});
}

/// Where the text starts: a gutter wide enough for the line numbers.
fn gutterWidth(total_lines: usize) u16 {
    const digits = @max(3, std.fmt.count("{d}", .{total_lines}));
    return @intCast(digits + 2);
}

fn diagnosticWord(kind: editor.DecorationKind) []const u8 {
    return switch (kind) {
        .diagnostic_error => "error",
        .diagnostic_warning => "warning",
        .diagnostic_info => "info",
        else => "hint",
    };
}

fn firstLine(s: []const u8) []const u8 {
    return s[0 .. std.mem.indexOfScalar(u8, s, '\n') orelse s.len];
}

/// Brings the snapshot up to date for a terminal of this height: all rows but the status bar.
fn refresh(rt: *editor.Runtime, snap: *editor.Snapshot, win_height: u16) !void {
    _ = try rt.snapshot(snap, win_height -| 1, 0);
}

/// How a segment of a row looks: the host's theme. Selection is reverse video; syntax classes, diagnostics and search
/// matches are the editor's data, colored here.
fn segmentStyle(seg: editor.Segment) vaxis.Style {
    var style: vaxis.Style = .{};
    if (seg.syntax) |class| switch (class) {
        .plain, .variable, .punctuation => {},
        .keyword => style.fg = .{ .index = 5 },
        .string => style.fg = .{ .index = 2 },
        .number => style.fg = .{ .index = 3 },
        .comment => {
            style.fg = .{ .index = 8 };
            style.italic = true;
        },
        .function => style.fg = .{ .index = 4 },
        .type => style.fg = .{ .index = 6 },
        .operator => style.fg = .{ .index = 1 },
    };
    if (seg.mark) |kind| switch (kind) {
        .syntax, .breakpoint, .execution => {},
        .match => style.bg = .{ .index = 238 },
        .match_current => {
            style.bg = .{ .index = 3 };
            style.fg = .{ .index = 0 };
        },
        .diagnostic_error => {
            style.ul_style = .curly;
            style.ul = .{ .index = 1 };
        },
        .diagnostic_warning => {
            style.ul_style = .curly;
            style.ul = .{ .index = 3 };
        },
        .diagnostic_info, .diagnostic_hint => {
            style.ul_style = .dotted;
            style.ul = .{ .index = 4 };
        },
    };
    if (seg.selected) style.reverse = true;
    return style;
}

/// Cells and slices of text are kept by reference until the next render: anything formatted for a frame
/// is allocated from `frame`, which is reset after the render.
fn draw(win: vaxis.Window, rt: *editor.Runtime, snap: *editor.Snapshot, ui: *const keymap.Ui, frame: std.mem.Allocator) !void {
    const chord = &ui.chord;
    const picker = &ui.picker;
    win.clear();
    if (win.width < 8 or win.height < 3) return;

    const text_h: u16 = win.height - 1; // the last row is the status bar
    try refresh(rt, snap, win.height);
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
        drawLineMarks(win, row, snap_row);
        const line = win.child(.{ .x_off = gutter, .y_off = row, .height = 1 });
        const content = snap_row.text;
        // the line in pieces, where the selection, a syntax class or a mark starts or ends (`editor.segments`)
        var cuts: std.ArrayList(editor.Segment) = .empty;
        try editor.segments(snap_row, frame, &cuts);
        var pieces: std.ArrayList(vaxis.Segment) = .empty;
        for (cuts.items) |seg| {
            // tabs are spaces on the screen: the editor's cells and the terminal's agree only if they are drawn as such
            var shown: std.ArrayList(u8) = .empty;
            try editor.expandTabs(content[seg.start..seg.end], snap_row.cell(seg.start), editor.tab_width, frame, &shown);
            try pieces.append(frame, .{ .text = shown.items, .style = segmentStyle(seg) });
        }
        if (pieces.items.len == 0) try pieces.append(frame, .{ .text = content });
        _ = line.print(pieces.items, .{ .wrap = .none });
        // the extra carets are cells of their own (the terminal has one real cursor, which the primary caret uses)
        for (snap_row.carets) |caret| {
            const next = if (caret < content.len) nextBoundary(content, caret) else caret;
            const under: []const u8 = if (next > caret and content[caret] != '\t') content[caret..next] else " ";
            const cells: u8 = if (under.len == 1) 1 else @intCast(@max(1, snap_row.cell(next) - snap_row.cell(caret)));
            line.writeCell(@intCast(snap_row.cell(caret)), 0, .{
                .char = .{ .grapheme = under, .width = cells },
                .style = .{ .bg = .{ .index = 3 }, .fg = .{ .index = 0 } },
            });
        }
    }

    if (snap.completion_open and !ui.modal() and !chord.active()) try drawCompletion(win, snap, gutter, text_h, frame);

    const status = win.child(.{ .y_off = text_h, .height = 1 });
    const reverse: vaxis.Style = .{ .reverse = true };
    status.fill(.{ .style = reverse });
    const carets = if (snap.selection_count > 1) try std.fmt.allocPrint(frame, "    {d} carets", .{snap.selection_count}) else "";
    const which = try std.fmt.allocPrint(frame, " {s}{s}{s}{s}  ", .{
        snap.name,
        if (snap.dirty) "*" else "",
        if (snap.conflict) " [CHANGED ON DISK]" else "",
        if (snap.buffer_count > 1) try std.fmt.allocPrint(frame, "  [{d}/{d}]", .{ snap.buffer_index + 1, snap.buffer_count }) else "",
    });
    const diagnostic = if (snap.diagnostic_kind) |kind| try std.fmt.allocPrint(frame, "    {s}: {s}", .{ diagnosticWord(kind), firstLine(snap.diagnostic_message) }) else "";
    const finding = if (snap.search.active) try std.fmt.allocPrint(frame, "    find {d}/{d}", .{ snap.search.index, snap.search.count }) else "";
    const info = try std.fmt.allocPrint(frame, "{s}Ln {d}, Col {d}    {d} lines{s}{s}{s}{s}{s}{s}{s}", .{
        which,
        cur_line + 1,
        pos.col + 1,
        snap.total_lines,
        carets,
        if (snap.selecting) "    SELECT" else "",
        if (snap.recording) "    REC" else "",
        finding,
        diagnostic,
        try debugStatus(frame, snap),
        try hoverStatus(frame, snap),
    });
    const shown = if (ui.message.items.len > 0)
        try std.fmt.allocPrint(frame, "{s}{s}", .{ which, ui.message.items })
    else if (chord.active()) try std.fmt.allocPrint(frame, "{s}    LEADER", .{info}) else info;
    _ = status.print(&.{.{ .text = shown, .style = reverse }}, .{ .wrap = .none });

    if (ui.prompt.open) {
        // the prompt takes the status row; the caret is the terminal's cursor
        status.fill(.{ .style = reverse });
        var title_buf: [96]u8 = undefined;
        const head = try std.fmt.allocPrint(frame, " {s}: ", .{ui.promptTitle(snap.search, &title_buf)});
        _ = status.print(&.{ .{ .text = head, .style = reverse }, .{ .text = ui.prompt.text(), .style = reverse } }, .{ .wrap = .none });
        win.showCursor(@intCast(win.gwidth(head) + win.gwidth(ui.prompt.text()[0..ui.prompt.caret])), text_h);
    } else if (ui.files.open) {
        try drawFilePicker(win, rt, &ui.files, text_h, frame);
        win.hideCursor();
    } else if (ui.finder.open) {
        try drawFinder(win, &ui.finder, text_h, frame);
        win.hideCursor();
    } else if (picker.open) {
        try drawPicker(win, picker, text_h, frame);
        win.hideCursor();
    } else if (chord.active()) {
        try drawWhichKey(win, rt, chord, text_h, frame);
        win.hideCursor();
    } else for (snap.rows(), 0..) |snap_row, row_i| {
        if (snap_row.primary) |at| {
            win.showCursor(gutter + @as(u16, @intCast(snap_row.cell(at))), @intCast(row_i));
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

/// The completion list: a box under the word being completed (or above it when there is no room below), one row per entry. Geometry (the
/// pty test checks it): the box's left column is `gutter + snap.completion_cell`; its first row is the row below the word's line,
/// `snap.completion_line - snap.top + 1` rows from the top (when that and the rows after it do not fit above `text_h`, the box is put above
/// the word's line, ending just above it); one row per entry. Each row is a space, the label, and, when there is a detail, two spaces and the
/// detail, padded with spaces to the width of the longest row plus one and clipped to the window's right edge. The box is cleared first, so
/// the text behind it does not show. The selected row (`snap.completion_selected`) is in reverse video, the others plain; the detail is dim.
fn drawCompletion(win: vaxis.Window, snap: *const editor.Snapshot, gutter: u16, text_h: u16, frame: std.mem.Allocator) !void {
    _ = frame; // the rows need no allocation: the snapshot owns their text
    const entries = snap.completion_rows;
    if (entries.len == 0 or text_h == 0) return;
    // the box's left edge, and the widest row plus one cell of padding
    const x: i32 = @as(i32, @intCast(gutter)) + @as(i32, @intCast(snap.completion_cell));
    if (x >= @as(i32, win.width)) return;
    var widest: u32 = 0;
    for (entries) |entry| {
        var width: u32 = 1 + win.gwidth(entry.label);
        if (entry.detail.len > 0) width += 2 + win.gwidth(entry.detail);
        widest = @max(widest, width);
    }
    const room: u32 = @as(u32, win.width) - @as(u32, @intCast(x));
    const box_width: u16 = @intCast(@min(widest + 1, room));
    // below the word's line, or above it when the rows do not all fit in the text area
    const line_row: i32 = @as(i32, @intCast(snap.completion_line)) - @as(i32, @intCast(snap.top));
    const height: i32 = @intCast(@min(entries.len, @as(usize, text_h)));
    var top: i32 = line_row + 1;
    if (top + height > @as(i32, @intCast(text_h))) top = line_row - height;
    if (top < 0) top = 0; // clipped at the top of the window
    const shown: u16 = @intCast(@min(height, @as(i32, @intCast(text_h)) - top));
    if (shown == 0) return;
    const box = win.child(.{ .x_off = @intCast(x), .y_off = @intCast(top), .width = box_width, .height = shown });
    box.clear();
    const reverse: vaxis.Style = .{ .reverse = true };
    for (entries[0..shown], 0..) |entry, i| {
        const selected = i == snap.completion_selected;
        const plain: vaxis.Style = if (selected) reverse else .{};
        const dim: vaxis.Style = if (selected) .{ .reverse = true, .dim = true } else .{ .dim = true };
        const row = box.child(.{ .y_off = @intCast(i), .height = 1 });
        if (selected) row.fill(.{ .style = reverse });
        if (entry.detail.len > 0) {
            _ = row.print(&.{
                .{ .text = " ", .style = plain },
                .{ .text = entry.label, .style = plain },
                .{ .text = "  ", .style = plain },
                .{ .text = entry.detail, .style = dim },
            }, .{ .wrap = .none });
        } else {
            _ = row.print(&.{
                .{ .text = " ", .style = plain },
                .{ .text = entry.label, .style = plain },
            }, .{ .wrap = .none });
        }
    }
}

/// The which-key list: what can follow, at the bottom of the text area. What does not apply right now is dim.
fn drawWhichKey(win: vaxis.Window, rt: *const editor.Runtime, chord: *const keymap.Chord, text_h: u16, frame: std.mem.Allocator) !void {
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
        const applies = if (keymap.actionOf(e)) |a| rt.available(a.command) else true;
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

/// The fuzzy list (the command palette, quick open): like the file picker, at the bottom of the text area. The first row is the header, in
/// reverse video: ` {title}  {query}`. Then one row per match, ` {label}`, and when the item has a detail, two spaces and the detail dimmed;
/// the selected row (`finder.selected`) is in reverse video, and the rows scroll so it is always shown. With no match one dimmed row,
/// ` nothing matches`. The height is the rows plus the header, at most `text_h`. Allocate from `frame`.
fn drawFinder(win: vaxis.Window, finder: *const keymap.Finder, text_h: u16, frame: std.mem.Allocator) !void {
    if (text_h == 0) return;
    const height: u16 = @intCast(@min(@max(finder.count(), 1) + 1, text_h));
    const pop = win.child(.{ .y_off = text_h - height, .height = height });
    pop.clear();
    const reverse: vaxis.Style = .{ .reverse = true };
    const head = try std.fmt.allocPrint(frame, " {s}  {s}", .{ finder.title, finder.query.items });
    pop.child(.{ .height = 1 }).fill(.{ .style = reverse });
    _ = pop.print(&.{.{ .text = head, .style = reverse }}, .{ .wrap = .none });
    const rows: usize = height - 1;
    const first = if (finder.selected >= rows) finder.selected + 1 - rows else 0;
    if (finder.count() == 0) {
        _ = pop.child(.{ .y_off = 1, .height = 1 }).print(&.{.{ .text = " nothing matches", .style = .{ .dim = true } }}, .{ .wrap = .none });
        return;
    }
    for (first..finder.count()) |i| {
        const r = i - first;
        if (r >= rows) break;
        const item = finder.at(i) orelse break;
        const selected = i == finder.selected;
        const plain: vaxis.Style = if (selected) reverse else .{};
        const dim: vaxis.Style = if (selected) .{ .reverse = true, .dim = true } else .{ .dim = true };
        const row = pop.child(.{ .y_off = @intCast(r + 1), .height = 1 });
        if (selected) row.fill(.{ .style = reverse });
        if (item.detail.len > 0) {
            _ = row.print(&.{
                .{ .text = " ", .style = plain },
                .{ .text = item.label, .style = plain },
                .{ .text = "  ", .style = plain },
                .{ .text = item.detail, .style = dim },
            }, .{ .wrap = .none });
        } else {
            _ = row.print(&.{
                .{ .text = " ", .style = plain },
                .{ .text = item.label, .style = plain },
            }, .{ .wrap = .none });
        }
    }
}

/// The file picker: the directory (relative to the root when inside it), what has been typed, then the entries with the
/// selected one in reverse video. Directories end in `/`.
fn drawFilePicker(win: vaxis.Window, rt: *const editor.Runtime, fp: *const keymap.FilePicker, text_h: u16, frame: std.mem.Allocator) !void {
    const height: u16 = @intCast(@min(@max(fp.shown.items.len, 1) + 1, text_h));
    const pop = win.child(.{ .y_off = text_h - height, .height = height });
    pop.clear();
    const reverse: vaxis.Style = .{ .reverse = true };
    const shown_dir = if (std.mem.eql(u8, fp.dir, rt.root)) "." else rt.nameFor(fp.dir);
    const head = try std.fmt.allocPrint(frame, " Open  {s}/  {s}", .{ shown_dir, fp.filter.items });
    pop.child(.{ .height = 1 }).fill(.{ .style = reverse });
    _ = pop.print(&.{.{ .text = head, .style = reverse }}, .{ .wrap = .none });
    const rows: usize = height - 1;
    const first = if (fp.selected >= rows) fp.selected + 1 - rows else 0;
    if (fp.shown.items.len == 0) {
        const note = if (fp.filter.items.len > 0) " nothing matches: Enter makes a new file with this name" else " empty";
        _ = pop.child(.{ .y_off = 1, .height = 1 }).print(&.{.{ .text = note, .style = .{ .dim = true } }}, .{ .wrap = .none });
        return;
    }
    for (fp.shown.items[first..], first..) |item, i| {
        const r = i - first;
        if (r >= rows) break;
        const line = try std.fmt.allocPrint(frame, " {s}{s}", .{ item.name, if (item.kind == .directory) "/" else "" });
        const selected = i == fp.selected;
        const style: vaxis.Style = if (selected) reverse else .{ .bold = item.kind == .directory };
        const row = pop.child(.{ .y_off = @intCast(r + 1), .height = 1 });
        if (selected) row.fill(.{ .style = reverse });
        _ = row.print(&.{.{ .text = line, .style = style }}, .{ .wrap = .none });
    }
}

/// The offset just after the codepoint that starts at `at`.
fn nextBoundary(line: []const u8, at: usize) usize {
    var i = at + 1;
    while (i < line.len and line[i] & 0xC0 == 0x80) i += 1;
    return i;
}

/// A printable key with no shortcut modifier: the text it types.
fn typedText(key: vaxis.Key) ?[]const u8 {
    const text = key.text orelse return null;
    if (key.mods.ctrl or key.mods.alt or key.mods.super or text.len == 0 or text[0] < 0x20 or text[0] == 0x7f) return null;
    return text;
}

/// One key press, by who has the keys: the prompt, the file picker, the buffer picker, a chord in progress, or the editor.
/// The pickers, the prompt, the chords and the quit guard are the shared `keymap.Ui`; this translates libvaxis's keys.
fn handleKey(gpa: std.mem.Allocator, rt: *editor.Runtime, ui: *keymap.Ui, key: vaxis.Key) !void {
    const was_armed = ui.beginKey(isLeader(key));

    if (key.matches('q', .{ .ctrl = true })) {
        try ui.quitKey(gpa, rt, was_armed);
    } else if (ui.modal()) {
        _ = try ui.modalKey(gpa, rt, nav(key) orelse return);
    } else if (ui.chord.active()) {
        // after the leader: Esc leaves, Backspace goes up a level, a letter walks the tree
        if (key.matches(vaxis.Key.escape, .{})) {
            ui.chord.cancel();
        } else if (key.matches(vaxis.Key.backspace, .{})) {
            ui.chord.back();
        } else if (typedLetter(key)) |letter| {
            try ui.chordLetter(gpa, rt, letter);
        } else {
            ui.chord.cancel();
        }
    } else if (ui.completing(rt) and try ui.completionKey(gpa, rt, nav(key) orelse .{ .text = "" })) {
        // the completion list took the key
    } else if (isLeader(key)) {
        ui.chord.begin();
    } else if (key.matches('@', .{ .ctrl = true }) or key.matches(' ', .{ .ctrl = true })) {
        // Ctrl+Space: a terminal sends NUL, which vaxis reports as Ctrl+@ (and as Ctrl+Space under the kitty protocol)
        try ui.complete(gpa, rt);
    } else if (key.matches('s', .{ .ctrl = true })) {
        try rt.run(.{ .file = .save });
    } else if (key.matches('o', .{ .ctrl = true })) {
        try ui.openFilePicker(gpa, rt);
    } else if (key.matches('f', .{ .ctrl = true })) {
        try ui.openFind(gpa, rt);
    } else if (key.matches('r', .{ .ctrl = true })) {
        try ui.openReplace(gpa, rt, false);
    } else if (key.matches('p', .{ .ctrl = true })) {
        try ui.runBinding(gpa, rt, .{ .shell = .quick_open });
    } else if (key.matches('g', .{ .ctrl = true })) {
        try ui.runBinding(gpa, rt, .{ .shell = .goto_line });
    } else if (key.matches(vaxis.Key.f1, .{}) or key.matches('p', .{ .ctrl = true, .shift = true })) {
        try ui.runBinding(gpa, rt, .{ .shell = .palette });
    } else if (key.matches(vaxis.Key.f12, .{})) {
        try ui.language(gpa, rt, .definition);
    } else if (key.matches(vaxis.Key.left, .{ .alt = true })) {
        try ui.language(gpa, rt, .back);
    } else if (key.matches(vaxis.Key.f9, .{})) {
        try ui.debug(gpa, rt, .breakpoint);
    } else if (key.matches(vaxis.Key.f5, .{})) {
        try ui.debug(gpa, rt, .run);
    } else if (key.matches(vaxis.Key.f5, .{ .shift = true })) {
        try ui.debug(gpa, rt, .stop);
    } else if (key.matches(vaxis.Key.f10, .{})) {
        try ui.debug(gpa, rt, .next);
    } else if (key.matches(vaxis.Key.f11, .{})) {
        try ui.debug(gpa, rt, .step_in);
    } else if (key.matches(vaxis.Key.f11, .{ .shift = true })) {
        try ui.debug(gpa, rt, .step_out);
    } else if (key.matches(vaxis.Key.f3, .{})) {
        if (rt.available(.search_next)) try rt.run(.search_next);
    } else if (key.matches(vaxis.Key.f3, .{ .shift = true })) {
        if (rt.available(.search_previous)) try rt.run(.search_previous);
    } else if (key.matches(vaxis.Key.escape, .{}) and try ui.escape(gpa, rt)) {
        // Esc ended the search; the carets are left alone
    } else if (key.matches('c', .{ .ctrl = true })) {
        try ui.copy(gpa, rt);
    } else if (key.matches('x', .{ .ctrl = true })) {
        try ui.cut(gpa, rt);
    } else if (key.matches('v', .{ .ctrl = true })) {
        try ui.paste(gpa, rt);
    } else if (command(key)) |cmd| {
        try rt.run(cmd);
    } else if (typedText(key)) |text| {
        try rt.run(.{ .insert = text });
    }
}

/// The keys a picker or the prompt understands, from libvaxis's.
fn nav(key: vaxis.Key) ?keymap.Ui.Nav {
    const none: vaxis.Key.Modifiers = .{};
    if (key.matches(vaxis.Key.escape, none)) return .escape;
    if (key.matches(vaxis.Key.tab, none)) return .tab;
    if (key.matches(vaxis.Key.enter, none)) return .enter;
    if (key.matches(vaxis.Key.backspace, none)) return .backspace;
    if (key.matches(vaxis.Key.delete, none)) return .delete;
    if (key.matches(vaxis.Key.up, none)) return .up;
    if (key.matches(vaxis.Key.down, none)) return .down;
    if (key.matches(vaxis.Key.left, none)) return .left;
    if (key.matches(vaxis.Key.right, none)) return .right;
    if (key.matches(vaxis.Key.home, none) or key.matches('a', .{ .ctrl = true })) return .home;
    if (key.matches(vaxis.Key.end, none) or key.matches('e', .{ .ctrl = true })) return .end;
    if (key.matches(vaxis.Key.page_up, none)) return .page_up;
    if (key.matches(vaxis.Key.page_down, none)) return .page_down;
    if (key.matches('u', .{ .ctrl = true })) return .kill_line;
    if (key.matches('c', .{ .alt = true })) return .toggle_case;
    if (key.matches('w', .{ .alt = true })) return .toggle_word;
    if (typedText(key)) |t| return .{ .text = t };
    return null;
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;

    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const files = if (args.len > 1) args[1..] else args[0..0];

    var tty_buffer: [4096]u8 = undefined;
    var tty = try vaxis.Tty.init(io, &tty_buffer);
    defer tty.deinit();
    var vx = try vaxis.init(io, gpa, init.environ_map, .{ .system_clipboard_allocator = gpa });
    defer vx.deinit(gpa, tty.writer());

    var loop: vaxis.Loop(Event) = .init(io, &tty, &vx);
    try loop.installResizeHandler();
    defer loop.uninstallResizeHandler();
    try loop.start();
    defer loop.stop();

    try vx.enterAltScreen(tty.writer());
    try vx.queryTerminal(tty.writer(), .fromSeconds(1));
    try vx.setMouseMode(tty.writer(), true);
    try vx.setBracketedPaste(tty.writer(), true);

    // with files on the command line the first buffer is empty and gives way to the first file; with none, the sample
    var rt = if (files.len > 0)
        try editor.Runtime.init(gpa, io, ".", "untitled", "")
    else
        try editor.Runtime.init(gpa, io, ".", "sample.zig", sample);
    defer rt.deinit();
    try rt.configureServers(init.arena.allocator(), init.environ_map);

    var term_clipboard: TermClipboard = .{ .gpa = gpa, .register = .init(gpa), .vx = &vx, .tty = &tty };
    defer term_clipboard.register.deinit();
    var ui: keymap.Ui = .{ .clipboard = term_clipboard.clipboard() };
    defer ui.deinit(gpa);
    var pointer: keymap.Mouse = .{}; // the left button: clicks and drags
    var pasting: ?std.ArrayList(u8) = null; // between a bracketed paste's start and end
    defer if (pasting) |*p| p.deinit(gpa);
    var snap = editor.Snapshot.init(gpa);
    defer snap.deinit();

    var frame_arena: std.heap.ArenaAllocator = .init(gpa);
    defer frame_arena.deinit();

    var stop: std.atomic.Value(bool) = .init(false);
    const tick_thread = try std.Thread.spawn(.{}, ticker, .{ io, &loop, &stop });
    defer {
        stop.store(true, .release);
        tick_thread.join();
    }

    for (files) |path| _ = try rt.open(path);
    try ui.reportEvents(gpa, &rt);

    while (ui.running) {
        const event = loop.nextEvent() catch break;
        switch (event) {
            .key_press => |key| if (pasting) |*p| {
                // the keys of a paste are its text: what they type, a line end for Enter, a tab for Tab
                if (key.matches(vaxis.Key.enter, .{}) or key.matches('j', .{ .ctrl = true })) { // a terminal sends \r or \n
                    try p.append(gpa, '\n');
                } else if (key.matches(vaxis.Key.tab, .{})) {
                    try p.append(gpa, '\t');
                } else if (key.text) |text| {
                    try p.appendSlice(gpa, text);
                }
            } else try handleKey(gpa, &rt, &ui, key),
            .paste => |text| {
                defer gpa.free(text);
                _ = ui.beginKey(false);
                try ui.pasted(gpa, &rt, text);
            },
            .paste_start => pasting = .empty,
            .paste_end => if (pasting) |*p| {
                defer {
                    p.deinit(gpa);
                    pasting = null;
                }
                _ = ui.beginKey(false);
                try ui.pasted(gpa, &rt, p.items);
            },
            .mouse => |mouse| if (!ui.modal()) switch (mouse.button) {
                .wheel_up => try rt.run(.{ .scroll_lines = -3 }),
                .wheel_down => try rt.run(.{ .scroll_lines = 3 }),
                .left => if (mouse.row >= 0 and mouse.col >= 0) {
                    const win = vx.window();
                    const row: usize = @intCast(mouse.row);
                    if (mouse.type == .release) {
                        pointer.release();
                    } else if (mouse.type != .motion) {
                        try refresh(&rt, &snap, win.height); // the rows as they are now, after the keys in this batch
                        // a drag below the text keeps extending to the last row, like a click there
                        if (snap.rows().len > 0 and (row < win.height -| 1 or mouse.type == .drag)) {
                            const gutter = gutterWidth(snap.total_lines);
                            const clicked = snap.rows()[@min(row, snap.rows().len - 1)];
                            const x: u16 = @intCast(mouse.col);
                            const cell: usize = if (x >= gutter) x - gutter else 0;
                            const now_ms: i64 = @intCast(@divTrunc(std.Io.Timestamp.now(rt.io, .awake).nanoseconds, std.time.ns_per_ms));
                            const cmd = if (mouse.type == .press) pointer.press(now_ms, clicked.line, cell, mouse.mods.shift) else pointer.drag(clicked.line, cell);
                            if (cmd) |c| try rt.run(c);
                        }
                    }
                },
                else => {},
            },
            .winsize => |size| try vx.resize(gpa, tty.writer(), size),
            .tick => {
                try rt.poll();
                if (rt.events().len == 0 and !rt.takeRedraw()) continue; // nothing changed: nothing to draw
            },
        }
        try ui.reportEvents(gpa, &rt);
        if (!ui.running) break;
        // a parse left unfinished: the next slice does not wait for the next tick
        if (rt.busy()) _ = loop.tryPostEvent(.tick) catch false;

        // nothing to draw on until the first window size has arrived
        if (vx.screen.width == 0) continue;
        _ = frame_arena.reset(.retain_capacity);
        try draw(vx.window(), &rt, &snap, &ui, frame_arena.allocator());
        try vx.render(tty.writer());
    }
}
