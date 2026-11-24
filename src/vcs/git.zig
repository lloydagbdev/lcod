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

/// Who last changed a line, from `git blame --porcelain` (`parseBlame`, `blameLine`).
pub const Blame = struct {
    /// The first 8 hex digits of the commit; `not_committed` when the line is not in any commit (the file on disk has it, `HEAD` does not).
    commit: [8]u8,
    /// The author's name and the first line of the commit's message (owned). For a line not committed the author is git's own
    /// `Not Committed Yet`.
    author: []u8,
    summary: []u8,
    /// When the author made the commit: seconds since the Unix epoch (0 when the output had none).
    time: i64,

    pub const not_committed: [8]u8 = "00000000".*;

    pub fn committed(b: Blame) bool {
        return !std.mem.eql(u8, &b.commit, &not_committed);
    }

    pub fn deinit(b: *Blame, gpa: std.mem.Allocator) void {
        gpa.free(b.author);
        gpa.free(b.summary);
        b.* = undefined;
    }
};

/// The most of `git blame --porcelain -L n,n` to read: one line's record is a few hundred bytes; a message of many kilobytes is not a summary.
pub const max_blame_bytes = 64 * 1024;

/// The longest author name or summary kept (bytes); a longer one is cut on a codepoint boundary.
pub const max_blame_field = 200;

/// Reads the record `git blame --porcelain` gives for one line: the first line is `<40 hex> <orig line> <final line> <count>`, then headers (`author X`,
/// `author-time N`, `summary S`, ...), then the line's text after a tab. Takes the commit's first 8 hex digits, `author`, `author-time` and `summary`
/// (each cut to `max_blame_field`). Null when the text is not such a record (no hash on the first line, or no `author` header). Any bytes in: no panic.
/// A missing `summary` is empty and a missing or unreadable `author-time` is 0.
pub fn parseBlame(gpa: std.mem.Allocator, porcelain: []const u8) !?Blame {
    var lines = std.mem.splitScalar(u8, porcelain, '\n');
    const head = lines.next() orelse return null;
    if (head.len < 40) return null;
    for (head[0..40]) |c| {
        if (!std.ascii.isHex(c)) return null;
    }
    if (head.len > 40 and head[40] != ' ') return null;

    var author: ?[]const u8 = null;
    var summary: []const u8 = "";
    var time: i64 = 0;
    while (lines.next()) |raw| {
        const line = if (raw.len > 0 and raw[raw.len - 1] == '\r') raw[0 .. raw.len - 1] else raw;
        if (line.len == 0) continue;
        if (line[0] == '\t') break; // the line's own text: the headers are done
        if (std.mem.startsWith(u8, line, "author ")) {
            author = line["author ".len..];
        } else if (std.mem.startsWith(u8, line, "author-time ")) {
            time = std.fmt.parseInt(i64, line["author-time ".len..], 10) catch 0;
        } else if (std.mem.startsWith(u8, line, "summary ")) {
            summary = line["summary ".len..];
        }
    }
    const name = author orelse return null;

    const author_copy = try gpa.dupe(u8, cutBlameField(name));
    errdefer gpa.free(author_copy);
    const summary_copy = try gpa.dupe(u8, cutBlameField(summary));
    return .{
        .commit = head[0..8].*,
        .author = author_copy,
        .summary = summary_copy,
        .time = time,
    };
}

/// A blame field cut to `max_blame_field` bytes on a codepoint boundary (bytes that are not UTF-8 are shortened until the rest is).
fn cutBlameField(s: []const u8) []const u8 {
    if (s.len <= max_blame_field) return s;
    var n: usize = max_blame_field;
    while (n > 0 and !std.unicode.utf8ValidateSlice(s[0..n])) n -= 1;
    return s[0..n];
}

/// What `git blame --porcelain -L <line>,<line> -- <relpath>` says of one line of the file on disk, run in `repo.root` (the same short process and
/// environment as `headBase`). `line` is 0-based; `relpath` is relative to `repo.root`, written with `/`. Null when there is no answer: git is
/// missing or failed, the file is not tracked, the line is past the end of the file. Never an error because of git: only out of memory.
/// The caller frees the result with `Blame.deinit`.
pub fn blameLine(gpa: std.mem.Allocator, io: std.Io, repo: gitdir.Repo, relpath: []const u8, line: usize) !?Blame {
    const n = std.math.add(usize, line, 1) catch return null;
    const range = try std.fmt.allocPrint(gpa, "-L {d},{d}", .{ n, n });
    defer gpa.free(range);
    var env = try childEnvironment(gpa);
    defer if (env) |*map| map.deinit();
    const res = std.process.run(gpa, io, .{
        .argv = &.{ "git", "-C", repo.root, "blame", "--porcelain", range, "--", relpath },
        .stdout_limit = .limited(max_blame_bytes),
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
    return parseBlame(gpa, res.stdout);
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

test "parseBlame: the commit, the author, the time and the summary of a committed line" {
    const raw =
        "a1b2c3d4e5f60718293a4b5c6d7e8f9012345678 1 1 1\n" ++
        "author Ada Lovelace\nauthor-mail <ada@example.com>\nauthor-time 1700000000\nauthor-tz +0100\n" ++
        "committer Someone Else\ncommitter-mail <s@example.com>\ncommitter-time 1700000999\ncommitter-tz +0100\n" ++
        "summary first commit\nprevious 0123456789abcdef0123456789abcdef01234567 a.txt\nfilename a.txt\n\tone\n";
    var b = (try parseBlame(testing.allocator, raw)).?;
    defer b.deinit(testing.allocator);
    try testing.expectEqualStrings("a1b2c3d4", &b.commit);
    try testing.expect(b.committed());
    try testing.expectEqualStrings("Ada Lovelace", b.author); // the author, not the committer
    try testing.expectEqualStrings("first commit", b.summary);
    try testing.expectEqual(@as(i64, 1700000000), b.time); // author-time, not committer-time
}

test "parseBlame: a line not committed yet, and a record with no summary or time" {
    const gpa = testing.allocator;
    const zeros = "0000000000000000000000000000000000000000 2 2 1\nauthor Not Committed Yet\nauthor-time 1700000000\nsummary Version of a.txt from a.txt\nfilename a.txt\n\ttwoX\n";
    {
        var b = (try parseBlame(gpa, zeros)).?;
        defer b.deinit(gpa);
        try testing.expect(!b.committed());
        try testing.expectEqualStrings("Not Committed Yet", b.author);
    }
    {
        var b = (try parseBlame(gpa, "a1b2c3d4e5f60718293a4b5c6d7e8f9012345678 1 1 1\nauthor X\nauthor-time soon\nfilename a.txt\n\tone\n")).?;
        defer b.deinit(gpa);
        try testing.expectEqualStrings("X", b.author);
        try testing.expectEqualStrings("", b.summary);
        try testing.expectEqual(@as(i64, 0), b.time);
    }
}

test "parseBlame: not a record is null; hostile bytes and long fields do not panic or overflow" {
    const gpa = testing.allocator;
    try testing.expect((try parseBlame(gpa, "")) == null);
    try testing.expect((try parseBlame(gpa, "fatal: no such path a.txt in HEAD\n")) == null);
    try testing.expect((try parseBlame(gpa, "a1b2c3d4e5f60718293a4b5c6d7e8f9012345678 1 1 1\nfilename a.txt\n\tone\n")) == null); // no author
    try testing.expect((try parseBlame(gpa, "\x00\xff\xfe\n\n\n")) == null);
    var long: std.ArrayList(u8) = .empty;
    defer long.deinit(gpa);
    try long.appendSlice(gpa, "a1b2c3d4e5f60718293a4b5c6d7e8f9012345678 1 1 1\nauthor ");
    for (0..300) |_| try long.appendSlice(gpa, "\u{e9}");
    try long.appendSlice(gpa, "\nauthor-time 5\nsummary ");
    try long.appendNTimes(gpa, 's', 5000);
    try long.appendSlice(gpa, "\n\tx\n");
    var b = (try parseBlame(gpa, long.items)).?;
    defer b.deinit(gpa);
    try testing.expect(b.author.len <= max_blame_field and std.unicode.utf8ValidateSlice(b.author)); // cut on a codepoint boundary
    try testing.expectEqual(@as(usize, max_blame_field), b.summary.len);
    // an invalid name is kept as bytes, not refused
    var raw: [96]u8 = undefined;
    const text = std.fmt.bufPrint(&raw, "a1b2c3d4e5f60718293a4b5c6d7e8f9012345678 1 1 1\nauthor \xff\xfe\nsummary s\n", .{}) catch unreachable;
    var c = (try parseBlame(gpa, text)).?;
    defer c.deinit(gpa);
    try testing.expectEqualStrings("\xff\xfe", c.author);
}

test "blameLine: the commit that last changed the line, in a real repository (skipped when git cannot run)" {
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", gpa);
    defer gpa.free(root);
    const run = struct {
        fn git(dir: []const u8, argv: []const []const u8) !void {
            var full: [16][]const u8 = undefined;
            full[0] = "git";
            @memcpy(full[1 .. 1 + argv.len], argv);
            const res = std.process.run(testing.allocator, testing.io, .{ .argv = full[0 .. 1 + argv.len], .cwd = .{ .path = dir } }) catch return error.SkipZigTest;
            defer testing.allocator.free(res.stdout);
            defer testing.allocator.free(res.stderr);
            switch (res.term) {
                .exited => |c| if (c != 0) return error.SkipZigTest,
                else => return error.SkipZigTest,
            }
        }
    }.git;
    const ident = [_][]const u8{ "-c", "user.name=Ada", "-c", "user.email=ada@example.com", "-c", "commit.gpgsign=false" };
    try run(root, &.{ "init", "-q" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.txt", .data = "one\ntwo\nthree\n" });
    try run(root, &.{ "add", "." });
    try run(root, &(ident ++ [_][]const u8{ "commit", "-q", "-m", "first" }));
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.txt", .data = "one\nTWO\nthree\n" });
    try run(root, &.{ "add", "." });
    try run(root, &(ident ++ [_][]const u8{ "commit", "-q", "-m", "second" }));
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.txt", .data = "one\nTWO\nthree\nfour\n" }); // line 4 is not committed
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "new.txt", .data = "x\n" }); // not tracked

    var repo = (try gitdir.find(gpa, testing.io, root)) orelse return error.SkipZigTest;
    defer repo.deinit(gpa);
    {
        var b = (try blameLine(gpa, testing.io, repo, "a.txt", 0)).?;
        defer b.deinit(gpa);
        try testing.expectEqualStrings("first", b.summary);
        try testing.expectEqualStrings("Ada", b.author);
        try testing.expect(b.committed() and b.time > 1_600_000_000);
    }
    {
        var b = (try blameLine(gpa, testing.io, repo, "a.txt", 1)).?;
        defer b.deinit(gpa);
        try testing.expectEqualStrings("second", b.summary);
    }
    {
        var b = (try blameLine(gpa, testing.io, repo, "a.txt", 3)).?;
        defer b.deinit(gpa);
        try testing.expect(!b.committed());
    }
    try testing.expect((try blameLine(gpa, testing.io, repo, "a.txt", 99)) == null); // past the end
    try testing.expect((try blameLine(gpa, testing.io, repo, "new.txt", 0)) == null); // not tracked
    try testing.expect((try blameLine(gpa, testing.io, repo, "no/such.txt", 0)) == null);
}
