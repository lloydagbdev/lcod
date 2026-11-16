//! The committed version of a file, asked of the `git` program (the objects may be packed, so there is no reading them from files). One short
//! process per call; the caller decides when (opening and saving a file, not on every key).
const std = @import("std");
const builtin = @import("builtin");
const gitdir = @import("gitdir.zig");

/// More than this many bytes of committed text and the file is not compared (it is not source code, or it is too big for a line diff).
pub const max_base_bytes = 4 * 1024 * 1024;

pub const Base = union(enum) {
    /// The text of the file in the last commit (`HEAD`); owned.
    text: []u8,
    /// The file is not in the last commit: a new file, or a repository with no commit yet.
    untracked,
    /// There is no answer: `git` is not installed or failed in some other way, or the committed file is bigger than `max_base_bytes`.
    unavailable,

    pub fn deinit(b: *Base, gpa: std.mem.Allocator) void {
        switch (b.*) {
            .text => |t| gpa.free(t),
            else => {},
        }
        b.* = undefined;
    }
};

/// What `git show HEAD:<relpath>` gives, run in `repo.root`. `relpath` is relative to `repo.root` and written with `/`. Exit status 0 is
/// `.text`; a path that is not in `HEAD` (and a repository without a `HEAD` commit) is `.untracked`; every other failure (the program missing,
/// another exit status, too much output) is `.unavailable`. Never an error because of git: only out of memory.
pub fn headBase(gpa: std.mem.Allocator, io: std.Io, repo: gitdir.Repo, relpath: []const u8) !Base {
    const spec = try std.fmt.allocPrint(gpa, "HEAD:{s}", .{relpath});
    defer gpa.free(spec);
    var env = try childEnvironment(gpa);
    defer if (env) |*map| map.deinit();
    const res = std.process.run(gpa, io, .{
        .argv = &.{ "git", "-C", repo.root, "show", spec },
        // The limit, not the size of the output, is what keeps a huge committed file out of memory: `run` stops reading at it.
        .stdout_limit = .limited(max_base_bytes),
        .stderr_limit = .limited(max_stderr_bytes),
        .environ_map = if (env) |*map| map else null,
    }) catch return .unavailable;
    switch (res.term) {
        .exited => |code| {
            if (code == 0) {
                gpa.free(res.stderr);
                return .{ .text = res.stdout };
            }
            defer gpa.free(res.stdout);
            defer gpa.free(res.stderr);
            return if (saysUntracked(res.stderr)) .untracked else .unavailable;
        },
        else => {
            gpa.free(res.stdout);
            gpa.free(res.stderr);
            return .unavailable;
        },
    }
}

/// The most of git's error output to look at; a message about a path is one short line.
const max_stderr_bytes = 8 * 1024;

/// What git says when the path is not in `HEAD`, or when `HEAD` itself is not there yet (no commit in the repository).
const untracked_messages = [_][]const u8{
    "exists on disk, but not in",
    "does not exist in",
    "invalid object name",
    "bad revision",
    "unknown revision",
    "ambiguous argument",
};

fn saysUntracked(stderr: []const u8) bool {
    for (untracked_messages) |needle| {
        if (std.mem.indexOf(u8, stderr, needle) != null) return true;
    }
    return false;
}

/// The child's environment: the process's own, plus `LC_ALL=C` (so git's messages are the English that `saysUntracked` looks for) and
/// `GIT_TERMINAL_PROMPT=0` (nothing may wait for a password). Null when the process environment cannot be read from here: the child then
/// inherits it, which is better than handing git an empty environment.
fn childEnvironment(gpa: std.mem.Allocator) std.mem.Allocator.Error!?std.process.Environ.Map {
    if (comptime !processEnvironmentReadable()) return null;
    var map = std.process.Environ.Map.init(gpa);
    errdefer map.deinit();
    try copyProcessEnvironment(&map);
    try map.put("LC_ALL", "C");
    try map.put("GIT_TERMINAL_PROMPT", "0");
    return map;
}

/// Whether the process's environment is reachable as the C `environ` array (it is with libc on the systems git runs on; Windows keeps it
/// behind the process's own parameters, and there is no way to it from here).
fn processEnvironmentReadable() bool {
    if (!builtin.link_libc) return false;
    return switch (builtin.os.tag) {
        .windows, .wasi, .emscripten, .freestanding, .other => false,
        else => true,
    };
}

fn copyProcessEnvironment(map: *std.process.Environ.Map) std.mem.Allocator.Error!void {
    var i: usize = 0;
    while (std.c.environ[i] != null) : (i += 1) {
        const entry = std.mem.span(std.c.environ[i].?);
        const eq = std.mem.indexOfScalar(u8, entry, '=') orelse continue;
        if (eq == 0) continue; // an empty name is not one `put` accepts
        try map.put(entry[0..eq], entry[eq + 1 ..]);
    }
}

const testing = std.testing;

/// Runs `git` in `dir`; false when git is not there or the command fails (a test that needs git is then skipped).
fn gitOk(dir: []const u8, argv: []const []const u8) bool {
    var full: [16][]const u8 = undefined;
    full[0] = "git";
    @memcpy(full[1 .. 1 + argv.len], argv);
    const res = std.process.run(testing.allocator, testing.io, .{ .argv = full[0 .. 1 + argv.len], .cwd = .{ .path = dir } }) catch return false;
    defer testing.allocator.free(res.stdout);
    defer testing.allocator.free(res.stderr);
    return switch (res.term) {
        .exited => |c| c == 0,
        else => false,
    };
}

test "headBase: the committed text, not the working file; new files are untracked; a subdirectory path works" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(root);
    if (!gitOk(root, &.{ "init", "-q" })) return error.SkipZigTest;
    try tmp.dir.createDirPath(testing.io, "sub");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.txt", .data = "one\ntwo\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "sub/b.txt", .data = "bee\n" });
    var repo = (try gitdir.find(testing.allocator, testing.io, root)).?;
    defer repo.deinit(testing.allocator);

    // no commit yet: nothing is in HEAD
    {
        var b = try headBase(testing.allocator, testing.io, repo, "a.txt");
        defer b.deinit(testing.allocator);
        try testing.expect(b == .untracked);
    }

    if (!gitOk(root, &.{ "add", "." })) return error.SkipZigTest;
    if (!gitOk(root, &.{ "-c", "user.name=t", "-c", "user.email=t@example.com", "-c", "commit.gpgsign=false", "commit", "-q", "-m", "first" })) return error.SkipZigTest;
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.txt", .data = "one\nTWO\nthree\n" }); // the working file changes, the commit does not
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "new.txt", .data = "new\n" });

    {
        var b = try headBase(testing.allocator, testing.io, repo, "a.txt");
        defer b.deinit(testing.allocator);
        try testing.expectEqualStrings("one\ntwo\n", b.text);
    }
    {
        var b = try headBase(testing.allocator, testing.io, repo, "sub/b.txt");
        defer b.deinit(testing.allocator);
        try testing.expectEqualStrings("bee\n", b.text);
    }
    {
        var b = try headBase(testing.allocator, testing.io, repo, "new.txt");
        defer b.deinit(testing.allocator);
        try testing.expect(b == .untracked);
    }
    {
        var b = try headBase(testing.allocator, testing.io, repo, "no/such/file.txt");
        defer b.deinit(testing.allocator);
        try testing.expect(b == .untracked);
    }
}

test "headBase: a committed file over the limit is unavailable, and so is a repository whose git cannot run" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(root);
    if (!gitOk(root, &.{ "init", "-q" })) return error.SkipZigTest;
    const big = try testing.allocator.alloc(u8, max_base_bytes + 1);
    defer testing.allocator.free(big);
    @memset(big, 'x');
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "big.txt", .data = big });
    if (!gitOk(root, &.{ "add", "." })) return error.SkipZigTest;
    if (!gitOk(root, &.{ "-c", "user.name=t", "-c", "user.email=t@example.com", "-c", "commit.gpgsign=false", "commit", "-q", "-m", "big" })) return error.SkipZigTest;
    var repo = (try gitdir.find(testing.allocator, testing.io, root)).?;
    defer repo.deinit(testing.allocator);
    var b = try headBase(testing.allocator, testing.io, repo, "big.txt");
    defer b.deinit(testing.allocator);
    try testing.expect(b == .unavailable);

    // a "repository" that is not one: git fails, and that is `unavailable`, not an error
    var fake: gitdir.Repo = .{ .root = try testing.allocator.dupe(u8, "/nonexistent-dir-for-the-test"), .git_dir = try testing.allocator.dupe(u8, "/nonexistent-dir-for-the-test/.git") };
    defer fake.deinit(testing.allocator);
    var c = try headBase(testing.allocator, testing.io, fake, "a.txt");
    defer c.deinit(testing.allocator);
    try testing.expect(c == .unavailable);
}
