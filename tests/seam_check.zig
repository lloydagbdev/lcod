//! Keeps the seam clean. The hosts (and the keymap module, which is host code) talk to the editor through `editor.Runtime`
//! and what it hands out: commands in, a snapshot, events and lists out. They must not reach for the pieces underneath
//! (the buffer, the workspace, the storage), because those are what will change (a different storage, then a different
//! process). This fails when one of them does.
const std = @import("std");

const hosts = [_][]const u8{
    "src/tui/main.zig",
    "src/desktop/main.zig",
    "src/keymap/root.zig",
    "src/keymap/ui.zig",
    "src/keymap/picker.zig",
    "src/keymap/file_picker.zig",
    "src/keymap/prompt.zig",
    "src/listen/root.zig",
    "src/listen/hub.zig",
    "src/listen/ops.zig",
    "src/listen/payload.zig",
    "src/listen/conn.zig",
    "src/listen/transport.zig",
    "src/tui/listening.zig",
};

/// What a host may not mention. Each is a piece below the facade.
const forbidden = [_][]const u8{
    "editor.Buffer",
    "editor.BufferOf",
    "editor.Workspace",
    "editor.Text",
    "editor.GapText",
    "rt.ws",
    ".ws.",
    "current()",
};

/// Whether `line` has `token` as a whole name (`editor.Buffer` is a mention, `editor.BufferInfo` is not).
fn mentions(line: []const u8, token: []const u8) bool {
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, line, from, token)) |at| : (from = at + 1) {
        const after = at + token.len;
        const tail_is_name = after < line.len and (std.ascii.isAlphanumeric(line[after]) or line[after] == '_');
        const token_ends_in_name = std.ascii.isAlphanumeric(token[token.len - 1]);
        if (!(token_ends_in_name and tail_is_name)) return true;
    }
    return false;
}

test "hosts use the editor only through the runtime" {
    const gpa = std.testing.allocator;
    var failures: usize = 0;
    for (hosts) |path| {
        const source = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, path, gpa, .limited(4 << 20));
        defer gpa.free(source);
        var line_no: usize = 0;
        var lines = std.mem.splitScalar(u8, source, '\n');
        while (lines.next()) |line| {
            line_no += 1;
            if (std.mem.startsWith(u8, std.mem.trimStart(u8, line, " "), "//")) continue; // prose may name them
            for (forbidden) |token| {
                if (mentions(line, token)) {
                    std.debug.print("{s}:{d}: reaches below the runtime (`{s}`): {s}\n", .{ path, line_no, token, std.mem.trim(u8, line, " ") });
                    failures += 1;
                }
            }
        }
    }
    try std.testing.expectEqual(@as(usize, 0), failures);
}
