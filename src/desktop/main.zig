//! The desktop editor, on gris: `main` owns the loop. Run with `zig build run-desktop`. The text and editing are the
//! `editor` module, shared with the terminal editor in `src/tui/`; this file is the gris side: mapping its events in,
//! layout, painting, and a loop that `Window.nextFrame` keeps asleep until something changed.
//!
//! Keys: arrows, Home/End, PageUp/PageDown, Backspace, Delete, Enter, Tab, Ctrl+Q quits. Type to insert
//! (including non-ASCII). Click to place the cursor, scroll wheel to scroll. Ctrl+S saves, Ctrl+O opens the file picker;
//! the rest of the file actions are behind the leader (Alt+K f ...). `lcod-desktop [files...]` opens the files given;
//! `--help` and `--version` print and exit before a window is opened.
//!
//! Files are the core's, as in the terminal editor: this file only asks (`editor.Runtime`) and shows what comes back. The
//! pickers, the prompt, the quit guard and the status message are the shared `keymap.Ui`; the runtime looks at the disk
//! on a timer the window gives (`requestFrameAfter`), with no thread.
const std = @import("std");
const builtin = @import("builtin");
const gris = @import("gris");
const listening_mod = @import("listening");

const editor = @import("editor");
const keymap = @import("keymap");
const build_options = @import("build_options");
const panes = @import("panes.zig");
const theme = @import("theme.zig");
const terminals = @import("terminals.zig");
const term_keys = @import("term_keys.zig");
const term_mouse = @import("term_mouse.zig");
const term_select = @import("term_select.zig");
const term_view = @import("term_view.zig");
const cell_art = @import("cell_art.zig");
const pane_bar = @import("pane_bar.zig");
const term = @import("term");
const theme_file = @import("theme_file.zig");
const tiles = @import("tiles");

/// The environment variables the desktop editor reads, in the order `--help` lists them: the ones of its own, and one per language
/// that replaces that language's server (the editor core names them).
const cli_env: []const []const u8 = blk: {
    const before = [_][]const u8{ "LCOD_CONFIG", "LCOD_NO_LSP", "LCOD_NO_DAP", "LCOD_NO_VCS" };
    const after = [_][]const u8{"LCOD_DAP"};
    var names: [before.len + editor.server_env_names.len + after.len][]const u8 = undefined;
    @memcpy(names[0..before.len], &before);
    @memcpy(names[before.len .. before.len + editor.server_env_names.len], editor.server_env_names);
    @memcpy(names[before.len + editor.server_env_names.len ..], &after);
    const final = names;
    break :blk &final;
};

/// What the layout needs to know of a face: the new gris's `Font` has these as fields.
const Metrics = struct { line_height: f32, ascent: f32, descent: f32, cell_width: f32 };

fn metrics(font: *gris.Font) Metrics {
    return .{ .line_height = font.line_height, .ascent = font.ascent, .descent = font.descent, .cell_width = font.cell_width };
}

/// The text size key a press is, or null: Ctrl and no Alt, and the character the key types unshifted (`char`: `=` or `+` for bigger, `-` for smaller, `0` for reset), or, when the layer reports
/// none (`char` 0), the key by position (`equal`, the keypad's plus; `minus`, the keypad's minus; `n0`). Shift does not matter (`Ctrl+Shift+=` is the plus on a US keyboard); Alt does (Ctrl+Alt is
/// AltGr on some layouts and types characters).
fn fontKeyAction(key: gris.Key, char: u21, mods: gris.Mods) ?keymap.FontAction {
    if (!mods.ctrl or mods.alt) return null;
    // The typed character wins over the key's position: on a Spanish keyboard `+` is a key of its own.
    switch (char) {
        '=', '+' => return .bigger,
        '-' => return .smaller,
        '0' => return .reset,
        0 => {},
        else => return null,
    }
    return switch (key) {
        .equal, .kp_add => .bigger,
        .minus, .kp_subtract => .smaller,
        .n0 => .reset,
        else => null,
    };
}

/// The font size after an action: one pixel more or less, clamped to `settings.font_size_min` to `font_size_max`; `reset` is `setting`.
fn stepFontSize(current: f32, action: keymap.FontAction, setting: f32) f32 {
    const lo: f32 = @floatFromInt(editor.settings.font_size_min);
    const hi: f32 = @floatFromInt(editor.settings.font_size_max);
    return switch (action) {
        // A size outside the range (a font the system changed) comes back in.
        .bigger => @min(hi, @max(lo, current) + 1),
        .smaller => @max(lo, @max(lo, current) - 1),
        .reset => setting,
    };
}

/// A cell index from a fractional one (the pointer's position over a grid), held to `0..last`; a value that is not a number is the first
/// cell. Negative values (a pointer left of or above the grid) go to 0, large ones (right or below) to `last`.
fn cellIndex(value: f32, last: u16) u16 {
    if (!(value > 0)) return 0;
    if (value >= @as(f32, @floatFromInt(last))) return last;
    return @intFromFloat(@floor(value));
}

/// The direct bindings: the editor core's command for a gris key. The interface owns them (and the shortcuts, like
/// Ctrl+Q); pages and the scroll are the editor's, which knows the view. Shift extends the selection, Ctrl+Alt+Up and
/// Ctrl+Alt+Down add a caret. Everything else is behind the leader (`src/keymap/`).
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
    if (mods.alt and mods.shift) return switch (key) {
        .up => .move_lines_up,
        .down => .move_lines_down,
        else => null,
    };
    if (mods.alt and mods.ctrl) return switch (key) {
        .up => .add_cursor_above,
        .down => .add_cursor_below,
        else => null,
    };
    if (mods.alt and key == .backspace) return .delete_word_back;
    if (mods.alt) return null; // Alt+arrows move the focus between panes (`handleKey`)
    if (mods.ctrl) return switch (key) {
        .z => .undo,
        .y => .redo,
        .a => .select_all,
        // by words and to the ends of the text; with Shift they extend
        .left => if (mods.shift) .{ .extend = .word_left } else .{ .move = .word_left },
        .right => if (mods.shift) .{ .extend = .word_right } else .{ .move = .word_right },
        .home => if (mods.shift) .{ .extend = .doc_start } else .{ .move = .doc_start },
        .end => if (mods.shift) .{ .extend = .doc_end } else .{ .move = .doc_end },
        .backspace => .delete_word_back,
        // with Shift it is a terminal's lock key: a file pane must not lose a word when it is pressed with the wrong pane focused
        .delete => if (mods.shift) null else .delete_word_forward,
        else => null,
    };
    if (motion) |m| return if (mods.shift) .{ .extend = m } else .{ .move = m };
    return switch (key) {
        .backspace => .delete_back,
        .delete => .delete_forward,
        .enter => .newline,
        .tab => if (mods.shift) .outdent else .tab,
        .escape => .collapse,
        else => null,
    };
}

// ---- layout and painting ----

/// The height of a bar for a line of text `line_h` high: a pane's bar and the window's global bar are the same height.
fn barHeight(line_h: f32) f32 {
    return line_h + 8;
}

/// The window's global bar: one bar high, at the bottom of `body`, the whole width. A body too short for it gets the rows it has, at its top.
fn globalBar(body: gris.Rect, line_h: f32) gris.Rect {
    const h = barHeight(line_h);
    return .{
        .x = body.x,
        .y = body.y + @max(0, body.h - h),
        .w = body.w,
        .h = @min(@max(0, body.h), h),
    };
}

/// The room the panes tile in: the window's body without the global bar at its bottom.
fn panesBody(body: gris.Rect, line_h: f32) gris.Rect {
    return .{ .x = body.x, .y = body.y, .w = body.w, .h = @max(0, body.h - barHeight(line_h)) };
}

/// Where things go in one pane, from its size and the font. Logical pixels: the pane's bar is at the bottom of `h`, the text above it.
const Layout = struct {
    gutter_w: f32,
    status: gris.Rect,
    text: gris.Rect,
    line_h: f32,
    /// The buffer face's cell width: a cell of text, and the unit a click-to-cell or completion position counts in.
    cell_w: f32,

    fn compute(win_w: f32, win_h: f32, font: *gris.Font, lines: usize) Layout {
        const m = metrics(font);
        return computeWith(win_w, win_h, m, m, lines);
    }

    /// `compute` with two faces: the buffer's (the rows, the gutter's width, `line_h`) and the shell's (the height of the pane's bar).
    fn computeWith(win_w: f32, win_h: f32, buffer: Metrics, shell: Metrics, lines: usize) Layout {
        const digits: f32 = @floatFromInt(@max(3, std.fmt.count("{d}", .{lines})));
        const gutter_w = buffer.cell_width * (digits + 2);
        const status_h = barHeight(shell.line_height);
        return .{
            .gutter_w = gutter_w,
            .status = .{ .y = win_h - status_h, .w = win_w, .h = status_h },
            .text = .{ .x = gutter_w + 8, .w = @max(0, win_w - gutter_w - 8), .h = @max(0, win_h - status_h) },
            .line_h = buffer.line_height,
            .cell_w = buffer.cell_width,
        };
    }

    fn lineRect(l: Layout, row: usize) gris.Rect {
        return .{ .x = l.text.x, .y = @as(f32, @floatFromInt(row)) * l.line_h, .w = l.text.w, .h = l.line_h };
    }
};

/// The row a bar's words are drawn in: the bar less a margin on each side, so the text does not touch the pane's or the window's edge.
fn barRow(bar: gris.Rect) gris.Rect {
    return .{ .x = bar.x + 12, .y = bar.y, .w = @max(0, bar.w - 24), .h = bar.h };
}

/// One part of a bar where it is drawn, and how wide it is there. `text` is a prefix of the part's own text when the left side had to be cut.
const Placed = struct { text: []const u8, tone: keymap.status.Tone, x: f32, w: f32 };

const BarPlacement = struct { left: []const Placed, right: []const Placed };

/// The longest prefix of `text` that fits in `room` pixels, cut at a codepoint boundary.
fn fitText(text: []const u8, room: f32, measure: anytype) []const u8 {
    var i: usize = 0;
    var end: usize = 0;
    while (i < text.len) {
        const n = std.unicode.utf8ByteSequenceLength(text[i]) catch 1;
        const next = @min(text.len, i + n);
        if (measure.of(text[0..next]) > room) break;
        end = next;
        i = next;
    }
    return text[0..end];
}

/// Places a bar's parts: the left from `x`, the right ending at `x + w`. The right parts are placed first and are never cut (they keep their
/// whole text; a bar narrower than they are lets them run past its left edge, and the canvas's clip cuts them). The left parts get what is left
/// before the right side starts: a part that does not fit is cut to a prefix that does, and the parts after it are not drawn. `measure.of` gives
/// a text's width in pixels. Allocated from `a`; nothing for a bar with no width.
fn placeBar(a: std.mem.Allocator, bar: keymap.status.Bar, x: f32, w: f32, measure: anytype) !BarPlacement {
    if (w <= 0) return .{ .left = &.{}, .right = &.{} };
    var left: std.ArrayList(Placed) = .empty;
    errdefer left.deinit(a);
    var right: std.ArrayList(Placed) = .empty;
    errdefer right.deinit(a);

    const end = x + w;
    var edge = end;
    var i = bar.right.len;
    while (i > 0) {
        i -= 1;
        const part = bar.right[i];
        const width = measure.of(part.text);
        if (width <= 0) continue;
        edge -= width;
        try right.append(a, .{ .text = part.text, .tone = part.tone, .x = edge, .w = width });
    }
    std.mem.reverse(Placed, right.items);

    const limit = @min(edge, end);
    var cursor = x;
    for (bar.left) |part| {
        if (cursor >= limit) break;
        const width = measure.of(part.text);
        if (width <= 0) continue;
        if (width <= limit - cursor) {
            try left.append(a, .{ .text = part.text, .tone = part.tone, .x = cursor, .w = width });
            cursor += width;
            continue;
        }
        const cut = fitText(part.text, limit - cursor, measure);
        if (cut.len > 0) {
            const cut_w = measure.of(cut);
            if (cut_w > 0) try left.append(a, .{ .text = cut, .tone = part.tone, .x = cursor, .w = cut_w });
        }
        break;
    }
    return .{ .left = left.items, .right = right.items };
}

/// A font as `placeBar` measures with: the width of the text in pixels.
const FontMeasure = struct {
    font: *gris.Font,

    fn of(self: FontMeasure, text: []const u8) f32 {
        return self.font.measure(text);
    }
};

/// Where display cell `cell` of a row starts, in pixels: the view is a grid of cells (the editor's, see `width.zig`), so
/// nothing about the text is measured.
fn cellX(font: *gris.Font, r: gris.Rect, cell: usize) f32 {
    return r.x + @as(f32, @floatFromInt(cell)) * metrics(font).cell_width;
}

/// `s` drawn on the cell grid of a row whose text area starts at `r.x`, from cell `first`: one glyph to a cell (two for a wide
/// one, none for a mark, which rides on the glyph before it), each at `origin + cell * cell_width` with the origin moved to a
/// whole device pixel once per row. A piece of a row (a syntax class, a match, the caret's bracket) therefore puts its glyphs
/// exactly where the same glyphs would be in a single run: drawing each piece with `textAt` from its own fractional start
/// let the rounding differ between pieces, so letters hopped a pixel when the caret entered the line or a pane was resized.
fn drawCells(canvas: *gris.Canvas, font: *gris.Font, s: []const u8, r: gris.Rect, first: usize, color: gris.Color) void {
    if (!std.unicode.utf8ValidateSlice(s)) return;
    const m = metrics(font);
    const origin = canvas.snapX(r.x);
    const baseline = r.y + (r.h - (m.ascent + m.descent)) / 2 + m.ascent;
    var cell = first;
    var last_x = origin + @as(f32, @floatFromInt(first)) * m.cell_width;
    var it = std.unicode.Utf8View.initUnchecked(s).iterator();
    while (it.nextCodepointSlice()) |glyph| {
        const cp = std.unicode.utf8Decode(glyph) catch glyph[0];
        const w = editor.cellWidth(cp);
        if (w == 0) {
            canvas.textAt(font, glyph, last_x, baseline, color);
            continue;
        }
        last_x = origin + @as(f32, @floatFromInt(cell)) * m.cell_width;
        if (last_x - origin < r.w and glyph[0] != ' ' and !cell_art.draw(canvas, cp, last_x, r.y, m.cell_width, r.h, color))
            canvas.textAt(font, glyph, last_x, baseline, color);
        cell += w;
    }
}

/// A row's text, in the pieces where a syntax class or a mark starts or ends: colored by class, with a background for a
/// search match and an underline for a diagnostic, each piece at its cell with the tabs drawn as spaces. A piece that starts
/// left of the view loses its hidden cells (`editor.dropCells`) and starts at the text area's edge. (The selection is drawn
/// behind, by the caller.)
fn drawRowText(canvas: *gris.Canvas, font: *gris.Font, pal: *const theme.Palette, row: editor.Row, r: gris.Rect) void {
    var scratch: [8192]u8 align(8) = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&scratch);
    var segs: std.ArrayList(editor.Segment) = .empty;
    editor.segments(row, fixed.allocator(), &segs) catch {
        // too many pieces for the frame's scratch: the line in one color is still right, drawn through `dropCells` so no
        // invalid byte or control reaches the screen
        var shown: std.ArrayList(u8) = .empty;
        const start = editor.dropCells(row.text, 0, row.left, row.tab_width, fixed.allocator(), &shown) catch return;
        if (shown.items.len == 0) return;
        drawCells(canvas, font, shown.items, r, start -| row.left, pal.text);
        return;
    };
    if (segs.items.len == 0) return;
    const m = metrics(font);
    for (segs.items) |seg| {
        const start_cell = row.cell(seg.start);
        var shown: std.ArrayList(u8) = .empty;
        const dropped = editor.dropCells(row.text[seg.start..seg.end], start_cell, row.left, row.tab_width, fixed.allocator(), &shown);
        const begin = dropped catch start_cell;
        if (shown.items.len == 0) continue; // wholly left of the view
        const x0 = cellX(font, r, begin -| row.left);
        const x1 = cellX(font, r, row.col(seg.end));
        // a selection is drawn behind and the match would cover it: where both apply the selection wins, as in the terminal
        if (seg.mark) |kind| if (!seg.selected) switch (kind) {
            .match => canvas.rect(.{ .x = x0, .y = r.y, .w = x1 - x0, .h = r.h }, .{ .fill = pal.match }),
            .match_current => canvas.rect(.{ .x = x0, .y = r.y, .w = x1 - x0, .h = r.h }, .{ .fill = pal.match_current }),
            else => {},
        };
        const color = if (seg.syntax) |class| pal.syntax(class) else pal.text;
        drawCells(canvas, font, shown.items, r, begin -| row.left, color);
        if (seg.mark) |kind| switch (kind) {
            .diagnostic_error, .diagnostic_warning, .diagnostic_info, .diagnostic_hint => {
                const c = switch (kind) {
                    .diagnostic_error => pal.diag_error,
                    .diagnostic_warning => pal.diag_warning,
                    else => pal.diag_info,
                };
                canvas.rect(.{ .x = x0, .y = r.y + r.h - 3 - (m.line_height - m.ascent - m.descent) / 2, .w = x1 - x0, .h = 2 }, .{ .fill = c });
            },
            .pair => {
                // The bracket pair next to the caret: a bar under the delimiter, after the text so it shows. The selection wins over it.
                if (!seg.selected) canvas.rect(.{ .x = x0, .y = r.y + r.h - 2, .w = x1 - x0, .h = 2 }, .{ .fill = pal.pair });
            },
            else => {},
        };
    }
}

/// A caret at byte `at` of the row, drawn on the row's rectangle `r`, at its column from the view's left edge. One left of
/// the view or past the text area is not drawn.
fn drawCaret(canvas: *gris.Canvas, font: *gris.Font, row: editor.Row, r: gris.Rect, at: usize, color: gris.Color) void {
    if (row.cell(at) < row.left) return;
    const col = row.col(at);
    if (@as(f32, @floatFromInt(col)) * metrics(font).cell_width >= r.w) return;
    canvas.rect(.{ .x = cellX(font, r, col), .y = r.y, .w = 2, .h = r.h }, .{ .fill = color });
}

/// The window's direct keys, as the menus show them beside an action (`keymap.Shortcut`). Only keys that `handleKey` below does handle as the
/// binding says (the test "every shortcut ... is a key" runs each one). The window has no `Ctrl+/` (no slash key in gris).
const shortcuts: []const keymap.Shortcut = &.{
    .{ .binding = .{ .editor = "history.undo" }, .keys = "Ctrl+Z" },
    .{ .binding = .{ .editor = "history.redo" }, .keys = "Ctrl+Y" },
    .{ .binding = .{ .editor = "select.all" }, .keys = "Ctrl+A" },
    .{ .binding = .{ .editor = "edit.outdent" }, .keys = "Shift+Tab" },
    .{ .binding = .{ .editor = "cursor.add_above" }, .keys = "Ctrl+Alt+Up" },
    .{ .binding = .{ .editor = "cursor.add_below" }, .keys = "Ctrl+Alt+Down" },
    .{ .binding = .{ .shell = .pane_mode }, .keys = "Alt+W" },
    .{ .binding = .{ .shell = .buffer_mode }, .keys = "Alt+B" },
    .{ .binding = .{ .shell = .dock_left }, .keys = "Alt+1" },
    .{ .binding = .{ .shell = .dock_right }, .keys = "Alt+2" },
    .{ .binding = .{ .shell = .dock_bottom }, .keys = "Alt+3" },
    .{ .binding = .{ .shell = .dock_send_left }, .keys = "Alt+Shift+1" },
    .{ .binding = .{ .shell = .dock_send_right }, .keys = "Alt+Shift+2" },
    .{ .binding = .{ .shell = .dock_send_bottom }, .keys = "Alt+Shift+3" },
    .{ .binding = .{ .editor = "edit.move_lines_up" }, .keys = "Alt+Shift+Up" },
    .{ .binding = .{ .editor = "edit.move_lines_down" }, .keys = "Alt+Shift+Down" },
    .{ .binding = .{ .editor = "edit.delete_word_back" }, .keys = "Ctrl+Backspace" },
    .{ .binding = .{ .editor = "edit.delete_word_forward" }, .keys = "Ctrl+Delete" },
    .{ .binding = .{ .editor = "file.save" }, .keys = "Ctrl+S" },
    .{ .binding = .{ .editor = "search.next" }, .keys = "F3" },
    .{ .binding = .{ .editor = "search.previous" }, .keys = "Shift+F3" },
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
fn shortcutKey(keys: []const u8) ?struct { key: gris.Key, mods: gris.Mods } {
    const ctrl: gris.Mods = .{ .ctrl = true };
    const alt: gris.Mods = .{ .alt = true };
    const shift: gris.Mods = .{ .shift = true };
    const alt_shift: gris.Mods = .{ .alt = true, .shift = true };
    const ctrl_alt: gris.Mods = .{ .ctrl = true, .alt = true };
    const none: gris.Mods = .{};
    const table = [_]struct { keys: []const u8, key: gris.Key, mods: gris.Mods }{
        .{ .keys = "Ctrl+Z", .key = .z, .mods = ctrl },
        .{ .keys = "Ctrl+Y", .key = .y, .mods = ctrl },
        .{ .keys = "Ctrl+A", .key = .a, .mods = ctrl },
        .{ .keys = "Shift+Tab", .key = .tab, .mods = shift },
        .{ .keys = "Ctrl+Alt+Up", .key = .up, .mods = ctrl_alt },
        .{ .keys = "Ctrl+Alt+Down", .key = .down, .mods = ctrl_alt },
        .{ .keys = "Alt+W", .key = .w, .mods = alt },
        .{ .keys = "Alt+B", .key = .b, .mods = alt },
        .{ .keys = "Alt+1", .key = .n1, .mods = alt },
        .{ .keys = "Alt+2", .key = .n2, .mods = alt },
        .{ .keys = "Alt+3", .key = .n3, .mods = alt },
        .{ .keys = "Alt+Shift+1", .key = .n1, .mods = alt_shift },
        .{ .keys = "Alt+Shift+2", .key = .n2, .mods = alt_shift },
        .{ .keys = "Alt+Shift+3", .key = .n3, .mods = alt_shift },
        .{ .keys = "Alt+Shift+Up", .key = .up, .mods = alt_shift },
        .{ .keys = "Alt+Shift+Down", .key = .down, .mods = alt_shift },
        .{ .keys = "Ctrl+Backspace", .key = .backspace, .mods = ctrl },
        .{ .keys = "Ctrl+Delete", .key = .delete, .mods = ctrl },
        .{ .keys = "Ctrl+S", .key = .s, .mods = ctrl },
        .{ .keys = "Ctrl+C", .key = .c, .mods = ctrl },
        .{ .keys = "Ctrl+X", .key = .x, .mods = ctrl },
        .{ .keys = "Ctrl+V", .key = .v, .mods = ctrl },
        .{ .keys = "Ctrl+O", .key = .o, .mods = ctrl },
        .{ .keys = "Ctrl+P", .key = .p, .mods = ctrl },
        .{ .keys = "Ctrl+F", .key = .f, .mods = ctrl },
        .{ .keys = "Ctrl+R", .key = .r, .mods = ctrl },
        .{ .keys = "Ctrl+G", .key = .g, .mods = ctrl },
        .{ .keys = "Ctrl+Q", .key = .q, .mods = ctrl },
        .{ .keys = "F1", .key = .f1, .mods = none },
        .{ .keys = "Alt+P", .key = .p, .mods = alt },
        .{ .keys = "F3", .key = .f3, .mods = none },
        .{ .keys = "Shift+F3", .key = .f3, .mods = shift },
    };
    for (table) |t| if (std.mem.eql(u8, t.keys, keys)) return .{ .key = t.key, .mods = t.mods };
    return null;
}

fn pressShortcut(ctx: *anyopaque, gpa: std.mem.Allocator, rt: *editor.Runtime, ui: *keymap.Ui, keys: []const u8) anyerror!void {
    _ = ctx;
    const k = shortcutKey(keys) orelse return error.NoKeyForShortcut;
    try handleKey(gpa, rt, ui, k.key, 0, k.mods);
}

test "every shortcut the window shows is a key that does what its binding does" {
    var ctx: u8 = 0;
    try keymap.shortcuts.expectTruthful(std.testing.allocator, shortcuts, &ctx, pressShortcut);
}

test "Alt+P opens the command palette, like F1" {
    var app: App = undefined;
    try app.init("t", "abc");
    defer app.deinit();
    try app.key(.p, 'p', .{ .alt = true });
    try std.testing.expect(app.ui.finder.open);
    _ = try app.ui.modalKey(std.testing.allocator, &app.rt, .escape);
    try std.testing.expect(!app.ui.finder.open);
    try app.key(.f1, 0, .{});
    try std.testing.expect(app.ui.finder.open);
}

test "the window shows the shortcuts everybody expects" {
    const want = [_]struct { keys: []const u8, binding: keymap.Binding }{
        .{ .keys = "Ctrl+Z", .binding = .{ .editor = "history.undo" } },
        .{ .keys = "Ctrl+Y", .binding = .{ .editor = "history.redo" } },
        .{ .keys = "Ctrl+A", .binding = .{ .editor = "select.all" } },
        .{ .keys = "Shift+Tab", .binding = .{ .editor = "edit.outdent" } },
        .{ .keys = "Ctrl+Alt+Up", .binding = .{ .editor = "cursor.add_above" } },
        .{ .keys = "Ctrl+Alt+Down", .binding = .{ .editor = "cursor.add_below" } },
        .{ .keys = "Alt+Shift+Up", .binding = .{ .editor = "edit.move_lines_up" } },
        .{ .keys = "Alt+Shift+Down", .binding = .{ .editor = "edit.move_lines_down" } },
        .{ .keys = "Ctrl+Backspace", .binding = .{ .editor = "edit.delete_word_back" } },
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
    // the palette's second direct key is there, right after F1, so the palette still shows F1 first
    var f1_at: ?usize = null;
    var alt_p_at: ?usize = null;
    for (shortcuts, 0..) |s, i| {
        if (std.mem.eql(u8, s.keys, "F1")) f1_at = i;
        if (std.mem.eql(u8, s.keys, "Alt+P")) alt_p_at = i;
    }
    try std.testing.expect(f1_at != null and alt_p_at != null);
    try std.testing.expectEqual(f1_at.? + 1, alt_p_at.?);
    try std.testing.expectEqualStrings("F1", keymap.shortcuts.lookup(shortcuts, .{ .shell = .palette }).?);
}

test "the window hands its shortcuts to the Ui" {
    var ui: keymap.Ui = .{};
    initUi(&ui);
    try std.testing.expect(ui.shortcuts.len == shortcuts.len);
}

/// What the window gives the shared `Ui` at startup besides its clipboard: its shortcuts (`ui.shortcuts`), and that its font and its themes can change (the terminal's cannot).
fn initUi(ui: *keymap.Ui) void {
    ui.shortcuts = shortcuts;
    ui.font_supported = true;
    ui.theme_supported = true;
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

/// The direction an arrow key names, for the panes.
fn paneDirOf(key: gris.Key) ?keymap.panes.Dir {
    return switch (key) {
        .left => .left,
        .right => .right,
        .up => .up,
        .down => .down,
        else => null,
    };
}

/// A key in the pane modes (`Ui.paneKey`): an arrow (the shift is the mode's own: `Alt+W`, then Shift+arrow moves the pane), a letter, Esc, or anything else.
fn paneKeyOf(key: gris.Key, char: u21, mods: gris.Mods) keymap.Ui.PaneKey {
    // the docks mode takes the digits too (1, 2 and 3 name the docks, as Alt+1, Alt+2, Alt+3 do)
    if (char >= '1' and char <= '3') return .{ .letter = char };
    const name = @tagName(key);
    if (name.len == 1 and name[0] >= '1' and name[0] <= '3') return .{ .letter = name[0] };
    if (key == .escape) return .escape;
    if (key == .enter) return .enter;
    if (paneDirOf(key)) |dir| return .{ .arrow = .{ .dir = dir, .shift = mods.shift } };
    if (letterOf(key, char)) |letter| return .{ .letter = letter };
    return .other;
}

/// The window's own clipboard, which is the system's: reached through the context, which the handlers hand in (`Desktop.bind`).
const WindowClipboard = struct {
    cx: ?*gris.Context = null,
    gpa: std.mem.Allocator,

    fn clipboard(c: *WindowClipboard) keymap.Clipboard {
        return .{ .ctx = c, .getFn = get, .setFn = set };
    }

    fn get(ctx: ?*anyopaque, gpa: std.mem.Allocator) ?[]u8 {
        const c: *WindowClipboard = @ptrCast(@alignCast(ctx.?));
        const cx = c.cx orelse return null;
        const text = cx.clipboard() orelse return null;
        if (text.len == 0) return null;
        return gpa.dupe(u8, text) catch null;
    }

    fn set(ctx: ?*anyopaque, text: []const u8) void {
        const c: *WindowClipboard = @ptrCast(@alignCast(ctx.?));
        const cx = c.cx orelse return;
        cx.setClipboard(text); // the context copies it into the platform's form
    }
};

/// The keys the hover box takes while it is visible: Ctrl+Down and Ctrl+Up scroll it a line, Ctrl+PageDown and Ctrl+PageUp a boxful.
/// True when the key was the box's.
fn hoverKey(ui: *keymap.Ui, key: gris.Key, mods: gris.Mods) bool {
    if (!mods.ctrl or mods.alt or mods.shift) return false;
    switch (key) {
        .down => ui.hoverScroll(1),
        .up => ui.hoverScroll(-1),
        .page_down => ui.hoverScroll(keymap.Ui.hover_max_height),
        .page_up => ui.hoverScroll(-@as(isize, keymap.Ui.hover_max_height)),
        else => return false,
    }
    return true;
}

/// One key press, by who has the keys: the prompt or a picker, a chord in progress, or the editor. The pickers, the
/// prompt, the chords and the quit guard are the shared `keymap.Ui`; this translates gris's keys.
fn handleKey(gpa: std.mem.Allocator, rt: *editor.Runtime, ui: *keymap.Ui, key: gris.Key, char: u21, mods: gris.Mods) !void {
    // A modifier pressed on its own is a key event of its own, before the key it modifies: it is not a key press for the editor (it must not end the Alt+W mode or a chord).
    if (key == .shift or key == .ctrl or key == .alt or key == .super) return;
    ui.beginKey();
    if (ui.paneModal()) {
        // the pane modes take the next key whoever else might: it is not typed, and not a shortcut
        _ = try ui.paneKey(gpa, rt, paneKeyOf(key, char, mods));
    } else if (mods.ctrl and key == .q) {
        try ui.requestQuit(gpa, rt);
    } else if (ui.modal()) {
        // text reaches a picker or the prompt as `.text` events (`handleText`); these are the keys that are not text
        if (nav(key, mods)) |n| _ = try ui.modalKey(gpa, rt, n);
    } else if (ui.chord.active()) {
        // after the leader: a letter walks the tree; the rest is the chord's navigation, or it leaves the chord
        if (letterOf(key, char)) |letter| {
            try ui.chordLetter(gpa, rt, letter);
        } else if (nav(key, mods)) |n| {
            if (!try ui.chordNav(gpa, rt, n)) ui.chord.cancel();
        } else {
            ui.chord.cancel();
        }
    } else if (ui.completing(rt) and try ui.completionKey(gpa, rt, nav(key, mods) orelse .{ .text = "" })) {
        // the completion list took the key
    } else if (ui.hover_visible and hoverKey(ui, key, mods)) {
        // the hover box took the key
    } else if (mods.alt and !mods.ctrl and !mods.shift and key == .w) {
        try ui.paneModeBegin(gpa);
    } else if (mods.alt and !mods.ctrl and !mods.shift and key == .b) {
        try ui.bufferModeBegin(gpa);
    } else if (isLeader(key, mods)) {
        ui.chord.begin();
    } else if (mods.alt and !mods.ctrl and !mods.shift and key == .n1) {
        try ui.paneAction(gpa, rt, .{ .dock_toggle = .left });
    } else if (mods.alt and !mods.ctrl and !mods.shift and key == .n2) {
        try ui.paneAction(gpa, rt, .{ .dock_toggle = .right });
    } else if (mods.alt and !mods.ctrl and !mods.shift and key == .n3) {
        try ui.paneAction(gpa, rt, .{ .dock_toggle = .bottom });
    } else if (mods.alt and !mods.ctrl and mods.shift and key == .n1) {
        try ui.paneAction(gpa, rt, .{ .dock_send = .left });
    } else if (mods.alt and !mods.ctrl and mods.shift and key == .n2) {
        try ui.paneAction(gpa, rt, .{ .dock_send = .right });
    } else if (mods.alt and !mods.ctrl and mods.shift and key == .n3) {
        try ui.paneAction(gpa, rt, .{ .dock_send = .bottom });
    } else if (mods.ctrl and key == .space) {
        try ui.complete(gpa, rt);
    } else if (mods.ctrl and key == .s) {
        try ui.save(gpa, rt);
    } else if (mods.ctrl and key == .o) {
        try ui.openFilePicker(gpa, rt);
    } else if (mods.ctrl and key == .f) {
        try ui.openFind(gpa, rt);
    } else if (mods.ctrl and key == .r) {
        try ui.openReplace(gpa, rt, false);
    } else if (mods.ctrl and key == .p) {
        try ui.runBinding(gpa, rt, .{ .shell = if (mods.shift) .palette else .quick_open });
    } else if (mods.ctrl and key == .g) {
        try ui.runBinding(gpa, rt, .{ .shell = .goto_line });
    } else if (mods.alt and !mods.ctrl and !mods.shift and key == .p) {
        try ui.runBinding(gpa, rt, .{ .shell = .palette });
    } else if (key == .f1) {
        try ui.runBinding(gpa, rt, .{ .shell = .palette });
    } else if (key == .f12) {
        try ui.language(gpa, rt, .definition);
    } else if (mods.alt and mods.ctrl and key == .left) {
        try ui.language(gpa, rt, .back);
    } else if (mods.alt and !mods.ctrl and !mods.shift and paneDirOf(key) != null) {
        try ui.paneAction(gpa, rt, .{ .focus = paneDirOf(key).? });
    } else if (key == .f9) {
        try ui.debug(gpa, rt, .breakpoint);
    } else if (key == .f5) {
        try ui.debug(gpa, rt, if (mods.shift) .stop else .run);
    } else if (key == .f10) {
        try ui.debug(gpa, rt, .next);
    } else if (key == .f11) {
        try ui.debug(gpa, rt, if (mods.shift) .step_out else .step_in);
    } else if (key == .f3) {
        const step: editor.Command = if (mods.shift) .search_previous else .search_next;
        if (rt.available(step)) try rt.run(step);
    } else if (key == .escape and ui.agentOwnsKeys() and try ui.agentEscape(gpa, rt)) {
        // Esc stopped the agent's turn
    } else if (key == .escape and try ui.escape(gpa, rt)) {
        // Esc ended the search; the carets are left alone
    } else if (ui.debugOwnsKeys()) {
        // The debug pane is in the focused dock: its keys are the pane's (its letters arrive as text, `handleText`), the rest goes nowhere
        if (debugKeyOf(key, mods)) |k| try ui.debugKey(gpa, rt, k, ui.debug_rows);
    } else if (ui.treeOwnsKeys()) {
        // The files tree is in the focused dock (its letters arrive as text, `handleText`)
        if (treeKeyOf(key, mods)) |k| try ui.treeKey(gpa, rt, k, ui.tree_rows);
    } else if (ui.diffOwnsKeys()) {
        // The diff pane is in the focused dock (its letters arrive as text, `handleText`)
        if (diffKeyOf(key, mods)) |k| try ui.diffKey(gpa, rt, k, ui.diff_rows);
    } else if (ui.agentOwnsKeys()) {
        // The agent pane is in the focused dock: Enter sends the prompt, Backspace edits it, the page keys scroll the thread; typed text arrives as text (`handleText`)
        if (mods.ctrl and key == .v) {
            if (ui.clipboard.get(gpa)) |text| {
                defer gpa.free(text);
                ui.agentText(text);
            }
        } else if (agentKeyOf(key, mods)) |k| try ui.agentKey(gpa, rt, k, ui.agent_cols, ui.agent_rows);
    } else if (ui.dockFocused() != null) {
        // A dock has the focus and docks are empty: typing, Enter, Backspace, Delete and a paste go nowhere. The leader, the palette, the
        // Alt chords above and Esc still work (a click in a pane, or Esc, gives the focus back).
    } else if (mods.ctrl and key == .c) {
        try ui.copy(gpa, rt);
    } else if (mods.ctrl and key == .x) {
        try ui.cut(gpa, rt);
    } else if (mods.ctrl and key == .v) {
        try ui.paste(gpa, rt);
    } else if (command(key, mods)) |cmd| {
        try rt.run(cmd);
    }
}

/// The keys a picker or the prompt understands, from gris's.
fn nav(key: gris.Key, mods: gris.Mods) ?keymap.Ui.Nav {
    if (mods.alt) return switch (key) {
        .c => .toggle_case,
        .w => .toggle_word,
        .r => .toggle_regex,
        else => null,
    };
    if (mods.ctrl) return switch (key) {
        .a => .home,
        .e => .end,
        .u => .kill_line,
        else => null,
    };
    return switch (key) {
        .escape => .escape,
        .tab => .tab,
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
/// The pane's key for a window key, or null (its letters, `a` and `e`, come as text).
fn debugKeyOf(key: gris.Key, mods: gris.Mods) ?keymap.debug_pane.Key {
    if (mods.alt or mods.ctrl) return null;
    return switch (key) {
        .up => .up,
        .down => .down,
        .left => .left,
        .right => .right,
        .page_up => .page_up,
        .page_down => .page_down,
        .home => .home,
        .end => .end,
        .tab => if (mods.shift) .prev_section else .next_section,
        .enter => .enter,
        .delete => .delete,
        else => null,
    };
}

/// The agent pane's key for a window key, or null: Enter, Backspace, Ctrl+U (clear the prompt), the page keys, End and Ctrl+C (stop the turn). Printable keys are text.
fn agentKeyOf(key: gris.Key, mods: gris.Mods) ?keymap.agent_pane.Key {
    if (mods.alt) return null;
    if (mods.ctrl) return switch (key) {
        .u => .clear,
        .c => .cancel,
        else => null,
    };
    return switch (key) {
        .enter => .enter,
        .backspace => .backspace,
        .page_up => .page_up,
        .page_down => .page_down,
        .end => .end,
        else => null,
    };
}

/// The diff pane's key for a window key, or null (its letters, `n`, `p` and `r`, come as text).
fn diffKeyOf(key: gris.Key, mods: gris.Mods) ?keymap.diff_pane.Key {
    if (mods.alt or mods.ctrl) return null;
    return switch (key) {
        .up => .up,
        .down => .down,
        .page_up => .page_up,
        .page_down => .page_down,
        .home => .home,
        .end => .end,
        .enter => .enter,
        else => null,
    };
}

/// A platform may report text for keys that are not typing: Delete as DEL (0x7f), Backspace as BS, Escape as ESC. Those keys are
/// handled as keys; as text they would insert the control character (drawn as a replacement glyph). Tab, LF and CR stay text.
fn isControlText(cp: u21) bool {
    if (cp == '\t' or cp == '\n' or cp == '\r') return false;
    return cp < 0x20 or (cp >= 0x7f and cp < 0xa0);
}

test "control codepoints reported as text are not typing" {
    try std.testing.expect(isControlText(0x7f));
    try std.testing.expect(isControlText(0x08));
    try std.testing.expect(isControlText(0x1b));
    try std.testing.expect(!isControlText('a'));
    try std.testing.expect(!isControlText('\t'));
    try std.testing.expect(!isControlText(0x00e9));
}

fn handleText(gpa: std.mem.Allocator, rt: *editor.Runtime, ui: *keymap.Ui, cp: u21) !void {
    if (ui.chord.active()) return;
    if (isControlText(cp)) return;
    var utf8: [4]u8 = undefined;
    const n = std.unicode.utf8Encode(cp, &utf8) catch return;
    if (ui.modal()) {
        _ = try ui.modalKey(gpa, rt, .{ .text = utf8[0..n] });
    } else if (ui.debugOwnsKeys()) {
        if (keymap.debug_pane.charKey(cp)) |k| try ui.debugKey(gpa, rt, k, ui.debug_rows);
    } else if (ui.treeOwnsKeys()) {
        if (keymap.files_pane.Pane.charKey(cp)) |k| try ui.treeKey(gpa, rt, k, ui.tree_rows);
    } else if (ui.diffOwnsKeys()) {
        if (keymap.diff_pane.charKey(cp)) |k| try ui.diffKey(gpa, rt, k, ui.diff_rows);
    } else if (ui.agentOwnsKeys()) {
        // a typed `y`, `a` or `n` answers the agent's question while it asks; anything else is the prompt's text
        if (!try ui.agentAnswerKey(gpa, rt, utf8[0..n])) ui.agentText(utf8[0..n]);
    } else if (ui.dockFocused() != null) {
        // A dock takes no text (it holds nothing yet): a printable key or a paste reaches no buffer.
    } else {
        try rt.run(.{ .insert = utf8[0..n] });
    }
}

/// Where a list ends: the bottom of the pane's area, its bar included (the list covers the lowest pane's bar and ends just above the window's bar).
fn overlayBottom(lay: Layout) f32 {
    return lay.status.y + lay.status.h;
}

/// How many rows of the shell's text height the list may take: the pane's area, its bar included.
fn overlayFitFor(bottom: f32, line_h: f32) usize {
    if (line_h <= 0) return 0; // a face with no metrics: no row fits, rather than a division that cannot become an integer
    return @intFromFloat(@max(0, @floor(bottom / line_h)));
}

/// `overlayFitFor` for a layout whose two faces are the same: the tests that use one font.
fn overlayFit(lay: Layout) usize {
    return overlayFitFor(overlayBottom(lay), lay.line_h);
}

/// How many of the buffer's text rows (from the bottom of the text area) a list `list_h` pixels high covers: the caret is kept above them.
fn overlayReserved(lay: Layout, list_h: f32) usize {
    if (list_h <= 0 or lay.line_h <= 0) return 0;
    const top = overlayBottom(lay) - list_h;
    const covered = lay.text.h - top;
    return if (covered > 0) @intFromFloat(@ceil(covered / lay.line_h)) else 0;
}

/// The list at the bottom of the panes' area (`ui.overlay`): the which-key list, the buffer picker, the file picker or the fuzzy list.
/// A popup (`palette.popup`) bottom-aligned above the status bar with a header bar (`palette.status`); then the rows, from `ov.first`,
/// the selected one on `palette.selection`, a `.dim` row in `palette.dim`, an `.emphasis` row in `palette.caret`, the rest `palette.text`,
/// each row's detail two spaces after the text in `palette.dim`; with no rows, the note `ov.empty` on the first row after the header,
/// in `palette.dim`. The rows scroll so the selected one is shown. Height: the rows plus the header, at most the text area's.
fn drawOverlay(canvas: *gris.Canvas, font: *gris.Font, pal: *const theme.Palette, ov: keymap.overlay.Overlay, lay: Layout, w: f32, tab_width: u8) void {
    const line_h = metrics(font).line_height;
    const fit = overlayFitFor(overlayBottom(lay), line_h);
    const rows = ov.height(fit);
    if (rows == 0) return; // no room even for the header
    const height = @as(f32, @floatFromInt(rows)) * line_h;
    const top = overlayBottom(lay) - height;
    canvas.rect(.{ .x = 0, .y = top, .w = w, .h = height }, .{ .fill = pal.popup });
    const bar: gris.Rect = .{ .x = 0, .y = top, .w = w, .h = line_h };
    canvas.rect(bar, .{ .fill = pal.status });
    drawText(canvas, font, ov.header, bar, false, pal.text);
    if (rows == 1) return; // the header fills the area: no room for a row or the note
    if (ov.rows.len == 0) {
        drawText(canvas, font, ov.empty, .{ .x = 0, .y = top + line_h, .w = w, .h = line_h }, false, pal.dim);
        return;
    }
    const visible = rows - 1;
    const first = ov.first(visible);
    const cw = metrics(font).cell_width;
    for (ov.rows[first..], first..) |row, i| {
        const r = i - first;
        if (r >= visible) break;
        const row_rect: gris.Rect = .{ .x = 0, .y = top + @as(f32, @floatFromInt(r + 1)) * line_h, .w = w, .h = line_h };
        const selected = ov.selected != null and ov.selected.? == i;
        if (selected) canvas.rect(row_rect, .{ .fill = pal.selection });
        const color: gris.Color = if (selected) pal.text else switch (row.style) {
            .normal => pal.text,
            .dim => pal.dim,
            .emphasis => pal.caret,
        };
        drawText(canvas, font, row.text, row_rect, false, color);
        if (row.detail.len > 0) {
            const cells = editor.cellOf(row.text, row.text.len, editor.clampTabWidth(tab_width));
            const detail_x = row_rect.x + @as(f32, @floatFromInt(cells + 2)) * cw;
            drawText(canvas, font, row.detail, .{ .x = detail_x, .y = row_rect.y, .w = @max(0, row_rect.x + row_rect.w - detail_x), .h = row_rect.h }, false, pal.dim);
        }
    }
}

/// The completion list: a box under the word being completed (or above it when there is no room below), one row per entry, the selected
/// row highlighted. Geometry (the tests check it): the box's left edge is where the word starts, `lay.text.x + completion_cell * lay.cell_w`
/// (the buffer's cell); its first row is the row below the word's line, `(completion_line - snap.top + 1)` buffer rows from the top of the text
/// area (when that and the rows after it do not fit above `lay.text.h`, the box is put above the word's line instead, ending where that line
/// starts). Its text is the shell's: a row is one `line_height` of `font` high, its width is `(longest + 2) * cell_width` where `longest` is the
/// longest row text in characters: the label, then, when there is a detail, two spaces and the detail; clipped to the window's right edge. The
/// box is `palette.popup`; the selected row (`snap.completion_selected`) is `palette.selection`; the text is `palette.text` (the detail
/// `palette.dim`), one shell `cell_width` in from the left edge.
fn drawCompletion(canvas: *gris.Canvas, font: *gris.Font, pal: *const theme.Palette, snap: *const editor.Snapshot, lay: Layout, w: f32) void {
    const rows = snap.completion_rows;
    if (rows.len == 0) return;
    const m = metrics(font);

    // The widest row's text in characters: the label, then two spaces and the detail when there is one.
    var longest: usize = 0;
    for (rows) |row| {
        const label_len = std.unicode.utf8CountCodepoints(row.label) catch row.label.len;
        const detail_len = std.unicode.utf8CountCodepoints(row.detail) catch row.detail.len;
        longest = @max(longest, label_len + if (row.detail.len > 0) 2 + detail_len else 0);
    }

    const x = lay.text.x + @as(f32, @floatFromInt(snap.completion_cell)) * lay.cell_w;
    const width = @min(@as(f32, @floatFromInt(longest + 2)) * m.cell_width, @max(0, w - x));
    const height = @as(f32, @floatFromInt(rows.len)) * m.line_height;

    // Below the word's line, or above it (ending where that line starts) when the rows do not fit below.
    const line = if (snap.completion_line >= snap.top) snap.completion_line - snap.top else 0;
    const word_y = @as(f32, @floatFromInt(line)) * lay.line_h;
    const below_y = word_y + lay.line_h;
    const y = if (below_y + height > lay.text.h) @max(0, word_y - height) else below_y;

    canvas.rect(.{ .x = x, .y = y, .w = width, .h = height }, .{ .fill = pal.popup });

    for (rows, 0..) |row, i| {
        const r: gris.Rect = .{ .x = x, .y = y + @as(f32, @floatFromInt(i)) * m.line_height, .w = width, .h = m.line_height };
        if (i == snap.completion_selected) canvas.rect(r, .{ .fill = pal.selection });
        const text_x = r.x + m.cell_width;
        drawText(canvas, font, row.label, .{ .x = text_x, .y = r.y, .w = @max(0, r.x + r.w - text_x), .h = r.h }, false, pal.text);
        if (row.detail.len > 0) {
            const label_len = std.unicode.utf8CountCodepoints(row.label) catch row.label.len;
            const detail_x = text_x + @as(f32, @floatFromInt(label_len + 2)) * m.cell_width;
            drawText(canvas, font, row.detail, .{ .x = detail_x, .y = r.y, .w = @max(0, r.x + r.w - detail_x), .h = r.h }, false, pal.dim);
        }
    }
}

/// One line of text in `r`, centered vertically, aligned to its left or right edge.
/// The background of the line the debugger is stopped at (`snap_row.execution`), over the current-line tint, from the gutter's edge to the
/// window's right edge, in `palette.execution_line`; nothing for any other row. `r` is the row's rectangle (`lay.lineRect`), `w` the window's width.
fn drawExecutionLine(canvas: *gris.Canvas, pal: *const theme.Palette, lay: Layout, r: gris.Rect, snap_row: editor.Row, w: f32) void {
    if (!snap_row.execution) return;
    canvas.rect(.{ .x = lay.gutter_w, .y = r.y, .w = w - lay.gutter_w, .h = r.h }, .{ .fill = pal.execution_line });
}

/// The side of a gutter mark: the row's height over `divisor`, and never wider than 0.9 of a cell, so the mark stays inside the first cell of the gutter and
/// the line number (right-aligned, at least three digits, starting at the second cell) never reaches it, however many digits the numbers have.
fn markSide(font: *gris.Font, r: gris.Rect, divisor: f32) f32 {
    return @min(r.h / divisor, metrics(font).cell_width * 0.9);
}

/// The marks in the gutter for one row: a breakpoint (`snap_row.breakpoint`) is a filled square of side `r.h / 2`, centered vertically in the
/// row and horizontally in the middle of the gutter's first cell, in `palette.breakpoint`; one the adapter could not place
/// (`snap_row.breakpoint_unverified`) is a ring of the same size and colour instead. The line the debugger is stopped at
/// (`snap_row.execution`) gets the same square in `palette.execution_mark`, over the breakpoint's if it has one. A line with a diagnostic and
/// no debugger mark gets a smaller square (`r.h / 3`) in the diagnostic's colour, in the same place. Nothing for other rows.
fn drawLineMarks(canvas: *gris.Canvas, font: *gris.Font, pal: *const theme.Palette, r: gris.Rect, snap_row: editor.Row) void {
    if (!snap_row.breakpoint and !snap_row.execution and snap_row.user_mark) {
        // a user mark: a small flag (a triangle pointing right) in the first cell, in the information colour
        var buf: [512]u8 align(8) = undefined;
        var fixed = std.heap.FixedBufferAllocator.init(&buf);
        const alloc = fixed.allocator();
        var path: gris.Path = .{};
        defer path.deinit(alloc);
        const side = markSide(font, r, 2);
        const x = metrics(font).cell_width / 2 - side / 2;
        const y = r.y + r.h / 2 - side / 2;
        if (snap_row.agent_mark) {
            // an agent's mark: a diamond, in its own colour, so it is not taken for the person's flag
            const mid = x + side / 2;
            path.moveTo(alloc, mid, y) catch return;
            path.lineTo(alloc, x + side, y + side / 2) catch return;
            path.lineTo(alloc, mid, y + side) catch return;
            path.lineTo(alloc, x, y + side / 2) catch return;
            path.close(alloc) catch return;
            canvas.fillPath(&path, pal.syntax_keyword); // the keyword hue (purple): a colour no other gutter mark has, kept readable by every theme
            return;
        }
        path.moveTo(alloc, x, y) catch return;
        path.lineTo(alloc, x + side, y + side / 2) catch return;
        path.lineTo(alloc, x, y + side) catch return;
        path.close(alloc) catch return;
        canvas.fillPath(&path, pal.diag_info);
        return;
    }
    if (!snap_row.breakpoint and !snap_row.execution) {
        const kind = keymap.status.strongestDiagnostic(snap_row.decorations) orelse return;
        const side = markSide(font, r, 3);
        const small: gris.Rect = .{ .x = metrics(font).cell_width / 2 - side / 2, .y = r.y + r.h / 2 - side / 2, .w = side, .h = side };
        canvas.rect(small, .{ .fill = switch (kind) {
            .diagnostic_error => pal.diag_error,
            .diagnostic_warning => pal.diag_warning,
            else => pal.diag_info,
        } });
        return;
    }
    const side = markSide(font, r, 2);
    const mark: gris.Rect = .{
        .x = metrics(font).cell_width / 2 - side / 2,
        .y = r.y + r.h / 2 - side / 2,
        .w = side,
        .h = side,
    };
    if (snap_row.breakpoint) {
        if (snap_row.breakpoint_unverified) {
            canvas.rect(mark, .{ .stroke = pal.breakpoint, .radius = side / 2, .stroke_width = 1 });
        } else switch (snap_row.breakpoint_kind) {
            .plain => canvas.rect(mark, .{ .fill = pal.breakpoint }),
            // a diamond: filled for a conditional breakpoint, an outline for a logpoint
            .conditional, .log => {
                var buf: [512]u8 align(8) = undefined;
                var fixed = std.heap.FixedBufferAllocator.init(&buf);
                const alloc = fixed.allocator();
                var path: gris.Path = .{};
                defer path.deinit(alloc);
                const cx = mark.x + mark.w / 2;
                const cy = mark.y + mark.h / 2;
                path.moveTo(alloc, cx, mark.y) catch return;
                path.lineTo(alloc, mark.x + mark.w, cy) catch return;
                path.lineTo(alloc, cx, mark.y + mark.h) catch return;
                path.lineTo(alloc, mark.x, cy) catch return;
                path.close(alloc) catch return;
                if (snap_row.breakpoint_kind == .conditional) canvas.fillPath(&path, pal.breakpoint) else canvas.strokePath(&path, 1.5, pal.breakpoint);
            },
        }
    }
    if (snap_row.execution) canvas.rect(mark, .{ .fill = pal.execution_mark });
}

/// The change bar in the gutter's last columns (`snap_row.change`): added and modified are a 3 px vertical bar over the row's height, in
/// `palette.vcs_added` and `palette.vcs_modified`; removed is an 8 px wide, 3 px high bar at the top of the row, in `palette.vcs_removed`. Its
/// right edge is the gutter's right edge, so it stays clear of the breakpoint dot (in the first cell) and of the text (which starts past the
/// gutter). Nothing for a line that is as committed.
fn drawChangeBar(canvas: *gris.Canvas, pal: *const theme.Palette, lay: Layout, r: gris.Rect, snap_row: editor.Row) void {
    switch (snap_row.change) {
        .none => {},
        .added, .modified => canvas.rect(.{ .x = lay.gutter_w - 3, .y = r.y, .w = 3, .h = r.h }, .{
            .fill = if (snap_row.change == .added) pal.vcs_added else pal.vcs_modified,
        }),
        .removed => canvas.rect(.{ .x = lay.gutter_w - 8, .y = r.y, .w = 8, .h = 3 }, .{ .fill = pal.vcs_removed }),
    }
}

/// The hover box at `view.spot` (cells and rows of the text area, counted in the shell's cells and rows): a cell of padding on each side,
/// `palette.popup` behind, the lines in `palette.text` with the shell's face; when the text is longer than the box, a thin bar at the right edge
/// of the box, its size and place from `first`, `lines.len` and `total`.
fn drawHover(canvas: *gris.Canvas, font: *gris.Font, pal: *const theme.Palette, view: keymap.hover.View, lay: Layout) void {
    const spot = view.spot;
    if (spot.w == 0 or spot.h == 0) return;
    const m = metrics(font);
    const x = lay.text.x + @as(f32, @floatFromInt(spot.x)) * m.cell_width;
    const y = @as(f32, @floatFromInt(spot.y)) * m.line_height;
    const width = @as(f32, @floatFromInt(spot.w)) * m.cell_width;
    const height = @as(f32, @floatFromInt(spot.h)) * m.line_height;
    canvas.rect(.{ .x = x, .y = y, .w = width, .h = height }, .{ .fill = pal.popup });
    for (view.lines, 0..) |line, i| {
        const r: gris.Rect = .{
            .x = x + m.cell_width,
            .y = y + @as(f32, @floatFromInt(i)) * m.line_height,
            .w = @max(0, width - 2 * m.cell_width),
            .h = m.line_height,
        };
        drawText(canvas, font, line, r, false, pal.text);
    }
    if (view.total > view.lines.len) {
        const bar_w = @max(@as(f32, 2), m.cell_width / 6);
        const bar_h = @max(m.line_height, height * @as(f32, @floatFromInt(view.lines.len)) / @as(f32, @floatFromInt(view.total)));
        const room = height - bar_h;
        const hidden = view.total - view.lines.len;
        const bar_y = y + room * @as(f32, @floatFromInt(view.first)) / @as(f32, @floatFromInt(hidden));
        canvas.rect(.{ .x = x + width - bar_w, .y = bar_y, .w = bar_w, .h = bar_h }, .{ .fill = pal.dim });
    }
}

/// `textAt`, except that box and block characters fill a cell as wide as their advance and `h` high from `top`.
fn drawString(canvas: *gris.Canvas, font: *gris.Font, s: []const u8, x: f32, top: f32, h: f32, baseline: f32, color: gris.Color) void {
    var it = (std.unicode.Utf8View.init(s) catch return).iterator();
    var pen = x;
    var plain: usize = 0; // where the run of font characters not yet drawn starts, and its pen
    var plain_x = x;
    while (it.nextCodepoint()) |cp| {
        const advance = font.advanceOf(cp);
        if (cell_art.handles(cp)) {
            const start = it.i - (std.unicode.utf8CodepointSequenceLength(cp) catch unreachable);
            if (start > plain) canvas.textAt(font, s[plain..start], plain_x, baseline, color);
            _ = cell_art.draw(canvas, cp, pen, top, advance, h, color);
            plain = it.i;
            plain_x = pen + advance;
        }
        pen += advance;
    }
    if (plain < s.len) canvas.textAt(font, s[plain..], plain_x, baseline, color);
}

fn drawText(canvas: *gris.Canvas, font: *gris.Font, s: []const u8, r: gris.Rect, right: bool, color: gris.Color) void {
    const m = metrics(font);
    const baseline = r.y + (r.h - (m.ascent + m.descent)) / 2 + m.ascent;
    const x = if (right) r.x + r.w - font.measure(s) else r.x;
    drawString(canvas, font, s, x, r.y, r.h, baseline, color);
}

/// Lays the view out for this window and brings the snapshot up to date: the rows that fit, and one more that shows
/// in part. The gutter's width depends on the number of lines, which the snapshot knows, so the rows are counted first;
/// and the text area's width in cells is what lets the view follow the caret sideways, so the snapshot is built again
/// once the layout is known (cheap when nothing else moved).
fn refresh(rt: *editor.Runtime, snap: *editor.Snapshot, font: *gris.Font, w: f32, h: f32) !Layout {
    return refreshRowsWith(rt, snap, font, font, w, h, 0);
}

/// `refresh` with the two faces: the rows and the columns the core is told are the buffer's, the pane's bar the shell's.
fn refreshRowsWith(rt: *editor.Runtime, snap: *editor.Snapshot, buffer: *gris.Font, shell: *gris.Font, w: f32, h: f32, reserved: usize) !Layout {
    const probe = Layout.computeWith(w, h, metrics(buffer), metrics(shell), 1);
    const fit: usize = @intFromFloat(@max(1, @floor(probe.text.h / probe.line_h)));
    const visible: usize = @max(1, fit -| reserved);
    _ = try rt.snapshot(snap, visible, 1);
    const lay = Layout.computeWith(w, h, metrics(buffer), metrics(shell), snap.total_lines);
    const cols: usize = @intFromFloat(@max(0, @floor(lay.text.w / lay.cell_w)));
    rt.setViewWidth(cols);
    _ = try rt.snapshot(snap, visible, 1);
    return lay;
}

/// One window with one pane: everything the window draws is that pane's (the original look: no gap, no border).
/// `refresh` for any view that has a pane (its own scroll and carets), in the room of `w` by `h`, with the two faces.
fn refreshViewWith(rt: *editor.Runtime, snap: *editor.Snapshot, view: editor.ViewId, buffer: *gris.Font, shell: *gris.Font, w: f32, h: f32) !Layout {
    return refreshViewRowsWith(rt, snap, view, buffer, shell, w, h, 0);
}

/// `refreshViewWith` for a pane with a list over its bottom `reserved` rows: the snapshot fits the rows above the list.
fn refreshViewRowsWith(rt: *editor.Runtime, snap: *editor.Snapshot, view: editor.ViewId, buffer: *gris.Font, shell: *gris.Font, w: f32, h: f32, reserved: usize) !Layout {
    const probe = Layout.computeWith(w, h, metrics(buffer), metrics(shell), 1);
    const fit: usize = @intFromFloat(@max(1, @floor(probe.text.h / probe.line_h)));
    const visible: usize = @max(1, fit -| reserved);
    _ = try rt.snapshotOf(view, snap, visible, 1);
    const lay = Layout.computeWith(w, h, metrics(buffer), metrics(shell), snap.total_lines);
    const cols: usize = @intFromFloat(@max(0, @floor(lay.text.w / lay.cell_w)));
    rt.setViewWidthOf(view, cols);
    _ = try rt.snapshotOf(view, snap, visible, 1);
    return lay;
}

fn desktopDraw(canvas: *gris.Canvas, buffer: *gris.Font, shell: *gris.Font, pal: *const theme.Palette, rt: *editor.Runtime, snap: *editor.Snapshot, ui: *keymap.Ui, frame: std.mem.Allocator, w: f32, h: f32) !void {
    const body: gris.Rect = .{ .w = w, .h = h };
    const shell_line_h = metrics(shell).line_height;
    const pane = panesBody(body, shell_line_h);
    const probe = Layout.computeWith(pane.w, pane.h, metrics(buffer), metrics(shell), 1);
    const fit = @max(1, overlayFitFor(overlayBottom(probe), shell_line_h));
    const ov = try ui.overlay(frame, rt);
    const list_h = if (ov) |o| @as(f32, @floatFromInt(o.height(fit))) * shell_line_h else 0;
    const reserved = overlayReserved(probe, list_h);
    const lay = try refreshRowsWith(rt, snap, buffer, shell, pane.w, pane.h, reserved);
    canvas.rect(body, .{ .fill = pal.window }); // the window's own colour, which shows behind the global bar
    canvas.pushClip(pane);
    try drawContent(canvas, buffer, shell, pal, rt, snap, ui, frame, lay, pane.w, pane.h, true);
    // the pane's bar, then the list (over it), then the window's bar: the prompt takes the window's row, the list stays above it
    drawBar(canvas, shell, pal, snap, lay, true);
    if (ov) |o| drawOverlay(canvas, shell, pal, o, lay, pane.w, snap.tab_width);
    canvas.popClip();
    if (ui.prompt.open) drawPromptRow(canvas, shell, pal, ui, snap, body, shell_line_h) else drawGlobalBar(canvas, shell, pal, ui, snap, body, shell_line_h);
}

/// A pane's text area: the background, the gutter, the rows with their selections, marks and carets, and, in the pane that has the focus, the completion list and the
/// hover box. In a window of its own `w` and `h` are the window's; in a split they are the pane's, with the canvas translated to its corner. The rows, gutter, marks,
/// carets and selections are drawn in `buffer`; the completion list and the hover box in `shell`.
fn drawContent(canvas: *gris.Canvas, buffer: *gris.Font, shell: *gris.Font, pal: *const theme.Palette, rt: *editor.Runtime, snap: *editor.Snapshot, ui: *keymap.Ui, frame: std.mem.Allocator, lay: Layout, w: f32, h: f32, focused: bool) !void {
    _ = rt;
    const chord = &ui.chord;
    const pos = snap.position;
    const cur_line = pos.line;

    canvas.rect(.{ .w = w, .h = h }, .{ .fill = pal.bg });
    canvas.rect(.{ .w = lay.gutter_w, .h = lay.text.h }, .{ .fill = pal.gutter });

    var num: [16]u8 = undefined;
    for (snap.rows(), 0..) |snap_row, row| {
        const n = snap_row.line;
        const r = lay.lineRect(row);
        if (n == cur_line) canvas.rect(.{ .x = lay.gutter_w, .y = r.y, .w = w - lay.gutter_w, .h = r.h }, .{ .fill = pal.current_line });
        drawExecutionLine(canvas, pal, lay, r, snap_row, w);
        drawChangeBar(canvas, pal, lay, r, snap_row);
        const label = std.fmt.bufPrint(&num, "{d}", .{n + 1}) catch "";
        drawText(canvas, buffer, label, .{ .y = r.y, .w = lay.gutter_w - metrics(buffer).cell_width, .h = r.h }, true, if (n == cur_line) pal.text_bright else pal.dim);
        drawLineMarks(canvas, buffer, pal, r, snap_row);
        for (snap_row.ranges) |range| {
            if (snap_row.cell(range.end) <= snap_row.left) continue; // wholly left of the view
            const x0 = cellX(buffer, r, snap_row.col(range.start));
            const x1 = cellX(buffer, r, snap_row.col(range.end));
            canvas.rect(.{ .x = x0, .y = r.y, .w = @max(x1 - x0, 1), .h = r.h }, .{ .fill = pal.selection });
        }
        if (snap_row.newline_selected) {
            // the selected newline: one cell after the text (an empty line shows it too), unless the view is already past it
            const end_col = snap_row.col(snap_row.text.len);
            const x0 = cellX(buffer, r, end_col);
            canvas.rect(.{ .x = x0, .y = r.y, .w = cellX(buffer, r, end_col + 1) - x0, .h = r.h }, .{ .fill = pal.selection });
        }
        drawRowText(canvas, buffer, pal, snap_row, r);
        for (snap_row.carets) |at| drawCaret(canvas, buffer, snap_row, r, at, pal.caret_extra);
        if (snap_row.primary) |at| drawCaret(canvas, buffer, snap_row, r, at, pal.caret);
    }

    if (!focused) return;
    if (snap.completion_open and !ui.modal() and !chord.active()) drawCompletion(canvas, shell, pal, snap, lay, w);

    // the hover box: after the text, before the status bar and the lists; a list, the prompt or the completion list wins
    var hovered = false;
    if (!ui.modal() and !chord.active() and !snap.completion_open) {
        const m = metrics(shell);
        var caret: ?struct { x: usize, y: usize } = null;
        for (snap.rows(), 0..) |snap_row, row| {
            if (snap_row.primary) |at| {
                // the caret's place in the shell's cells and rows: the box is chrome, drawn in the shell's face
                caret = .{
                    .x = @intFromFloat(@floor(@as(f32, @floatFromInt(snap_row.col(at))) * lay.cell_w / m.cell_width)),
                    .y = @intFromFloat(@floor(@as(f32, @floatFromInt(row)) * lay.line_h / m.line_height)),
                };
                break;
            }
        }
        if (caret) |c| {
            const area_w: usize = @intFromFloat(@max(0, @floor(lay.text.w / m.cell_width)));
            const area_h: usize = @intFromFloat(@max(0, @floor(lay.text.h / m.line_height)));
            if (try ui.hoverView(frame, snap.hover_text, c.x, c.y, area_w, area_h)) |view| {
                drawHover(canvas, shell, pal, view, lay);
                hovered = true;
            }
        }
    }
    if (!hovered) ui.hover_visible = false;
}

/// A pane's status bar, along the bottom of its area: the bar's fill (dimmer without the focus), then only what the pane owns, from
/// `keymap.status.pane`: the name and its marks from the left edge, the place ending at the right edge. When they do not both fit, the left
/// side is cut and the right stays whole. Nothing of the window's (the message, the chord, the branch, the states) is here.
fn drawBar(canvas: *gris.Canvas, font: *gris.Font, pal: *const theme.Palette, snap: *editor.Snapshot, lay: Layout, focused: bool) void {
    canvas.rect(lay.status, .{ .fill = if (focused) pal.status else pal.gutter });
    const row = barRow(lay.status);
    // built in the frame's own scratch, as the rest of the drawing is, so nothing is allocated per frame (a bar too long for it is not drawn)
    var scratch: [4096]u8 align(8) = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&scratch);
    const a = fixed.allocator();
    const measure: FontMeasure = .{ .font = font };
    // `status.pane` counts characters to know what a narrow pane leaves out, and the bar's face is proportional: an average over text
    // like the bar's own, the same every frame so that no field comes and goes with what it says
    const sample = "src/main.zig  12:34  567 lines  Zig  LF  Tab 4  Top";
    const cell = measure.of(sample) / sample.len;
    const width: usize = if (cell > 0 and row.w > 0) @intFromFloat(row.w / cell) else 0;
    const bar = keymap.status.pane(a, snap, width) catch return;
    const placed = placeBar(a, bar, row.x, row.w, measure) catch return;
    for (placed.left) |part| drawText(canvas, font, part.text, .{ .x = part.x, .y = row.y, .w = part.w, .h = row.h }, false, if (focused) toneColor(pal, part.tone) else pal.dim);
    for (placed.right) |part| drawText(canvas, font, part.text, .{ .x = part.x, .y = row.y, .w = part.w, .h = row.h }, false, if (focused) toneColor(pal, part.tone) else pal.dim);
}

/// The window's one bar, at the very bottom of `body`: no fill behind it (the window's colour shows), the words of `keymap.status.global`
/// for the focused pane's snapshot, the left from the left edge and the right ending at the right edge. A tone is only a text colour, badges
/// included: no solid label.
fn drawGlobalBar(canvas: *gris.Canvas, font: *gris.Font, pal: *const theme.Palette, ui: *keymap.Ui, snap: *const editor.Snapshot, body: gris.Rect, line_h: f32) void {
    const rect = globalBar(body, line_h);
    const row = barRow(rect);
    var scratch: [4096]u8 align(8) = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&scratch);
    const a = fixed.allocator();
    var peer_names: [256]u8 = undefined; // who the listener says is attached (an agent's `lcod-mcp`)
    const bar = keymap.status.globalWith(a, snap, ui.message.items, ui.chord.active(), ui.home, ui.listenerStatus(&peer_names)) catch return;
    const placed = placeBar(a, bar, row.x, row.w, FontMeasure{ .font = font }) catch return;
    for (placed.left) |part| drawText(canvas, font, part.text, .{ .x = part.x, .y = row.y, .w = part.w, .h = row.h }, false, toneColor(pal, part.tone));
    for (placed.right) |part| drawText(canvas, font, part.text, .{ .x = part.x, .y = row.y, .w = part.w, .h = row.h }, false, toneColor(pal, part.tone));
}

/// The prompt, in the window's bar's row (it takes the global bar's place).
fn drawPromptRow(canvas: *gris.Canvas, font: *gris.Font, pal: *const theme.Palette, ui: *keymap.Ui, snap: *const editor.Snapshot, body: gris.Rect, line_h: f32) void {
    drawPrompt(canvas, font, pal, ui, snap, barRow(globalBar(body, line_h)));
}

/// The prompt, in `row`: its title, what is typed, and the caret.
fn drawPrompt(canvas: *gris.Canvas, font: *gris.Font, pal: *const theme.Palette, ui: *keymap.Ui, snap: *const editor.Snapshot, row: gris.Rect) void {
    var head_buf: [64]u8 = undefined;
    var title_buf: [96]u8 = undefined;
    const head = std.fmt.bufPrint(&head_buf, "{s}{s}", .{ ui.promptTitle(snap.search, &title_buf), ui.promptGap() }) catch "";
    drawText(canvas, font, head, row, false, pal.dim);
    const text_rect: gris.Rect = .{ .x = row.x + font.measure(head), .y = row.y, .w = row.w, .h = row.h };
    drawText(canvas, font, ui.prompt.text(), text_rect, false, pal.text);
    const cx = text_rect.x + font.measure(ui.prompt.text()[0..ui.prompt.caret]);
    canvas.rect(.{ .x = cx, .y = row.y + 4, .w = 2, .h = @max(0, row.h - 8) }, .{ .fill = pal.caret });
}

/// A tone of a bar as a text colour (nothing is filled behind the global bar's words; a pane's own bar is the caller's fill).
fn toneColor(pal: *const theme.Palette, tone: keymap.status.Tone) gris.Color {
    return switch (tone) {
        .plain => pal.text,
        .name => pal.text_bright,
        .dim => pal.dim,
        .notice, .warn => pal.diag_warning,
        .bad => pal.diag_error,
        .info => pal.diag_info,
        .message => pal.warn,
        .badge_select => pal.badge_select,
        .badge_carets => pal.caret_extra,
        .badge_rec => pal.badge_rec,
        .badge_leader => pal.badge_leader,
        .badge_listen => pal.badge_rec,
    };
}

/// The line and display cell under a pointer.
const Hit = struct { line: usize, cell: usize };

/// The line and display cell a click at `(x, y)` lands on: the cell that covers the point (the editor decides which side of a
/// wide character or a tab it is), counted from the line's start, so the view's left edge is added to the cell the pointer
/// is over.
fn hit(snap: *const editor.Snapshot, font: *gris.Font, w: f32, h: f32, x: f32, y: f32) ?Hit {
    return hitWith(snap, font, font, w, h, x, y);
}

/// `hit` with the two faces: the cells and rows are the buffer's, the bar at the bottom of the pane the shell's.
fn hitWith(snap: *const editor.Snapshot, buffer: *gris.Font, shell: *gris.Font, w: f32, h: f32, x: f32, y: f32) ?Hit {
    const lay = Layout.computeWith(w, h, metrics(buffer), metrics(shell), snap.total_lines);
    if (y >= lay.text.h or y < 0 or snap.rows().len == 0) return null;
    const row = snap.rows()[@min(@as(usize, @intFromFloat(y / lay.line_h)), snap.rows().len - 1)];
    const cell: usize = if (x <= lay.text.x) 0 else @intFromFloat(@floor((x - lay.text.x) / lay.cell_w));
    return .{ .line = row.line, .cell = cell + snap.left };
}

// ---- split panes ----

/// The resize cursor of a divider: a tall one is crossed left to right, a wide one top to bottom.
fn dividerCursor(rect: gris.Rect) gris.Cursor {
    return if (rect.h >= rect.w) .resize_h else .resize_v;
}

/// One snapshot per view that has a pane, kept between frames: a pane's rows, carets and bar are drawn from its own.
const PaneSnaps = struct {
    const Entry = struct { view: editor.ViewId, snap: editor.Snapshot };
    items: std.ArrayList(Entry) = .empty,

    fn find(s: *const PaneSnaps, view: editor.ViewId) ?*editor.Snapshot {
        for (s.items.items) |*e| if (e.view == view) return &e.snap;
        return null;
    }

    fn get(s: *PaneSnaps, gpa: std.mem.Allocator, view: editor.ViewId) !*editor.Snapshot {
        if (s.find(view)) |snap| return snap;
        try s.items.append(gpa, .{ .view = view, .snap = editor.Snapshot.init(gpa) });
        return &s.items.items[s.items.items.len - 1].snap;
    }

    /// Frees the snapshots of views that have no pane any more.
    fn retain(s: *PaneSnaps, gpa: std.mem.Allocator, tiles_: *const panes.Tiles) void {
        _ = gpa;
        var i: usize = 0;
        while (i < s.items.items.len) {
            if (tiles_.paneOf(s.items.items[i].view) != null) {
                i += 1;
                continue;
            }
            var gone = s.items.orderedRemove(i);
            gone.snap.deinit();
        }
    }

    fn clear(s: *PaneSnaps) void {
        for (s.items.items) |*e| e.snap.deinit();
        s.items.clearRetainingCapacity();
    }

    fn deinit(s: *PaneSnaps, gpa: std.mem.Allocator) void {
        s.clear();
        s.items.deinit(gpa);
    }
};

/// The part of a rounded corner a square corner leaves outside the arc, filled with the window's colour: the corner at (`x`, `y`), the arc on the side (`sx`, `sy`) of it.
fn maskCorner(canvas: *gris.Canvas, pal: *const theme.Palette, x: f32, y: f32, r: f32, sx: f32, sy: f32) void {
    if (r < 1) return;
    const k: f32 = 0.5523; // the control distance of a cubic that follows a quarter circle
    var buf: [1024]u8 align(8) = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&buf);
    const alloc = fixed.allocator();
    var path: gris.Path = .{};
    defer path.deinit(alloc);
    path.moveTo(alloc, x, y) catch return;
    path.lineTo(alloc, x + sx * r, y) catch return;
    path.cubicTo(alloc, x + sx * r * (1 - k), y, x, y + sy * r * (1 - k), x, y + sy * r) catch return;
    path.close(alloc) catch return;
    canvas.fillPath(&path, pal.window);
}

/// The shared UI's name for a window dock (the same three).
fn keymapDock(d: tiles.Dock) keymap.panes.Dock {
    return switch (d) {
        .left => .left,
        .right => .right,
        .bottom => .bottom,
    };
}

/// One open dock, in its rectangle: its own surface (`palette.gutter`), rounded and bordered like a pane, with its name in the title strip in the
/// shell's face and `empty` dim in the middle of what is left (a dock holds nothing yet). A dock without the focus is dimmed by `pane_dim`, as a
/// pane without it is.
fn drawDock(
    canvas: *gris.Canvas,
    shell: *gris.Font,
    ui: *keymap.Ui,
    frame: std.mem.Allocator,
    pal: *const theme.Palette,
    r: gris.Rect,
    dock: tiles.Dock,
    focused: bool,
    radius: f32,
    border: f32,
    focus_border: bool,
    dim_percent: u8,
) !void {
    if (r.w <= 0 or r.h <= 0) return;
    // text is drawn at its full length: whatever a row holds stops at the dock's edge, not over the pane beside it
    canvas.pushClip(r);
    defer canvas.popClip();
    canvas.rect(r, .{ .fill = pal.gutter });
    maskCorner(canvas, pal, r.x, r.y, radius, 1, 1);
    maskCorner(canvas, pal, r.x + r.w, r.y, radius, -1, 1);
    maskCorner(canvas, pal, r.x, r.y + r.h, radius, 1, -1);
    maskCorner(canvas, pal, r.x + r.w, r.y + r.h, radius, -1, -1);

    const m = metrics(shell);
    const title_h = tiles.titleHeight(m.line_height);
    // The title strip holds the dock's tabs (the shown one bright, the others dim); a dock with one tab shows just its name.
    const kdock = keymapDock(dock);
    const tabs = ui.dock_tabs.tabs(kdock).slice();
    const shown_panel = ui.dock_tabs.shown(kdock);
    if (tabs.len == 0) {
        const name: []const u8 = switch (dock) {
            .left => "left",
            .right => "right",
            .bottom => "bottom",
        };
        drawText(canvas, shell, name, .{ .x = r.x + 8, .y = r.y, .w = @max(0, r.w - 16), .h = title_h }, false, pal.text_bright);
    } else {
        var x = r.x + 8;
        const geom = &ui.dock_geom[kdock.index()];
        geom.* = .{ .title_h = title_h, .line_h = m.line_height, .tabs = tabs.len };
        for (tabs, 0..) |tab, ti| {
            const label = tab.label();
            const w = @min(shell.measure(label), @max(0, r.x + r.w - 8 - x));
            geom.tab_x[ti] = .{ x - r.x - 8, x - r.x + w + 8 };
            drawText(canvas, shell, label, .{ .x = x, .y = r.y, .w = w, .h = title_h }, false, if (tab == shown_panel) pal.text_bright else pal.dim);
            x += w + 16;
        }
    }
    if (tabs.len == 0) ui.dock_geom[kdock.index()] = .{ .title_h = title_h, .line_h = m.line_height };
    if (shown_panel == .files and ui.panelShown(.files)) {
        try drawFilesPane(canvas, shell, ui, frame, pal, r, title_h, focused);
    } else if (shown_panel == .debug and ui.debugDockShown()) {
        try drawDebugPane(canvas, shell, ui, frame, pal, r, title_h, focused);
    } else if (shown_panel == .diff and ui.diffDockShown()) {
        try drawDiffPane(canvas, shell, ui, frame, pal, r, title_h, focused);
    } else if (shown_panel == .agent and ui.agentDockShown()) {
        try drawAgentPane(canvas, shell, ui, frame, pal, r, title_h, focused);
    } else if (r.h > title_h) {
        const text = "empty";
        const width = @min(shell.measure(text), r.w);
        drawText(canvas, shell, text, .{
            .x = r.x + @max(0, (r.w - width) / 2),
            .y = r.y + title_h,
            .w = width,
            .h = r.h - title_h,
        }, false, pal.dim);
    }
    if (border > 0) {
        const colour = if (focused and focus_border) pal.border_focus else pal.border;
        canvas.rect(r, .{ .stroke = colour, .radius = radius, .stroke_width = border });
    }
    if (!focused and dim_percent > 0) {
        var veil = pal.window;
        veil.a = @intCast(@as(u32, dim_percent) * 255 / 100);
        canvas.rect(r, .{ .fill = veil, .radius = radius });
    }
}

/// The agent pane in the left dock: the thread's rows, the status row (what the agent asks, or that it works) and the prompt row, as the shared model
/// (`keymap.agent_pane`) made them for this dock's size in characters; the caret at the end of the prompt while the dock has the focus. What the person sent is bright, a
/// thought, a note and the status are dim, a tool call takes the diagnostic-info colour, the agent's own text and the prompt are plain.
fn drawAgentPane(canvas: *gris.Canvas, shell: *gris.Font, ui: *keymap.Ui, frame: std.mem.Allocator, pal: *const theme.Palette, r: gris.Rect, title_h: f32, focused: bool) !void {
    const m = metrics(shell);
    const digit = @max(1, shell.measure("0"));
    const rows: usize = @intFromFloat(@max(0, @floor((r.h - title_h) / m.line_height)));
    const cols: usize = @intFromFloat(@max(0, @floor((r.w - 16) / digit)));
    ui.agent_cols = @max(1, cols);
    ui.agent_rows = @max(1, rows);
    const v = (try ui.agentView(frame, cols, rows)) orelse return;
    for (v.lines, 0..) |line, i| {
        if (i >= rows) break;
        const row: gris.Rect = .{ .x = r.x + 8, .y = r.y + title_h + @as(f32, @floatFromInt(i)) * m.line_height, .w = @max(0, r.w - 16), .h = m.line_height };
        const colour = switch (line.tone) {
            .you => pal.text_bright,
            .thought, .note, .status => pal.dim,
            .tool, .header => pal.diag_info,
            .added => pal.vcs_added,
            .removed => pal.vcs_removed,
            .normal, .agent, .prompt => pal.text,
        };
        drawText(canvas, shell, line.text, row, false, colour);
        // the prompt's caret: after `caret_col` characters of the last row, while the dock has the focus
        if (focused and i + 1 == rows and line.tone == .prompt) {
            var end: usize = 0;
            var seen: usize = 0;
            while (end < line.text.len and seen < v.caret_col) : (seen += 1) {
                end += std.unicode.utf8ByteSequenceLength(line.text[end]) catch 1;
            }
            end = @min(end, line.text.len);
            canvas.rect(.{ .x = row.x + shell.measure(line.text[0..end]), .y = row.y + 3, .w = 2, .h = @max(0, row.h - 6) }, .{ .fill = pal.caret });
        }
    }
}

/// The files tree: the rows below the title strip (indent, folder glyph and name, git's mark at the right edge), the cursor's row on a band while the dock has the focus; a
/// changed file takes the version-control colours and a file git ignores is dim. What there is to show is the shared model's (`keymap.files_pane`); this paints it.
fn drawFilesPane(canvas: *gris.Canvas, shell: *gris.Font, ui: *keymap.Ui, frame: std.mem.Allocator, pal: *const theme.Palette, r: gris.Rect, title_h: f32, focused: bool) !void {
    const m = metrics(shell);
    const rows: usize = @intFromFloat(@max(0, @floor((r.h - title_h) / m.line_height)));
    const v = (try ui.treeView(frame, rows)) orelse return;
    if (v.lines.len == 0) {
        drawText(canvas, shell, v.note, .{ .x = r.x + 8, .y = r.y + title_h, .w = @max(0, r.w - 16), .h = m.line_height }, false, pal.dim);
        return;
    }
    const mark_w = shell.measure("M") + 8;
    for (v.lines, 0..) |line, i| {
        const row: gris.Rect = .{ .x = r.x + 4, .y = r.y + title_h + @as(f32, @floatFromInt(i)) * m.line_height, .w = @max(0, r.w - 8), .h = m.line_height };
        if (line.cursor and focused) canvas.rect(row, .{ .fill = pal.current_line });
        // a long name stops short of the mark at the right edge
        const name: gris.Rect = .{ .x = row.x + 4, .y = row.y, .w = @max(0, row.w - 4 - if (line.mark.len > 0) mark_w else 0), .h = row.h };
        canvas.pushClip(name);
        drawText(canvas, shell, line.text, name, false, filesColour(line.tone, pal));
        canvas.popClip();
        if (line.mark.len > 0) {
            drawText(canvas, shell, line.mark, .{ .x = row.x + row.w - mark_w, .y = row.y, .w = mark_w, .h = row.h }, false, filesColour(line.mark_tone, pal));
        }
    }
}

fn filesColour(tone: keymap.files_pane.Tone, pal: *const theme.Palette) gris.Color {
    return switch (tone) {
        .normal => pal.text,
        .folder => pal.text_bright,
        .dim => pal.dim,
        .modified => pal.vcs_modified,
        .added => pal.vcs_added,
        .deleted => pal.vcs_removed,
        .conflicted => pal.vcs_removed,
    };
}

/// The tree's key for a window key, or null: the arrows, Home/End, the page keys and Enter (its letters come as text).
fn treeKeyOf(key: gris.Key, mods: gris.Mods) ?keymap.files_pane.Key {
    if (mods.alt or mods.ctrl) return null;
    return switch (key) {
        .up => .up,
        .down => .down,
        .left => .left,
        .right => .right,
        .page_up => .page_up,
        .page_down => .page_down,
        .home => .home,
        .end => .end,
        .enter => .enter,
        .delete => .delete,
        .f2 => .rename,
        else => null,
    };
}

/// The diff pane in the right dock: the title strip says "diff", the rows below it show the numbers dim, the sign and the text (added green, removed red, a hunk header bright),
/// the cursor's row on a band while the dock has the focus. What there is to show is the shared model's (`keymap.diff_pane`); this paints it.
fn drawDiffPane(canvas: *gris.Canvas, shell: *gris.Font, ui: *keymap.Ui, frame: std.mem.Allocator, pal: *const theme.Palette, r: gris.Rect, title_h: f32, focused: bool) !void {
    const m = metrics(shell);
    const rows: usize = @intFromFloat(@max(0, @floor((r.h - title_h) / m.line_height)));
    ui.diff_rows = @max(1, rows);
    const v = (try ui.diffView(frame, rows)) orelse return;
    if (v.lines.len == 0) {
        drawText(canvas, shell, v.note, .{ .x = r.x + 8, .y = r.y + title_h, .w = @max(0, r.w - 16), .h = m.line_height }, false, pal.dim);
        return;
    }
    const num_w = shell.measure("0000");
    for (v.lines, 0..) |line, i| {
        const row: gris.Rect = .{ .x = r.x + 4, .y = r.y + title_h + @as(f32, @floatFromInt(i)) * m.line_height, .w = @max(0, r.w - 8), .h = m.line_height };
        if (line.cursor and focused) canvas.rect(row, .{ .fill = pal.current_line });
        const colour = switch (line.tone) {
            .normal => pal.text,
            .header => pal.text_bright,
            .added => pal.vcs_added,
            .removed => pal.vcs_removed,
            .dim => pal.dim,
        };
        if (line.sign == '@') {
            drawText(canvas, shell, line.text, .{ .x = row.x + 4, .y = row.y, .w = @max(0, row.w - 8), .h = row.h }, false, colour);
            continue;
        }
        var buf: [8]u8 = undefined;
        const n = if (line.new_line != 0) line.new_line else line.old_line;
        const num = if (line.sign == ' ' and n == 0) "" else std.fmt.bufPrint(&buf, "{d}", .{n}) catch "";
        drawText(canvas, shell, num, .{ .x = row.x + 4, .y = row.y, .w = num_w, .h = row.h }, false, pal.dim);
        const sign: [1]u8 = .{line.sign};
        drawText(canvas, shell, &sign, .{ .x = row.x + 8 + num_w, .y = row.y, .w = shell.measure("+"), .h = row.h }, false, colour);
        drawText(canvas, shell, line.text, .{ .x = row.x + 16 + num_w + shell.measure("+"), .y = row.y, .w = @max(0, row.w - 24 - num_w - shell.measure("+")), .h = row.h }, false, colour);
    }
}

/// The debug pane in the bottom dock: the tabs in the title strip (the shown one bright, the others dim), the rows below, the cursor's row on a band while the
/// dock has the focus. What there is to show is the shared model's (`keymap.debug_pane`); this paints it.
fn drawDebugPane(canvas: *gris.Canvas, shell: *gris.Font, ui: *keymap.Ui, frame: std.mem.Allocator, pal: *const theme.Palette, r: gris.Rect, title_h: f32, focused: bool) !void {
    const m = metrics(shell);
    const rows: usize = @intFromFloat(@max(0, @floor((r.h - title_h) / m.line_height)));
    ui.debug_rows = @max(1, rows);
    const v = (try ui.debugView(frame, rows)) orelse return;
    // the tabs replace the dock's name in the title strip
    canvas.rect(.{ .x = r.x + 1, .y = r.y, .w = @max(0, r.w - 2), .h = title_h }, .{ .fill = pal.gutter });
    var x = r.x + 8;
    inline for (@typeInfo(keymap.debug_pane.Section).@"enum".field_names) |name| {
        const sec = @field(keymap.debug_pane.Section, name);
        const label = sec.label();
        const w = shell.measure(label);
        drawText(canvas, shell, label, .{ .x = x, .y = r.y, .w = w, .h = title_h }, false, if (sec == v.current) pal.text_bright else pal.dim);
        if (sec == v.current) canvas.rect(.{ .x = x, .y = r.y + title_h - 2, .w = w, .h = 2 }, .{ .fill = pal.caret });
        x += w + 16;
    }
    if (v.lines.len == 0) {
        drawText(canvas, shell, v.note, .{ .x = r.x + 8, .y = r.y + title_h, .w = @max(0, r.w - 16), .h = m.line_height }, false, pal.dim);
        return;
    }
    for (v.lines, 0..) |line, i| {
        const row: gris.Rect = .{ .x = r.x + 4, .y = r.y + title_h + @as(f32, @floatFromInt(i)) * m.line_height, .w = @max(0, r.w - 8), .h = m.line_height };
        if (line.cursor and focused) canvas.rect(row, .{ .fill = pal.current_line });
        const colour = switch (line.tone) {
            .normal => pal.text,
            .selected => pal.text_bright,
            .dim => pal.dim,
            .failed => pal.diag_error,
            .input => pal.diag_info,
        };
        drawText(canvas, shell, line.text, .{ .x = row.x + 4, .y = row.y, .w = @max(0, row.w - 8), .h = row.h }, false, colour);
    }
}

/// A window with several panes: the window colour shows between and round them, each pane is drawn in its own rectangle (its own snapshot, its own status bar), with its
/// corners rounded and a border, brighter on the pane that has the focus. The lists and the prompt belong to the window: over the panes, over the full width.
fn drawPanes(app: *const Desktop, g: *const gris.Frame, canvas: *gris.Canvas) !void {
    const pal = &app.palette;
    const tiles_ = &app.tiles.?;
    const buffer = g.fonts.mono;
    const shell = g.fonts.sans;
    const shell_line_h = metrics(shell).line_height;
    const frame = app.frame_arena.allocator();
    const radius: f32 = @floatFromInt(app.rt.settings.pane_radius);
    const border: f32 = @floatFromInt(app.rt.settings.pane_border);
    const focused = app.rt.focusedView();
    canvas.rect(g.body, .{ .fill = pal.window });
    const layout = tiles_.layout();
    const grab_h: f32 = @floatFromInt(app.rt.settings.pane_grab);
    for (layout.leafList()) |leaf| {
        const term_id = tiles_.termOf(leaf.pane);
        const view = tiles_.viewOf(leaf.pane);
        if (term_id == null and view == null) continue; // a dock
        const r = leaf.rect;
        const shown = app.controlsShown(leaf.pane, r, g.pointer.x, g.pointer.y);
        var here = false;
        canvas.save();
        canvas.translate(r.x, r.y);
        canvas.pushClip(.{ .w = r.w, .h = r.h });
        if (term_id) |id| {
            // a terminal tile holds the focus when it is the tiles' focus (the core's never moves to it)
            here = tiles_.state.focus == leaf.pane;
            if (app.terms.get(id)) |session| {
                const local: gris.Rect = .{ .x = 0, .y = 0, .w = r.w, .h = r.h };
                // the lock's dot keeps out of the controls while they show
                const dot: ?gris.Rect = if (!session.locked) null else if (shown) pane_bar.dotBeside(local, grab_h) else term_view.lockDot(local);
                term_view.draw(canvas, buffer, pal, session.term, local, here, dot, session.selection);
            } else canvas.rect(.{ .w = r.w, .h = r.h }, .{ .fill = pal.bg });
        } else if (view) |v| {
            // with a terminal focused no file pane looks focused: the core's focus is still on its last file
            here = v == focused and tiles_.focusedTerm() == null;
            if (app.snaps.find(v)) |snap| {
                const lay = Layout.computeWith(r.w, r.h, metrics(buffer), metrics(shell), snap.total_lines);
                try drawContent(canvas, buffer, shell, pal, app.rt, snap, app.ui, frame, lay, r.w, r.h, here);
                drawBar(canvas, shell, pal, snap, lay, here);
            } else canvas.rect(.{ .w = r.w, .h = r.h }, .{ .fill = pal.bg });
        }
        canvas.popClip();
        canvas.restore();
        // the corners the square content left outside the rounded pane, then the border
        maskCorner(canvas, pal, r.x, r.y, radius, 1, 1);
        maskCorner(canvas, pal, r.x + r.w, r.y, radius, -1, 1);
        maskCorner(canvas, pal, r.x, r.y + r.h, radius, 1, -1);
        maskCorner(canvas, pal, r.x + r.w, r.y + r.h, radius, -1, -1);
        if (border > 0) canvas.rect(r, .{ .stroke = if (here and app.rt.settings.pane_focus_border) pal.border_focus else pal.border, .radius = radius, .stroke_width = border });
        // a pane without the focus is dimmed towards the window's colour (the setting's percent), border and corners included
        const dim = app.rt.settings.pane_dim;
        if (!here and dim > 0) {
            var veil = pal.window;
            veil.a = @intCast(@as(u32, dim) * 255 / 100);
            canvas.rect(r, .{ .fill = veil, .radius = radius });
        }
    }
    // the open docks, around the tiles: the one holding the layout's focus is the lit one
    for (layout.leafList()) |leaf| {
        const dock = tiles.Dock.of(leaf.pane) orelse continue;
        try drawDock(canvas, shell, app.ui, app.frame_arena.allocator(), pal, leaf.rect, dock, leaf.pane == tiles_.state.focus, radius, border, app.rt.settings.pane_focus_border, app.rt.settings.pane_dim);
    }
    // where a dragged pane would land, then the panes' controls: the grabbed one still shown while it is dragged, and the ones whose top the
    // pointer is near (never over a dock, and none while something modal is open)
    if (app.grab) |grabbed| {
        if (tiles.dropAt(&layout, g.pointer.x, g.pointer.y, grabbed)) |drop| {
            var tint = pal.drop_preview;
            tint.a = 70;
            canvas.rect(drop.rect, .{ .fill = tint, .stroke = pal.drop_preview, .stroke_width = 2, .radius = radius });
        }
    }
    // the place the keyboard move mode (`Alt+W m`) chose, drawn as the drag's preview
    if (app.ui.moveTarget()) |target| {
        var tint = pal.drop_preview;
        tint.a = 70;
        const r: gris.Rect = .{
            .x = @floatFromInt(target.x),
            .y = @floatFromInt(target.y),
            .w = @floatFromInt(target.w),
            .h = @floatFromInt(target.h),
        };
        canvas.rect(r, .{ .fill = tint, .stroke = pal.drop_preview, .stroke_width = 2, .radius = radius });
    }
    for (layout.leafList()) |leaf| {
        if (tiles.Dock.of(leaf.pane) != null) continue; // a dock has no controls: it is not moved by dragging
        if (!app.controlsShown(leaf.pane, leaf.rect, g.pointer.x, g.pointer.y)) continue;
        pane_bar.draw(canvas, pal, leaf.rect, grab_h, app.canClosePane(leaf.pane));
    }
    // the window's own: the list of a chord or the palette (or the suggestions under a path prompt), inside the window's margin; then the
    // window's bar at the very bottom, where the prompt takes the row and the list stays above it
    const line_h = shell_line_h;
    const pane_body = panesBody(g.body, line_h);
    const snap = app.snaps.find(focused) orelse app.snap;
    {
        const gap: f32 = @floatFromInt(app.rt.settings.pane_gap);
        const room_w = @max(0, pane_body.w - 2 * gap);
        const room_h = @max(0, pane_body.h - gap);
        const wlay = Layout.computeWith(room_w, room_h, metrics(buffer), metrics(shell), 1);
        canvas.save();
        canvas.translate(gap, 0);
        if (try app.ui.overlay(frame, app.rt)) |ov| drawOverlay(canvas, shell, pal, ov, wlay, room_w, snap.tab_width);
        canvas.restore();
    }
    if (app.ui.prompt.open) drawPromptRow(canvas, shell, pal, app.ui, snap, g.body, line_h) else drawGlobalBar(canvas, shell, pal, app.ui, snap, g.body, line_h);
}

// ---- the loop ----

/// The desktop editor as a gris app: `gris.run` owns the loop and calls `input` for each event, `update` once a frame and `draw` when the frame changed.
/// The state is the runtime and the shared UI, which `main` makes and this only points at (`draw` gets a `*const` app, so what it writes through these
/// pointers is the layout's feedback to the UI: where the hover box was drawn).
const Desktop = struct {
    /// The window's colours: the one place the palette lives, passed down to every draw function each frame.
    palette: theme.Palette = theme.dark,
    gpa: std.mem.Allocator,
    rt: *editor.Runtime,
    ui: *keymap.Ui,
    snap: *editor.Snapshot,
    /// The left button: clicks and drags.
    pointer: *keymap.Mouse,
    /// The strings of the frame's list (the overlay) are allocated here and given back when the frame is over.
    frame_arena: *std.heap.ArenaAllocator,
    clip: *WindowClipboard,
    /// A chord is not typing: the text a platform may also report for the key is dropped for the rest of the frame.
    drop_text: bool = false,
    /// What lets programs that are not the person (an agent's `lcod-mcp`) read the editor, when an agent is set (`listening.zig`); the slot is `main`'s, and stopping it makes it null.
    listening: ?*?listening_mod.Listening = null,
    /// The environment, for starting the listener when an agent is chosen after the start (`listen_tried`: it is tried once).
    environ: ?*const std.process.Environ.Map = null,
    listen_tried: bool = false,
    /// What the wheel has turned over a list short of a whole notch (a trackpad sends fractions).
    wheel_rest: f32 = 0,
    /// The window's panes: made at the first frame (the shared UI runs the pane commands through `ui.pane_backend`, which is this), and the snapshots of the views that have one.
    tiles: ?panes.Tiles = null,
    snaps: PaneSnaps = .{},
    /// The divider the pointer is dragging, from its press to its release.
    divider: ?tiles.Layout.Divider = null,
    /// The pane being dragged by its grab handle, from the press on the handle to the release: a file's or a terminal's.
    grab: ?tiles.Pane = null,
    /// The terminal whose cells were pressed and are being dragged over, from the press to the release (or the pane's, the window focus's end).
    term_drag: ?terminals.Id = null,
    /// The settings' text sizes have been put on the context's faces (the first turn, whether `main` made the window or a test's driver did).
    fonts_applied: bool = false,
    /// The window's terminal panes (`docs/design-terminal.md`), and how one is started; null where there are none (`ui.terminal_supported`).
    terms: terminals.Terminals = .{},
    spawn: ?terminals.Spawn = null,
    /// The real shell behind `spawn`, whose folder is set at each start; null with a stand-in.
    shell: ?*terminals.Shell = null,
    /// The terminal whose close was asked once while it ran a program: asking again ends it. Typing into a terminal or leaving the pane
    /// takes the first ask back.
    close_armed: ?terminals.Id = null,
    /// The core's focused view and the buffer it shows at the last frame: a change of either takes the focus back from a terminal.
    core_view: ?editor.ViewId = null,
    core_buffer: ?editor.BufferId = null,
    /// The theme has been set from the settings (the first turn; a headless driver makes its own `Ui`, so the window sets its theme support here too).
    themes_applied: bool = false,
    /// What stopped the run. The handlers return nothing: the first error is kept, the run is ended, and `main` returns it.
    failed: ?anyerror = null,
    /// The name of the theme in force (owned by `gpa`), "" before the first frame sets it.
    theme_name: []u8 = &.{},
    /// The window's title as last given to the window system (`lcod - ~/code/project`): set again when the root folder changes.
    title: []u8 = &.{},

    /// Puts the settings' sizes on the context's two faces, once, and then any size a chord or the palette asked for. The buffer's face is the
    /// context's `mono`, the chrome's its `sans` (both in the monospace family today). A face that cannot be reloaded is left as it is: the editor keeps working.
    fn applyFonts(app: *Desktop, cx: *gris.Context) void {
        if (!app.fonts_applied) {
            app.fonts_applied = true;
            // This host can change its text size: the palette offers the entries and the chords ask it (`takeFontRequest`). `main` also
            // says so in `initUi`; a headless driver makes its own `Ui`, so the window says it here too.
            app.ui.font_supported = true;
            cx.setFontSize(.mono, @floatFromInt(app.rt.settings.font_size)) catch |err| {
                std.log.warn("cannot set the buffer text size: {s}", .{@errorName(err)});
            };
            cx.setFontSize(.sans, @floatFromInt(app.rt.settings.shell_font_size)) catch |err| {
                std.log.warn("cannot set the shell text size: {s}", .{@errorName(err)});
            };
        }
        if (app.ui.takeFontRequest()) |action| app.applyFontAction(cx, action);
    }

    /// The theme: once, at the first frame, the setting's (`rt.settings.theme`: a built-in by name, else the file `themes/<name>.zon`; a theme that cannot be had says why through the Ui and the window starts
    /// as `dark`), and then whatever the Ui was asked for (`takeThemeRequest`: a pick or a reload). A theme is made by `theme.derive` from the built-in or from `theme_file.parse` of the file's text (`rt.readTheme`); the built-in `dark` is the
    /// palette the window has always had (`theme.dark`) and is applied as it is. It is applied only whole: a missing, unreadable or bad file leaves the palette and the name as they were and says one line (`themes/<name>.zon:3:5: ...`, `no theme file night`). On success the palette is the new one, `theme_name`
    /// and `ui.setThemeCurrent` follow, and the next frame is drawn with it. `ui.theme_supported` is true and `ui.theme_builtins` is `theme_file.builtin_names` (set here too: a headless driver makes its own `Ui`).
    fn applyThemes(app: *Desktop) void {
        if (!app.themes_applied) {
            app.themes_applied = true;
            // This host can change its theme: the palette offers the entries and the chords ask it (`takeThemeRequest`). `main` also says
            // so in `initUi`; a headless driver makes its own `Ui`, so the window says it here too.
            app.ui.theme_supported = true;
            app.ui.theme_builtins = &theme_file.builtin_names;
            const applied = app.applyTheme(app.rt.settings.theme) catch |err| blk: {
                std.log.warn("cannot apply the theme: {s}", .{@errorName(err)});
                break :blk false;
            };
            if (!applied) {
                // the theme the setting names cannot be had: it said why; the window starts dark
                if (app.applyTheme("dark")) |_| {} else |err| std.log.warn("cannot apply the dark theme: {s}", .{@errorName(err)});
            }
        }
        while (app.ui.takeThemeRequest()) |name| {
            defer app.gpa.free(name);
            if (app.applyTheme(name)) |_| {} else |err| std.log.warn("cannot apply the theme {s}: {s}", .{ name, @errorName(err) });
        }
    }

    /// The palette `name` asks for (a built-in by name, else the file `themes/<name>.zon`), or null when it cannot be had: the Ui said why in
    /// one line and the theme in force stays. A built-in always wins over a file of its name.
    fn themePalette(app: *Desktop, name: []const u8) !?theme.Palette {
        if (theme_file.builtin(name)) |built| {
            // `dark` is the look the window has always had (`theme.dark`, the golden palette), so it is applied as it is; the other
            // built-ins are derived from their `Theme`. A theme file's `.base = "dark"` still starts from `dark_theme` and derives.
            if (std.mem.eql(u8, name, "dark")) return theme.dark;
            return theme.derive(built);
        }
        const text = app.rt.readTheme(app.gpa, name) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.NotFound => {
                try app.ui.say(app.gpa, "no theme file {s}", .{name});
                return null;
            },
            error.BadName => {
                try app.ui.say(app.gpa, "not a theme name: {s}", .{name});
                return null;
            },
            error.TooBig => {
                try app.ui.say(app.gpa, "themes/{s}.zon is too big", .{name});
                return null;
            },
            else => {
                try app.ui.say(app.gpa, "cannot read themes/{s}.zon", .{name});
                return null;
            },
        };
        defer app.gpa.free(text);
        const file_name = try std.fmt.allocPrint(app.gpa, "themes/{s}.zon", .{name});
        defer app.gpa.free(file_name);
        return switch (try theme_file.parse(app.gpa, file_name, text)) {
            .ok => |t| theme.derive(t),
            .bad => |message| blk: {
                defer app.gpa.free(message);
                try app.ui.say(app.gpa, "{s}", .{message});
                break :blk @as(?theme.Palette, null);
            },
        };
    }

    /// Applies the theme `name` whole: its palette, the name (a copy the window owns) and the Ui's current theme. False when it cannot be had
    /// (the Ui said why) and the palette and the name stay as they were.
    fn applyTheme(app: *Desktop, name: []const u8) !bool {
        const pal = (try app.themePalette(name)) orelse return false;
        const copy = try app.gpa.dupe(u8, name);
        errdefer app.gpa.free(copy);
        try app.ui.setThemeCurrent(app.gpa, name);
        app.gpa.free(app.theme_name);
        app.theme_name = copy;
        app.palette = pal;
        return true;
    }

    /// One text size action on the buffer's face: a pixel more or less, or back to the setting. The shell's face is never touched here.
    fn applyFontAction(app: *Desktop, cx: *gris.Context, action: keymap.FontAction) void {
        const setting: f32 = @floatFromInt(app.rt.settings.font_size);
        cx.setFontSize(.mono, stepFontSize(cx.fonts().mono.px(), action, setting)) catch |err| {
            std.log.warn("cannot set the buffer text size: {s}", .{@errorName(err)});
        };
    }

    fn bind(app: *Desktop, cx: *gris.Context) void {
        app.clip.cx = cx;
    }

    fn fail(app: *Desktop, cx: *gris.Context, err: anyerror) void {
        if (app.failed == null) app.failed = err;
        cx.quit();
    }

    /// Whether the tiled layout is active: more than one tile, or an open dock. Then every pane is drawn in its own rectangle and the layout
    /// (rather than the whole body) says where things are; with one tile and no dock the window keeps its original look.
    fn multi(app: *const Desktop) bool {
        const t = if (app.tiles) |*t| t else return false;
        if (t.state.tree.count() > 1) return true;
        for (tiles.Dock.all) |d| if (t.state.docks.get(d).open) return true;
        return false;
    }

    fn tuning(app: *const Desktop) tiles.Tuning {
        const gap: f32 = @floatFromInt(app.rt.settings.pane_gap);
        return .{ .gap = gap, .dock_gap = gap, .min_pane = 80 };
    }

    /// Makes the tiles at the first frame, and keeps them in step with the core's views (the shared UI does it through `pane_backend`); with several panes each one's
    /// snapshot is brought up to date for its own rectangle.
    fn syncPanes(app: *Desktop, cx: *gris.Context) !void {
        const body = cx.body();
        const buffer = cx.fonts().mono;
        const shell = cx.fonts().sans;
        const pane_body = panesBody(body, metrics(shell).line_height);
        if (app.tiles == null) {
            app.tiles = panes.Tiles.init(app.rt.focusedView(), pane_body, app.tuning());
            app.ui.pane_backend = app.tiles.?.backend();
            app.tiles.?.guard = .{ .ctx = app, .may_close = mayCloseTerm };
        }
        const t = &app.tiles.?;
        t.setBody(pane_body);
        t.state.tuning = app.tuning();
        try app.ui.syncPanes(app.gpa, app.rt);
        try app.ui.debugSync(app.gpa, app.rt); // may open or close the bottom dock
        try app.ui.diffSync(app.gpa, app.rt);
        try app.ui.agentSync(app.gpa, app.rt); // the thread of the left dock, taken again when the agent said something
        try app.ui.treeSync(app.gpa, app.rt); // the files tree, built again when the disk or git's status moved
        // A file the core shows takes the focus back from a terminal: its focused view or the buffer shown there changed since last frame.
        // The view's own change is what `follow` handles; a new buffer in the same view is the window's to notice.
        const core_view = app.rt.focusedView();
        const core_buffer = app.rt.viewBuffer(core_view);
        const view_changed = if (app.core_view) |v| v != core_view else false;
        const buffer_changed = app.core_buffer != null and core_buffer != null and app.core_buffer.? != core_buffer.?;
        if (t.focusedTerm() != null and (view_changed or buffer_changed)) {
            if (t.paneOf(core_view)) |pane| {
                t.state.setFocus(pane);
                t.last_view = core_view;
            }
        }
        app.core_view = core_view;
        app.core_buffer = core_buffer;
        t.follow(core_view);
        if (!app.multi()) {
            app.snaps.clear();
            return;
        }
        const layout = t.layout();
        // The list belongs to the window and covers the bottom of the panes' area: the focused pane keeps the caret's line above it.
        const gap: f32 = @floatFromInt(app.rt.settings.pane_gap);
        const room_w = @max(0, pane_body.w - 2 * gap);
        const room_h = @max(0, pane_body.h - gap);
        const shell_line_h = metrics(shell).line_height;
        const wlay = Layout.computeWith(room_w, room_h, metrics(buffer), metrics(shell), 1);
        const fit = @max(1, overlayFitFor(overlayBottom(wlay), shell_line_h));
        var overlay_arena: std.heap.ArenaAllocator = .init(app.gpa);
        defer overlay_arena.deinit();
        const list_rows: usize = if (try app.ui.overlay(overlay_arena.allocator(), app.rt)) |ov| ov.height(fit) else 0;
        const list_top = overlayBottom(wlay) - @as(f32, @floatFromInt(list_rows)) * shell_line_h;
        const focused = app.rt.focusedView();
        for (layout.leafList()) |leaf| {
            const view = t.viewOf(leaf.pane) orelse continue;
            const snap = try app.snaps.get(app.gpa, view);
            var reserved: usize = 0;
            if (view == focused and list_rows > 0) {
                const covered = (leaf.rect.y + leaf.rect.h) - list_top;
                if (covered > 0) reserved = @intFromFloat(@ceil(covered / wlay.line_h));
            }
            _ = try refreshViewRowsWith(app.rt, snap, view, buffer, shell, leaf.rect.w, leaf.rect.h, reserved);
        }
        app.snaps.retain(app.gpa, t);
    }

    /// The pane at a point and its rectangle; with one pane that is the whole panes' area (no pane is under the window's global bar).
    const Spot = struct { view: editor.ViewId, rect: gris.Rect };

    fn paneAt(app: *const Desktop, cx: *const gris.Context, x: f32, y: f32) ?Spot {
        if (!app.multi()) {
            const pane = panesBody(cx.body(), metrics(cx.fonts().sans).line_height);
            if (!pane.contains(x, y)) return null;
            return .{ .view = app.rt.focusedView(), .rect = pane };
        }
        const t = &app.tiles.?;
        const layout = t.layout();
        const leaf = layout.paneAt(x, y) orelse return null;
        return .{ .view = t.viewOf(leaf.pane) orelse return null, .rect = leaf.rect };
    }

    /// The pane of a view: its rectangle (the panes' area when there is one pane).
    fn rectOf(app: *const Desktop, cx: *const gris.Context, view: editor.ViewId) gris.Rect {
        if (!app.multi()) return panesBody(cx.body(), metrics(cx.fonts().sans).line_height);
        const t = &app.tiles.?;
        const pane = t.paneOf(view) orelse return cx.body();
        const layout = t.layout();
        return layout.rectOf(pane) orelse cx.body();
    }

    /// A pane let go after being dragged by its handle: it lands where the preview showed (beside another pane, or in its place), and has the
    /// focus; nowhere, and it stays. A file's pane gives the focus back to its view; a terminal's keeps the core where it was.
    fn dropPane(app: *Desktop, pane: tiles.Pane, x: f32, y: f32) !void {
        app.grab = null;
        const t = &(app.tiles orelse return);
        const layout = t.layout();
        const drop = tiles.dropAt(&layout, x, y, pane) orelse return;
        t.state.drop(pane, drop);
        if (t.viewOf(pane)) |view| {
            if (app.rt.focusedView() != view) try app.rt.run(.{ .view = .{ .focus = view } });
        } else {
            t.last_view = app.rt.focusedView();
        }
    }

    /// Gives a pane the focus, as a click in it does: the tiles' focus and, for a file pane, the core's too. A terminal's leaves the core on its
    /// last file.
    fn focusPane(app: *Desktop, pane: tiles.Pane) !void {
        const t = &(app.tiles orelse return);
        if (t.viewOf(pane)) |view| {
            t.state.setFocus(pane);
            t.last_view = view;
            if (app.rt.focusedView() != view) try app.rt.run(.{ .view = .{ .focus = view } });
        } else if (t.termOf(pane) != null) {
            t.state.setFocus(pane);
            t.last_view = app.rt.focusedView();
        }
    }

    /// Whether a pane's cross does anything: a terminal always closes; a file pane only when it is not the last one. A dock has no controls.
    fn canClosePane(app: *const Desktop, pane: tiles.Pane) bool {
        const t = if (app.tiles) |*t| t else return false;
        if (t.termOf(pane) != null) return true;
        if (t.viewOf(pane) == null) return false;
        var files: usize = 0;
        for (t.layout().leafList()) |leaf| if (t.viewOf(leaf.pane) != null) {
            files += 1;
        };
        return files > 1;
    }

    /// The pane the controls belong to and its rectangle, under `(x, y)`: the pane there in a split, the whole panes' area with one pane. Null
    /// over a dock and outside the panes.
    fn controlledPane(app: *const Desktop, cx: *const gris.Context, x: f32, y: f32) ?struct { pane: tiles.Pane, rect: gris.Rect } {
        const t = if (app.tiles) |*t| t else return null;
        if (!app.multi()) {
            const view = app.rt.focusedView();
            const pane = t.paneOf(view) orelse return null;
            const rect = panesBody(cx.body(), metrics(cx.fonts().sans).line_height);
            if (!rect.contains(x, y)) return null;
            return .{ .pane = pane, .rect = rect };
        }
        const leaf = t.layout().paneAt(x, y) orelse return null;
        if (tiles.Dock.of(leaf.pane) != null) return null;
        return .{ .pane = leaf.pane, .rect = leaf.rect };
    }

    /// Whether a pane's controls show: it is being dragged, or the pointer is near its top (and nothing modal is open).
    fn controlsShown(app: *const Desktop, pane: tiles.Pane, rect: gris.Rect, x: f32, y: f32) bool {
        if (app.grab == pane) return true;
        if (app.ui.modal()) return false;
        return pane_bar.near(rect, @floatFromInt(app.rt.settings.pane_grab), x, y);
    }

    /// A press on a control is the control's: it moves no caret, reaches no program and starts no divider drag. Returns whether the press was on
    /// one, in which case it has been done.
    fn controlPress(app: *Desktop, cx: *gris.Context, x: f32, y: f32) !bool {
        const spot = app.controlledPane(cx, x, y) orelse return false;
        const grab_h: f32 = @floatFromInt(app.rt.settings.pane_grab);
        if (!app.controlsShown(spot.pane, spot.rect, x, y)) return false;
        const which = pane_bar.at(spot.rect, grab_h, x, y) orelse return false;
        switch (which) {
            .drag => {
                try app.focusPane(spot.pane);
                app.grab = spot.pane;
            },
            .split_down, .split_right => {
                try app.focusPane(spot.pane);
                const dir: keymap.panes.Dir = if (which == .split_down) .down else .right;
                try app.ui.paneAction(app.gpa, app.rt, .{ .split = dir });
                // a terminal has the focus: the shared command asked for another one, which the window starts
                try app.serveTerminalRequest(cx);
            },
            .close => {
                try app.focusPane(spot.pane);
                // the last file pane cannot close: its cross is faded and its press does nothing, not even a message
                if (app.canClosePane(spot.pane)) try app.ui.paneAction(app.gpa, app.rt, .close);
            },
        }
        return true;
    }

    /// The cursor over a pane's controls, if the pointer is on one: the move cursor on the handle, a hand over the other three, and the plain
    /// arrow over a faded cross.
    fn controlCursor(app: *const Desktop, cx: *const gris.Context) ?gris.Cursor {
        const x = cx.pointer.x;
        const y = cx.pointer.y;
        const spot = app.controlledPane(cx, x, y) orelse return null;
        if (!app.controlsShown(spot.pane, spot.rect, x, y)) return null;
        const which = pane_bar.at(spot.rect, @floatFromInt(app.rt.settings.pane_grab), x, y) orelse return null;
        return switch (which) {
            .drag => .move,
            .split_down, .split_right => .pointer,
            .close => if (app.canClosePane(spot.pane)) .pointer else .default,
        };
    }

    /// The snapshot a view is drawn from: the window's own with one pane, the pane's with several.
    fn snapOf(app: *Desktop, view: editor.ViewId) !*editor.Snapshot {
        if (!app.multi()) return app.snap;
        return app.snaps.get(app.gpa, view);
    }

    // ---- terminal panes (`docs/design-terminal.md`) ----

    /// A terminal at its prompt closes at once; one running a program in the foreground takes a second ask.
    fn mayCloseTerm(ctx: *anyopaque, id: terminals.Id) bool {
        const app: *Desktop = @ptrCast(@alignCast(ctx));
        const session = app.terms.get(id) orelse return true;
        if (!session.pty.busy() or app.close_armed == id) {
            app.close_armed = null;
            return true;
        }
        app.close_armed = id;
        app.ui.say(app.gpa, "a program is running in this terminal: close again to end it", .{}) catch {};
        return false;
    }

    /// The terminal whose tile has the focus, if any.
    fn focusedTerm(app: *const Desktop) ?terminals.Id {
        const t = if (app.tiles) |*t| t else return null;
        return t.focusedTerm();
    }

    /// A terminal's pane, in window pixels; null when its tile is gone.
    fn termRect(app: *const Desktop, id: terminals.Id) ?gris.Rect {
        const t = if (app.tiles) |*t| t else return null;
        const pane = t.paneOfTerm(id) orelse return null;
        return t.layout().rectOf(pane);
    }

    /// A cell of a terminal's grid under the pointer, and whether the pointer is above or below the grid (where a drag scrolls the
    /// history). A pointer outside the grid is held to its nearest edge; the row is the whole history's (`viewTop` plus the cell row).
    const TermHit = struct {
        point: term_select.Point,
        row: u16,
        col: u16,
        above: bool,
        below: bool,
    };

    fn termHit(rect: gris.Rect, session: *const terminals.Session, cw: f32, lh: f32, x: f32, y: f32) TermHit {
        const grid_x = rect.x + term_view.inset;
        const grid_y = rect.y + term_view.inset;
        const cols = @max(1, session.cols);
        const rows = @max(1, session.rows);
        const above = y < grid_y;
        const below = y >= grid_y + @as(f32, @floatFromInt(rows)) * lh;
        const raw_col: f32 = if (cw > 0) (x - grid_x) / cw else 0;
        const raw_row: f32 = if (lh > 0) (y - grid_y) / lh else 0;
        const col = cellIndex(raw_col, cols - 1);
        const row = cellIndex(raw_row, rows - 1);
        return .{
            .point = .{ .col = col, .row = session.term.viewTop() + row },
            .row = row,
            .col = col,
            .above = above,
            .below = below,
        };
    }

    /// A press on a terminal's cells: the pane takes the focus and a selection starts there. One click selects by cells, two by a word,
    /// three by a line; Shift extends the selection the pane already has. The terminal's own `Mouse` counts the clicks, so the file
    /// panes' clicks are not disturbed.
    fn startTermSelection(app: *Desktop, id: terminals.Id, rect: gris.Rect, cw: f32, lh: f32, x: f32, y: f32, shift: bool) void {
        const session = app.terms.get(id) orelse return;
        const target = termHit(rect, session, cw, lh, x, y);
        const now_ms: i64 = @intCast(@divTrunc(std.Io.Timestamp.now(app.rt.io, .awake).nanoseconds, std.time.ns_per_ms));
        _ = session.mouse.press(now_ms, target.row, target.col, shift);
        if (shift) {
            if (session.selection) |*sel| sel.extend(target.point) else session.selection = term_select.Selection.begin(target.point, .cell);
        } else {
            const unit: term_select.Unit = switch (session.mouse.clicks) {
                2 => .word,
                3 => .line,
                else => .cell,
            };
            session.selection = term_select.Selection.begin(target.point, unit);
        }
        app.term_drag = id;
    }

    /// A drag with the button down over a terminal: extends its selection; above or below the grid it scrolls one row a turn and extends
    /// to the new edge. Only the scroll asks for a frame soon (the pointer's own moves wake the window anyway).
    fn dragTerminal(app: *Desktop, cx: *gris.Context, cw: f32, lh: f32) void {
        const id = app.term_drag orelse return;
        const session = app.terms.get(id) orelse {
            app.term_drag = null;
            return;
        };
        if (!session.mouse.down) {
            app.term_drag = null;
            return;
        }
        const rect = app.termRect(id) orelse {
            app.endTermDrag();
            return;
        };
        const target = termHit(rect, session, cw, lh, cx.pointer.x, cx.pointer.y);
        if (target.above or target.below) {
            session.term.scroll(if (target.above) -1 else 1);
            session.term.refresh() catch {};
            const edge = termHit(rect, session, cw, lh, cx.pointer.x, cx.pointer.y);
            if (session.selection) |*sel| sel.extend(edge.point);
            cx.wakeAfter(0.03);
            cx.requestRedraw();
        } else if (session.mouse.drag(target.row, target.col) != null) {
            if (session.selection) |*sel| sel.extend(target.point);
            cx.requestRedraw();
        }
    }

    /// Ends a terminal's selection drag (the button, the window's focus or the pane went away); the selection itself stays.
    fn endTermDrag(app: *Desktop) void {
        if (app.term_drag) |id| if (app.terms.get(id)) |session| session.mouse.release();
        app.term_drag = null;
    }

    /// The focused terminal's selection to the clipboard, and how many characters it was. With nothing selected the clipboard is untouched.
    fn copyTerminal(app: *Desktop, id: terminals.Id) !void {
        const session = app.terms.get(id) orelse return;
        const chosen = session.selection orelse return app.ui.say(app.gpa, "nothing selected to copy", .{});
        const text = (try chosen.text(app.gpa, session.term)) orelse return app.ui.say(app.gpa, "nothing selected to copy", .{});
        defer app.gpa.free(text);
        if (!app.ui.clipboard.set(text)) return app.ui.say(app.gpa, "copied: there is no clipboard to put it on", .{});
        const chars = std.unicode.utf8CountCodepoints(text) catch text.len;
        try app.ui.say(app.gpa, "copied {d} characters", .{chars});
    }

    /// Who a key is for, when a terminal has the focus and lcod has no chord, picker, prompt or pane mode open; null otherwise (the key is
    /// the editor's, as in a file pane).
    fn terminalKey(app: *Desktop, k: gris.KeyEvent) ?term_keys.Decision {
        const ui = app.ui;
        if (ui.chord.active() or ui.modal() or ui.paneModal()) return null;
        const id = app.focusedTerm() orelse return null;
        const session = app.terms.get(id) orelse return null;
        return term_keys.route(k.key, k.mods, session.locked);
    }

    /// Typed text for a focused terminal: true when it was the terminal's (sent, or nothing to send). False leaves it to the editor.
    fn terminalText(app: *Desktop, cp: u21) bool {
        const ui = app.ui;
        if (ui.chord.active() or ui.modal() or ui.paneModal()) return false;
        const id = app.focusedTerm() orelse return false;
        if (isControlText(cp)) return true; // the key event already carried it
        var buf: [4]u8 = undefined;
        const bytes = term_keys.encodeText(&buf, cp) orelse return true;
        app.close_armed = null;
        app.terms.send(app.gpa, id, bytes) catch {};
        return true;
    }

    /// Does what a chord, the palette or a pane command asked of the terminals. Opening starts the program first and then gives it a tile; a
    /// failure says so in one line and leaves neither a pane nor a session.
    fn serveTerminalRequest(app: *Desktop, cx: *gris.Context) !void {
        const request = app.ui.takeTerminalRequest() orelse return;
        switch (request) {
            .open => |dir| {
                try app.openTerminal(dir);
                cx.wakeAfter(0); // the new pty has answers waiting: do not wait out the idle sleep for them
            },
            .lock => if (app.focusedTerm()) |id| {
                if (app.terms.get(id)) |session| session.locked = true;
            },
            .paste => if (app.focusedTerm()) |id| {
                const text = app.ui.clipboard.get(app.gpa) orelse {
                    try app.ui.say(app.gpa, "the clipboard is empty", .{});
                    return;
                };
                defer app.gpa.free(text);
                app.close_armed = null;
                app.terms.paste(app.gpa, id, text) catch |err| std.log.warn("cannot paste into a terminal: {s}", .{@errorName(err)});
            },
            .copy => if (app.focusedTerm()) |id| try app.copyTerminal(id),
        }
    }

    /// The shell on a new terminal, then its tile: the program first because a tile needs the id. A program that started and a tile that
    /// could not be made leaves neither behind.
    fn openTerminal(app: *Desktop, dir: keymap.panes.Dir) !void {
        const spawn = app.spawn orelse return app.ui.say(app.gpa, "cannot open a terminal: no terminal support here", .{});
        const t = if (app.tiles) |*t| t else return app.ui.say(app.gpa, "cannot open a terminal: no pane layout yet", .{});
        // the root can have changed since the window started, and the old string is freed then
        if (app.shell) |s| s.cwd = app.rt.root;
        // A provisional size, told to the program before its tile exists; `layoutTerminals` gives it the pane's cells in the same frame.
        const id = app.terms.open(app.gpa, app.rt.io, spawn, 80, 24) catch |err| {
            return app.ui.say(app.gpa, "cannot open a terminal: {s}", .{@errorName(err)});
        };
        t.openTerm(dir, id) catch |err| {
            app.terms.close(app.gpa, id);
            return app.ui.say(app.gpa, "cannot open a terminal: {s}", .{@errorName(err)});
        };
    }

    /// Reads what the programs wrote, closes the pane and the session of one that ended, ends a session whose tile is gone (the shared close
    /// takes only the tile out), and asks for a turn soon while input waits or on Windows, where no descriptor wakes the window.
    fn pollTerminals(app: *Desktop, cx: *gris.Context) void {
        if (app.terms.poll(app.gpa)) cx.requestRedraw();
        while (app.terms.ended()) |id| {
            if (app.tiles) |*t| _ = t.closeTerm(id);
            app.terms.close(app.gpa, id);
            cx.requestRedraw();
        }
        if (app.tiles) |*t| {
            var i: usize = 0;
            while (i < app.terms.count()) {
                const id = app.terms.list.items[i].id;
                if (t.paneOfTerm(id) == null) {
                    app.terms.close(app.gpa, id);
                    cx.requestRedraw();
                } else i += 1;
            }
        }
        var pending = false;
        for (app.terms.list.items) |session| if (session.pending.items.len > 0) {
            pending = true;
            break;
        };
        if (pending) cx.wakeAfter(0.02);
        if (builtin.os.tag == .windows and app.terms.count() > 0) cx.wakeAfter(0.02);
    }

    /// Tells every terminal the cells its tile fits, and refreshes its screen once this frame (the drawing reads the cells).
    fn layoutTerminals(app: *Desktop, cx: *gris.Context) void {
        const font = cx.fonts().mono;
        if (app.tiles) |*t| {
            const cw = font.cell_width;
            const lh = font.line_height;
            if (cw > 0 and lh > 0) {
                const layout = t.layout();
                for (layout.leafList()) |leaf| {
                    const id = t.termOf(leaf.pane) orelse continue;
                    const cols, const rows = term_view.gridSize(leaf.rect, cw, lh);
                    app.terms.resize(id, cols, rows);
                }
            }
        }
        for (app.terms.list.items) |session| session.term.refresh() catch {};
    }

    pub fn input(app: *Desktop, cx: *gris.Context, ev: gris.Input) void {
        // a key can arrive before the first `update`: say it here too, so `Alt+K w t` works on the first frame
        if (app.spawn != null) app.ui.terminal_supported = true;
        app.bind(cx);
        app.handle(cx, ev) catch |err| app.fail(cx, err);
        cx.requestRedraw();
    }

    fn handle(app: *Desktop, cx: *gris.Context, ev: gris.Input) !void {
        const gpa = app.gpa;
        const rt = app.rt;
        const ui = app.ui;
        const buffer = cx.fonts().mono;
        const shell = cx.fonts().sans;
        const body = cx.body();
        switch (ev) {
            // the window's close button asks what Ctrl+Q asks; with nothing unsaved it is a quit
            .close => {
                try ui.requestQuit(gpa, rt);
                if (ui.running) {
                    cx.keepOpen();
                    cx.requestRedraw();
                }
            },
            .key => |k| if (k.action != .release) {
                // A terminal with the focus takes its keys before anything: even the text size keys. `term_keys` says whose a key is.
                const decision = app.terminalKey(k);
                // `drop_text` is about one key's text. With a terminal focused many keys send bytes, and the letters typed after one in the
                // same turn must still arrive.
                if (decision != null) app.drop_text = false;
                switch (decision orelse .editor) {
                    .program => {
                        if (app.focusedTerm()) |id| {
                            if (app.terms.get(id)) |session| {
                                var buf: [16]u8 = undefined;
                                if (term_keys.encodeKey(&buf, k.key, k.mods, session.term.modes().cursor_keys_app, k.char)) |bytes| {
                                    app.close_armed = null;
                                    app.terms.send(gpa, id, bytes) catch {};
                                    // the key's text event, when the platform also reports one, must not send it again
                                    app.drop_text = true;
                                }
                            }
                        }
                    },
                    .paste => {
                        try ui.paste(gpa, rt);
                        app.drop_text = true;
                    },
                    .copy => {
                        // asks the shared UI for the terminal's selection; `serveTerminalRequest` below copies it
                        try ui.copy(gpa, rt);
                        app.drop_text = true;
                    },
                    .toggle_lock => {
                        if (app.focusedTerm()) |id| {
                            if (app.terms.get(id)) |session| session.locked = !session.locked;
                        }
                        app.drop_text = true;
                    },
                    .editor => if (fontKeyAction(k.key, k.char, k.mods)) |action| {
                        // The text size keys are the window's, before any typing or chord: the key is consumed, and the text a platform
                        // may also report for it is dropped, as for the other Ctrl keys.
                        app.applyFontAction(cx, action);
                        app.drop_text = true;
                    } else {
                        // a chord is not typing: drop the text a platform may also report for it
                        // (the Alt+W mode swallows every key, so the letter it takes is no text either)
                        const in_chord = ui.chord.active() or ui.paneModal();
                        try handleKey(gpa, rt, ui, k.key, k.char, k.mods);
                        if (in_chord or ui.chord.active() or ui.paneModal() or k.mods.ctrl or k.mods.alt) app.drop_text = true;
                    },
                }
                // The key may have opened or locked a terminal: serve it now, so the events after it in this frame already know.
                try app.serveTerminalRequest(cx);
            },
            .text => |cp| if (!app.drop_text) {
                if (!app.terminalText(cp)) try handleText(gpa, rt, ui, cp);
            },
            // the wheel over a list (`listWheel(0)` asks whether there is one) moves its selection, a row a notch
            .scroll => |s| if (ui.listWheel(0)) {
                // held within what a list can hold, so no delta, however wild, overflows the step
                app.wheel_rest = std.math.clamp(app.wheel_rest - s.y, -1000, 1000);
                const steps = @trunc(app.wheel_rest);
                app.wheel_rest -= steps;
                _ = ui.listWheel(@intFromFloat(steps));
                cx.requestRedraw();
            } else if (!ui.modal()) {
                app.wheel_rest = 0;
                const delta: isize = @intFromFloat(-@round(s.y * 3));
                var scrolled_box = false;
                if (ui.hover_visible and !app.multi()) {
                    const p = cx.pointer;
                    const m = metrics(shell);
                    const pane = panesBody(body, m.line_height);
                    const lay = Layout.computeWith(pane.w, pane.h, metrics(buffer), m, app.snap.total_lines);
                    const x0 = lay.text.x + @as(f32, @floatFromInt(ui.hover_spot.x)) * m.cell_width;
                    const y0 = @as(f32, @floatFromInt(ui.hover_spot.y)) * m.line_height;
                    const x1 = x0 + @as(f32, @floatFromInt(ui.hover_spot.w)) * m.cell_width;
                    const y1 = y0 + @as(f32, @floatFromInt(ui.hover_spot.h)) * m.line_height;
                    if (p.x >= x0 and p.x < x1 and p.y >= y0 and p.y < y1) {
                        ui.hoverScroll(delta);
                        scrolled_box = true;
                    }
                }
                // the wheel over a terminal scrolls its history; elsewhere it goes to the pane under the pointer, which takes the focus
                var over_term = false;
                if (!scrolled_box and app.multi()) {
                    const layout = app.tiles.?.layout();
                    if (layout.paneAt(cx.pointer.x, cx.pointer.y)) |leaf| {
                        if (app.tiles.?.termOf(leaf.pane)) |id| {
                            if (app.terms.get(id)) |session| {
                                const modes = session.term.modes();
                                if (modes.mouse_events == .none) {
                                    // A shell has no mouse reporter: keep the window's own scrollback.
                                    session.term.scroll(@intCast(@max(std.math.minInt(i32), @min(std.math.maxInt(i32), delta))));
                                } else {
                                    // A full-screen program owns its scrolling. Send wheel presses using the
                                    // encoding and visible cell that the program requested, not history rows.
                                    const m = metrics(buffer);
                                    const target = termHit(leaf.rect, session, m.cell_width, m.line_height, cx.pointer.x, cx.pointer.y);
                                    const grid_x = leaf.rect.x + term_view.inset;
                                    const grid_y = leaf.rect.y + term_view.inset;
                                    const wheels = [_]struct { delta: f32, wheel: term_mouse.Wheel }{
                                        .{ .delta = s.y, .wheel = if (s.y > 0) .up else .down },
                                        .{ .delta = s.x, .wheel = if (s.x > 0) .left else .right },
                                    };
                                    var buf: [128]u8 = undefined;
                                    for (wheels) |w| {
                                        if (w.delta == 0) continue;
                                        if (term_mouse.encodeWheel(&buf, modes.mouse_events, modes.mouse_format, .{
                                            .wheel = w.wheel,
                                            .mods = s.mods,
                                            .col = target.col,
                                            .row = target.row,
                                            .pixel_x = cx.pointer.x - grid_x,
                                            .pixel_y = cx.pointer.y - grid_y,
                                        })) |bytes| try app.terms.send(gpa, id, bytes);
                                    }
                                }
                                over_term = true;
                            }
                        }
                    }
                }
                if (!scrolled_box and !over_term and app.multi()) if (app.paneAt(cx, cx.pointer.x, cx.pointer.y)) |spot| {
                    if (spot.view != rt.focusedView()) try rt.run(.{ .view = .{ .focus = spot.view } });
                };
                if (!scrolled_box and !over_term) try rt.run(.{ .scroll_lines = delta });
            },
            .button => |b| if (b.button == .left) {
                if (!b.pressed) {
                    app.divider = null;
                    if (app.grab) |pane| try app.dropPane(pane, b.x, b.y);
                    app.endTermDrag();
                    app.pointer.release();
                } else if (!ui.modal()) {
                    // a press on a control at a pane's top right is the control's: no caret, no program, no divider
                    if (try app.controlPress(cx, b.x, b.y)) return;
                    // a divider between panes is grabbed, not clicked
                    if (app.multi()) {
                        const layout = app.tiles.?.layout();
                        for (layout.dividerList()) |d| {
                            if (d.rect.inset(-3).contains(b.x, b.y)) {
                                app.divider = d;
                                return;
                            }
                        }
                    }
                    // a click in a dock gives it the focus and starts nothing else (a dock holds nothing yet)
                    if (app.multi()) {
                        const layout = app.tiles.?.layout();
                        if (layout.paneAt(b.x, b.y)) |leaf| {
                            if (tiles.Dock.of(leaf.pane)) |dock| {
                                app.tiles.?.state.setFocus(leaf.pane);
                                try ui.dockClick(app.gpa, app.rt, keymapDock(dock), b.x - leaf.rect.x, b.y - leaf.rect.y);
                                return;
                            }
                            // a press in a terminal's cells gives it the focus and starts a selection there; the core's view keeps its own
                            if (app.tiles.?.termOf(leaf.pane)) |id| {
                                try app.focusPane(leaf.pane);
                                app.startTermSelection(id, leaf.rect, metrics(buffer).cell_width, buffer.line_height, b.x, b.y, b.mods.shift);
                                return;
                            }
                        }
                    }
                    const spot = app.paneAt(cx, b.x, b.y) orelse return;
                    // A click in a file tile gives its pane the focus, even when the core's focused view is already this view (the focus
                    // may have been a terminal's, which the core never saw).
                    if (app.tiles) |*t| {
                        if (t.paneOf(spot.view)) |p| {
                            t.state.setFocus(p);
                            t.last_view = spot.view;
                        }
                    }
                    if (spot.view != rt.focusedView()) try rt.run(.{ .view = .{ .focus = spot.view } });
                    const snap = try app.snapOf(spot.view);
                    _ = try refreshViewWith(rt, snap, spot.view, buffer, shell, spot.rect.w, spot.rect.h); // the rows as they are now, after the keys in this batch
                    if (hitWith(snap, buffer, shell, spot.rect.w, spot.rect.h, b.x - spot.rect.x, b.y - spot.rect.y)) |at| {
                        const now_ms: i64 = @intCast(@divTrunc(std.Io.Timestamp.now(rt.io, .awake).nanoseconds, std.time.ns_per_ms));
                        try rt.run(app.pointer.press(now_ms, at.line, at.cell, b.mods.shift));
                    }
                }
            },
            .focus => |f| if (!f) { // the release may never arrive once focus is gone
                app.endTermDrag();
                app.pointer.release();
            },
        }
    }

    pub fn update(app: *Desktop, cx: *gris.Context) void {
        app.bind(cx);
        app.syncTitle(cx);
        app.step(cx) catch |err| app.fail(cx, err);
    }

    /// Gives the window the title for the editor's root folder when it is not the one it has (a root change, the first frame).
    fn syncTitle(app: *Desktop, cx: *gris.Context) void {
        const fresh = windowTitle(app.gpa, app.rt.root, app.ui.home) catch return;
        if (std.mem.eql(u8, fresh, app.title)) {
            app.gpa.free(fresh);
            return;
        }
        app.gpa.free(app.title);
        app.title = fresh;
        cx.setTitle(fresh);
    }

    /// The cursor over the panes: a move cursor on a pane's grab handle (also while it is dragged), a hand over its other controls, a resize arrow
    /// on a divider. A faded cross keeps the plain arrow.
    fn pointerShape(app: *Desktop, cx: *gris.Context) void {
        if (app.ui.modal()) return;
        if (app.grab != null) return cx.setCursor(.move);
        if (app.controlCursor(cx)) |cursor| return cx.setCursor(cursor);
        if (!app.multi()) return;
        if (app.divider) |d| return cx.setCursor(dividerCursor(d.rect));
        const layout = app.tiles.?.layout();
        const px = cx.pointer.x;
        const py = cx.pointer.y;
        for (layout.dividerList()) |d| {
            if (d.rect.inset(-3).contains(px, py)) return cx.setCursor(dividerCursor(d.rect));
        }
    }

    fn step(app: *Desktop, cx: *gris.Context) !void {
        const rt = app.rt;
        const ui = app.ui;
        // the sizes from the settings (once) and any a chord or the palette asked for, before anything measures the faces
        app.applyFonts(cx);
        app.applyThemes();
        // This host has terminal panes when it was given a way to start one. Said here too, because a headless driver sets `spawn` after `main`.
        if (app.spawn != null) ui.terminal_supported = true;
        app.pollTerminals(cx);
        try app.syncPanes(cx);
        try app.serveTerminalRequest(cx);
        // The pane being dragged can go while the button is down (its shell ended): there is nothing left to drop.
        if (app.grab) |pane| if (app.tiles) |*t| {
            if (t.state.tree.leafOf(pane) == null) app.grab = null;
        };
        // The same for a terminal's selection drag: the selection stays, but the drag is over when its pane is gone.
        if (app.term_drag) |id| {
            const gone = if (app.tiles) |*t| t.paneOfTerm(id) == null else true;
            if (gone or app.terms.get(id) == null) app.endTermDrag();
        }
        if (app.close_armed) |armed| if (app.focusedTerm() != armed) {
            app.close_armed = null;
        };
        // One watch set for the window: the runtime's descriptors and the terminals' (a new one from the request above is in it too).
        var watch: [gris.Context.max_watch_fds]i32 = undefined;
        var n = rt.watchFds(&watch);
        if (n < watch.len) n += app.terms.watchFds(watch[n..]);
        cx.setWatchFds(watch[0..n]); // a server's or a terminal's answer wakes the window: no timer needed for it
        cx.wakeAfter(rt.idleWake()); // the runtime looks at the disk now and then (and listens to its servers), with the window idle
        app.layoutTerminals(cx);
        const buffer = cx.fonts().mono;
        const shell = cx.fonts().sans;

        if (app.grab != null) {
            cx.wakeAfter(0.03);
            cx.requestRedraw();
        }
        // a divider being dragged follows the pointer
        if (app.divider) |d| {
            if (app.multi()) {
                app.tiles.?.state.dragDivider(d, cx.pointer.x, cx.pointer.y);
                cx.wakeAfter(0.03);
                cx.requestRedraw();
            } else app.divider = null;
        }

        app.pointerShape(cx);

        // a terminal's selection drag is its own (it starts no editor selection): extend it, or scroll the history at the grid's edge
        if (app.term_drag != null and !ui.modal()) {
            app.dragTerminal(cx, metrics(buffer).cell_width, buffer.line_height);
        }

        // a drag: the loop sends no motion events, but the context says where the pointer is; ask for frames while the button is down
        if (app.pointer.down and !ui.modal()) {
            cx.wakeAfter(0.03);
            cx.requestRedraw();
            const view = rt.focusedView();
            const rect = app.rectOf(cx, view);
            const snap = try app.snapOf(view);
            _ = try refreshViewWith(rt, snap, view, buffer, shell, rect.w, rect.h);
            if (hitWith(snap, buffer, shell, rect.w, rect.h, cx.pointer.x - rect.x, @min(cx.pointer.y - rect.y, rect.h - 1))) |at| {
                if (app.pointer.drag(at.line, at.cell)) |c| try rt.run(c);
            }
        }

        if (!app.listen_tried and app.rt.agent.command.len > 0) {
            app.listen_tried = true;
            if (app.listening) |slot| if (slot.* == null) if (app.environ) |env| {
                if (listening_mod.begin(slot, app.gpa, app.rt.io, env, app.rt.root, slot, postNothing)) |note| {
                    defer app.gpa.free(note);
                    try app.ui.say(app.gpa, "{s}", .{note});
                }
                if (slot.* != null) app.ui.listen = listening_mod.control(slot);
            };
        }
        // The listener's peers are served here, on the editor's thread, at every turn: the transport's doorbell wakes nothing in this loop, so a short timer stands in for it
        if (app.listening) |slot| if (slot.*) |*l| {
            l.serve(rt);
            if (l.attachedChanged()) cx.requestRedraw(); // the bar says who is attached
            cx.wakeAfter(0.05);
        };
        try rt.poll();
        // something the runtime did on its own that is worth showing: a message, or colours that arrived
        // the agent said something the open pane has not drawn (`agentSync` takes the thread again when the frame draws)
        const changed = rt.events().len > 0 or rt.takeRedraw() or (ui.agentWatching() and ui.agent_seen != rt.agentVersion());
        if (app.listening) |slot| if (slot.*) |*l| try l.observe(rt); // the listener copies the runtime's events before the UI reports them
        try ui.reportEvents(app.gpa, rt);
        if (!ui.running) cx.quit();
        if (rt.busy()) cx.wakeAfter(0); // a parse left unfinished: the next slice does not wait
        if (changed) cx.requestRedraw();
        app.drop_text = false;
    }

    pub fn draw(app: *const Desktop, g: *const gris.Frame, c: *gris.Canvas) void {
        _ = app.frame_arena.reset(.retain_capacity);
        paint(app, g, c) catch |err| std.log.err("drawing a frame failed: {s}", .{@errorName(err)});
    }

    fn paint(app: *const Desktop, g: *const gris.Frame, c: *gris.Canvas) !void {
        if (app.multi()) return drawPanes(app, g, c);
        try desktopDraw(c, g.fonts.mono, g.fonts.sans, &app.palette, app.rt, app.snap, app.ui, app.frame_arena.allocator(), g.body.w, g.body.h);
        // the same controls at the same corner with one pane and no dock: the whole panes' area is that pane
        const t = if (app.tiles) |t| t else return;
        const pane = t.paneOf(app.rt.focusedView()) orelse return;
        const rect = panesBody(g.body, metrics(g.fonts.sans).line_height);
        if (!app.controlsShown(pane, rect, g.pointer.x, g.pointer.y)) return;
        pane_bar.draw(c, &app.palette, rect, @floatFromInt(app.rt.settings.pane_grab), app.canClosePane(pane));
    }
};

/// The program a terminal pane starts: the user's shell (`$SHELL`, else `/bin/sh`; `%COMSPEC%`, else `cmd.exe`, on Windows).
fn shellPath(env: *const std.process.Environ.Map) []const u8 {
    if (builtin.os.tag == .windows) return env.get("COMSPEC") orelse "cmd.exe";
    return env.get("SHELL") orelse "/bin/sh";
}

/// The listener's doorbell: this window's loop is woken by its own timer (`Desktop.update`), so the transport's threads have nothing to ring.
fn postNothing(ctx: *anyopaque) bool {
    _ = ctx;
    return true;
}

/// The window's icon, raw RGBA (`scripts/make-icons.sh` makes the files from docs/logo/lcod-icon.svg): small for the title bar, bigger for the taskbar.
const window_icons = [_]gris.Icon{
    .{ .w = 16, .h = 16, .rgba = @embedFile("icons/lcod-16.rgba") },
    .{ .w = 32, .h = 32, .rgba = @embedFile("icons/lcod-32.rgba") },
    .{ .w = 64, .h = 64, .rgba = @embedFile("icons/lcod-64.rgba") },
    .{ .w = 128, .h = 128, .rgba = @embedFile("icons/lcod-128.rgba") },
};

/// The window's title: `lcod - {root}` with the home folder as `~`, as the status bar shows the root; just `lcod` when there is no root. Allocated from `gpa`.
fn windowTitle(gpa: std.mem.Allocator, root: []const u8, home: []const u8) ![]u8 {
    if (root.len == 0) return gpa.dupe(u8, "lcod");
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const shown = try keymap.status.homeRelative(arena.allocator(), root, home);
    return std.fmt.allocPrint(gpa, "lcod - {s}", .{shown});
}

test "the window's title is lcod and the root folder, with ~ for the home, and lcod alone with no root" {
    const gpa = std.testing.allocator;
    const a = try windowTitle(gpa, "/home/ada/code/lcod", "/home/ada");
    defer gpa.free(a);
    try std.testing.expectEqualStrings("lcod - ~/code/lcod", a);
    const b = try windowTitle(gpa, "/srv/work", "/home/ada");
    defer gpa.free(b);
    try std.testing.expectEqualStrings("lcod - /srv/work", b);
    const c = try windowTitle(gpa, "", "/home/ada");
    defer gpa.free(c);
    try std.testing.expectEqualStrings("lcod", c);
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;

    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var cli_buffer: [4096]u8 = undefined;
    const files = switch (try keymap.cli.parse(init.arena.allocator(), args)) {
        .version => {
            var out = std.Io.File.stdout().writerStreaming(io, &cli_buffer);
            try keymap.cli.writeVersion(&out.interface, "lcod-desktop", build_options.version);
            return out.flush();
        },
        .help => {
            var out = std.Io.File.stdout().writerStreaming(io, &cli_buffer);
            try keymap.cli.writeUsage(&out.interface, "lcod-desktop", cli_env);
            return out.flush();
        },
        .unknown => |option| {
            var out = std.Io.File.stderr().writerStreaming(io, &cli_buffer);
            try keymap.cli.writeUnknown(&out.interface, "lcod-desktop", option);
            try out.flush();
            std.process.exit(2);
        },
        // the embedded mode is the terminal editor's
        .embed => {
            var out = std.Io.File.stderr().writerStreaming(io, &cli_buffer);
            try keymap.cli.writeUnknown(&out.interface, "lcod-desktop", "--embed");
            try out.flush();
            std.process.exit(2);
        },
        // the listener is the terminal editor's so far (the desktop's loop is gris's: the transport only needs a doorbell into it)
        .listen => {
            var out = std.Io.File.stderr().writerStreaming(io, &cli_buffer);
            try keymap.cli.writeUnknown(&out.interface, "lcod-desktop", "--listen");
            try out.flush();
            std.process.exit(2);
        },
        .run => |files| files,
    };

    // with no file the first buffer is an empty untitled one; the first file on the command line replaces it
    var rt = try editor.Runtime.init(gpa, init.io, ".", "untitled", "");
    defer rt.deinit();
    try rt.configureServers(init.arena.allocator(), init.environ_map);
    const settings_problem = try rt.loadSettings(init.environ_map);
    defer if (settings_problem) |p| gpa.free(p);
    // Unsaved text is kept against a crash, next to the settings file (`runtime_recover.zig`). `LCOD_NO_RECOVERY`, like the other
    // `LCOD_NO_*` switches, turns it off.
    if (init.environ_map.get("LCOD_NO_RECOVERY") == null) try rt.recoverEnable();
    rt.vcs.enabled = init.environ_map.get("LCOD_NO_VCS") == null;
    var window_clipboard: WindowClipboard = .{ .gpa = gpa };
    var ui: keymap.Ui = .{ .clipboard = window_clipboard.clipboard() };
    initUi(&ui);
    ui.loadZone(gpa, rt.io);
    // The global bar writes the root folder as `~/...` under this; the arena outlives the loop.
    ui.home = try init.arena.allocator().dupe(u8, if (builtin.os.tag == .windows)
        init.environ_map.get("USERPROFILE") orelse ""
    else
        init.environ_map.get("HOME") orelse "");
    // The user's leader chords. A file that did not parse has no bindings, so a settings problem wins when both are there: nothing of that file was applied.
    const bindings_problem = try ui.applyBindings(gpa, rt.settings.bindings);
    defer if (bindings_problem) |p| gpa.free(p);
    if (settings_problem) |problem| {
        try ui.say(gpa, "{s}", .{problem});
    } else if (bindings_problem) |problem| {
        try ui.say(gpa, "{s}", .{problem});
    }
    defer ui.deinit(gpa);
    var snap = editor.Snapshot.init(gpa);
    defer snap.deinit();
    var pointer: keymap.Mouse = .{};
    var frame_arena = std.heap.ArenaAllocator.init(gpa);
    defer frame_arena.deinit();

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
    try ui.reportEvents(gpa, &rt);

    // An agent reads the editor through `lcod-mcp`, which needs the editor's socket: listen when one is set (the person's `--listen` is the terminal editor's)
    if (rt.agent.tools_command.len == 0) rt.agent.tools_command = try listening_mod.siblingTool(init.arena.allocator(), io, "lcod-mcp");
    var listening: ?listening_mod.Listening = null;
    var listen_note: ?[]u8 = null;
    defer if (listen_note) |n| gpa.free(n);
    defer if (listening) |*l| l.deinit();
    if (rt.agent.command.len > 0) {
        listen_note = listening_mod.begin(&listening, gpa, io, init.environ_map, rt.root, &listening, postNothing);
        if (listening != null) ui.listen = listening_mod.control(&listening);
        if (listen_note) |n| try ui.say(gpa, "{s}", .{n});
    }

    var app: Desktop = .{ .environ = init.environ_map, .listen_tried = rt.agent.command.len > 0, .listening = &listening, .gpa = gpa, .rt = &rt, .ui = &ui, .snap = &snap, .pointer = &pointer, .frame_arena = &frame_arena, .clip = &window_clipboard };
    defer app.snaps.deinit(gpa);
    defer app.terms.deinit(gpa);
    defer gpa.free(app.theme_name);
    defer gpa.free(app.title);
    // The terminal panes' shell, started in the editor's root when one is opened. It outlives the loop below (the spawn keeps a pointer to it).
    var shell: terminals.Shell = .{ .shell_path = shellPath(init.environ_map), .cwd = rt.root };
    app.shell = &shell;
    app.spawn = shell.spawn();
    try gris.run(Desktop, &app, init, .{
        .title = "lcod", // the first frame gives it the root folder (`Desktop.syncTitle`)
        // the desktop entry is lcod-desktop.desktop: Wayland and the launchers match the window to it (and its icon) by this name
        .app_id = "lcod-desktop",
        .icons = &window_icons,
        .env_prefix = "LCOD",
        .width = 800,
        .height = 520,
        // the buffer's face is the monospace one; the chrome uses the sans face in the monospace family until the themes give it one of its own
        .mono = .{ .family = "monospace", .px = @floatFromInt(rt.settings.font_size) },
        .sans = .{ .family = "monospace", .px = @floatFromInt(rt.settings.shell_font_size) },
    });
    if (app.failed) |err| return err;
    // A quit the user asked for (Ctrl+Q, the leader, or the window's close button, which asks the same) means the recovered copies are
    // not needed; an error, a signal or a lost display connection is not a quit, and keeps them (so does `deinit`). Never in a `defer`:
    // only here is it known why the window went.
    if (!app.ui.running) rt.recoverDiscard();
}

test "typing arrives as events in a headless window, and what is drawn can be read back" {
    const Probe = struct {
        text: u21 = 0,
        pub fn input(app: *@This(), cx: *gris.Context, ev: gris.Input) void {
            _ = cx;
            if (ev == .text) app.text = ev.text;
        }
        pub fn draw(app: *const @This(), g: *const gris.Frame, c: *gris.Canvas) void {
            _ = app;
            c.rect(g.body, .{ .fill = gris.Color.rgb(1, 2, 3) });
        }
    };
    var probe: Probe = .{};
    var d = try gris.testing.Driver(Probe).init(&probe, 64, 48);
    defer d.deinit();
    d.text("a");
    d.step();
    try std.testing.expectEqual(@as(u21, 'a'), probe.text);
    var pixels: [64 * 48 * 4]u8 = undefined;
    try d.e.readPixels(&pixels);
    try std.testing.expectEqualSlices(u8, &.{ 1, 2, 3, 255 }, pixels[0..4]);
}

/// A runtime and its UI state, for the tests: what `main` holds.
const App = struct {
    rt: editor.Runtime,
    ui: keymap.Ui = .{},
    clipboard: keymap.MemoryClipboard,

    fn init(app: *App, name: []const u8, contents: []const u8) !void {
        app.* = .{
            .rt = try editor.Runtime.init(std.testing.allocator, std.testing.io, ".", name, contents),
            .clipboard = .init(std.testing.allocator),
        };
        app.ui.clipboard = app.clipboard.clipboard();
    }

    /// A window on a real file in `root` (a directory that exists), so the buffer has a kind: its comment prefix and syntax come from the name.
    fn initFile(app: *App, root: []const u8, file: []const u8) !void {
        app.* = .{
            .rt = try editor.Runtime.init(std.testing.allocator, std.testing.io, root, "scratch", ""),
            .clipboard = .init(std.testing.allocator),
        };
        app.ui.clipboard = app.clipboard.clipboard();
        _ = try app.rt.open(file);
    }

    fn deinit(app: *App) void {
        app.clipboard.deinit();
        app.ui.deinit(std.testing.allocator);
        app.rt.deinit();
    }

    fn key(app: *App, k: gris.Key, char: u21, mods: gris.Mods) !void {
        try handleKey(std.testing.allocator, &app.rt, &app.ui, k, char, mods);
    }

    /// Alt+K, then the letters.
    fn chord(app: *App, letters: []const u8) !void {
        try app.key(.k, 'k', .{ .alt = true });
        for (letters) |c| try app.key(std.meta.stringToEnum(gris.Key, &.{c}).?, c, .{});
    }

    fn typeText(app: *App, s: []const u8) !void {
        for (s) |c| try handleText(std.testing.allocator, &app.rt, &app.ui, c);
    }

    /// The whole text of the current buffer, as the snapshot shows it (one row per line; tests use short texts).
    fn expectText(app: *App, want: []const u8) !void {
        var snap = editor.Snapshot.init(std.testing.allocator);
        defer snap.deinit();
        _ = try app.rt.snapshot(&snap, 100, 0);
        var got: std.ArrayList(u8) = .empty;
        defer got.deinit(std.testing.allocator);
        for (snap.rows(), 0..) |row, n| {
            if (n > 0) try got.append(std.testing.allocator, '\n');
            try got.appendSlice(std.testing.allocator, row.text);
        }
        try std.testing.expectEqualStrings(want, got.items);
    }

    fn meta(app: *App, snap: *editor.Snapshot) !void {
        _ = try app.rt.snapshot(snap, 10, 0);
    }
};

test "the leader's comment chord toggles every line the selection touches (a window has no Ctrl+/)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "a.zig", .data = "a\n  b\n\nc\n" });
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    var app: App = undefined;
    try app.initFile(root, "a.zig");
    defer app.deinit();
    try app.rt.run(.select_all);
    try app.chord("tm");
    try app.expectText("// a\n//   b\n\n// c\n");
    try app.chord("tm");
    try app.expectText("a\n  b\n\nc\n");
    // and the palette entry exists with the chord shown (the shortcuts test above covers the key table)
    try app.rt.run(.{ .move = .{ .to = 0 } });
    try app.chord("tm");
    try app.expectText("// a\n  b\n\nc\n");
}

/// A headless app that draws what a test gives it over the plain background: for the pieces of painting (a popup, a list) that a test checks without the
/// editor around them. `paint` is called with the test's own state.
const Painter = struct {
    state: *anyopaque,
    paint: ?*const fn (state: *anyopaque, c: *gris.Canvas, g: *const gris.Frame) void = null,

    pub fn draw(app: *const Painter, g: *const gris.Frame, c: *gris.Canvas) void {
        c.rect(g.body, .{ .fill = theme.dark.bg });
        if (app.paint) |f| f(app.state, c, g);
    }
};

/// The desktop app as a headless test drives it: a `Desktop` over the test's runtime and UI, with its own pointer, snapshot and frame
/// arena, stepped through the real loop (`gris.testing.Driver`). A test that has no window or no font is skipped.
const Rig = struct {
    desktop: Desktop,
    snap: editor.Snapshot,
    pointer: keymap.Mouse = .{},
    arena: std.heap.ArenaAllocator,
    clip: WindowClipboard,
    driver: gris.testing.Driver(Desktop),
    width: f32,
    height: f32,

    fn init(rig: *Rig, app: *App, w: c_int, h: c_int) !void {
        rig.* = .{
            .desktop = undefined,
            .snap = editor.Snapshot.init(std.testing.allocator),
            .arena = std.heap.ArenaAllocator.init(std.testing.allocator),
            .clip = .{ .gpa = std.testing.allocator },
            .driver = undefined,
            .width = @floatFromInt(w),
            .height = @floatFromInt(h),
        };
        errdefer rig.snap.deinit();
        errdefer rig.arena.deinit();
        rig.desktop = .{ .gpa = std.testing.allocator, .rt = &app.rt, .ui = &app.ui, .snap = &rig.snap, .pointer = &rig.pointer, .frame_arena = &rig.arena, .clip = &rig.clip };
        rig.driver = gris.testing.Driver(Desktop).init(&rig.desktop, w, h) catch return error.SkipZigTest;
    }

    fn deinit(rig: *Rig) void {
        rig.driver.deinit();
        rig.desktop.terms.deinit(std.testing.allocator);
        rig.desktop.snaps.deinit(std.testing.allocator);
        std.testing.allocator.free(rig.desktop.theme_name);
        std.testing.allocator.free(rig.desktop.title);
        rig.snap.deinit();
        rig.arena.deinit();
    }

    /// One turn of the loop: the events injected, `update`, and a draw.
    fn step(rig: *Rig) void {
        rig.driver.step();
    }

    fn font(rig: *Rig) *gris.Font {
        return rig.driver.cx().fonts().mono;
    }

    /// The window, as the old frame said it (`frame.bounds`).
    fn frame(rig: *const Rig) struct { bounds: gris.Rect } {
        return .{ .bounds = .{ .w = rig.width, .h = rig.height } };
    }

    /// What the last draw left on the screen, as RGBA rows.
    fn pixels(rig: *Rig, out: []u8) !void {
        try rig.driver.e.readPixels(out);
    }
};

test "a selection and the carets are drawn in their own colors (headless)" {
    var app: App = undefined;
    try app.init("t", "abcdef\nabcdef");
    defer app.deinit();
    var h: Rig = undefined;
    try h.init(&app, 320, 120);
    defer h.deinit();
    const font = h.font();
    try app.rt.run(.{ .move = .right });
    try app.rt.run(.{ .extend = .right });
    try app.rt.run(.{ .extend = .right }); // "bc" selected on line 1, its head after the c
    try app.rt.run(.add_cursor_below); // the primary caret goes to line 2, after the c

    h.step();
    const frame = h.frame();

    var pixels: [320 * 120 * 4]u8 = undefined;
    try h.pixels(&pixels);
    const lay = Layout.compute(frame.bounds.w, frame.bounds.h, font, 2);
    const first = lay.lineRect(0);
    const second = lay.lineRect(1);

    // the middle of the selected "bc", on the row's top edge (no glyph reaches it)
    const cw = metrics(font).cell_width;
    const mid = first.x + 2 * cw; // the middle of cells 1 and 2, the selected "bc"
    try expectPixel(&pixels, mid, first.y + 1, theme.dark.selection);
    // the extra caret, at the head of the selection, and the primary caret on the next line
    try expectPixel(&pixels, first.x + 3 * cw + 1, first.y + first.h / 2, theme.dark.caret_extra);
    try expectPixel(&pixels, second.x + 3 * cw + 1, second.y + second.h / 2, theme.dark.caret);
}

fn isPixel(pixels: []const u8, x: f32, y: f32, want: gris.Color) bool {
    const i = (@as(usize, @intFromFloat(y)) * 320 + @as(usize, @intFromFloat(x))) * 4;
    return std.mem.eql(u8, &.{ want.r, want.g, want.b }, pixels[i..][0..3]);
}

fn expectPixel(pixels: []const u8, x: f32, y: f32, want: gris.Color) !void {
    const i = (@as(usize, @intFromFloat(y)) * 320 + @as(usize, @intFromFloat(x))) * 4;
    try std.testing.expectEqualSlices(u8, &.{ want.r, want.g, want.b }, pixels[i..][0..3]);
}

test "box lines and blocks join from one row to the next, with no gap (headless)" {
    var app: App = undefined;
    try app.init("t", "a\u{2502}\u{2588}\na\u{2502}\u{2588}");
    defer app.deinit();
    var h: Rig = undefined;
    try h.init(&app, 320, 120);
    defer h.deinit();
    const font = h.font();
    h.step();
    var pixels: [320 * 120 * 4]u8 = undefined;
    try h.pixels(&pixels);
    const lay = Layout.compute(h.frame().bounds.w, h.frame().bounds.h, font, 2);
    const first = lay.lineRect(0);
    const second = lay.lineRect(1);
    const cw = metrics(font).cell_width;
    // where the thin line is in its cell, read off the first row: that depends on the font's cell width
    var column = @round(first.x + cw);
    while (column < first.x + 2 * cw and !isPixel(&pixels, column, @round(first.y + first.h / 2), theme.dark.text)) column += 1;
    // every pixel row of the two lines, down the vertical bar and down the block
    var y = @ceil(first.y);
    while (y < @floor(second.y + second.h)) : (y += 1) {
        try expectPixel(&pixels, column, y, theme.dark.text);
        try expectPixel(&pixels, first.x + 2.5 * cw, y, theme.dark.text);
    }
}

test "carets on neighbouring rows join into one bar (headless)" {
    var app: App = undefined;
    try app.init("t", "abc\nabc\nabc");
    defer app.deinit();
    var h: Rig = undefined;
    try h.init(&app, 320, 120);
    defer h.deinit();
    const font = h.font();
    try app.rt.run(.add_cursor_below);
    try app.rt.run(.add_cursor_below); // carets on all three lines; the primary is the last

    h.step();
    var pixels: [320 * 120 * 4]u8 = undefined;
    try h.pixels(&pixels);
    const lay = Layout.compute(h.frame().bounds.w, h.frame().bounds.h, font, 3);
    const first = lay.lineRect(0);
    const third = lay.lineRect(2);
    var y = @ceil(first.y);
    while (y < @floor(third.y)) : (y += 1) try expectPixel(&pixels, first.x + 1, y, theme.dark.caret_extra);
    while (y < @floor(third.y + third.h)) : (y += 1) try expectPixel(&pixels, first.x + 1, y, theme.dark.caret);
}

test "a search match is drawn behind its text, from the editor's decorations (headless)" {
    const gpa = std.testing.allocator;

    var app: App = undefined;
    try app.init("t", "abcdef");
    defer app.deinit();
    var h: Rig = undefined;
    try h.init(&app, 320, 120);
    defer h.deinit();
    const font = h.font();
    const id = (try app.rt.buffers(gpa));
    const buffer = id[0].id;
    gpa.free(id);
    try app.rt.setDecorations(buffer, .search, &.{.{ .start = 2, .end = 4, .kind = .match }});

    h.step();
    const frame = h.frame();
    var pixels: [320 * 120 * 4]u8 = undefined;
    try h.pixels(&pixels);
    const lay = Layout.compute(frame.bounds.w, frame.bounds.h, font, 1);
    const r = lay.lineRect(0);
    // on the row's top edge, in the middle of "cd" (no glyph reaches it), and outside the match
    const cw = metrics(font).cell_width;
    try expectPixel(&pixels, r.x + 3 * cw, r.y + 1, theme.dark.match); // the middle of cells 2 and 3, "cd"
    try expectPixel(&pixels, r.x + 5 * cw + 1, r.y + 1, theme.dark.current_line);
}

test "a click in a scrolled view counts from the line's start, not the view's (headless)" {
    const gpa = std.testing.allocator;

    var line: [200]u8 = undefined;
    for (&line, 0..) |*c, i| c.* = 'a' + @as(u8, @intCast(i % 26));
    var app: App = undefined;
    try app.init("t", &line);
    defer app.deinit();
    var h: Rig = undefined;
    try h.init(&app, 320, 120);
    defer h.deinit();
    const font = h.font();
    var snap = editor.Snapshot.init(gpa);
    defer snap.deinit();

    const lay = try refresh(&app.rt, &snap, font, 320, 120);
    try app.rt.run(.{ .move = .line_end });
    _ = try refresh(&app.rt, &snap, font, 320, 120);
    try std.testing.expect(snap.left > 0); // the caret at the end scrolled the view

    const cw = metrics(font).cell_width;
    const here = hit(&snap, font, 320, 120, lay.text.x + 2 * cw + 1, lay.line_h / 2).?;
    try std.testing.expectEqual(@as(usize, snap.left + 2), here.cell);
}

test "a scrolled row is drawn from the view's left edge (headless)" {
    const gpa = std.testing.allocator;

    var line: [200]u8 = undefined;
    for (&line, 0..) |*c, i| c.* = 'a' + @as(u8, @intCast(i % 26));
    var app: App = undefined;
    try app.init("t", &line);
    defer app.deinit();
    var h: Rig = undefined;
    try h.init(&app, 320, 120);
    defer h.deinit();
    const font = h.font();
    const id = try app.rt.buffers(gpa);
    const buffer = id[0].id;
    gpa.free(id);

    const lay = try refresh(&app.rt, &h.snap, font, 320, 120);
    try app.rt.run(.{ .move = .line_end });
    _ = try refresh(&app.rt, &h.snap, font, 320, 120);
    try std.testing.expect(h.snap.left > 2); // a few cells left of the view, and the match over some of them
    // a match wholly right of the left edge, wherever the scroll landed
    try app.rt.setDecorations(buffer, .search, &.{.{ .start = h.snap.left + 2, .end = h.snap.left + 6, .kind = .match }});

    h.step();
    var pixels: [320 * 120 * 4]u8 = undefined;
    try h.pixels(&pixels);
    const r = lay.lineRect(0);
    const cw = metrics(font).cell_width;
    // cells 2 to 5 of the view: the top edge of the row, where no glyph reaches
    try expectPixel(&pixels, r.x + 4 * cw, r.y + 1, theme.dark.match);
    // and the cells left of the match are not painted by it
    try expectPixel(&pixels, r.x + 1 * cw + 1, r.y + 1, theme.dark.current_line);
}

test "the bracket pair next to the caret is a bar under each delimiter, from the editor's decorations (headless)" {
    const gpa = std.testing.allocator;

    var app: App = undefined;
    try app.init("t", "abcdef");
    defer app.deinit();
    var h: Rig = undefined;
    try h.init(&app, 320, 120);
    defer h.deinit();
    const font = h.font();
    const id = (try app.rt.buffers(gpa));
    const buffer = id[0].id;
    gpa.free(id);
    try app.rt.setDecorations(buffer, .pair, &.{ .{ .start = 1, .end = 2, .kind = .pair }, .{ .start = 4, .end = 5, .kind = .pair } });

    h.step();
    const frame = h.frame();
    var pixels: [320 * 120 * 4]u8 = undefined;
    try h.pixels(&pixels);
    const lay = Layout.compute(frame.bounds.w, frame.bounds.h, font, 1);
    const r = lay.lineRect(0);
    const cw = metrics(font).cell_width;
    // the bottom edge of the row (no glyph reaches it): coloured under cells 1 and 4, and not under 2
    try expectPixel(&pixels, r.x + cw + cw / 2, r.y + r.h - 1, theme.dark.pair);
    try expectPixel(&pixels, r.x + 4 * cw + cw / 2, r.y + r.h - 1, theme.dark.pair);
    try expectPixel(&pixels, r.x + 2 * cw + cw / 2, r.y + r.h - 1, theme.dark.current_line);
}

test "a selection is drawn over a search match under it, and a diagnostic marks its line in the gutter (headless)" {
    const gpa = std.testing.allocator;

    var app: App = undefined;
    try app.init("t", "abcdef\nxyz");
    defer app.deinit();
    var h: Rig = undefined;
    try h.init(&app, 320, 120);
    defer h.deinit();
    const font = h.font();
    const id = (try app.rt.buffers(gpa));
    const buffer = id[0].id;
    gpa.free(id);
    try app.rt.run(.{ .move = .right });
    try app.rt.run(.{ .extend = .right });
    try app.rt.run(.{ .extend = .right }); // "bc" selected
    try app.rt.setDecorations(buffer, .search, &.{.{ .start = 1, .end = 3, .kind = .match }}); // the same cells
    try app.rt.setDecorations(buffer, .diagnostics, &.{.{ .start = 7, .end = 8, .kind = .diagnostic_error }}); // the "x" on line 2

    h.step();
    const frame = h.frame();
    var pixels: [320 * 120 * 4]u8 = undefined;
    try h.pixels(&pixels);
    const lay = Layout.compute(frame.bounds.w, frame.bounds.h, font, 2);
    const cw = metrics(font).cell_width;
    const first = lay.lineRect(0);
    const second = lay.lineRect(1);
    try expectPixel(&pixels, first.x + 2 * cw, first.y + 1, theme.dark.selection); // not the match's colour
    // the mark is in the breakpoint's column; the line without a diagnostic has none
    try expectPixel(&pixels, cw / 2, second.y + second.h / 2, theme.dark.diag_error);
    try expectPixel(&pixels, cw / 2, first.y + first.h / 2, theme.dark.gutter);
}

test "the leader walks the chord tree, and an action runs only when it applies" {
    var app: App = undefined;
    try app.init("t", "hello");
    defer app.deinit();

    // upper case with nothing selected: the chord completes and nothing happens
    try app.key(.k, 'k', .{ .alt = true });
    try std.testing.expect(app.ui.chord.active());
    try app.key(.t, 't', .{});
    try app.key(.c, 'c', .{});
    try app.key(.u, 'u', .{});
    try std.testing.expect(!app.ui.chord.active());
    try app.expectText("hello");

    try app.rt.run(.select_all);
    try app.key(.k, 'k', .{ .ctrl = true }); // the fallback leader
    try app.key(.t, 't', .{});
    try app.key(.c, 'c', .{});
    try app.key(.u, 'u', .{});
    try app.expectText("HELLO");
}

test "a chord goes by the character a key types, so it means the same on another layout" {
    var app: App = undefined;
    try app.init("t", "hi");
    defer app.deinit();

    // a French layout: the key in the Q position types a. The chord is leader, e, a: select all.
    try app.key(.k, 'k', .{ .alt = true });
    try app.key(.e, 'e', .{});
    try app.key(.q, 'a', .{});
    var snap = editor.Snapshot.init(std.testing.allocator);
    defer snap.deinit();
    _ = try app.rt.snapshot(&snap, 4, 0);
    try std.testing.expect(snap.rows()[0].ranges.len > 0);
}

test "Esc leaves the chord without collapsing the carets, and the leader's quit is a shell action" {
    var app: App = undefined;
    try app.init("t", "a\nb");
    defer app.deinit();
    try app.rt.run(.add_cursor_below);

    try app.key(.k, 'k', .{ .alt = true });
    try app.key(.escape, 0, .{});
    try std.testing.expect(!app.ui.chord.active());
    var snap = editor.Snapshot.init(std.testing.allocator);
    defer snap.deinit();
    try app.meta(&snap);
    try std.testing.expectEqual(@as(usize, 2), snap.selection_count); // Esc was the chord's, not the editor's

    try app.key(.k, 'k', .{ .alt = true });
    try app.key(.q, 'q', .{});
    try std.testing.expect(!app.ui.running);
}

test "arrows walk the which-key list and Enter goes in or runs, without moving the caret or typing" {
    var app: App = undefined;
    try app.init("t", "hello");
    defer app.deinit();
    var snap = editor.Snapshot.init(std.testing.allocator);
    defer snap.deinit();

    try app.key(.k, 'k', .{ .alt = true });
    try app.key(.down, 0, .{});
    try std.testing.expectEqual(@as(usize, 1), app.ui.chord.selection());
    try app.key(.up, 0, .{});
    try app.key(.up, 0, .{}); // Up on the first row: the last
    try std.testing.expectEqual(keymap.root.len - 1, app.ui.chord.selection());
    try app.key(.home, 0, .{});
    try app.key(.right, 0, .{}); // into the first menu
    try std.testing.expectEqualStrings("f", app.ui.chord.path());
    try app.key(.left, 0, .{}); // and back up
    try std.testing.expect(app.ui.chord.active());
    try std.testing.expectEqualStrings("", app.ui.chord.path());
    try app.key(.escape, 0, .{});
    try std.testing.expect(!app.ui.chord.active());
    _ = try app.rt.snapshot(&snap, 4, 0);
    try std.testing.expectEqual(@as(usize, 0), snap.position.col); // the arrows were the chord's, not the caret's
    try app.expectText("hello");

    // Enter: text, case, upper case, on a selection
    try app.rt.run(.select_all);
    try app.key(.k, 'k', .{ .alt = true });
    for (0..3) |_| try app.key(.down, 0, .{}); // files, buffers, edit, text
    for (0..3) |_| try app.key(.enter, 0, .{}); // into text, into case, upper case
    try app.expectText("HELLO");
    try std.testing.expect(!app.ui.chord.active());
}

test "the which-key list is drawn over the text while the leader is open (headless)" {
    const gpa = std.testing.allocator;

    var app: App = undefined;
    try app.init("t", "abc");
    defer app.deinit();
    var h: Rig = undefined;
    try h.init(&app, 320, 420);
    defer h.deinit();
    const font = h.font();
    const frame = h.frame();
    const pane = panesBody(.{ .w = frame.bounds.w, .h = frame.bounds.h }, metrics(font).line_height);
    const lay = Layout.compute(pane.w, pane.h, font, 1);
    // a point in the last popup row, at its right end, where no glyph reaches (the rows' text and details do not go that far), and it is
    // not the selected row (the first entry is selected)
    const x = frame.bounds.w - 4;
    // the list is a header row and one row per entry, bottom-aligned above the pane's bar
    const y = lay.text.h - 0.5 * lay.line_h;

    var pixels: [320 * 420 * 4]u8 = undefined;
    var snap = editor.Snapshot.init(gpa);
    defer snap.deinit();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    for ([_]bool{ false, true }) |open| {
        if (open) app.ui.chord.begin();
        h.step();
        try h.pixels(&pixels);
        const i = (@as(usize, @intFromFloat(y)) * 320 + @as(usize, @intFromFloat(x))) * 4;
        const want = if (open) theme.dark.popup else theme.dark.bg;
        try std.testing.expectEqualSlices(u8, &.{ want.r, want.g, want.b }, pixels[i..][0..3]);
    }
}

test "the leader's buffers menu opens, switches and closes buffers" {
    var app: App = undefined;
    try app.init("one", "first");
    defer app.deinit();
    var snap = editor.Snapshot.init(std.testing.allocator);
    defer snap.deinit();

    try app.chord("bc"); // a new buffer
    try app.meta(&snap);
    try std.testing.expectEqual(@as(usize, 2), snap.buffer_count);
    try std.testing.expectEqualStrings("untitled", snap.name);

    try app.chord("bp"); // back to the first
    try app.meta(&snap);
    try std.testing.expectEqualStrings("one", snap.name);

    try app.chord("bd"); // closes it, and the other one is current
    try app.meta(&snap);
    try std.testing.expectEqual(@as(usize, 1), snap.buffer_count);
    try std.testing.expectEqualStrings("untitled", snap.name);
}

test "the buffer picker is the host's: it lists, moves, and runs the core's switch command" {
    var app: App = undefined;
    try app.init("one", "x");
    defer app.deinit();
    _ = try app.rt.open("desktop-test-two"); // a file that does not exist yet: an empty buffer
    _ = try app.rt.open("desktop-test-three"); // the order of use: one, two, three
    var snap = editor.Snapshot.init(std.testing.allocator);
    defer snap.deinit();

    try app.chord("bb");
    try std.testing.expect(app.ui.picker.open);
    try std.testing.expectEqualStrings("desktop-test-three", app.ui.picker.items[0].name); // most recently used first
    try std.testing.expectEqual(@as(usize, 1), app.ui.picker.selected); // and the previous one selected

    // while it is open, keys are the picker's: a letter does nothing, Down moves, Esc leaves without switching
    try app.key(.x, 'x', .{});
    try app.key(.down, 0, .{});
    try std.testing.expectEqual(@as(usize, 2), app.ui.picker.selected);
    try app.key(.escape, 0, .{});
    try std.testing.expect(!app.ui.picker.open);
    try app.meta(&snap);
    try std.testing.expectEqualStrings("desktop-test-three", snap.name);

    // open again and take the previous one with Enter
    try app.chord("bb");
    try app.key(.enter, 0, .{});
    try std.testing.expect(!app.ui.picker.open);
    try app.meta(&snap);
    try std.testing.expectEqualStrings("desktop-test-two", snap.name);
}

const FileFixture = struct {
    tmp: std.testing.TmpDir,
    root: [:0]u8,
    app: App,

    fn init(fx: *FileFixture, files: []const [2][]const u8) !void {
        const gpa = std.testing.allocator;
        fx.tmp = std.testing.tmpDir(.{ .iterate = true });
        errdefer fx.tmp.cleanup();
        for (files) |f| try fx.tmp.dir.writeFile(std.testing.io, .{ .sub_path = f[0], .data = f[1] });
        fx.root = try fx.tmp.dir.realPathFileAlloc(std.testing.io, ".", gpa);
        errdefer gpa.free(fx.root);
        fx.app = .{ .rt = try editor.Runtime.init(gpa, std.testing.io, fx.root, "untitled", ""), .clipboard = .init(gpa) };
        fx.app.ui.clipboard = fx.app.clipboard.clipboard();
    }

    fn deinit(fx: *FileFixture) void {
        fx.app.deinit();
        std.testing.allocator.free(fx.root);
        fx.tmp.cleanup();
    }

    fn expectFile(fx: *FileFixture, name: []const u8, want: []const u8) !void {
        const got = try fx.tmp.dir.readFileAlloc(std.testing.io, name, std.testing.allocator, .limited(1 << 20));
        defer std.testing.allocator.free(got);
        try std.testing.expectEqualStrings(want, got);
    }
};

test "Ctrl+O opens the file picker, typing filters, Enter opens the file, and Ctrl+S saves it" {
    var fx: FileFixture = undefined;
    try fx.init(&.{ .{ "alpha.txt", "ALPHA" }, .{ "beta.txt", "BETA" } });
    defer fx.deinit();
    const app = &fx.app;
    var snap = editor.Snapshot.init(std.testing.allocator);
    defer snap.deinit();

    try app.key(.o, 0, .{ .ctrl = true });
    try std.testing.expect(app.ui.files.open);
    try app.typeText("bet"); // the keys the picker has are its own: nothing reached the buffer
    try std.testing.expectEqual(@as(usize, 1), app.ui.files.shown.items.len);
    try app.key(.enter, 0, .{});
    try std.testing.expect(!app.ui.files.open);
    try app.meta(&snap);
    try std.testing.expectEqualStrings("beta.txt", snap.name);
    try app.expectText("BETA");

    try app.typeText("x");
    try app.key(.s, 0, .{ .ctrl = true });
    try fx.expectFile("beta.txt", "xBETA");
    try app.ui.reportEvents(std.testing.allocator, &app.rt);
    try std.testing.expectEqualStrings("saved beta.txt", app.ui.message.items);
}

test "Save as takes its name from the prompt, and Esc leaves the prompt alone" {
    var fx: FileFixture = undefined;
    try fx.init(&.{});
    defer fx.deinit();
    const app = &fx.app;
    var snap = editor.Snapshot.init(std.testing.allocator);
    defer snap.deinit();
    try app.typeText("hello");

    try app.chord("fa");
    try std.testing.expect(app.ui.prompt.open);
    try app.typeText("n.txt");
    try app.key(.escape, 0, .{});
    try std.testing.expect(!app.ui.prompt.open);
    try app.meta(&snap);
    try std.testing.expectEqualStrings("untitled", snap.name);

    try app.chord("fa");
    try app.typeText("n.txt");
    try app.key(.enter, 0, .{});
    try app.meta(&snap);
    try std.testing.expectEqualStrings("n.txt", snap.name);
    try fx.expectFile("n.txt", "hello");
}

test "a change on disk under unsaved edits is a conflict that the leader's save over resolves" {
    var fx: FileFixture = undefined;
    try fx.init(&.{.{ "a.txt", "one" }});
    defer fx.deinit();
    const app = &fx.app;
    var snap = editor.Snapshot.init(std.testing.allocator);
    defer snap.deinit();
    _ = try app.rt.open("a.txt");
    try app.typeText("mine ");
    try fx.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "a.txt", .data = "someone else's" });
    try app.rt.check();
    try app.meta(&snap);
    try std.testing.expect(snap.conflict);

    try app.key(.s, 0, .{ .ctrl = true }); // refused, and asked about
    try fx.expectFile("a.txt", "someone else's");
    try app.ui.reportEvents(std.testing.allocator, &app.rt);
    try std.testing.expect(std.mem.indexOf(u8, app.ui.message.items, "changed on disk") != null);
    try std.testing.expect(app.ui.question != null);
    try app.key(.escape, 0, .{}); // not overwritten from the question
    try fx.expectFile("a.txt", "someone else's");

    try app.chord("fo");
    try fx.expectFile("a.txt", "mine one");
    try app.meta(&snap);
    try std.testing.expect(!snap.conflict);
}

test "quitting with unsaved changes asks, with Ctrl+Q or through the leader: Esc stays, d quits" {
    var fx: FileFixture = undefined;
    try fx.init(&.{});
    defer fx.deinit();
    const app = &fx.app;
    try app.typeText("x");
    try app.key(.q, 0, .{ .ctrl = true });
    try std.testing.expect(app.ui.running);
    try app.key(.escape, 0, .{});
    try std.testing.expect(app.ui.running and !app.ui.modal());

    try app.chord("q");
    try std.testing.expect(app.ui.running); // asked
    try app.typeText("d");
    try std.testing.expect(!app.ui.running);
}

test "the window's close button asks about unsaved changes and keeps the window until it is answered (headless)" {
    var fx: FileFixture = undefined;
    try fx.init(&.{});
    defer fx.deinit();
    const app = &fx.app;
    var h: Rig = undefined;
    try h.init(app, 320, 220);
    defer h.deinit();
    const cx = h.driver.cx();
    try app.typeText("x");

    // the headless driver has no close event of its own: it is handed to the app as the loop would
    cx.sys.keep_open = false;
    Desktop.input(&h.desktop, cx, .close);
    try std.testing.expect(cx.sys.keep_open and app.ui.running and app.ui.question != null);
    try app.key(.escape, 0, .{});
    try std.testing.expect(app.ui.running and app.ui.question == null);

    cx.sys.keep_open = false;
    Desktop.input(&h.desktop, cx, .close);
    try app.typeText("d");
    try std.testing.expect(!app.ui.running);
}

test "the wheel over a list moves its selection, a row a notch, fractions adding up (headless)" {
    var fx: FileFixture = undefined;
    try fx.init(&.{.{ "a.txt", "" }});
    defer fx.deinit();
    const app = &fx.app;
    var h: Rig = undefined;
    try h.init(app, 320, 220);
    defer h.deinit();
    try app.ui.openPalette(std.testing.allocator, &app.rt);
    const cx = h.driver.cx();
    Desktop.input(&h.desktop, cx, .{ .scroll = .{ .x = 0, .y = -2.5, .mods = .{} } });
    Desktop.input(&h.desktop, cx, .{ .scroll = .{ .x = 0, .y = -0.25, .mods = .{} } });
    try std.testing.expectEqual(@as(usize, 2), app.ui.finder.selected); // three quarters of a notch so far
    Desktop.input(&h.desktop, cx, .{ .scroll = .{ .x = 0, .y = -0.25, .mods = .{} } });
    try std.testing.expectEqual(@as(usize, 3), app.ui.finder.selected);
    Desktop.input(&h.desktop, cx, .{ .scroll = .{ .x = 0, .y = 1, .mods = .{} } });
    try std.testing.expectEqual(@as(usize, 2), app.ui.finder.selected);
}

test "the file picker and the prompt are drawn (headless)" {
    var fx: FileFixture = undefined;
    try fx.init(&.{.{ "a.txt", "" }});
    defer fx.deinit();
    var h: Rig = undefined;
    try h.init(&fx.app, 320, 220);
    defer h.deinit();
    const font = h.font();
    const frame = h.frame();
    const pane = panesBody(.{ .w = frame.bounds.w, .h = frame.bounds.h }, metrics(font).line_height);
    const lay = Layout.compute(pane.w, pane.h, font, 1);
    var pixels: [320 * 220 * 4]u8 = undefined;
    const x = frame.bounds.w - 4; // the far right of a popup row: no glyph reaches it
    for ([_]bool{ false, true }) |open| {
        if (open) try fx.app.key(.o, 0, .{ .ctrl = true });
        h.step();
        try h.pixels(&pixels);
        const row_y = overlayBottom(lay) - 3 * lay.line_h + 1.5 * lay.line_h; // header, `..`, a.txt: the `..` row (the list ends at the pane bar's bottom)
        const i = (@as(usize, @intFromFloat(row_y)) * 320 + @as(usize, @intFromFloat(x))) * 4;
        // `..` is the selected row
        const want = if (open) theme.dark.selection else theme.dark.bg;
        try std.testing.expectEqualSlices(u8, &.{ want.r, want.g, want.b }, pixels[i..][0..3]);
    }
}

test "Ctrl+C, Ctrl+X and Ctrl+V go through the clipboard, and the edit chords do the same" {
    var app: App = undefined;
    try app.init("t", "one two");
    defer app.deinit();

    try app.rt.run(.{ .move = .{ .to = 0 } });
    for (0..3) |_| try app.rt.run(.{ .extend = .right });
    try app.key(.c, 0, .{ .ctrl = true });
    try std.testing.expectEqualStrings("one", app.clipboard.text.items);
    try app.rt.run(.{ .move = .line_end });
    try app.key(.v, 0, .{ .ctrl = true });
    try app.expectText("one twoone");

    try app.rt.run(.{ .move = .{ .to = 0 } });
    for (0..4) |_| try app.rt.run(.{ .extend = .right });
    try app.key(.x, 0, .{ .ctrl = true }); // "one " out
    try std.testing.expectEqualStrings("one ", app.clipboard.text.items);
    try app.expectText("twoone");

    try app.chord("ev"); // paste again, from the edit menu, at the caret
    try app.expectText("one twoone");
    try app.rt.run(.undo);
    try app.expectText("twoone");
}

test "a click lands by display cell: the left half of a wide character is before it, the right half after" {
    const gpa = std.testing.allocator;

    var app: App = undefined;
    try app.init("t", "a日b\tc");
    defer app.deinit();
    var h: Rig = undefined;
    try h.init(&app, 320, 120);
    defer h.deinit();
    const font = h.font();
    var snap = editor.Snapshot.init(gpa);
    defer snap.deinit();
    const lay = try refresh(&app.rt, &snap, font, 320, 120);
    const cw = metrics(font).cell_width;
    const y = lay.line_h / 2;
    const x_of = struct {
        fn at(l: Layout, w: f32, cell: f32) f32 {
            return l.text.x + cell * w;
        }
    }.at;

    // cells: a=0, 日=1..2, b=3, tab=4..7, c=8
    for ([_]struct { cell: f32, col: usize }{
        .{ .cell = 1.2, .col = 1 }, // the left half of 日: before it
        .{ .cell = 2.2, .col = 2 }, // its right half: after it
        .{ .cell = 5.0, .col = 3 }, // the left half of the tab: before it
        .{ .cell = 7.2, .col = 4 }, // its right half: after it
        .{ .cell = 8.5, .col = 4 }, // c: before it, as the tab ended
    }) |c| {
        const at = hit(&snap, font, 320, 120, x_of(lay, cw, c.cell), y).?;
        try app.rt.run(.{ .move = .{ .to_line_cell = .{ .line = at.line, .cell = at.cell } } });
        _ = try app.rt.snapshot(&snap, 3, 0);
        try std.testing.expectEqual(c.col, snap.position.col);
    }
}

test "Ctrl+F finds as it is typed, F3 steps, Ctrl+R replaces, and Esc ends the search" {
    var app: App = undefined;
    try app.init("t", "one two one two one");
    defer app.deinit();
    try app.rt.run(.{ .move = .{ .to = 0 } });

    try app.key(.f, 0, .{ .ctrl = true });
    try std.testing.expect(app.ui.prompt.open);
    try app.typeText("one"); // the search follows the typing
    try std.testing.expectEqual(@as(usize, 3), app.rt.searchStatus().count);
    try app.key(.enter, 0, .{});
    try std.testing.expectEqual(@as(usize, 2), app.rt.searchStatus().index);
    try app.key(.escape, 0, .{}); // closes the bar, keeps the search
    try std.testing.expect(!app.ui.prompt.open);
    try std.testing.expect(app.rt.searchStatus().active);
    try app.key(.f3, 0, .{});
    try std.testing.expectEqual(@as(usize, 3), app.rt.searchStatus().index);
    try app.key(.f3, 0, .{ .shift = true });
    try std.testing.expectEqual(@as(usize, 2), app.rt.searchStatus().index);

    try app.key(.r, 0, .{ .ctrl = true });
    try std.testing.expect(app.ui.prompt.open);
    try app.typeText("1");
    try app.key(.enter, 0, .{});
    try std.testing.expectEqualStrings("replaced one; 2 left", app.ui.message.items);
    try app.expectText("one two 1 two one"); // the second match, which was current

    try app.chord("sa"); // replace all, from the search menu
    try app.typeText("X");
    try app.key(.enter, 0, .{});
    try app.expectText("X two 1 two X");

    try app.key(.escape, 0, .{}); // ends the search; the next Esc would be the editor's
    try std.testing.expect(!app.rt.searchStatus().active);
}

test "the completion list is drawn under the word with the selected row highlighted, or above it when there is no room (headless)" {
    const Shown = struct {
        snap: *editor.Snapshot,
        draw: bool = true,
        fn paint(state: *anyopaque, c: *gris.Canvas, g: *const gris.Frame) void {
            const self: *@This() = @ptrCast(@alignCast(state));
            if (!self.draw) return;
            const lay = Layout.compute(g.body.w, g.body.h, g.fonts.mono, 1);
            drawCompletion(c, g.fonts.mono, &theme.dark, self.snap, lay, g.body.w);
        }
    };

    const rows = [_]editor.CompletionRow{
        .{ .label = "alpha", .detail = "fn", .kind = 3 },
        .{ .label = "alphabet", .detail = "", .kind = 6 },
    };
    var snap = editor.Snapshot.init(std.testing.allocator);
    defer snap.deinit();
    var shown: Shown = .{ .snap = &snap };
    var painter: Painter = .{ .state = &shown, .paint = Shown.paint };
    var d = try gris.testing.Driver(Painter).init(&painter, 320, 220);
    defer d.deinit();
    const font = d.cx().fonts().mono;
    const frame: struct { bounds: gris.Rect } = .{ .bounds = .{ .w = 320, .h = 220 } };
    const lay = Layout.compute(frame.bounds.w, frame.bounds.h, font, 1);
    const cw = metrics(font).cell_width;
    snap.completion_open = true;
    snap.completion_rows = &rows;
    snap.completion_selected = 1;
    snap.completion_total = 2;
    snap.completion_cell = 4;

    var pixels: [320 * 220 * 4]u8 = undefined;
    // under the word: the anchor is on the first row, so the box starts on the second
    {
        snap.completion_line = 0;
        d.step();
        try d.e.readPixels(&pixels);
        const x0 = lay.text.x + 4 * cw;
        const y1 = lay.line_h; // the first row of the box
        const width = (@as(f32, "alpha  fn".len) + 2) * cw; // the longest row text is `alpha  fn`
        try expectPixel(&pixels, x0 + 1, y1 + 1, theme.dark.popup); // the first row, in the padding left of the text
        try expectPixel(&pixels, x0 + 1, y1 + lay.line_h + 1, theme.dark.selection); // the second row is the selected one
        try expectPixel(&pixels, x0 + width - 2, y1 + 1, theme.dark.popup); // up to the width
        try expectPixel(&pixels, x0 + width + 4, y1 + 1, theme.dark.bg); // and not past it
        try expectPixel(&pixels, x0 - 4, y1 + 1, theme.dark.bg); // nor to the left
        try expectPixel(&pixels, x0 + 1, y1 + 2 * lay.line_h + 3, theme.dark.bg); // nor below the two rows
        try expectPixel(&pixels, x0 + 1, y1 - 3, theme.dark.bg); // nor on the word's own line
    }
    // no room below: the anchor is on the last row that fits, so the box goes above the word's line
    {
        const fit: usize = @intFromFloat(@floor(lay.text.h / lay.line_h));
        snap.completion_line = fit - 1;
        d.step();
        try d.e.readPixels(&pixels);
        const x0 = lay.text.x + 4 * cw;
        const top = @as(f32, @floatFromInt(fit - 3)) * lay.line_h; // two rows, ending where the word's line starts
        try expectPixel(&pixels, x0 + 1, top + 1, theme.dark.popup);
        try expectPixel(&pixels, x0 + 1, top + lay.line_h + 1, theme.dark.selection);
        try expectPixel(&pixels, x0 + 1, @as(f32, @floatFromInt(fit - 1)) * lay.line_h + 1, theme.dark.bg); // the word's line itself is left alone
    }
    // closed: nothing is drawn
    {
        shown.draw = false;
        d.step();
        try d.e.readPixels(&pixels);
        try expectPixel(&pixels, lay.text.x + 4 * cw + 1, lay.line_h + 1, theme.dark.bg);
    }
}

test "the hover box is drawn at the caret in the popup colour, and Ctrl+Down and Esc scroll and dismiss it (headless)" {
    const gpa = std.testing.allocator;

    var app: App = undefined;
    try app.init("t", "one\ntwo\n");
    defer app.deinit();
    const Shown = struct {
        view: ?keymap.hover.View = null,
        fn paint(state: *anyopaque, c: *gris.Canvas, g: *const gris.Frame) void {
            const self: *@This() = @ptrCast(@alignCast(state));
            const view = self.view orelse return;
            drawHover(c, g.fonts.mono, &theme.dark, view, Layout.compute(g.body.w, g.body.h, g.fonts.mono, 2));
        }
    };
    var shown: Shown = .{};
    var painter: Painter = .{ .state = &shown, .paint = Shown.paint };
    var d = try gris.testing.Driver(Painter).init(&painter, 320, 160);
    defer d.deinit();
    const font = d.cx().fonts().mono;

    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(gpa);
    for (0..20) |i| try text.print(gpa, "hover line {d}\n", .{i});

    const frame: struct { bounds: gris.Rect } = .{ .bounds = .{ .w = 320, .h = 160 } };
    const lay = Layout.compute(frame.bounds.w, frame.bounds.h, font, 2);
    const cw = metrics(font).cell_width;
    const area_w: usize = @intFromFloat(@max(0, @floor(lay.text.w / cw)));
    const area_h: usize = @intFromFloat(@max(0, @floor(lay.text.h / lay.line_h)));
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const view = (try app.ui.hoverView(arena.allocator(), text.items, 2, 0, area_w, area_h)).?;
    const spot = view.spot;

    shown = .{ .view = view };
    d.step();
    var pixels: [320 * 160 * 4]u8 = undefined;
    try d.e.readPixels(&pixels);

    // the first cell of the padding at the box's top left, and just past its right edge
    const box_x = lay.text.x + @as(f32, @floatFromInt(spot.x)) * cw;
    const box_y = @as(f32, @floatFromInt(spot.y)) * lay.line_h;
    try expectPixel(&pixels, box_x + 1, box_y + 1, theme.dark.popup);
    try expectPixel(&pixels, box_x + @as(f32, @floatFromInt(spot.w)) * cw + 1, box_y + 1, theme.dark.bg);

    // Ctrl+Down scrolls it a line, Esc dismisses it without collapsing the carets
    try app.rt.run(.add_cursor_below); // two carets: Esc must dismiss the box, not collapse them
    try app.key(.down, 0, .{ .ctrl = true });
    try std.testing.expectEqual(@as(usize, 1), app.ui.hover_scroll);
    try app.key(.escape, 0, .{});
    try std.testing.expect(!app.ui.hover_visible);
    var snap = editor.Snapshot.init(gpa);
    defer snap.deinit();
    try app.meta(&snap);
    try std.testing.expectEqual(@as(usize, 2), snap.selection_count);
}

test "a breakpoint is a dot in the gutter, the stopped line a marker and a tinted row, and the debugger's words are in the status (headless)" {
    const gpa = std.testing.allocator;

    var app: App = undefined;
    try app.init("t", "one\ntwo\nthree\nfour\n");
    defer app.deinit();
    var h: Rig = undefined;
    try h.init(&app, 320, 160);
    defer h.deinit();
    const font = h.font();
    // breakpoints on lines 2 and 3, and the program stopped at line 3 (line marks: the first byte of each line)
    const infos = try app.rt.buffers(gpa);
    const buffer = infos[0].id;
    gpa.free(infos);
    try app.rt.setDecorations(buffer, .debug, &.{
        .{ .start = 4, .end = 5, .kind = .breakpoint },
        .{ .start = 8, .end = 9, .kind = .breakpoint },
        .{ .start = 8, .end = 9, .kind = .execution },
    });
    app.rt.dap.message = try gpa.dupe(u8, "stopped at breakpoint in main (a.zig:3)"); // the runtime frees it

    h.step();
    const frame = h.frame();
    var pixels: [320 * 160 * 4]u8 = undefined;
    try h.pixels(&pixels);
    const lay = Layout.compute(frame.bounds.w, frame.bounds.h, font, h.snap.total_lines);
    const cw = metrics(font).cell_width;
    const r1 = lay.lineRect(1); // line 2: a breakpoint
    const r2 = lay.lineRect(2); // line 3: a breakpoint, and where it is stopped
    const r3 = lay.lineRect(3); // line 4: nothing
    try expectPixel(&pixels, cw / 2, r1.y + r1.h / 2, theme.dark.breakpoint);
    try expectPixel(&pixels, cw / 2, r2.y + r2.h / 2, theme.dark.execution_mark); // the marker over the dot
    try expectPixel(&pixels, cw / 2, r3.y + r3.h / 2, theme.dark.gutter);
    try expectPixel(&pixels, cw + 1, r1.y + r1.h / 2, theme.dark.gutter); // the dot stays inside the first cell
    // the stopped line is tinted from the gutter's edge on, the others are not
    try expectPixel(&pixels, lay.gutter_w + 3 * cw, r2.y + 1, theme.dark.execution_line);
    try expectPixel(&pixels, lay.gutter_w + 3 * cw, r1.y + 1, theme.dark.bg);
    try std.testing.expectEqualStrings("stopped at breakpoint in main (a.zig:3)", h.snap.debug_message);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const bar = try keymap.status.global(arena.allocator(), &h.snap, "", false, "");
    try std.testing.expectEqualStrings("stopped at breakpoint in main (a.zig:3)", bar.left[bar.left.len - 1].text); // the window's bar, not a pane's
}

test "an unverified breakpoint is a ring in the gutter, not a filled dot (headless)" {
    const Shown = struct {
        row: editor.Row,
        fn paint(state: *anyopaque, c: *gris.Canvas, g: *const gris.Frame) void {
            const self: *@This() = @ptrCast(@alignCast(state));
            const lay = Layout.compute(g.body.w, g.body.h, g.fonts.mono, 1);
            c.rect(g.body, .{ .fill = theme.dark.gutter });
            drawLineMarks(c, g.fonts.mono, &theme.dark, lay.lineRect(0), self.row);
        }
    };

    var shown: Shown = .{ .row = .{
        .line = 0,
        .text = "",
        .ranges = &.{},
        .carets = &.{},
        .primary = null,
        .decorations = &.{},
        .breakpoint = true,
        .breakpoint_unverified = true,
    } };
    var painter: Painter = .{ .state = &shown, .paint = Shown.paint };
    var d = try gris.testing.Driver(Painter).init(&painter, 320, 160);
    defer d.deinit();
    const font = d.cx().fonts().mono;
    const cw = metrics(font).cell_width;

    d.step();
    var pixels: [320 * 160 * 4]u8 = undefined;
    try d.e.readPixels(&pixels);
    const lay = Layout.compute(320, 160, font, 1);
    const r = lay.lineRect(0);
    const side = r.h / 2;
    // the middle is the gutter: the mark is hollow, where a placed breakpoint would be filled
    try expectPixel(&pixels, cw / 2, r.y + r.h / 2, theme.dark.gutter);
    // and its outline is drawn: some pixel of the mark's box is the breakpoint's colour (the curved edge is antialiased,
    // so not every pixel of the ring is exactly the colour)
    var inked = false;
    const x0: usize = @intFromFloat(cw / 2 - side / 2);
    const x1: usize = @intFromFloat(cw / 2 + side / 2);
    const y0: usize = @intFromFloat(r.y + r.h / 2 - side / 2);
    const y1: usize = @intFromFloat(r.y + r.h / 2 + side / 2);
    for (y0..y1) |y| {
        for (x0..x1) |x| {
            const i = (y * 320 + x) * 4;
            if (std.mem.eql(u8, pixels[i..][0..3], &.{ theme.dark.gutter.r, theme.dark.gutter.g, theme.dark.gutter.b })) continue;
            inked = true;
            break;
        }
    }
    try std.testing.expect(inked);
}

test "the change marks are bars in the gutter, and the branch is the window's bar, not the pane's name (headless)" {
    const gpa = std.testing.allocator;

    var app: App = undefined;
    try app.init("t", "one\ntwo\nthree\nfour\n");
    defer app.deinit();
    var h: Rig = undefined;
    try h.init(&app, 320, 160);
    defer h.deinit();
    const font = h.font();
    const infos = try app.rt.buffers(gpa);
    const buffer = infos[0].id;
    gpa.free(infos);
    // line 2 added, line 3 modified, line 4 removed; line 1 as committed
    try app.rt.setChangeMarks(buffer, &.{ .none, .added, .modified, .removed });

    h.step();
    const frame = h.frame();
    var pixels: [320 * 160 * 4]u8 = undefined;
    try h.pixels(&pixels);
    const lay = Layout.compute(frame.bounds.w, frame.bounds.h, font, h.snap.total_lines);
    const r0 = lay.lineRect(0); // line 1: none
    const r1 = lay.lineRect(1); // line 2: added
    const r2 = lay.lineRect(2); // line 3: modified
    const r3 = lay.lineRect(3); // line 4: removed
    const bar_x = lay.gutter_w - 2; // inside the 3 px bar, left of its right edge
    try expectPixel(&pixels, bar_x, r0.y + r0.h / 2, theme.dark.gutter);
    try expectPixel(&pixels, bar_x, r1.y + r1.h / 2, theme.dark.vcs_added);
    try expectPixel(&pixels, bar_x, r2.y + r2.h / 2, theme.dark.vcs_modified);
    // added and modified run the row's whole height
    try expectPixel(&pixels, bar_x, r1.y + r1.h - 1, theme.dark.vcs_added);
    try expectPixel(&pixels, bar_x, r2.y + 1, theme.dark.vcs_modified);
    // removed is 8 px wide and 3 px high, at the top of the row only
    try expectPixel(&pixels, lay.gutter_w - 7, r3.y + 1, theme.dark.vcs_removed);
    try expectPixel(&pixels, bar_x, r3.y + 5, theme.dark.gutter);
    // the breakpoint dot's column is untouched
    try expectPixel(&pixels, metrics(font).cell_width, r1.y + r1.h / 2, theme.dark.gutter);

    try app.meta(&h.snap);
    _ = try h.snap.setBranch("main");
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const pane = try keymap.status.pane(arena.allocator(), &h.snap, 80);
    try std.testing.expectEqualStrings("t", pane.left[1].text); // the pane's bar: the name, no branch
    const bar = try keymap.status.global(arena.allocator(), &h.snap, "", false, "");
    try std.testing.expectEqualStrings("main", bar.left[bar.left.len - 1].text); // the window's bar: the root, then the branch
}

test "the fuzzy list is a bar and rows at the bottom of the text area, the selected row highlighted (headless)" {
    const gpa = std.testing.allocator;
    var finder: keymap.Finder = .{};
    defer finder.hide(gpa);
    try finder.show(gpa, "Run", &.{
        .{ .label = "Select all", .detail = "Select the whole text." },
        .{ .label = "Find...", .detail = "" },
        .{ .label = "Quit" },
    });
    finder.move(1); // `Find...`

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const ov = try keymap.overlay.finder(arena.allocator(), &finder);
    const Shown = struct {
        ov: keymap.overlay.Overlay,
        fn paint(state: *anyopaque, c: *gris.Canvas, g: *const gris.Frame) void {
            const self: *@This() = @ptrCast(@alignCast(state));
            const lay = Layout.compute(g.body.w, g.body.h, g.fonts.mono, 1);
            drawOverlay(c, g.fonts.mono, &theme.dark, self.ov, lay, g.body.w, editor.default_tab_width);
        }
    };
    var shown: Shown = .{ .ov = ov };
    var painter: Painter = .{ .state = &shown, .paint = Shown.paint };
    var d = try gris.testing.Driver(Painter).init(&painter, 320, 220);
    defer d.deinit();
    const font = d.cx().fonts().mono;
    const frame: struct { bounds: gris.Rect } = .{ .bounds = .{ .w = 320, .h = 220 } };
    const lay = Layout.compute(frame.bounds.w, frame.bounds.h, font, 1);
    d.step();
    var pixels: [320 * 220 * 4]u8 = undefined;
    try d.e.readPixels(&pixels);

    const fit = overlayFit(lay);
    const rows = ov.height(fit); // the bar and the fuzzy list's fixed number of rows (`finder_rows`), as many as fit
    try std.testing.expectEqual(@min(@as(usize, keymap.overlay.finder_rows + 1), fit), rows);
    const top = overlayBottom(lay) - @as(f32, @floatFromInt(rows)) * lay.line_h; // it ends where the pane's bar ends
    const x = frame.bounds.w - 3; // the right end of every row: no text reaches it
    try expectPixel(&pixels, x, top + 1, theme.dark.status); // the header bar
    try expectPixel(&pixels, x, top + lay.line_h + 1, theme.dark.popup); // `Select all`
    try expectPixel(&pixels, x, top + 2 * lay.line_h + 1, theme.dark.selection); // `Find...`, selected
    try expectPixel(&pixels, x, top + 3 * lay.line_h + 1, theme.dark.popup); // `Quit`
    if (rows >= 5) try expectPixel(&pixels, x, top + 4 * lay.line_h + 1, theme.dark.popup); // a blank row below the matches: the list keeps its height
    if (top > 3) try expectPixel(&pixels, x, top - 3, theme.dark.bg); // nothing above it
}

test "a list in a window too short for any row draws nothing and does not panic (headless)" {
    const gpa = std.testing.allocator;
    var finder: keymap.Finder = .{};
    defer finder.hide(gpa);
    try finder.show(gpa, "Run", &.{ .{ .label = "Select all" }, .{ .label = "Quit" } });
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const ov = try keymap.overlay.finder(arena.allocator(), &finder);
    const Shown = struct {
        ov: keymap.overlay.Overlay,
        fn paint(state: *anyopaque, c: *gris.Canvas, g: *const gris.Frame) void {
            const self: *@This() = @ptrCast(@alignCast(state));
            const lay = Layout.compute(g.body.w, g.body.h, g.fonts.mono, 1);
            drawOverlay(c, g.fonts.mono, &theme.dark, self.ov, lay, g.body.w, editor.default_tab_width); // used to underflow at `rows - 1`
        }
    };
    var shown: Shown = .{ .ov = ov };
    var painter: Painter = .{ .state = &shown, .paint = Shown.paint };
    var d = try gris.testing.Driver(Painter).init(&painter, 320, 20); // less than the status bar: no text area at all
    defer d.deinit();
    const lay = Layout.compute(320, 20, d.cx().fonts().mono, 1);
    const fit: usize = @intFromFloat(@floor(lay.text.h / lay.line_h));
    try std.testing.expectEqual(@as(usize, 0), fit);
    d.step();
    var pixels: [320 * 20 * 4]u8 = undefined;
    try d.e.readPixels(&pixels);
    try expectPixel(&pixels, 1, 1, theme.dark.bg);
}

test "a bar's height is reserved at the window's bottom, and a tiny window keeps its rows (no panic)" {
    const line_h: f32 = 13;
    try std.testing.expectEqual(@as(f32, 21), barHeight(line_h));

    const body: gris.Rect = .{ .x = 10, .y = 20, .w = 100, .h = 200 };
    const panes_rect = panesBody(body, line_h);
    try std.testing.expectEqual(@as(f32, 10), panes_rect.x);
    try std.testing.expectEqual(@as(f32, 20), panes_rect.y);
    try std.testing.expectEqual(@as(f32, 100), panes_rect.w);
    try std.testing.expectEqual(@as(f32, 179), panes_rect.h); // one bar less than the window
    const bar = globalBar(body, line_h);
    try std.testing.expectEqual(@as(f32, 10), bar.x);
    try std.testing.expectEqual(@as(f32, 199), bar.y); // the very bottom
    try std.testing.expectEqual(@as(f32, 100), bar.w);
    try std.testing.expectEqual(@as(f32, 21), bar.h);
    try std.testing.expectEqual(panes_rect.y + panes_rect.h, bar.y); // they meet, nothing between them

    // a window shorter than the bar: the panes get no room and the bar takes the rows there are
    const tiny: gris.Rect = .{ .w = 40, .h = 5 };
    try std.testing.expectEqual(@as(f32, 0), panesBody(tiny, line_h).h);
    const taken = globalBar(tiny, line_h);
    try std.testing.expectEqual(@as(f32, 0), taken.y);
    try std.testing.expectEqual(@as(f32, 5), taken.h);
    try std.testing.expectEqual(@as(f32, 0), panesBody(.{ .w = 40, .h = 0 }, line_h).h);
    try std.testing.expectEqual(@as(f32, 0), globalBar(.{ .w = 40, .h = -3 }, line_h).h);
}

test "the bar's parts are placed from the left and against the right edge, and the left is cut, never the right" {
    const Cells = struct {
        fn of(_: @This(), text: []const u8) f32 {
            return @floatFromInt(editor.cellOf(text, text.len, 4));
        }
    };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const left = [_]keymap.status.Part{
        .{ .text = "ab", .tone = .name },
        .{ .text = "cdef", .tone = .bad },
    };
    const right = [_]keymap.status.Part{
        .{ .text = "12", .tone = .dim },
        .{ .text = " ", .tone = .plain },
    };
    const bar: keymap.status.Bar = .{ .left = &left, .right = &right };

    // wide: both sides fit, left from x, right ending at x + w
    const wide = try placeBar(a, bar, 100, 20, Cells{});
    try std.testing.expectEqual(@as(usize, 2), wide.left.len);
    try std.testing.expectEqual(@as(f32, 100), wide.left[0].x);
    try std.testing.expectEqual(@as(f32, 102), wide.left[1].x);
    try std.testing.expectEqual(@as(f32, 117), wide.right[0].x); // "12" after the space
    try std.testing.expectEqual(@as(f32, 120), wide.right[1].x + wide.right[1].w); // the bar's right edge

    // narrow: the right stays whole and the left gets only what is before it; the second left part is cut to "c"
    const narrow = try placeBar(a, bar, 0, 6, Cells{});
    try std.testing.expectEqual(@as(usize, 2), narrow.left.len);
    try std.testing.expectEqualStrings("ab", narrow.left[0].text);
    try std.testing.expectEqualStrings("c", narrow.left[1].text);
    try std.testing.expectEqual(@as(f32, 3), narrow.right[0].x);
    try std.testing.expectEqual(@as(f32, 6), narrow.right[1].x + narrow.right[1].w);

    // an even narrower bar: no room for the left at all, and the right is still whole, running left of the edge (the clip cuts it)
    const tight = try placeBar(a, bar, 0, 2, Cells{});
    try std.testing.expectEqual(@as(usize, 0), tight.left.len);
    try std.testing.expectEqual(@as(usize, 2), tight.right.len);
    try std.testing.expectEqual(@as(f32, -1), tight.right[0].x);
    try std.testing.expectEqual(@as(f32, 2), tight.right[1].x + tight.right[1].w);

    // no width: nothing at all
    const none = try placeBar(a, bar, 5, 0, Cells{});
    try std.testing.expectEqual(@as(usize, 0), none.left.len);
    try std.testing.expectEqual(@as(usize, 0), none.right.len);

    // a cut never splits a UTF-8 codepoint
    const word = [_]keymap.status.Part{.{ .text = "éé", .tone = .name }};
    const narrow_word = try placeBar(a, .{ .left = &word, .right = &.{} }, 0, 1, Cells{});
    try std.testing.expectEqualStrings("é", narrow_word.left[0].text);
}

test {
    _ = panes;
}

fn pixelAt(pixels: []const u8, width: usize, x: f32, y: f32) [3]u8 {
    const i = (@as(usize, @intFromFloat(y)) * width + @as(usize, @intFromFloat(x))) * 4;
    return pixels[i..][0..3].*;
}

fn rgb(c: gris.Color) [3]u8 {
    return .{ c.r, c.g, c.b };
}

/// A colour as it looks under a dimming of `percent` towards the palette's window colour, give or take a unit of rounding.
fn expectDimmed(pal: *const theme.Palette, want: gris.Color, percent: u8, got: [3]u8) !void {
    const w = rgb(pal.window);
    const c = rgb(want);
    for (0..3) |i| {
        const expected: i32 = @divTrunc(@as(i32, c[i]) * (100 - percent) + @as(i32, w[i]) * percent, 100);
        try std.testing.expect(@abs(expected - @as(i32, got[i])) <= 1);
    }
}

test "the pane's bar is a band at the pane's bottom; the window's bar below it is plain, prompt or not (headless)" {
    var app: App = undefined;
    try app.init("t", "abc\ndef");
    defer app.deinit();
    var h: Rig = undefined;
    try h.init(&app, 400, 240);
    defer h.deinit();
    const font = h.font();
    const line_h = metrics(font).line_height;
    const pane = panesBody(.{ .w = 400, .h = 240 }, line_h);
    const lay = Layout.compute(pane.w, pane.h, font, 2);
    var pixels: [400 * 240 * 4]u8 = undefined;

    h.step();
    try h.pixels(&pixels);
    // the pane's bar keeps its fill, from its left edge to its right (the margin left of the words too)
    try std.testing.expectEqual(rgb(theme.dark.status), pixelAt(&pixels, 400, 2, lay.status.y + 3));
    // the window's bar is below it, with no fill of its own: the window's colour shows
    try std.testing.expectEqual(rgb(theme.dark.window), pixelAt(&pixels, 400, 2, 240 - 3));
    try std.testing.expectEqual(rgb(theme.dark.window), pixelAt(&pixels, 400, 399, 240 - 3));

    // a chord's badge is coloured text on the window's colour, not a solid label, and nothing behind it is filled
    app.ui.chord.begin();
    h.step();
    try h.pixels(&pixels);
    try std.testing.expectEqual(rgb(theme.dark.window), pixelAt(&pixels, 400, 2, 240 - 3));
    // the chord's list covers the pane's bar (it ends just above the window's bar); a row's first cells are spaces,
    // so no glyph is ever drawn there at any text size
    try std.testing.expectEqual(rgb(theme.dark.popup), pixelAt(&pixels, 400, 2, lay.status.y + 3));
    app.ui.chord.cancel();

    // the prompt takes the window's bar row; the pane's bar stays where it is
    try app.ui.openFind(std.testing.allocator, &app.rt);
    h.step();
    try std.testing.expect(app.ui.prompt.open);
    try h.pixels(&pixels);
    try std.testing.expectEqual(rgb(theme.dark.window), pixelAt(&pixels, 400, 2, 240 - 3));
    try std.testing.expectEqual(rgb(theme.dark.status), pixelAt(&pixels, 400, 2, lay.status.y + 3));
    _ = try app.ui.modalKey(std.testing.allocator, &app.rt, .escape);
}

test "two panes: the window shows between them, each has its own bar, and the one without the focus is dimmed (headless)" {
    var app: App = undefined;
    try app.init("t", "abc\ndef");
    defer app.deinit();
    var h: Rig = undefined;
    try h.init(&app, 400, 220);
    defer h.deinit();
    h.step(); // the first frame makes the tiles
    try std.testing.expect(!h.desktop.multi());
    try app.ui.paneAction(std.testing.allocator, &app.rt, .{ .split = .right });
    h.step();
    try std.testing.expect(h.desktop.multi());
    var pixels: [400 * 220 * 4]u8 = undefined;
    try h.pixels(&pixels);

    const layout = h.desktop.tiles.?.layout();
    const leaves = layout.leafList();
    try std.testing.expectEqual(@as(usize, 2), leaves.len);
    const left = leaves[0].rect;
    const right = leaves[1].rect;
    const font = h.font();
    const lay = Layout.compute(left.w, left.h, font, 2);
    // between the panes, and round them: the window's colour
    try std.testing.expectEqual(rgb(theme.dark.window), pixelAt(&pixels, 400, left.right() + (right.x - left.right()) / 2, left.y + left.h / 2));
    try std.testing.expectEqual(rgb(theme.dark.window), pixelAt(&pixels, 400, 1, 1));
    // text areas, below the two lines: the focused pane (the new one) as it is, the other dimmed by the setting's 30 percent
    try std.testing.expectEqual(rgb(theme.dark.bg), pixelAt(&pixels, 400, right.x + right.w - 20, right.y + 4 * lay.line_h));
    try expectDimmed(&h.desktop.palette, theme.dark.bg, 30, pixelAt(&pixels, 400, left.x + left.w - 20, left.y + 4 * lay.line_h));
    // each pane has its bar at its own bottom (the dimmed one's is dimmer: its own colour, then dimmed)
    try std.testing.expectEqual(rgb(theme.dark.status), pixelAt(&pixels, 400, right.x + right.w - 10, right.y + right.h - 4));
    try expectDimmed(&h.desktop.palette, theme.dark.gutter, 30, pixelAt(&pixels, 400, left.x + left.w - 10, left.y + left.h - 4));
    // the borders are the plain colour: the focus is told by the dimming, not by a highlighted border
    try std.testing.expectEqual(rgb(theme.dark.border), pixelAt(&pixels, 400, right.x + right.w / 2, right.y));
    try expectDimmed(&h.desktop.palette, theme.dark.border, 30, pixelAt(&pixels, 400, left.x + left.w / 2, left.y));
}

test "the focus settings: no dimming, and a highlighted border for the focused pane (headless)" {
    var app: App = undefined;
    try app.init("t", "abc\ndef");
    defer app.deinit();
    app.rt.settings.pane_dim = 0;
    app.rt.settings.pane_focus_border = true;
    var h: Rig = undefined;
    try h.init(&app, 400, 220);
    defer h.deinit();
    h.step();
    try app.ui.paneAction(std.testing.allocator, &app.rt, .{ .split = .right });
    h.step();
    var pixels: [400 * 220 * 4]u8 = undefined;
    try h.pixels(&pixels);
    const layout = h.desktop.tiles.?.layout();
    const left = layout.leafList()[0].rect;
    const right = layout.leafList()[1].rect;
    const lay = Layout.compute(left.w, left.h, h.font(), 2);
    try std.testing.expectEqual(rgb(theme.dark.bg), pixelAt(&pixels, 400, left.x + left.w - 20, left.y + 4 * lay.line_h)); // not dimmed
    try std.testing.expectEqual(rgb(theme.dark.border_focus), pixelAt(&pixels, 400, right.x + right.w / 2, right.y));
    try std.testing.expectEqual(rgb(theme.dark.border), pixelAt(&pixels, 400, left.x + left.w / 2, left.y));
}

test "the list of a chord covers the lowest bar, ends above the window's bar and stays inside its margin (headless)" {
    var app: App = undefined;
    try app.init("t", "abc\ndef");
    defer app.deinit();
    var h: Rig = undefined;
    try h.init(&app, 400, 300);
    defer h.deinit();
    h.step();
    try app.ui.paneAction(std.testing.allocator, &app.rt, .{ .split = .right });
    app.ui.chord.begin();
    h.step();
    var pixels: [400 * 300 * 4]u8 = undefined;
    try h.pixels(&pixels);
    const layout = h.desktop.tiles.?.layout();
    const right = layout.leafList()[1].rect;
    const lay = Layout.compute(right.w, right.h, h.font(), 2);
    // the list covers the focused pane's bar: it ends just above the window's bar (the popup colour, in the rows' first cells,
    // which are spaces, so no glyph reaches them)
    const inside = 7; // the list starts after the window's gap of 6 pixels
    try std.testing.expectEqual(rgb(theme.dark.popup), pixelAt(&pixels, 400, inside, right.y + lay.status.y + 1));
    try std.testing.expectEqual(rgb(theme.dark.popup), pixelAt(&pixels, 400, inside, right.y + lay.status.y + lay.status.h - 2));
    // and it is there above the bar too
    try std.testing.expectEqual(rgb(theme.dark.popup), pixelAt(&pixels, 400, inside, right.y + lay.status.y - 3));
    // inside the margin: the list does not reach the window's edge
    try std.testing.expectEqual(rgb(theme.dark.window), pixelAt(&pixels, 400, 1, right.y + lay.status.y - 3));
}

test "the Alt+W mode splits and closes through the real loop, and Alt+arrows move the focus (headless)" {
    var app: App = undefined;
    try app.init("t", "abc");
    defer app.deinit();
    var h: Rig = undefined;
    try h.init(&app, 400, 220);
    defer h.deinit();
    h.step();
    const first = app.rt.focusedView();
    h.driver.key(.w, .{ .alt = true });
    h.driver.key(.right, .{});
    h.step();
    try std.testing.expect(h.desktop.multi());
    const second = app.rt.focusedView();
    try std.testing.expect(second != first);
    // Alt+Left: the focus goes to the pane on the left; Alt+Right: back
    h.driver.key(.left, .{ .alt = true });
    h.step();
    try std.testing.expectEqual(first, app.rt.focusedView());
    h.driver.key(.right, .{ .alt = true });
    h.step();
    try std.testing.expectEqual(second, app.rt.focusedView());
    // a modifier pressed on its own does not end the mode
    h.driver.key(.w, .{ .alt = true });
    h.driver.key(.shift, .{ .shift = true });
    h.driver.key(.s, .{});
    h.step();
    try std.testing.expect(app.ui.pane_resize);
    h.driver.key(.escape, .{});
    // w closes the focused pane
    h.driver.key(.w, .{ .alt = true });
    h.driver.key(.w, .{});
    h.step();
    try std.testing.expect(!h.desktop.multi());
    try std.testing.expectEqual(first, app.rt.focusedView());
}

test "a click in a pane gives it the focus, and a divider is dragged with the mouse (headless)" {
    var app: App = undefined;
    try app.init("t", "abc\ndef");
    defer app.deinit();
    var h: Rig = undefined;
    try h.init(&app, 400, 220);
    defer h.deinit();
    h.step();
    const first = app.rt.focusedView();
    try app.ui.paneAction(std.testing.allocator, &app.rt, .{ .split = .right });
    h.step();
    try std.testing.expect(app.rt.focusedView() != first);
    const layout = h.desktop.tiles.?.layout();
    const left = layout.leafList()[0].rect;
    // a click on the first line of the left pane
    h.driver.click(left.x + left.w / 2, left.y + 8);
    h.step();
    try std.testing.expectEqual(first, app.rt.focusedView());
    // the divider: press on the gap, move, release: the left pane gets wider
    const d = layout.dividerList()[0];
    const before = left.w;
    h.driver.moveTo(d.rect.center().x, d.rect.center().y);
    h.driver.press();
    h.step();
    h.driver.moveTo(d.rect.center().x + 60, d.rect.center().y);
    h.step();
    h.driver.release();
    h.step();
    const after = h.desktop.tiles.?.layout().leafList()[0].rect.w;
    try std.testing.expect(after > before + 40);
    try std.testing.expectEqual(first, app.rt.focusedView()); // a drag of the divider is not a click in a pane
}

/// Where the grab handle of the pane at `index` of the layout is, and a point on it that no dot covers.
fn pillOf(h: *Rig, index: usize) struct { rect: gris.Rect, plain: gris.Point } {
    const layout = h.desktop.tiles.?.layout();
    const r = layout.leafList()[index].rect;
    const pill = pane_bar.button(r, @floatFromInt(h.desktop.rt.settings.pane_grab), .drag);
    return .{ .rect = pill, .plain = .{ .x = pill.x + 3, .y = pill.y + pill.h / 2 } };
}

test "the grab bar shows at a pane's top when the pointer is near it, and only then (headless)" {
    var app: App = undefined;
    try app.init("t", "abc\ndef");
    defer app.deinit();
    var h: Rig = undefined;
    try h.init(&app, 400, 220);
    defer h.deinit();
    h.step();
    try app.ui.paneAction(std.testing.allocator, &app.rt, .{ .split = .right });
    h.step();
    const left = pillOf(&h, 0);
    try std.testing.expect(left.rect.w > 20 and left.rect.h > 4); // a pill of some size, at the top of its pane
    const pane = h.desktop.tiles.?.layout().leafList()[0].rect;
    try std.testing.expect(left.rect.y >= pane.y and left.rect.y < pane.y + 8);
    try std.testing.expect(left.rect.x > pane.x + pane.w / 2); // towards the right corner
    var pixels: [400 * 220 * 4]u8 = undefined;
    // the pointer far from the top: no bar
    h.driver.moveTo(pane.x + pane.w / 2, pane.y + pane.h / 2);
    h.step();
    try h.pixels(&pixels);
    try std.testing.expect(!std.mem.eql(u8, &rgb(theme.dark.grab), &pixelAt(&pixels, 400, left.plain.x, left.plain.y)));
    // near the top of the pane: the bar
    h.driver.moveTo(pane.x + pane.w / 2, pane.y + 4);
    h.step();
    try h.pixels(&pixels);
    try std.testing.expectEqual(rgb(theme.dark.grab), pixelAt(&pixels, 400, left.plain.x, left.plain.y));
    // near the top of the other pane: this one's bar goes, the other's shows
    const right = pillOf(&h, 1);
    const other = h.desktop.tiles.?.layout().leafList()[1].rect;
    h.driver.moveTo(other.x + other.w / 2, other.y + 4);
    h.step();
    try h.pixels(&pixels);
    try std.testing.expect(!std.mem.eql(u8, &rgb(theme.dark.grab), &pixelAt(&pixels, 400, left.plain.x, left.plain.y)));
    try std.testing.expectEqual(rgb(theme.dark.grab), pixelAt(&pixels, 400, right.plain.x, right.plain.y));
}

/// Presses on the pill of the pane at `index`, moves to (`x`, `y`) and lets go.
fn dragPill(h: *Rig, index: usize, x: f32, y: f32) void {
    const pane = h.desktop.tiles.?.layout().leafList()[index].rect;
    const pill = pillOf(h, index).rect;
    h.driver.moveTo(pane.x + pane.w / 2, pane.y + 4); // the bar shows
    h.step();
    h.driver.moveTo(pill.x + pill.w / 2, pill.y + pill.h / 2);
    h.driver.press();
    h.step();
    h.driver.moveTo(x, y);
    h.step();
    h.driver.release();
    h.step();
}

fn viewsLeftToRight(h: *Rig, out: *[8]editor.ViewId) []const editor.ViewId {
    const t = &h.desktop.tiles.?;
    const layout = t.layout();
    var rects: [8]gris.Rect = undefined;
    var n: usize = 0;
    for (layout.leafList()) |leaf| {
        out[n] = t.viewOf(leaf.pane).?;
        rects[n] = leaf.rect;
        n += 1;
    }
    // sorted by x (a small insertion sort: at most 8)
    var i: usize = 1;
    while (i < n) : (i += 1) {
        var j = i;
        while (j > 0 and rects[j].x < rects[j - 1].x) : (j -= 1) {
            std.mem.swap(gris.Rect, &rects[j], &rects[j - 1]);
            std.mem.swap(editor.ViewId, &out[j], &out[j - 1]);
        }
    }
    return out[0..n];
}

test "a pane is dragged by its bar: the middle of another pane swaps them, and a drop outside moves nothing (headless)" {
    var app: App = undefined;
    try app.init("t", "abc\ndef");
    defer app.deinit();
    var h: Rig = undefined;
    try h.init(&app, 600, 400);
    defer h.deinit();
    h.step();
    const first = app.rt.focusedView();
    try app.ui.paneAction(std.testing.allocator, &app.rt, .{ .split = .right });
    h.step();
    const second = app.rt.focusedView();
    var buf: [8]editor.ViewId = undefined;
    try std.testing.expectEqualSlices(editor.ViewId, &.{ first, second }, viewsLeftToRight(&h, &buf));
    // the left pane dropped on the middle of the right one: they trade places, and the moved pane has the focus
    const right = h.desktop.tiles.?.layout().leafList()[1].rect;
    dragPill(&h, 0, right.x + right.w / 2, right.y + right.h / 2);
    try std.testing.expectEqualSlices(editor.ViewId, &.{ second, first }, viewsLeftToRight(&h, &buf));
    try std.testing.expectEqual(first, app.rt.focusedView());
    try std.testing.expect(h.desktop.grab == null);
    // a third pane, below the second: the first dragged to its bottom edge goes under it
    try app.ui.paneAction(std.testing.allocator, &app.rt, .{ .split = .down });
    h.step();
    try std.testing.expectEqual(@as(usize, 3), h.desktop.tiles.?.state.tree.count());
    // dropped in the air (outside every pane's drop zones): nothing moves
    const before = h.desktop.tiles.?.layout().leafList()[0].rect;
    dragPill(&h, 0, 2, 2);
    try std.testing.expectEqual(before.x, h.desktop.tiles.?.layout().leafList()[0].rect.x);
    try std.testing.expectEqual(@as(usize, 3), h.desktop.tiles.?.state.tree.count());
}

test "a drag by the bar shows where the pane would land, and the preview goes when it is let go (headless)" {
    var app: App = undefined;
    try app.init("t", "abc\ndef");
    defer app.deinit();
    var h: Rig = undefined;
    try h.init(&app, 600, 400);
    defer h.deinit();
    h.step();
    try app.ui.paneAction(std.testing.allocator, &app.rt, .{ .split = .right });
    h.step();
    const left = h.desktop.tiles.?.layout().leafList()[0].rect;
    const right = h.desktop.tiles.?.layout().leafList()[1].rect;
    const pill = pillOf(&h, 0).rect;
    h.driver.moveTo(left.x + left.w / 2, left.y + 4);
    h.step();
    h.driver.moveTo(pill.x + pill.w / 2, pill.y + pill.h / 2);
    h.driver.press();
    h.step();
    try std.testing.expect(h.desktop.grab != null);
    h.driver.moveTo(right.x + right.w / 2, right.y + right.h / 2);
    h.step();
    var pixels: [600 * 400 * 4]u8 = undefined;
    try h.pixels(&pixels);
    // the middle drop is the whole pane: a tint of the preview colour over its text area (not the plain background)
    const bg = pixelAt(&pixels, 600, right.x + right.w - 20, right.y + right.h - 60);
    try std.testing.expect(!std.mem.eql(u8, &rgb(theme.dark.bg), &bg));
    h.driver.release();
    h.step();
    try h.pixels(&pixels);
    const after = h.desktop.tiles.?.layout().leafList()[1].rect;
    try std.testing.expectEqual(rgb(theme.dark.bg), pixelAt(&pixels, 600, after.x + after.w - 20, after.y + after.h - 60));
}

test "the pointer is a resize arrow over a divider, a move cursor on the grab bar, and the arrow elsewhere (headless)" {
    var app: App = undefined;
    try app.init("t", "abc\ndef");
    defer app.deinit();
    var h: Rig = undefined;
    try h.init(&app, 400, 220);
    defer h.deinit();
    h.step();
    try app.ui.paneAction(std.testing.allocator, &app.rt, .{ .split = .right });
    h.step();
    const cx = h.driver.cx();
    const layout = h.desktop.tiles.?.layout();
    const pane = layout.leafList()[0].rect;
    const div = layout.dividerList()[0].rect;
    // in a pane's middle: the arrow
    h.driver.moveTo(pane.x + pane.w / 2, pane.y + pane.h / 2);
    cx.setCursor(.default);
    h.step();
    h.desktop.pointerShape(cx);
    try std.testing.expectEqual(gris.Cursor.default, cx.cursor);
    // on the divider between two panes side by side: left-right arrows
    h.driver.moveTo(div.x + div.w / 2, div.y + div.h / 2);
    h.step();
    h.desktop.pointerShape(cx);
    try std.testing.expectEqual(gris.Cursor.resize_h, cx.cursor);
    // on the bar at a pane's top: move
    const pill = pillOf(&h, 0);
    h.driver.moveTo(pill.plain.x, pill.plain.y);
    h.step();
    h.desktop.pointerShape(cx);
    try std.testing.expectEqual(gris.Cursor.move, cx.cursor);
    try std.testing.expectEqual(gris.Cursor.resize_v, dividerCursor(.{ .x = 0, .y = 0, .w = 100, .h = 6 }));
}

test "the letter that Alt+B takes is not typed into the buffer when the platform also reports it as text (headless)" {
    var app: App = undefined;
    try app.init("t", "abc");
    defer app.deinit();
    var h: Rig = undefined;
    try h.init(&app, 400, 220);
    defer h.deinit();
    h.step();
    h.driver.key(.b, .{ .alt = true });
    h.step();
    try std.testing.expect(app.ui.buffer_mode);
    h.driver.key(.u, .{});
    h.driver.text("u");
    h.step();
    try std.testing.expect(!app.ui.buffer_mode);
}

test "the letter that Alt+W s takes is not typed into the buffer when the platform also reports it as text (headless)" {
    var app: App = undefined;
    try app.init("t", "abc");
    defer app.deinit();
    var h: Rig = undefined;
    try h.init(&app, 400, 220);
    defer h.deinit();
    h.step();
    h.driver.key(.w, .{ .alt = true });
    h.step(); // the keys of a person arrive in turns of the loop
    h.driver.key(.s, .{});
    h.driver.text("s");
    h.step();
    try std.testing.expect(app.ui.pane_resize);
    try app.expectText("abc");
    h.driver.key(.escape, .{});
    h.step();
    // a mode that a key ends: the letter is no text either (w closes nothing here, but it is taken)
    h.driver.key(.w, .{ .alt = true });
    h.step();
    h.driver.key(.escape, .{});
    h.driver.text("x");
    h.step();
    try app.expectText("abc");
}

test "smoke: prompts with suggestions, lists and Tab, one pane and two, through the real draw loop (headless)" {
    var fx: FileFixture = undefined;
    try fx.init(&.{.{ "a.txt", "one\n" }});
    defer fx.deinit();
    try fx.tmp.dir.createDirPath(std.testing.io, "sub");
    try fx.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "sub/b.txt", .data = "two\n" });
    var h: Rig = undefined;
    try h.init(&fx.app, 400, 300);
    defer h.deinit();
    for ([_]bool{ false, true }) |split| {
        if (split) {
            try fx.app.ui.paneAction(std.testing.allocator, &fx.app.rt, .{ .split = .right });
            h.step();
        }
        // open path: type, complete, cycle, delete, close
        try fx.app.key(.o, 0, .{ .ctrl = true });
        h.step();
        try fx.app.typeText("s");
        h.step();
        try fx.app.key(.tab, 0, .{});
        h.step();
        try fx.app.key(.tab, 0, .{});
        h.step();
        try fx.app.typeText("zzz");
        h.step();
        try fx.app.key(.escape, 0, .{});
        h.step();
        // the file browser and the quick open, Tab inside them
        try fx.app.chord("fb");
        h.step();
        try fx.app.key(.tab, 0, .{});
        h.step();
        try fx.app.typeText("su");
        h.step();
        try fx.app.key(.tab, 0, .{});
        h.step();
        try fx.app.key(.escape, 0, .{});
        h.step();
        try fx.app.chord("ff");
        h.step();
        try fx.app.key(.escape, 0, .{});
        h.step();
        // the palette on Alt+P, the buffers, a chord list, the lists with row actions
        try fx.app.key(.p, 'p', .{ .alt = true });
        h.step();
        try fx.app.key(.escape, 0, .{});
        h.step();
        try fx.app.chord("bb");
        h.step();
        try fx.app.key(.tab, 0, .{});
        h.step();
        try fx.app.key(.escape, 0, .{});
        h.step();
        try fx.app.key(.escape, 0, .{});
        h.step();
        try fx.app.chord("ss");
        h.step();
        try fx.app.typeText("one");
        try fx.app.key(.enter, 0, .{});
        h.step();
        try fx.app.key(.escape, 0, .{});
        h.step();
        try fx.app.chord("fe");
        h.step();
        try fx.app.key(.escape, 0, .{});
        h.step();
        try fx.app.chord("ft");
        h.step();
        try fx.app.key(.escape, 0, .{});
        h.step();
        try fx.app.chord("le");
        h.step();
        try fx.app.key(.escape, 0, .{});
        h.step();
        try fx.app.key(.k, 'k', .{ .alt = true });
        h.step();
        try fx.app.key(.escape, 0, .{});
        h.step();
    }
}

test "the text size keys: by the character, by position when there is none, Shift does not matter, Alt does" {
    const ctrl: gris.Mods = .{ .ctrl = true };
    const ctrl_shift: gris.Mods = .{ .ctrl = true, .shift = true };
    try std.testing.expectEqual(@as(?keymap.FontAction, .bigger), fontKeyAction(.equal, '=', ctrl));
    try std.testing.expectEqual(@as(?keymap.FontAction, .bigger), fontKeyAction(.equal, '+', ctrl_shift));
    try std.testing.expectEqual(@as(?keymap.FontAction, .bigger), fontKeyAction(.unknown, '+', ctrl)); // a layout where + is a key of its own
    try std.testing.expectEqual(@as(?keymap.FontAction, .bigger), fontKeyAction(.kp_add, '+', ctrl));
    try std.testing.expectEqual(@as(?keymap.FontAction, .bigger), fontKeyAction(.equal, 0, ctrl)); // no character reported: by position
    try std.testing.expectEqual(@as(?keymap.FontAction, .bigger), fontKeyAction(.kp_add, 0, ctrl));
    try std.testing.expectEqual(@as(?keymap.FontAction, .smaller), fontKeyAction(.minus, '-', ctrl));
    try std.testing.expectEqual(@as(?keymap.FontAction, .smaller), fontKeyAction(.unknown, '-', ctrl_shift));
    try std.testing.expectEqual(@as(?keymap.FontAction, .smaller), fontKeyAction(.kp_subtract, 0, ctrl));
    try std.testing.expectEqual(@as(?keymap.FontAction, .reset), fontKeyAction(.n0, '0', ctrl));
    try std.testing.expectEqual(@as(?keymap.FontAction, .reset), fontKeyAction(.n0, 0, ctrl));
    // not these: no Ctrl, Alt too, another key
    try std.testing.expectEqual(@as(?keymap.FontAction, null), fontKeyAction(.equal, '=', .{}));
    try std.testing.expectEqual(@as(?keymap.FontAction, null), fontKeyAction(.minus, '-', .{ .shift = true }));
    try std.testing.expectEqual(@as(?keymap.FontAction, null), fontKeyAction(.equal, '=', .{ .ctrl = true, .alt = true }));
    try std.testing.expectEqual(@as(?keymap.FontAction, null), fontKeyAction(.n0, '0', .{ .ctrl = true, .alt = true }));
    try std.testing.expectEqual(@as(?keymap.FontAction, null), fontKeyAction(.a, 'a', ctrl));
    try std.testing.expectEqual(@as(?keymap.FontAction, null), fontKeyAction(.n1, '1', ctrl));
    try std.testing.expectEqual(@as(?keymap.FontAction, null), fontKeyAction(.comma, ',', ctrl));
}

test "the text size steps by a pixel, stays in its range, and reset is the setting" {
    try std.testing.expectEqual(@as(f32, 14), stepFontSize(13, .bigger, 13));
    try std.testing.expectEqual(@as(f32, 12), stepFontSize(13, .smaller, 13));
    try std.testing.expectEqual(@as(f32, 13), stepFontSize(20, .reset, 13));
    try std.testing.expectEqual(@as(f32, 48), stepFontSize(48, .bigger, 13));
    try std.testing.expectEqual(@as(f32, 8), stepFontSize(8, .smaller, 13));
    try std.testing.expectEqual(@as(f32, 48), stepFontSize(47, .bigger, 13));
    try std.testing.expectEqual(@as(f32, 8), stepFontSize(9, .smaller, 13));
    try std.testing.expectEqual(@as(f32, 48), stepFontSize(60, .bigger, 13)); // a size outside the range (a font the system changed) comes back in
    try std.testing.expectEqual(@as(f32, 8), stepFontSize(2, .smaller, 13));
}

test "the layout with two faces: the bars follow the shell's, the rows and the gutter the buffer's" {
    const buffer: Metrics = .{ .line_height = 20, .ascent = 15, .descent = 5, .cell_width = 10 };
    const shell: Metrics = .{ .line_height = 14, .ascent = 11, .descent = 3, .cell_width = 7 };
    const lay = Layout.computeWith(800, 600, buffer, shell, 120); // three digits: the gutter is five cells of the buffer's face
    try std.testing.expectEqual(@as(f32, 50), lay.gutter_w);
    try std.testing.expectEqual(@as(f32, 20), lay.line_h);
    try std.testing.expectEqual(@as(f32, 14 + 8), lay.status.h); // barHeight of the shell's line
    try std.testing.expectEqual(@as(f32, 600 - 22), lay.status.y);
    try std.testing.expectEqual(@as(f32, 600 - 22), lay.text.h);
    try std.testing.expectEqual(@as(f32, 58), lay.text.x);
    try std.testing.expectEqual(@as(f32, 800 - 58), lay.text.w);
    try std.testing.expectEqual(@as(f32, 40), lay.lineRect(2).y);
    try std.testing.expectEqual(@as(f32, 20), lay.lineRect(2).h);
    // one face for both is `compute`'s old answer
    const same = Layout.computeWith(800, 600, buffer, buffer, 120);
    try std.testing.expectEqual(@as(f32, 20 + 8), same.status.h);
    // a window too small for the bar: no negative sizes
    const tiny = Layout.computeWith(30, 10, buffer, shell, 1);
    try std.testing.expect(tiny.text.h >= 0 and tiny.text.w >= 0);
}

test "Ctrl+= and Ctrl+- resize the buffer's font by a pixel, Ctrl+0 returns to the setting, the shell's font stays; the chords and the clamp (headless)" {
    var app: App = undefined;
    try app.init("t", "abcdef");
    defer app.deinit();
    app.rt.settings.font_size = 20;
    app.rt.settings.shell_font_size = 11;
    var h: Rig = undefined;
    try h.init(&app, 480, 200);
    defer h.deinit();
    h.step();
    const mono = h.driver.cx().fonts().mono;
    const sans = h.driver.cx().fonts().sans;
    // the window starts at the settings' sizes: the buffer's face and the chrome's face
    try std.testing.expectEqual(@as(f32, 20), mono.px());
    try std.testing.expectEqual(@as(f32, 11), sans.px());

    h.driver.key(.equal, .{ .ctrl = true });
    h.step();
    try std.testing.expectEqual(@as(f32, 21), mono.px());
    try std.testing.expectEqual(@as(f32, 11), sans.px()); // the shell is not touched
    h.driver.key(.minus, .{ .ctrl = true });
    h.driver.key(.minus, .{ .ctrl = true });
    h.driver.key(.minus, .{ .ctrl = true });
    h.step();
    try std.testing.expectEqual(@as(f32, 18), mono.px());
    h.driver.key(.n0, .{ .ctrl = true });
    h.step();
    try std.testing.expectEqual(@as(f32, 20), mono.px());
    try app.expectText("abcdef"); // nothing was typed, nothing moved

    // the leader's appearance menu does the same: Alt+K a i, a o, a r
    h.driver.key(.k, .{ .alt = true });
    h.driver.key(.a, .{});
    h.driver.key(.i, .{});
    h.step();
    try std.testing.expectEqual(@as(f32, 21), mono.px());
    h.driver.key(.k, .{ .alt = true });
    h.driver.key(.a, .{});
    h.driver.key(.o, .{});
    h.step(); // a request is kept until the frame takes it: the last of a frame wins, so one chord a frame
    h.driver.key(.k, .{ .alt = true });
    h.driver.key(.a, .{});
    h.driver.key(.o, .{});
    h.step();
    try std.testing.expectEqual(@as(f32, 19), mono.px());
    h.driver.key(.k, .{ .alt = true });
    h.driver.key(.a, .{});
    h.driver.key(.r, .{});
    h.step();
    try std.testing.expectEqual(@as(f32, 20), mono.px());

    // the range
    // (gris holds 64 injected events a frame and a key is a press and a release: ten keys a frame, then a step)
    var i: usize = 0;
    while (i < 6) : (i += 1) {
        var k: usize = 0;
        while (k < 10) : (k += 1) h.driver.key(.equal, .{ .ctrl = true });
        h.step();
    }
    try std.testing.expectEqual(@as(f32, 48), mono.px());
    i = 0;
    while (i < 6) : (i += 1) {
        var k: usize = 0;
        while (k < 10) : (k += 1) h.driver.key(.minus, .{ .ctrl = true });
        h.step();
    }
    try std.testing.expectEqual(@as(f32, 8), mono.px());
    try std.testing.expectEqual(@as(f32, 11), sans.px());
    // and a frame at each extreme draws without a panic, in a tiny window too
    h.step();
}

test "the pane's bar follows the shell's size and the rows a pane shows the buffer's, at two sizes (headless)" {
    for ([_]struct { font: u8, shell: u8 }{ .{ .font = 20, .shell = 29 }, .{ .font = 11, .shell = 17 } }) |sizes| {
        var app: App = undefined;
        try app.init("t", "x\n"); // one line, so the text area below it is plain background
        defer app.deinit();
        app.rt.settings.font_size = sizes.font;
        app.rt.settings.shell_font_size = sizes.shell;
        var h: Rig = undefined;
        try h.init(&app, 480, 300);
        defer h.deinit();
        h.step();

        const buffer = h.driver.cx().fonts().mono;
        const shell = h.driver.cx().fonts().sans;
        try std.testing.expectEqual(@as(f32, @floatFromInt(sizes.font)), buffer.px());
        try std.testing.expectEqual(@as(f32, @floatFromInt(sizes.shell)), shell.px());

        const body: gris.Rect = .{ .w = 480, .h = 300 };
        const shell_line_h = metrics(shell).line_height;
        const pane = panesBody(body, shell_line_h);
        const lay = Layout.computeWith(pane.w, pane.h, metrics(buffer), metrics(shell), 1);
        // the rows the core was told are the buffer's, not the shell's
        const want_rows: usize = @intFromFloat(@max(1, @floor(lay.text.h / lay.line_h)));
        try std.testing.expectEqual(want_rows, h.snap.visible);

        var pixels: [480 * 300 * 4]u8 = undefined;
        try h.pixels(&pixels);
        const bar_top = pane.h - barHeight(shell_line_h);
        const buffer_bar_top = pane.h - barHeight(metrics(buffer).line_height);
        try std.testing.expect(bar_top < buffer_bar_top); // the shell's line is the taller one here
        // the bar is where the shell's line height puts it: its band is there, and the text area just above it is not
        try std.testing.expectEqual(rgb(theme.dark.status), pixelAt(&pixels, 480, pane.w - 5, bar_top + 2));
        try std.testing.expectEqual(rgb(theme.dark.status), pixelAt(&pixels, 480, pane.w - 5, buffer_bar_top + 2));
        try std.testing.expectEqual(rgb(theme.dark.bg), pixelAt(&pixels, 480, pane.w - 5, bar_top - 2));
    }
}

test "the size keys and the appearance chords change only the buffer's face, to the smallest size and back (headless)" {
    var app: App = undefined;
    try app.init("t", "x");
    defer app.deinit();
    app.rt.settings.font_size = 20;
    app.rt.settings.shell_font_size = 11;
    var h: Rig = undefined;
    try h.init(&app, 320, 160);
    defer h.deinit();
    h.step();
    const mono = h.driver.cx().fonts().mono;
    const sans = h.driver.cx().fonts().sans;
    try std.testing.expectEqual(@as(f32, 20), mono.px());
    try std.testing.expectEqual(@as(f32, 11), sans.px());

    // the keys, by position when the driver reports no character (in batches: a frame's input queue holds 64 events)
    h.driver.key(.equal, .{ .ctrl = true });
    h.step();
    try std.testing.expectEqual(@as(f32, 21), mono.px());
    var batch: usize = 0;
    while (batch < 6) : (batch += 1) {
        for (0..10) |_| h.driver.key(.equal, .{ .ctrl = true });
        h.step();
    }
    try std.testing.expectEqual(@as(f32, 48), mono.px());
    batch = 0;
    while (batch < 6) : (batch += 1) {
        for (0..10) |_| h.driver.key(.minus, .{ .ctrl = true });
        h.step();
    }
    try std.testing.expectEqual(@as(f32, 8), mono.px());
    try std.testing.expectEqual(@as(f32, 11), sans.px()); // the shell's face is never touched

    // the leader's appearance menu: a r resets, a i is one bigger, a o one smaller
    h.driver.key(.k, .{ .alt = true });
    h.driver.key(.a, .{});
    h.driver.key(.r, .{});
    h.step();
    try std.testing.expectEqual(@as(f32, 20), mono.px());
    h.driver.key(.k, .{ .alt = true });
    h.driver.key(.a, .{});
    h.driver.key(.i, .{});
    h.step();
    try std.testing.expectEqual(@as(f32, 21), mono.px());
    h.driver.key(.k, .{ .alt = true });
    h.driver.key(.a, .{});
    h.driver.key(.o, .{});
    h.step();
    try std.testing.expectEqual(@as(f32, 20), mono.px());

    // the window says its font can change, so the palette offers the entries
    h.driver.key(.f1, .{});
    h.step();
    try std.testing.expect(app.ui.finder.open);
    var found = false;
    for (app.ui.finder.items.items) |item| found = found or std.mem.eql(u8, item.label, "Bigger text");
    try std.testing.expect(found);
    h.driver.key(.escape, .{});
    h.step();
    try std.testing.expect(!app.ui.finder.open);
}

test "a text size change in a window barely big enough to draw does not panic (headless)" {
    for ([_]u8{ 8, 48 }) |size| {
        {
            var app: App = undefined;
            try app.init("t", "x");
            defer app.deinit();
            app.rt.settings.font_size = size;
            app.rt.settings.shell_font_size = size;
            var h: Rig = undefined;
            try h.init(&app, 48, 26);
            defer h.deinit();
            h.step();
            h.driver.key(.minus, .{ .ctrl = true });
            h.driver.key(.minus, .{ .ctrl = true });
            h.step();
            h.driver.key(.equal, .{ .ctrl = true });
            h.step();
        }
    }
}

test {
    _ = @import("cell_art.zig");
    _ = @import("theme.zig");
}

const palette_names = @typeInfo(theme.Palette).@"struct".field_names;

/// The colours of a palette in the order of its fields.
fn colourList(p: theme.Palette) [palette_names.len]gris.Color {
    var out: [palette_names.len]gris.Color = undefined;
    inline for (palette_names, 0..) |name, i| out[i] = @field(p, name);
    return out;
}

/// A palette whose every colour is one the old look did not have: the colours the window draws with must be these, or the draw code still has a colour of its own.
fn strangePalette() theme.Palette {
    var p = theme.dark;
    inline for (palette_names, 0..) |name, i| {
        @field(p, name) = gris.Color.rgb(@truncate(i * 7 + 3), @truncate(250 - i * 5), @truncate(i * 11 + 101));
    }
    return p;
}

/// Fails when a pixel of the frame is exactly a colour of the old look: after `strangePalette` swapped them all, none can be there unless something draws with a colour that is not the palette's.
fn expectNoOldColour(pixels: []const u8, width: usize, what: []const u8) !void {
    const old = colourList(theme.dark);
    var i: usize = 0;
    while (i + 3 < pixels.len) : (i += 4) {
        for (old, 0..) |c, k| {
            if (pixels[i] == c.r and pixels[i + 1] == c.g and pixels[i + 2] == c.b) {
                std.debug.print("{s}: the pixel ({d}, {d}) is `dark.{s}`, a colour of the old look\n", .{ what, (i / 4) % width, (i / 4) / width, palette_names[k] });
                return error.OldColourStillDrawn;
            }
        }
    }
}

/// Fails when a pixel is exactly a colour of the old dark look that the palette now in force does not also have: every drawn colour must
/// come from the palette, and the two palettes may only coincide where they actually agree on a colour.
fn expectNoDarkOnlyColour(pixels: []const u8, width: usize, now: theme.Palette, what: []const u8) !void {
    const old = colourList(theme.dark);
    const in_force = colourList(now);
    var i: usize = 0;
    while (i + 3 < pixels.len) : (i += 4) {
        for (old, 0..) |c, k| {
            if (pixels[i] != c.r or pixels[i + 1] != c.g or pixels[i + 2] != c.b) continue;
            var shared = false;
            for (in_force) |n| shared = shared or (n.r == c.r and n.g == c.g and n.b == c.b);
            if (shared) continue;
            std.debug.print("{s}: the pixel ({d}, {d}) is `dark.{s}`, a colour of the old look\n", .{ what, (i / 4) % width, (i / 4) / width, palette_names[k] });
            return error.OldColourStillDrawn;
        }
    }
}

test "the draw code takes its colours from the window's palette: change it and the next frame is drawn in the new ones (headless)" {
    var app: App = undefined;
    try app.init("t", "abc(def)\nsecond line\nthird");
    defer app.deinit();
    var h: Rig = undefined;
    try h.init(&app, 480, 240);
    defer h.deinit();
    h.step();
    const old = theme.dark;
    var pixels: [480 * 240 * 4]u8 = undefined;
    try h.pixels(&pixels);
    // the first frame is the look the window had: the pane's background is `dark.bg`
    try std.testing.expectEqual(rgb(old.bg), pixelAt(&pixels, 480, 470, 150));

    const strange = strangePalette();
    // the strange colours must not coincide with the old ones, or the scan below proves nothing
    for (colourList(strange)) |x| {
        for (colourList(old)) |y| try std.testing.expect(x.r != y.r or x.g != y.g or x.b != y.b);
    }
    h.desktop.palette = strange;
    // a scene that draws a good part of the palette: a selection, an extra caret, the bracket pair, two panes (the window colour, borders, dimming), the bars
    try app.rt.run(.{ .move = .{ .to = 2 } });
    try app.rt.run(.{ .extend = .right });
    try app.rt.run(.{ .extend = .right });
    try app.rt.run(.add_cursor_below);
    h.step();
    try h.pixels(&pixels);
    try std.testing.expectEqual(rgb(strange.bg), pixelAt(&pixels, 480, 470, 150));
    try expectNoOldColour(&pixels, 480, "one pane");

    try app.ui.paneAction(std.testing.allocator, &app.rt, .{ .split = .right });
    h.step();
    try h.pixels(&pixels);
    try expectNoOldColour(&pixels, 480, "two panes");
    try std.testing.expectEqual(rgb(strange.window), pixelAt(&pixels, 480, 1, 1));

    // the leader's list is drawn over the text: its colours too
    h.driver.key(.k, .{ .alt = true });
    h.step();
    try h.pixels(&pixels);
    try expectNoOldColour(&pixels, 480, "the which-key list");

    // the palette can go back: the window is as it was
    h.driver.key(.escape, .{});
    h.desktop.palette = theme.dark;
    h.step();
    try h.pixels(&pixels);
    try std.testing.expectEqual(rgb(old.window), pixelAt(&pixels, 480, 1, 1));
}

test {
    _ = @import("color.zig");
}

test {
    _ = @import("theme_file.zig");
}

/// A temporary settings place with theme files, for the tests: `cfg/settings.zon` (absent) and `cfg/themes/<name>.zon` for each pair, loaded into the runtime.
fn themeFixture(app: *App, tmp: *std.testing.TmpDir, files: []const [2][]const u8) !void {
    try tmp.dir.createDirPath(std.testing.io, "cfg/themes");
    for (files) |f| {
        const sub = try std.fmt.allocPrint(std.testing.allocator, "cfg/themes/{s}.zon", .{f[0]});
        defer std.testing.allocator.free(sub);
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = sub, .data = f[1] });
    }
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    const path = try std.fs.path.join(std.testing.allocator, &.{ root, "cfg", "settings.zon" });
    defer std.testing.allocator.free(path);
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try env.put("LCOD_CONFIG", path);
    if (try app.rt.loadSettings(&env)) |problem| std.testing.allocator.free(problem);
}

/// The pane's background pixel of the last frame (inside the text area of a 480 by 240 window).
fn paneBackground(h: *Rig) ![3]u8 {
    var pixels: [480 * 240 * 4]u8 = undefined;
    try h.pixels(&pixels);
    return pixelAt(&pixels, 480, 470, 150);
}

test "the window starts with the theme the setting names: dark by default, light when it says so (headless)" {
    {
        var app: App = undefined;
        try app.init("t", "abc");
        defer app.deinit();
        var h: Rig = undefined;
        try h.init(&app, 480, 240);
        defer h.deinit();
        h.step();
        try std.testing.expectEqual(rgb(theme.dark.bg), try paneBackground(&h));
        try std.testing.expectEqualStrings("dark", h.desktop.theme_name);
    }
    var app: App = undefined;
    try app.init("t", "abc");
    defer app.deinit();
    app.rt.settings.theme = "light";
    var h: Rig = undefined;
    try h.init(&app, 480, 240);
    defer h.deinit();
    h.step();
    try std.testing.expectEqual(rgb(theme.derive(theme.light_theme).bg), try paneBackground(&h));
    try std.testing.expectEqualStrings("light", h.desktop.theme_name);
    try std.testing.expectEqualStrings("light", app.ui.theme_current);
    try std.testing.expect(app.ui.theme_supported);
}

test "Alt+K a t lists the themes and Enter switches to one: a built-in, then a file (headless)" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var app: App = undefined;
    try app.init("t", "abc");
    defer app.deinit();
    try themeFixture(&app, &tmp, &.{.{ "night", ".{ .background = \"#102030\", .accent = \"#f80\" }" }});
    var h: Rig = undefined;
    try h.init(&app, 480, 240);
    defer h.deinit();
    h.step();
    const dark_bg = try paneBackground(&h);

    h.driver.key(.k, .{ .alt = true });
    h.driver.key(.a, .{});
    h.driver.key(.t, .{});
    h.step();
    try std.testing.expect(app.ui.finder.open and app.ui.finder_kind == .themes);
    try std.testing.expectEqual(@as(usize, 3), app.ui.finder.items.items.len); // dark, light, night
    h.driver.key(.down, .{}); // light
    h.driver.key(.enter, .{});
    h.step();
    h.step();
    try std.testing.expect(!app.ui.finder.open);
    try std.testing.expectEqual(rgb(theme.derive(theme.light_theme).bg), try paneBackground(&h));
    try std.testing.expect(!std.mem.eql(u8, &dark_bg, &(try paneBackground(&h))));

    // a theme file: its background is the pane's, exactly
    h.driver.key(.k, .{ .alt = true });
    h.driver.key(.a, .{});
    h.driver.key(.t, .{});
    h.step();
    h.driver.key(.down, .{});
    h.driver.key(.enter, .{}); // light was selected (the current one): down is night
    h.step();
    h.step();
    try std.testing.expectEqual([3]u8{ 0x10, 0x20, 0x30 }, try paneBackground(&h));
    try std.testing.expectEqualStrings("night", h.desktop.theme_name);
}

test "a bad theme file keeps the theme and says why; a missing one too; a file changed on disk is read again by the reload (headless)" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var app: App = undefined;
    try app.init("t", "abc");
    defer app.deinit();
    try themeFixture(&app, &tmp, &.{
        .{ "broken", ".{ .background = \"#12\" }" },
        .{ "night", ".{ .background = \"#102030\" }" },
    });
    app.rt.settings.theme = "night";
    var h: Rig = undefined;
    try h.init(&app, 480, 240);
    defer h.deinit();
    h.step();
    try std.testing.expectEqual([3]u8{ 0x10, 0x20, 0x30 }, try paneBackground(&h));

    // a bad file: the pane keeps its colour and the message says what is wrong, naming the file
    try app.ui.askThemeForTest(std.testing.allocator, "broken");
    h.step();
    try std.testing.expectEqual([3]u8{ 0x10, 0x20, 0x30 }, try paneBackground(&h));
    try std.testing.expect(std.mem.startsWith(u8, app.ui.message.items, "themes/broken.zon"));
    try std.testing.expectEqualStrings("night", h.desktop.theme_name);
    // a name nothing has
    try app.ui.askThemeForTest(std.testing.allocator, "nothing");
    h.step();
    try std.testing.expectEqual([3]u8{ 0x10, 0x20, 0x30 }, try paneBackground(&h));
    try std.testing.expect(std.mem.indexOf(u8, app.ui.message.items, "nothing") != null);
    try std.testing.expectEqualStrings("night", h.desktop.theme_name);

    // the reload reads the file again
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "cfg/themes/night.zon", .data = ".{ .background = \"#304050\" }" });
    h.driver.key(.k, .{ .alt = true });
    h.driver.key(.a, .{});
    h.driver.key(.l, .{});
    h.step();
    h.step();
    try std.testing.expectEqual([3]u8{ 0x30, 0x40, 0x50 }, try paneBackground(&h));

    // a setting that names a theme that cannot be had: the window starts as dark and says so
    var app2: App = undefined;
    try app2.init("t", "abc");
    defer app2.deinit();
    try themeFixture(&app2, &tmp, &.{});
    app2.rt.settings.theme = "broken";
    var h2: Rig = undefined;
    try h2.init(&app2, 480, 240);
    defer h2.deinit();
    h2.step();
    try std.testing.expectEqual(rgb(theme.dark.bg), try paneBackground(&h2));
    try std.testing.expectEqualStrings("dark", h2.desktop.theme_name);
    try std.testing.expect(std.mem.startsWith(u8, app2.ui.message.items, "themes/broken.zon"));
}

test "a window in the light theme draws no colour of the old dark look (headless)" {
    var app: App = undefined;
    try app.init("t", "abc(def)\nsecond line\nthird");
    defer app.deinit();
    app.rt.settings.theme = "light";
    var h: Rig = undefined;
    try h.init(&app, 480, 240);
    defer h.deinit();
    h.step();
    try std.testing.expectEqualStrings("light", h.desktop.theme_name);
    const light = theme.derive(theme.light_theme);
    try std.testing.expectEqual(rgb(light.bg), try paneBackground(&h));

    // A scene that draws a good part of the palette: a selection, an extra caret, the gutter and both bars.
    try app.rt.run(.{ .move = .{ .to = 2 } });
    try app.rt.run(.{ .extend = .right });
    try app.rt.run(.{ .extend = .right });
    try app.rt.run(.add_cursor_below);
    h.step();
    var pixels: [480 * 240 * 4]u8 = undefined;
    try h.pixels(&pixels);
    try expectNoDarkOnlyColour(&pixels, 480, light, "the light theme");

    // The leader's list is drawn over the text: its colours must be the light palette's too.
    h.driver.key(.k, .{ .alt = true });
    h.step();
    try h.pixels(&pixels);
    try expectNoDarkOnlyColour(&pixels, 480, light, "the leader's list in the light theme");
}

// ---- docks (`docs/ROADMAP.md`, "Next, before the debug pane: docks"; the model is `tiles`, the seam `keymap.panes.Backend.docks`)

fn caretColumn(app: *App) !usize {
    var snap = editor.Snapshot.init(std.testing.allocator);
    defer snap.deinit();
    _ = try app.rt.snapshot(&snap, 10, 0);
    return snap.position.col;
}

fn dockLeaf(h: *Rig, d: keymap.panes.Dock) ?gris.Rect {
    const layout = h.desktop.tiles.?.layout();
    return layout.rectOf(@as(tiles.Dock, switch (d) {
        .left => .left,
        .right => .right,
        .bottom => .bottom,
    }).pane());
}

test "Alt+1 shows the left dock beside the buffer and gives it the focus; Alt+1 again hides it (headless)" {
    var app: App = undefined;
    try app.init("t", "abc");
    defer app.deinit();
    var h: Rig = undefined;
    try h.init(&app, 600, 300);
    defer h.deinit();
    h.step();
    const full = h.desktop.rectOf(h.driver.cx(), app.rt.focusedView());
    h.driver.key(.n1, .{ .alt = true });
    h.step();
    const dock = dockLeaf(&h, .left) orelse return error.NoDock;
    try std.testing.expectEqual(@as(?keymap.panes.Dock, .left), app.ui.dockFocused());
    const narrowed = h.desktop.rectOf(h.driver.cx(), app.rt.focusedView());
    try std.testing.expect(narrowed.w < full.w);
    try std.testing.expect(narrowed.x >= dock.x + dock.w); // beside the dock, never under it
    h.driver.key(.n1, .{ .alt = true });
    h.step();
    try std.testing.expect(dockLeaf(&h, .left) == null);
    try std.testing.expectEqual(@as(?keymap.panes.Dock, null), app.ui.dockFocused());
    try std.testing.expectApproxEqAbs(full.w, h.desktop.rectOf(h.driver.cx(), app.rt.focusedView()).w, 0.5);
}

test "Alt+2 and Alt+3 show the right and the bottom dock; Alt+Shift+1 sends the focused dock to the left (headless)" {
    var app: App = undefined;
    try app.init("t", "abc");
    defer app.deinit();
    var h: Rig = undefined;
    try h.init(&app, 700, 400);
    defer h.deinit();
    h.step();
    h.driver.key(.n2, .{ .alt = true });
    h.step();
    try std.testing.expect(dockLeaf(&h, .right) != null);
    h.driver.key(.n3, .{ .alt = true });
    h.step();
    try std.testing.expect(dockLeaf(&h, .bottom) != null);
    try std.testing.expectEqual(@as(?keymap.panes.Dock, .bottom), app.ui.dockFocused());
    h.driver.key(.n1, .{ .alt = true, .shift = true });
    h.step();
    try std.testing.expect(dockLeaf(&h, .left) != null and dockLeaf(&h, .bottom) == null);
    try std.testing.expectEqual(@as(?keymap.panes.Dock, .left), app.ui.dockFocused());
}

test "a name longer than the files dock is cut at the dock's edge (headless)" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    // block characters are drawn solid, so their pixels are exactly the text's colour (glyphs are antialiased)
    const blocks: [60][3]u8 = @splat("\u{2588}".*);
    const long: [180]u8 = @bitCast(blocks);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = &long, .data = "" });
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    var app: App = undefined;
    app = .{ .rt = try editor.Runtime.init(std.testing.allocator, std.testing.io, root, "t", ""), .clipboard = .init(std.testing.allocator) };
    app.ui.clipboard = app.clipboard.clipboard();
    defer app.deinit();
    var h: Rig = undefined;
    try h.init(&app, 480, 240);
    defer h.deinit();
    h.step();
    h.driver.key(.n1, .{ .alt = true });
    h.step();
    h.step();
    const dock = dockLeaf(&h, .left).?;
    var pixels: [480 * 240 * 4]u8 = undefined;
    try h.pixels(&pixels);
    const colour = theme.dark.text;
    // the name is on the screen inside the dock, and nothing in its colour is past the dock in the name's row
    var inside = false;
    var past = false;
    var y = dock.y + tiles.titleHeight(metrics(h.driver.cx().fonts().sans).line_height);
    const bottom = y + metrics(h.driver.cx().fonts().sans).line_height;
    while (y < bottom) : (y += 1) {
        var x = dock.x;
        while (x < 479) : (x += 1) {
            if (!std.mem.eql(u8, &pixelAt(&pixels, 480, x, y), &.{ colour.r, colour.g, colour.b })) continue;
            if (x < dock.x + dock.w) inside = true else if (x > dock.x + dock.w + 40) past = true;
        }
    }
    try std.testing.expect(inside);
    try std.testing.expect(!past);
}

test "with a dock focused typing reaches no buffer, Esc or Alt+arrow gives the focus back, and then typing works (headless)" {
    var app: App = undefined;
    try app.init("t", "abc");
    defer app.deinit();
    var h: Rig = undefined;
    try h.init(&app, 600, 300);
    defer h.deinit();
    h.step();
    h.driver.key(.n1, .{ .alt = true });
    h.step();
    h.driver.key(.x, .{});
    h.driver.text("x");
    h.driver.key(.enter, .{});
    h.driver.key(.backspace, .{});
    h.step();
    try std.testing.expectEqual(@as(usize, 0), try caretColumn(&app));
    h.driver.key(.right, .{ .alt = true }); // from the dock, the buffer lies to its right
    h.step();
    try std.testing.expectEqual(@as(?keymap.panes.Dock, null), app.ui.dockFocused());
    h.driver.text("x");
    h.step();
    try std.testing.expectEqual(@as(usize, 1), try caretColumn(&app));
    h.driver.key(.left, .{ .alt = true }); // the buffer's left edge: the dock again
    h.step();
    try std.testing.expectEqual(@as(?keymap.panes.Dock, .left), app.ui.dockFocused());
    h.driver.key(.escape, .{});
    h.step();
    try std.testing.expectEqual(@as(?keymap.panes.Dock, null), app.ui.dockFocused());
}

test "the leader's chords reach the docks in the window too (headless)" {
    var app: App = undefined;
    try app.init("t", "abc");
    defer app.deinit();
    var h: Rig = undefined;
    try h.init(&app, 600, 300);
    defer h.deinit();
    h.step();
    try app.chord("wdb"); // Alt+K w d b
    h.step();
    try std.testing.expect(dockLeaf(&h, .bottom) != null);
    try app.chord("wol");
    h.step();
    try std.testing.expect(dockLeaf(&h, .left) != null and dockLeaf(&h, .bottom) == null);
}

test "a click in a dock focuses it and a click in the buffer takes the focus back; the divider of a dock resizes it (headless)" {
    var app: App = undefined;
    try app.init("t", "abc");
    defer app.deinit();
    var h: Rig = undefined;
    try h.init(&app, 700, 400);
    defer h.deinit();
    h.step();
    h.driver.key(.n1, .{ .alt = true });
    h.step();
    h.driver.key(.right, .{ .alt = true });
    h.step();
    try std.testing.expectEqual(@as(?keymap.panes.Dock, null), app.ui.dockFocused());
    const dock = dockLeaf(&h, .left).?;
    h.driver.click(dock.x + dock.w / 2, dock.y + 2); // the title strip: a row of the tree would open a file
    h.step();
    try std.testing.expectEqual(@as(?keymap.panes.Dock, .left), app.ui.dockFocused());
    const view = h.desktop.rectOf(h.driver.cx(), app.rt.focusedView());
    h.driver.click(view.x + view.w / 2, view.y + 10);
    h.step();
    try std.testing.expectEqual(@as(?keymap.panes.Dock, null), app.ui.dockFocused());
    // the divider between the dock and the buffer
    const layout = h.desktop.tiles.?.layout();
    const d = layout.dividerList()[0];
    h.driver.moveTo(d.rect.center().x, d.rect.center().y);
    h.driver.press();
    h.step();
    h.driver.moveTo(d.rect.center().x + 50, d.rect.center().y);
    h.step();
    h.driver.release();
    h.step();
    try std.testing.expect(dockLeaf(&h, .left).?.w > dock.w + 30);
}

test "the left dock is the agent pane: typing goes to its prompt, Enter sends it, a typed y answers a question, and the pane is drawn (headless)" {
    var app: App = undefined;
    try app.init("t", "abc");
    defer app.deinit();
    var h: Rig = undefined;
    try h.init(&app, 600, 300);
    defer h.deinit();
    h.step();
    h.driver.key(.n2, .{ .alt = true });
    h.step();
    try std.testing.expect(app.ui.agentOwnsKeys());
    h.driver.text("hi");
    h.driver.key(.o, .{});
    h.step();
    try std.testing.expectEqualStrings("hi", app.ui.agent_pane.prompt()); // typing reached the prompt, not the buffer
    try std.testing.expectEqual(@as(usize, 0), try caretColumn(&app));
    h.driver.key(.backspace, .{});
    h.step();
    try std.testing.expectEqualStrings("h", app.ui.agent_pane.prompt());
    h.driver.key(.u, .{ .ctrl = true });
    h.step();
    try std.testing.expectEqualStrings("", app.ui.agent_pane.prompt());
    h.driver.text("question");
    h.driver.key(.enter, .{});
    h.step();
    try std.testing.expectEqualStrings("", app.ui.agent_pane.prompt()); // sent (no agent is set: the runtime only says so)
    try std.testing.expect(std.mem.indexOf(u8, app.ui.message.items, "LCOD_ACP") != null);
    // the pane's size is what the dock holds, in characters
    try std.testing.expect(app.ui.agent_cols > 5 and app.ui.agent_rows > 3);
    // a question is answered by one letter, which is not typed
    app.ui.agent_shown = .{ .configured = true, .asking = "allow edit: a.txt? y yes, a always, n no" };
    h.driver.text("y");
    h.step();
    try std.testing.expectEqualStrings("", app.ui.agent_pane.prompt());
    h.driver.key(.escape, .{});
    h.step();
    try std.testing.expectEqual(@as(?keymap.panes.Dock, null), app.ui.dockFocused());
}

test "an agent makes the window listen: the bar says so, a proposal waits for the person, and the leader's keys answer it (headless)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const runtime = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(runtime);
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try env.put("XDG_RUNTIME_DIR", runtime);

    var app: App = undefined;
    try app.init("t", "abc");
    defer app.deinit();
    var slot: ?listening_mod.Listening = null;
    defer if (slot) |*l| l.deinit();
    const note = listening_mod.begin(&slot, std.testing.allocator, std.testing.io, &env, app.rt.root, &slot, postNothing) orelse return error.NoNote;
    defer std.testing.allocator.free(note);
    try std.testing.expect(std.mem.startsWith(u8, note, "listening: "));
    try std.testing.expect(slot != null);
    app.ui.listen = listening_mod.control(&slot);
    var names: [64]u8 = undefined;
    try std.testing.expect(app.ui.listenerStatus(&names).listening);
    // nothing is waiting: the review says so
    try app.ui.runBinding(std.testing.allocator, &app.rt, .{ .shell = .proposal_show });
    try std.testing.expect(std.mem.indexOf(u8, app.ui.message.items, "no proposal") != null);
    // stopping listening through the leader's action closes the socket and empties the slot
    try app.ui.runBinding(std.testing.allocator, &app.rt, .{ .shell = .listen_stop });
    try std.testing.expect(slot == null);
}

test "an open dock is drawn, empty, and the window draws no dock when none is open (headless)" {
    var app: App = undefined;
    try app.init("t", "abc");
    defer app.deinit();
    var h: Rig = undefined;
    try h.init(&app, 600, 300);
    defer h.deinit();
    h.step();
    h.driver.key(.n1, .{ .alt = true });
    h.step();
    const dock = dockLeaf(&h, .left).?;
    var pixels: [600 * 300 * 4]u8 = undefined;
    try h.pixels(&pixels);
    const at = struct {
        fn colour(px: []const u8, w: usize, x: f32, y: f32) [3]u8 {
            const i = (@as(usize, @intFromFloat(y)) * w + @as(usize, @intFromFloat(x))) * 4;
            return .{ px[i], px[i + 1], px[i + 2] };
        }
    }.colour;
    const window = app_window_colour(&h);
    // the middle of the dock is its own surface, not the window's colour and not the buffer's, and the title strip has glyphs on it
    const inner = at(&pixels, 600, dock.x + dock.w / 2, dock.y + dock.h - 20);
    try std.testing.expect(!std.mem.eql(u8, &inner, &window));
    var glyphs = false;
    var x: f32 = dock.x + 4;
    while (x < dock.x + dock.w - 4) : (x += 1) {
        const c = at(&pixels, 600, x, dock.y + 10);
        if (!std.mem.eql(u8, &c, &at(&pixels, 600, dock.x + dock.w - 3, dock.y + 10))) glyphs = true;
    }
    try std.testing.expect(glyphs); // the dock's name is drawn in its title strip
}

fn app_window_colour(h: *Rig) [3]u8 {
    const c = h.desktop.palette.window;
    return .{ c.r, c.g, c.b };
}

test "Esc leaves a focused dock open and gives the panes the focus back (headless)" {
    var app: App = undefined;
    try app.init("t", "abc");
    defer app.deinit();
    var h: Rig = undefined;
    try h.init(&app, 600, 300);
    defer h.deinit();
    h.step();
    h.driver.key(.n1, .{ .alt = true });
    h.step();
    try std.testing.expectEqual(@as(?keymap.panes.Dock, .left), app.ui.dockFocused());
    h.driver.key(.escape, .{});
    h.step();
    try std.testing.expectEqual(@as(?keymap.panes.Dock, null), app.ui.dockFocused());
    try std.testing.expect(dockLeaf(&h, .left) != null); // it stays open
}

test "with a dock focused a paste reaches no buffer (headless)" {
    var app: App = undefined;
    try app.init("t", "abc");
    defer app.deinit();
    var h: Rig = undefined;
    try h.init(&app, 600, 300);
    defer h.deinit();
    h.step();
    h.driver.key(.n1, .{ .alt = true });
    h.step();
    app.clipboard.put("XYZ");
    h.driver.key(.v, .{ .ctrl = true });
    h.step();
    try app.expectText("abc");
    // the same paste reaches the buffer once the focus is back in it
    h.driver.key(.right, .{ .alt = true });
    h.step();
    h.driver.key(.v, .{ .ctrl = true });
    h.step();
    try app.expectText("XYZabc");
}

test "a dock without the focus is dimmed like a pane without it (headless)" {
    var app: App = undefined;
    try app.init("t", "abc");
    defer app.deinit();
    var h: Rig = undefined;
    try h.init(&app, 600, 300);
    defer h.deinit();
    h.step();
    h.driver.key(.n1, .{ .alt = true });
    h.step();
    const dock = dockLeaf(&h, .left).?;
    const x = dock.x + dock.w - 20;
    const y = dock.y + dock.h - 20;
    var pixels: [600 * 300 * 4]u8 = undefined;
    try h.pixels(&pixels);
    // focused: the dock's own surface
    try std.testing.expectEqual(rgb(h.desktop.palette.gutter), pixelAt(&pixels, 600, x, y));
    // the buffer takes the focus: the dock stays open and is dimmed by `pane_dim`
    h.driver.key(.right, .{ .alt = true });
    h.step();
    try h.pixels(&pixels);
    try expectDimmed(&h.desktop.palette, h.desktop.palette.gutter, 30, pixelAt(&pixels, 600, x, y));
}

test "a dock in the light theme is drawn in the light palette (headless)" {
    var app: App = undefined;
    try app.init("t", "abc");
    defer app.deinit();
    app.rt.settings.theme = "light";
    var h: Rig = undefined;
    try h.init(&app, 600, 300);
    defer h.deinit();
    h.step();
    h.driver.key(.n1, .{ .alt = true });
    h.step();
    var pixels: [600 * 300 * 4]u8 = undefined;
    try h.pixels(&pixels);
    try expectNoDarkOnlyColour(&pixels, 600, theme.derive(theme.light_theme), "the docks in the light theme");
}

test "a theme file's palette draws the docks too (headless)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var app: App = undefined;
    try app.init("t", "abc");
    defer app.deinit();
    try themeFixture(&app, &tmp, &.{.{ "night", ".{ .background = \"#304050\" }" }});
    app.rt.settings.theme = "night";
    var h: Rig = undefined;
    try h.init(&app, 600, 300);
    defer h.deinit();
    h.step();
    try std.testing.expectEqualStrings("night", h.desktop.theme_name);
    h.driver.key(.n1, .{ .alt = true });
    h.step();
    var pixels: [600 * 300 * 4]u8 = undefined;
    try h.pixels(&pixels);
    try expectNoDarkOnlyColour(&pixels, 600, h.desktop.palette, "the docks in a theme file");
}

test "a dock open in a window smaller than its minimum draws without a panic (headless)" {
    var app: App = undefined;
    try app.init("t", "abc");
    defer app.deinit();
    var h: Rig = undefined;
    try h.init(&app, 120, 90);
    defer h.deinit();
    h.step();
    h.driver.key(.n1, .{ .alt = true });
    h.step();
    h.driver.key(.n2, .{ .alt = true });
    h.step();
    h.driver.key(.n3, .{ .alt = true });
    h.step();
    var pixels: [120 * 90 * 4]u8 = undefined;
    try h.pixels(&pixels);
    // the docks are all open, clamped by the room; drawing them neither panics nor loses the buffer's focus
    try std.testing.expectEqual(@as(?keymap.panes.Dock, .bottom), app.ui.dockFocused());
    try std.testing.expect(dockLeaf(&h, .left) != null);
}

// the terminal panes' parts and their tests (`docs/design-terminal.md`)
test {
    _ = @import("terminals.zig");
    _ = @import("terminals_test.zig");
    _ = @import("term_keys.zig");
    _ = @import("term_keys_test.zig");
    _ = @import("term_mouse.zig");
    _ = @import("term_mouse_test.zig");
    _ = @import("term_select.zig");
    _ = @import("term_select_test.zig");
}

// ---- terminal panes (`docs/design-terminal.md`), through the real loop, with a stand-in program and the real emulator ----

const FakeShell = struct {
    const gpa = std.testing.allocator;

    in: std.ArrayList(u8) = .empty,
    out: std.ArrayList(u8) = .empty,
    closed: bool = false,
    destroyed: bool = false,
    fail: bool = false,
    /// A program other than the shell is in the foreground.
    running: bool = false,
    cols: u16 = 0,
    rows: u16 = 0,

    fn deinit(f: *FakeShell) void {
        f.in.deinit(gpa);
        f.out.deinit(gpa);
    }
    fn spawn(f: *FakeShell) terminals.Spawn {
        return .{ .ctx = f, .open = open };
    }
    fn of(ctx: *anyopaque) *FakeShell {
        return @ptrCast(@alignCast(ctx));
    }
    fn open(ctx: *anyopaque, a: std.mem.Allocator, io: std.Io, cols: u16, rows: u16) anyerror!terminals.Parts {
        const f = of(ctx);
        if (f.fail) return error.TerminalUnavailable;
        f.cols = cols;
        f.rows = rows;
        const emu = try term.createTerm(a, io, .{ .cols = cols, .rows = rows });
        return .{ .pty = .{ .ctx = f, .vtable = &table }, .term = emu };
    }
    fn destroy(ctx: *anyopaque) void {
        of(ctx).destroyed = true;
    }
    fn read(ctx: *anyopaque, buf: []u8) term.pty.ReadError!usize {
        const f = of(ctx);
        if (f.out.items.len == 0) return if (f.closed) error.Closed else 0;
        const n = @min(buf.len, f.out.items.len);
        @memcpy(buf[0..n], f.out.items[0..n]);
        f.out.replaceRange(gpa, 0, n, &.{}) catch unreachable;
        return n;
    }
    fn write(ctx: *anyopaque, bytes: []const u8) anyerror!usize {
        try of(ctx).in.appendSlice(gpa, bytes);
        return bytes.len;
    }
    fn resize(ctx: *anyopaque, cols: u16, rows: u16) anyerror!void {
        of(ctx).cols = cols;
        of(ctx).rows = rows;
    }
    fn fd(_: *anyopaque) ?i32 {
        return null;
    }
    fn exit(ctx: *anyopaque) ?term.pty.Exit {
        return if (of(ctx).closed) .{ .code = 0 } else null;
    }
    fn kill(_: *anyopaque) void {}
    fn busy(ctx: *anyopaque) bool {
        return of(ctx).running;
    }
    const table: term.pty.VTable = .{ .destroy = destroy, .read = read, .write = write, .resize = resize, .fd = fd, .exit = exit, .kill = kill, .busy = busy };
};

const TermRig = struct {
    app: App,
    shell: FakeShell,
    h: Rig,

    fn init(t: *TermRig) !void {
        if (!term.available) return error.SkipZigTest;
        try t.app.init("t", "text");
        errdefer t.app.deinit();
        t.shell = .{};
        try t.h.init(&t.app, 640, 480);
        t.h.desktop.spawn = t.shell.spawn();
        t.h.step();
        t.h.step();
    }
    fn deinit(t: *TermRig) void {
        t.h.deinit();
        t.shell.deinit();
        t.app.deinit();
    }
    fn press(t: *TermRig, k: gris.Key, mods: gris.Mods) void {
        t.h.driver.key(k, mods);
        t.h.step();
    }
    fn typed(t: *TermRig, s: []const u8) void {
        t.h.driver.text(s);
        t.h.step();
    }
    /// Alt+K, then the letters.
    fn chord(t: *TermRig, letters: []const u8) void {
        t.press(.k, .{ .alt = true });
        for (letters) |c| t.press(std.meta.stringToEnum(gris.Key, &.{c}).?, .{});
    }
    fn open(t: *TermRig) !void {
        t.chord("wt");
        t.h.step();
        try std.testing.expectEqual(@as(usize, 1), t.h.desktop.terms.count());
        try std.testing.expect(t.focused() != null);
        t.shell.in.clearRetainingCapacity();
    }
    fn focused(t: *TermRig) ?terminals.Id {
        return t.h.desktop.tiles.?.focusedTerm();
    }
    fn rect(t: *TermRig) gris.Rect {
        const tl = &t.h.desktop.tiles.?;
        const l = tl.layout();
        for (l.leafList()) |leaf| if (tl.termOf(leaf.pane) != null) return leaf.rect;
        unreachable;
    }
    /// What the program was sent since the last call.
    fn sent(t: *TermRig, want: []const u8) !void {
        try std.testing.expectEqualStrings(want, t.shell.in.items);
        t.shell.in.clearRetainingCapacity();
    }
};

test "terminal: Alt+K w t opens one below the file, and typing goes to the program, not the file" {
    var t: TermRig = undefined;
    try t.init();
    defer t.deinit();
    try t.open();
    const views = try t.app.rt.views(std.testing.allocator);
    defer std.testing.allocator.free(views);
    try std.testing.expectEqual(@as(usize, 1), views.len);
    try std.testing.expect(t.rect().y > 100);
    // the pty is the pane's size, not the window's
    try std.testing.expect(t.shell.cols > 20 and t.shell.rows > 2 and t.shell.rows < 20);

    t.typed("ls");
    try t.sent("ls");
    t.press(.enter, .{});
    try t.sent("\r");
    t.press(.s, .{ .ctrl = true });
    try t.sent("\x13");
    t.press(.q, .{ .ctrl = true });
    try t.sent("\x11");
    try std.testing.expect(t.app.ui.running);
    t.press(.escape, .{});
    try t.sent("\x1b");
    t.h.driver.key(.b, .{ .alt = true });
    t.h.driver.text("b"); // a platform may report the letter too: it is sent once
    t.h.step();
    try t.sent("\x1bb");
    try t.app.expectText("text");
}

test "terminal: the wheel reaches a program that asks for mouse reporting" {
    var t: TermRig = undefined;
    try t.init();
    defer t.deinit();
    try t.open();

    // The TUI's exact combined mode sequence: alternate screen, button/any motion, focus and SGR reporting.
    try t.shell.out.appendSlice(std.testing.allocator, "\x1b[?1049h\x1b[?1002;1003;1004;1006h");
    t.h.step();
    t.h.step();
    const session = t.h.desktop.terms.list.items[0];
    try std.testing.expect(session.term.modes().alt_screen);
    try std.testing.expect(session.term.modes().mouse_events != .none);
    try std.testing.expect(session.term.modes().mouse_format == .sgr);

    const r = t.rect();
    const m = metrics(t.h.font());
    const x = r.x + term_view.inset + m.cell_width * 2.5;
    const y = r.y + term_view.inset + m.line_height * 1.5;
    t.h.driver.moveTo(x, y);
    t.h.step();
    const cx = t.h.driver.cx();
    Desktop.input(&t.h.desktop, cx, .{ .scroll = .{ .x = 0, .y = 1, .mods = .{} } });
    try t.sent("\x1b[<64;3;2M");
    Desktop.input(&t.h.desktop, cx, .{ .scroll = .{ .x = 0, .y = -1, .mods = .{} } });
    try t.sent("\x1b[<65;3;2M");
    Desktop.input(&t.h.desktop, cx, .{ .scroll = .{ .x = 1, .y = 0, .mods = .{} } });
    try t.sent("\x1b[<66;3;2M");
    Desktop.input(&t.h.desktop, cx, .{ .scroll = .{ .x = -1, .y = 0, .mods = .{} } });
    try t.sent("\x1b[<67;3;2M");
}

test "terminal: the wheel still scrolls history without mouse reporting" {
    var t: TermRig = undefined;
    try t.init();
    defer t.deinit();
    try t.open();

    var line: [32]u8 = undefined;
    for (0..60) |i| {
        const text = try std.fmt.bufPrint(&line, "\r\nline{d:0>2}", .{i});
        try t.shell.out.appendSlice(std.testing.allocator, text);
    }
    t.h.step();
    t.h.step();
    const session = t.h.desktop.terms.list.items[0];
    const before = session.term.viewTop();
    try std.testing.expect(before > 10);

    const r = t.rect();
    const m = metrics(t.h.font());
    t.h.driver.moveTo(r.x + term_view.inset + m.cell_width * 2.5, r.y + term_view.inset + m.line_height * 1.5);
    t.h.step();
    const cx = t.h.driver.cx();
    Desktop.input(&t.h.desktop, cx, .{ .scroll = .{ .x = 0, .y = 1, .mods = .{} } });
    try std.testing.expect(session.term.viewTop() < before);
    try t.sent("");
}

test "terminal: Alt+arrows leave it and come back" {
    var t: TermRig = undefined;
    try t.init();
    defer t.deinit();
    try t.open();
    t.press(.up, .{ .alt = true });
    try std.testing.expect(t.focused() == null);
    t.typed("A");
    try t.sent("");
    try t.app.expectText("Atext");
    t.press(.down, .{ .alt = true });
    try std.testing.expect(t.focused() != null);
    t.typed("B");
    try t.sent("B");
}

test "terminal: locked, every key is the program's until Ctrl+Shift+Delete, which is never sent; the dot shows only then" {
    var t: TermRig = undefined;
    try t.init();
    defer t.deinit();
    try t.open();
    const dot = term_view.lockDot(t.rect());
    const x = dot.x + dot.w / 2;
    const y = dot.y + dot.h / 2;
    const warn = rgb(t.h.desktop.palette.warn);
    var pixels: [640 * 480 * 4]u8 = undefined;
    try t.h.pixels(&pixels);
    try std.testing.expect(!std.mem.eql(u8, &warn, &pixelAt(&pixels, 640, x, y)));

    t.chord("wi");
    t.h.step();
    try t.h.pixels(&pixels);
    try std.testing.expectEqualSlices(u8, &warn, &pixelAt(&pixels, 640, x, y));

    t.press(.k, .{ .alt = true });
    try t.sent("\x1bk");
    try std.testing.expect(!t.app.ui.chord.active());
    t.press(.up, .{ .alt = true });
    try t.sent("\x1b[1;3A");
    try std.testing.expect(t.focused() != null);

    t.press(.delete, .{ .ctrl = true, .shift = true });
    try t.sent("");
    t.h.step();
    try t.h.pixels(&pixels);
    try std.testing.expect(!std.mem.eql(u8, &warn, &pixelAt(&pixels, 640, x, y)));
    t.press(.up, .{ .alt = true });
    try std.testing.expect(t.focused() == null);
}

test "terminal: Ctrl+Shift+V and the leader's paste give the clipboard to the program" {
    var t: TermRig = undefined;
    try t.init();
    defer t.deinit();
    try t.open();
    _ = t.app.ui.clipboard.set("one\ntwo");
    t.press(.v, .{ .ctrl = true, .shift = true });
    try t.sent("one\rtwo");
    t.chord("ev");
    t.h.step();
    try t.sent("one\rtwo");
    try t.app.expectText("text");
}

test "terminal: what the program writes is drawn in its cells" {
    var t: TermRig = undefined;
    try t.init();
    defer t.deinit();
    try t.open();
    try t.shell.out.appendSlice(std.testing.allocator, "\x1b[2J\x1b[H\x1b[48;2;200;10;20m      \x1b[0m");
    t.h.step();
    t.h.step();
    var pixels: [640 * 480 * 4]u8 = undefined;
    try t.h.pixels(&pixels);
    const r = t.rect();
    const m = metrics(t.h.font());
    var found = false;
    var y = r.y;
    while (y < r.y + m.line_height * 2) : (y += 1) {
        var x = r.x;
        while (x < r.x + m.cell_width * 4) : (x += 1) {
            if (std.mem.eql(u8, &.{ 200, 10, 20 }, &pixelAt(&pixels, 640, x, y))) found = true;
        }
    }
    try std.testing.expect(found);
}

test "terminal: box lines and blocks join from one row to the next, with no gap" {
    var t: TermRig = undefined;
    try t.init();
    defer t.deinit();
    try t.open();
    try t.shell.out.appendSlice(std.testing.allocator, "\x1b[2J\x1b[H\u{2502}\u{2588}\r\n\u{2502}\u{2588}");
    t.h.step();
    t.h.step();
    var pixels: [640 * 480 * 4]u8 = undefined;
    try t.h.pixels(&pixels);
    const r = t.rect();
    const m = metrics(t.h.font());
    const left = r.x + term_view.inset;
    const top = r.y + term_view.inset;
    const text = [3]u8{ theme.dark.text.r, theme.dark.text.g, theme.dark.text.b };
    var column = @round(left);
    while (column < left + m.cell_width and !std.mem.eql(u8, &text, &pixelAt(&pixels, 640, column, @round(top + m.line_height / 2)))) column += 1;
    var y = @ceil(top);
    while (y < @floor(top + 2 * m.line_height)) : (y += 1) {
        try std.testing.expectEqualSlices(u8, &text, pixelAt(&pixels, 640, column, y)[0..3]);
        try std.testing.expectEqualSlices(u8, &text, pixelAt(&pixels, 640, left + 1.5 * m.cell_width, y)[0..3]);
    }
}

test "terminal: closing it, or the shell ending, removes the pane and keeps the file" {
    var t: TermRig = undefined;
    try t.init();
    defer t.deinit();
    try t.open();
    t.chord("wc"); // `view.close` from a focused terminal is the terminal's
    t.h.step();
    try std.testing.expectEqual(@as(usize, 0), t.h.desktop.terms.count());
    try std.testing.expect(t.shell.destroyed);
    try t.app.expectText("text");

    t.shell.destroyed = false;
    try t.open();
    t.shell.closed = true;
    t.h.step();
    t.h.step();
    try std.testing.expectEqual(@as(usize, 0), t.h.desktop.terms.count());
    try std.testing.expectEqual(@as(usize, 1), t.h.desktop.tiles.?.state.tree.count());
    t.typed("Z");
    try t.app.expectText("Ztext");
}

test "terminal: the pointer focuses it and leaves it; a file the core shows takes the focus back" {
    var t: TermRig = undefined;
    try t.init();
    defer t.deinit();
    try t.open();
    const r = t.rect();
    t.h.driver.click(100, 100); // in the file pane, which is already the core's focused view
    try std.testing.expect(t.focused() == null);
    t.h.driver.click(r.x + 100, r.y + r.h / 2);
    try std.testing.expect(t.focused() != null);
    try t.app.rt.run(.{ .buffer = .new });
    t.h.step();
    try std.testing.expect(t.focused() == null);
}

test "terminal: a build or a shell that cannot give one says so and adds no pane" {
    var t: TermRig = undefined;
    try t.init();
    defer t.deinit();
    t.shell.fail = true;
    t.chord("wt");
    t.h.step();
    try std.testing.expectEqual(@as(usize, 0), t.h.desktop.terms.count());
    try std.testing.expectEqual(@as(usize, 1), t.h.desktop.tiles.?.state.tree.count());
    try std.testing.expect(std.mem.indexOf(u8, t.app.ui.message.items, "terminal") != null);
}

test "terminal: text that follows a key in the same turn is not lost" {
    var t: TermRig = undefined;
    try t.init();
    defer t.deinit();
    try t.open();
    t.h.driver.key(.enter, .{});
    t.h.driver.key(.x, .{}); // as a keyboard does it: the key, then its text
    t.h.driver.text("x");
    t.h.step();
    try t.sent("\rx");
}

test "terminal: the shell starts in the root the editor has now, not the one it had at the start" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var t: TermRig = undefined;
    try t.init();
    defer t.deinit();
    // what a changed root leaves behind: a path that was freed
    var shell: terminals.Shell = .{ .shell_path = "/bin/sh", .cwd = "/gone" };
    t.h.desktop.shell = &shell;
    t.h.desktop.spawn = shell.spawn();
    t.chord("wt");
    t.h.step();
    try std.testing.expectEqualStrings(t.app.rt.root, shell.cwd);
}

test "terminal: the text is set in from the pane's edge, and the program is told the cells that fit there" {
    var t: TermRig = undefined;
    try t.init();
    defer t.deinit();
    try t.open();
    try t.shell.out.appendSlice(std.testing.allocator, "\x1b[2J\x1b[H\x1b[48;2;200;10;20m    \x1b[0m");
    t.h.step();
    t.h.step();
    var pixels: [640 * 480 * 4]u8 = undefined;
    try t.h.pixels(&pixels);
    const r = t.rect();
    const m = metrics(t.h.font());
    const red = [3]u8{ 200, 10, 20 };
    const y = r.y + term_view.inset + m.line_height / 2;
    try std.testing.expect(!std.mem.eql(u8, &red, &pixelAt(&pixels, 640, r.x + 2, y)));
    try std.testing.expectEqualSlices(u8, &red, &pixelAt(&pixels, 640, r.x + term_view.inset + 1, y));
    try std.testing.expect(@as(f32, @floatFromInt(t.shell.cols)) * m.cell_width <= r.w - 2 * term_view.inset);
}

test "terminal: Ctrl+Shift+Delete toggles the lock, and is never sent" {
    var t: TermRig = undefined;
    try t.init();
    defer t.deinit();
    try t.open();
    const session = t.h.desktop.terms.list.items[0];
    t.press(.delete, .{ .ctrl = true, .shift = true });
    try std.testing.expect(session.locked);
    try t.sent("");
    t.press(.k, .{ .alt = true }); // locked: even the leader is the program's
    try t.sent("\x1bk");
    t.press(.delete, .{ .ctrl = true, .shift = true });
    try std.testing.expect(!session.locked);
    try t.sent("");
}

// ---- the controls at a pane's top right corner (`pane_bar.zig`), through the real loop ----

const Bar = struct {
    fn grab(h: *Rig) f32 {
        return @floatFromInt(h.desktop.rt.settings.pane_grab);
    }
    fn leaf(h: *Rig, index: usize) gris.Rect {
        return h.desktop.tiles.?.layout().leafList()[index].rect;
    }
    /// The pointer comes near the pane's top, then onto the control and clicks.
    fn click(h: *Rig, pane: gris.Rect, which: pane_bar.Button) void {
        const b = pane_bar.button(pane, grab(h), which);
        h.driver.moveTo(pane.x + pane.w / 2, pane.y + 4);
        h.step();
        h.driver.click(b.x + b.w / 2, b.y + b.h / 2);
        h.step();
    }
    fn views(app: *App) !usize {
        const v = try app.rt.views(std.testing.allocator);
        defer std.testing.allocator.free(v);
        return v.len;
    }
    /// Whether anything but the strip's fill is drawn inside a control.
    fn marked(pixels: []const u8, width: usize, b: gris.Rect, fill: [3]u8) bool {
        var y = b.y + 2;
        while (y < b.y + b.h - 2) : (y += 1) {
            var x = b.x + 2;
            while (x < b.x + b.w - 2) : (x += 1) if (!std.mem.eql(u8, &fill, &pixelAt(pixels, width, x, y))) return true;
        }
        return false;
    }
};

test "pane controls: shown at the top right when the pointer is near the top, each with its mark; the cross fades on the last file pane" {
    var app: App = undefined;
    try app.init("t", "abc\ndef");
    defer app.deinit();
    var h: Rig = undefined;
    try h.init(&app, 500, 300);
    defer h.deinit();
    app.rt.settings.pane_grab = 4; // smaller than a target: the controls keep their least size
    h.step();
    const pane = panesBody(.{ .w = 500, .h = 300 }, metrics(h.driver.cx().fonts().sans).line_height);
    try std.testing.expect(pane_bar.button(pane, 4, .close).h >= pane_bar.min_height);
    const fill = rgb(theme.dark.grab);
    var pixels: [500 * 300 * 4]u8 = undefined;
    h.driver.moveTo(pane.x + pane.w / 2, pane.y + pane.h / 2);
    h.step();
    try h.pixels(&pixels);
    const close = pane_bar.button(pane, 4, .close);
    try std.testing.expect(!std.mem.eql(u8, &fill, &pixelAt(&pixels, 500, close.x + 2, close.y + close.h / 2)));
    h.driver.moveTo(pane.x + pane.w / 2, pane.y + 4);
    h.step();
    try h.pixels(&pixels);
    for ([_]pane_bar.Button{ .drag, .split_down, .split_right, .close }) |which|
        try std.testing.expect(Bar.marked(&pixels, 500, pane_bar.button(pane, 4, which), fill));
    const faded = pixelAt(&pixels, 500, close.x + close.w / 2, close.y + close.h / 2);
    try app.ui.paneAction(std.testing.allocator, &app.rt, .{ .split = .right });
    h.step();
    const right = Bar.leaf(&h, 1);
    h.driver.moveTo(right.x + right.w / 2, right.y + 4);
    h.step();
    try h.pixels(&pixels);
    const live = pane_bar.button(right, 4, .close);
    try std.testing.expect(!std.mem.eql(u8, &faded, &pixelAt(&pixels, 500, live.x + live.w / 2, live.y + live.h / 2)));
}

test "pane controls: split and close act on the pane they belong to, and a click on them moves no caret" {
    var app: App = undefined;
    try app.init("t", "abc\ndef");
    defer app.deinit();
    var h: Rig = undefined;
    try h.init(&app, 700, 500);
    defer h.deinit();
    h.step();
    // with one pane: its close does nothing, its split works
    const whole = panesBody(.{ .w = 700, .h = 500 }, metrics(h.driver.cx().fonts().sans).line_height);
    const column = try caretColumn(&app);
    Bar.click(&h, whole, .close);
    try std.testing.expectEqual(@as(usize, 1), try Bar.views(&app));
    try std.testing.expectEqual(column, try caretColumn(&app)); // not a click in the text
    Bar.click(&h, whole, .split_right);
    try std.testing.expectEqual(@as(usize, 2), try Bar.views(&app));
    try std.testing.expect(Bar.leaf(&h, 1).x > Bar.leaf(&h, 0).x);
    // the left pane, not the focused one, is split downwards
    const left_view = h.desktop.tiles.?.viewOf(h.desktop.tiles.?.layout().leafList()[0].pane).?;
    try std.testing.expect(app.rt.focusedView() != left_view);
    const left = Bar.leaf(&h, 0);
    Bar.click(&h, left, .split_down);
    try std.testing.expectEqual(@as(usize, 3), try Bar.views(&app));
    const t = &h.desktop.tiles.?;
    const under = t.layout().rectOf(t.paneOf(app.rt.focusedView()).?).?;
    try std.testing.expectEqual(left.x, under.x);
    try std.testing.expect(under.y > left.y);
    // and closed again by its own cross
    Bar.click(&h, under, .close);
    try std.testing.expectEqual(@as(usize, 2), try Bar.views(&app));
    try std.testing.expect(t.paneOf(left_view) != null);
}

test "terminal: the pane controls split it, close it and drag it" {
    var t: TermRig = undefined;
    try t.init();
    defer t.deinit();
    try t.open();
    Bar.click(&t.h, t.rect(), .split_right);
    try std.testing.expectEqual(@as(usize, 2), t.h.desktop.terms.count());
    try std.testing.expectEqual(@as(usize, 1), try Bar.views(&t.app));
    // the new one has the focus; close it by its cross
    const tl = &t.h.desktop.tiles.?;
    const second = tl.layout().rectOf(tl.paneOfTerm(t.focused().?).?).?;
    Bar.click(&t.h, second, .close);
    t.h.step();
    try std.testing.expectEqual(@as(usize, 1), t.h.desktop.terms.count());
    try t.sent("");

    // dragged by its dots onto the file pane's middle: they trade places
    const below = t.rect();
    try std.testing.expect(below.y > 100);
    const handle = pane_bar.button(below, Bar.grab(&t.h), .drag);
    t.h.driver.moveTo(below.x + below.w / 2, below.y + 4);
    t.h.step();
    t.h.driver.moveTo(handle.x + handle.w / 2, handle.y + handle.h / 2);
    t.h.driver.press();
    t.h.step();
    try std.testing.expect(t.h.desktop.grab != null);
    t.h.driver.moveTo(below.x + below.w / 2, 100);
    t.h.step();
    t.h.driver.release();
    t.h.step();
    try std.testing.expect(t.rect().y < below.y);
    try std.testing.expect(t.focused() != null);
}

test "terminal: the lock's dot moves beside the controls while they show" {
    var t: TermRig = undefined;
    try t.init();
    defer t.deinit();
    try t.open();
    t.press(.delete, .{ .ctrl = true, .shift = true });
    const r = t.rect();
    const beside = pane_bar.dotBeside(r, Bar.grab(&t.h));
    const warn = rgb(t.h.desktop.palette.warn);
    var pixels: [640 * 480 * 4]u8 = undefined;
    t.h.driver.moveTo(r.x + r.w / 2, r.y + 4);
    t.h.step();
    try t.h.pixels(&pixels);
    try std.testing.expectEqualSlices(u8, &warn, &pixelAt(&pixels, 640, beside.x + beside.w / 2, beside.y + beside.h / 2));
}

test "pane controls: the pointer is a hand over a button and the move cursor over the handle" {
    var app: App = undefined;
    try app.init("t", "abc\ndef");
    defer app.deinit();
    var h: Rig = undefined;
    try h.init(&app, 500, 300);
    defer h.deinit();
    h.step();
    try app.ui.paneAction(std.testing.allocator, &app.rt, .{ .split = .right });
    h.step();
    const pane = Bar.leaf(&h, 0);
    const cx = h.driver.cx();
    for ([_]struct { b: pane_bar.Button, want: gris.Cursor }{ .{ .b = .drag, .want = .move }, .{ .b = .split_down, .want = .pointer }, .{ .b = .close, .want = .pointer } }) |row| {
        const b = pane_bar.button(pane, Bar.grab(&h), row.b);
        h.driver.moveTo(b.x + b.w / 2, b.y + b.h / 2);
        h.step();
        h.desktop.pointerShape(cx);
        try std.testing.expectEqual(row.want, cx.cursor);
    }
}

test "terminal: a shell that ends while its pane is being dragged leaves the layout alone" {
    var t: TermRig = undefined;
    try t.init();
    defer t.deinit();
    try t.open();
    const below = t.rect();
    const handle = pane_bar.button(below, Bar.grab(&t.h), .drag);
    t.h.driver.moveTo(below.x + below.w / 2, below.y + 4);
    t.h.step();
    t.h.driver.moveTo(handle.x + handle.w / 2, handle.y + handle.h / 2);
    t.h.driver.press();
    t.h.step();
    try std.testing.expect(t.h.desktop.grab != null);
    t.shell.closed = true;
    t.h.step();
    t.h.step();
    try std.testing.expect(t.h.desktop.grab == null); // nothing is being dragged any more
    t.h.driver.moveTo(5, 100); // where a drop would split the file pane
    t.h.driver.release();
    t.h.step();
    const tl = &t.h.desktop.tiles.?;
    try std.testing.expectEqual(@as(usize, 1), tl.state.tree.count());
    try std.testing.expect(tl.paneOf(t.app.rt.focusedView()) != null);
}

test "Ctrl+Shift+Delete does nothing in a file pane; Ctrl+Delete still deletes a word" {
    var app: App = undefined;
    try app.init("t", "one two");
    defer app.deinit();
    try app.key(.delete, 0, .{ .ctrl = true, .shift = true });
    try app.expectText("one two");
    try app.key(.delete, 0, .{ .ctrl = true });
    try app.expectText(" two");
}

test "terminal: closing one that runs a program takes a second ask, by the cross or the chord" {
    var t: TermRig = undefined;
    try t.init();
    defer t.deinit();
    try t.open();
    t.shell.running = true;

    t.chord("wc");
    t.h.step();
    try std.testing.expectEqual(@as(usize, 1), t.h.desktop.terms.count());
    try std.testing.expect(!t.shell.destroyed);
    try std.testing.expect(std.mem.indexOf(u8, t.app.ui.message.items, "close again") != null);
    t.chord("wc");
    t.h.step();
    try std.testing.expectEqual(@as(usize, 0), t.h.desktop.terms.count());

    t.shell.destroyed = false;
    try t.open();
    Bar.click(&t.h, t.rect(), .close);
    try std.testing.expectEqual(@as(usize, 1), t.h.desktop.terms.count());
    Bar.click(&t.h, t.rect(), .close);
    t.h.step();
    try std.testing.expectEqual(@as(usize, 0), t.h.desktop.terms.count());
}

test "terminal: typing into it takes the first ask back" {
    var t: TermRig = undefined;
    try t.init();
    defer t.deinit();
    try t.open();
    t.shell.running = true;
    t.chord("wc");
    t.h.step();
    t.typed("y");
    t.chord("wc");
    t.h.step();
    try std.testing.expectEqual(@as(usize, 1), t.h.desktop.terms.count());
}

test "terminal: leaving the pane takes the first ask back" {
    var t: TermRig = undefined;
    try t.init();
    defer t.deinit();
    try t.open();
    t.shell.running = true;
    t.chord("wc");
    t.h.step();
    t.press(.up, .{ .alt = true });
    t.press(.down, .{ .alt = true });
    t.chord("wc");
    t.h.step();
    try std.testing.expectEqual(@as(usize, 1), t.h.desktop.terms.count());
}

// ---- selecting and copying in a terminal (`term_select.zig`), through the real loop ----

const Sel = struct {
    t: TermRig,

    fn init(sel: *Sel, output: []const u8) !void {
        try sel.t.init();
        errdefer sel.t.deinit();
        try sel.t.open();
        try sel.t.shell.out.appendSlice(std.testing.allocator, "\x1b[2J\x1b[3J\x1b[H");
        try sel.t.shell.out.appendSlice(std.testing.allocator, output);
        sel.t.h.step();
        sel.t.h.step();
    }
    fn deinit(sel: *Sel) void {
        sel.t.deinit();
    }
    /// The middle of the cell in column `col` of the view's row `row`.
    fn cell(sel: *Sel, col: usize, row: usize) gris.Point {
        const r = sel.t.rect();
        const m = metrics(sel.t.h.font());
        return .{
            .x = r.x + term_view.inset + (@as(f32, @floatFromInt(col)) + 0.5) * m.cell_width,
            .y = r.y + term_view.inset + (@as(f32, @floatFromInt(row)) + 0.5) * m.line_height,
        };
    }
    fn press(sel: *Sel, p: gris.Point) void {
        sel.t.h.driver.moveTo(p.x, p.y);
        sel.t.h.step();
        sel.t.h.driver.press();
        sel.t.h.step();
    }
    fn release(sel: *Sel) void {
        sel.t.h.driver.release();
        sel.t.h.step();
    }
    fn drag(sel: *Sel, from: gris.Point, to: gris.Point) void {
        sel.press(from);
        sel.t.h.driver.moveTo(to.x, to.y);
        sel.t.h.step();
        sel.release();
    }
    fn click(sel: *Sel, p: gris.Point) void {
        sel.press(p);
        sel.release();
    }
    fn copied(sel: *Sel, want: []const u8) !void {
        _ = sel.t.app.ui.clipboard.set("nothing yet");
        sel.t.press(.c, .{ .ctrl = true, .shift = true });
        sel.t.h.step();
        const got = sel.t.app.ui.clipboard.get(std.testing.allocator).?;
        defer std.testing.allocator.free(got);
        try std.testing.expectEqualStrings(want, got);
        try sel.t.sent(""); // nothing reaches the program
    }
};

test "terminal: a drag selects, shows it, and Ctrl+Shift+C copies it" {
    var s: Sel = undefined;
    try s.init("hello world\r\nsecond line\r\n");
    defer s.deinit();
    // a pixel inside a blank cell between the words, away from any glyph
    const gap = s.cell(5, 0);
    var pixels: [640 * 480 * 4]u8 = undefined;
    const mark = rgb(s.t.h.desktop.palette.selection);
    try s.t.h.pixels(&pixels);
    try std.testing.expect(!std.mem.eql(u8, &mark, &pixelAt(&pixels, 640, gap.x, gap.y)));
    s.drag(s.cell(0, 0), s.cell(10, 0));
    try s.t.h.pixels(&pixels);
    try std.testing.expectEqualSlices(u8, &mark, &pixelAt(&pixels, 640, gap.x, gap.y));
    try s.copied("hello world");
    try std.testing.expect(std.mem.indexOf(u8, s.t.app.ui.message.items, "copied") != null);
    s.drag(s.cell(6, 0), s.cell(5, 1));
    try s.copied("world\nsecond");
    // the leader's copy does the same, and the file keeps its text
    _ = s.t.app.ui.clipboard.set("nothing yet");
    s.t.chord("ec");
    s.t.h.step();
    const got = s.t.app.ui.clipboard.get(std.testing.allocator).?;
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings("world\nsecond", got);
    try s.t.app.expectText("text");
}

test "terminal: a double click selects a word, a third the line, and a late click starts over" {
    var s: Sel = undefined;
    try s.init("cat src/main.zig now\r\n");
    defer s.deinit();
    s.click(s.cell(7, 0));
    s.click(s.cell(7, 0));
    try s.copied("src/main.zig");
    s.click(s.cell(7, 0));
    try s.copied("cat src/main.zig now");
    // a click far later in the same spot starts over, and a plain click selects nothing
    testing_sleep(keymap.Mouse.multi_click_ms + 50);
    s.click(s.cell(0, 0));
    try std.testing.expect(s.t.h.desktop.terms.list.items[0].selection.?.range(s.t.h.desktop.terms.list.items[0].term) == null);
}

fn testing_sleep(ms: i64) void {
    std.testing.io.sleep(.fromMilliseconds(ms), .awake) catch {};
}

test "terminal: copy with nothing selected says so; typing drops the selection" {
    var s: Sel = undefined;
    try s.init("hello\r\n");
    defer s.deinit();
    _ = s.t.app.ui.clipboard.set("kept");
    s.t.press(.c, .{ .ctrl = true, .shift = true });
    s.t.h.step();
    try std.testing.expect(std.mem.indexOf(u8, s.t.app.ui.message.items, "nothing") != null);
    s.drag(s.cell(0, 0), s.cell(4, 0));
    s.t.typed("a");
    try s.t.sent("a");
    s.t.press(.c, .{ .ctrl = true, .shift = true });
    s.t.h.step();
    const got = s.t.app.ui.clipboard.get(std.testing.allocator).?;
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings("kept", got);
    // Ctrl+C is still the program's
    s.t.press(.c, .{ .ctrl = true });
    try s.t.sent("\x03");
}

test "terminal: dragging above the top edge scrolls into the history and selects it" {
    var s: Sel = undefined;
    try s.init("");
    defer s.deinit();
    var line: [32]u8 = undefined;
    for (0..60) |i| {
        const l = try std.fmt.bufPrint(&line, "\r\nline{d:0>2}", .{i});
        try s.t.shell.out.appendSlice(std.testing.allocator, l);
    }
    s.t.h.step();
    s.t.h.step();
    const session = s.t.h.desktop.terms.list.items[0];
    const top = session.term.viewTop();
    try std.testing.expect(top > 10);
    s.press(s.cell(5, 2));
    const r = s.t.rect();
    s.t.h.driver.moveTo(r.x + term_view.inset + 1, r.y - 20);
    for (0..40) |_| s.t.h.step();
    s.release();
    try std.testing.expect(session.term.viewTop() < top);
    const range = session.selection.?.range(session.term).?;
    try std.testing.expect(range.first.row < top);
    // let go: it scrolls no more
    const still = session.term.viewTop();
    for (0..5) |_| s.t.h.step();
    try std.testing.expectEqual(still, session.term.viewTop());
}

test "terminal: a selected wide character is shown whole" {
    var s: Sel = undefined;
    try s.init("\xe6\xbc\xa2\xe5\xad\x97 x\r\n");
    defer s.deinit();
    s.click(s.cell(0, 0));
    s.click(s.cell(0, 0)); // the word: both wide characters
    var pixels: [640 * 480 * 4]u8 = undefined;
    try s.t.h.pixels(&pixels);
    const mark = rgb(s.t.h.desktop.palette.selection);
    const m = metrics(s.t.h.font());
    // the right half of the last character, at the top of its cell where no glyph reaches
    const p = s.cell(3, 0);
    try std.testing.expectEqualSlices(u8, &mark, &pixelAt(&pixels, 640, p.x + m.cell_width * 0.4, p.y - m.line_height / 2 + 1));
}

test "terminal: Alt+W m shows the drag's preview and Enter moves the pane" {
    var t: TermRig = undefined;
    try t.init();
    defer t.deinit();
    try t.open();
    const below = t.rect();
    try std.testing.expect(below.y > 100);
    var pixels: [640 * 480 * 4]u8 = undefined;
    // blank spots of the file pane's upper and lower halves
    const x: f32 = 500;
    const y: f32 = below.y - 60;
    const high: f32 = 60;
    try t.h.pixels(&pixels);
    const plain = pixelAt(&pixels, 640, x, y);
    const untouched = pixelAt(&pixels, 640, x, high);
    t.press(.w, .{ .alt = true });
    t.press(.m, .{});
    try std.testing.expect(t.app.ui.paneModal());
    t.press(.up, .{});
    t.h.step();
    try t.h.pixels(&pixels);
    // the nearest place above is the lower half of the file pane: that is tinted, as a drag would, and nothing else of the pane
    try std.testing.expect(!std.mem.eql(u8, &plain, &pixelAt(&pixels, 640, x, y)));
    try std.testing.expectEqualSlices(u8, &untouched, &pixelAt(&pixels, 640, x, high));
    try t.sent(""); // the mode's keys are not the program's
    t.press(.escape, .{});
    t.h.step();
    try t.h.pixels(&pixels);
    try std.testing.expectEqualSlices(u8, &plain, &pixelAt(&pixels, 640, x, y));
    try std.testing.expectEqual(below.y, t.rect().y);

    t.press(.w, .{ .alt = true });
    t.press(.m, .{});
    t.press(.up, .{}); // the nearest above: the lower half of the file pane
    t.press(.up, .{}); // its middle: trade
    t.press(.enter, .{});
    t.h.step();
    try std.testing.expect(!t.app.ui.paneModal());
    try std.testing.expect(t.rect().y < below.y);
    try std.testing.expect(t.focused() != null);
    try t.sent("");
    try t.app.expectText("text");
}
