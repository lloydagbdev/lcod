//! Pure: who a key is for while a terminal pane has the focus, and what bytes a key or a character sends to the program. The table is in
//! `docs/design-terminal.md`; the tests (`term_keys_test.zig`) are the specification.
const std = @import("std");
const gris = @import("gris");

pub const Decision = enum {
    /// The program gets it (its bytes are `encodeKey`'s, or the text event that follows).
    program,
    /// lcod's own key: handled as in a file pane.
    editor,
    /// Ctrl+Shift+Delete: unlocks. Never sent, locked or not.
    unlock,
    /// Ctrl+Shift+V.
    paste,
};

pub fn route(key: gris.Key, mods: gris.Mods, locked: bool) Decision {
    _ = key;
    _ = mods;
    _ = locked;
    @panic("TODO");
}

/// What a key press sends, or null when it sends nothing of its own (a letter without Ctrl or Alt: its text event does the job).
/// `app_cursor`: the program asked for application cursor keys. `char`: what the key types unshifted on the user's layout (0 when unknown).
pub fn encodeKey(buf: *[16]u8, key: gris.Key, mods: gris.Mods, app_cursor: bool, char: u21) ?[]const u8 {
    _ = buf;
    _ = key;
    _ = mods;
    _ = app_cursor;
    _ = char;
    @panic("TODO");
}

/// A typed character as UTF-8; null for a control code (its key has its own code above) and for what is not a codepoint.
pub fn encodeText(buf: *[4]u8, cp: u21) ?[]const u8 {
    _ = buf;
    _ = cp;
    @panic("TODO");
}
