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
    _ = .{ gpa, io, start };
    @panic("TODO");
}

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
    _ = .{ gpa, io, repo };
    @panic("TODO");
}

const testing = std.testing;

fn tmpRoot(tmp: *testing.TmpDir) ![]u8 {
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

    // a .git file that is not of that form is no repository (and the search goes on above it, where there is nothing)
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "wt/.git", .data = "garbage\n" });
    try testing.expect((try find(testing.allocator, testing.io, wt)) == null);
    // no .git anywhere above: null
    const sub = try std.fs.path.join(testing.allocator, &.{ root, "sub" });
    defer testing.allocator.free(sub);
    try testing.expect((try find(testing.allocator, testing.io, sub)) == null);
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
