//! "Is this file ignored by git?" for a running editor: the ignore files are read when a question needs them and kept, the answers are kept, and the files are looked at again
//! now and then (`recheck_ms`) so an edit of a `.gitignore` is noticed. It reads `.git/info/exclude`, the user's global ignore file when the host names one, the `.gitignore`
//! of the repository's root and of every directory between it and the file. No process is started (rule 4), and nothing here blocks beyond reading a few small files.
//!
//! Not read: `core.excludesFile` set in a git config (the default global file is what the host names), and the `info/exclude` of the main repository when the editor works in a
//! linked worktree. A path outside the repository, or an editor in no repository, is not ignored.
const std = @import("std");
const gitdir = @import("gitdir.zig");
const ignore = @import("ignore.zig");

/// The most files of ignore rules kept (a `.gitignore` per directory looked at): a bound on what a tree of many directories can make this hold.
const max_files: usize = 512;

/// The most answers kept before they are dropped and asked again.
const max_answers: usize = 4096;

/// The largest ignore file read. Real ones are a few lines; a file past this is not a pattern list, and reading it is not worth the memory.
const max_file_bytes: usize = 1024 * 1024;

const Loaded = struct {
    /// Null for a file that is not there (or cannot be read): it has no rules, and its absence is remembered so that its appearing is noticed.
    file: ?ignore.File,
    stamp: u64,
};

pub const Checker = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    /// The directory the editor works in; the repository is the nearest one at or above it.
    start: []u8,
    /// The user's global ignore file, absolute, when the host knows where it is.
    global: ?[]u8 = null,
    repo: ?gitdir.Repo = null,
    searched: bool = false,
    /// Ignore files by absolute path.
    files: std.StringHashMap(*Loaded),
    /// Answers by path relative to the repository.
    answers: std.StringHashMap(bool),
    /// How long the files are trusted before their stamps are looked at again. 0: on every question.
    recheck_ms: i64 = 1000,
    last_check_ns: ?i96 = null,

    pub fn init(gpa: std.mem.Allocator, io: std.Io, start: []const u8, global: ?[]const u8) std.mem.Allocator.Error!Checker {
        const s = try gpa.dupe(u8, start);
        errdefer gpa.free(s);
        const g: ?[]u8 = if (global) |p| try gpa.dupe(u8, p) else null;
        return .{ .gpa = gpa, .io = io, .start = s, .global = g, .files = .init(gpa), .answers = .init(gpa) };
    }

    pub fn deinit(c: *Checker) void {
        c.forget();
        c.files.deinit();
        c.answers.deinit();
        if (c.repo) |*r| r.deinit(c.gpa);
        c.gpa.free(c.start);
        if (c.global) |g| c.gpa.free(g);
    }

    /// Drops what was read and answered.
    fn forget(c: *Checker) void {
        var fi = c.files.iterator();
        while (fi.next()) |e| {
            if (e.value_ptr.*.file) |*f| f.deinit();
            c.gpa.destroy(e.value_ptr.*);
            c.gpa.free(e.key_ptr.*);
        }
        c.files.clearRetainingCapacity();
        var ai = c.answers.iterator();
        while (ai.next()) |e| c.gpa.free(e.key_ptr.*);
        c.answers.clearRetainingCapacity();
    }

    /// Whether git ignores the file at the absolute path `abs`. False when there is no repository, or the path is not inside it.
    pub fn isIgnored(c: *Checker, abs: []const u8) bool {
        return c.check(abs, false) catch false; // out of memory: not hiding is the wrong way to fail, but a question that cannot be answered is not worth the editor
    }

    /// The same for a directory: a pattern that ends in a slash (`zig-out/`) names directories only, so it must be asked as one.
    pub fn isIgnoredDir(c: *Checker, abs: []const u8) bool {
        return c.check(abs, true) catch false;
    }

    fn check(c: *Checker, abs: []const u8, is_dir: bool) std.mem.Allocator.Error!bool {
        try c.refresh();
        if (!c.searched) {
            c.searched = true;
            c.repo = gitdir.find(c.gpa, c.io, c.start) catch null;
        }
        const repo = c.repo orelse return false;
        if (abs.len <= repo.root.len or !std.mem.startsWith(u8, abs, repo.root) or abs[repo.root.len] != '/') return false;
        const rel = abs[repo.root.len + 1 ..];
        // A directory's answer is kept under its name and a slash, apart from a file of the same name.
        var key_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
        const asked: []const u8 = if (is_dir and rel.len < std.fs.max_path_bytes) blk: {
            @memcpy(key_buf[0..rel.len], rel);
            key_buf[rel.len] = '/';
            break :blk key_buf[0 .. rel.len + 1];
        } else rel;
        if (c.answers.get(asked)) |known| return known;

        // the rules in the order git applies them: global, info/exclude, then the .gitignore of each directory from the root down to the file's
        var rules: std.ArrayList(ignore.Rule) = .empty;
        defer rules.deinit(c.gpa);
        if (c.global) |g| try c.addFile(&rules, g, "");
        const exclude = try std.fmt.allocPrint(c.gpa, "{s}/info/exclude", .{repo.git_dir});
        defer c.gpa.free(exclude);
        try c.addFile(&rules, exclude, "");
        var dir_end: usize = 0; // the directory below the root whose .gitignore is next: rel[0..dir_end]
        var search: usize = 0; // where the next slash is looked for
        while (true) {
            const base = rel[0..dir_end];
            const path = if (base.len == 0)
                try std.fmt.allocPrint(c.gpa, "{s}/.gitignore", .{repo.root})
            else
                try std.fmt.allocPrint(c.gpa, "{s}/{s}/.gitignore", .{ repo.root, base });
            defer c.gpa.free(path);
            try c.addFile(&rules, path, base);
            const next = std.mem.indexOfScalarPos(u8, rel, search, '/') orelse break;
            dir_end = next;
            search = next + 1;
        }
        const answer = ignore.ignored(rules.items, rel, is_dir);
        if (c.answers.count() >= max_answers) {
            var ai = c.answers.iterator();
            while (ai.next()) |e| c.gpa.free(e.key_ptr.*);
            c.answers.clearRetainingCapacity();
        }
        const key = try c.gpa.dupe(u8, asked);
        errdefer c.gpa.free(key);
        try c.answers.put(key, answer);
        return answer;
    }

    /// The rules of the ignore file at `path` (read and kept the first time), appended to `rules`. `base` is the directory it is in, relative to the repository.
    fn addFile(c: *Checker, rules: *std.ArrayList(ignore.Rule), path: []const u8, base: []const u8) std.mem.Allocator.Error!void {
        const loaded = c.files.get(path) orelse blk: {
            if (c.files.count() >= max_files) c.forget();
            const l = try c.gpa.create(Loaded);
            errdefer c.gpa.destroy(l);
            l.* = .{ .file = null, .stamp = stampOf(c.io, path) };
            if (std.Io.Dir.cwd().readFileAlloc(c.io, path, c.gpa, .limited(max_file_bytes))) |text| {
                defer c.gpa.free(text);
                l.file = try ignore.parse(c.gpa, base, text);
            } else |_| {}
            errdefer if (l.file) |*f| f.deinit();
            const key = try c.gpa.dupe(u8, path);
            errdefer c.gpa.free(key);
            try c.files.put(key, l);
            break :blk l;
        };
        if (loaded.file) |f| try rules.appendSlice(c.gpa, f.rules);
    }

    /// Looks at the stamps of the files read, at most every `recheck_ms`: when one changed (or a file that was not there is), everything read and answered is dropped.
    fn refresh(c: *Checker) std.mem.Allocator.Error!void {
        const now = std.Io.Clock.awake.now(c.io).nanoseconds;
        if (c.last_check_ns) |last| {
            if (now - last < @as(i96, c.recheck_ms) * std.time.ns_per_ms) return;
        }
        c.last_check_ns = now;
        var fi = c.files.iterator();
        while (fi.next()) |e| {
            if (stampOf(c.io, e.key_ptr.*) != e.value_ptr.*.stamp) {
                c.forget();
                return;
            }
        }
    }
};

/// A number that changes when the file at `path` does (its modification time and size), and a fixed one when it is not there.
fn stampOf(io: std.Io, path: []const u8) u64 {
    const st = std.Io.Dir.cwd().statFile(io, path, .{}) catch return 0;
    return @as(u64, @bitCast(@as(i64, @truncate(st.mtime.nanoseconds)))) ^ (st.size *% 0x9e3779b97f4a7c15) | 1;
}
