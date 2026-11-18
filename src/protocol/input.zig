//! What the player did, as the protocol says it. These are the protocol's own types: this module imports
//! nothing from `gfx`, and the key vocabulary is spelled the same as `gfx.Key` so the bridge between
//! them is a name for a name.
//!
//! Input is what the player did, not what it means: a game wants key releases and an editor ignores them, so
//! the host sends every key as it happened and keeps only its own chords for itself.

/// A key by position or role, not by the character it types (typing arrives as `Text`). A key this vocabulary
/// has no name for is `unknown`.
pub const Key = enum {
    a,
    b,
    c,
    d,
    e,
    f,
    g,
    h,
    i,
    j,
    k,
    l,
    m,
    n,
    o,
    p,
    q,
    r,
    s,
    t,
    u,
    v,
    w,
    x,
    y,
    z,
    /// The number row (not the keypad), by position.
    n0,
    n1,
    n2,
    n3,
    n4,
    n5,
    n6,
    n7,
    n8,
    n9,
    f1,
    f2,
    f3,
    f4,
    f5,
    f6,
    f7,
    f8,
    f9,
    f10,
    f11,
    f12,
    space,
    enter,
    tab,
    escape,
    backspace,
    delete,
    insert,
    left,
    right,
    up,
    down,
    home,
    end,
    page_up,
    page_down,
    minus,
    equal,
    comma,
    kp_add,
    kp_subtract,
    /// A press of Shift, Ctrl, Alt or Super on its own.
    shift,
    ctrl,
    alt,
    super,
    unknown,
};

/// The modifiers held when the key or the click happened.
pub const Mods = struct {
    ctrl: bool = false,
    shift: bool = false,
    alt: bool = false,
    super: bool = false,
};

/// What a key did: went down, repeated while held, or came up.
pub const Action = enum { press, repeat, release };

/// A key event: the key, which of `Action` it is, and the modifiers held at the time.
pub const KeyPress = struct {
    key: Key,
    action: Action = .press,
    mods: Mods = .{},
};

/// Typed text. A key that types (`a`, `e`) is followed by the text it types: `from_key` says this text is
/// that one, so a tool that takes the key does not take the text twice, and a tool that takes text can drop
/// the key.
pub const Text = struct {
    /// UTF-8, borrowed.
    utf8: []const u8,
    from_key: bool = false,
};

/// Which mouse button was clicked.
pub const Button = enum { left, right, middle };

/// Which part of a mouse gesture a `Click` is. A tool that only wants clicks acts on `press` and ignores the
/// rest; one that selects with the mouse starts on `press`, follows `drag` (the pointer moved to another cell
/// with the button still down) and ends on `release` (where it let go).
pub const Phase = enum { press, drag, release };

/// A press on a cell of the tool's own picture (the host has translated the position into the pane's cells).
pub const Click = struct {
    /// Where, as the picture counts it: a row, and a byte offset into that row's text (what a text tool
    /// wants), and the cell column (what a tool that is itself a grid wants). The tool never counts cells;
    /// the host does.
    row: u16,
    offset: u32 = 0,
    col: u16 = 0,
    button: Button = .left,
    mods: Mods = .{},
    /// `press` unless the host is following a gesture: then the later events of the same press are `drag` and
    /// `release`, with the cell they happened on (clamped to the picture, so a drag past an edge arrives on
    /// the edge row or column).
    phase: Phase = .press,
};

/// One thing the player did.
pub const Input = union(enum) {
    key: KeyPress,
    text: Text,
    click: Click,
    /// Rows; negative is back or up (what the host sends for a wheel turned up).
    scroll: i32,
};

test "a key press is a press with no modifiers unless said" {
    const std = @import("std");
    const k: KeyPress = .{ .key = .left };
    try std.testing.expectEqual(Action.press, k.action);
    try std.testing.expect(!k.mods.ctrl and !k.mods.shift and !k.mods.alt and !k.mods.super);
}

test "key names round-trip, so a bridge can map by name" {
    const std = @import("std");
    for (std.enums.values(Key)) |k| {
        try std.testing.expectEqual(k, std.meta.stringToEnum(Key, @tagName(k)).?);
    }
    try std.testing.expectEqual(Key.unknown, std.meta.stringToEnum(Key, "unknown").?);
    try std.testing.expect(std.meta.stringToEnum(Key, "nonsense") == null);
}
