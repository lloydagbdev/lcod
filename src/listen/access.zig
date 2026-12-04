//! What an agent may see of the editor. A buffer that is not shared does not exist for a peer: it is not listed, it has no events, and asking for it is answered as for a buffer
//! that is not open, so its id cannot be probed. A buffer is shared when its file is inside the project root and is not one that keeps a secret by its name, or when it has no
//! file (the user's own typing). The rule is one function so the ops and the event sequence cannot disagree.
const std = @import("std");
const editor = @import("editor");

/// Files a peer that feeds a model should not carry off unasked: a secret kept in a file by its name. A floor, not a promise: it keeps the obvious ones out, and a project that
/// keeps secrets elsewhere is not helped by it. A buffer on this list is listed (the peer can see it is open) and never read.
const secret_names = [_][]const u8{ ".netrc", ".pgpass", "id_rsa", "id_dsa", "id_ecdsa", "id_ed25519" };
const secret_suffixes = [_][]const u8{ ".pem", ".key", ".p12", ".pfx" };

/// Where a file is, as a peer is told: relative to the root when it is inside it, as it is otherwise.
pub fn displayPath(rt: *const editor.Runtime, abs: []const u8) struct { path: []const u8, inside: bool } {
    const root = rt.root;
    if (abs.len > root.len and std.mem.startsWith(u8, abs, root) and (abs[root.len] == '/' or abs[root.len] == '\\')) {
        return .{ .path = abs[root.len + 1 ..], .inside = true };
    }
    return .{ .path = abs, .inside = false };
}

fn baseName(path: []const u8) []const u8 {
    const at = std.mem.lastIndexOfAny(u8, path, "/\\") orelse return path;
    return path[at + 1 ..];
}

/// Whether a buffer is shared with peers: its file is inside the root and is not one that keeps a secret. A buffer with no file (untitled) is the user's typing, and shared.
pub fn readable(rt: *const editor.Runtime, path: ?[]const u8) bool {
    const abs = path orelse return true;
    const shown = displayPath(rt, abs);
    if (!shown.inside) return false;
    const name = baseName(abs);
    if (std.mem.eql(u8, name, ".env") or std.mem.startsWith(u8, name, ".env.")) return false;
    for (secret_names) |n| {
        if (std.mem.eql(u8, name, n)) return false;
    }
    for (secret_suffixes) |suffix| {
        if (std.mem.endsWith(u8, name, suffix)) return false;
    }
    return true;
}

/// Whether a name a peer gave itself may be shown to the user (in the status bar, the list of who is attached): valid UTF-8, and no control character, so that it cannot move
/// a terminal's cursor, change its colours or set its title. A name is only a label: it is shown, never trusted.
pub fn displayable(name: []const u8) bool {
    if (!std.unicode.utf8ValidateSlice(name)) return false;
    var it = (std.unicode.Utf8View.init(name) catch return false).iterator();
    while (it.nextCodepoint()) |cp| {
        if (cp < 0x20 or cp == 0x7f or (cp >= 0x80 and cp <= 0x9f)) return false;
    }
    return true;
}
