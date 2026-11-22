//! Ported from the author's fcod.
//! program: whether a program can be started, checked before a spawn. A program that is not installed fails in the
//! child, after the fork: Zig's spawn then returns the error without reaping the child, which stays behind as a zombie
//! until this process exits. Checking first means no child is made for a program that is not there.
const std = @import("std");
const builtin = @import("builtin");

/// Whether `name` (a bare program name, looked up on PATH, or a path) can be run. Without an environment, or on Windows
/// (where the spawn tries the extensions itself), nothing is checked and the spawn decides.
pub fn available(io: std.Io, name: []const u8, environ: ?*const std.process.Environ.Map) bool {
    if (builtin.os.tag == .windows) return true;
    const path = if (environ) |env| env.get("PATH") else null;
    return availableIn(io, name, path) orelse true;
}

/// `available` from a known PATH, without a whole environment: null when it cannot be told (no PATH, or Windows, where the
/// spawn tries the extensions itself), otherwise whether `name` is there. A name with a `/` is a path, checked whatever the
/// PATH. Only `access` calls: no process is started.
pub fn availableIn(io: std.Io, name: []const u8, path: ?[]const u8) ?bool {
    if (builtin.os.tag == .windows) return null;
    const dir = std.Io.Dir.cwd();
    if (std.mem.indexOfScalar(u8, name, '/') != null) return access(io, dir, name);
    const search = path orelse return null;
    var it = std.mem.tokenizeScalar(u8, search, ':');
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

/// Where a program is: the first match, and how many more there are behind it on the `PATH`.
pub const Where = struct {
    /// The path of the program that would run (a `PATH` entry, a slash and the name; or the name itself when it has a slash), allocated; null when there is none.
    first: ?[]u8,
    /// Further matches in other `PATH` entries (a name with a slash has none).
    others: usize,

    pub fn deinit(self: Where, gpa: std.mem.Allocator) void {
        if (self.first) |f| gpa.free(f);
    }
};

/// Looks for `name` as `available` does, but says where: a name with a `/` is itself when it can be run (`others` 0); else each entry of `path` (split at `:`; an empty entry is skipped)
/// in order: the first that has an executable `name` is `first`, each later one adds to `others` (the same entry twice counts once). Null `first` for no `PATH`, no match and on
/// Windows (the spawn tries the extensions itself, nothing is said). Only `access` calls: nothing is started.
pub fn whereIs(gpa: std.mem.Allocator, io: std.Io, name: []const u8, path: ?[]const u8) std.mem.Allocator.Error!Where {
    if (builtin.os.tag == .windows) return .{ .first = null, .others = 0 };
    const dir = std.Io.Dir.cwd();
    if (std.mem.indexOfScalar(u8, name, '/') != null) {
        // a name with a slash is a path: it is itself when it can be run, whatever the PATH
        if (!access(io, dir, name)) return .{ .first = null, .others = 0 };
        return .{ .first = try gpa.dupe(u8, name), .others = 0 };
    }
    const search = path orelse return .{ .first = null, .others = 0 };
    var first: ?[]u8 = null;
    errdefer if (first) |f| gpa.free(f);
    var others: usize = 0;
    // The entries that already gave a match: the same entry twice on the PATH is the same program, not a second one.
    var matched: std.ArrayListUnmanaged([]const u8) = .empty;
    defer matched.deinit(gpa);
    var it = std.mem.splitScalar(u8, search, ':');
    while (it.next()) |entry| {
        if (entry.len == 0) continue; // an empty entry is not a folder to run from
        const probe = try std.fmt.allocPrint(gpa, "{s}/{s}", .{ entry, name });
        defer gpa.free(probe);
        if (!access(io, dir, probe)) continue;
        if (first == null) {
            first = try gpa.dupe(u8, probe);
            try matched.append(gpa, entry);
            continue;
        }
        var seen = false;
        for (matched.items) |e| {
            if (std.mem.eql(u8, e, entry)) {
                seen = true;
                break;
            }
        }
        if (seen) continue;
        try matched.append(gpa, entry);
        others += 1;
    }
    return .{ .first = first, .others = others };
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

test "availableIn says nothing without a PATH, and a path is checked whatever the PATH" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    try testing.expectEqual(@as(?bool, null), availableIn(testing.io, "sh", null));
    try testing.expectEqual(@as(?bool, null), availableIn(testing.io, "definitely-not-a-program-xyz", null));
    try testing.expectEqual(@as(?bool, true), availableIn(testing.io, "sh", "/nonexistent-dir-for-test:/bin:/usr/bin"));
    try testing.expectEqual(@as(?bool, false), availableIn(testing.io, "definitely-not-a-program-xyz", "/bin:/usr/bin"));
    // a name with a slash is a path: it does not need a PATH
    try testing.expectEqual(@as(?bool, true), availableIn(testing.io, "/bin/sh", null));
    try testing.expectEqual(@as(?bool, false), availableIn(testing.io, "/nonexistent-dir-for-test/sh", null));
}

test "whereIs: the first match and how many are behind it; entries twice, empty ones and files that cannot be run do not count" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ "a", "b", "c", "d" }) |d| try tmp.dir.createDirPath(testing.io, d);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a/tool", .data = "#!/bin/sh\n", .flags = .{ .permissions = .fromMode(0o755) } });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "b/tool", .data = "#!/bin/sh\n", .flags = .{ .permissions = .fromMode(0o755) } });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "c/tool", .data = "not runnable\n", .flags = .{ .permissions = .fromMode(0o644) } });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "d/tool", .data = "#!/bin/sh\n", .flags = .{ .permissions = .fromMode(0o755) } });
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(root);
    const path = try std.fmt.allocPrint(testing.allocator, "{s}/nothing::{s}/a:{s}/c:{s}/b:{s}/a:{s}/d", .{ root, root, root, root, root, root });
    defer testing.allocator.free(path);

    const w = try whereIs(testing.allocator, testing.io, "tool", path);
    defer w.deinit(testing.allocator);
    const want = try std.fmt.allocPrint(testing.allocator, "{s}/a/tool", .{root});
    defer testing.allocator.free(want);
    try testing.expectEqualStrings(want, w.first.?);
    try testing.expectEqual(@as(usize, 2), w.others); // b and d; c cannot be run and the second a is the first again

    const none = try whereIs(testing.allocator, testing.io, "no-such-tool", path);
    defer none.deinit(testing.allocator);
    try testing.expect(none.first == null);
    try testing.expectEqual(@as(usize, 0), none.others);

    const no_path = try whereIs(testing.allocator, testing.io, "tool", null);
    try testing.expect(no_path.first == null);

    const abs = try std.fmt.allocPrint(testing.allocator, "{s}/b/tool", .{root});
    defer testing.allocator.free(abs);
    const direct = try whereIs(testing.allocator, testing.io, abs, path); // a name with a slash is itself, whatever the PATH
    defer direct.deinit(testing.allocator);
    try testing.expectEqualStrings(abs, direct.first.?);
    try testing.expectEqual(@as(usize, 0), direct.others);
    const missing = try whereIs(testing.allocator, testing.io, "/no/such/dir/tool", path);
    try testing.expect(missing.first == null);
}
