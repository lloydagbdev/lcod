//! Ported from the author's fcod (`src/services/program.zig`).
//! program: whether a program can be started, checked before a spawn. A program that is not installed fails in the
//! child, after the fork: Zig's spawn then returns the error without reaping the child, which stays behind as a zombie
//! of fcod until fcod exits. Checking first means no child is made for a program that is not there.
const std = @import("std");
const builtin = @import("builtin");

/// Whether `name` (a bare program name, looked up on PATH, or a path) can be run. Without an environment, or on Windows
/// (where the spawn tries the extensions itself), nothing is checked and the spawn decides.
pub fn available(io: std.Io, name: []const u8, environ: ?*const std.process.Environ.Map) bool {
    if (builtin.os.tag == .windows) return true;
    const dir = std.Io.Dir.cwd();
    if (std.mem.indexOfScalar(u8, name, '/') != null) return access(io, dir, name);
    const env = environ orelse return true;
    const path = env.get("PATH") orelse return true;
    var it = std.mem.tokenizeScalar(u8, path, ':');
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    while (it.next()) |d| {
        const probe = std.fmt.bufPrint(&buf, "{s}/{s}", .{ d, name }) catch continue;
        if (access(io, dir, probe)) return true;
    }
    return false;
}

fn access(io: std.Io, dir: std.Io.Dir, path: []const u8) bool {
    dir.access(io, path, .{ .execute = true }) catch return false;
    return true;
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

test "a program on PATH is available, one that is not is not, and a path is checked as it is" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    try env.put("PATH", "/nonexistent-dir-for-test:/bin:/usr/bin");
    try testing.expect(available(testing.io, "sh", &env));
    try testing.expect(!available(testing.io, "definitely-not-a-program-xyz", &env));
    try testing.expect(available(testing.io, "/bin/sh", &env));
    try testing.expect(!available(testing.io, "/nonexistent-dir-for-test/sh", &env));
}

test "without an environment nothing is checked: the spawn decides" {
    try testing.expect(available(testing.io, "definitely-not-a-program-xyz", null));
}
