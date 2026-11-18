//! Writing a file so that a crash, a full disk or a failing source never leaves half of it: the text goes to a new file next to the target, is
//! flushed to disk, and then replaces the target in one step (`std.Io.File.Atomic`: an unnamed file linked or a named temporary one renamed). Either the
//! old file or the whole new one is there. `Runtime.write` is the one caller.
//!
//! - The target's own path is the one written: a symbolic link is followed (`realPathFileAlloc`), so the link stays a link and the file it points to
//!   is replaced. A target that does not exist yet is created (the permissions are the default for a new file).
//! - An existing target keeps its permissions (mode bits: an executable script stays executable). Its owner, its other hard links and extended
//!   attributes are not kept: the new file is a new file (said in the user guide).
//! - The temporary file is gone on every path, including errors (`Atomic.deinit`), and the target is not touched when anything before the replace fails.
//! - When no temporary file can be made next to the target (a folder that is not writable, a read-only file system) but the target itself can be written,
//!   the text is written in place, as before: a save that worked before must keep working. Any other error is returned.
//! - `source` is anything with `fn next(*Source) anyerror!?[]const u8` (the text is not one slice: it comes piece by piece, `Text.chunks`). An error from
//!   it is returned as it is, after the temporary file is removed.
const std = @import("std");

/// Writes everything `source` gives to `path` as described above. `path` is absolute or relative to the working directory.
pub fn write(io: std.Io, gpa: std.mem.Allocator, path: []const u8, source: anytype) !void {
    _ = .{ io, gpa, path, source };
    @panic("TODO");
}

const testing = std.testing;

/// A source over a fixed list of pieces.
const Parts = struct {
    pieces: []const []const u8,
    at: usize = 0,

    pub fn next(p: *Parts) anyerror!?[]const u8 {
        if (p.at >= p.pieces.len) return null;
        defer p.at += 1;
        return p.pieces[p.at];
    }
};

/// A source that gives one piece and then fails.
const Failing = struct {
    given: bool = false,

    pub fn next(f: *Failing) anyerror!?[]const u8 {
        if (f.given) return error.SourceFailed;
        f.given = true;
        return "half of ";
    }
};

fn pathIn(tmp: *testing.TmpDir, name: []const u8) ![]u8 {
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(root);
    return std.fs.path.join(testing.allocator, &.{ root, name });
}

fn readAll(tmp: *testing.TmpDir, name: []const u8) ![]u8 {
    return tmp.dir.readFileAlloc(testing.io, name, testing.allocator, .limited(1 << 20));
}

/// How many entries the folder has.
fn count(tmp: *testing.TmpDir) !usize {
    var n: usize = 0;
    var it = tmp.dir.iterate();
    while (try it.next(testing.io)) |_| n += 1;
    return n;
}

test "a new file is created with the pieces in order, and a shorter text replaces a longer one whole" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const path = try pathIn(&tmp, "a.txt");
    defer testing.allocator.free(path);
    var parts: Parts = .{ .pieces = &.{ "one ", "two ", "three" } };
    try write(testing.io, testing.allocator, path, &parts);
    const first = try readAll(&tmp, "a.txt");
    defer testing.allocator.free(first);
    try testing.expectEqualStrings("one two three", first);
    var shorter: Parts = .{ .pieces = &.{"x"} };
    try write(testing.io, testing.allocator, path, &shorter);
    const second = try readAll(&tmp, "a.txt");
    defer testing.allocator.free(second);
    try testing.expectEqualStrings("x", second);
    var empty: Parts = .{ .pieces = &.{} };
    try write(testing.io, testing.allocator, path, &empty);
    const third = try readAll(&tmp, "a.txt");
    defer testing.allocator.free(third);
    try testing.expectEqualStrings("", third);
}

test "nothing is left beside the file: no temporary file, on success" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const path = try pathIn(&tmp, "a.txt");
    defer testing.allocator.free(path);
    var parts: Parts = .{ .pieces = &.{"hello"} };
    try write(testing.io, testing.allocator, path, &parts);
    try testing.expectEqual(@as(usize, 1), try count(&tmp));
    var again: Parts = .{ .pieces = &.{"hello again"} };
    try write(testing.io, testing.allocator, path, &again);
    try testing.expectEqual(@as(usize, 1), try count(&tmp));
}

test "a source that fails leaves the old file as it was, and nothing beside it" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.txt", .data = "the old text" });
    const path = try pathIn(&tmp, "a.txt");
    defer testing.allocator.free(path);
    var failing: Failing = .{};
    try testing.expectError(error.SourceFailed, write(testing.io, testing.allocator, path, &failing));
    const kept = try readAll(&tmp, "a.txt");
    defer testing.allocator.free(kept);
    try testing.expectEqualStrings("the old text", kept);
    try testing.expectEqual(@as(usize, 1), try count(&tmp));
}

test "a failure on a file that does not exist yet creates nothing" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const path = try pathIn(&tmp, "new.txt");
    defer testing.allocator.free(path);
    var failing: Failing = .{};
    try testing.expectError(error.SourceFailed, write(testing.io, testing.allocator, path, &failing));
    try testing.expectEqual(@as(usize, 0), try count(&tmp));
}

test "a folder that does not exist is an error, and nothing is made" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const path = try pathIn(&tmp, "no/such/dir/a.txt");
    defer testing.allocator.free(path);
    var parts: Parts = .{ .pieces = &.{"x"} };
    try testing.expect(std.meta.isError(write(testing.io, testing.allocator, path, &parts)));
    try testing.expectEqual(@as(usize, 0), try count(&tmp));
}

test "the file's permissions are kept (an executable stays executable)" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "run.sh", .data = "#!/bin/sh\n", .flags = .{ .permissions = .fromMode(0o751) } });
    const path = try pathIn(&tmp, "run.sh");
    defer testing.allocator.free(path);
    var parts: Parts = .{ .pieces = &.{"#!/bin/sh\necho new\n"} };
    try write(testing.io, testing.allocator, path, &parts);
    const st = try tmp.dir.statFile(testing.io, "run.sh", .{});
    try testing.expectEqual(@as(std.posix.mode_t, 0o751), st.permissions.toMode() & 0o777);
    const text = try readAll(&tmp, "run.sh");
    defer testing.allocator.free(text);
    try testing.expectEqualStrings("#!/bin/sh\necho new\n", text);
}

test "the replacement is a new file: the inode changes, so a reader of the old one never sees a half-written one" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.txt", .data = "old" });
    const before = try tmp.dir.statFile(testing.io, "a.txt", .{});
    const path = try pathIn(&tmp, "a.txt");
    defer testing.allocator.free(path);
    var parts: Parts = .{ .pieces = &.{"new"} };
    try write(testing.io, testing.allocator, path, &parts);
    const after = try tmp.dir.statFile(testing.io, "a.txt", .{});
    try testing.expect(before.inode != after.inode);
}

test "a symbolic link stays a link, and the file it points to is the one replaced" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "real.txt", .data = "old" });
    try tmp.dir.symLink(testing.io, "real.txt", "link.txt", .{});
    const path = try pathIn(&tmp, "link.txt");
    defer testing.allocator.free(path);
    var parts: Parts = .{ .pieces = &.{"through the link"} };
    try write(testing.io, testing.allocator, path, &parts);
    var buf: [64]u8 = undefined;
    const n = try tmp.dir.readLink(testing.io, "link.txt", &buf); // still a link
    try testing.expectEqualStrings("real.txt", buf[0..n]);
    const text = try readAll(&tmp, "real.txt");
    defer testing.allocator.free(text);
    try testing.expectEqualStrings("through the link", text);
    try testing.expectEqual(@as(usize, 2), try count(&tmp));
}

test "a folder that cannot take a new file but a file in it can be written: the text is written in place" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.txt", .data = "old" });
    const path = try pathIn(&tmp, "a.txt");
    defer testing.allocator.free(path);
    try tmp.dir.setPermissions(testing.io, .fromMode(0o555)); // no new files in it (a process running as root is not stopped by this: the atomic way works then, and the result is the same)
    defer tmp.dir.setPermissions(testing.io, .fromMode(0o755)) catch {};
    var parts: Parts = .{ .pieces = &.{"in place"} };
    try write(testing.io, testing.allocator, path, &parts);
    const text = try readAll(&tmp, "a.txt");
    defer testing.allocator.free(text);
    try testing.expectEqualStrings("in place", text);
}
