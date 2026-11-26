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
    _ = canvas;
    _ = pal;
    _ = pane;
    _ = grab;
    _ = can_close;
    @panic("TODO");
}
