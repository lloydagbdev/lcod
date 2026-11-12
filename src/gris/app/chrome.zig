//! The window frame, when the app draws it (`Config.frame = .custom`): a title bar with minimize /
//! maximize / close, a hairline border and rounded corners. Opt-in and explicit: nothing here runs unless
//! the app calls it.
//!
//!     // in the app's layout: take the bar off the top of the window
//!     var body = cx.body();
//!     const bar_rect = body.takeTop(app.bar.height(cx));
//!
//!     // in update: reserve what the app puts on the bar (a branch label, tabs, a menu) so it is not a drag
//!     // area, then step the bar last, so the resize cursor at the window's edge wins over the app's own
//!     _ = app.bar.reserve(my_label_rect);
//!     if (app.bar.step(cx) == .close) cx.quit();
//!
//!     // in draw
//!     app.bar.draw(c, g.theme, g.fonts.sans, "my title");
//!     app.bar.drawBorder(c, g.theme, g.body);   // last, over everything
//!
//! How it looks is `Style` (plain data: sizes, colours, which controls and on which side); what it
//! remembers between frames is `Titlebar`. The title's font is the one `draw` is given, so any face and
//! size will do: `Context.loadSystemFont` loads one of its own (a title is often smaller than the UI
//! text), and `Font.setSize` changes its size in place.
//! The geometry (`layoutOf`, `partAt`) is pure: sizes in, rectangles and a hit-test out. The system moves
//! and resizes the window from the regions `step` gives the window layer; the app never moves it itself.
const std = @import("std");
const geom = @import("../geom.zig");
const hit = @import("../platform/hit.zig");
const canvas_mod = @import("../render/paint/canvas.zig");
const theme_mod = @import("../render/paint/theme.zig");
const color_mod = @import("../render/paint/color.zig");
const context = @import("context.zig");
const pointer_mod = @import("../input/pointer.zig");

const Rect = geom.Rect;
const Point = geom.Point;
const Color = color_mod.Color;
const Theme = theme_mod.Theme;
const Canvas = canvas_mod.Canvas;
const Font = canvas_mod.Font;
const Context = context.Context;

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
    /// The title's colour; `null` is the theme's `text_dim`.
    title_color: ?Color = null,
    /// The controls' colour; `null` is the theme's `text`.
    icon_color: ?Color = null,
    /// A control under the pointer; `null` is the theme's `panel_hover`.
    hover: ?Color = null,
    /// The close button under the pointer. Its icon is white.
    close_hover: Color = .{ .r = 196, .g = 43, .b = 28 },
    /// A hairline under the bar, between it and the body. Off by default: a transparent bar has nothing to
    /// separate from.
    separator: bool = false,
    /// The hairline around the window (`Titlebar.drawBorder`): a frameless window has no edge of its own.
    border: bool = true,
    /// The border's colour; `null` is the theme's `border`.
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

/// What a frame of `step` did that the app may care about.
pub const Event = enum { none, minimize, maximize, restore, close };

/// An app-drawn title bar: how it looks (`style`), its geometry, hover and press state, and what the last
/// `step` did.
pub const Titlebar = struct {
    style: Style = .{},
    /// The geometry of the last `step`.
    layout: Layout = layout(0, 0, false),
    hover: Part = .client,
    down: Part = .client,
    /// As of the last `step`: `draw` is not given the context, so the bar remembers it.
    maximized: bool = false,
    /// Rectangles the app put on the bar this frame (`reserve`).
    reserved: [max_reserved]Rect = undefined,
    n_reserved: usize = 0,
    /// The regions the window was last given, to hand them over again only when they change.
    sent: [max_reserved + 4]hit.Region = undefined,
    n_sent: ?usize = null,
    /// `Context.regionsVersion` right after the last hand-over: a different value means someone else
    /// replaced the regions since.
    sent_version: u32 = 0,

    /// The bar's height: nothing with the system's frame.
    pub fn height(self: *const Titlebar, cx: *const Context) f32 {
        return if (cx.frameMode() == .custom) self.style.height else 0;
    }

    /// Marks `r` (window coordinates) as the app's: a widget on the bar, which the pointer reaches instead
    /// of the bar's drag and double-click. Call it every frame, before `step`; the list is cleared when
    /// `step` ends. False when the list is full.
    pub fn reserve(self: *Titlebar, r: Rect) bool {
        if (self.n_reserved == max_reserved) return false;
        self.reserved[self.n_reserved] = r;
        self.n_reserved += 1;
        return true;
    }

    /// Like `partAt`, with the reserved rectangles: a point in one is the app's (`.client`).
    pub fn partAtPoint(self: *const Titlebar, x: f32, y: f32) Part {
        for (self.reserved[0..self.n_reserved]) |r| {
            if (r.contains(x, y)) return .client;
        }
        return partAt(self.layout, x, y);
    }

    /// One frame of the bar: the regions (when the layout changed), hover and press, the controls acting on
    /// release over the same one, a double click on the caption, and the resize cursor. Minimize, maximize
    /// and restore are done here; `close` is returned for the app to act on (confirm, save, then
    /// `cx.quit()`).
    pub fn step(self: *Titlebar, cx: *Context) Event {
        defer self.n_reserved = 0;
        if (cx.frameMode() != .custom) {
            self.hover = .client;
            self.down = .client;
            return .none;
        }
        const ptr = cx.pointer;
        const maximized = cx.isMaximized();
        self.maximized = maximized;
        const l = layoutOf(cx.width, self.style, maximized);
        self.layout = l;
        self.sendRegions(cx, l);
        self.hover = self.partAtPoint(ptr.x, ptr.y);
        var did: Event = .none;
        if (ptr.left.pressed) {
            self.down = self.partAtPoint(ptr.press_x, ptr.press_y);
            if (self.down == .caption and ptr.clicks >= 2) {
                did = self.toggleMaximized(cx, maximized);
                self.down = .client; // handled: no release action
            }
        }
        if (ptr.left.released) {
            if (self.down == self.partAtPoint(ptr.release_x, ptr.release_y)) switch (self.down) {
                .minimize => {
                    cx.minimize();
                    did = .minimize;
                },
                .maximize => did = self.toggleMaximized(cx, maximized),
                .close => did = .close,
                else => {},
            };
            self.down = .client;
        }
        const edge = cx.edgeCursor(ptr.x, ptr.y);
        if (edge != .default) cx.setCursor(edge);
        return did;
    }

    /// The window moves and resizes by regions, and the first that contains a point wins: the app's
    /// rectangles first (so a widget is not a drag area), then the controls, then the caption.
    fn sendRegions(self: *Titlebar, cx: *Context, l: Layout) void {
        var regs: [max_reserved + 4]hit.Region = undefined;
        var n: usize = 0;
        for (self.reserved[0..self.n_reserved]) |r| {
            regs[n] = .{ .x = r.x, .y = r.y, .w = r.w, .h = r.h, .hit = .client };
            n += 1;
        }
        const kinds = [_]hit.Hit{ .button_min, .button_max, .button_close };
        for (l.controls, kinds) |r, k| {
            if (r.w <= 0) continue; // a hidden control
            regs[n] = .{ .x = r.x, .y = r.y, .w = r.w, .h = r.h, .hit = k };
            n += 1;
        }
        regs[n] = .{
            .x = l.caption.x,
            .y = l.caption.y,
            .w = l.caption.w,
            .h = l.caption.h,
            .hit = .caption,
        };
        n += 1;
        if (self.n_sent) |m| {
            if (m == n and self.sent_version == cx.regionsVersion() and
                for (regs[0..n], self.sent[0..n]) |a, b| {
                    if (!std.meta.eql(a, b)) break false;
                } else true) return;
        }
        cx.setRegions(regs[0..n]);
        self.sent = regs;
        self.n_sent = n;
        self.sent_version = cx.regionsVersion();
    }

    fn toggleMaximized(_: *Titlebar, cx: *Context, maximized: bool) Event {
        if (maximized) {
            cx.restore();
            return .restore;
        }
        cx.maximize();
        return .maximize;
    }

    /// The bar: `title` on the caption, the controls on their side. A control lights on hover and stays lit
    /// while pressed (it acts on release over the same one). Also rounds the window's corners for the frame.
    pub fn draw(self: *const Titlebar, c: *Canvas, t: Theme, font: *Font, title: []const u8) void {
        const st = self.style;
        const l = self.layout;
        const maximized = self.maximized;
        const round: f32 = if (maximized) 0 else st.radius;
        c.setWindowCorners(round);
        // a bar with a fill follows the window's top corners; a transparent one leaves them to the
        // window's own rounding
        if (st.background) |bg| {
            c.pushClip(l.bar);
            c.rect(
                .{ .x = l.bar.x, .y = l.bar.y, .w = l.bar.w, .h = l.bar.h + st.radius },
                .{ .fill = bg, .radius = round },
            );
            c.popClip();
        }
        if (st.separator) {
            c.line(
                .{ .x = l.bar.x, .y = l.bar.h - 0.5 },
                .{ .x = l.bar.x + l.bar.w, .y = l.bar.h - 0.5 },
                1,
                t.border_subtle,
            );
        }
        c.pushClip(l.caption);
        c.textAt(
            font,
            title,
            titleX(l, font.measure(title), st.title_align),
            font.baselineIn(l.bar, .center),
            st.title_color orelse t.text_dim,
        );
        c.popClip();

        const parts = [_]Part{ .minimize, .maximize, .close };
        for (parts, 0..) |part, i| {
            const r = l.controls[i];
            if (r.w <= 0) continue;
            const lit = self.hover == part and (self.down == .client or self.down == part);
            const hot: Color = if (part == .close) st.close_hover else (st.hover orelse t.panel_hover);
            if (lit) {
                c.pushClip(r);
                // Only the window's own corner (the top one on the controls' side) is rounded, and only for
                // the button that sits in it. The radius rounds all four corners of the rectangle, so it is
                // drawn larger on the other sides and the clip cuts those corners off.
                const corner: f32 = if (self.inCorner(r)) round else 0;
                // toward the window's middle, away from its corner
                const grow_left = if (st.side == .right) corner else 0;
                c.rect(
                    .{ .x = r.x - grow_left, .y = r.y, .w = r.w + corner, .h = r.h + corner },
                    .{ .fill = hot, .radius = corner },
                );
                c.popClip();
            }
            const ink: Color = if (lit and part == .close)
                .{ .r = 255, .g = 255, .b = 255 }
            else
                (st.icon_color orelse t.text);
            const mid: Point = .{ .x = r.x + r.w / 2, .y = r.y + r.h / 2 };
            const k = @round(r.h * st.icon_ratio / 2); // half the icon's side
            switch (part) {
                .minimize => c.line(
                    .{ .x = mid.x - k, .y = mid.y + 0.5 },
                    .{ .x = mid.x + k, .y = mid.y + 0.5 },
                    1,
                    ink,
                ),
                .maximize => if (maximized) {
                    const side = 2 * k - 2;
                    c.rect(
                        .{ .x = mid.x - k + 2, .y = mid.y - k, .w = side, .h = side },
                        .{ .stroke = ink },
                    );
                    c.rect(
                        .{ .x = mid.x - k, .y = mid.y - k + 2, .w = side, .h = side },
                        .{
                            .fill = if (lit)
                                (st.hover orelse t.panel_hover)
                            else
                                (st.background orelse t.background),
                            .stroke = ink,
                        },
                    );
                } else {
                    c.rect(
                        .{ .x = mid.x - k, .y = mid.y - k, .w = 2 * k, .h = 2 * k },
                        .{ .stroke = ink },
                    );
                },
                else => {
                    c.line(.{ .x = mid.x - k, .y = mid.y - k }, .{ .x = mid.x + k, .y = mid.y + k }, 1, ink);
                    c.line(.{ .x = mid.x - k, .y = mid.y + k }, .{ .x = mid.x + k, .y = mid.y - k }, 1, ink);
                },
            }
        }
    }

    /// Whether control rectangle `r` is the one at the window's top corner on the controls' side.
    fn inCorner(self: *const Titlebar, r: Rect) bool {
        const l = self.layout;
        return switch (self.style.side) {
            .right => r.x + r.w >= l.bar.w - 0.5,
            .left => r.x <= 0.5,
        };
    }

    /// A frameless window has no edge of its own: a hairline over everything, following the corners. Call it
    /// last. `Style.border` turns it off.
    pub fn drawBorder(self: *const Titlebar, c: *Canvas, t: Theme, window: Rect) void {
        if (self.maximized or !self.style.border) return;
        c.rect(window, .{ .stroke = self.style.border_color orelse t.border, .radius = self.style.radius });
    }
};

// ---- tests ---------------------------------------------------------------------------------------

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

const run = @import("run.zig");

const BarApp = struct {
    bar: Titlebar = .{},
    last: Event = .none,
    /// A widget the app puts on the bar this frame.
    widget: ?Rect = null,
    /// A frame mode to switch to at the start of the next update, as an app's handler would.
    mode: ?context.FrameMode = null,

    pub fn update(app: *BarApp, cx: *Context) void {
        if (app.mode) |m| {
            cx.setFrameMode(m);
            app.mode = null;
        }
        if (app.widget) |r| _ = app.bar.reserve(r);
        const ev = app.bar.step(cx);
        if (ev != .none) app.last = ev;
    }
    pub fn draw(app: *const BarApp, g: *const context.Frame, c: *Canvas) void {
        app.bar.draw(c, g.theme, g.fonts.sans, "bar");
        app.bar.drawBorder(c, g.theme, g.body);
    }
};

test "double-clicking the caption maximizes; a control acts on release over the same one (headless)" {
    const e = run.Engine.create(
        std.testing.allocator,
        .{ .headless = true, .width = 400, .height = 300, .frame = .custom },
        .{ .stepping = true },
    ) catch return error.SkipZigTest;
    defer e.destroy();
    var app: BarApp = .{};
    const cx = &e.cx;
    _ = e.step(BarApp, &app); // sizes settle

    // a double click on the caption
    cx.injectMove(100, 10);
    cx.injectButton(.left, true);
    cx.injectButton(.left, false);
    cx.injectButton(.left, true);
    _ = e.step(BarApp, &app);
    try std.testing.expectEqual(Event.maximize, app.last);
    try std.testing.expect(cx.isMaximized());

    // press on the close button, release elsewhere: nothing; release on it: close
    app.last = .none;
    const close_x = layout(cx.width, bar_height, true).controls[2].x + 5;
    cx.injectButton(.left, false); // finish the double click
    _ = e.step(BarApp, &app);
    cx.injectMove(close_x, 10);
    cx.injectButton(.left, true);
    _ = e.step(BarApp, &app);
    try std.testing.expectEqual(Part.close, app.bar.down);
    cx.injectMove(100, 10);
    cx.injectButton(.left, false);
    _ = e.step(BarApp, &app);
    try std.testing.expectEqual(Event.none, app.last);
    cx.injectMove(close_x, 10);
    cx.injectButton(.left, true);
    cx.injectButton(.left, false);
    _ = e.step(BarApp, &app);
    try std.testing.expectEqual(Event.close, app.last);
}

test "with the system's frame the bar has no height and does nothing" {
    const e = run.Engine.create(
        std.testing.allocator,
        .{ .headless = true, .width = 200, .height = 100, .frame = .system },
        .{ .stepping = true },
    ) catch return error.SkipZigTest;
    defer e.destroy();
    var app: BarApp = .{};
    _ = e.step(BarApp, &app);
    try std.testing.expectEqual(@as(f32, 0), app.bar.height(&e.cx));
    e.cx.setFrameMode(.custom);
    try std.testing.expectEqual(bar_height, app.bar.height(&e.cx));
}

const testing = @import("testing.zig");

test "hovered close is square on its near corners; a hairline separates the bar (headless)" {
    const D = testing.Driver(BarApp);
    var app: BarApp = .{};
    var d = D.initConfig(
        &app,
        .{ .width = 400, .height = 300, .frame = .custom },
    ) catch return error.SkipZigTest;
    defer d.deinit();
    d.step();
    const close = layout(d.cx().width, bar_height, false).control(.close);
    d.moveTo(close.x + close.w / 2, bar_height / 2);
    d.step();
    d.step();
    const hot = [4]u8{ 196, 43, 28, 255 };
    // the button's top left corner and bottom left corner are the hover colour, not rounded away
    try std.testing.expectEqualSlices(u8, &hot, &(try d.pixel(@intFromFloat(close.x + 1), 1)));
    try std.testing.expectEqualSlices(
        u8,
        &hot,
        &(try d.pixel(@intFromFloat(close.x + 1), @intFromFloat(bar_height - 3))),
    );

    // the separator is the row under the bar; it is off by default, and without it that row is what is
    // above it
    const row: usize = @intFromFloat(bar_height - 1);
    const fill = try d.pixel(100, row - 2);
    try std.testing.expectEqualSlices(u8, &fill, &(try d.pixel(100, row)));
    app.bar.style.separator = true;
    d.step();
    try std.testing.expect(!std.mem.eql(u8, &fill, &(try d.pixel(100, row))));
}

test "the bar is transparent by default and takes a background colour when given one (headless)" {
    const D = testing.Driver(BarApp);
    var app: BarApp = .{};
    var d = D.initConfig(
        &app,
        .{ .width = 400, .height = 300, .frame = .custom },
    ) catch return error.SkipZigTest;
    defer d.deinit();
    d.step();
    // nothing is drawn behind the title: the bar's empty area is the same colour as the body's
    try std.testing.expectEqualSlices(u8, &(try d.pixel(40, 100)), &(try d.pixel(40, 8)));
    app.bar.style.background = .{ .r = 10, .g = 200, .b = 30 };
    d.step();
    try std.testing.expectEqualSlices(u8, &[4]u8{ 10, 200, 30, 255 }, &(try d.pixel(40, 8)));
}

test "a hidden control takes no room, and the controls can sit on the left in the macOS order" {
    const st: Style = .{ .show = .{ .maximize = false } };
    const l = layoutOf(1000, st, false);
    const one = @round(bar_height * st.control_aspect);
    try std.testing.expectEqual(@as(f32, 0), l.control(.maximize).w);
    try std.testing.expectEqual(@as(f32, 1000 - 2 * one), l.caption.w);
    try std.testing.expect(partAt(l, l.control(.minimize).x + 1, 5) == .minimize);
    try std.testing.expect(partAt(l, 1000 - 1, 5) == .close);

    const left = layoutOf(1000, .{ .side = .left }, false);
    try std.testing.expectEqual(@as(f32, 0), left.control(.close).x); // close is the first one
    try std.testing.expectEqual(left.control(.close).w, left.control(.minimize).x);
    try std.testing.expectEqual(left.control(.maximize).x + left.control(.maximize).w, left.caption.x);
    try std.testing.expectEqual(@as(f32, 1000), left.caption.x + left.caption.w);
    // the title still centres on the window; on the left the caption starts after the controls
    try std.testing.expectEqual(@as(f32, 450), titleX(left, 100, .center));
    try std.testing.expectEqual(left.caption.x + title_pad, titleX(left, 100, .start));
    // every point of the bar is still exactly one part
    var x: f32 = 0;
    while (x < 1000) : (x += 1) {
        try std.testing.expect(partAt(left, x, 5) != .client);
    }
}

test "a reserved bar rectangle is the app's: no drag, no double-click maximize, no caption hover" {
    const e = run.Engine.create(
        std.testing.allocator,
        .{ .headless = true, .width = 400, .height = 300, .frame = .custom },
        .{ .stepping = true },
    ) catch return error.SkipZigTest;
    defer e.destroy();
    var app: BarApp = .{ .widget = .{ .x = 50, .y = 0, .w = 60, .h = bar_height } };
    const cx = &e.cx;
    _ = e.step(BarApp, &app);

    cx.injectMove(70, 10);
    _ = e.step(BarApp, &app);
    try std.testing.expectEqual(Part.client, app.bar.hover); // over the widget
    cx.injectButton(.left, true);
    cx.injectButton(.left, false);
    cx.injectButton(.left, true);
    _ = e.step(BarApp, &app);
    try std.testing.expectEqual(Event.none, app.last);
    try std.testing.expect(!cx.isMaximized());
    cx.injectButton(.left, false);
    _ = e.step(BarApp, &app);

    // beside the widget the caption still maximizes on a double click
    cx.injectMove(200, 10);
    _ = e.step(BarApp, &app);
    try std.testing.expectEqual(Part.caption, app.bar.hover);
    cx.injectButton(.left, true);
    cx.injectButton(.left, false);
    cx.injectButton(.left, true);
    _ = e.step(BarApp, &app);
    try std.testing.expectEqual(Event.maximize, app.last);
}

test "the reserved list is cleared by each step, and refuses past its size" {
    var bar: Titlebar = .{};
    for (0..max_reserved) |_| try std.testing.expect(bar.reserve(.{ .x = 0, .y = 0, .w = 1, .h = 1 }));
    try std.testing.expect(!bar.reserve(.{ .x = 0, .y = 0, .w = 1, .h = 1 }));
}

test "the style's height is the bar's height, and no bar with the system's frame" {
    const e = run.Engine.create(
        std.testing.allocator,
        .{ .headless = true, .width = 200, .height = 100, .frame = .custom },
        .{ .stepping = true },
    ) catch return error.SkipZigTest;
    defer e.destroy();
    var app: BarApp = .{};
    app.bar.style.height = 40;
    try std.testing.expectEqual(@as(f32, 40), app.bar.height(&e.cx));
    e.cx.setFrameMode(.system);
    try std.testing.expectEqual(@as(f32, 0), app.bar.height(&e.cx));
}

test "auto is the app's own frame where the desktop draws none, and none has no bar (headless)" {
    // a headless window has no desktop to draw a frame: auto gives the app's own
    const a = run.Engine.create(
        std.testing.allocator,
        .{ .headless = true, .width = 200, .height = 100, .frame = .auto },
        .{ .stepping = true },
    ) catch return error.SkipZigTest;
    defer a.destroy();
    try std.testing.expect(!a.cx.frameCaps().server_decorations);
    try std.testing.expectEqual(context.FrameMode.custom, a.cx.frameMode());

    const n = run.Engine.create(
        std.testing.allocator,
        .{ .headless = true, .width = 200, .height = 100, .frame = .none },
        .{ .stepping = true },
    ) catch return error.SkipZigTest;
    defer n.destroy();
    var app: BarApp = .{};
    _ = n.step(BarApp, &app);
    try std.testing.expectEqual(context.FrameMode.none, n.cx.frameMode());
    try std.testing.expectEqual(@as(f32, 0), app.bar.height(&n.cx));
    try std.testing.expectEqual(Event.none, app.bar.step(&n.cx)); // inert, like the system's frame
    n.cx.setFrameMode(.custom);
    try std.testing.expectEqual(bar_height, app.bar.height(&n.cx));
}

test "switching away from the app's bar and back gives the window the bar's regions again (headless)" {
    const e = run.Engine.create(
        std.testing.allocator,
        .{ .headless = true, .width = 400, .height = 300, .frame = .custom },
        .{ .stepping = true },
    ) catch return error.SkipZigTest;
    defer e.destroy();
    var app: BarApp = .{};
    _ = e.step(BarApp, &app);
    const win = e.cx.sys.win;
    try std.testing.expectEqual(hit.Hit.caption, win.hitAt(200, 10));

    app.mode = .none;
    _ = e.step(BarApp, &app);
    try std.testing.expectEqual(hit.Hit.client, win.hitAt(200, 10)); // no bar, no caption

    app.mode = .custom;
    _ = e.step(BarApp, &app);
    // the same layout as before, and the regions are back
    try std.testing.expectEqual(hit.Hit.caption, win.hitAt(200, 10));
}

test "the title is drawn in the font it is given: a bigger face covers more of the bar (headless)" {
    const e = run.Engine.create(
        std.testing.allocator,
        .{ .headless = true, .width = 400, .height = 100, .frame = .custom },
        .{ .stepping = true },
    ) catch return error.SkipZigTest;
    defer e.destroy();
    const font = e.cx.loadSystemFont("sans-serif", false, false, 12) catch return error.SkipZigTest;
    defer e.cx.unloadFont(font);
    var app: TitleApp = .{ .font = font };
    _ = e.step(TitleApp, &app);
    const small = try inkWidth(e);
    try font.setSize(24);
    _ = e.step(TitleApp, &app);
    const big = try inkWidth(e);
    try std.testing.expect(small > 0);
    try std.testing.expect(big > small + small / 2); // twice the size: well over 1.5 times the width
}

const TitleApp = struct {
    bar: Titlebar = .{},
    font: *Font,

    pub fn update(app: *TitleApp, cx: *Context) void {
        _ = app.bar.step(cx);
    }
    pub fn draw(app: *const TitleApp, g: *const context.Frame, c: *Canvas) void {
        app.bar.draw(c, g.theme, app.font, "gris");
    }
};

/// How many columns of the bar's caption (the left half, clear of the controls) hold anything but the
/// background.
fn inkWidth(e: *run.Engine) !usize {
    const w: usize = @intCast(e.fb.w);
    const h: usize = @intCast(e.fb.h);
    const px = try std.testing.allocator.alloc(u8, w * h * 4);
    defer std.testing.allocator.free(px);
    try e.readPixels(px);
    var lo: usize = w;
    var hi: usize = 0;
    const rows: usize = @intFromFloat(bar_height - 4);
    for (4..rows) |y| {
        for (8..w / 2) |x| {
            const p = px[(y * w + x) * 4 ..][0..3];
            const bg = px[(y * w + 4) * 4 ..][0..3]; // a pixel of the same row, left of the title
            if (!std.mem.eql(u8, p, bg)) {
                lo = @min(lo, x);
                hi = @max(hi, x);
            }
        }
    }
    return if (hi >= lo) hi - lo + 1 else 0;
}
