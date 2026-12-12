//! How a terminal pane looks: its cells, its cursor and the lock's dot. Draws only; the sessions are `terminals.zig`'s.
const gris = @import("gris");
const term = @import("term");
const term_select = @import("term_select.zig");
const theme = @import("theme.zig");
const cell_art = @import("cell_art.zig");

/// The emulator's own types (the `term` module is the lower-layer root: the pty and the emulator together).
const emu = term.term;

/// Where the dot of a locked terminal is, in a pane at `pane`: a small square (drawn round) in the top right corner.
pub fn lockDot(pane: gris.Rect) gris.Rect {
    return .{ .x = pane.x + pane.w - 16, .y = pane.y + 8, .w = 8, .h = 8 };
}

/// The room between a pane's edge and its cells, clear of the border and the rounded corners.
pub const inset: f32 = 6;

/// How wide a bold glyph is shifted for a second pass: the canvas has no bold face, so a terminal's bold is the glyph drawn twice.
const bold_shift: f32 = 1.0;

/// Paints one terminal's screen into `pane` (already translated and clipped by the caller). The pane's background is the theme's, not the
/// emulator's; `focused` is whether this tile has the focus (the cursor hollow when it does not), `lock_dot` where the lock's dot goes (null
/// draws none: the pane is unlocked), `selection` what the mouse selected (null: nothing). The caller places it, because the pane's controls
/// take its corner.
pub fn draw(
    canvas: *gris.Canvas,
    font: *gris.Font,
    pal: *const theme.Palette,
    screen: emu.Term,
    pane: gris.Rect,
    focused: bool,
    lock_dot: ?gris.Rect,
    selection: ?term_select.Selection,
) void {
    const cw = font.cell_width;
    const lh = font.line_height;
    if (!(cw > 0) or !(lh > 0)) return;

    canvas.rect(pane, .{ .fill = pal.bg });
    const cols, const rows = gridSize(pane, cw, lh);
    const grid: gris.Rect = .{ .x = pane.x + inset, .y = pane.y + inset, .w = pane.w - 2 * inset, .h = pane.h - 2 * inset };
    const default_fg = screen.foreground();
    const baseline_off = (lh - (font.ascent + font.descent)) / 2 + font.ascent;
    const selected = if (selection) |s| s.range(screen) else null;
    const view_top = screen.viewTop();

    var y: u16 = 0;
    while (y < rows) : (y += 1) {
        var x: u16 = 0;
        while (x < cols) : (x += 1) {
            const cell = screen.cell(x, y) orelse continue;
            const r = cellRect(grid, cw, lh, x, y);
            if (cell.bg) |bg| canvas.rect(r, .{ .fill = rgb(bg) });
            // the mouse's selection, over the cell's own background and under the glyph (empty cells and wide tails too)
            // The right half of a wide character goes with its left one.
            if (selected) |sel| if (sel.contains(x, view_top + y) or (cell.skip and x > 0 and sel.contains(x - 1, view_top + y)))
                canvas.rect(r, .{ .fill = pal.selection });
            if (cell.skip) continue;

            const fg = if (same(cell.fg, default_fg)) pal.text else rgb(cell.fg);
            const baseline = r.y + baseline_off;
            if (!cell.hidden and cell.cp != 0 and !cell_art.draw(canvas, cell.cp, r.x, r.y, r.w, r.h, fg)) {
                canvas.glyphAt(font, cell.cp, r.x, baseline, fg);
                if (cell.bold) canvas.glyphAt(font, cell.cp, r.x + bold_shift, baseline, fg);
                for (cell.marks) |mark| canvas.glyphAt(font, mark, r.x, baseline, fg);
            }
            if (cell.underline) canvas.rect(.{ .x = r.x, .y = r.y + r.h - 2, .w = r.w, .h = 1 }, .{ .fill = fg });
        }
    }

    if (screen.cursor()) |cursor| {
        if (cursor.x < cols and cursor.y < rows) {
            const r = cellRect(grid, cw, lh, cursor.x, cursor.y);
            if (!focused) {
                // a pane without the focus shows where the cursor is, hollow, and nothing brighter
                canvas.rect(r, .{ .stroke = pal.dim, .stroke_width = 1 });
            } else switch (cursor.shape) {
                .bar => canvas.rect(.{ .x = r.x, .y = r.y, .w = 2, .h = r.h }, .{ .fill = pal.caret }),
                .underline => canvas.rect(.{ .x = r.x, .y = r.y + r.h - 2, .w = r.w, .h = 2 }, .{ .fill = pal.caret }),
                .hollow => canvas.rect(r, .{ .stroke = pal.caret, .stroke_width = 1 }),
                .block => {
                    canvas.rect(r, .{ .fill = pal.caret });
                    // the block covers the cell: its glyph is drawn again in the pane's colour
                    if (screen.cell(cursor.x, cursor.y)) |cell| {
                        if (!cell.hidden and !cell.skip and cell.cp != 0 and !cell_art.draw(canvas, cell.cp, r.x, r.y, r.w, r.h, pal.bg))
                            canvas.glyphAt(font, cell.cp, r.x, r.y + baseline_off, pal.bg);
                    }
                },
            }
        }
    }

    if (lock_dot) |dot| {
        canvas.fillCircle(.{ .x = dot.x + dot.w / 2, .y = dot.y + dot.h / 2 }, dot.w / 2, pal.warn);
    }
}

/// The columns and rows that fit a pane inside its inset: what is drawn and what the program is told.
pub fn gridSize(pane: gris.Rect, cw: f32, lh: f32) struct { u16, u16 } {
    return .{ cellsAcross(pane.w - 2 * inset, cw), cellsAcross(pane.h - 2 * inset, lh) };
}

/// How many cells of `cell` pixels fit across `px`; at least one when there is any room at all (a zero dimension stays zero).
fn cellsAcross(px: f32, cell: f32) u16 {
    if (!(px > 0) or !(cell > 0)) return 0;
    const n = @floor(px / cell);
    if (n < 1) return 1;
    if (n >= 65535) return 65535;
    return @intFromFloat(n);
}

fn cellRect(pane: gris.Rect, cw: f32, lh: f32, x: u16, y: u16) gris.Rect {
    return .{
        .x = pane.x + @as(f32, @floatFromInt(x)) * cw,
        .y = pane.y + @as(f32, @floatFromInt(y)) * lh,
        .w = cw,
        .h = lh,
    };
}

fn rgb(c: emu.Rgb) gris.Color {
    return .{ .r = c.r, .g = c.g, .b = c.b };
}

fn same(a: emu.Rgb, b: emu.Rgb) bool {
    return a.r == b.r and a.g == b.g and a.b == b.b;
}
