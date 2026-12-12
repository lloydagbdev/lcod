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

/// How a file differs from the last commit (`status`). Staged and unstaged changes are not told apart: the editor does not stage.
pub const Status = enum { modified, added, deleted, renamed, untracked, conflicted };

/// One entry of `status`: a path relative to the project's root, `/` separated (owned), and what changed about it.
pub const ChangedFile = struct {
    path: []u8,
    status: Status,
};

/// The most of `git status --porcelain=v1 -z` to read. A tree with more changed paths than this is a checkout in trouble,
/// not something a picker can use: the last list stays rather than the editor eating memory for it.
pub const max_status_bytes = 8 * 1024 * 1024;

/// Calls `freeChangedFiles`.
pub fn freeChangedFiles(gpa: std.mem.Allocator, files: []ChangedFile) void {
    for (files) |f| gpa.free(f.path);
    gpa.free(files);
}

/// The working tree's changed files, `git status --porcelain=v1 -z -uall` run in the repository (the same short process as `headBase`,
/// with the same environment: nothing may wait for a password). Ignored files never appear; untracked files inside an untracked directory
/// appear one by one (`-uall`); a rename is the new path; `-z` leaves names with spaces, quotes or accents as they are. Paths are relative
/// to `project_root` (which is the repository or a directory inside it) and `/` separated; that is what a picker of the project's files wants.
/// Null when git cannot run or fails (not an error the user sees), and the caller keeps what it had. The caller frees the entries with
/// `freeChangedFiles`.
pub fn status(gpa: std.mem.Allocator, io: std.Io, repo: gitdir.Repo, project_root: []const u8) !?[]ChangedFile {
    var env = try childEnvironment(gpa);
    defer if (env) |*map| map.deinit();
    const res = std.process.run(gpa, io, .{
        .argv = &.{ "git", "-C", repo.root, "status", "--porcelain=v1", "-z", "-uall" },
        .stdout_limit = .limited(max_status_bytes),
        .stderr_limit = .limited(max_stderr_bytes),
        .environ_map = if (env) |*map| map else null,
    }) catch return null;
    defer gpa.free(res.stderr);
    switch (res.term) {
        .exited => |code| {
            if (code != 0) {
                gpa.free(res.stdout);
                return null;
            }
        },
        else => {
            gpa.free(res.stdout);
            return null;
        },
    }
    defer gpa.free(res.stdout);
    return try parseStatus(gpa, res.stdout, repo.root, project_root);
}

/// Reads the `-z` records of `git status --porcelain=v1`: `XY <path>\0`, and for a rename or a copy, the new path and then the
/// old one, both NUL terminated. Keeps the entries under `project_root` (relative to it, with `/`), and sorts them by path's bytes.
fn parseStatus(gpa: std.mem.Allocator, data: []const u8, repo_root: []const u8, project_root: []const u8) ![]ChangedFile {
    const prefix = try projectPrefix(gpa, repo_root, project_root);
    defer if (prefix) |p| gpa.free(p);

    var out: std.ArrayList(ChangedFile) = .empty;
    errdefer {
        for (out.items) |f| gpa.free(f.path);
        out.deinit(gpa);
    }
    var i: usize = 0;
    while (i < data.len) {
        const nul = std.mem.indexOfScalarPos(u8, data, i, 0) orelse data.len;
        const rec = data[i..nul];
        i = if (nul < data.len) nul + 1 else data.len;
        if (rec.len < 4) continue; // `XY <path>`: a shorter record is not one git writes
        const x = rec[0];
        const y = rec[1];
        const path = rec[3..];
        // A rename or a copy names its old path in the next record, which is not an entry of its own.
        if (x == 'R' or y == 'R' or x == 'C' or y == 'C') {
            if (i < data.len) {
                const old_nul = std.mem.indexOfScalarPos(u8, data, i, 0) orelse data.len;
                i = if (old_nul < data.len) old_nul + 1 else data.len;
            }
        }
        const rel = if (prefix) |p| blk: {
            if (!std.mem.startsWith(u8, path, p)) continue;
            break :blk path[p.len..];
        } else path;
        if (rel.len == 0) continue;
        const copy = try gpa.dupe(u8, rel);
        errdefer gpa.free(copy);
        try out.append(gpa, .{ .path = copy, .status = statusOf(x, y) });
    }
    std.mem.sort(ChangedFile, out.items, {}, lessThanPath);
    return try out.toOwnedSlice(gpa);
}

/// `project_root` relative to the repository root, with `/` and a trailing `/`; null when they are the same (no prefix to strip) or,
/// as `gitdir.find` never gives, when the project is not inside the repository.
fn projectPrefix(gpa: std.mem.Allocator, repo_root: []const u8, project_root: []const u8) !?[]u8 {
    if (std.mem.eql(u8, repo_root, project_root)) return null;
    if (!std.mem.startsWith(u8, project_root, repo_root)) return null;
    if (project_root.len <= repo_root.len or !std.fs.path.isSep(project_root[repo_root.len])) return null;
    const rel = project_root[repo_root.len + 1 ..];
    if (rel.len == 0) return null;
    const p = try gpa.alloc(u8, rel.len + 1);
    for (rel, 0..) |c, j| p[j] = if (c == '\\') '/' else c;
    p[rel.len] = '/';
    return p;
}

/// The two columns of `-z` status for one path. An unmerged path is `U` in either column, or `AA`/`DD` (both added, both deleted);
/// a copy (`C`) is a new path like an addition; anything not named here is a modification.
fn statusOf(x: u8, y: u8) Status {
    if (x == '?' and y == '?') return .untracked;
    if (x == 'U' or y == 'U' or (x == 'A' and y == 'A') or (x == 'D' and y == 'D')) return .conflicted;
    if (x == 'R' or y == 'R') return .renamed;
    if (x == 'D' or y == 'D') return .deleted;
    if (x == 'A' or x == 'C' or y == 'A') return .added;
    return .modified;
}

fn lessThanPath(_: void, a: ChangedFile, b: ChangedFile) bool {
    return std.mem.lessThan(u8, a.path, b.path);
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

test "parseStatus: sorted, the new path of a rename, spaces and accents kept, and a project inside the repository" {
    const gpa = testing.allocator;
    // XY <path>, NUL separated; a rename is the new path and then the old one
    const raw = " M a.txt\x00 D b.txt\x00?? sub dir/c d\u{e9}.txt\x00R  z.txt\x00a.txt\x00";
    {
        const list = try parseStatus(gpa, raw, "/repo", "/repo");
        defer freeChangedFiles(gpa, list);
        try testing.expectEqual(@as(usize, 4), list.len);
        try testing.expectEqualStrings("a.txt", list[0].path);
        try testing.expectEqual(Status.modified, list[0].status);
        try testing.expectEqualStrings("b.txt", list[1].path);
        try testing.expectEqual(Status.deleted, list[1].status);
        try testing.expectEqualStrings("sub dir/c d\u{e9}.txt", list[2].path);
        try testing.expectEqual(Status.untracked, list[2].status);
        try testing.expectEqualStrings("z.txt", list[3].path);
        try testing.expectEqual(Status.renamed, list[3].status);
    }
    {
        // the project is `src`, inside the repository: only its files, relative to it
        const list = try parseStatus(gpa, " M src/x.zig\x00 M other.zig\x00?? src/new.zig\x00", "/repo", "/repo/src");
        defer freeChangedFiles(gpa, list);
        try testing.expectEqual(@as(usize, 2), list.len);
        try testing.expectEqualStrings("new.zig", list[0].path);
        try testing.expectEqual(Status.untracked, list[0].status);
        try testing.expectEqualStrings("x.zig", list[1].path);
        try testing.expectEqual(Status.modified, list[1].status);
    }
}

test "parseStatus: staged additions, conflicts, copies and worktree-only changes" {
    const gpa = testing.allocator;
    const raw = "A  n.txt\x00UU u.txt\x00AA both.txt\x00C  c.txt\x00orig.txt\x00 m m.txt\x00 M w.txt\x00";
    const list = try parseStatus(gpa, raw, "/r", "/r");
    defer freeChangedFiles(gpa, list);
    try testing.expectEqual(@as(usize, 6), list.len);
    const want = [_]struct { path: []const u8, status: Status }{
        .{ .path = "both.txt", .status = .conflicted },
        .{ .path = "c.txt", .status = .added },
        .{ .path = "m.txt", .status = .modified },
        .{ .path = "n.txt", .status = .added },
        .{ .path = "u.txt", .status = .conflicted },
        .{ .path = "w.txt", .status = .modified },
    };
    for (list, want) |got, w| {
        try testing.expectEqualStrings(w.path, got.path);
        try testing.expectEqual(w.status, got.status);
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
