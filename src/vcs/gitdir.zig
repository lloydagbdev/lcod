//! Where a git repository is and what is checked out, read from the files in `.git` (no process is started). `HEAD` says the branch (or, with a
//! detached head, the commit).
const std = @import("std");

pub const Repo = struct {
    /// The working tree's root: the directory that holds `.git`. Absolute; owned.
    root: []u8,
    /// The git directory, where `HEAD` is: `<root>/.git` or, when `.git` is a file (a linked worktree, a submodule), what it points to. Absolute; owned.
    git_dir: []u8,

    pub fn deinit(r: *Repo, gpa: std.mem.Allocator) void {
        gpa.free(r.root);
        gpa.free(r.git_dir);
        r.* = undefined;
    }
};

/// The repository that holds `start` (an absolute directory): `start` itself or the nearest directory above it that has a `.git`, either a
/// directory or a file `gitdir: <path>` (the path is relative to the file's directory, or absolute). Null when there is none, or when the
/// `.git` file is not of that form. Does not look at what is in `HEAD`.
pub fn find(gpa: std.mem.Allocator, io: std.Io, start: []const u8) !?Repo {
    // A normalized absolute start: `.git` paths are made out of it, so no `.` or `..` may survive into the answer.
    var dir: []u8 = try std.fs.path.resolveAlloc(gpa, &.{start});
    errdefer gpa.free(dir);
    while (true) {
        if (try gitDirAt(gpa, io, dir)) |git_dir| {
            errdefer gpa.free(git_dir);
            const root = try gpa.dupe(u8, dir);
            gpa.free(dir);
            return .{ .root = root, .git_dir = git_dir };
        }
        const parent = std.fs.path.dirname(dir) orelse {
            gpa.free(dir);
            return null;
        };
        const up = try gpa.dupe(u8, parent);
        gpa.free(dir);
        dir = up;
    }
}

/// The git directory of the repository rooted exactly at `dir`, or null when `dir` has no `.git` (or the `.git` file is not a gitdir).
fn gitDirAt(gpa: std.mem.Allocator, io: std.Io, dir: []const u8) !?[]u8 {
    const git_path = try std.fs.path.join(gpa, &.{ dir, ".git" });
    errdefer gpa.free(git_path);
    // A directory is the common case (and a submodule or a linked worktree has a file there instead).
    if (std.Io.Dir.cwd().openDir(io, git_path, .{})) |d| {
        d.close(io);
        return git_path;
    } else |_| {}
    const data = std.Io.Dir.cwd().readFileAlloc(io, git_path, gpa, .limited(max_git_file_bytes)) catch {
        gpa.free(git_path);
        return null;
    };
    defer gpa.free(data);
    defer gpa.free(git_path);
    const line = std.mem.trim(u8, data, " \t\r\n");
    if (!std.mem.startsWith(u8, line, "gitdir:")) return null;
    const target = std.mem.trim(u8, line["gitdir:".len..], " \t\r\n");
    if (target.len == 0) return null;
    // Relative to the directory of the `.git` file, which is `dir`; absolute paths go through as they are. Either way it is normalized.
    return try std.fs.path.resolveAlloc(gpa, &.{ dir, target });
}

/// The most bytes a `.git` file (two lines of text at most) or a `HEAD` is read from.
const max_git_file_bytes = 4096;

pub const Head = union(enum) {
    /// The checked-out branch, without `refs/heads/` (`feature/x`); owned.
    branch: []u8,
    /// A detached head: the first 7 characters of the commit; owned.
    detached: []u8,

    pub fn deinit(h: *Head, gpa: std.mem.Allocator) void {
        switch (h.*) {
            .branch, .detached => |s| gpa.free(s),
        }
        h.* = undefined;
    }

    /// What the status bar shows: the branch, or the short commit.
    pub fn label(h: Head) []const u8 {
        return switch (h) {
            .branch, .detached => |s| s,
        };
    }
};

/// What `<git_dir>/HEAD` says: `ref: refs/heads/<name>` is a branch (a `ref:` to something else, like `refs/remotes/...`, is the name after `refs/`
/// as it stands); a 40 or 64 digit hexadecimal number is a detached head. Surrounding whitespace is ignored. Null when the file is missing, empty
/// or none of that.
pub fn readHead(gpa: std.mem.Allocator, io: std.Io, repo: Repo) !?Head {
    const path = try std.fs.path.join(gpa, &.{ repo.git_dir, "HEAD" });
    defer gpa.free(path);
    const data = std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(max_git_file_bytes)) catch return null;
    defer gpa.free(data);
    const text = std.mem.trim(u8, data, " \t\r\n");
    if (std.mem.startsWith(u8, text, "ref:")) {
        const ref = std.mem.trim(u8, text["ref:".len..], " \t\r\n");
        if (!std.mem.startsWith(u8, ref, "refs/")) return null;
        var name = ref["refs/".len..];
        // A branch is `refs/heads/<name>`, shown without the `refs/heads/`; anything else keeps the name after `refs/`.
        if (std.mem.startsWith(u8, name, "heads/")) name = name["heads/".len..];
        if (name.len == 0) return null;
        return .{ .branch = try gpa.dupe(u8, name) };
    }
    if (text.len == 40 or text.len == 64) {
        for (text) |c| {
            if (!std.ascii.isHex(c)) return null;
        }
        return .{ .detached = try gpa.dupe(u8, text[0..7]) };
    }
    return null;
}

/// A number that changes when what is checked out changes: the modification time and size of `<git_dir>/HEAD`, of the loose ref file
/// `<common_dir>/refs/heads/<branch>` when `HEAD` is a branch, and of `<common_dir>/packed-refs`, combined. A commit on the current branch
/// leaves `HEAD` alone and rewrites the ref file, which is why `HEAD` is not enough. `common_dir` is the git dir itself, or what a linked
/// worktree's `<git_dir>/commondir` names (relative to the git dir, or absolute). A missing file counts as 0. No allocation; a path that does
/// not fit the fixed buffer is ignored, like a missing file.
pub fn headStamp(io: std.Io, repo: Repo) u64 {
    var stamp: u64 = 0;
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const head_path = joinInto(&path_buf, repo.git_dir, "HEAD") orelse return 0;
    stamp = combine(stamp, fileStamp(io, head_path));

    var head_buf: [max_git_file_bytes]u8 = undefined;
    const head_text = readSmall(io, head_path, &head_buf) orelse return stamp;

    var common_buf: [std.fs.max_path_bytes]u8 = undefined;
    const common = commonDir(io, repo, &common_buf);

    var rel_buf: [std.fs.max_path_bytes]u8 = undefined;
    if (std.mem.startsWith(u8, head_text, "ref: refs/heads/")) {
        const branch = std.mem.trim(u8, head_text["ref: refs/heads/".len..], " \t\r\n");
        if (branch.len > 0) {
            const rel = std.fmt.bufPrint(&rel_buf, "refs/heads/{s}", .{branch}) catch "";
            if (rel.len > 0) {
                if (joinInto(&path_buf, common, rel)) |path| stamp = combine(stamp, fileStamp(io, path));
            }
        }
    }
    if (joinInto(&path_buf, common, "packed-refs")) |path| stamp = combine(stamp, fileStamp(io, path));
    return stamp;
}

/// `base/rel` in `buf`, or null when it does not fit (or either part is empty).
fn joinInto(buf: []u8, base: []const u8, rel: []const u8) ?[]const u8 {
    if (base.len == 0 or rel.len == 0) return null;
    return std.fmt.bufPrint(buf, "{s}{c}{s}", .{ base, std.fs.path.sep, rel }) catch null;
}

/// The file at `path` read whole into `buf`, trimmed; null when it is missing or too big for the buffer.
fn readSmall(io: std.Io, path: []const u8, buf: []u8) ?[]const u8 {
    const data = std.Io.Dir.cwd().readFile(io, path, buf) catch return null;
    return std.mem.trim(u8, data, " \t\r\n");
}

/// The directory the repository's refs live in: the git dir itself, or what `<git_dir>/commondir` names (relative to the git dir, trimmed; an
/// absolute path as it is). The answer is `buf` or `repo.git_dir`.
fn commonDir(io: std.Io, repo: Repo, buf: []u8) []const u8 {
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = joinInto(&path_buf, repo.git_dir, "commondir") orelse return repo.git_dir;
    var text_buf: [max_git_file_bytes]u8 = undefined;
    const text = readSmall(io, path, &text_buf) orelse return repo.git_dir;
    if (text.len == 0) return repo.git_dir;
    if (std.fs.path.isAbsolute(text)) {
        if (text.len > buf.len) return repo.git_dir;
        @memcpy(buf[0..text.len], text);
        return buf[0..text.len];
    }
    return joinInto(buf, repo.git_dir, text) orelse repo.git_dir;
}

/// The modification time and size of a file, hashed; 0 when it is missing.
fn fileStamp(io: std.Io, path: []const u8) u64 {
    const st = std.Io.Dir.cwd().statFile(io, path, .{}) catch return 0;
    const when: u128 = @bitCast(@as(i128, st.mtime.nanoseconds));
    var bytes: [16]u8 = undefined;
    std.mem.writeInt(u64, bytes[0..8], @truncate(when), .little);
    std.mem.writeInt(u64, bytes[8..16], st.size, .little);
    return std.hash.Wyhash.hash(0, &bytes);
}

fn combine(h: u64, v: u64) u64 {
    var x = h ^ (v +% 0x9E3779B97F4A7C15 +% (h << 6) +% (h >> 2));
    x *%= 0xBF58476D1CE4E5B9;
    return x ^ (x >> 32);
}

const testing = std.testing;

fn tmpRoot(tmp: *testing.TmpDir) ![:0]u8 {
    return tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
}

test "find: the directory itself, or the nearest one above it, that has a .git directory" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, ".git");
    try tmp.dir.createDirPath(testing.io, "src/deep/er");
    const root = try tmpRoot(&tmp);
    defer testing.allocator.free(root);

    var here = (try find(testing.allocator, testing.io, root)).?;
    defer here.deinit(testing.allocator);
    try testing.expectEqualStrings(root, here.root);
    const want_git = try std.fs.path.join(testing.allocator, &.{ root, ".git" });
    defer testing.allocator.free(want_git);
    try testing.expectEqualStrings(want_git, here.git_dir);

    const deep = try std.fs.path.join(testing.allocator, &.{ root, "src", "deep", "er" });
    defer testing.allocator.free(deep);
    var below = (try find(testing.allocator, testing.io, deep)).?;
    defer below.deinit(testing.allocator);
    try testing.expectEqualStrings(root, below.root);
}

test "find: a .git file points at the git directory, relative or absolute; nothing found is null" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "main/.git/worktrees/wt");
    try tmp.dir.createDirPath(testing.io, "wt");
    try tmp.dir.createDirPath(testing.io, "sub");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "wt/.git", .data = "gitdir: ../main/.git/worktrees/wt\n" });
    const root = try tmpRoot(&tmp);
    defer testing.allocator.free(root);

    const wt = try std.fs.path.join(testing.allocator, &.{ root, "wt" });
    defer testing.allocator.free(wt);
    var rel = (try find(testing.allocator, testing.io, wt)).?;
    defer rel.deinit(testing.allocator);
    try testing.expectEqualStrings(wt, rel.root);
    const want = try std.fs.path.join(testing.allocator, &.{ root, "main", ".git", "worktrees", "wt" });
    defer testing.allocator.free(want);
    // the path may be written with `..`: it must come out normalized
    try testing.expectEqualStrings(want, rel.git_dir);

    // an absolute gitdir
    const abs_line = try std.fmt.allocPrint(testing.allocator, "gitdir: {s}\n", .{want});
    defer testing.allocator.free(abs_line);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "wt/.git", .data = abs_line });
    var abs = (try find(testing.allocator, testing.io, wt)).?;
    defer abs.deinit(testing.allocator);
    try testing.expectEqualStrings(want, abs.git_dir);

    // A `.git` file that is not of that form is no repository: the search goes on above it. When the tests run from the repository
    // root their temporary directory is under its `.zig-cache`, so the answer above is that repository; here it must never be `wt`
    // itself (nor anything between it and the repository found).
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "wt/.git", .data = "garbage\n" });
    try expectRepoOnlyAbove(wt);
    // no .git in `sub` or in `root`: a repository can only be found above them
    const sub = try std.fs.path.join(testing.allocator, &.{ root, "sub" });
    defer testing.allocator.free(sub);
    try expectRepoOnlyAbove(sub);
}

/// Checks that `find(start)` is null, or a repository that holds `start` without being `start` itself. The strict "null when nothing is
/// above" holds only when the machine running the tests keeps its temporary files outside any repository; that is not so when the test's
/// temporary directory is inside the checkout's own `.zig-cache`, and then the repository above is the right answer.
fn expectRepoOnlyAbove(start: []const u8) !void {
    var found = (try find(testing.allocator, testing.io, start)) orelse return;
    defer found.deinit(testing.allocator);
    try testing.expect(found.root.len < start.len);
    try testing.expect(std.mem.startsWith(u8, start, found.root));
    try testing.expect(std.fs.path.isSep(start[found.root.len]));
}

test "readHead: a branch, a nested branch name, a detached commit, and what is none of those" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, ".git");
    const root = try tmpRoot(&tmp);
    defer testing.allocator.free(root);
    var repo = (try find(testing.allocator, testing.io, root)).?;
    defer repo.deinit(testing.allocator);

    try tmp.dir.writeFile(testing.io, .{ .sub_path = ".git/HEAD", .data = "ref: refs/heads/main\n" });
    var h = (try readHead(testing.allocator, testing.io, repo)).?;
    try testing.expectEqualStrings("main", h.branch);
    try testing.expectEqualStrings("main", h.label());
    h.deinit(testing.allocator);

    try tmp.dir.writeFile(testing.io, .{ .sub_path = ".git/HEAD", .data = "ref: refs/heads/feature/x-1\n" });
    h = (try readHead(testing.allocator, testing.io, repo)).?;
    try testing.expectEqualStrings("feature/x-1", h.branch);
    h.deinit(testing.allocator);

    try tmp.dir.writeFile(testing.io, .{ .sub_path = ".git/HEAD", .data = "0123456789abcdef0123456789abcdef01234567\n" });
    h = (try readHead(testing.allocator, testing.io, repo)).?;
    try testing.expectEqualStrings("0123456", h.detached);
    try testing.expectEqualStrings("0123456", h.label());
    h.deinit(testing.allocator);

    // whitespace around, CRLF
    try tmp.dir.writeFile(testing.io, .{ .sub_path = ".git/HEAD", .data = "  ref: refs/heads/dev \r\n" });
    h = (try readHead(testing.allocator, testing.io, repo)).?;
    try testing.expectEqualStrings("dev", h.branch);
    h.deinit(testing.allocator);

    for ([_][]const u8{ "", "\n", "nonsense", "ref: \n", "ref: refs/heads/\n", "0123456789abcdefg\n", "xyz0123456789abcdef0123456789abcdef01234567\n" }) |bad| {
        try tmp.dir.writeFile(testing.io, .{ .sub_path = ".git/HEAD", .data = bad });
        try testing.expect((try readHead(testing.allocator, testing.io, repo)) == null);
    }
    // no HEAD at all
    try tmp.dir.deleteFile(testing.io, ".git/HEAD");
    try testing.expect((try readHead(testing.allocator, testing.io, repo)) == null);
}

test "headStamp: a rewritten loose ref changes it, writing nothing does not" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, ".git/refs/heads");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = ".git/HEAD", .data = "ref: refs/heads/main\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = ".git/refs/heads/main", .data = "0123456789abcdef0123456789abcdef01234567\n" });
    const root = try tmpRoot(&tmp);
    defer testing.allocator.free(root);
    var repo = (try find(testing.allocator, testing.io, root)).?;
    defer repo.deinit(testing.allocator);

    const before = headStamp(testing.io, repo);
    try testing.expect(before != 0);
    // nothing written: the same stamp
    try testing.expectEqual(before, headStamp(testing.io, repo));

    // a commit on the current branch rewrites the ref file (HEAD is unchanged); a different size makes the mtime question moot
    try tmp.dir.writeFile(testing.io, .{ .sub_path = ".git/refs/heads/main", .data = "fedcba9876543210fedcba9876543210fedcba98\n" });
    try testing.expect(before != headStamp(testing.io, repo));

    // a branch checkout changes HEAD; packed-refs counts too
    try tmp.dir.writeFile(testing.io, .{ .sub_path = ".git/HEAD", .data = "ref: refs/heads/feature/x\n" });
    try testing.expect(before != headStamp(testing.io, repo));
    const after_head = headStamp(testing.io, repo);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = ".git/packed-refs", .data = "# pack-refs with: peeled fully-peeled sorted\nfedcba9876543210fedcba9876543210fedcba98 refs/heads/main\n" });
    try testing.expect(after_head != headStamp(testing.io, repo));

    // a linked worktree reads the refs from the directory its commondir names
    try tmp.dir.createDirPath(testing.io, "main/.git/refs/heads");
    try tmp.dir.createDirPath(testing.io, "wt");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "wt/.git", .data = "gitdir: ../main/.git/worktrees/wt\n" });
    try tmp.dir.createDirPath(testing.io, "main/.git/worktrees/wt");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "main/.git/worktrees/wt/HEAD", .data = "ref: refs/heads/main\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "main/.git/worktrees/wt/commondir", .data = "../..\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "main/.git/refs/heads/main", .data = "0123456789abcdef0123456789abcdef01234567\n" });
    const wt = try std.fs.path.join(testing.allocator, &.{ root, "wt" });
    defer testing.allocator.free(wt);
    var wt_repo = (try find(testing.allocator, testing.io, wt)).?;
    defer wt_repo.deinit(testing.allocator);
    const wt_before = headStamp(testing.io, wt_repo);
    try testing.expectEqual(wt_before, headStamp(testing.io, wt_repo));
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "main/.git/refs/heads/main", .data = "fedcba9876543210fedcba9876543210fedcba987\n" });
    try testing.expect(wt_before != headStamp(testing.io, wt_repo));
}
