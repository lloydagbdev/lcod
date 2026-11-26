//! Pure: who a key is for while a terminal pane has the focus, and what bytes a key or a character sends to the program. The table is in
//! `docs/design-terminal.md`; the tests (`term_keys_test.zig`) are the specification.
const std = @import("std");
const gris = @import("gris");

pub const Decision = enum {
    /// The program gets it (its bytes are `encodeKey`'s, or the text event that follows).
    program,
    /// lcod's own key: handled as in a file pane.
    editor,
    /// Ctrl+Shift+Delete: locks or unlocks the pane. Never sent, locked or not.
    toggle_lock,
    /// Ctrl+Shift+V.
    paste,
    /// Ctrl+Shift+C: the selection, to the clipboard (Ctrl+C stays the program's).
    copy,
};

pub fn route(key: gris.Key, mods: gris.Mods, locked: bool) Decision {
    // The two keys that mean the same thing locked or not.
    if (mods.ctrl and mods.shift) {
        if (key == .delete) return .toggle_lock;
        if (key == .v) return .paste;
        if (key == .c) return .copy;
    }
    if (locked) return .program;

    // The chords and pane keys lcod owns while the pane is unlocked.
    if (mods.alt and !mods.ctrl) {
        switch (key) {
            .k, .w, .left, .right, .up, .down, .n1, .n2, .n3 => return .editor,
            else => {},
        }
    }
    // The text size keys: Ctrl with `+`, `-` or `0` (and the keypad's own add and subtract).
    if (mods.ctrl and !mods.alt) {
        switch (key) {
            .n0, .minus, .equal, .kp_add, .kp_subtract => return .editor,
            else => {},
        }
    }
    return .program;
}

/// What a key press sends, or null when it sends nothing of its own (a letter without Ctrl or Alt: its text event does the job).
/// `app_cursor`: the program asked for application cursor keys. `char`: what the key types unshifted on the user's layout (0 when unknown).
pub fn encodeKey(buf: *[16]u8, key: gris.Key, mods: gris.Mods, app_cursor: bool, char: u21) ?[]const u8 {
    // xterm's modifier parameter: 1 + Shift, + 2 for Alt, + 4 for Ctrl.
    const m: u8 = 1 + @as(u8, @intFromBool(mods.shift)) + 2 * @as(u8, @intFromBool(mods.alt)) + 4 * @as(u8, @intFromBool(mods.ctrl));
    const plain = m == 1;

    // Keys that are a letter after CSI (SS3 in application cursor mode).
    const final: ?u8 = switch (key) {
        .up => 'A',
        .down => 'B',
        .right => 'C',
        .left => 'D',
        .home => 'H',
        .end => 'F',
        else => null,
    };
    if (final) |c| {
        if (!plain) return std.fmt.bufPrint(buf, "\x1b[1;{d}{c}", .{ m, c }) catch null;
        return std.fmt.bufPrint(buf, "\x1b{c}{c}", .{ @as(u8, if (app_cursor) 'O' else '['), c }) catch null;
    }

    // Keys that are a number then `~`.
    const tilde: ?u8 = switch (key) {
        .insert => 2,
        .delete => 3,
        .page_up => 5,
        .page_down => 6,
        .f5 => 15,
        .f6 => 17,
        .f7 => 18,
        .f8 => 19,
        .f9 => 20,
        .f10 => 21,
        .f11 => 23,
        .f12 => 24,
        else => null,
    };
    if (tilde) |n| {
        if (!plain) return std.fmt.bufPrint(buf, "\x1b[{d};{d}~", .{ n, m }) catch null;
        return std.fmt.bufPrint(buf, "\x1b[{d}~", .{n}) catch null;
    }

    // F1..F4.
    const ss3: ?u8 = switch (key) {
        .f1 => 'P',
        .f2 => 'Q',
        .f3 => 'R',
        .f4 => 'S',
        else => null,
    };
    if (ss3) |c| {
        if (!plain) return std.fmt.bufPrint(buf, "\x1b[1;{d}{c}", .{ m, c }) catch null;
        return std.fmt.bufPrint(buf, "\x1bO{c}", .{c}) catch null;
    }

    // Shift+Tab is its own sequence (CSI Z), not Tab with a modifier.
    if (key == .tab and mods.shift) return "\x1b[Z";

    // Single bytes; Alt puts an Escape in front.
    const byte: ?u8 = switch (key) {
        .enter => '\r',
        .tab => '\t',
        .backspace => if (mods.ctrl) 0x08 else 0x7f,
        .escape => 0x1b,
        .space => if (mods.ctrl) 0 else null,
        else => ctrlLetter(key, mods) orelse ctrlChar(mods, char),
    };
    // Alt with a printable key is Meta: Escape, then the character, upper-cased when Shift is held.
    if (byte == null and mods.alt and !mods.ctrl and !mods.super) {
        const c: u21 = if (letterIndex(key)) |i|
            @as(u21, 'a') + i - @as(u21, if (mods.shift) 32 else 0)
        else if (char >= 33 and char < 127) char else 0;
        if (c == 0) return null;
        buf[0] = 0x1b;
        buf[1] = @intCast(c);
        return buf[0..2];
    }
    const b = byte orelse return null;
    if (mods.alt) {
        buf[0] = 0x1b;
        buf[1] = b;
        return buf[0..2];
    }
    buf[0] = b;
    return buf[0..1];
}

/// A typed character as UTF-8; null for a control code (its key has its own code above) and for what is not a codepoint.
pub fn encodeText(buf: *[4]u8, cp: u21) ?[]const u8 {
    if (cp < 32 or cp == 127) return null;
    const n = std.unicode.utf8Encode(cp, buf) catch return null;
    return buf[0..n];
}

/// The letter keys, 0..25 as Ctrl+A..Ctrl+Z ask for them; null for every other key.
fn letterIndex(key: gris.Key) ?u8 {
    return switch (key) {
        .a => 0,
        .b => 1,
        .c => 2,
        .d => 3,
        .e => 4,
        .f => 5,
        .g => 6,
        .h => 7,
        .i => 8,
        .j => 9,
        .k => 10,
        .l => 11,
        .m => 12,
        .n => 13,
        .o => 14,
        .p => 15,
        .q => 16,
        .r => 17,
        .s => 18,
        .t => 19,
        .u => 20,
        .v => 21,
        .w => 22,
        .x => 23,
        .y => 24,
        .z => 25,
        else => null,
    };
}

/// Ctrl+A .. Ctrl+Z are the control codes 1..26.
fn ctrlLetter(key: gris.Key, mods: gris.Mods) ?u8 {
    if (!mods.ctrl) return null;
    const i = letterIndex(key) orelse return null;
    return i + 1;
}

/// Ctrl with punctuation or a digit, as xterm sends it: Ctrl+[ is Escape, Ctrl+\ ] ^ _ are 0x1c..0x1f, Ctrl+/ and
/// Ctrl+- are 0x1f, Ctrl+2 is NUL, Ctrl+3..7 are 0x1b..0x1f and Ctrl+8 is DEL.
fn ctrlChar(mods: gris.Mods, char: u21) ?u8 {
    if (!mods.ctrl) return null;
    return switch (char) {
        '@', '2' => 0x00,
        '[', '3' => 0x1b,
        '\\', '4' => 0x1c,
        ']', '5' => 0x1d,
        '^', '6' => 0x1e,
        '_', '/', '-', '7' => 0x1f,
        '8' => 0x7f,
        else => null,
    };
}
