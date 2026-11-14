//! What a window hands out: the events of a turn and the frame that carries them. Plain values.
const keys = @import("input/keys.zig");
const geom = @import("geom.zig");

pub const Key = keys.Key;
pub const Mods = keys.Mods;
pub const Action = keys.Action;
pub const MouseButton = keys.MouseButton;
pub const Cursor = keys.Cursor;

/// Composition in progress (an input method has not committed yet). `text` is valid for the frame.
pub const Preedit = struct { text: []const u8, cursor: u32 };

/// What the window reported, one value per event. Positions are logical pixels, origin top-left.
pub const Event = union(enum) {
    /// The user asked to close. Nothing closes until the app calls `Window.close`.
    close,
    /// `key` names the key by its US-QWERTY position, so on another layout it is not the key's character; bind
    /// shortcuts for punctuation to `char`: what the key types on the user's layout, unshifted, or 0 when it
    /// does not type a printable character.
    key: struct { key: Key, mods: Mods, action: Action, char: u21 = 0 },
    /// Committed text, one codepoint. Composition in progress is `.preedit`; null means it ended.
    text: u21,
    preedit: ?Preedit,
    button: struct { button: MouseButton, pressed: bool, pos: geom.Point, mods: Mods },
    scroll: struct { delta: geom.Point, mods: Mods },
    focus: bool,
};

/// Why a frame was handed out.
pub const Reason = struct {
    input: bool = false,
    expose: bool = false,
    resize: bool = false,
    requested: bool = false,
    timer: bool = false,
    woken: bool = false,

    pub fn any(r: Reason) bool {
        return r.input or r.expose or r.resize or r.requested or r.timer or r.woken;
    }
};

/// What one turn of the loop hands out: values only, nothing to call.
pub const Frame = struct {
    /// Valid until the next `nextFrame`.
    events: []const Event,
    /// The window in logical pixels, origin top-left.
    bounds: geom.Rect,
    /// Device pixels per logical pixel.
    scale: f32,
    /// The pointer, or null when it is outside the window. Buttons and wheel are events; position is state.
    pointer: ?geom.Point,
    reason: Reason,
};
