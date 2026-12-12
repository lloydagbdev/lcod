//! What a files tree needs of the runtime: one directory of the project at a time (names, kinds, and whether git ignores each), the folders the tree shows
//! open, which the directory watcher is given so a change on disk is noticed at once, and two counters a host compares to know when to read again.
//! No process is started and nothing here blocks beyond reading one directory: the tree asks for what it draws. Part of `Runtime`; the aliases are in `runtime.zig`.
const std = @import("std");
const vcs = @import("vcs");
const Runtime = @import("runtime.zig").Runtime;
const DirEntry = @import("runtime.zig").DirEntry;

/// The most folders the tree shows open at once (and so the watcher is given): a watch is a file descriptor, and a tree this wide is not read by a person.
pub const max_open_dirs: usize = 128;

/// The most entries of one directory the tree lists; the rest is left out (a folder of a hundred thousand files is a build output, not a place to browse).
pub const max_entries: usize = 20_000;

/// One thing in a directory.
pub const TreeEntry = struct {
    /// Owned by the arena the listing was made in.
    name: []const u8,
    kind: DirEntry.Kind,
    /// Git ignores it (a directory: the pattern names it; a file: its own rules, or a directory above it is ignored).
    ignored: bool,
};

pub const State = struct {
    /// Answers "does git ignore this", made when first asked and again when the root changes.
    checker: ?vcs.checker.Checker = null,
    checked_root: ?[]u8 = null,
    /// The folders the tree shows open, absolute (the watcher watches them); owned.
    dirs: std.ArrayList([]u8) = .empty,
    /// Moves when the disk may have changed under the shown folders: the watcher said so, or the safety net's interval passed. A tree reads again when it differs from the
    /// value it saw.
    epoch: u64 = 0,

    pub fn deinit(s: *State, gpa: std.mem.Allocator) void {
        if (s.checker) |*c| c.deinit();
        if (s.checked_root) |r| gpa.free(r);
        for (s.dirs.items) |d| gpa.free(d);
        s.dirs.deinit(gpa);
    }
};

/// The entries of the directory `rel` (relative to the root, `/` between names; "" is the root): directories first, then files, each group by name, and without
/// the `.git` folder. Copied into `arena`. Null when it cannot be read (gone, no permission): a tree shows it empty, and says nothing (rule 4).
pub fn treeList(rt: *Runtime, arena: std.mem.Allocator, rel: []const u8) Runtime.Error!?[]const TreeEntry {
    const abs = try rt.resolve(rel);
    defer rt.gpa.free(abs);
    const listing = (try rt.listDirQuiet(abs)) orelse return null;
    defer Runtime.freeListing(rt.gpa, listing);

    var checker = try ensureChecker(rt);
    // A project that lies inside a folder git ignores (a build folder, a scratch checkout) would show nothing at all: there, nothing counts as ignored.
    if (checker) |c| {
        if (c.isIgnoredDir(rt.root)) checker = null;
    }
    var out: std.ArrayList(TreeEntry) = .empty;
    for (listing) |e| {
        if (out.items.len >= max_entries) break;
        if (std.mem.eql(u8, e.name, ".git")) continue;
        const child = try std.fs.path.join(rt.gpa, &.{ abs, e.name });
        defer rt.gpa.free(child);
        const ignored = if (checker) |c| (if (e.kind == .directory) c.isIgnoredDir(child) else c.isIgnored(child)) else false;
        try out.append(arena, .{ .name = try arena.dupe(u8, e.name), .kind = e.kind, .ignored = ignored });
    }
    return try out.toOwnedSlice(arena);
}

fn ensureChecker(rt: *Runtime) Runtime.Error!?*vcs.checker.Checker {
    const t = &rt.tree;
    if (t.checked_root) |r| {
        if (!std.mem.eql(u8, r, rt.root)) {
            if (t.checker) |*c| c.deinit();
            t.checker = null;
            rt.gpa.free(r);
            t.checked_root = null;
        }
    }
    if (t.checker == null) {
        t.checker = vcs.checker.Checker.init(rt.gpa, rt.io, rt.root, null) catch return error.OutOfMemory;
        t.checked_root = try rt.gpa.dupe(u8, rt.root);
    }
    return &t.checker.?;
}

/// Tells the runtime which folders the tree shows open (`rels` are relative to the root, "" for the root itself): the directory watcher is given them, so that `treeEpoch`
/// moves when something in one of them changes. An empty list stops the watching (a hidden tree costs nothing). More than `max_open_dirs` keeps the first ones.
pub fn setTreeDirs(rt: *Runtime, rels: []const []const u8) Runtime.Error!void {
    const t = &rt.tree;
    var fresh: std.ArrayList([]u8) = .empty;
    errdefer {
        for (fresh.items) |d| rt.gpa.free(d);
        fresh.deinit(rt.gpa);
    }
    for (rels[0..@min(rels.len, max_open_dirs)]) |rel| {
        try fresh.append(rt.gpa, try rt.resolve(rel));
    }
    // The same set again: the watcher keeps what it has.
    if (fresh.items.len == t.dirs.items.len) {
        var same = true;
        for (fresh.items, t.dirs.items) |a, b| {
            if (!std.mem.eql(u8, a, b)) same = false;
        }
        if (same) {
            for (fresh.items) |d| rt.gpa.free(d);
            fresh.deinit(rt.gpa);
            return;
        }
    }
    for (t.dirs.items) |d| rt.gpa.free(d);
    t.dirs.deinit(rt.gpa);
    t.dirs = fresh;
}

/// Moves when the disk may have changed under the folders `setTreeDirs` named.
pub fn treeEpoch(rt: *const Runtime) u64 {
    return rt.tree.epoch;
}

/// The runtime's hook from `poll`: the watcher said something changed, or the safety interval passed.
pub fn touched(rt: *Runtime) void {
    if (rt.tree.dirs.items.len == 0) return;
    rt.tree.epoch +%= 1;
    rt.redraw = true; // the tree is on the screen: a host with nothing else to draw draws it again
}

// ---- changing the tree: make, rename and delete (what the tree's keys ask for) ----

/// Whether `rel` is a path the tree may change: inside the project (relative, no `..`, no empty parts, no NUL), not the root itself and not the `.git` folder or anything in it.
fn allowed(rel: []const u8) bool {
    if (rel.len == 0 or rel[0] == '/' or std.mem.indexOfScalar(u8, rel, 0) != null) return false;
    var parts = std.mem.splitScalar(u8, rel, '/');
    var first = true;
    while (parts.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return false;
        if (first and std.mem.eql(u8, part, ".git")) return false;
        first = false;
    }
    return true;
}

/// Makes the file or, with `folder`, the folder `rel` (relative to the root; the folders above it are made too). Nothing is overwritten: a path that exists says so. What happened
/// is the runtime's note; a failing disk is a word, never an error (rule 4).
pub fn treeCreate(rt: *Runtime, rel: []const u8, folder: bool) Runtime.Error!void {
    if (!allowed(rel)) return rt.setNote("not a path in this project: {s}", .{rel});
    const abs = try rt.resolve(rel);
    defer rt.gpa.free(abs);
    const cwd = std.Io.Dir.cwd();
    if (cwd.statFile(rt.io, abs, .{ .follow_symlinks = false })) |_| {
        return rt.setNote("{s} exists already", .{rel});
    } else |_| {}
    if (std.fs.path.dirname(abs)) |parent| cwd.createDirPath(rt.io, parent) catch return rt.setNote("cannot make the folder of {s}", .{rel});
    if (folder) {
        cwd.createDirPath(rt.io, abs) catch return rt.setNote("cannot make {s}", .{rel});
    } else {
        const f = cwd.createFile(rt.io, abs, .{ .exclusive = true }) catch return rt.setNote("cannot make {s}", .{rel});
        f.close(rt.io);
    }
    rt.tree.epoch +%= 1; // the tree reads again now, not when the watcher gets to it
    try rt.setNote("made {s}", .{rel});
}

/// Moves the file or folder `from` to `to` (both relative to the root): nothing is overwritten, the folders above `to` are made, and the open buffers whose file moved follow it
/// (a buffer of a file below a moved folder too).
pub fn treeRename(rt: *Runtime, from: []const u8, to: []const u8) Runtime.Error!void {
    if (!allowed(from) or !allowed(to)) return rt.setNote("not a path in this project: {s}", .{if (allowed(from)) to else from});
    if (std.mem.eql(u8, from, to)) return;
    if (std.mem.startsWith(u8, to, from) and to.len > from.len and to[from.len] == '/') return rt.setNote("cannot move {s} into itself", .{from});
    const old = try rt.resolve(from);
    defer rt.gpa.free(old);
    const new = try rt.resolve(to);
    defer rt.gpa.free(new);
    const cwd = std.Io.Dir.cwd();
    _ = cwd.statFile(rt.io, old, .{ .follow_symlinks = false }) catch return rt.setNote("{s} is not there", .{from});
    if (cwd.statFile(rt.io, new, .{ .follow_symlinks = false })) |_| {
        return rt.setNote("{s} exists already", .{to});
    } else |_| {}
    if (std.fs.path.dirname(new)) |parent| cwd.createDirPath(rt.io, parent) catch return rt.setNote("cannot make the folder of {s}", .{to});
    std.Io.Dir.rename(cwd, old, cwd, new, rt.io) catch return rt.setNote("cannot move {s}", .{from});

    // The open files that moved: their buffers keep their text and take the new path.
    const infos = try rt.ws.buffers(rt.gpa);
    defer rt.gpa.free(infos);
    for (infos) |info| {
        const path = info.path orelse continue;
        const inside = path.len > old.len and std.mem.startsWith(u8, path, old) and path[old.len] == '/';
        if (!inside and !std.mem.eql(u8, path, old)) continue;
        const moved = try std.mem.concat(rt.gpa, u8, &.{ new, path[old.len..] });
        defer rt.gpa.free(moved);
        const disk = rt.statOf(moved) catch null;
        try rt.ws.setFile(info.id, moved, rt.nameFor(moved), disk);
        try @import("runtime_vcs.zig").vcsFileChanged(rt, info.id);
    }
    rt.tree.epoch +%= 1;
    try rt.setNote("moved {s} to {s}", .{ from, to });
}

/// Deletes the file or the folder (and everything in it) `rel`. The caller has asked the person first. A link is removed, never followed. Open buffers of it stay, as a file
/// that is gone (the disk check says so).
pub fn treeDelete(rt: *Runtime, rel: []const u8) Runtime.Error!void {
    if (!allowed(rel)) return rt.setNote("not a path in this project: {s}", .{rel});
    const abs = try rt.resolve(rel);
    defer rt.gpa.free(abs);
    const cwd = std.Io.Dir.cwd();
    const st = cwd.statFile(rt.io, abs, .{ .follow_symlinks = false }) catch return rt.setNote("{s} is not there", .{rel});
    const result = if (st.kind == .directory) cwd.deleteTree(rt.io, abs) else cwd.deleteFile(rt.io, abs);
    result catch return rt.setNote("cannot delete {s}", .{rel});
    rt.tree.epoch +%= 1;
    try rt.setNote("deleted {s}", .{rel});
}
