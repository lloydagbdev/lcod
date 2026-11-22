//! Recent files and recent root directories, kept between sessions. Part of `Runtime`; the aliases are in `runtime.zig`. The tests are `runtime_recent_test.zig`
//! (the specification). What the lists hold:
//! - Files: the absolute path of every file `Runtime.open` opened (an opened file that is already open counts too: it moves to the front), most recent first, each path
//!   once, at most `files_max`. A buffer with no file is not recorded.
//! - Directories: every root directory the runtime had (the one it started with, and each `.file = .set_root`), most recent first, each once, at most `dirs_max`; the
//!   current root is always first.
//! - Between sessions: `loadSettings` sets the state file, `recent.txt` in the folder of the settings file (see `Runtime.settings_path`), and reads it if it is there. Each
//!   change is written at once, atomically (`atomic_write.zig`), creating the folder if it is not there; one path per line, `f ` or `d ` first. A host that never
//!   called `loadSettings` keeps the lists in memory only (tests, `--embed`). A file that cannot be read or written is no error: the lists are the ones in memory.
//! - `recentFiles` and `recentDirs` give only what exists on disk now (a deleted file, a directory that is gone, are left out, not forgotten).
const std = @import("std");
const Runtime = @import("runtime.zig").Runtime;
const atomic_write = @import("atomic_write.zig");

/// The most files and directories kept: a list longer than this is not read.
pub const files_max = 50;
pub const dirs_max = 20;

/// The name of the state file, in the folder of the settings file.
pub const file_name = "recent.txt";

/// The most the state file can be and still be read. `files_max` and `dirs_max` paths of at most 4096 bytes (the usual
/// filesystem limit) each, with their prefix and newline, come to less than 300 KiB; a larger file is not one of ours.
pub const max_state_size: usize = 512 * 1024;

/// The two lists, most recent first, and the file they are kept in between sessions.
pub const State = struct {
    files: std.ArrayList([]u8) = .empty,
    dirs: std.ArrayList([]u8) = .empty,
    /// Where the lists are written: `recent.txt` in the folder of the settings file, from `loadSettings`. Null when no
    /// settings were loaded, and then the lists stay in memory only.
    path: ?[]u8 = null,

    pub fn deinit(s: *State, gpa: std.mem.Allocator) void {
        freeList(gpa, &s.files);
        freeList(gpa, &s.dirs);
        if (s.path) |p| gpa.free(p);
        s.path = null;
    }
};

/// Puts a root directory at the front of the directories list, with a copy taken only when it is not there yet (the current
/// root is always the first one). Whatever falls past `dirs_max` is dropped and freed.
pub fn rememberDir(s: *State, gpa: std.mem.Allocator, abs: []const u8) Runtime.Error!void {
    return remember(&s.dirs, gpa, abs, dirs_max);
}

/// `rememberDir` for the files list: the file opened last is the first one, and one already in the list moves there.
pub fn rememberFile(s: *State, gpa: std.mem.Allocator, abs: []const u8) Runtime.Error!void {
    return remember(&s.files, gpa, abs, files_max);
}

/// Records a file `Runtime.open` opened (it too when it was already open: it moves to the front) and writes the state file.
pub fn recordFile(rt: *Runtime, abs: []const u8) Runtime.Error!void {
    try rememberFile(&rt.recent, rt.gpa, abs);
    writeState(rt);
}

/// Records a root the runtime has now and writes the state file.
pub fn recordDir(rt: *Runtime, abs: []const u8) Runtime.Error!void {
    try rememberDir(&rt.recent, rt.gpa, abs);
    writeState(rt);
}

/// `loadSettings` has just found where the settings file is (`rt.settings_path`): the state file is `recent.txt` in its
/// folder. Reads it when it is there, replacing the lists with what it holds, and puts the current root first (it is always
/// the first directory). No file, or one that cannot be read: the lists in memory stay as they are, and that is no error.
pub fn load(rt: *Runtime) Runtime.Error!void {
    const path: ?[]u8 = if (rt.settings_path) |settings| blk: {
        const folder = std.fs.path.dirname(settings) orelse ".";
        break :blk try std.fs.path.join(rt.gpa, &.{ folder, file_name });
    } else null;
    if (rt.recent.path) |old| rt.gpa.free(old);
    rt.recent.path = path;
    const file = path orelse return;

    const bytes = std.Io.Dir.cwd().readFileAlloc(rt.io, file, rt.gpa, .limited(max_state_size)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        // No state file yet, or one that cannot be read: the lists in memory are the ones there are. It is not an error:
        // the editor keeps working, and the next change writes the file again.
        else => return,
    };
    defer rt.gpa.free(bytes);

    // Parsed into fresh lists first, so a failure leaves the lists the runtime has untouched.
    var files: std.ArrayList([]u8) = .empty;
    var dirs: std.ArrayList([]u8) = .empty;
    errdefer {
        freeList(rt.gpa, &files);
        freeList(rt.gpa, &dirs);
    }
    try parseInto(rt, &files, &dirs, bytes);
    // The root of this session is the first directory, whether the file had it or not.
    try remember(&dirs, rt.gpa, rt.root, dirs_max);

    // Nothing can fail from here: the state's lists are replaced by the ones just read.
    freeList(rt.gpa, &rt.recent.files);
    freeList(rt.gpa, &rt.recent.dirs);
    rt.recent.files = files;
    rt.recent.dirs = dirs;
}

/// Absolute paths of the recent files that exist now, most recent first. The slice and each path are owned by the caller (`freeRecent`).
pub fn recentFiles(rt: *Runtime, gpa: std.mem.Allocator) Runtime.Error![][]u8 {
    return existing(rt, gpa, rt.recent.files.items, false);
}

/// Absolute paths of the recent root directories that exist now, the current root first. Owned by the caller (`freeRecent`).
pub fn recentDirs(rt: *Runtime, gpa: std.mem.Allocator) Runtime.Error![][]u8 {
    return existing(rt, gpa, rt.recent.dirs.items, true);
}

pub fn freeRecent(gpa: std.mem.Allocator, list: [][]u8) void {
    for (list) |p| gpa.free(p);
    gpa.free(list);
}

// ---- the lists ----

fn freeList(gpa: std.mem.Allocator, list: *std.ArrayList([]u8)) void {
    for (list.items) |p| gpa.free(p);
    list.deinit(gpa);
    list.* = .empty;
}

fn remember(list: *std.ArrayList([]u8), gpa: std.mem.Allocator, abs: []const u8, max: usize) Runtime.Error!void {
    var at: ?usize = null;
    for (list.items, 0..) |p, i| {
        if (std.mem.eql(u8, p, abs)) {
            at = i;
            break;
        }
    }
    if (at) |i| {
        // Already there: its copy moves to the front. Removing first leaves room for the insert, so it cannot fail.
        const item = list.orderedRemove(i);
        list.insertAssumeCapacity(0, item);
    } else {
        const copy = try gpa.dupe(u8, abs);
        errdefer gpa.free(copy);
        try list.insert(gpa, 0, copy);
    }
    // Only the most recent `max` are kept; the ones that fall out are freed, not just forgotten.
    while (list.items.len > max) {
        const old = list.pop() orelse break;
        gpa.free(old);
    }
}

fn existing(rt: *Runtime, gpa: std.mem.Allocator, list: []const []u8, want_dir: bool) Runtime.Error![][]u8 {
    var out: std.ArrayList([]u8) = .empty;
    errdefer freeList(gpa, &out);
    for (list) |path| {
        // Gone now: left out of the list the host shows, but not forgotten (the next time it is there it shows again).
        if (!existsNow(rt, path, want_dir)) continue;
        const copy = try gpa.dupe(u8, path);
        errdefer gpa.free(copy);
        try out.append(gpa, copy);
    }
    return try out.toOwnedSlice(gpa);
}

fn existsNow(rt: *const Runtime, path: []const u8, want_dir: bool) bool {
    const st = std.Io.Dir.cwd().statFile(rt.io, path, .{}) catch return false;
    return if (want_dir) st.kind == .directory else st.kind != .directory;
}

// ---- the state file ----

/// One path per line, `f ` or `d ` first, most recent first. A write that fails (no permission, no disk) is no error: the
/// lists are the ones in memory, and the next change tries again.
fn writeState(rt: *Runtime) void {
    const path = rt.recent.path orelse return;
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(rt.gpa);
    appendLines(&buf, rt.gpa, "f ", rt.recent.files.items) catch return;
    appendLines(&buf, rt.gpa, "d ", rt.recent.dirs.items) catch return;
    // The folder is made first: the first write of a session may be into a folder no settings file was ever written to.
    if (std.fs.path.dirname(path)) |folder| {
        std.Io.Dir.cwd().createDirPath(rt.io, folder) catch return;
    }
    var source: Source = .{ .bytes = buf.items };
    atomic_write.write(rt.io, rt.gpa, path, &source) catch {};
}

fn appendLines(buf: *std.ArrayList(u8), gpa: std.mem.Allocator, prefix: []const u8, list: []const []u8) !void {
    for (list) |path| {
        // A path with a line break in it cannot be one line of the file: it stays in memory and is left out of the file
        // (not of the list the host shows now).
        if (std.mem.indexOfAny(u8, path, "\r\n") != null) continue;
        try buf.appendSlice(gpa, prefix);
        try buf.appendSlice(gpa, path);
        try buf.append(gpa, '\n');
    }
}

/// The whole state as one piece for `atomic_write`.
const Source = struct {
    bytes: []const u8,
    at: usize = 0,

    pub fn next(s: *@This()) anyerror!?[]const u8 {
        if (s.at >= s.bytes.len) return null;
        s.at = s.bytes.len;
        return s.bytes;
    }
};

fn parseInto(rt: *Runtime, files: *std.ArrayList([]u8), dirs: *std.ArrayList([]u8), bytes: []const u8) Runtime.Error!void {
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    while (lines.next()) |raw| {
        // Windows line ends are tolerated; the rest of the line is bytes, which are not required to be UTF-8.
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (line.len < 3 or line[1] != ' ') continue; // a bad line: skipped
        const path = line[2..];
        if (!std.fs.path.isAbsolute(path)) continue; // a relative path is not one of ours (they are always absolute)
        switch (line[0]) {
            'f' => try addLine(rt, files, path, files_max),
            'd' => try addLine(rt, dirs, path, dirs_max),
            else => {}, // not a list line
        }
    }
}

fn addLine(rt: *Runtime, list: *std.ArrayList([]u8), path: []const u8, max: usize) Runtime.Error!void {
    if (list.items.len >= max) return; // past the most kept: that list is not read further
    for (list.items) |p| {
        if (std.mem.eql(u8, p, path)) return; // each path once: the first is the most recent
    }
    const copy = try rt.gpa.dupe(u8, path);
    errdefer rt.gpa.free(copy);
    try list.append(rt.gpa, copy);
}
