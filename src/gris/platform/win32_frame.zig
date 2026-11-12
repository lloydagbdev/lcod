//! Windows only: the system frame of a frameless window.
//!
//! An undecorated window is a bare `WS_POPUP`, which the system will not resize, snap or
//! tile. This puts the frame's *behaviour* back and leaves its *looks* out: the window gets the
//! frame styles again, `WM_NCCALCSIZE` makes the client area the whole window (so nothing of a
//! caption or border is ever drawn), and `WM_NCHITTEST` answers from the regions the app set
//! (`window.setRegions`), so the system moves the window from the caption, resizes it from the
//! border band, and offers the Windows 11 snap layouts from the maximize button.
//!
//! The window procedure is subclassed (the window's own stays underneath and gets everything not
//! handled here). The pointer over the system's areas arrives as non-client messages, which the
//! window does not turn into input: they are carried back to the window layer through `Host`, so the
//! app sees one world (`mousePos`, `Event.mouse_button`) and its hover and click code is
//! unchanged. A press on a caption or border is *not* handed to the system at once: the app must
//! still see a click (a double-click maximizes, a button must press), so the window layer starts
//! the system move or resize once the pointer has travelled (`beginSystemDrag`), as on X11.
const std = @import("std");
const types = @import("event.zig");

const HWND = *anyopaque;

/// What the window layer gives this file; `ctx` is its own window state.
pub const Host = struct {
    ctx: *anyopaque,
    /// What is at a client point (window pixels) of the window: regions and the border band.
    hitAt: *const fn (ctx: *anyopaque, x: f32, y: f32) types.Hit,
    /// The pointer is at this client point (a non-client move): update the position, and let a
    /// press that has travelled far enough become a system drag.
    pointerMoved: *const fn (ctx: *anyopaque, x: f64, y: f64) void,
    /// The left button went down or up over a system area: the app's own press and release.
    leftButton: *const fn (ctx: *anyopaque, pressed: bool) void,
    /// Whether the window is maximized (it has no resize edges then).
    isMaximized: *const fn (ctx: *anyopaque) bool,
};

/// Lives in the window's state; `install` fills it.
pub const State = struct {
    host: Host = undefined,
    orig_proc: ?WndProc = null,
    tracking_leave: bool = false,
    /// False: the system frame is showing, and every message goes straight through.
    active: bool = true,
};

const prop_name = std.unicode.utf8ToUtf16LeStringLiteral("gris.frame");

/// Subclasses `hwnd`: frame styles back, client area = window, a shadow from DWM.
/// Call once, right after the window is created.
pub fn install(hwnd: HWND, state: *State, host: Host) void {
    state.* = .{ .host = host, .active = true };
    _ = SetPropW(hwnd, prop_name, state);
    const prev = SetWindowLongPtrW(hwnd, gwlp_wndproc, @bitCast(@intFromPtr(&wndProc)));
    state.orig_proc = @ptrFromInt(@as(usize, @bitCast(prev)));
    const client = clientSize(hwnd); // what the app asked for: the frame change below must not change it
    // An undecorated window is a plain popup: without a thick frame the system will not
    // size or snap it, without the min/max boxes it has no maximize to offer.
    var style: usize = @bitCast(GetWindowLongPtrW(hwnd, gwl_style));
    style &= ~ws_popup;
    style |= ws_caption | ws_sysmenu | ws_thickframe | ws_minimizebox | ws_maximizebox;
    _ = SetWindowLongPtrW(hwnd, gwl_style, @bitCast(style));
    // The frame is not drawn (`WM_NCCALCSIZE`), but DWM draws its shadow from a 1 px margin.
    const margins = Margins{ .left = 0, .right = 0, .top = 1, .bottom = 0 };
    _ = DwmExtendFrameIntoClientArea(hwnd, &margins);
    _ = SetWindowPos(
        hwnd,
        null,
        0,
        0,
        0,
        0,
        swp_nomove | swp_nosize | swp_nozorder | swp_noactivate | swp_framechanged,
    );
    keepClient(hwnd, client, host.isMaximized(host.ctx));
}

/// The client size now, in pixels.
fn clientSize(hwnd: HWND) struct { w: i32, h: i32 } {
    var rc: Rect = undefined;
    if (GetClientRect(hwnd, &rc) == 0) return .{ .w = 0, .h = 0 };
    return .{ .w = rc.right - rc.left, .h = rc.bottom - rc.top };
}

/// After the frame changed, sizes the window so its client area is `client` again: a window made
/// with a system frame is as big as its client plus that frame, so dropping the frame without
/// this made it bigger by the frame, and an app that saved that size grew the window at
/// every start. This is also the resize the GL drawable needs to follow (see `nudgeDrawable`). A
/// maximized window is left alone.
fn keepClient(hwnd: HWND, client: anytype, maximized: bool) void {
    if (maximized or client.w <= 0 or client.h <= 0) return nudgeDrawable(hwnd);
    var wr: Rect = undefined;
    if (GetWindowRect(hwnd, &wr) == 0) return;
    const now = clientSize(hwnd);
    const nc_w = (wr.right - wr.left) - now.w; // the frame that is there now (none when it is not drawn)
    const nc_h = (wr.bottom - wr.top) - now.h;
    const flags = swp_nomove | swp_nozorder | swp_noactivate;
    _ = SetWindowPos(hwnd, null, 0, 0, client.w + nc_w + 1, client.h + nc_h, flags);
    _ = SetWindowPos(hwnd, null, 0, 0, client.w + nc_w, client.h + nc_h, flags);
}

/// The client area just grew by the frame it no longer has, but the GL drawable keeps its old
/// size until the window is resized for real (the picture came out clipped at the top and right
/// until a maximize): size the window one pixel wider and back.
fn nudgeDrawable(hwnd: HWND) void {
    var rc: Rect = undefined;
    if (GetWindowRect(hwnd, &rc) == 0) return;
    const w = rc.right - rc.left;
    const h = rc.bottom - rc.top;
    const flags = swp_nomove | swp_nozorder | swp_noactivate;
    _ = SetWindowPos(hwnd, null, 0, 0, w + 1, h, flags);
    _ = SetWindowPos(hwnd, null, 0, 0, w, h, flags);
}

/// Switches an installed window between the frameless behaviour (`on`) and the system frame, at
/// run time. The frame styles stay on either way; `WM_NCCALCSIZE` and the shadow margin differ.
pub fn setActive(hwnd: HWND, state: *State, on: bool) void {
    state.active = on;
    const client = clientSize(hwnd);
    const margins = Margins{ .left = 0, .right = 0, .top = if (on) 1 else 0, .bottom = 0 };
    _ = DwmExtendFrameIntoClientArea(hwnd, &margins);
    _ = SetWindowPos(
        hwnd,
        null,
        0,
        0,
        0,
        0,
        swp_nomove | swp_nosize | swp_nozorder | swp_noactivate | swp_framechanged,
    );
    keepClient(hwnd, client, state.host.isMaximized(state.host.ctx));
}

/// Starts the system's own move (caption) or resize (a border) with the pointer, which is down:
/// the modal loop runs here and returns when the button comes up. False for a hit that is not
/// one of those.
pub fn beginSystemDrag(hwnd: HWND, hit: types.Hit) bool {
    const code = hitCode(hit);
    switch (hit) {
        .caption,
        .resize_n,
        .resize_s,
        .resize_e,
        .resize_w,
        .resize_ne,
        .resize_nw,
        .resize_se,
        .resize_sw,
        => {},
        else => return false,
    }
    const state = stateOf(hwnd) orelse return false;
    _ = ReleaseCapture(); // the system's loop takes the pointer itself
    var pt: Point = undefined;
    if (GetCursorPos(&pt) == 0) return false;
    // The press never reached `DefWindowProc` (the app saw it first), so hand it over now: this
    // is the message a click on the system's own title bar or border would have been.
    const lparam: isize = (@as(isize, @as(i16, @truncate(pt.y))) << 16) |
        @as(isize, @as(u16, @bitCast(@as(i16, @truncate(pt.x)))));
    _ = CallWindowProcW(state.orig_proc.?, hwnd, wm_nclbuttondown, @intCast(code), lparam);
    return true;
}

// ---------------------------------------------------------------- the window procedure

fn stateOf(hwnd: HWND) ?*State {
    const p = GetPropW(hwnd, prop_name) orelse return null;
    return @ptrCast(@alignCast(p));
}

fn wndProc(hwnd: ?HWND, msg: u32, wparam: usize, lparam: isize) callconv(.winapi) isize {
    const h = hwnd.?;
    const state = stateOf(h) orelse return DefWindowProcW(h, msg, wparam, lparam);
    const orig = state.orig_proc.?;
    const host = state.host;
    if (!state.active and msg != wm_ncdestroy) return CallWindowProcW(orig, h, msg, wparam, lparam);
    switch (msg) {
        // The client area is the whole window: no caption, no border, nothing to paint.
        wm_nccalcsize => if (wparam != 0) {
            if (host.isMaximized(host.ctx)) {
                // a maximized window overhangs the monitor by the frame it does not draw
                const params: *NcCalcSizeParams = @ptrFromInt(@as(usize, @bitCast(lparam)));
                const dpi = GetDpiForWindow(h);
                const frame = GetSystemMetricsForDpi(sm_cxsizeframe, dpi) +
                    GetSystemMetricsForDpi(sm_cxpaddedborder, dpi);
                params.rgrc[0].left += frame;
                params.rgrc[0].right -= frame;
                params.rgrc[0].top += frame;
                params.rgrc[0].bottom -= frame;
            }
            return 0;
        },
        wm_nchittest => {
            const p = clientPoint(h, lparam);
            const hit = host.hitAt(host.ctx, @floatFromInt(p.x), @floatFromInt(p.y));
            return hitCode(hit);
        },
        // Over a caption or a button the app's cursor applies (a hand over a button), as in the
        // client area; over a border the system's resize cursors are right.
        wm_setcursor => {
            const code: u16 = @truncate(@as(usize, @bitCast(lparam)));
            if (code == ht_caption or code == ht_minbutton or code == ht_maxbutton or code == ht_close) {
                const as_client = (@as(usize, @bitCast(lparam)) & ~@as(usize, 0xffff)) | ht_client;
                return CallWindowProcW(orig, h, msg, wparam, @bitCast(as_client));
            }
        },
        wm_ncmousemove => {
            if (!state.tracking_leave) {
                var tme = TrackMouseEventStruct{
                    .cb = @sizeOf(TrackMouseEventStruct),
                    .flags = tme_leave | tme_nonclient,
                    .hwnd = h,
                    .hover = 0,
                };
                if (TrackMouseEvent(&tme) != 0) state.tracking_leave = true;
            }
            if (ownsHit(wparam)) {
                const p = clientPoint(h, lparam);
                host.pointerMoved(host.ctx, @floatFromInt(p.x), @floatFromInt(p.y));
                return 0;
            }
        },
        // Left the system's area without entering the client area: no button is hovered any more.
        wm_ncmouseleave => {
            state.tracking_leave = false;
            var pt: Point = undefined;
            if (GetCursorPos(&pt) != 0) {
                const p = clientPoint(h, packPoint(pt));
                const inside = host.hitAt(host.ctx, @floatFromInt(p.x), @floatFromInt(p.y));
                _ = inside;
                // still over the window (moving from a caption into the client area)? the next
                // client move says where; off the window altogether, park the pointer outside it
                var rc: Rect = undefined;
                if (GetWindowRect(h, &rc) != 0 and
                    (pt.x < rc.left or pt.x >= rc.right or pt.y < rc.top or pt.y >= rc.bottom))
                    host.pointerMoved(host.ctx, -1, -1);
            }
        },
        wm_nclbuttondown, wm_nclbuttondblclk => if (ownsHit(wparam)) {
            const p = clientPoint(h, lparam);
            host.pointerMoved(host.ctx, @floatFromInt(p.x), @floatFromInt(p.y));
            host.leftButton(host.ctx, true);
            // The system's areas get no messages once the pointer leaves them, and a drag that
            // starts at the edge leaves at once: keep the pointer until the button comes up. The
            // moves and the release then arrive as client messages, which the window turns into input.
            _ = SetCapture(h);
            return 0;
        },
        wm_nclbuttonup => if (ownsHit(wparam)) {
            host.leftButton(host.ctx, false);
            return 0;
        },
        wm_ncdestroy => {
            _ = RemovePropW(h, prop_name);
            return CallWindowProcW(orig, h, msg, wparam, lparam);
        },
        else => {},
    }
    return CallWindowProcW(orig, h, msg, wparam, lparam);
}

/// The hit codes the regions can produce: the ones this file answers for and carries back.
fn ownsHit(code: usize) bool {
    return switch (code) {
        ht_caption,
        ht_minbutton,
        ht_maxbutton,
        ht_close,
        ht_left,
        ht_right,
        ht_top,
        ht_topleft,
        ht_topright,
        ht_bottom,
        ht_bottomleft,
        ht_bottomright,
        => true,
        else => false,
    };
}

fn hitCode(hit: types.Hit) isize {
    return switch (hit) {
        .client => ht_client,
        .caption => ht_caption,
        .resize_n => ht_top,
        .resize_s => ht_bottom,
        .resize_e => ht_right,
        .resize_w => ht_left,
        .resize_ne => ht_topright,
        .resize_nw => ht_topleft,
        .resize_se => ht_bottomright,
        .resize_sw => ht_bottomleft,
        .button_min => ht_minbutton,
        .button_max => ht_maxbutton,
        .button_close => ht_close,
    };
}

/// A screen point packed in an `lParam` (signed 16-bit halves: monitors left of the primary
/// have negative coordinates), as a client-area point.
fn clientPoint(hwnd: HWND, lparam: isize) Point {
    var p = Point{
        .x = @as(i16, @truncate(lparam)),
        .y = @as(i16, @truncate(lparam >> 16)),
    };
    _ = ScreenToClient(hwnd, &p);
    return p;
}

fn packPoint(p: Point) isize {
    return (@as(isize, @as(i16, @truncate(p.y))) << 16) |
        @as(isize, @as(u16, @bitCast(@as(i16, @truncate(p.x)))));
}

test "every region has the hit code the system expects, and the owned ones are the same set" {
    const all = @typeInfo(types.Hit).@"enum".field_values;
    inline for (all) |value| {
        const hit: types.Hit = @fromBackingInt(@intCast(value));
        const code = hitCode(hit);
        // a region the app lists is answered with a code this file also carries back
        try std.testing.expectEqual(hit != .client, ownsHit(@intCast(code)));
    }
    try std.testing.expectEqual(@as(isize, 2), hitCode(.caption));
    try std.testing.expectEqual(@as(isize, 9), hitCode(.button_max)); // HTMAXBUTTON: the snap-layouts flyout
    try std.testing.expectEqual(@as(isize, 17), hitCode(.resize_se));
}

test "a packed screen point keeps negative coordinates (a monitor left of the primary)" {
    const p = Point{ .x = -1200, .y = 40 };
    const lp = packPoint(p);
    try std.testing.expectEqual(@as(i16, -1200), @as(i16, @truncate(lp)));
    try std.testing.expectEqual(@as(i16, 40), @as(i16, @truncate(lp >> 16)));
}

// ---------------------------------------------------------------- the Win32 vocabulary

const WndProc = *const fn (?HWND, u32, usize, isize) callconv(.winapi) isize;
const Point = extern struct { x: i32, y: i32 };
const Rect = extern struct { left: i32, top: i32, right: i32, bottom: i32 };
const Margins = extern struct { left: i32, right: i32, top: i32, bottom: i32 };
const NcCalcSizeParams = extern struct { rgrc: [3]Rect, lppos: ?*anyopaque };
const TrackMouseEventStruct = extern struct { cb: u32, flags: u32, hwnd: ?HWND, hover: u32 };

const gwl_style: i32 = -16;
const gwlp_wndproc: i32 = -4;
const ws_popup: usize = 0x80000000;
const ws_caption: usize = 0x00C00000;
const ws_sysmenu: usize = 0x00080000;
const ws_thickframe: usize = 0x00040000;
const ws_minimizebox: usize = 0x00020000;
const ws_maximizebox: usize = 0x00010000;
const swp_nosize: u32 = 0x0001;
const swp_nomove: u32 = 0x0002;
const swp_nozorder: u32 = 0x0004;
const swp_noactivate: u32 = 0x0010;
const swp_framechanged: u32 = 0x0020;
const sm_cxsizeframe: i32 = 32;
const sm_cxpaddedborder: i32 = 92;
const tme_leave: u32 = 0x2;
const tme_nonclient: u32 = 0x10;

const wm_setcursor: u32 = 0x0020;
const wm_ncdestroy: u32 = 0x0082;
const wm_nccalcsize: u32 = 0x0083;
const wm_nchittest: u32 = 0x0084;
const wm_ncmousemove: u32 = 0x00A0;
const wm_nclbuttondown: u32 = 0x00A1;
const wm_nclbuttonup: u32 = 0x00A2;
const wm_nclbuttondblclk: u32 = 0x00A3;
const wm_ncmouseleave: u32 = 0x02A2;

const ht_client = 1;
const ht_caption = 2;
const ht_minbutton = 8;
const ht_maxbutton = 9;
const ht_left = 10;
const ht_right = 11;
const ht_top = 12;
const ht_topleft = 13;
const ht_topright = 14;
const ht_bottom = 15;
const ht_bottomleft = 16;
const ht_bottomright = 17;
const ht_close = 20;

extern "user32" fn SetPropW(hwnd: HWND, name: [*:0]const u16, data: ?*anyopaque) callconv(.winapi) i32;
extern "user32" fn GetPropW(hwnd: HWND, name: [*:0]const u16) callconv(.winapi) ?*anyopaque;
extern "user32" fn RemovePropW(hwnd: HWND, name: [*:0]const u16) callconv(.winapi) ?*anyopaque;
extern "user32" fn GetWindowLongPtrW(hwnd: HWND, index: i32) callconv(.winapi) isize;
extern "user32" fn SetWindowLongPtrW(hwnd: HWND, index: i32, value: isize) callconv(.winapi) isize;
extern "user32" fn SetWindowPos(
    hwnd: HWND,
    after: ?HWND,
    x: i32,
    y: i32,
    w: i32,
    h: i32,
    flags: u32,
) callconv(.winapi) i32;
extern "user32" fn CallWindowProcW(
    proc: WndProc,
    hwnd: HWND,
    msg: u32,
    wparam: usize,
    lparam: isize,
) callconv(.winapi) isize;
extern "user32" fn DefWindowProcW(hwnd: HWND, msg: u32, wparam: usize, lparam: isize) callconv(.winapi) isize;
extern "user32" fn ScreenToClient(hwnd: HWND, p: *Point) callconv(.winapi) i32;
extern "user32" fn SetCapture(hwnd: HWND) callconv(.winapi) ?HWND;
extern "user32" fn ReleaseCapture() callconv(.winapi) i32;
extern "user32" fn GetCursorPos(p: *Point) callconv(.winapi) i32;
extern "user32" fn GetWindowRect(hwnd: HWND, r: *Rect) callconv(.winapi) i32;
extern "user32" fn GetClientRect(hwnd: HWND, r: *Rect) callconv(.winapi) i32;
extern "user32" fn GetDpiForWindow(hwnd: HWND) callconv(.winapi) u32;
extern "user32" fn GetSystemMetricsForDpi(index: i32, dpi: u32) callconv(.winapi) i32;
extern "user32" fn TrackMouseEvent(t: *TrackMouseEventStruct) callconv(.winapi) i32;
extern "dwmapi" fn DwmExtendFrameIntoClientArea(hwnd: HWND, m: *const Margins) callconv(.winapi) i32;
