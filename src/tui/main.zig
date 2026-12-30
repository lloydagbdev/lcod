//! The terminal editor, on libvaxis: `main` owns the loop. Run with `zig build run`. The text and editing are the
//! `editor` module, shared with the desktop editor in `src/desktop/`: this file is the terminal side, mapping libvaxis
//! events in and drawing cells.
//!
//! Keys: arrows, Home/End, PageUp/PageDown, Backspace, Delete, Enter, Tab, Ctrl+Q quits. Type to insert
//! (including non-ASCII). Click to place the cursor, wheel to scroll. Ctrl+S saves, Ctrl+O opens the file picker; the
//! rest of the file actions are behind the leader (Alt+K f ...). `lcod [files...]` opens the files given; `--help`
//! and `--version` print and exit before the terminal is set up.
//!
//! Files are the core's: this file only asks (`editor.Runtime`: open, save, reload, list a directory, watch) and shows
//! what comes back (the file picker, the prompts, a message in the status bar). It does no file I/O of its own.
//!
//! Set `LCOD_TUI_TRACE` to a file path to append one line per loop iteration, for diagnosis: a monotonic millisecond
//! timestamp, the events handled in the batch, how many were wheel turns, the lines they summed to, and how long the
//! draw and render took in microseconds. Without the variable nothing is traced.
const std = @import("std");
const vaxis = @import("vaxis");
const editor = @import("editor");
const keymap = @import("keymap");
const listen = @import("listen");
const listening_mod = @import("listening");
const Listening = listening_mod.Listening;
const chrome = @import("chrome.zig");
const syntax_style = @import("syntax_style.zig");
const builtin = @import("builtin");

test {
    _ = embed;
    _ = chrome;
    _ = syntax_style;
}
const build_options = @import("build_options");
const embed = @import("embed.zig");

/// The environment variables the terminal editor reads, in the order `--help` lists them: the ones of its own, and one per language
/// that replaces that language's server (the editor core names them).
const cli_env: []const []const u8 = blk: {
    const before = [_][]const u8{ "LCOD_CONFIG", "LCOD_NO_LSP", "LCOD_NO_DAP", "LCOD_NO_VCS" };
    const after = [_][]const u8{ "LCOD_DAP", "LCOD_SYNTAX", "LCOD_TUI_TRACE" };
    var names: [before.len + editor.server_env_names.len + after.len][]const u8 = undefined;
    @memcpy(names[0..before.len], &before);
    @memcpy(names[before.len .. before.len + editor.server_env_names.len], editor.server_env_names);
    @memcpy(names[before.len + editor.server_env_names.len ..], &after);
    const final = names;
    break :blk &final;
};

/// Restores the terminal before the default panic handler runs.
pub const panic = vaxis.Panic;

/// Logging goes to the terminal the editor is drawing on: keep libvaxis quiet except for warnings.
pub const std_options: std.Options = .{
    .log_scope_levels = &.{.{ .scope = .vaxis, .level = .warn }},
};

/// What the loop hands us: libvaxis's input, and a tick so the runtime can look at the disk while nothing is pressed.
pub const Event = union(enum) {
    key_press: vaxis.Key,
    mouse: vaxis.Mouse,
    winsize: vaxis.Winsize,
    /// A bracketed paste: the keys between these two are one piece of text, not typing.
    paste_start,
    paste_end,
    /// The terminal's answer to a request for its clipboard (OSC 52); the text is ours to free.
    paste: []const u8,
    /// The terminal's answer to a colour query (OSC 10 and 11): its own foreground or background.
    color_report: vaxis.Color.Report,
    /// The terminal's light or dark theme changed, or this is its answer to the subscription.
    color_scheme: vaxis.Color.Scheme,
    tick,
    /// A peer of the listener (`--listen`) sent something: `main` serves it before it gives events to `State.handle`, which has nothing to do with it.
    remote,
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

/// The direct bindings: the editor core's command for a libvaxis key. The interface owns them (and the shortcuts, like
/// Ctrl+Q); pages and the scroll are the editor's, which knows the view. Shift extends the selection, Ctrl+Alt+Up and
/// Ctrl+Alt+Down add a caret (Alt+arrows move between panes). Everything else is behind the leader (`keymap.zig`).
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
    // Konsole includes Tab's associated text. Loose matching would also make
    // a plain Tab match Shift+Tab, so Tab needs exact modifier matching.
    if (key.matchExact(vaxis.Key.tab, shift)) return .outdent;
    if (key.matches(vaxis.Key.up, .{ .alt = true, .shift = true })) return .move_lines_up;
    if (key.matches(vaxis.Key.down, .{ .alt = true, .shift = true })) return .move_lines_down;
    // Ctrl+/: the keyboard protocols say it; an old terminal sends the control byte 0x1f, which vaxis passes on as a bare code
    if (key.matches('/', ctrl) or key.matches(0x1f, .{})) return .toggle_comment;
    // Add a caret: the arrows with Alt are the panes' (`handleKey`), so these take Ctrl too
    if (key.matches(vaxis.Key.up, .{ .ctrl = true, .alt = true })) return .add_cursor_above;
    if (key.matches(vaxis.Key.down, .{ .ctrl = true, .alt = true })) return .add_cursor_below;
    if (key.matches('z', ctrl)) return .undo;
    if (key.matches('y', ctrl)) return .redo;
    if (key.matches('a', ctrl)) return .select_all;
    if (key.matches(vaxis.Key.backspace, none)) return .delete_back;
    if (key.matches(vaxis.Key.delete, none)) return .delete_forward;
    if (key.matches(vaxis.Key.enter, none)) return .newline;
    if (key.matchExact(vaxis.Key.tab, none)) return .tab;
    if (key.matches(vaxis.Key.escape, none)) return .collapse;
    return null;
}

/// The marks in the gutter of screen row `row`, in its first column (the line number is right-aligned and never reaches it): `●` in red
/// (palette index 1) for a breakpoint (`snap_row.breakpoint`), a hollow `○` in the same colour when the adapter could not place it
/// (`snap_row.breakpoint_unverified`), `▶` in yellow (index 3, bold) for the line the debugger is stopped at
/// (`snap_row.execution`), which wins when a line has both. Nothing for other rows.
fn drawLineMarks(win: vaxis.Window, row: i17, snap_row: editor.Row) void {
    const mark: vaxis.Segment = if (snap_row.execution)
        .{ .text = "▶", .style = .{ .fg = .{ .index = 3 }, .bold = true } }
    else if (snap_row.breakpoint)
        .{ .text = if (snap_row.breakpoint_unverified) "○" else switch (snap_row.breakpoint_kind) {
            .plain => "●",
            .conditional => "◆",
            .log => "◇",
        }, .style = .{ .fg = .{ .index = 1 } } }
    else if (snap_row.agent_mark)
        .{ .text = "◆", .style = .{ .fg = .{ .index = 5 }, .bold = true } } // an agent's mark: a diamond in magenta, apart from the person's own
    else if (snap_row.user_mark)
        .{ .text = "▪", .style = .{ .fg = .{ .index = 4 }, .bold = true } }
    else if (keymap.status.strongestDiagnostic(snap_row.decorations)) |kind| switch (kind) {
        // a diagnostic on the line, when the debugger has no mark there: the same colours as its underline
        .diagnostic_error => .{ .text = "!", .style = .{ .fg = .{ .index = 1 }, .bold = true } },
        .diagnostic_warning => .{ .text = "!", .style = .{ .fg = .{ .index = 3 }, .bold = true } },
        else => .{ .text = "·", .style = .{ .fg = .{ .index = 4 } } },
    } else return; // no mark on this row
    _ = win.child(.{ .y_off = row, .width = 1, .height = 1 }).print(&.{mark}, .{ .wrap = .none });
}

/// The change bar in the gutter's last column (the line numbers never reach it): a green `▎` (palette index 2) for an added line, blue
/// (index 4) for a modified one, a red `▔` (index 1) at the top of the row where lines were removed (`editor.ChangeMark`), and nothing for
/// a line that is as committed.
fn drawChangeMark(win: vaxis.Window, row: i17, gutter: u16, change: editor.ChangeMark) void {
    const mark: vaxis.Segment = switch (change) {
        .none => return,
        .added => .{ .text = "▎", .style = .{ .fg = .{ .index = 2 } } },
        .modified => .{ .text = "▎", .style = .{ .fg = .{ .index = 4 } } },
        .removed => .{ .text = "▔", .style = .{ .fg = .{ .index = 1 } } },
    };
    _ = win.child(.{ .x_off = gutter - 1, .y_off = row, .width = 1, .height = 1 }).print(&.{mark}, .{ .wrap = .none });
}

/// Where the text starts: a gutter of the mark column (the first, reserved for breakpoints and the debugger's marks, and any later marks), the line numbers (three
/// columns at least, more once the file has 1000 lines) and the change bar's column.
pub fn gutterWidth(total_lines: usize) u16 {
    const digits = @max(3, std.fmt.count("{d}", .{total_lines}));
    return @intCast(digits + 2);
}

/// Brings `snap` up to date for one view drawn in a `width` by `rows` pane: the text area as wide as the pane less the gutter.
/// The gutter's width depends on the number of lines, which the first snapshot of a frame may change (a file that grew past 999
/// lines, say): when the width does change, the snapshot is built once more, which is cheap when nothing else moved.
pub fn refreshView(rt: *editor.Runtime, snap: *editor.Snapshot, view: editor.ViewId, width: u16, rows: u16) !void {
    var gutter = gutterWidth(snap.total_lines);
    rt.setViewWidthOf(view, width -| gutter);
    if (!try rt.snapshotOf(view, snap, rows, 0)) return;
    const wider = gutterWidth(snap.total_lines);
    if (wider == gutter) return;
    gutter = wider;
    rt.setViewWidthOf(view, width -| gutter);
    _ = try rt.snapshotOf(view, snap, rows, 0);
}

/// One snapshot per pane, kept from frame to frame (a snapshot of a view costs a walk over its text): the host owns it, the views
/// are the core's, and a snapshot whose view is gone is freed (`retain`).
pub const Snaps = struct {
    gpa: std.mem.Allocator,
    items: std.ArrayList(Item) = .empty,

    pub const Item = struct { view: editor.ViewId, snap: editor.Snapshot };

    pub fn init(gpa: std.mem.Allocator) Snaps {
        return .{ .gpa = gpa };
    }

    pub fn deinit(s: *Snaps) void {
        for (s.items.items) |*item| item.snap.deinit();
        s.items.deinit(s.gpa);
    }

    /// The snapshot of `view`: the one kept for it, or a new empty one. A snapshot of another view may move in the list as this
    /// grows: its own buffers do not, so a pointer taken before is only stale, never wrong.
    pub fn get(s: *Snaps, view: editor.ViewId) !*editor.Snapshot {
        for (s.items.items) |*item| {
            if (item.view == view) return &item.snap;
        }
        try s.items.append(s.gpa, .{ .view = view, .snap = editor.Snapshot.init(s.gpa) });
        return &s.items.items[s.items.items.len - 1].snap;
    }

    /// Frees the snapshots of the views `views` no longer holds (a closed pane's, or a view a document lost).
    pub fn retain(s: *Snaps, views: []const editor.ViewInfo) void {
        var i: usize = 0;
        while (i < s.items.items.len) {
            var shown = false;
            for (views) |v| {
                if (v.id == s.items.items[i].view) {
                    shown = true;
                    break;
                }
            }
            if (shown) {
                i += 1;
                continue;
            }
            var item = s.items.orderedRemove(i);
            item.snap.deinit();
        }
    }
};

/// How a segment of a row looks: the host's theme. A selection is its own background (a tint, or reverse video when the terminal does not say
/// its colours, and always with `mono`), whatever is under it; syntax classes, diagnostics and search matches are the editor's data, colored here.
fn segmentStyle(seg: editor.Segment, look: chrome.Look) vaxis.Style {
    const mono = look.mono;
    // `mono` wins over the tints: NO_COLOR means the terminal is sent no colours, so the plain look is used instead.
    const tints: ?chrome.Tints = if (mono) null else look.tints;
    var style: vaxis.Style = .{};
    if (seg.syntax) |class| {
        // the style picks the palette colour; a class it leaves alone keeps the terminal's text colour
        if (syntax_style.paletteIndex(look.syntax, class)) |index| style.fg = .{ .index = index };
        if (class == .comment) style.italic = true;
    }
    if (seg.mark) |kind| switch (kind) {
        .syntax, .breakpoint, .execution, .user_mark, .proposal => {},
        .pair => {
            // The bracket pair next to the caret: attributes only, so the text keeps its syntax colour (the colour story is closed).
            style.bold = true;
            style.ul_style = .single;
        },
        .match => {
            if (mono) {
                style.bg = .{ .index = match_bg }; // `mono` keeps the colours the editor had before the terminal could be asked
            } else if (tints) |t| {
                style.bg = rgbOf(t.match);
            } else {
                // The palette's yellow background and black text, as vi does.
                style.bg = .{ .index = 3 };
                style.fg = .{ .index = 0 };
            }
        },
        .match_current => {
            if (mono) {
                style.bg = .{ .index = match_current_bg };
                style.fg = .{ .index = 0 };
            } else if (tints) |t| {
                style.bg = rgbOf(t.match_current);
            } else {
                style.bg = .{ .index = 11 }; // the palette's bright yellow
                style.fg = .{ .index = 0 };
                style.bold = true;
            }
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
    if (seg.selected) {
        // A colour or a match background kept under the selection would paint it in different blocks (and, in reverse video, swap them).
        // Only the diagnostic underline stays: the pair's bold and underline must not survive it.
        style.italic = false;
        if (seg.mark) |kind| if (kind == .pair) {
            style.bold = false;
            style.ul_style = .off;
        };
        style.bg = .default;
        if (mono) {
            style.fg = .default;
            style.reverse = true;
        } else if (tints) |t| {
            // The tint is behind the text, which keeps its own colour: a tint is chosen to leave it readable.
            style.bg = rgbOf(t.selection);
        } else {
            // The terminal's colours are not known: reverse video, like vi.
            style.fg = .default;
            style.bg = .default;
            style.reverse = true;
        }
    }
    return style;
}

/// Tints for the tests: what `chrome.derive` might give for a light, cream terminal. Fixed here so these tests do not depend on `derive`.
const test_tints: chrome.Tints = .{
    .current_line = .{ .r = 250, .g = 243, .b = 222 },
    .status = .{ .r = 235, .g = 228, .b = 208 },
    .selection = .{ .r = 200, .g = 215, .b = 240 },
    .match = .{ .r = 240, .g = 230, .b = 170 },
    .match_current = .{ .r = 235, .g = 200, .b = 90 },
    .number = .{ .r = 160, .g = 160, .b = 150 },
    .number_current = .{ .r = 60, .g = 60, .b = 60 },
    .dim = .{ .r = 120, .g = 120, .b = 110 },
    .badge_select = .{ .bg = .{ .r = 40, .g = 90, .b = 200 }, .fg = .{ .r = 255, .g = 255, .b = 255 } },
    .badge_rec = .{ .bg = .{ .r = 190, .g = 40, .b = 40 }, .fg = .{ .r = 255, .g = 255, .b = 255 } },
    .badge_leader = .{ .bg = .{ .r = 200, .g = 130, .b = 20 }, .fg = .{ .r = 0, .g = 0, .b = 0 } },
};
const tinted: chrome.Look = .{ .tints = test_tints };
const plain_look: chrome.Look = .{};
const mono_look: chrome.Look = .{ .mono = true };

fn rgbOf(c: chrome.Rgb) vaxis.Cell.Color {
    return .{ .rgb = .{ c.r, c.g, c.b } };
}

test "tinted: a selection is the tint behind the text, which keeps its own colour; a match is a tint too" {
    const plain = segmentStyle(.{ .start = 0, .end = 1, .selected = true, .syntax = null, .mark = null }, tinted);
    try std.testing.expect(!plain.reverse and !plain.italic);
    try std.testing.expectEqual(rgbOf(test_tints.selection), plain.bg);
    try std.testing.expectEqual(vaxis.Cell.Color.default, plain.fg); // no lifting to white: the terminal's own text colour
    const kw = segmentStyle(.{ .start = 0, .end = 1, .selected = true, .syntax = .keyword, .mark = .match }, tinted);
    try std.testing.expectEqual(rgbOf(test_tints.selection), kw.bg); // the selection wins over a match
    try std.testing.expectEqual(vaxis.Cell.Color{ .index = 1 }, kw.fg); // and a keyword stays the palette's own colour
    const comment = segmentStyle(.{ .start = 0, .end = 1, .selected = true, .syntax = .comment, .mark = null }, tinted);
    try std.testing.expect(!comment.italic);
    try std.testing.expectEqual(vaxis.Cell.Color{ .index = 8 }, comment.fg);
    const soft = segmentStyle(.{ .start = 0, .end = 1, .selected = false, .syntax = .string, .mark = .match }, tinted);
    try std.testing.expectEqual(rgbOf(test_tints.match), soft.bg);
    try std.testing.expectEqual(vaxis.Cell.Color{ .index = 2 }, soft.fg);
    const strong = segmentStyle(.{ .start = 0, .end = 1, .selected = false, .syntax = .string, .mark = .match_current }, tinted);
    try std.testing.expectEqual(rgbOf(test_tints.match_current), strong.bg);
    try std.testing.expectEqual(vaxis.Cell.Color{ .index = 2 }, strong.fg); // the text colour is not forced to black any more
}

test "syntax colours are few: keyword, string, number and a dim comment; the rest keeps the terminal's text colour" {
    // Seven hues made the text busy. Like vim's own, only what is worth finding at a glance is coloured; a function, a type,
    // an operator or a bracket is not. The same in every look that has colours.
    for ([_]chrome.Look{ tinted, plain_look }) |look| {
        const want = [_]struct { editor.SyntaxClass, ?u8 }{
            .{ .keyword, 1 },     .{ .string, 2 },   .{ .number, 5 },      .{ .comment, 8 },
            .{ .function, null }, .{ .type, null },  .{ .operator, null }, .{ .punctuation, null },
            .{ .variable, null }, .{ .plain, null },
        };
        for (want) |w| {
            const s = segmentStyle(.{ .start = 0, .end = 1, .selected = false, .syntax = w[0], .mark = null }, look);
            if (w[1]) |index| {
                try std.testing.expect(vaxis.Cell.Color.eql(s.fg, .{ .index = index }));
            } else {
                try std.testing.expect(s.fg == .default);
            }
            try std.testing.expect(s.italic == (w[0] == .comment));
            try std.testing.expect(!s.bold and !s.reverse and s.bg == .default);
        }
    }
}

test "the syntax style picks the palette colours: variant 2 of rich, and none" {
    const rich2: chrome.Look = .{ .syntax = .{ .density = .rich, .variant = 2 } };
    const want = [_]struct { editor.SyntaxClass, ?u8 }{ .{ .keyword, 4 }, .{ .string, 2 }, .{ .number, 5 }, .{ .function, 3 }, .{ .type, 6 }, .{ .operator, 1 }, .{ .comment, 8 } };
    for ([_]chrome.Look{ rich2, .{ .tints = test_tints, .syntax = rich2.syntax } }) |look| {
        for (want) |w| {
            const s = segmentStyle(.{ .start = 0, .end = 1, .selected = false, .syntax = w[0], .mark = null }, look);
            try std.testing.expect(vaxis.Cell.Color.eql(s.fg, .{ .index = w[1].? }));
        }
    }
    // none: only the comment is coloured
    const none: chrome.Look = .{ .syntax = .{ .density = .none } };
    const kw = segmentStyle(.{ .start = 0, .end = 1, .selected = false, .syntax = .keyword, .mark = null }, none);
    try std.testing.expect(kw.fg == .default);
    const comment = segmentStyle(.{ .start = 0, .end = 1, .selected = false, .syntax = .comment, .mark = null }, none);
    try std.testing.expect(vaxis.Cell.Color.eql(comment.fg, .{ .index = 8 }) and comment.italic);
    // quiet leaves a function alone, even in variant 3
    const quiet3: chrome.Look = .{ .syntax = .{ .density = .quiet, .variant = 3 } };
    const f = segmentStyle(.{ .start = 0, .end = 1, .selected = false, .syntax = .function, .mark = null }, quiet3);
    try std.testing.expect(f.fg == .default);
}

test "a bracket pair is bold and underlined in every look, and the selection wins over it" {
    for ([_]chrome.Look{ tinted, plain_look, mono_look }) |look| {
        const p = segmentStyle(.{ .start = 0, .end = 1, .selected = false, .syntax = .keyword, .mark = .pair }, look);
        try std.testing.expect(p.bold and p.ul_style == .single);
        try std.testing.expect(!p.reverse and p.bg == .default); // attributes only: no tint to hold to contrast limits
        const plain = segmentStyle(.{ .start = 0, .end = 1, .selected = false, .syntax = .keyword, .mark = null }, look);
        try std.testing.expect(vaxis.Cell.Color.eql(p.fg, plain.fg)); // the text keeps its colour
        const sel = segmentStyle(.{ .start = 0, .end = 1, .selected = true, .syntax = .keyword, .mark = .pair }, look);
        try std.testing.expect(!sel.bold and sel.ul_style == .off);
    }
}

test "plain (the terminal's colours are not known): a selection is reverse video, matches are the palette's yellow, nothing is tinted" {
    for ([_]?editor.SyntaxClass{ null, .keyword, .comment }) |class| {
        const s = segmentStyle(.{ .start = 0, .end = 1, .selected = true, .syntax = class, .mark = .match }, plain_look);
        try std.testing.expect(s.reverse and s.fg == .default and s.bg == .default and !s.italic);
    }
    const unselected = segmentStyle(.{ .start = 0, .end = 1, .selected = false, .syntax = .keyword, .mark = null }, plain_look);
    try std.testing.expect(!unselected.reverse and unselected.bg == .default and vaxis.Cell.Color.eql(unselected.fg, .{ .index = 1 }));
    const soft = segmentStyle(.{ .start = 0, .end = 1, .selected = false, .syntax = null, .mark = .match }, plain_look);
    try std.testing.expectEqual(vaxis.Cell.Color{ .index = 3 }, soft.bg);
    try std.testing.expectEqual(vaxis.Cell.Color{ .index = 0 }, soft.fg);
    const strong = segmentStyle(.{ .start = 0, .end = 1, .selected = false, .syntax = null, .mark = .match_current }, plain_look);
    try std.testing.expectEqual(vaxis.Cell.Color{ .index = 11 }, strong.bg);
    try std.testing.expect(strong.bold);
    // NO_COLOR wins over tints: reverse video, whatever is under it
    const m = segmentStyle(.{ .start = 0, .end = 1, .selected = true, .syntax = .keyword, .mark = .match }, .{ .tints = test_tints, .mono = true });
    try std.testing.expect(m.reverse and m.fg == .default and m.bg == .default);
}

/// The search matches' colours under `mono` (NO_COLOR): the muted olive and amber the editor used before it could ask the terminal. Plain mode
/// uses the palette's yellow (3 and 11); tinted mode uses the tints of the terminal's own background (`chrome.Tints`), so the editor follows the
/// theme. Plain mode's bar and selection are reverse video, as vi does.
const match_bg: u8 = 58;
const match_current_bg: u8 = 178;

/// A line number in the gutter, a tint of the terminal's background when it says its colours (`look.tints`): dimmer than the text, or brighter
/// and bold on the caret's line. Plain mode uses the palette's grey; `mono` ignores the tints and does the same. The stripe of the caret's line
/// starts at the text, as in the window.
fn lineNumberStyle(current: bool, look: chrome.Look) vaxis.Style {
    if (!look.mono) {
        if (look.tints) |t| {
            if (!current) return .{ .fg = rgbOf(t.number) };
            return .{ .fg = rgbOf(t.number_current), .bold = true };
        }
    }
    if (!current) return .{ .fg = .{ .index = 8 } };
    return .{ .fg = .default, .bold = true };
}

/// The caret's line is a shade off the background: a segment with no background of its own gets the tint. A selected segment (reverse video)
/// is left alone, so the selection stays one plain block, and so is a match or a caret cell that has its own background. Plain mode and `mono`
/// tint nothing (the terminal's colours are not known, or may not be sent).
fn onCurrentLine(style: vaxis.Style, look: chrome.Look) vaxis.Style {
    if (look.mono) return style;
    const tints = look.tints orelse return style;
    var out = style;
    if (!out.reverse and out.bg == .default) out.bg = rgbOf(tints.current_line);
    return out;
}

/// The status bar's base: a tint of the terminal's background when it says its colours; otherwise (plain, and always with `mono`: NO_COLOR
/// sends no colours, so a band would vanish) reverse video, like vi.
fn statusBase(look: chrome.Look) vaxis.Style {
    if (!look.mono) {
        if (look.tints) |t| return .{ .bg = rgbOf(t.status) };
    }
    return .{ .reverse = true };
}

/// A tone of the status bar as a terminal style, over the bar's base (the tinted band, or reverse video). The badges are small labels: solid
/// colours with their own text when the terminal's colours are known, and bold reverse video otherwise (plain and `mono`). `.dim` is the dim
/// attribute when there is no tint, and the tint's dim colour otherwise; the other tones are palette colours, which follow the theme.
fn toneStyle(tone: keymap.status.Tone, base: vaxis.Style, look: chrome.Look) vaxis.Style {
    // `mono` wins over the tints: no colour is sent.
    const tints: ?chrome.Tints = if (look.mono) null else look.tints;
    if (tints) |t| {
        switch (tone) {
            .badge_select, .badge_carets => return badgeStyle(t.badge_select),
            .badge_rec, .badge_listen => return badgeStyle(t.badge_rec), // attached programs are as much to notice as a recording
            .badge_leader => return badgeStyle(t.badge_leader),
            else => {},
        }
    } else switch (tone) {
        // No colours: the badges are bold reverse video, like the bar they sit on.
        .badge_select, .badge_carets, .badge_rec, .badge_leader, .badge_listen => return .{ .reverse = true, .bold = true },
        else => {},
    }
    var out: vaxis.Style = switch (tone) {
        .plain, .message => .{},
        .name => .{ .bold = true },
        .dim => if (tints) |t| .{ .fg = rgbOf(t.dim) } else .{ .dim = true },
        .notice => .{ .fg = .{ .index = 3 }, .bold = true },
        .bad => .{ .fg = .{ .index = 1 }, .bold = true },
        .warn => .{ .fg = .{ .index = 3 } },
        .info => .{ .fg = .{ .index = 4 } },
        .badge_select, .badge_carets, .badge_rec, .badge_leader, .badge_listen => unreachable, // returned above
    };
    if (out.bg == .default) out.bg = base.bg;
    out.reverse = base.reverse;
    return out;
}

/// A badge's solid colour and the text on it, when the terminal's colours are known.
fn badgeStyle(badge: chrome.Badge) vaxis.Style {
    return .{ .fg = rgbOf(badge.fg), .bg = rgbOf(badge.bg), .bold = true };
}

/// A tone of the window's bar: foreground and attributes only. The window's bar has no background of its own in any look (tinted, plain and
/// `mono`), so no tone may set one, nor turn on reverse video: the terminal's own background shows through. The colours are the pane bar's own
/// (the tint's dim, the palette's notice/warn/bad/info); a badge is bold in its accent colour, without the solid label a pane bar's badge has.
fn globalToneStyle(tone: keymap.status.Tone, look: chrome.Look) vaxis.Style {
    // `mono` wins over the tints: no colour is sent at all.
    const tints: ?chrome.Tints = if (look.mono) null else look.tints;
    return switch (tone) {
        .plain, .message => .{},
        .name => .{ .bold = true },
        .dim => if (tints) |t| .{ .fg = rgbOf(t.dim) } else .{ .dim = true },
        .notice => .{ .fg = .{ .index = 3 }, .bold = true },
        .bad => .{ .fg = .{ .index = 1 }, .bold = true },
        .warn => .{ .fg = .{ .index = 3 } },
        .info => .{ .fg = .{ .index = 4 } },
        .badge_select, .badge_carets, .badge_rec, .badge_leader, .badge_listen => globalBadgeStyle(tone, tints),
    };
}

/// A badge on the window's bar: bold, in its accent colour, with no label background (the bar has none). Without the terminal's colours the
/// palette's own colours stand in, so a badge is still told apart.
fn globalBadgeStyle(tone: keymap.status.Tone, tints: ?chrome.Tints) vaxis.Style {
    if (tints) |t| {
        const badge = switch (tone) {
            .badge_rec, .badge_listen => t.badge_rec,
            .badge_leader => t.badge_leader,
            else => t.badge_select,
        };
        return .{ .fg = rgbOf(badge.bg), .bold = true };
    }
    const index: u8 = switch (tone) {
        .badge_rec, .badge_listen => 1,
        .badge_leader => 3,
        else => 4,
    };
    return .{ .fg = .{ .index = index }, .bold = true };
}

test "tinted chrome: numbers, the caret's line and the status bar are tints of the terminal's own background" {
    const other = lineNumberStyle(false, tinted);
    const here = lineNumberStyle(true, tinted);
    try std.testing.expectEqual(rgbOf(test_tints.number), other.fg);
    try std.testing.expectEqual(rgbOf(test_tints.number_current), here.fg);
    try std.testing.expect(here.bold and !other.bold and here.bg == .default); // the stripe starts at the text

    const line = onCurrentLine(.{ .fg = .{ .index = 5 } }, tinted);
    try std.testing.expectEqual(rgbOf(test_tints.current_line), line.bg);
    try std.testing.expectEqual(vaxis.Cell.Color{ .index = 5 }, line.fg);
    try std.testing.expect(onCurrentLine(.{ .reverse = true }, tinted).bg == .default); // a selection stays one plain block
    try std.testing.expectEqual(vaxis.Cell.Color{ .index = 3 }, onCurrentLine(.{ .bg = .{ .index = 3 } }, tinted).bg); // its own background wins

    const base = statusBase(tinted);
    try std.testing.expectEqual(rgbOf(test_tints.status), base.bg);
    try std.testing.expect(!base.reverse);
    const select = toneStyle(.badge_select, base, tinted);
    try std.testing.expectEqual(rgbOf(test_tints.badge_select.bg), select.bg);
    try std.testing.expectEqual(rgbOf(test_tints.badge_select.fg), select.fg);
    try std.testing.expect(select.bold and !select.reverse);
    try std.testing.expectEqual(rgbOf(test_tints.badge_rec.bg), toneStyle(.badge_rec, base, tinted).bg);
    try std.testing.expectEqual(rgbOf(test_tints.badge_leader.bg), toneStyle(.badge_leader, base, tinted).bg);
    const dim = toneStyle(.dim, base, tinted);
    try std.testing.expectEqual(rgbOf(test_tints.dim), dim.fg);
    try std.testing.expectEqual(rgbOf(test_tints.status), dim.bg); // on the band
}

test "plain chrome (like vi): reverse video bar, no caret-line tint, palette grey numbers, bold reverse badges" {
    const other = lineNumberStyle(false, plain_look);
    const here = lineNumberStyle(true, plain_look);
    try std.testing.expectEqual(vaxis.Cell.Color{ .index = 8 }, other.fg);
    try std.testing.expect(here.bold and here.fg == .default);

    try std.testing.expect(onCurrentLine(.{ .fg = .{ .index = 5 } }, plain_look).bg == .default); // nothing is tinted
    try std.testing.expect(statusBase(plain_look).reverse);
    try std.testing.expect(statusBase(mono_look).reverse);
    for ([_]keymap.status.Tone{ .badge_select, .badge_rec, .badge_leader, .badge_carets, .badge_listen }) |b| {
        const own = toneStyle(b, statusBase(plain_look), plain_look);
        try std.testing.expect(own.reverse and own.bold);
        try std.testing.expect(toneStyle(b, statusBase(mono_look), mono_look).reverse);
    }
    const dim = toneStyle(.dim, statusBase(plain_look), plain_look);
    try std.testing.expect(dim.dim and dim.reverse and dim.fg == .default);
}

/// The terminal's direct keys, as the menus show them beside an action (`keymap.Shortcut`). Only keys that `handleKey` below does handle as the
/// binding says (the test "every shortcut ... is a key" runs each one); `Ctrl+/` is a terminal key, and the window has none.
const shortcuts: []const keymap.Shortcut = &.{
    .{ .binding = .{ .editor = "history.undo" }, .keys = "Ctrl+Z" },
    .{ .binding = .{ .editor = "history.redo" }, .keys = "Ctrl+Y" },
    .{ .binding = .{ .editor = "select.all" }, .keys = "Ctrl+A" },
    .{ .binding = .{ .editor = "edit.toggle_comment" }, .keys = "Ctrl+/" },
    .{ .binding = .{ .editor = "edit.outdent" }, .keys = "Shift+Tab" },
    .{ .binding = .{ .editor = "cursor.add_above" }, .keys = "Ctrl+Alt+Up" },
    .{ .binding = .{ .editor = "cursor.add_below" }, .keys = "Ctrl+Alt+Down" },
    .{ .binding = .{ .editor = "edit.move_lines_up" }, .keys = "Alt+Shift+Up" },
    .{ .binding = .{ .editor = "edit.move_lines_down" }, .keys = "Alt+Shift+Down" },
    .{ .binding = .{ .editor = "edit.delete_word_back" }, .keys = "Alt+Backspace" },
    .{ .binding = .{ .editor = "edit.delete_word_forward" }, .keys = "Ctrl+Delete" },
    .{ .binding = .{ .editor = "file.save" }, .keys = "Ctrl+S" },
    .{ .binding = .{ .editor = "search.next" }, .keys = "F3" },
    .{ .binding = .{ .editor = "search.previous" }, .keys = "Shift+F3" },
    .{ .binding = .{ .shell = .pane_mode }, .keys = "Alt+W" },
    .{ .binding = .{ .shell = .buffer_mode }, .keys = "Alt+B" },
    .{ .binding = .{ .shell = .dock_left }, .keys = "Alt+1" },
    .{ .binding = .{ .shell = .dock_right }, .keys = "Alt+2" },
    .{ .binding = .{ .shell = .dock_bottom }, .keys = "Alt+3" },
    .{ .binding = .{ .shell = .dock_tab_previous }, .keys = "Alt+," },
    .{ .binding = .{ .shell = .dock_tab_next }, .keys = "Alt+." },
    .{ .binding = .{ .shell = .copy }, .keys = "Ctrl+C" },
    .{ .binding = .{ .shell = .cut }, .keys = "Ctrl+X" },
    .{ .binding = .{ .shell = .paste }, .keys = "Ctrl+V" },
    .{ .binding = .{ .shell = .file_open }, .keys = "Ctrl+O" },
    .{ .binding = .{ .shell = .quick_open }, .keys = "Ctrl+P" },
    .{ .binding = .{ .shell = .find }, .keys = "Ctrl+F" },
    .{ .binding = .{ .shell = .replace }, .keys = "Ctrl+R" },
    .{ .binding = .{ .shell = .goto_line }, .keys = "Ctrl+G" },
    .{ .binding = .{ .shell = .quit }, .keys = "Ctrl+Q" },
    .{ .binding = .{ .shell = .palette }, .keys = "F1" },
    .{ .binding = .{ .shell = .palette }, .keys = "Alt+P" },
};

/// The key event a shortcut's `keys` name, for the tests: only the keys of `shortcuts`.
fn shortcutKey(keys: []const u8) ?vaxis.Key {
    const ctrl: vaxis.Key.Modifiers = .{ .ctrl = true };
    const alt: vaxis.Key.Modifiers = .{ .alt = true };
    const shift: vaxis.Key.Modifiers = .{ .shift = true };
    const alt_shift: vaxis.Key.Modifiers = .{ .alt = true, .shift = true };
    const ctrl_alt: vaxis.Key.Modifiers = .{ .ctrl = true, .alt = true };
    const table = [_]struct { keys: []const u8, key: vaxis.Key }{
        .{ .keys = "Ctrl+Z", .key = .{ .codepoint = 'z', .mods = ctrl } },
        .{ .keys = "Ctrl+Y", .key = .{ .codepoint = 'y', .mods = ctrl } },
        .{ .keys = "Ctrl+A", .key = .{ .codepoint = 'a', .mods = ctrl } },
        .{ .keys = "Ctrl+/", .key = .{ .codepoint = '/', .mods = ctrl } },
        .{ .keys = "Shift+Tab", .key = .{ .codepoint = vaxis.Key.tab, .mods = shift } },
        .{ .keys = "Ctrl+Alt+Up", .key = .{ .codepoint = vaxis.Key.up, .mods = ctrl_alt } },
        .{ .keys = "Ctrl+Alt+Down", .key = .{ .codepoint = vaxis.Key.down, .mods = ctrl_alt } },
        .{ .keys = "Alt+Shift+Up", .key = .{ .codepoint = vaxis.Key.up, .mods = alt_shift } },
        .{ .keys = "Alt+Shift+Down", .key = .{ .codepoint = vaxis.Key.down, .mods = alt_shift } },
        .{ .keys = "Alt+Backspace", .key = .{ .codepoint = vaxis.Key.backspace, .mods = alt } },
        .{ .keys = "Ctrl+Backspace", .key = .{ .codepoint = vaxis.Key.backspace, .mods = ctrl } },
        .{ .keys = "Ctrl+Delete", .key = .{ .codepoint = vaxis.Key.delete, .mods = ctrl } },
        .{ .keys = "Ctrl+S", .key = .{ .codepoint = 's', .mods = ctrl } },
        .{ .keys = "Ctrl+C", .key = .{ .codepoint = 'c', .mods = ctrl } },
        .{ .keys = "Ctrl+X", .key = .{ .codepoint = 'x', .mods = ctrl } },
        .{ .keys = "Ctrl+V", .key = .{ .codepoint = 'v', .mods = ctrl } },
        .{ .keys = "Ctrl+O", .key = .{ .codepoint = 'o', .mods = ctrl } },
        .{ .keys = "Ctrl+P", .key = .{ .codepoint = 'p', .mods = ctrl } },
        .{ .keys = "Ctrl+F", .key = .{ .codepoint = 'f', .mods = ctrl } },
        .{ .keys = "Ctrl+R", .key = .{ .codepoint = 'r', .mods = ctrl } },
        .{ .keys = "Ctrl+G", .key = .{ .codepoint = 'g', .mods = ctrl } },
        .{ .keys = "Ctrl+Q", .key = .{ .codepoint = 'q', .mods = ctrl } },
        .{ .keys = "F1", .key = .{ .codepoint = vaxis.Key.f1 } },
        .{ .keys = "Alt+P", .key = .{ .codepoint = 'p', .mods = alt } },
        .{ .keys = "F3", .key = .{ .codepoint = vaxis.Key.f3 } },
        .{ .keys = "Shift+F3", .key = .{ .codepoint = vaxis.Key.f3, .mods = shift } },
        .{ .keys = "Alt+W", .key = .{ .codepoint = 'w', .mods = alt } },
        .{ .keys = "Alt+B", .key = .{ .codepoint = 'b', .mods = alt } },
        .{ .keys = "Alt+1", .key = .{ .codepoint = '1', .mods = alt } },
        .{ .keys = "Alt+2", .key = .{ .codepoint = '2', .mods = alt } },
        .{ .keys = "Alt+3", .key = .{ .codepoint = '3', .mods = alt } },
        .{ .keys = "Alt+,", .key = .{ .codepoint = ',', .mods = alt } },
        .{ .keys = "Alt+.", .key = .{ .codepoint = '.', .mods = alt } },
    };
    for (table) |t| if (std.mem.eql(u8, t.keys, keys)) return t.key;
    return null;
}

fn pressShortcut(ctx: *anyopaque, gpa: std.mem.Allocator, rt: *editor.Runtime, ui: *keymap.Ui, keys: []const u8) anyerror!void {
    _ = ctx;
    try handleKey(gpa, rt, ui, shortcutKey(keys) orelse return error.NoKeyForShortcut);
}

test "every shortcut the terminal shows is a key that does what its binding does" {
    var ctx: u8 = 0;
    try keymap.shortcuts.expectTruthful(std.testing.allocator, shortcuts, &ctx, pressShortcut);
}

test "the terminal shows the shortcuts everybody expects" {
    const want = [_]struct { keys: []const u8, binding: keymap.Binding }{
        .{ .keys = "Ctrl+Z", .binding = .{ .editor = "history.undo" } },
        .{ .keys = "Ctrl+Y", .binding = .{ .editor = "history.redo" } },
        .{ .keys = "Ctrl+A", .binding = .{ .editor = "select.all" } },
        .{ .keys = "Ctrl+/", .binding = .{ .editor = "edit.toggle_comment" } },
        .{ .keys = "Shift+Tab", .binding = .{ .editor = "edit.outdent" } },
        .{ .keys = "Ctrl+Alt+Up", .binding = .{ .editor = "cursor.add_above" } },
        .{ .keys = "Ctrl+Alt+Down", .binding = .{ .editor = "cursor.add_below" } },
        .{ .keys = "Alt+Shift+Up", .binding = .{ .editor = "edit.move_lines_up" } },
        .{ .keys = "Alt+Shift+Down", .binding = .{ .editor = "edit.move_lines_down" } },
        .{ .keys = "Alt+Backspace", .binding = .{ .editor = "edit.delete_word_back" } },
        .{ .keys = "Ctrl+Delete", .binding = .{ .editor = "edit.delete_word_forward" } },
        .{ .keys = "Ctrl+S", .binding = .{ .editor = "file.save" } },
        .{ .keys = "F3", .binding = .{ .editor = "search.next" } },
        .{ .keys = "Shift+F3", .binding = .{ .editor = "search.previous" } },
        .{ .keys = "Ctrl+C", .binding = .{ .shell = .copy } },
        .{ .keys = "Ctrl+X", .binding = .{ .shell = .cut } },
        .{ .keys = "Ctrl+V", .binding = .{ .shell = .paste } },
        .{ .keys = "Ctrl+O", .binding = .{ .shell = .file_open } },
        .{ .keys = "Ctrl+P", .binding = .{ .shell = .quick_open } },
        .{ .keys = "Ctrl+F", .binding = .{ .shell = .find } },
        .{ .keys = "Ctrl+R", .binding = .{ .shell = .replace } },
        .{ .keys = "Ctrl+G", .binding = .{ .shell = .goto_line } },
        .{ .keys = "Ctrl+Q", .binding = .{ .shell = .quit } },
        .{ .keys = "F1", .binding = .{ .shell = .palette } },
    };
    for (want) |w| {
        try std.testing.expectEqualStrings(w.keys, keymap.shortcuts.lookup(shortcuts, w.binding) orelse return error.MissingShortcut);
    }
    // The palette has two direct keys: Alt+P beside F1. The first in the table (F1) is the one the palette and the leader's list show beside
    // the action, and Alt+P is there too.
    var palette_keys: usize = 0;
    for (shortcuts) |s| {
        if (!keymap.sameBinding(s.binding, .{ .shell = .palette })) continue;
        palette_keys += 1;
        if (std.mem.eql(u8, s.keys, "Alt+P")) try std.testing.expectEqualStrings("F1", keymap.shortcuts.lookup(shortcuts, s.binding).?);
    }
    try std.testing.expectEqual(@as(usize, 2), palette_keys);
}

test "the terminal hands its shortcuts to the Ui" {
    var ui: keymap.Ui = .{};
    initUi(&ui);
    try std.testing.expect(ui.shortcuts.len == shortcuts.len);
}

/// The terminal's own foreground and background, when it has said both.
const TermColours = struct { fg: chrome.Rgb, bg: chrome.Rgb };

/// How far the text of a dim reverse-video cell is faded toward the bar it is on, in percent (what xterm's dim looks like on a bar).
const dim_fade_percent = 45;

/// What `color` shows as when it is the colour of a reverse-video cell: the terminal's own when it is the default, its value when it is an
/// RGB one, and null for a palette index (the terminal alone knows that colour).
fn resolveColour(color: vaxis.Cell.Color, terminal: chrome.Rgb) ?chrome.Rgb {
    return switch (color) {
        .default => terminal,
        .rgb => |c| .{ .r = c[0], .g = c[1], .b = c[2] },
        .index => null,
    };
}

/// Makes the dim of a reverse-video cell the same on every terminal. The two attributes together mean different things: xterm and the
/// terminals that follow it dim the text on the bar, Windows Terminal dims the colour that reverse makes the background, so a dim part of the
/// status bar or of a selected menu row came out as a darker block with the text unchanged. Where the terminal's colours are known the cell is
/// drawn without either attribute, with the bar's colour as its background and the text faded toward it (what the first kind of terminal
/// shows); otherwise, or for a palette colour, the dim is dropped and the part keeps the bar's colour and the text's. Only called on
/// Windows: the terminals that dim the text are left as they were.
fn dimOnReverse(cells: []vaxis.Cell, terminal: ?TermColours) void {
    for (cells) |*c| if (c.style.dim and c.style.reverse) {
        c.style.dim = false;
        const t = terminal orelse continue;
        // reverse swaps the two: the cell's foreground is the bar, its background is what the text is drawn in
        const bar = resolveColour(c.style.fg, t.fg) orelse continue;
        const text = resolveColour(c.style.bg, t.bg) orelse continue;
        c.style.reverse = false;
        c.style.bg = rgbOf(bar);
        c.style.fg = rgbOf(chrome.blend(text, bar, dim_fade_percent));
    };
}

test "dim on reverse video becomes faded text on the bar when the colours are known, anything else keeps its style" {
    const term: TermColours = .{ .fg = .{ .r = 200, .g = 200, .b = 200 }, .bg = .{ .r = 20, .g = 20, .b = 20 } };
    var cells = [_]vaxis.Cell{
        .{ .char = .{ .grapheme = "a" }, .style = .{ .reverse = true, .dim = true } },
        .{ .char = .{ .grapheme = "b" }, .style = .{ .dim = true } },
        .{ .char = .{ .grapheme = "c" }, .style = .{ .reverse = true } },
        .{ .char = .{ .grapheme = "d" }, .style = .{ .reverse = true, .dim = true, .bold = true } },
        .{ .char = .{ .grapheme = "e" }, .style = .{ .reverse = true, .dim = true, .fg = .{ .index = 3 } } },
    };
    dimOnReverse(&cells, term);
    // the bar is the terminal's foreground, the text between its background and the bar: no reverse, no dim
    try std.testing.expect(!cells[0].style.reverse and !cells[0].style.dim);
    try std.testing.expectEqual(rgbOf(term.fg), cells[0].style.bg);
    try std.testing.expectEqual(rgbOf(chrome.blend(term.bg, term.fg, dim_fade_percent)), cells[0].style.fg);
    try std.testing.expect(cells[1].style.dim and !cells[1].style.reverse); // dim text on the terminal's own background stays dim
    try std.testing.expect(cells[2].style.reverse and !cells[2].style.dim);
    try std.testing.expect(!cells[3].style.reverse and cells[3].style.bold and !cells[3].style.dim);
    // a palette colour cannot be faded: the dim is dropped and the cell stays reverse video
    try std.testing.expect(cells[4].style.reverse and !cells[4].style.dim);
}

test "dim on reverse video loses the dim when the terminal's colours are not known" {
    var cells = [_]vaxis.Cell{
        .{ .char = .{ .grapheme = "a" }, .style = .{ .reverse = true, .dim = true } },
    };
    dimOnReverse(&cells, null);
    try std.testing.expect(cells[0].style.reverse and !cells[0].style.dim);
    try std.testing.expectEqual(vaxis.Cell.Color.default, cells[0].style.fg);
}

/// Cells and slices of text are kept by reference until the next render: anything formatted for a frame
/// is allocated from `frame`, which is reset after the render. `snaps` holds one snapshot per pane's view (the host's: the
/// panes are the host's too, `keymap.panes`); `draw` places them from the window every frame, so a resize needs nothing else.
pub fn draw(win: vaxis.Window, rt: *editor.Runtime, snaps: *Snaps, ui: *keymap.Ui, frame: std.mem.Allocator, look: chrome.Look) !void {
    const chord = &ui.chord;
    win.clear();
    if (win.width < 8 or win.height < 3) {
        ui.hover_visible = false;
        return;
    }

    // The panes hold the window less their bars' row and the window's own bar: the row under a pane is its bar (the row under the panes at the
    // bottom), and the last row of the window is the global bar.
    const text_h: u16 = win.height - 2;
    ui.setPaneArea(.{ .x = 0, .y = 0, .w = win.width, .h = text_h }, 1);
    try ui.syncPanes(snaps.gpa, rt);
    try ui.debugSync(snaps.gpa, rt); // may open or close the bottom dock: the docks below are placed after it
    try ui.diffSync(snaps.gpa, rt); // the diff of the right dock, made again when the text or the commit moved
    try ui.agentSync(snaps.gpa, rt); // the thread of the left dock, taken again when the agent said something
    try ui.treeSync(snaps.gpa, rt); // the files tree, built again when the disk or git's status moved

    // The list, when one is open, is drawn over the bottom of the panes' area (not over their bars): the focused pane is snapshotted with the
    // rows above it, so the core keeps the caret (and the line it opened) off the rows the list covers.
    // It reaches down over the lowest pane's bar too: it ends on the row just above the window's bar.
    const list_room: u16 = text_h + 1;
    const list_h: u16 = @intCast(try ui.overlayRows(frame, rt, list_room));

    // The views that are shown now: a snapshot whose view is gone (a closed pane, a view a document lost) goes with it.
    const views = try rt.views(snaps.gpa);
    defer snaps.gpa.free(views);
    snaps.retain(views);

    const focused = rt.focusedView();
    var placed_buf: [keymap.panes.max_panes]keymap.panes.Placed = undefined;
    var placed = ui.placedPanes(&placed_buf);
    if (placed.len == 0) {
        // no tree yet (the first `syncPanes` makes one): the focused view fills the pane area, as the one pane did before
        placed_buf[0] = .{ .view = focused, .rect = .{ .x = 0, .y = 0, .w = win.width, .h = text_h } };
        placed = placed_buf[0..1];
    }
    var dock_buf: [3]keymap.Ui.PlacedDock = undefined;
    const docks = ui.placedDocks(&dock_buf);

    var focused_pane: keymap.panes.Placed = placed[0];
    for (placed) |pane| {
        if (pane.view == focused) focused_pane = pane;
        if (pane.rect.w == 0 or pane.rect.h == 0) continue;
        const snap = try snaps.get(pane.view);
        var rows: u16 = @intCast(pane.rect.h);
        if (pane.view == focused and list_h > 0) {
            const list_top: u32 = @as(u32, list_room) -| list_h;
            const covered = (pane.rect.y + pane.rect.h) -| list_top;
            rows = @intCast(@max(1, pane.rect.h -| covered));
        }
        try refreshView(rt, snap, pane.view, @intCast(pane.rect.w), rows);
        const pane_win = win.child(.{
            .x_off = @intCast(pane.rect.x),
            .y_off = @intCast(pane.rect.y),
            .width = @intCast(pane.rect.w),
            .height = @intCast(pane.rect.h),
        });
        try drawText(pane_win, snap, frame, look);
    }

    drawSeams(win, placed, docks, look);
    for (docks) |dock| try drawDock(win, ui, frame, dock, look);
    // where a pane would go in the keyboard move mode (`Alt+W m`): a box in the middle of the chosen place, over the text
    if (ui.moveTarget()) |target| drawMoveBox(win, target);

    // What has the pane to itself: its completion list, its hover box and its caret, all counted from its own cells.
    const pane_win = win.child(.{
        .x_off = @intCast(focused_pane.rect.x),
        .y_off = @intCast(focused_pane.rect.y),
        .width = @intCast(focused_pane.rect.w),
        .height = @intCast(focused_pane.rect.h),
    });
    const snap = try snaps.get(focused_pane.view);
    const gutter = gutterWidth(snap.total_lines);
    const pane_h: u16 = @intCast(focused_pane.rect.h);
    const pane_w = pane_win.width;

    if (snap.completion_open and !ui.modal() and !chord.active()) try drawCompletion(pane_win, snap, gutter, pane_h, frame);

    // the hover box: after the text, before the bars and the lists; a list, the prompt or the completion list wins
    var hovered = false;
    if (!ui.modal() and !chord.active() and !snap.completion_open) {
        var caret: ?struct { x: usize, y: usize } = null;
        for (snap.rows(), 0..) |snap_row, row_i| {
            if (snap_row.primary) |at| {
                caret = .{ .x = gutter + snap_row.col(at), .y = row_i };
                break;
            }
        }
        if (caret) |c| {
            if (try ui.hoverView(frame, snap.hover_text, c.x, c.y, pane_w, pane_h)) |view| {
                drawHover(pane_win, view);
                hovered = true;
            }
        }
    }
    if (!hovered) ui.hover_visible = false;

    // One bar per pane, on the row under its rectangle: only what the pane owns (the name, the place). The list is drawn after them and
    // covers the lowest one.
    try drawBars(win, placed, focused, snaps, frame, look);

    const shown_overlay = try ui.overlay(frame, rt);
    // The lists belong to the window, not to a pane: the whole width, over the bottom rows down to the row above the window's bar.
    if (shown_overlay) |ov| try drawOverlay(win, ov, list_room);

    // The window's own bar, on the last row: the branch, the states, the message and the chord in progress.
    if (!ui.prompt.open) try drawGlobalBar(win, try snaps.get(focused_pane.view), ui, frame, look);

    if (ui.prompt.open) {
        // the prompt takes the window's last row (the global bar's); a list (the path suggestions) is drawn above it
        const reverse: vaxis.Style = .{ .reverse = true };
        const last_row = win.child(.{ .y_off = win.height - 1, .height = 1 });
        last_row.fill(.{ .style = reverse });
        var title_buf: [96]u8 = undefined;
        const head = try std.fmt.allocPrint(frame, " {s}{s}", .{ ui.promptTitle(snap.search, &title_buf), ui.promptGap() });
        _ = last_row.print(&.{ .{ .text = head, .style = reverse }, .{ .text = ui.prompt.text(), .style = reverse } }, .{ .wrap = .none });
        win.showCursor(@intCast(win.gwidth(head) + win.gwidth(ui.prompt.text()[0..ui.prompt.caret])), win.height - 1);
    } else if (shown_overlay != null) {
        win.hideCursor();
    } else if (ui.agentOwnsKeys()) {
        // the agent pane's caret is its own (`drawAgentPane`), not the buffer's
    } else for (snap.rows(), 0..) |snap_row, row_i| {
        if (snap_row.primary) |at| {
            // the terminal cursor is the focused pane's, and only when it is inside it
            const x = gutter + snap_row.col(at);
            if (x < pane_win.width) {
                win.showCursor(@intCast(focused_pane.rect.x + x), @intCast(focused_pane.rect.y + row_i));
            } else win.hideCursor();
            break;
        }
    }
}

/// One pane's text area: the gutter's numbers, marks and change bar, the rows with their segments, and the cells of the extra
/// carets; the pane's own window, so nothing here reaches past it. The tint of the caret's line is per pane too (each view has its
/// own caret).
fn drawText(win: vaxis.Window, snap: *const editor.Snapshot, frame: std.mem.Allocator, look: chrome.Look) !void {
    const pos = snap.position;
    const cur_line = pos.line;
    const gutter = gutterWidth(snap.total_lines);

    for (snap.rows(), 0..) |snap_row, row_i| {
        const row: i17 = @intCast(row_i);
        const n = snap_row.line;
        const label = try std.fmt.allocPrint(frame, "{d}", .{n + 1});
        const numbers = win.child(.{ .y_off = row, .width = gutter - 1, .height = 1 });
        const here = n == cur_line;
        _ = numbers.print(
            &.{.{ .text = label, .style = lineNumberStyle(here, look) }},
            .{ .col_offset = gutter - 1 - @as(u16, @intCast(label.len)), .wrap = .none },
        );
        drawLineMarks(win, row, snap_row);
        drawChangeMark(win, row, gutter, snap_row.change);
        const line = win.child(.{ .x_off = gutter, .y_off = row, .height = 1 });
        if (here) line.fill(.{ .style = onCurrentLine(.{}, look) });
        const content = snap_row.text;
        // the line in pieces, where the selection, a syntax class or a mark starts or ends (`editor.segments`), each drawn
        // from the view's left edge: `dropCells` cuts the part left of it (a piece wholly left of the view shows nothing)
        var cuts: std.ArrayList(editor.Segment) = .empty;
        try editor.segments(snap_row, frame, &cuts);
        var pieces: std.ArrayList(vaxis.Segment) = .empty;
        for (cuts.items) |seg| {
            // tabs are spaces on the screen, and a piece that starts left of the view loses its hidden cells
            var shown: std.ArrayList(u8) = .empty;
            _ = try editor.dropCells(content[seg.start..seg.end], snap_row.cell(seg.start), snap_row.left, snap_row.tab_width, frame, &shown);
            if (shown.items.len == 0) continue;
            const style = segmentStyle(seg, look);
            try pieces.append(frame, .{ .text = shown.items, .style = if (here) onCurrentLine(style, look) else style });
        }
        if (pieces.items.len > 0) _ = line.print(pieces.items, .{ .wrap = .none });
        // the selected newline: one more selected cell after the text, so an empty line shows it is selected
        if (snap_row.newline_selected and snap_row.cell(content.len) >= snap_row.left) {
            const col = snap_row.col(content.len);
            if (col < line.width) line.writeCell(@intCast(col), 0, .{
                .char = .{ .grapheme = " ", .width = 1 },
                .style = segmentStyle(.{ .start = content.len, .end = content.len, .selected = true, .syntax = null, .mark = null }, look),
            });
        }
        // the extra carets are cells of their own (the terminal has one real cursor, which the primary caret uses); one left
        // of the view or past the text area is not drawn
        for (snap_row.carets) |caret| {
            if (snap_row.cell(caret) < snap_row.left) continue;
            const col = snap_row.col(caret);
            if (col >= line.width) continue;
            const next = if (caret < content.len) nextBoundary(content, caret) else caret;
            // a byte that is not valid UTF-8 or a control is U+FFFD, a tab a space: never sent to the terminal as it is
            const under: []const u8 = editor.shownAt(content, caret);
            const cells: u8 = if (under.len == 1) 1 else @intCast(@max(1, snap_row.cell(next) - snap_row.cell(caret)));
            line.writeCell(@intCast(col), 0, .{
                .char = .{ .grapheme = under, .width = cells },
                .style = .{ .bg = .{ .index = 3 }, .fg = .{ .index = 0 } },
            });
        }
    }
}

/// The text the move mode's box says (`Alt+W m`).
const move_box_text = "Move here";

/// Where the keyboard move mode would put the pane: a box in the middle of `r`, with `move_box_text`, drawn over the panes' text with a
/// line-character border. A rectangle too small for the box shows as much as fits, and nothing is drawn outside `r`.
fn drawMoveBox(win: vaxis.Window, r: keymap.panes.Rect) void {
    if (r.w == 0 or r.h == 0) return;
    const w: u32 = @min(r.w, @as(u32, @intCast(move_box_text.len + 4)));
    const h: u32 = @min(r.h, 3);
    const x: u16 = @intCast(r.x + (r.w - w) / 2);
    const y: u16 = @intCast(r.y + (r.h - h) / 2);
    const cw: u16 = @intCast(w);
    const ch: u16 = @intCast(h);
    if (ch >= 3 and cw >= 3) {
        win.writeCell(x, y, .{ .char = .{ .grapheme = "┌" } });
        win.writeCell(x + cw - 1, y, .{ .char = .{ .grapheme = "┐" } });
        win.writeCell(x, y + ch - 1, .{ .char = .{ .grapheme = "└" } });
        win.writeCell(x + cw - 1, y + ch - 1, .{ .char = .{ .grapheme = "┘" } });
        var i: u16 = 1;
        while (i + 1 < cw) : (i += 1) {
            win.writeCell(x + i, y, .{ .char = .{ .grapheme = "─" } });
            win.writeCell(x + i, y + ch - 1, .{ .char = .{ .grapheme = "─" } });
        }
        i = 1;
        while (i + 1 < ch) : (i += 1) {
            win.writeCell(x, y + i, .{ .char = .{ .grapheme = "│" } });
            win.writeCell(x + cw - 1, y + i, .{ .char = .{ .grapheme = "│" } });
        }
        // the text, centered between the borders, cut short when the inside is narrower than it
        const inner = cw - 2;
        const n: u16 = @intCast(@min(@as(usize, inner), move_box_text.len));
        const tx = x + 1 + (inner - n) / 2;
        for (move_box_text[0..n], 0..) |_, k| {
            win.writeCell(tx + @as(u16, @intCast(k)), y + ch / 2, .{ .char = .{ .grapheme = move_box_text[k..][0..1] } });
        }
    } else {
        // no room for a border: as much of the text as fits, on the middle row
        const n: u16 = @intCast(@min(@as(usize, cw), move_box_text.len));
        const tx = x + (cw - n) / 2;
        for (move_box_text[0..n], 0..) |_, k| {
            win.writeCell(tx + @as(u16, @intCast(k)), y + ch / 2, .{ .char = .{ .grapheme = move_box_text[k..][0..1] } });
        }
    }
}

/// Whether a pane covers cell (`x`, `y`) of the pane area.
fn paneCovers(placed: []const keymap.panes.Placed, x: u32, y: u32) bool {
    for (placed) |p| {
        const r = p.rect;
        if (x >= r.x and x < r.x +| r.w and y >= r.y and y < r.y +| r.h) return true;
    }
    return false;
}

/// Whether a pane's status bar covers cell (`x`, `y`): the bar is the row under the pane (`rect.y + rect.h`), as wide as the pane. A pane
/// with no width or height has no bar (it would sit on its own first row, or overwrite the pane under it).
fn barCovers(placed: []const keymap.panes.Placed, x: u32, y: u32) bool {
    for (placed) |p| {
        if (p.rect.w == 0 or p.rect.h == 0) continue;
        if (y != p.rect.y +| p.rect.h) continue;
        if (x >= p.rect.x and x < p.rect.x +| p.rect.w) return true;
    }
    return false;
}

/// Whether row `y` is a status row: the row under a pane, where that pane's bar is drawn.
fn isStatusRow(placed: []const keymap.panes.Placed, y: u32) bool {
    for (placed) |p| {
        if (p.rect.w == 0 or p.rect.h == 0) continue;
        if (y == p.rect.y +| p.rect.h) return true;
    }
    return false;
}

/// The seam glyph of the gap cell (`x`, `y`): `│`. A gap between stacked panes is a status row (the upper pane's bar), so there is no
/// horizontal seam anywhere.
fn seamGlyph(placed: []const keymap.panes.Placed, x: u32, y: u32) []const u8 {
    _ = placed;
    _ = x;
    _ = y;
    return "│";
}

/// How a seam cell looks: the colour of the status bars' background, so the seams and the bars read as one frame; the same next to every pane, the focused one
/// included (the focus shows in the pane's bar). Without colours (plain, and `mono`): dim.
fn seamStyle(look: chrome.Look) vaxis.Style {
    if (!look.mono) if (look.tints) |t| return .{ .fg = rgbOf(t.status) };
    return .{ .dim = true };
}

/// Whether a dock covers cell (`x`, `y`).
fn dockCovers(docks: []const keymap.Ui.PlacedDock, x: u32, y: u32) bool {
    for (docks) |p| {
        const r = p.rect;
        if (r.w == 0 or r.h == 0) continue;
        if (x >= r.x and x < r.x +| r.w and y >= r.y and y < r.y +| r.h) return true;
    }
    return false;
}

/// The seams between the panes: every cell of the window no pane, bar or dock covers (the gap `setPaneArea` left) is a vertical line, in the status
/// colour, brighter where it touches the focused pane. The line goes through the bars' row too: a bar stops at the seam and does not cross it. The
/// window's own bar (the last row) is not a seam row: it is drawn after, with no background of its own. One pane covers the whole area: no cell is a seam.
fn drawSeams(win: vaxis.Window, placed: []const keymap.panes.Placed, docks: []const keymap.Ui.PlacedDock, look: chrome.Look) void {
    var y: u32 = 0;
    const rows: u32 = win.height -| 1; // the last row is the window's bar
    while (y < rows) : (y += 1) {
        var x: u32 = 0;
        while (x < win.width) : (x += 1) {
            if (paneCovers(placed, x, y) or barCovers(placed, x, y) or dockCovers(docks, x, y)) continue;
            // The row under the panes' area is a pane's bar row; under a dock there is no bar, and a seam there would be a dotted line for nothing.
            if (y > 0 and y == rows -| 1 and dockCovers(docks, x, y - 1)) continue;
            win.writeCell(@intCast(x), @intCast(y), .{
                .char = .{ .grapheme = seamGlyph(placed, x, y) },
                .style = seamStyle(look),
            });
        }
    }
}

/// One part of a pane's bar: its tone over the bar's base, dimmed when the pane has no focus (the focused pane is the one whose bar is not).
fn barToneStyle(tone: keymap.status.Tone, base: vaxis.Style, look: chrome.Look, focused: bool) vaxis.Style {
    var style = toneStyle(tone, base, look);
    if (!focused) style.dim = true;
    return style;
}

/// Which bar a part belongs to: the pane's (a tinted band, dimmed without the focus) or the window's (no background of its own).
const BarKind = enum { pane, global };

fn barTone(kind: BarKind, tone: keymap.status.Tone, base: vaxis.Style, look: chrome.Look, focused: bool) vaxis.Style {
    return switch (kind) {
        .pane => barToneStyle(tone, base, look, focused),
        .global => globalToneStyle(tone, look),
    };
}

/// Where the two sides of a bar of `width` cells go: the right side ends at the right edge (its first cells dropped, `right_skip`, when it is
/// wider than the bar), the left side then takes what is left from the left edge (cut when the two would overlap).
const BarLayout = struct {
    left: u16,
    right_x: u16,
    right: u16,
    right_skip: u16,
};

fn barLayout(left: u16, right: u16, width: u16) BarLayout {
    const shown_right = @min(right, width);
    return .{
        .left = @min(left, width - shown_right),
        .right_x = width - shown_right,
        .right = shown_right,
        .right_skip = right - shown_right,
    };
}

/// The width of some parts in cells, as `win` measures them (saturating: a bar wider than the window is only ever cut).
fn partsWidth(win: vaxis.Window, parts: []const keymap.status.Part) u16 {
    var width: u16 = 0;
    for (parts) |part| width +|= win.gwidth(part.text);
    return width;
}

/// The longest prefix of `text` that fits in `cells` cells, as `win` measures them: a wide character that would cross the edge is left out.
fn clipPrefix(win: vaxis.Window, text: []const u8, cells: u16) []const u8 {
    var used: u16 = 0;
    var i: usize = 0;
    while (i < text.len) {
        const end = nextBoundary(text, i);
        const width = win.gwidth(text[i..end]);
        if (used +| width > cells) break;
        used +|= width;
        i = end;
    }
    return text[0..i];
}

/// The longest suffix of `text` that fits in `cells` cells, as `win` measures them: a wide character that would cross the edge is left out.
fn clipSuffix(win: vaxis.Window, text: []const u8, cells: u16) []const u8 {
    var used: u16 = 0;
    var i: usize = text.len;
    while (i > 0) {
        const start = previousBoundary(text, i);
        const width = win.gwidth(text[start..i]);
        if (used +| width > cells) break;
        used +|= width;
        i = start;
    }
    return text[i..];
}

/// The start of the character that ends at `at`: the start of a UTF-8 sequence that ends there, or the byte before when the bytes are not valid
/// UTF-8 (a byte that is not a character is one cell of its own, as in `width.zig`).
fn previousBoundary(text: []const u8, at: usize) usize {
    if (at == 0) return 0;
    var start = at - 1;
    while (start > 0 and (text[start] & 0xC0) == 0x80) start -= 1;
    const len = std.unicode.utf8ByteSequenceLength(text[start]) catch return at - 1;
    return if (start + len == at) start else at - 1;
}

/// `parts` as segments for a bar, dropping `skip` cells from the front and taking at most `take` cells: a part cut by either edge is clipped at a
/// character, so no half of a wide character is drawn. Each keeps its tone's style (`keymap.status`'s words and tones, the host's look).
fn barSegments(
    win: vaxis.Window,
    frame: std.mem.Allocator,
    parts: []const keymap.status.Part,
    skip: u16,
    take: u16,
    base: vaxis.Style,
    look: chrome.Look,
    kind: BarKind,
    focused: bool,
) ![]vaxis.Segment {
    var segments: std.ArrayList(vaxis.Segment) = .empty;
    var dropped = skip;
    var left = take;
    for (parts) |part| {
        if (left == 0) break;
        var text = part.text;
        if (dropped > 0) {
            const width = win.gwidth(text);
            if (width <= dropped) {
                dropped -= width;
                continue;
            }
            text = clipSuffix(win, text, width - dropped);
            dropped = 0;
        }
        const shown = clipPrefix(win, text, left);
        if (shown.len == 0) break; // no room for even one character
        left -= win.gwidth(shown);
        try segments.append(frame, .{ .text = shown, .style = barTone(kind, part.tone, base, look, focused) });
        if (shown.len < text.len) break; // the next character did not fit
    }
    return segments.items;
}

/// One bar in `win` (one row): the left parts from its left edge and the right parts ending at its right edge, in their tones, never overlapping.
/// The pane's bar and the window's bar are the same layout; only the tones differ (`BarKind`).
fn drawBar(
    win: vaxis.Window,
    bar: keymap.status.Bar,
    base: vaxis.Style,
    look: chrome.Look,
    kind: BarKind,
    focused: bool,
    frame: std.mem.Allocator,
) !void {
    const layout = barLayout(partsWidth(win, bar.left), partsWidth(win, bar.right), win.width);
    if (layout.left > 0) {
        const left_win = win.child(.{ .width = layout.left, .height = 1 });
        _ = left_win.print(try barSegments(win, frame, bar.left, 0, layout.left, base, look, kind, focused), .{ .wrap = .none });
    }
    if (layout.right > 0) {
        const right_win = win.child(.{ .x_off = @intCast(layout.right_x), .width = layout.right, .height = 1 });
        _ = right_win.print(try barSegments(win, frame, bar.right, layout.right_skip, layout.right, base, look, kind, focused), .{ .wrap = .none });
    }
}

/// One open dock, in its place: on the terminal's own background (the seams set it apart), the dock's name as its
/// title on the first row (dim when the dock does not have the focus, as a pane's bar is), and `empty`, dim, below it. A dock holds nothing yet.
fn drawDock(win: vaxis.Window, ui: *keymap.Ui, frame: std.mem.Allocator, dock: keymap.Ui.PlacedDock, look: chrome.Look) !void {
    const r = dock.rect;
    if (r.w == 0 or r.h == 0) return;
    const box = win.child(.{
        .x_off = @intCast(r.x),
        .y_off = @intCast(r.y),
        .width = @intCast(r.w),
        .height = @intCast(r.h),
    });
    // No background of its own: a dock sits on the terminal's background like the buffer views (the seams separate it from them).
    var title = globalToneStyle(.name, look); // the pane bar's name colour, no background of its own
    if (!dock.focused) title.dim = true;
    // A dock with several tabs has the strip of them on its first row, and the panel below it.
    const tabs = ui.dock_tabs.tabs(dock.dock).slice();
    const multi = tabs.len >= 2;
    var body = box;
    if (multi) {
        try drawTabStrip(box.child(.{ .height = 1 }), ui, frame, dock, look);
        body = box.child(.{ .y_off = 1, .height = if (box.height > 1) box.height - 1 else 0 });
    }
    const shown = ui.dock_tabs.shown(dock.dock);
    if (shown == .debug and ui.debugDockShown()) {
        try drawDebugPane(body, ui, frame, dock.focused, look);
        return;
    }
    if (shown == .files and ui.panelShown(.files)) {
        try drawFilesPane(body, ui, frame, dock.focused, look, !multi);
        return;
    }
    if (shown == .diff and ui.diffDockShown()) {
        try drawDiffPane(body, ui, frame, dock.focused, look, !multi);
        return;
    }
    if (shown == .agent and ui.agentDockShown()) {
        try drawAgentPane(body, ui, frame, dock.focused, look, !multi);
        return;
    }
    if (multi) {
        if (body.height > 0) _ = body.child(.{ .height = 1 }).print(&.{.{ .text = " empty", .style = globalToneStyle(.dim, look) }}, .{ .wrap = .none });
        return;
    }
    _ = box.child(.{ .height = 1 }).print(&.{.{ .text = if (shown) |p| try std.fmt.allocPrint(frame, " {s}", .{p.label()}) else switch (dock.dock) {
        .left => " left",
        .right => " right",
        .bottom => " bottom",
    }, .style = title }}, .{ .wrap = .none });
    if (box.height > 1) {
        const note = box.child(.{ .y_off = 1, .height = 1 });
        _ = note.print(&.{.{ .text = " empty", .style = globalToneStyle(.dim, look) }}, .{ .wrap = .none });
    }
}

/// The debug pane in the bottom dock: a row of tabs (the shown section bold, the others dim), then the section's rows below it; the cursor's row is marked
/// (reverse video) only while the dock has the focus. What there is to show (`keymap.debug_pane`) is the shared model's; this is only the painting.
fn drawDebugPane(box: vaxis.Window, ui: *keymap.Ui, frame: std.mem.Allocator, focused: bool, look: chrome.Look) !void {
    const rows: usize = if (box.height > 1) box.height - 1 else 0;
    const v = (try ui.debugView(frame, rows)) orelse return;
    var tabs: std.ArrayList(vaxis.Segment) = .empty;
    inline for (@typeInfo(keymap.debug_pane.Section).@"enum".field_names) |name| {
        const sec = @field(keymap.debug_pane.Section, name);
        const style = if (sec == v.current) globalToneStyle(.name, look) else globalToneStyle(.dim, look);
        try tabs.append(frame, .{ .text = try std.fmt.allocPrint(frame, " {s}", .{sec.label()}), .style = style });
    }
    _ = box.child(.{ .height = 1 }).print(tabs.items, .{ .wrap = .none });
    if (rows == 0) return;
    if (v.lines.len == 0) {
        _ = box.child(.{ .y_off = 1, .height = 1 }).print(&.{.{ .text = try std.fmt.allocPrint(frame, " {s}", .{v.note}), .style = globalToneStyle(.dim, look) }}, .{ .wrap = .none });
        return;
    }
    for (v.lines, 0..) |line, i| {
        var style: vaxis.Style = switch (line.tone) {
            .normal => .{},
            .selected => globalToneStyle(.name, look),
            .dim => globalToneStyle(.dim, look),
            .failed => globalToneStyle(.bad, look),
            .input => globalToneStyle(.info, look),
        };
        if (line.cursor and focused) style.reverse = true;
        const row = box.child(.{ .y_off = @intCast(i + 1), .height = 1 });
        _ = row.print(&.{.{ .text = try std.fmt.allocPrint(frame, " {s}", .{line.text}), .style = style }}, .{ .wrap = .none });
    }
}

/// The diff pane in the right dock: a title row, then the rows below it, each `old new sign text` (the numbers dim, an added line green, a removed one red, a hunk header in
/// the name colour); the cursor's row is marked (reverse video) only while the dock has the focus. What there is to show is the shared model's (`keymap.diff_pane`).
fn drawDiffPane(box: vaxis.Window, ui: *keymap.Ui, frame: std.mem.Allocator, focused: bool, look: chrome.Look, titled: bool) !void {
    const top: usize = if (titled) 1 else 0; // the row a tab strip takes is not this pane's
    const rows: usize = if (box.height > top) box.height - top else 0;
    ui.diff_rows = @max(1, rows);
    var title = globalToneStyle(.name, look);
    if (!focused) title.dim = true;
    if (titled) _ = box.child(.{ .height = 1 }).print(&.{.{ .text = " diff", .style = title }}, .{ .wrap = .none });
    if (rows == 0) return;
    const v = (try ui.diffView(frame, rows)) orelse return;
    if (v.lines.len == 0) {
        _ = box.child(.{ .y_off = @intCast(top), .height = 1 }).print(&.{.{ .text = try std.fmt.allocPrint(frame, " {s}", .{v.note}), .style = globalToneStyle(.dim, look) }}, .{ .wrap = .none });
        return;
    }
    for (v.lines, 0..) |line, i| {
        var style: vaxis.Style = switch (line.tone) {
            .normal => .{},
            .header => globalToneStyle(.name, look),
            .added => .{ .fg = .{ .index = 2 } },
            .removed => .{ .fg = .{ .index = 1 } },
            .dim => globalToneStyle(.dim, look),
        };
        if (line.cursor and focused) style.reverse = true;
        const row = box.child(.{ .y_off = @intCast(i + top), .height = 1 });
        const text = if (line.sign == '@')
            try std.fmt.allocPrint(frame, " {s}", .{line.text})
        else
            try std.fmt.allocPrint(frame, " {c} {s}", .{ line.sign, line.text });
        _ = row.print(&.{.{ .text = text, .style = style }}, .{ .wrap = .none });
    }
}

/// The agent pane in the left dock: the dock's title row, then the thread's rows, the status row and the prompt row (the shared model's
/// `keymap.agent_pane` says what they are); the caret sits at the end of the prompt while the dock has the focus. The tones are the pane's
/// own: what the person sent is bold, a thought, a note and the status are dim, a tool call takes the name colour, and the agent's own text
/// and the prompt are plain.
fn drawAgentPane(box: vaxis.Window, ui: *keymap.Ui, frame: std.mem.Allocator, focused: bool, look: chrome.Look, titled: bool) !void {
    const top: usize = if (titled) 1 else 0; // the row a tab strip takes is not this pane's
    const rows: usize = if (box.height > top) box.height - top else 0;
    var title = globalToneStyle(.name, look);
    if (!focused) title.dim = true;
    if (titled) {
        const title_row = box.child(.{ .height = 1 });
        title_row.clear();
        _ = title_row.print(&.{.{ .text = " agent", .style = title }}, .{ .wrap = .none });
    }
    if (rows == 0) {
        if (focused) box.hideCursor();
        return;
    }
    const cols: usize = box.width;
    const v = (try ui.agentView(frame, cols, rows)) orelse {
        if (focused) box.hideCursor();
        return;
    };
    for (v.lines, 0..) |line, i| {
        if (i >= rows) break;
        const style: vaxis.Style = switch (line.tone) {
            .you => .{ .bold = true },
            .thought, .note, .status => globalToneStyle(.dim, look),
            .tool, .header => globalToneStyle(.name, look),
            .added => .{ .fg = .{ .index = 2 } },
            .removed => .{ .fg = .{ .index = 1 } },
            .normal, .agent, .prompt => .{},
        };
        const row = box.child(.{ .y_off = @intCast(i + top), .height = 1 });
        // The model pads and shrinks its lines (a status that ends, a thread that is dropped): clear the row so no older text stays.
        row.clear();
        _ = row.print(&.{.{ .text = line.text, .style = style }}, .{ .wrap = .none });
    }
    // The prompt's caret, on the last row: the terminal's own cursor while the dock has the focus.
    if (focused) {
        if (v.caret_col < cols) box.showCursor(@intCast(v.caret_col), @intCast(top + rows - 1)) else box.hideCursor();
    }
}

/// The files tree: a title row (when the dock has no tab strip), then the rows: indent, folder glyph, name, and at the right edge git's mark. The cursor's row is marked
/// (reverse video) only while the dock has the focus. What there is to show is the shared model's (`keymap.files_pane`).
fn drawFilesPane(box: vaxis.Window, ui: *keymap.Ui, frame: std.mem.Allocator, focused: bool, look: chrome.Look, titled: bool) !void {
    const top: usize = if (titled) 1 else 0;
    const rows: usize = if (box.height > top) box.height - top else 0;
    var title = globalToneStyle(.name, look);
    if (!focused) title.dim = true;
    if (titled) _ = box.child(.{ .height = 1 }).print(&.{.{ .text = " files", .style = title }}, .{ .wrap = .none });
    if (rows == 0) return;
    const v = (try ui.treeView(frame, rows)) orelse return;
    if (v.lines.len == 0) {
        _ = box.child(.{ .y_off = @intCast(top), .height = 1 }).print(&.{.{ .text = try std.fmt.allocPrint(frame, " {s}", .{v.note}), .style = globalToneStyle(.dim, look) }}, .{ .wrap = .none });
        return;
    }
    for (v.lines, 0..) |line, i| {
        var style = filesToneStyle(line.tone, look);
        var mark_style = filesToneStyle(line.mark_tone, look);
        if (line.cursor and focused) {
            style.reverse = true;
            mark_style.reverse = true;
        }
        const row = box.child(.{ .y_off = @intCast(i + top), .height = 1 });
        row.clear();
        if (line.cursor and focused) row.fill(.{ .style = .{ .reverse = true } });
        _ = row.print(&.{.{ .text = try std.fmt.allocPrint(frame, " {s}", .{line.text}), .style = style }}, .{ .wrap = .none });
        if (line.mark.len > 0 and row.width > 3) {
            _ = row.child(.{ .x_off = @intCast(row.width - 2), .width = 1, .height = 1 }).print(&.{.{ .text = line.mark, .style = mark_style }}, .{ .wrap = .none });
        }
    }
}

fn filesToneStyle(tone: keymap.files_pane.Tone, look: chrome.Look) vaxis.Style {
    return switch (tone) {
        .normal => .{},
        .folder => globalToneStyle(.name, look),
        .dim => globalToneStyle(.dim, look),
        .modified => .{ .fg = .{ .index = 3 } },
        .added => .{ .fg = .{ .index = 2 } },
        .deleted => .{ .fg = .{ .index = 1 } },
        .conflicted => globalToneStyle(.bad, look),
    };
}

/// The tree's key for a terminal key, or null: the arrows, Home/End, the page keys and Enter, and its letters (`keymap.files_pane.Pane.charKey`).
fn treeKeyOf(key: vaxis.Key) ?keymap.files_pane.Key {
    const none: vaxis.Key.Modifiers = .{};
    if (key.matches(vaxis.Key.up, none)) return .up;
    if (key.matches(vaxis.Key.down, none)) return .down;
    if (key.matches(vaxis.Key.left, none)) return .left;
    if (key.matches(vaxis.Key.right, none)) return .right;
    if (key.matches(vaxis.Key.page_up, none)) return .page_up;
    if (key.matches(vaxis.Key.page_down, none)) return .page_down;
    if (key.matches(vaxis.Key.home, none)) return .home;
    if (key.matches(vaxis.Key.end, none)) return .end;
    if (key.matches(vaxis.Key.enter, none)) return .enter;
    if (key.matches(vaxis.Key.delete, none)) return .delete;
    if (key.matches(vaxis.Key.f2, none)) return .rename;
    if (typedLetter(key)) |cp| return keymap.files_pane.Pane.charKey(cp);
    return null;
}

/// The width of the dock that holds the agent pane and the rows its contents have: what its keys wrap and page by.
fn agentDockSize(ui: *keymap.Ui) struct { cols: usize, rows: usize } {
    var buf: [3]keymap.Ui.PlacedDock = undefined;
    var cols: usize = 0;
    const holder = ui.dock_tabs.dockOf(.agent);
    for (ui.placedDocks(&buf)) |p| {
        if (p.dock == holder) cols = p.rect.w;
    }
    return .{ .cols = cols, .rows = ui.panelRows(.agent) };
}

/// The tabs of a dock on one row: the shown one in the name colour (bold), the others dim; the dock's own dimming when it has no focus.
fn drawTabStrip(row: vaxis.Window, ui: *keymap.Ui, frame: std.mem.Allocator, dock: keymap.Ui.PlacedDock, look: chrome.Look) !void {
    row.clear();
    var segs: std.ArrayList(vaxis.Segment) = .empty;
    const shown = ui.dock_tabs.shown(dock.dock);
    for (ui.dock_tabs.tabs(dock.dock).slice()) |p| {
        var style = if (p == shown) globalToneStyle(.name, look) else globalToneStyle(.dim, look);
        if (p == shown) style.bold = true;
        if (!dock.focused) style.dim = true;
        try segs.append(frame, .{ .text = try std.fmt.allocPrint(frame, " {s}", .{p.label()}), .style = style });
    }
    _ = row.print(segs.items, .{ .wrap = .none });
}

/// The agent pane's key for a terminal key, or null: Enter, Backspace, Ctrl+U (clear the prompt), the page keys, End and Ctrl+C (cancel
/// the turn). Everything else that is printable is the prompt's text.
fn agentKeyOf(key: vaxis.Key) ?keymap.agent_pane.Key {
    const none: vaxis.Key.Modifiers = .{};
    const ctrl: vaxis.Key.Modifiers = .{ .ctrl = true };
    if (key.matches(vaxis.Key.enter, none)) return .enter;
    if (key.matches(vaxis.Key.backspace, none)) return .backspace;
    if (key.matches('u', ctrl)) return .clear;
    if (key.matches(vaxis.Key.page_up, none)) return .page_up;
    if (key.matches(vaxis.Key.page_down, none)) return .page_down;
    if (key.matches(vaxis.Key.end, none)) return .end;
    if (key.matches('c', ctrl)) return .cancel;
    return null;
}

/// The diff pane's key for a terminal key, or null: the arrows, Home/End, Page keys, Enter and the letters `n`, `p` and `r`.
fn diffKeyOf(key: vaxis.Key) ?keymap.diff_pane.Key {
    const none: vaxis.Key.Modifiers = .{};
    if (key.matches(vaxis.Key.up, none)) return .up;
    if (key.matches(vaxis.Key.down, none)) return .down;
    if (key.matches(vaxis.Key.page_up, none)) return .page_up;
    if (key.matches(vaxis.Key.page_down, none)) return .page_down;
    if (key.matches(vaxis.Key.home, none)) return .home;
    if (key.matches(vaxis.Key.end, none)) return .end;
    if (key.matches(vaxis.Key.enter, none)) return .enter;
    if (key.matches('n', none)) return .next_hunk;
    if (key.matches('p', none)) return .prev_hunk;
    if (key.matches('r', none)) return .revert;
    return null;
}

/// The pane's key for a terminal key, or null: the arrows, Home/End, Page keys, Tab and Shift+Tab, Enter, Delete and the letters `a`, `e`, `c`, `l` and `i`.
fn debugKeyOf(key: vaxis.Key) ?keymap.debug_pane.Key {
    const none: vaxis.Key.Modifiers = .{};
    if (key.matches(vaxis.Key.up, none)) return .up;
    if (key.matches(vaxis.Key.down, none)) return .down;
    if (key.matches(vaxis.Key.left, none)) return .left;
    if (key.matches(vaxis.Key.right, none)) return .right;
    if (key.matches(vaxis.Key.page_up, none)) return .page_up;
    if (key.matches(vaxis.Key.page_down, none)) return .page_down;
    if (key.matches(vaxis.Key.home, none)) return .home;
    if (key.matches(vaxis.Key.end, none)) return .end;
    if (key.matchExact(vaxis.Key.tab, none)) return .next_section;
    if (key.matchExact(vaxis.Key.tab, .{ .shift = true })) return .prev_section;
    if (key.matches(vaxis.Key.enter, none)) return .enter;
    if (key.matches(vaxis.Key.delete, none)) return .delete;
    if (key.matches('a', none)) return .add_watch;
    if (key.matches('e', none)) return .evaluate;
    if (key.matches('c', none)) return .condition;
    if (key.matches('l', none)) return .log_message;
    if (key.matches('i', none)) return .input;
    return null;
}

/// One bar per pane, on the row under its rectangle, as wide as the pane: for a pane at the bottom that is the row under the panes' area,
/// for one with another pane under it the gap row between them (so a stacked split's seam is the upper pane's bar). A pane's bar says only
/// what the pane owns, its name and its place (`keymap.status.pane`); the message and the chord in progress are the window's bar's. A bar of a
/// pane without the focus is dimmed (the whole row and its parts carry the dim attribute), and the focused pane is the one whose bar is not.
fn drawBars(
    win: vaxis.Window,
    placed: []const keymap.panes.Placed,
    focused: editor.ViewId,
    snaps: *Snaps,
    frame: std.mem.Allocator,
    look: chrome.Look,
) !void {
    const base = statusBase(look);
    for (placed) |pane| {
        if (pane.rect.w == 0 or pane.rect.h == 0) continue;
        const row = pane.rect.y +| pane.rect.h;
        if (row >= win.height or pane.rect.x >= win.width) continue;
        const here = pane.view == focused;
        const bar = win.child(.{
            .x_off = @intCast(pane.rect.x),
            .y_off = @intCast(row),
            .width = @intCast(@min(pane.rect.w, win.width - pane.rect.x)),
            .height = 1,
        });
        var fill = base;
        if (!here) fill.dim = true;
        bar.fill(.{ .style = fill });
        try drawBar(bar, try keymap.status.pane(frame, try snaps.get(pane.view), bar.width), base, look, .pane, here, frame);
    }
}

/// The window's bar, on the last row: no background and no reverse video, whichever look the host is in (the terminal's own background shows
/// through). The words are the focused pane's state and the editor's own (`keymap.status.global`): the branch, the diagnostic and the debugger's
/// line on the left, or the message in their place; the states and the chord in progress on the right.
fn drawGlobalBar(win: vaxis.Window, snap: *const editor.Snapshot, ui: *const keymap.Ui, frame: std.mem.Allocator, look: chrome.Look) !void {
    const row = win.child(.{ .y_off = @intCast(win.height -| 1), .height = 1 });
    var peer_names: [256]u8 = undefined; // who the listener says is attached (`--listen`)
    const bar = try keymap.status.globalWith(frame, snap, ui.message.items, ui.chord.active(), ui.home, ui.listenerStatus(&peer_names));
    try drawBar(row, bar, .{}, look, .global, true, frame);
}

/// A one-row screen for the bar tests, with `width` cells.
fn barScreen(width: u16) !vaxis.Screen {
    return vaxis.Screen.init(std.testing.allocator, .{ .rows = 1, .cols = width, .x_pixel = 0, .y_pixel = 0 });
}

/// A window over a whole one-row bar screen.
fn barWindow(screen: *vaxis.Screen, width: u16) vaxis.Window {
    return .{ .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0, .width = width, .height = 1, .screen = screen };
}

/// What a one-row bar screen holds, as UTF-8: a blank cell is a space. Caller frees.
fn barText(screen: *const vaxis.Screen, gpa: std.mem.Allocator, width: u16) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    for (0..width) |x| {
        const cell = screen.readCell(@intCast(x), 0).?;
        try out.appendSlice(gpa, if (cell.char.grapheme.len == 0) " " else cell.char.grapheme);
    }
    return out.toOwnedSlice(gpa);
}

test "a bar's sides: the left from its edge, the right ending at its right edge, the left cut when they meet, and the right when it has no room" {
    // the placement, without a terminal: the right keeps its room first, then the left takes what is left
    try std.testing.expectEqual(BarLayout{ .left = 10, .right_x = 35, .right = 5, .right_skip = 0 }, barLayout(10, 5, 40));
    try std.testing.expectEqual(BarLayout{ .left = 30, .right_x = 30, .right = 10, .right_skip = 0 }, barLayout(40, 10, 40)); // the left cut
    try std.testing.expectEqual(BarLayout{ .left = 0, .right_x = 0, .right = 40, .right_skip = 20 }, barLayout(10, 60, 40)); // even the right cut
    try std.testing.expectEqual(BarLayout{ .left = 0, .right_x = 0, .right = 0, .right_skip = 5 }, barLayout(5, 5, 0));

    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var wide = try barScreen(12);
    defer wide.deinit(std.testing.allocator);
    const wide_win = barWindow(&wide, 12);
    const left = [_]keymap.status.Part{.{ .text = "abcdefghij", .tone = .name }};
    const right = [_]keymap.status.Part{.{ .text = "XYZ", .tone = .dim }};
    try drawBar(wide_win, .{ .left = &left, .right = &right }, .{}, plain_look, .pane, true, a);
    const cut_left = try barText(&wide, a, 12);
    try std.testing.expectEqualStrings("abcdefghiXYZ", cut_left); // the left keeps the nine cells the right leaves it; no overlap

    // a right side wider than the bar: its first cells go, its end stays at the right edge, and the left gets nothing
    var narrow = try barScreen(12);
    defer narrow.deinit(std.testing.allocator);
    const narrow_win = barWindow(&narrow, 12);
    const long_right = [_]keymap.status.Part{.{ .text = "0123456789ABC", .tone = .dim }};
    try drawBar(narrow_win, .{ .left = &left, .right = &long_right }, .{}, plain_look, .pane, true, a);
    try std.testing.expectEqualStrings("123456789ABC", try barText(&narrow, a, 12));

    // a wide character that does not fit is left out, not split
    var w = try barScreen(4);
    defer w.deinit(std.testing.allocator);
    const w_win = barWindow(&w, 4);
    const jp = [_]keymap.status.Part{.{ .text = "日本", .tone = .name }};
    const x = [_]keymap.status.Part{.{ .text = "x", .tone = .dim }};
    try drawBar(w_win, .{ .left = &jp, .right = &x }, .{}, plain_look, .pane, true, a);
    try std.testing.expectEqualStrings("日  x", try barText(&w, a, 4)); // 日 takes two cells (the second is its placeholder), 本 would need two more
}

test "the window's bar has no background and no reverse video in any look; its tones are foreground and attributes" {
    for ([_]chrome.Look{ tinted, plain_look, mono_look }) |look| {
        for ([_]keymap.status.Tone{ .plain, .name, .dim, .notice, .bad, .warn, .info, .badge_select, .badge_carets, .badge_rec, .badge_leader, .message }) |tone| {
            const style = globalToneStyle(tone, look);
            try std.testing.expectEqual(vaxis.Cell.Color.default, style.bg);
            try std.testing.expect(!style.reverse);
        }
    }
    // the tinted bar's tones are the pane bar's colours, without its band
    try std.testing.expectEqual(rgbOf(test_tints.dim), globalToneStyle(.dim, tinted).fg);
    try std.testing.expect(globalToneStyle(.dim, tinted).dim == false);
    for ([_]keymap.status.Tone{ .notice, .bad, .warn, .info, .plain, .message, .name }) |tone| {
        const bar = toneStyle(tone, statusBase(tinted), tinted);
        const global = globalToneStyle(tone, tinted);
        try std.testing.expectEqual(bar.fg, global.fg);
        try std.testing.expectEqual(bar.bold, global.bold);
    }
    // a badge keeps its accent as the text's colour, bold, instead of a solid label
    try std.testing.expectEqual(rgbOf(test_tints.badge_select.bg), globalToneStyle(.badge_select, tinted).fg);
    try std.testing.expectEqual(rgbOf(test_tints.badge_rec.bg), globalToneStyle(.badge_rec, tinted).fg);
    try std.testing.expectEqual(rgbOf(test_tints.badge_leader.bg), globalToneStyle(.badge_leader, tinted).fg);
    try std.testing.expect(globalToneStyle(.badge_leader, tinted).bold);
    // without colours the dim is the attribute, and the badges the palette's colours
    try std.testing.expect(globalToneStyle(.dim, plain_look).dim);
    try std.testing.expect(globalToneStyle(.dim, mono_look).dim);
    try std.testing.expectEqual(vaxis.Cell.Color{ .index = 1 }, globalToneStyle(.badge_rec, mono_look).fg);
    try std.testing.expectEqual(vaxis.Cell.Color{ .index = 4 }, globalToneStyle(.badge_select, mono_look).fg);
}

test "a drawn window bar's cells carry no fill, whatever the look" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const parts = [_]keymap.status.Part{
        .{ .text = "dev", .tone = .dim },
        .{ .text = "  LEADER", .tone = .badge_leader },
        .{ .text = "  saved", .tone = .message },
    };
    for ([_]chrome.Look{ tinted, plain_look, mono_look }) |look| {
        var screen = try barScreen(24);
        defer screen.deinit(std.testing.allocator);
        try drawBar(barWindow(&screen, 24), .{ .left = &parts, .right = &.{} }, .{}, look, .global, true, a);
        for (0..24) |x| {
            const cell = screen.readCell(@intCast(x), 0).?;
            try std.testing.expectEqual(vaxis.Cell.Color.default, cell.style.bg);
            try std.testing.expect(!cell.style.reverse);
        }
    }
}

test "the seam glyph of a gap cell is the vertical line: a horizontal split has no seam row, the upper pane's status bar is it" {
    const first: editor.ViewId = @fromBackingInt(0);
    const second: editor.ViewId = @fromBackingInt(1);
    const across = [_]keymap.panes.Placed{
        .{ .view = first, .rect = .{ .x = 0, .y = 0, .w = 3, .h = 4 } },
        .{ .view = second, .rect = .{ .x = 4, .y = 0, .w = 3, .h = 4 } },
    };
    try std.testing.expect(!paneCovers(&across, 3, 1));
    try std.testing.expect(paneCovers(&across, 2, 1) and paneCovers(&across, 4, 1));
    try std.testing.expectEqualStrings("│", seamGlyph(&across, 3, 1));
}

test "the snapshots of the panes: one per view, the same one asked again, and a gone view's freed" {
    var snaps = Snaps.init(std.testing.allocator);
    defer snaps.deinit();
    const first: editor.ViewId = @fromBackingInt(0);
    const second: editor.ViewId = @fromBackingInt(1);
    _ = try snaps.get(first);
    try std.testing.expectEqual(@as(usize, 1), snaps.items.items.len);
    try std.testing.expect(try snaps.get(first) == &snaps.items.items[0].snap);
    _ = try snaps.get(second);
    try std.testing.expectEqual(@as(usize, 2), snaps.items.items.len);
    const shown = [_]editor.ViewInfo{.{ .id = first, .buffer = @fromBackingInt(0), .focused = true }};
    snaps.retain(&shown);
    try std.testing.expectEqual(@as(usize, 1), snaps.items.items.len);
    try std.testing.expectEqual(first, snaps.items.items[0].view);
}

/// What the terminal gives the shared `Ui` at startup besides its clipboard: its shortcuts (`ui.shortcuts`).
pub fn initUi(ui: *keymap.Ui) void {
    ui.shortcuts = shortcuts;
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

/// The hover box at `view.spot` (cells and rows of the text area): a cell of padding on each side, the lines drawn in reverse video
/// (a background of its own, as the completion box has), and a `▲` or `▼` at the right edge of the first or last row when there is
/// more text above or below.
fn drawHover(win: vaxis.Window, view: keymap.hover.View) void {
    const spot = view.spot;
    if (spot.w == 0 or spot.h == 0) return;
    const box = win.child(.{
        .x_off = @intCast(spot.x),
        .y_off = @intCast(spot.y),
        .width = @intCast(spot.w),
        .height = @intCast(spot.h),
    });
    const reverse: vaxis.Style = .{ .reverse = true };
    box.clear();
    box.fill(.{ .style = reverse });
    for (view.lines, 0..) |line, i| {
        const row = box.child(.{ .x_off = 1, .y_off = @intCast(i), .width = box.width -| 2, .height = 1 });
        _ = row.print(&.{.{ .text = line, .style = reverse }}, .{ .wrap = .none });
    }
    if (view.total > view.lines.len) {
        if (view.first > 0) {
            _ = box.child(.{ .x_off = box.width -| 1, .width = 1, .height = 1 }).print(
                &.{.{ .text = "▲", .style = reverse }},
                .{ .wrap = .none },
            );
        }
        if (view.first + view.lines.len < view.total) {
            _ = box.child(.{ .x_off = box.width -| 1, .y_off = box.height -| 1, .width = 1, .height = 1 }).print(
                &.{.{ .text = "▼", .style = reverse }},
                .{ .wrap = .none },
            );
        }
    }
}

/// The list at the bottom of the text area (`ui.overlay`): the which-key list, the buffer picker, the file picker or the fuzzy
/// list. A header row in reverse video; then the rows, from `ov.first`, the selected one in reverse video, a `.dim` row dim and
/// an `.emphasis` row bold, each row's detail two spaces after the text, dim (reverse and dim on the selected row); with no rows,
/// the note `ov.empty` on the first row after the header, dim. The height is the rows plus the header, at most `text_h`.
/// Allocate from `frame`.
fn drawOverlay(win: vaxis.Window, ov: keymap.overlay.Overlay, text_h: u16) !void {
    if (text_h == 0) return;
    const height: u16 = @intCast(ov.height(text_h));
    const pop = win.child(.{ .y_off = text_h - height, .height = height });
    pop.clear();
    const reverse: vaxis.Style = .{ .reverse = true };
    pop.child(.{ .height = 1 }).fill(.{ .style = reverse });
    _ = pop.print(&.{.{ .text = ov.header, .style = reverse }}, .{ .wrap = .none });
    const rows: usize = height - 1;
    if (rows == 0) return; // the header fills the area: no room for a row or the note
    if (ov.rows.len == 0) {
        _ = pop.child(.{ .y_off = 1, .height = 1 }).print(&.{.{ .text = ov.empty, .style = .{ .dim = true } }}, .{ .wrap = .none });
        return;
    }
    const first = ov.first(rows);
    for (ov.rows[first..], first..) |row, i| {
        const r = i - first;
        if (r >= rows) break;
        const selected = ov.selected != null and ov.selected.? == i;
        const plain: vaxis.Style = if (selected) reverse else switch (row.style) {
            .normal => .{},
            .dim => .{ .dim = true },
            .emphasis => .{ .bold = true },
        };
        const detail: vaxis.Style = if (selected) .{ .reverse = true, .dim = true } else .{ .dim = true };
        const line = pop.child(.{ .y_off = @intCast(r + 1), .height = 1 });
        if (selected) line.fill(.{ .style = reverse });
        if (row.detail.len > 0) {
            _ = line.print(&.{
                .{ .text = row.text, .style = plain },
                .{ .text = "  ", .style = plain },
                .{ .text = row.detail, .style = detail },
            }, .{ .wrap = .none });
        } else {
            _ = line.print(&.{.{ .text = row.text, .style = plain }}, .{ .wrap = .none });
        }
    }
}

/// The offset just after the codepoint that starts at `at`.
fn nextBoundary(line: []const u8, at: usize) usize {
    if (at >= line.len) return at;
    // A valid sequence ends after its own bytes; a byte that is not valid UTF-8 is a character of its own (as in `width.zig`),
    // so an invalid byte followed by a stray continuation byte is still one cell.
    const n = std.unicode.utf8ByteSequenceLength(line[at]) catch return at + 1;
    if (at + n > line.len) return at + 1;
    _ = std.unicode.utf8Decode(line[at..][0..n]) catch return at + 1;
    return at + n;
}

/// A printable key with no shortcut modifier: the text it types.
fn typedText(key: vaxis.Key) ?[]const u8 {
    const text = key.text orelse return null;
    if (key.mods.ctrl or key.mods.alt or key.mods.super or text.len == 0 or text[0] < 0x20 or text[0] == 0x7f) return null;
    return text;
}

/// The keys the hover box takes while it is visible: Ctrl+Down and Ctrl+Up scroll it a line, Ctrl+PageDown and Ctrl+PageUp a boxful.
/// True when the key was the box's.
fn hoverKey(ui: *keymap.Ui, key: vaxis.Key) bool {
    const ctrl: vaxis.Key.Modifiers = .{ .ctrl = true };
    if (key.matches(vaxis.Key.down, ctrl)) {
        ui.hoverScroll(1);
    } else if (key.matches(vaxis.Key.up, ctrl)) {
        ui.hoverScroll(-1);
    } else if (key.matches(vaxis.Key.page_down, ctrl)) {
        ui.hoverScroll(keymap.Ui.hover_max_height);
    } else if (key.matches(vaxis.Key.page_up, ctrl)) {
        ui.hoverScroll(-@as(isize, keymap.Ui.hover_max_height));
    } else return false;
    return true;
}

/// One key press, by who has the keys: the prompt, the file picker, the buffer picker, a chord in progress, or the editor.
/// The pickers, the prompt, the chords and the quit guard are the shared `keymap.Ui`; this translates libvaxis's keys.
fn handleKey(gpa: std.mem.Allocator, rt: *editor.Runtime, ui: *keymap.Ui, key: vaxis.Key) !void {
    // A terminal with the kitty keyboard protocol reports a modifier pressed on its own (Shift, Alt, Ctrl...) as a key of its own, before the key it modifies.
    // It is not a key press for the editor: it must not end the Alt+W mode or a chord, or clear the message.
    if (key.isModifier()) return;
    ui.beginKey();

    if (ui.paneModal()) {
        // The mode takes the next key whoever else might: it is not typed, and not a shortcut (an Alt+letter is the mode's too: it is swallowed)
        _ = try ui.paneKey(gpa, rt, paneKeyOf(key));
    } else if (key.matches('q', .{ .ctrl = true })) {
        try ui.requestQuit(gpa, rt);
    } else if (ui.modal()) {
        _ = try ui.modalKey(gpa, rt, nav(key) orelse return);
    } else if (ui.chord.active()) {
        // after the leader: a letter walks the tree; the rest is the chord's navigation, or it leaves the chord
        if (typedLetter(key)) |letter| {
            try ui.chordLetter(gpa, rt, letter);
        } else if (nav(key)) |n| {
            if (!try ui.chordNav(gpa, rt, n)) ui.chord.cancel();
        } else {
            ui.chord.cancel();
        }
    } else if (ui.dockFocused() == null and ui.completing(rt) and try ui.completionKey(gpa, rt, nav(key) orelse .{ .text = "" })) {
        // the completion list took the key
    } else if (ui.dockFocused() == null and ui.hover_visible and hoverKey(ui, key)) {
        // the hover box took the key
    } else if (key.matches('w', .{ .alt = true })) {
        try ui.paneModeBegin(gpa);
    } else if (key.matches('b', .{ .alt = true })) {
        try ui.bufferModeBegin(gpa);
    } else if (isLeader(key)) {
        ui.chord.begin();
    } else if (key.matches('1', .{ .alt = true })) {
        try ui.paneAction(gpa, rt, .{ .dock_toggle = .left });
    } else if (key.matches('2', .{ .alt = true })) {
        try ui.paneAction(gpa, rt, .{ .dock_toggle = .right });
    } else if (key.matches('3', .{ .alt = true })) {
        try ui.paneAction(gpa, rt, .{ .dock_toggle = .bottom });
    } else if (key.matches(',', .{ .alt = true })) {
        try ui.paneAction(gpa, rt, .{ .dock_tab = -1 });
    } else if (key.matches('.', .{ .alt = true })) {
        try ui.paneAction(gpa, rt, .{ .dock_tab = 1 });
    } else if (key.matches('1', .{ .alt = true, .shift = true }) or key.matches('!', .{ .alt = true })) {
        // Alt+Shift+1 on a US layout arrives as Alt+!, without Shift (as other characters on other layouts: the leader's `Alt+K w o l` always works)
        try ui.paneAction(gpa, rt, .{ .dock_send = .left });
    } else if (key.matches('2', .{ .alt = true, .shift = true }) or key.matches('@', .{ .alt = true })) {
        try ui.paneAction(gpa, rt, .{ .dock_send = .right });
    } else if (key.matches('3', .{ .alt = true, .shift = true }) or key.matches('#', .{ .alt = true })) {
        try ui.paneAction(gpa, rt, .{ .dock_send = .bottom });
    } else if (key.matches('@', .{ .ctrl = true }) or key.matches(' ', .{ .ctrl = true })) {
        // Ctrl+Space: a terminal sends NUL, which vaxis reports as Ctrl+@ (and as Ctrl+Space under the kitty protocol)
        try ui.complete(gpa, rt);
    } else if (key.matches('s', .{ .ctrl = true })) {
        try ui.save(gpa, rt);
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
    } else if (key.matches(vaxis.Key.f1, .{}) or key.matches('p', .{ .ctrl = true, .shift = true }) or key.matches('p', .{ .alt = true })) {
        try ui.runBinding(gpa, rt, .{ .shell = .palette });
    } else if (key.matches(vaxis.Key.f12, .{})) {
        try ui.language(gpa, rt, .definition);
    } else if (key.matches(vaxis.Key.left, .{ .ctrl = true, .alt = true })) {
        try ui.language(gpa, rt, .back);
    } else if (key.matches(vaxis.Key.left, .{ .alt = true })) {
        try ui.paneAction(gpa, rt, .{ .focus = .left });
    } else if (key.matches(vaxis.Key.right, .{ .alt = true })) {
        try ui.paneAction(gpa, rt, .{ .focus = .right });
    } else if (key.matches(vaxis.Key.up, .{ .alt = true })) {
        try ui.paneAction(gpa, rt, .{ .focus = .up });
    } else if (key.matches(vaxis.Key.down, .{ .alt = true })) {
        try ui.paneAction(gpa, rt, .{ .focus = .down });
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
    } else if (key.matches(vaxis.Key.escape, .{}) and ui.agentOwnsKeys() and try ui.agentEscape(gpa, rt)) {
        // Esc stopped the agent's turn; the focus stays with the pane
    } else if (key.matches(vaxis.Key.escape, .{}) and try ui.escape(gpa, rt)) {
        // Esc left a dock, dismissed a hover box or ended the search; the carets are left alone
    } else if (ui.debugOwnsKeys()) {
        // The debug pane is in the focused dock: its keys are the pane's, the rest goes nowhere (as in an empty dock)
        if (debugKeyOf(key)) |k| try ui.debugKey(gpa, rt, k, ui.panelRows(.debug));
    } else if (ui.treeOwnsKeys()) {
        if (treeKeyOf(key)) |k| try ui.treeKey(gpa, rt, k, ui.tree_rows);
    } else if (ui.diffOwnsKeys()) {
        if (diffKeyOf(key)) |k| try ui.diffKey(gpa, rt, k, ui.panelRows(.diff));
    } else if (ui.agentOwnsKeys()) {
        // The agent pane is in the focused dock: its keys edit and send the prompt; nothing else reaches a buffer.
        const size = agentDockSize(ui);
        if (agentKeyOf(key)) |k| {
            try ui.agentKey(gpa, rt, k, size.cols, size.rows);
        } else if (typedText(key)) |text| {
            if (!try ui.agentAnswerKey(gpa, rt, text)) ui.agentText(text);
        }
    } else if (ui.dockFocused() != null) {
        // A dock has the focus and a dock is empty: typing, Enter, Backspace, Delete and a paste go nowhere. The leader, the palette, the
        // Alt chords above and Esc still work (a click in a pane, or Esc, gives the focus back).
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
    if (key.matchExact(vaxis.Key.tab, none)) return .tab;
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
    if (key.matches('r', .{ .alt = true })) return .toggle_regex;
    if (typedText(key)) |t| return .{ .text = t };
    return null;
}

/// The key a `Alt+W` mode reads: an arrow (with or without Shift), a letter, Esc, or anything else. The mode takes
/// every key (`Ui.paneKey`), so nothing else may see it.
fn paneKeyOf(key: vaxis.Key) keymap.Ui.PaneKey {
    // the docks mode takes the digits too (1, 2 and 3 name the docks, as Alt+1, Alt+2, Alt+3 do)
    if (key.mods.alt == false and key.mods.ctrl == false) {
        const cp: u21 = if (key.text) |t| (if (t.len == 1) t[0] else 0) else key.codepoint;
        if (cp >= '1' and cp <= '3') return .{ .letter = cp };
    }
    const shift: vaxis.Key.Modifiers = .{ .shift = true };
    if (key.matches(vaxis.Key.escape, .{})) return .escape;
    if (key.matches(vaxis.Key.enter, .{})) return .enter;
    const arrows = [_]struct { cp: u21, dir: keymap.panes.Dir }{
        .{ .cp = vaxis.Key.left, .dir = .left },
        .{ .cp = vaxis.Key.right, .dir = .right },
        .{ .cp = vaxis.Key.up, .dir = .up },
        .{ .cp = vaxis.Key.down, .dir = .down },
    };
    for (arrows) |a| {
        if (key.matches(a.cp, shift)) return .{ .arrow = .{ .dir = a.dir, .shift = true } };
        if (key.matches(a.cp, .{})) return .{ .arrow = .{ .dir = a.dir, .shift = false } };
    }
    if (typedLetter(key)) |ch| return .{ .letter = ch };
    return .other;
}

test "with a dock focused, typed text, Enter, Backspace, Delete and a paste reach no buffer; Esc gives the focus back" {
    const gpa = std.testing.allocator;
    var rt = try editor.Runtime.init(gpa, std.testing.io, ".", "t", "hello");
    defer rt.deinit();
    var ui: keymap.Ui = .{};
    defer ui.deinit(gpa);
    ui.setPaneArea(.{ .x = 0, .y = 0, .w = 40, .h = 10 }, 1);
    try ui.syncPanes(gpa, &rt);
    ui.dock_tabs.docks[keymap.panes.Dock.left.index()].len = 0; // a dock that holds nothing (the tree has keys of its own)
    try ui.runBinding(gpa, &rt, .{ .shell = .dock_left });
    try std.testing.expectEqual(@as(?keymap.panes.Dock, .left), ui.dockFocused());

    var snap = editor.Snapshot.init(gpa);
    defer snap.deinit();
    _ = try rt.snapshot(&snap, 3, 0);
    try std.testing.expectEqualStrings("hello", snap.rows()[0].text);
    try handleKey(gpa, &rt, &ui, .{ .codepoint = 'x', .text = "x" });
    try handleKey(gpa, &rt, &ui, .{ .codepoint = vaxis.Key.enter });
    try handleKey(gpa, &rt, &ui, .{ .codepoint = vaxis.Key.backspace });
    try handleKey(gpa, &rt, &ui, .{ .codepoint = vaxis.Key.delete });
    try ui.pasted(gpa, &rt, "pasted");
    _ = try rt.snapshot(&snap, 3, 0);
    try std.testing.expectEqualStrings("hello", snap.rows()[0].text);
    try std.testing.expectEqual(@as(?keymap.panes.Dock, .left), ui.dockFocused());

    try handleKey(gpa, &rt, &ui, .{ .codepoint = vaxis.Key.escape });
    try std.testing.expectEqual(@as(?keymap.panes.Dock, null), ui.dockFocused());
    try handleKey(gpa, &rt, &ui, .{ .codepoint = 'y', .text = "y" });
    _ = try rt.snapshot(&snap, 3, 0);
    try std.testing.expectEqualStrings("yhello", snap.rows()[0].text);
}

test "Tab with associated text is not Shift+Tab" {
    const plain: vaxis.Key = .{ .codepoint = vaxis.Key.tab, .text = "\t" };
    const shifted: vaxis.Key = .{ .codepoint = vaxis.Key.tab, .text = "\t", .mods = .{ .shift = true } };
    try std.testing.expect(std.meta.eql(@as(?editor.Command, .tab), command(plain)));
    try std.testing.expect(std.meta.eql(@as(?editor.Command, .outdent), command(shifted)));
    try std.testing.expect(std.meta.eql(@as(?keymap.Ui.Nav, .tab), nav(plain)));
    try std.testing.expect(nav(shifted) == null);
}

test "the pane mode's keys: arrows with and without Shift, a letter, Esc, and anything else" {
    const shifted = vaxis.Key.Modifiers{ .shift = true };
    try std.testing.expect(std.meta.eql(@as(keymap.Ui.PaneKey, .escape), paneKeyOf(.{ .codepoint = vaxis.Key.escape })));
    try std.testing.expect(std.meta.eql(
        @as(keymap.Ui.PaneKey, .{ .arrow = .{ .dir = .left, .shift = false } }),
        paneKeyOf(.{ .codepoint = vaxis.Key.left }),
    ));
    try std.testing.expect(std.meta.eql(
        @as(keymap.Ui.PaneKey, .{ .arrow = .{ .dir = .down, .shift = true } }),
        paneKeyOf(.{ .codepoint = vaxis.Key.down, .mods = shifted }),
    ));
    try std.testing.expect(std.meta.eql(@as(keymap.Ui.PaneKey, .{ .letter = 'w' }), paneKeyOf(.{ .codepoint = 'w', .text = "w" })));
    try std.testing.expect(std.meta.eql(@as(keymap.Ui.PaneKey, .enter), paneKeyOf(.{ .codepoint = vaxis.Key.enter })));
}

/// The lines the wheel turned in one batch, for one target: the hover box or the text. `target` is null before the
/// batch's first wheel turn.
pub const Wheel = struct {
    target: ?bool = null,
    lines: isize = 0,
};

/// Whether this event is a wheel turn, which the loop gathers instead of handling at once.
pub fn isWheel(event: Event) bool {
    return switch (event) {
        .mouse => |mouse| mouse.button == .wheel_up or mouse.button == .wheel_down,
        else => false,
    };
}

/// The loop's state between the events of one batch: everything handling an event needs, and the wheel turns gathered
/// so far. Driven by `main` from a terminal's events, and by `embed.zig` from the client's.
pub const State = struct {
    gpa: std.mem.Allocator,
    rt: *editor.Runtime,
    ui: *keymap.Ui,
    /// One snapshot per pane's view, kept from frame to frame: the panes are the host's, and so are their snapshots.
    snaps: *Snaps,
    vx: *vaxis.Vaxis,
    /// Where vaxis writes what it must say to the terminal (a resize's redraw, a colour query). The embed mode has no terminal:
    /// its writer is the client's.
    out: *std.Io.Writer,
    pointer: *keymap.Mouse,
    pasting: *?std.ArrayList(u8),
    wheel: Wheel = .{},
    /// What the terminal said its own foreground and background are, in either order and possibly never. Until both are known the chrome is
    /// plain; a late or re-sent report is used as it arrives, so the editor never waits for it.
    fg: ?chrome.Rgb = null,
    bg: ?chrome.Rgb = null,

    /// How to draw the chrome: tinted from the terminal's own colours once it has said both, plain before that, and `mono` (NO_COLOR) always
    /// wins over the tints.
    pub fn look(st: *const State) chrome.Look {
        const mono = st.vx.caps.no_color;
        if (!mono) if (st.bg) |bg| if (st.fg) |fg| return .{ .tints = chrome.derive(bg, fg), .syntax = st.ui.syntax_style };
        return .{ .mono = mono, .syntax = st.ui.syntax_style };
    }

    /// The terminal's own colours, once it has said both; null when it has not or when `mono` (NO_COLOR) says no colour may be sent.
    fn terminalColours(st: *const State) ?TermColours {
        if (st.vx.caps.no_color) return null;
        const bg = st.bg orelse return null;
        const fg = st.fg orelse return null;
        return .{ .fg = fg, .bg = bg };
    }

    /// Remembers a colour the terminal reported. Only its own foreground and background matter; a report for anything else is ignored.
    pub fn remember(st: *State, report: vaxis.Color.Report) void {
        const rgb: chrome.Rgb = .{ .r = report.value[0], .g = report.value[1], .b = report.value[2] };
        switch (report.kind) {
            .fg => st.fg = rgb,
            .bg => st.bg = rgb,
            .cursor, .index => {},
        }
    }

    /// The focused pane's rectangle, in cells of the window: the whole text area when the panes have not been placed yet
    /// (the first frame, or a host that handles a click before it ever drew).
    fn focusedRect(st: *State, win: vaxis.Window) keymap.panes.Rect {
        var buf: [keymap.panes.max_panes]keymap.panes.Placed = undefined;
        const focused = st.rt.focusedView();
        for (st.ui.placedPanes(&buf)) |p| {
            if (p.view == focused and p.rect.w > 0 and p.rect.h > 0) return p.rect;
        }
        return .{ .x = 0, .y = 0, .w = win.width, .h = win.height -| 2 };
    }

    /// Gives the focus to the dock at cell (`x`, `y`), if there is one open there. True when the click was in a dock.
    fn focusDockAt(st: *State, x: u32, y: u32) bool {
        var buf: [3]keymap.Ui.PlacedDock = undefined;
        for (st.ui.placedDocks(&buf)) |p| {
            const r = p.rect;
            if (r.w == 0 or r.h == 0) continue;
            if (x >= r.x and x < r.x +| r.w and y >= r.y and y < r.y +| r.h) {
                st.ui.docks.focus = p.dock;
                st.clickInDock(p, x, y) catch {};
                return true;
            }
        }
        return false;
    }

    /// A click at (`x`, `y`) in the dock `p`: on the tab strip it shows the tab under the pointer, in the tree it selects the row and opens it.
    fn clickInDock(st: *State, p: keymap.Ui.PlacedDock, x: u32, y: u32) !void {
        const tabs = st.ui.dock_tabs.tabs(p.dock).slice();
        const multi = tabs.len >= 2;
        if (y < p.rect.y) return;
        const line = y - p.rect.y;
        if (multi and line == 0) {
            var at: u32 = p.rect.x;
            for (tabs) |tab| {
                const width: u32 = @intCast(tab.label().len + 1);
                if (x >= at and x < at + width) {
                    _ = st.ui.dock_tabs.show(tab);
                    return;
                }
                at += width;
            }
            return;
        }
        if (line == 0 or st.ui.dock_tabs.shown(p.dock) != .files) return;
        try st.ui.treeClick(st.gpa, st.rt, line - 1);
    }

    /// Whether a wheel report is over the hover box: the box's cells are the focused pane's (cells and rows of its text area).
    fn overHover(st: *State, mouse: vaxis.Mouse) bool {
        if (!st.ui.hover_visible or mouse.col < 0 or mouse.row < 0) return false;
        const rect = st.focusedRect(st.vx.window());
        const col: u32 = @intCast(mouse.col);
        const row: u32 = @intCast(mouse.row);
        if (col < rect.x or row < rect.y) return false;
        const x = col - rect.x;
        const y = row - rect.y;
        if (x >= rect.w or y >= rect.h) return false;
        const spot = st.ui.hover_spot;
        const sx: u32 = @intCast(spot.x);
        const sy: u32 = @intCast(spot.y);
        const sw: u32 = @intCast(spot.w);
        const sh: u32 = @intCast(spot.h);
        return x >= sx and x < sx + sw and y >= sy and y < sy + sh;
    }

    /// Runs the wheel turns gathered so far as one scroll of their target. The command clamps at the ends of the text.
    pub fn flushWheel(st: *State) !void {
        const hover = st.wheel.target orelse return;
        const lines = st.wheel.lines;
        st.wheel = .{};
        if (lines == 0) return;
        if (hover) st.ui.hoverScroll(lines) else try st.rt.run(.{ .scroll_lines = lines });
    }

    /// Adds a wheel turn to the batch; a turn for the other target first flushes what came before, so the box and the
    /// text never mix. Outside the box the pane under the pointer takes the focus first, and the focused view is what scrolls.
    fn addWheel(st: *State, mouse: vaxis.Mouse) !void {
        const hover = st.overHover(mouse);
        if (!hover and mouse.col >= 0 and mouse.row >= 0) {
            _ = try st.ui.focusPaneAt(st.gpa, st.rt, @intCast(mouse.col), @intCast(mouse.row));
        }
        if (st.wheel.target) |target| {
            if (target != hover) try st.flushWheel();
        }
        if (st.wheel.target == null) st.wheel.target = hover;
        st.wheel.lines += if (mouse.button == .wheel_up) -3 else 3;
    }

    /// Whether the agent thread moved since the left dock's pane last read it: the runtime reports no event for it, and a tick that saw a
    /// change must draw for `agentSync` to take the thread again.
    fn agentThreadMoved(st: *const State) bool {
        return st.ui.agentWatching() and st.ui.agent_seen != st.rt.agentVersion();
    }

    /// Handles one event, as the loop body did for each. False when it left nothing to report or draw: a tick that found
    /// no change. Wheel turns are only gathered here; the batch's turns run as one scroll when the next event is not a
    /// wheel, and at the end of the batch.
    pub fn handle(st: *State, event: Event) !bool {
        if (!isWheel(event)) try st.flushWheel();
        switch (event) {
            .key_press => |key| if (st.pasting.*) |*p| {
                // the keys of a paste are its text: what they type, a line end for Enter, a tab for Tab
                if (key.matches(vaxis.Key.enter, .{}) or key.matches('j', .{ .ctrl = true })) { // a terminal sends \r or \n
                    try p.append(st.gpa, '\n');
                } else if (key.matchExact(vaxis.Key.tab, .{})) {
                    try p.append(st.gpa, '\t');
                } else if (key.text) |text| {
                    try p.appendSlice(st.gpa, text);
                }
            } else {
                try handleKey(st.gpa, st.rt, st.ui, key);
            },
            .paste => |text| {
                defer st.gpa.free(text);
                st.ui.beginKey();
                if (st.ui.agentOwnsKeys()) st.ui.agentText(text) else try st.ui.pasted(st.gpa, st.rt, text);
            },
            .paste_start => st.pasting.* = .empty,
            .paste_end => if (st.pasting.*) |*p| {
                defer {
                    p.deinit(st.gpa);
                    st.pasting.* = null;
                }
                st.ui.beginKey();
                if (st.ui.agentOwnsKeys()) st.ui.agentText(p.items) else try st.ui.pasted(st.gpa, st.rt, p.items);
            },
            .mouse => |mouse| {
                if (mouse.type == .release and mouse.button == .left) {
                    // the button went up, even while a prompt or a list is open: the desktop does the same
                    _ = st.ui.seamRelease();
                    st.pointer.release();
                } else if ((mouse.button == .wheel_up or mouse.button == .wheel_down) and st.ui.listWheel(if (mouse.button == .wheel_up) -1 else 1)) {
                    // the wheel was the list's: its selection moved
                } else if (!st.ui.modal()) {
                    switch (mouse.button) {
                        .wheel_up, .wheel_down => try st.addWheel(mouse),
                        .left => if (mouse.type != .motion and mouse.row >= 0 and mouse.col >= 0) {
                            const col: u32 = @intCast(mouse.col);
                            const row: u32 = @intCast(mouse.row);
                            if (mouse.type == .press and st.focusDockAt(col, row)) {
                                // the click was in a dock: it has the focus (nothing is placed in it, no caret moves)
                            } else if (mouse.type == .press and st.ui.seamPress(col, row)) {
                                // the press took a seam: no click, no focus change
                            } else if (mouse.type == .drag and st.ui.pane_seam != null) {
                                st.ui.seamDrag(col, row); // the held seam follows the pointer, not the text
                            } else {
                                const win = st.vx.window();
                                // A press is in the pane under the pointer, which takes the focus; a seam or the status row is
                                // nothing. A drag stays in the pane it began in, which is the focused one.
                                const hit: ?keymap.panes.Rect = if (mouse.type == .press)
                                    try st.ui.focusPaneAt(st.gpa, st.rt, col, row)
                                else
                                    st.focusedRect(win);
                                if (hit) |rect| {
                                    if (rect.w > 0 and rect.h > 0) {
                                        const view = st.rt.focusedView();
                                        const snap = try st.snaps.get(view);
                                        try refreshView(st.rt, snap, view, @intCast(rect.w), @intCast(rect.h)); // the rows as they are now, after the keys in this batch
                                        const x: usize = @intCast(col -| rect.x);
                                        const rel_row = row -| rect.y;
                                        // a drag below the text keeps extending to the last row, like a click there
                                        if (snap.rows().len > 0 and (rel_row < rect.h or mouse.type == .drag)) {
                                            const gutter: usize = gutterWidth(snap.total_lines);
                                            const clicked = snap.rows()[@min(@as(usize, rel_row), snap.rows().len - 1)];
                                            const cell: usize = (if (x >= gutter) x - gutter else 0) + snap.left;
                                            const now_ms: i64 = @intCast(@divTrunc(std.Io.Timestamp.now(st.rt.io, .awake).nanoseconds, std.time.ns_per_ms));
                                            const cmd = if (mouse.type == .press) st.pointer.press(now_ms, clicked.line, cell, mouse.mods.shift) else st.pointer.drag(clicked.line, cell);
                                            if (cmd) |c| try st.rt.run(c);
                                        }
                                    }
                                }
                            }
                        },
                        else => {},
                    }
                }
            },
            .winsize => |size| try st.vx.resize(st.gpa, st.out, size),
            .color_report => |report| st.remember(report),
            .color_scheme => {
                // The terminal switched between a light and a dark theme: ask again for both colours, so the chrome follows it. A terminal
                // that does not answer leaves the chrome as it was.
                st.vx.queryColor(st.out, .fg) catch {};
                st.vx.queryColor(st.out, .bg) catch {};
            },
            .remote => return false,
            .tick => {
                try st.rt.poll();
                // A tick that found nothing changed draws nothing; the agent thread is the one change the runtime reports no event for.
                if (st.rt.events().len == 0 and !st.rt.takeRedraw() and !st.agentThreadMoved()) return false;
            },
        }
        return true;
    }
};

/// A line per loop iteration when `LCOD_TUI_TRACE` names a file: a monotonic millisecond timestamp, the events in the
/// batch, how many were wheel turns, the lines they summed to, and the draw and render in microseconds. When the file
/// cannot be opened, nothing is traced.
const Trace = struct {
    io: std.Io,
    file: ?std.Io.File = null,
    buffer: [4096]u8 = undefined,
    writer: std.Io.File.Writer = undefined,

    fn start(t: *Trace, environ: *const std.process.Environ.Map) void {
        const path = environ.get("LCOD_TUI_TRACE") orelse return;
        const file = std.Io.Dir.cwd().createFile(t.io, path, .{ .truncate = false }) catch return;
        const size = file.stat(t.io) catch {
            file.close(t.io);
            return;
        };
        t.file = file;
        t.writer = file.writer(t.io, &t.buffer);
        t.writer.seekTo(size.size) catch {
            file.close(t.io);
            t.file = null;
        };
    }

    fn line(t: *Trace, timestamp_ms: i64, events: usize, wheels: usize, wheel_lines: isize, draw_us: u64) void {
        if (t.file == null) return;
        var buf: [192]u8 = undefined;
        const text = std.fmt.bufPrint(&buf, "{d} {d} {d} {d} {d}\n", .{ timestamp_ms, events, wheels, wheel_lines, draw_us }) catch return;
        t.writer.interface.writeAll(text) catch return;
        t.writer.interface.flush() catch {};
    }

    fn deinit(t: *Trace) void {
        if (t.file) |file| file.close(t.io);
    }
};

/// What the listener's doorbell calls from its threads: queues one `.remote` event in the loop (vaxis's queue is thread-safe), and says whether it was queued.
fn postRemote(ctx: *anyopaque) bool {
    const loop: *vaxis.Loop(Event) = @ptrCast(@alignCast(ctx));
    return loop.tryPostEvent(.remote) catch false;
}

/// Reports the runtime's events (`Ui.reportEvents` clears them) after the listener has copied them: the only place the listener looks at them, so each is told once.
fn reportEvents(listening: *?Listening, ui: *keymap.Ui, gpa: std.mem.Allocator, rt: *editor.Runtime) !void {
    if (listening.*) |*l| try l.observe(rt);
    try ui.reportEvents(gpa, rt);
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;

    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var cli_buffer: [4096]u8 = undefined;
    var listen_requested = false;
    const files = switch (try keymap.cli.parse(init.arena.allocator(), args)) {
        .version => {
            var out = std.Io.File.stdout().writerStreaming(io, &cli_buffer);
            try keymap.cli.writeVersion(&out.interface, "lcod", build_options.version);
            return out.flush();
        },
        .help => {
            var out = std.Io.File.stdout().writerStreaming(io, &cli_buffer);
            try keymap.cli.writeUsage(&out.interface, "lcod", cli_env);
            return out.flush();
        },
        .unknown => |option| {
            var out = std.Io.File.stderr().writerStreaming(io, &cli_buffer);
            try keymap.cli.writeUnknown(&out.interface, "lcod", option);
            try out.flush();
            std.process.exit(2);
        },
        .embed => |files| return embed.run(init, files),
        .listen => |files| blk: {
            listen_requested = true;
            break :blk files;
        },
        .run => |files| files,
    };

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
    // Ask the terminal for its own foreground and background (OSC 10 and 11): the chrome is tinted from them when it answers, and stays plain
    // until then. A theme switch while the editor runs is followed too, when the terminal reports one. Nothing here waits for an answer.
    if (vx.caps.color_scheme_updates) vx.subscribeToColorSchemeUpdates(tty.writer()) catch {};
    try vx.queryColor(tty.writer(), .fg);
    try vx.queryColor(tty.writer(), .bg);
    // the editor's mouse is cells, never pixels: a terminal that can report pixels (Ghostty does) must not be asked to
    vx.caps.sgr_pixels = false;
    try vx.setMouseMode(tty.writer(), true);
    try vx.setBracketedPaste(tty.writer(), true);

    // with no file the first buffer is an empty untitled one; the first file on the command line replaces it
    var rt = try editor.Runtime.init(gpa, io, ".", "untitled", "");
    defer rt.deinit();
    try rt.configureServers(init.arena.allocator(), init.environ_map);
    if (rt.agent.tools_command.len == 0) rt.agent.tools_command = try listening_mod.siblingTool(init.arena.allocator(), io, "lcod-mcp");
    var settings_problem = try rt.loadSettings(init.environ_map);
    defer if (settings_problem) |p| gpa.free(p);
    // Unsaved text is kept against a crash, next to the settings file (`runtime_recover.zig`). `LCOD_NO_RECOVERY`, like the other
    // `LCOD_NO_*` switches, turns it off.
    if (init.environ_map.get("LCOD_NO_RECOVERY") == null) try rt.recoverEnable();
    rt.vcs.enabled = init.environ_map.get("LCOD_NO_VCS") == null;

    // `--listen`: the socket other programs read the editor through (`docs/design-listen.md`). Failing to listen is a note after the first frame, and the editor is the same
    // without it. Declared after the runtime and the loop, so it is stopped before either goes.
    var listening: ?Listening = null;
    var listen_note: ?[]u8 = null;
    defer if (listen_note) |n| gpa.free(n);
    defer if (listening) |*l| l.deinit();
    // an agent needs the socket: `lcod-mcp` reads the editor through it
    // An agent chosen later (`Alt+K i a`) makes the editor listen then: the one attempt is made once, at the start or when the first agent is set.
    var listen_tried = listen_requested or rt.agent.command.len > 0;
    if (listen_requested or rt.agent.command.len > 0) listen_note = listening_mod.begin(&listening, gpa, io, init.environ_map, rt.root, &loop, postRemote);

    var term_clipboard: TermClipboard = .{ .gpa = gpa, .register = .init(gpa), .vx = &vx, .tty = &tty };
    defer term_clipboard.register.deinit();
    var ui: keymap.Ui = .{ .clipboard = term_clipboard.clipboard() };
    initUi(&ui);
    ui.loadZone(gpa, io);
    // The global bar writes the root folder as `~/...` under this; the arena outlives the loop.
    ui.home = try init.arena.allocator().dupe(u8, if (builtin.os.tag == .windows)
        init.environ_map.get("USERPROFILE") orelse ""
    else
        init.environ_map.get("HOME") orelse "");
    // the status bar says who is attached, and two actions cut them off (`keymap.ListenControl`): only when this editor listens
    if (listening != null) ui.listen = listening_mod.control(&listening);
    // The syntax colours are this host's own: the window editor's are its theme's. The setting is the style `LCOD_SYNTAX` names, else the settings
    // file's, else the default, and the palette actions cycle it.
    ui.syntax_supported = true;
    ui.syntax_style = keymap.SyntaxStyle.parse(if (init.environ_map.get("LCOD_SYNTAX")) |s|
        (if (s.len > 0) s else null)
    else if (rt.settings.syntax.len > 0) rt.settings.syntax else null);
    defer ui.deinit(gpa);
    // The user's leader chords. A file that did not parse has no bindings, so this can only have a problem of its own when there was no settings problem.
    var bindings_problem = try ui.applyBindings(gpa, rt.settings.bindings);
    defer if (bindings_problem) |p| gpa.free(p);
    var pointer: keymap.Mouse = .{}; // the left button: clicks and drags
    var pasting: ?std.ArrayList(u8) = null; // between a bracketed paste's start and end
    defer if (pasting) |*p| p.deinit(gpa);
    var snaps = Snaps.init(gpa);
    defer snaps.deinit();

    var frame_arena: std.heap.ArenaAllocator = .init(gpa);
    defer frame_arena.deinit();

    var trace: Trace = .{ .io = io };
    trace.start(init.environ_map);
    defer trace.deinit();

    var stop: std.atomic.Value(bool) = .init(false);
    const tick_thread = try std.Thread.spawn(.{}, ticker, .{ io, &loop, &stop });
    defer {
        stop.store(true, .release);
        tick_thread.join();
    }

    for (files) |path| _ = try rt.open(path);
    // Started with no file named: the project's last session comes back, and this one is kept when the editor ends. With files named (`lcod notes.txt`, an `$EDITOR`)
    // the session is left alone: a quick edit must not replace the project's.
    // `LCOD_NO_SESSION` (any value) leaves it alone altogether, like the other `LCOD_NO_*` switches.
    const keep_session = files.len == 0 and init.environ_map.get("LCOD_NO_SESSION") == null;
    if (keep_session) {
        _ = try rt.sessionRestore();
    }
    defer if (keep_session) rt.sessionSave() catch {};
    // The unsaved text a crashed or killed editor left comes back last, after the files and the session are open (whether the
    // session is kept or not): a recovered buffer that is already open is not overwritten (`runtime_recover.zig`).
    _ = try rt.recoverRestore();
    // What opening said (a note, a failure) is reported after the first frame, like the settings problem below: the first
    // frame shows the place as usual, and the message follows on the next tick.

    var state: State = .{
        .gpa = gpa,
        .rt = &rt,
        .ui = &ui,
        .snaps = &snaps,
        .vx = &vx,
        .out = tty.writer(),
        .pointer = &pointer,
        .pasting = &pasting,
    };

    // a flood of events (a touchpad sends a long stream of wheel turns) is one batch and one frame
    const max_batch_events = 256;
    // Whether the first frame has been drawn: the settings problem and what opening the files said are reported after it (see
    // the end of the loop).
    var first_frame = false;
    var startup_reported = false;

    while (ui.running) {
        var event: Event = loop.nextEvent() catch break;
        var batch: usize = 0;
        var wheels: usize = 0;
        var wheel_lines: isize = 0;
        var acted = false;

        while (true) {
            batch += 1;
            if (isWheel(event)) {
                wheels += 1;
                wheel_lines += if (event.mouse.button == .wheel_up) -3 else 3;
            }
            // a tick that changed nothing skips the report and the frame, not the rest of the batch
            // peers of the listener are served here, on the editor's thread: on the doorbell, and on every tick in case a doorbell was dropped
            const remote = event == .remote;
            if (remote or event == .tick) {
                if (listening) |*l| {
                    l.serve(&rt);
                    if (l.attachedChanged()) acted = true; // the bar says who is attached: it is drawn again when that changes
                }
            }
            if (!remote and try state.handle(event)) {
                acted = true;
                if (first_frame) try reportEvents(&listening, &ui, gpa, &rt);
                if (!ui.running) break;
                // a parse left unfinished: the next slice does not wait for the next tick
                if (rt.busy()) _ = loop.tryPostEvent(.tick) catch false;
            }
            if (!ui.running) break;
            if (batch >= max_batch_events) break;
            event = (loop.tryEvent() catch break) orelse break;
        }
        const had_wheel = state.wheel.target != null;
        try state.flushWheel();
        if (had_wheel) try reportEvents(&listening, &ui, gpa, &rt);

        var draw_us: u64 = 0;
        if (acted and ui.running) {
            // nothing to draw on until the first window size has arrived
            if (vx.screen.width != 0) {
                const began = std.Io.Timestamp.now(rt.io, .awake).nanoseconds;
                _ = frame_arena.reset(.retain_capacity);
                try draw(vx.window(), &rt, &snaps, &ui, frame_arena.allocator(), state.look());
                if (builtin.os.tag == .windows) dimOnReverse(vx.screen.buf, state.terminalColours());
                try vx.render(tty.writer());
                draw_us = @intCast(@divTrunc(std.Io.Timestamp.now(rt.io, .awake).nanoseconds - began, std.time.ns_per_us));
                first_frame = true;
            }
            // What opening the files said is reported once the first frame is on the screen, and the next tick draws it: a
            // message takes the place's line in the status bar, and the first frame shows the place as usual.
            if (first_frame and !startup_reported) {
                try reportEvents(&listening, &ui, gpa, &rt);
                startup_reported = true;
                rt.redraw = true;
            }
        }
        // The settings problem is the startup message, said once the first frame is on the screen: a message takes the place's line in the status
        // bar, and the first frame shows the place as usual. The note makes the next tick draw it. A bindings problem is the startup message only when
        // the file itself was read (a file that did not parse has no bindings to complain about).
        if (settings_problem) |problem| {
            if (first_frame and ui.running) {
                try rt.setNote("{s}", .{problem});
                gpa.free(problem);
                settings_problem = null;
            }
        } else if (bindings_problem) |problem| {
            if (first_frame and ui.running) {
                try rt.setNote("{s}", .{problem});
                gpa.free(problem);
                bindings_problem = null;
            }
        } else if (listen_note) |note| {
            if (first_frame and ui.running) {
                try rt.setNote("{s}", .{note});
                gpa.free(note);
                listen_note = null;
            }
        }
        if (listening == null and !listen_tried and rt.agent.command.len > 0) {
            listen_tried = true;
            if (listening_mod.begin(&listening, gpa, io, init.environ_map, rt.root, &loop, postRemote)) |note| {
                defer gpa.free(note);
                try rt.setNote("{s}", .{note});
            }
            if (listening != null) ui.listen = listening_mod.control(&listening);
        }
        const now_ms: i64 = @intCast(@divTrunc(std.Io.Timestamp.now(rt.io, .awake).nanoseconds, std.time.ns_per_ms));
        trace.line(now_ms, batch, wheels, wheel_lines, draw_us);
        if (!ui.running) break;
    }
    // A quit the user asked for means the recovered copies are not needed; a closed terminal, an error or a signal is not a
    // quit, and keeps them (so does `deinit`). Never in a `defer`: only here is it known why the loop ended.
    if (!ui.running) rt.recoverDiscard();
}

test "the seams are drawn in the colour of the status bars' background, the same next to the focused pane, and dim when there are no colours" {
    const tints = chrome.derive(.{ .r = 0x20, .g = 0x24, .b = 0x2c }, .{ .r = 0xd0, .g = 0xd4, .b = 0xdc });
    const style = seamStyle(.{ .tints = tints });
    try std.testing.expect(std.meta.eql(style.fg, rgbOf(tints.status)));
    try std.testing.expect(!style.dim);
    try std.testing.expect(std.meta.eql(statusBase(.{ .tints = tints }).bg, rgbOf(tints.status))); // the same colour the bar is drawn on
    try std.testing.expect(seamStyle(.{}).dim);
    try std.testing.expect(seamStyle(.{ .mono = true, .tints = tints }).dim); // NO_COLOR wins
}
