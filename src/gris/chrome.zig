//! The geometry of a window frame the app draws itself (`Window.Options.decorations = .none`): a title bar with
//! minimize / maximize / close, a resize band along the edge, and the regions that tell the system which part
//! of the window is what (so it moves, resizes and offers snap layouts by itself).
//!
//! Pure: sizes in, rectangles and a hit-test out. Nothing here touches a window, a font or a GPU. How the bar
//! looks is `Style` (plain data: sizes, colors, which controls and on which side).
//!
//! Left for the API reshape (it was tied to the old app layer): the bar's hover, press and double-click state
//! machine, the drawing of the title and the control icons, and rounding the window's corners. They are in git
//! history at `src/gris/app/chrome.zig` (`Titlebar.step`, `Titlebar.draw`, `Titlebar.drawBorder`).
const std = @import("std");
const geom = @import("geom.zig");
const hit = @import("platform/hit.zig");
const color_mod = @import("render/paint/color.zig");

const Rect = geom.Rect;
const Point = geom.Point;
const Color = color_mod.Color;

/// The title bar's default height in logical pixels: as thin as a KDE (Breeze) bar with its default font.
pub const bar_height: f32 = 28;
/// The default radius of an unframed window's rounded corners, in logical pixels.
pub const corner_radius: f32 = 10;

/// The default resize band along the window's edge; none when maximized.
pub const resize_border: f32 = 6;

/// The space kept between the title and a control or the bar's edge.
const title_pad: f32 = 8;

/// The most rectangles an app can reserve on the bar in one frame (more are refused).
pub const max_reserved = 8;

/// One of the three window buttons in the app-drawn title bar.
pub const Control = enum { minimize, maximize, close };

/// A part of the bar.
pub const Part = enum { client, caption, minimize, maximize, close };

/// Which edge of the bar the controls sit on. On the left they are ordered close, minimize, maximize (the
/// macOS habit); on the right, minimize, maximize, close (Windows and KDE).
pub const Side = enum { left, right };

/// Where the title goes across the caption.
pub const TitleAlign = enum {
    /// On the window's middle where it fits (see `titleX`).
    center,
    /// At the left of the caption.
    start,
};

/// How the bar looks. Plain data, with the defaults of a thin, transparent bar; the app fills it from
/// its settings.
pub const Style = struct {
    /// The bar's height, logical pixels.
    height: f32 = bar_height,
    /// The window's corner radius while it is not maximized; 0 for square corners.
    radius: f32 = corner_radius,
    /// The resize band along the window's edge while it is not maximized.
    resize_border: f32 = resize_border,
    /// A control is this many bar heights wide.
    control_aspect: f32 = 1.25,
    /// An icon is drawn in a square this fraction of the bar's height on a side (a little over a quarter
    /// of it).
    icon_ratio: f32 = 0.28,
    /// Which controls exist. A hidden one takes no room and is not a part of the bar.
    show: struct { minimize: bool = true, maximize: bool = true, close: bool = true } = .{},
    side: Side = .right,
    title_align: TitleAlign = .center,
    /// The bar's fill. `null` is transparent: nothing is drawn behind the title and the controls, so the
    /// bar is whatever the app drew there (usually the body's own background) and the window looks like one
    /// piece. A colour makes a bar of its own.
    background: ?Color = null,
    /// The title's colour; `null`: the caller picks.
    title_color: ?Color = null,
    /// The controls' colour; `null`: the caller picks.
    icon_color: ?Color = null,
    /// A control under the pointer; `null`: the caller picks.
    hover: ?Color = null,
    /// The close button under the pointer. Its icon is white.
    close_hover: Color = .{ .r = 196, .g = 43, .b = 28 },
    /// A hairline under the bar, between it and the body. Off by default: a transparent bar has nothing to
    /// separate from.
    separator: bool = false,
    /// The hairline around the window (`Titlebar.drawBorder`): a frameless window has no edge of its own.
    border: bool = true,
    /// The border's colour; `null`: the caller picks.
    border_color: ?Color = null,
};

/// Where the bar, its controls, the caption and the resize border are, for one window size.
pub const Layout = struct {
    bar: Rect,
    /// Indexed by `Control`. A hidden control has an empty rectangle.
    controls: [3]Rect,
    /// The bar without the controls: the part that drags the window, and where the app puts its own widgets.
    caption: Rect,
    border: f32,

    /// The rectangle of control `c`.
    pub fn control(self: Layout, c: Control) Rect {
        return self.controls[@backingInt(c)];
    }
};

/// The layout of a default bar `h` tall across a window `window_w` wide.
pub fn layout(window_w: f32, h: f32, maximized: bool) Layout {
    return layoutOf(window_w, .{ .height = h }, maximized);
}

/// The layout of a bar with style `st` across a window `window_w` wide. A window too narrow for the
/// controls keeps them.
pub fn layoutOf(window_w: f32, st: Style, maximized: bool) Layout {
    const w = @max(window_w, 0);
    const bh = @max(st.height, 0);
    const on = switch (st.side) {
        .right => [3]Control{ .minimize, .maximize, .close },
        .left => [3]Control{ .close, .minimize, .maximize },
    };
    var shown: [3]Control = undefined;
    var n: usize = 0;
    for (on) |c| {
        const visible = switch (c) {
            .minimize => st.show.minimize,
            .maximize => st.show.maximize,
            .close => st.show.close,
        };
        if (visible) {
            shown[n] = c;
            n += 1;
        }
    }
    const total = @min(@round(bh * st.control_aspect) * @as(f32, @floatFromInt(n)), w);
    const one = if (n == 0) 0 else total / @as(f32, @floatFromInt(n));
    const x0 = if (st.side == .right) w - total else 0;
    var controls: [3]Rect = @splat(.{ .x = x0, .y = 0, .w = 0, .h = bh });
    for (shown[0..n], 0..) |c, i| {
        controls[@backingInt(c)] = .{ .x = x0 + one * @as(f32, @floatFromInt(i)), .y = 0, .w = one, .h = bh };
    }
    return .{
        .bar = .{ .x = 0, .y = 0, .w = w, .h = bh },
        .controls = controls,
        .caption = if (st.side == .right)
            .{ .x = 0, .y = 0, .w = x0, .h = bh }
        else
            .{ .x = total, .y = 0, .w = w - total, .h = bh },
        .border = if (maximized) 0 else st.resize_border,
    };
}

/// Which part of the bar is at `(x, y)`, or `.client` outside it.
pub fn partAt(l: Layout, x: f32, y: f32) Part {
    if (!l.bar.contains(x, y)) return .client;
    inline for (.{ Control.minimize, Control.maximize, Control.close }) |c| {
        if (l.control(c).contains(x, y)) return @field(Part, @tagName(c));
    }
    return .caption;
}

/// Where the title's text starts, across, for a text `text_w` wide. Centred on the whole window, which is
/// where the eye looks for it, and not on the caption (that would shift it by half the controls). When the
/// title would then touch the controls it is centred on the caption instead, and when it does not fit
/// there it starts at the padding and the caller clips it. `.start` is the caption's left.
pub fn titleX(l: Layout, text_w: f32, al: TitleAlign) f32 {
    const lo = l.caption.x;
    const hi = l.caption.x + l.caption.w;
    if (al == .start) return lo + title_pad;
    const centred = (l.bar.w - text_w) / 2;
    if (centred >= lo + title_pad and centred + text_w + title_pad <= hi) return centred;
    return @max(lo + title_pad, lo + (l.caption.w - text_w) / 2);
}

/// The regions that make this bar a window frame for the system. The first that contains a point wins, so the
/// app's own rectangles come first (a widget on the bar is not a drag area), then the controls, then the
/// caption. `out` needs room for `max_reserved + 4`; the used part is returned.
pub fn regions(l: Layout, reserved: []const Rect, out: []hit.Region) []hit.Region {
    var n: usize = 0;
    for (reserved[0..@min(reserved.len, max_reserved)]) |r| {
        out[n] = .{ .x = r.x, .y = r.y, .w = r.w, .h = r.h, .hit = .client };
        n += 1;
    }
    const kinds = [_]hit.Hit{ .button_min, .button_max, .button_close };
    for (l.controls, kinds) |r, k| {
        if (r.w <= 0) continue; // a hidden control
        out[n] = .{ .x = r.x, .y = r.y, .w = r.w, .h = r.h, .hit = k };
        n += 1;
    }
    out[n] = .{ .x = l.caption.x, .y = l.caption.y, .w = l.caption.w, .h = l.caption.h, .hit = .caption };
    n += 1;
    return out[0..n];
}

// ---- tests ----

test "the controls sit flush right and the caption is the rest" {
    const l = layout(1000, 30, false);
    try std.testing.expectEqual(@as(f32, 1000), l.controls[2].x + l.controls[2].w);
    try std.testing.expectEqual(l.controls[0].x, l.caption.x + l.caption.w);
    try std.testing.expectEqual(@as(f32, resize_border), l.border);
    try std.testing.expectEqual(@as(f32, 0), layout(800, 28, true).border);
}

test "the title is centred on the window, and moves over only when it would touch the controls" {
    const l = layout(1000, bar_height, false);
    const w: f32 = 100;
    // (1000 - 100) / 2: the window's middle, not the caption's
    try std.testing.expectEqual(@as(f32, 450), titleX(l, w, .center));
    // wide enough to reach the controls when centred: centred on the caption instead
    const wide: f32 = 1000 - 3 * @round(bar_height * (Style{}).control_aspect) - 40;
    const x = titleX(l, wide, .center);
    try std.testing.expect(x + wide + title_pad <= l.caption.w);
    // too wide for the caption: starts at the padding (the caller clips it)
    try std.testing.expectEqual(title_pad, titleX(l, 5000, .center));
    // a window narrower than its controls has no caption, and the title still gets a non-negative start
    try std.testing.expect(titleX(layout(60, bar_height, false), 30, .center) >= 0);
}

test "every point of the bar is exactly one part" {
    const l = layout(437, 27, false);
    var y: f32 = 0;
    while (y < 27) : (y += 1) {
        var x: f32 = 0;
        while (x < 437) : (x += 1) {
            try std.testing.expect(partAt(l, x, y) != .client);
            var hits: usize = 0;
            if (l.caption.contains(x, y)) hits += 1;
            for (l.controls) |c| {
                if (c.contains(x, y)) hits += 1;
            }
            try std.testing.expectEqual(@as(usize, 1), hits);
        }
    }
    try std.testing.expectEqual(Part.client, partAt(l, 5, 27));
}

test "a window too narrow for three controls keeps the controls and drops the caption" {
    const l = layout(60, 30, false);
    try std.testing.expectEqual(@as(f32, 0), l.caption.w);
    try std.testing.expectEqual(@as(f32, 60), l.controls[2].x + l.controls[2].w);
    try std.testing.expectEqual(Part.client, partAt(layout(0, 30, false), 0, 0));
}

test "the regions put the app's rectangles first, then the controls, then the caption" {
    const l = layout(1000, bar_height, false);
    var buf: [max_reserved + 4]hit.Region = undefined;
    const mine: Rect = .{ .x = 10, .y = 2, .w = 80, .h = 20 };
    const list = regions(l, &.{mine}, &buf);
    try std.testing.expectEqual(@as(usize, 5), list.len);
    try std.testing.expectEqual(hit.Hit.client, list[0].hit);
    try std.testing.expectEqual(hit.Hit.button_min, list[1].hit);
    try std.testing.expectEqual(hit.Hit.button_max, list[2].hit);
    try std.testing.expectEqual(hit.Hit.button_close, list[3].hit);
    try std.testing.expectEqual(hit.Hit.caption, list[4].hit);
    // a hidden control takes no region
    const two = regions(layoutOf(1000, .{ .show = .{ .maximize = false } }, false), &.{}, &buf);
    try std.testing.expectEqual(@as(usize, 3), two.len);
}
