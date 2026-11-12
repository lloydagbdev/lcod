//! What the loop hands the app about input: typed events and the pointer. The pointer applies the
//! window's button events one at a time, each at its own time and place, so a press and a release that
//! both happen inside one frame (a touchpad tap) are both seen, and a double click is told from two
//! slow clicks.
const std = @import("std");
const keys = @import("keys.zig");
const Rect = @import("../geom.zig").Rect;

const Key = keys.Key;
const Mods = keys.Mods;
const Action = keys.Action;
const MouseButton = keys.MouseButton;

/// A key event: the key by position, its modifiers, which of `Action` it is, and the character it
/// types when it does.
pub const KeyEvent = struct {
    key: Key,
    mods: Mods,
    action: Action,
    /// What this key types on the user's layout, unshifted, when it types a printable character (`-`, `+`,
    /// `;`); 0 otherwise. `key` names the key by its US-QWERTY *position*, so on another layout it is not
    /// the key's character: bind punctuation shortcuts to `char`.
    char: u21 = 0,
};

/// What the window reports, one value per event. Typed and ready to switch on.
pub const Input = union(enum) {
    key: KeyEvent,
    /// Committed text, one codepoint (a composition in progress is not reported here).
    text: u21,
    scroll: struct { x: f32, y: f32, mods: Mods },
    button: struct { button: MouseButton, pressed: bool, x: f32, y: f32, mods: Mods },
    focus: bool,
    /// The user asked to close this window (close button, window manager). Nothing closes it until the app
    /// destroys the window.
    close,
};

/// The edges of one mouse button in one frame; `down` is its level.
pub const Button = struct { down: bool = false, pressed: bool = false, released: bool = false };

/// The pointer's position, button states, click count and motion for the current frame.
pub const Pointer = struct {
    /// Position in logical pixels, window coordinates.
    x: f32 = 0,
    y: f32 = 0,
    left: Button = .{},
    right: Button = .{},
    middle: Button = .{},
    /// On a frame where the left button went down: 1 single click, 2 double, 3 or more triple. Else 0.
    clicks: u8 = 0,
    /// Where the left button last went down and up (valid on the frame of the edge).
    press_x: f32 = 0,
    press_y: f32 = 0,
    release_x: f32 = 0,
    release_y: f32 = 0,
    /// The position changed since the previous frame. This is raw motion: it is also true on the frame a
    /// button goes down if the pointer arrived on that same frame. To tell a drag from a click use
    /// `tools.Drag`, which measures travel from the press.
    moved: bool = false,
    /// Multi-click bookkeeping for `applyButton`.
    /// @internal
    multi: MultiClick = .{},

    /// Max seconds between presses to count as a multi-click, and the pointer travel allowed between them.
    pub const click_interval: f64 = 0.4;
    /// How far (logical pixels) a press may move and still count as the same multi-click.
    pub const click_slop: f32 = 4;

    /// @internal
    pub const MultiClick = struct { last_press: f64 = -1e9, x: f32 = 0, y: f32 = 0, count: u8 = 0 };

    // ---- for the loop ----

    /// Forgets last frame's edges. Call once per frame before applying its events.
    pub fn beginFrame(self: *Pointer) void {
        self.left.pressed = false;
        self.left.released = false;
        self.right.pressed = false;
        self.right.released = false;
        self.middle.pressed = false;
        self.middle.released = false;
        self.clicks = 0;
        self.moved = false;
    }

    /// Sets the position and notes raw motion; the loop calls it once per frame before applying the events.
    pub fn moveTo(self: *Pointer, x: f32, y: f32) void {
        if (x != self.x or y != self.y) self.moved = true;
        self.x = x;
        self.y = y;
    }

    /// One button event at (x, y) and time `t` (seconds).
    pub fn applyButton(self: *Pointer, which: MouseButton, pressed: bool, x: f32, y: f32, t: f64) void {
        const b = switch (which) {
            .left => &self.left,
            .right => &self.right,
            .middle => &self.middle,
            .other => return,
        };
        b.down = pressed;
        if (pressed) b.pressed = true else b.released = true;
        if (which != .left) return;
        const m = &self.multi;
        if (pressed) {
            const near = @abs(x - m.x) <= click_slop and @abs(y - m.y) <= click_slop;
            m.count = if (t - m.last_press <= click_interval and near and m.count > 0) m.count +| 1 else 1;
            m.last_press = t;
            m.x = x;
            m.y = y;
            self.clicks = m.count;
            self.press_x = x;
            self.press_y = y;
        } else {
            self.release_x = x;
            self.release_y = y;
        }
    }

    // ---- for apps ----

    /// Whether the pointer is inside `r`.
    pub fn over(self: Pointer, r: Rect) bool {
        return r.contains(self.x, self.y);
    }

    /// A left click that began and ended in `r` finished on this frame.
    pub fn clickedIn(self: Pointer, r: Rect) bool {
        return self.left.released and
            r.contains(self.press_x, self.press_y) and
            r.contains(self.release_x, self.release_y);
    }

    /// The left button went down on this frame inside `r`.
    pub fn pressedIn(self: Pointer, r: Rect) bool {
        return self.left.pressed and r.contains(self.press_x, self.press_y);
    }
};

test "a press and a release inside one frame are both seen" {
    var p: Pointer = .{};
    p.beginFrame();
    p.applyButton(.left, true, 5, 5, 0.0);
    p.applyButton(.left, false, 5, 5, 0.0);
    try std.testing.expect(p.left.pressed and p.left.released and !p.left.down);
    try std.testing.expectEqual(@as(u8, 1), p.clicks);
    p.beginFrame(); // an idle frame: no edges
    try std.testing.expect(!p.left.pressed and !p.left.released and p.clicks == 0);
}

test "a second click in time and place is a double click, a slow or far one is not" {
    var p: Pointer = .{};
    p.beginFrame();
    p.applyButton(.left, true, 5, 5, 0.0);
    p.applyButton(.left, false, 5, 5, 0.05);
    p.beginFrame();
    p.applyButton(.left, true, 6, 5, 0.2);
    try std.testing.expectEqual(@as(u8, 2), p.clicks);
    p.applyButton(.left, false, 6, 5, 0.25);
    p.beginFrame();
    p.applyButton(.left, true, 6, 5, 5.0); // long after: a new single click
    try std.testing.expectEqual(@as(u8, 1), p.clicks);
    p.applyButton(.left, false, 6, 5, 5.05);
    p.beginFrame();
    p.applyButton(.left, true, 60, 50, 5.1); // soon, but far away
    try std.testing.expectEqual(@as(u8, 1), p.clicks);
}

test "a burst after a held first tap still counts both presses" {
    var p: Pointer = .{};
    p.beginFrame();
    p.applyButton(.left, true, 5, 5, 0.0); // held (a touchpad's tap-and-drag)
    try std.testing.expect(p.left.down and p.clicks == 1);
    p.beginFrame();
    try std.testing.expect(p.left.down and !p.left.pressed); // still held, no edge
    p.applyButton(.left, false, 5, 5, 0.30);
    p.applyButton(.left, true, 5, 5, 0.32);
    p.applyButton(.left, false, 5, 5, 0.33);
    try std.testing.expect(p.left.pressed and p.left.released and !p.left.down);
    try std.testing.expectEqual(@as(u8, 2), p.clicks);
}

test "clickedIn needs the press and the release in the rectangle" {
    const r: Rect = .{ .x = 0, .y = 0, .w = 10, .h = 10 };
    var p: Pointer = .{};
    p.beginFrame();
    p.applyButton(.left, true, 5, 5, 0);
    p.applyButton(.left, false, 6, 6, 0.1);
    try std.testing.expect(p.clickedIn(r));
    p.beginFrame();
    p.applyButton(.left, true, 5, 5, 1);
    p.applyButton(.left, false, 50, 5, 1.1); // dragged off before the release
    try std.testing.expect(!p.clickedIn(r));
}

test "right and middle have edges and no click count" {
    var p: Pointer = .{};
    p.beginFrame();
    p.applyButton(.middle, true, 1, 1, 0);
    try std.testing.expect(p.middle.pressed and p.middle.down and p.clicks == 0);
    p.applyButton(.other, true, 1, 1, 0); // ignored
    try std.testing.expect(!p.left.down and !p.right.down);
}

test "moved is raw motion: true on the frame a button goes down if the pointer arrived on it" {
    var p: Pointer = .{};
    p.beginFrame();
    p.moveTo(10, 10);
    p.applyButton(.left, true, 10, 10, 0);
    try std.testing.expect(p.moved and p.left.pressed); // why a drag test must not use `moved` alone
}
