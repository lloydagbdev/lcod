//! The vocabulary of input: keys, modifiers, buttons, cursor shapes. Plain values with no platform in
//! them. The window backends produce these, the app consumes them.

/// One keyboard key, named by its US-QWERTY *position* (windowing vocabulary, not editor commands).
/// Letters exist for modifier chords (`Ctrl+S`); committed text arrives as `Input.text`. The set is
/// deliberately partial: extend it when an app needs another key, not speculatively.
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
    /// A press of Shift, Ctrl, Alt or Super on its own, either side.
    shift,
    ctrl,
    alt,
    super,
    /// A key this layer has no name for.
    unknown,
};

/// The modifier keys held when an event happened.
pub const Mods = struct {
    ctrl: bool = false,
    shift: bool = false,
    alt: bool = false,
    super: bool = false,
};

/// What a key did: went down, repeated while held, or came up.
pub const Action = enum { press, repeat, release };

/// Which mouse button an event is about; `other` is one this layer does not name.
pub const MouseButton = enum { left, right, middle, other };

/// The mouse cursor shapes every platform can show (the standard system cursors). A shape a system does
/// not have shows the default arrow.
pub const Cursor = enum {
    default,
    pointer,
    text,
    crosshair,
    resize_h,
    resize_v,
    move,
    not_allowed,
    resize_nwse,
    resize_nesw,
};
