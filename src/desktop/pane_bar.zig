//! The controls at a pane's top right corner, shown while the pointer is near the pane's top: grab to drag, split down, split right, close.
//! Where they are is pure and here; `draw` paints them. For every pane of the window, file or terminal; docks have none.
const std = @import("std");
const gris = @import("gris");
const theme = @import("theme.zig");

pub const Button = enum { drag, split_down, split_right, close };

/// The smallest and largest the controls are, whatever the `pane_grab` setting says: smaller is not a target, bigger covers the text.
pub const min_height: f32 = 18;
pub const max_height: f32 = 40;
/// From the pane's top and right edges.
pub const margin: f32 = 3;
/// How much wider than high the grab handle is.
const drag_extra: f32 = 6;

/// The controls' height in a pane at `pane`: the `pane_grab` setting held between the bounds, less in a pane too narrow for four.
pub fn height(pane: gris.Rect, grab: f32) f32 {
    const wanted = std.math.clamp(grab, min_height, max_height);
    const room = (pane.w - 2 * margin - drag_extra) / 4;
    return @max(0, @min(wanted, room));
}

/// The whole strip, against the pane's top right corner.
pub fn rect(pane: gris.Rect, grab: f32) gris.Rect {
    const h = height(pane, grab);
    const w = 4 * h + drag_extra;
    return .{ .x = pane.x + pane.w - margin - w, .y = pane.y + margin, .w = w, .h = h };
}

/// One control's place in the strip, in the order drag, split down, split right, close.
pub fn button(pane: gris.Rect, grab: f32, which: Button) gris.Rect {
    const r = rect(pane, grab);
    const h = r.h;
    const x = switch (which) {
        .drag => r.x,
        .split_down => r.x + h + drag_extra,
        .split_right => r.x + 2 * h + drag_extra,
        .close => r.x + 3 * h + drag_extra,
    };
    return .{ .x = x, .y = r.y, .w = if (which == .drag) h + drag_extra else h, .h = h };
}

/// The control under a point; null beside the strip.
pub fn at(pane: gris.Rect, grab: f32, x: f32, y: f32) ?Button {
    for (std.enums.values(Button)) |which| if (button(pane, grab, which).contains(x, y)) return which;
    return null;
}

/// Whether the pointer is near enough the pane's top for the controls to show.
pub fn near(pane: gris.Rect, grab: f32, x: f32, y: f32) bool {
    return pane.contains(x, y) and y < pane.y + height(pane, grab) + 2 * margin + 4;
}

/// Where a locked pane's dot goes while the strip is shown: just left of it.
pub fn dotBeside(pane: gris.Rect, grab: f32) gris.Rect {
    const r = rect(pane, grab);
    return .{ .x = r.x - 14, .y = r.y + (r.h - 8) / 2, .w = 8, .h = 8 };
}

/// Paints the strip: a rounded fill of `pal.grab`, and in each place its mark in `pal.grab_dots`: three dots; a pane outline cut across
/// (split down); a pane outline cut down (split right); a cross. `can_close` false (the last file pane) paints the cross faded.
pub fn draw(canvas: *gris.Canvas, pal: *const theme.Palette, pane: gris.Rect, grab: f32, can_close: bool) void {
    const r = rect(pane, grab);
    if (!(r.w > 0) or !(r.h > 0)) return;
    canvas.rect(r, .{ .fill = pal.grab, .radius = r.h / 2 });

    const drag_rect = button(pane, grab, .drag);
    const c = drag_rect.center();
    const dot_radius = @max(1.1, drag_rect.h * 0.075);
    const dot_step = @max(3.5, drag_rect.h * 0.28);
    for ([_]f32{ -dot_step, 0, dot_step }) |dx|
        canvas.fillCircle(.{ .x = c.x + dx, .y = c.y }, dot_radius, pal.grab_dots);

    // a pane's outline, in a square control, cut across for a split down and down for a split right
    const down = markBox(button(pane, grab, .split_down));
    if (down.w > 0 and down.h > 0) {
        canvas.rect(down, .{ .stroke = pal.grab_dots, .stroke_width = 1.2 });
        canvas.line(.{ .x = down.x, .y = down.center().y }, .{ .x = down.right(), .y = down.center().y }, 1.2, pal.grab_dots);
    }
    const right = markBox(button(pane, grab, .split_right));
    if (right.w > 0 and right.h > 0) {
        canvas.rect(right, .{ .stroke = pal.grab_dots, .stroke_width = 1.2 });
        canvas.line(.{ .x = right.center().x, .y = right.y }, .{ .x = right.center().x, .y = right.bottom() }, 1.2, pal.grab_dots);
    }

    const cross = markBox(button(pane, grab, .close));
    if (cross.w > 0 and cross.h > 0) {
        var ink = pal.grab_dots;
        if (!can_close) ink.a = 96; // the last file pane: the cross is there but out of reach
        canvas.line(.{ .x = cross.x, .y = cross.y }, .{ .x = cross.right(), .y = cross.bottom() }, 1.4, ink);
        canvas.line(.{ .x = cross.x, .y = cross.bottom() }, .{ .x = cross.right(), .y = cross.y }, 1.4, ink);
    }
}

/// The room a mark gets inside its control: enough for the outline and its cut, clear of the rounded ends.
fn markBox(b: gris.Rect) gris.Rect {
    const inset = @max(3, b.h * 0.28);
    return .{ .x = b.x + inset, .y = b.y + inset, .w = @max(0, b.w - 2 * inset), .h = @max(0, b.h - 2 * inset) };
}
