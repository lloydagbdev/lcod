//! Finding the editor to talk to: the `<pid>.info` files that `fugon --listen` leaves in `$XDG_RUNTIME_DIR/fugon/` (`pid=`, `root=`, `socket=`, one per line). A program
//! picks the editor whose project root is the directory it works in, or the closest root above it; an editor whose process is gone (a crash left its files) is not offered.
const std = @import("std");
const builtin = @import("builtin");

const linux = std.os.linux;

pub const Editor = struct {
    pid: i32,
    /// The project root the editor works in.
    root: []u8,
    socket: []u8,

    pub fn deinit(e: Editor, gpa: std.mem.Allocator) void {
        gpa.free(e.root);
        gpa.free(e.socket);
    }
};

/// The most an `.info` file is: three short lines, and a bound on what a stray file in the directory can make us read.
const max_info_bytes: usize = 8 * 1024;

/// Reads the `.info` text: null when it is not one (a line is missing, the pid is not a number).
pub fn parseInfo(gpa: std.mem.Allocator, text: []const u8) std.mem.Allocator.Error!?Editor {
    var pid: ?i32 = null;
    var root: ?[]const u8 = null;
    var socket: ?[]const u8 = null;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "pid=")) pid = std.fmt.parseInt(i32, line[4..], 10) catch null;
        if (std.mem.startsWith(u8, line, "root=")) root = line[5..];
        if (std.mem.startsWith(u8, line, "socket=")) socket = line[7..];
    }
    const p = pid orelse return null;
    const r = root orelse return null;
    const s = socket orelse return null;
    if (r.len == 0 or r[0] != '/' or s.len == 0 or s[0] != '/') return null;
    const root_copy = try gpa.dupe(u8, r);
    errdefer gpa.free(root_copy);
    return .{ .pid = p, .root = root_copy, .socket = try gpa.dupe(u8, s) };
}

/// Whether a process with this pid exists. Where the platform cannot say, it does (the connection then tells).
pub fn alive(pid: i32) bool {
    if (builtin.os.tag != .linux or pid <= 0) return pid > 0;
    const rc = linux.syscall2(.kill, @intCast(pid), 0);
    return switch (linux.errno(rc)) {
        .SUCCESS, .PERM => true, // it exists, though it is not ours to signal
        else => false,
    };
}

/// The editors listening under `runtime_dir` (absolute) whose processes are alive. The caller frees each and the slice.
pub fn list(gpa: std.mem.Allocator, io: std.Io, runtime_dir: []const u8) ![]Editor {
    const dir_path = try std.fmt.allocPrint(gpa, "{s}/fugon", .{std.mem.trimEnd(u8, runtime_dir, "/")});
    defer gpa.free(dir_path);
    var found: std.ArrayList(Editor) = .empty;
    errdefer {
        for (found.items) |e| e.deinit(gpa);
        found.deinit(gpa);
    }
    var dir = std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch return found.toOwnedSlice(gpa);
    defer dir.close(io);
    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        if (!std.mem.endsWith(u8, entry.name, ".info")) continue;
        const text = dir.readFileAlloc(io, entry.name, gpa, .limited(max_info_bytes)) catch continue;
        defer gpa.free(text);
        const info = (try parseInfo(gpa, text)) orelse continue;
        if (!alive(info.pid)) {
            info.deinit(gpa);
            continue;
        }
        try found.append(gpa, info);
    }
    return found.toOwnedSlice(gpa);
}

/// Whether `dir` is `root` or inside it. `/` holds everything.
pub fn contains(root: []const u8, dir: []const u8) bool {
    if (std.mem.eql(u8, root, dir)) return true;
    if (!std.mem.startsWith(u8, dir, root)) return false;
    return root.len == 1 or (dir.len > root.len and dir[root.len] == '/');
}

/// The editor for work done in `cwd`: the one whose root is `cwd` or the closest root above it. Of several with the same root, the newest process (the highest pid).
pub fn pick(editors: []const Editor, cwd: []const u8) ?*const Editor {
    var best: ?*const Editor = null;
    for (editors) |*e| {
        if (!contains(e.root, cwd)) continue;
        const b = best orelse {
            best = e;
            continue;
        };
        if (e.root.len > b.root.len or (e.root.len == b.root.len and e.pid > b.pid)) best = e;
    }
    return best;
}

// ---- tests ----

const testing = std.testing;

fn editor(root: []const u8, pid: i32) Editor {
    return .{ .pid = pid, .root = @constCast(root), .socket = @constCast("/run/user/1/fugon/x.sock") };
}

test "an info file is read for its pid, root and socket, and anything else is not an editor" {
    const gpa = testing.allocator;
    const e = (try parseInfo(gpa, "pid=123\nroot=/work/proj\nsocket=/run/user/1000/fugon/123.sock\n")).?;
    defer e.deinit(gpa);
    try testing.expectEqual(@as(i32, 123), e.pid);
    try testing.expectEqualStrings("/work/proj", e.root);
    try testing.expectEqualStrings("/run/user/1000/fugon/123.sock", e.socket);
    try testing.expect((try parseInfo(gpa, "")) == null);
    try testing.expect((try parseInfo(gpa, "pid=x\nroot=/a\nsocket=/b\n")) == null);
    try testing.expect((try parseInfo(gpa, "pid=1\nroot=/a\n")) == null);
    try testing.expect((try parseInfo(gpa, "pid=1\nroot=relative\nsocket=/b\n")) == null); // a root that is not absolute is not trusted
    try testing.expect((try parseInfo(gpa, "pid=1\nroot=/a\nsocket=sock\n")) == null);
}

test "the editor for a directory is the one whose root is it, or the closest root above it" {
    const editors = [_]Editor{ editor("/work", 10), editor("/work/proj", 11), editor("/work/proj", 12), editor("/other", 13), editor("/work/pro", 14) };
    try testing.expectEqual(@as(i32, 12), pick(&editors, "/work/proj").?.pid); // the same root twice: the newest process
    try testing.expectEqual(@as(i32, 12), pick(&editors, "/work/proj/src/deep").?.pid); // inside it
    try testing.expectEqual(@as(i32, 10), pick(&editors, "/work/else").?.pid); // only the outer root holds it
    try testing.expectEqual(@as(i32, 13), pick(&editors, "/other").?.pid);
    try testing.expect(pick(&editors, "/elsewhere") == null);
    try testing.expectEqual(@as(i32, 14), pick(&editors, "/work/pro").?.pid); // "/work/pro" is not a parent of "/work/proj"
    try testing.expect(pick(&.{}, "/work") == null);
    const everything = [_]Editor{editor("/", 1)};
    try testing.expectEqual(@as(i32, 1), pick(&everything, "/any/where").?.pid);
}

test "list reads the info files of live editors, and leaves out a dead one and a file that is not an info file" {
    if (builtin.os.tag != .linux) return;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "fugon");
    const me: i32 = @intCast(linux.getpid());
    const mine = try std.fmt.allocPrint(testing.allocator, "pid={d}\nroot=/work/mine\nsocket=/x/{d}.sock\n", .{ me, me });
    defer testing.allocator.free(mine);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "fugon/live.info", .data = mine });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "fugon/dead.info", .data = "pid=2147483000\nroot=/work/dead\nsocket=/x/dead.sock\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "fugon/junk.info", .data = "not an info file" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "fugon/other.txt", .data = mine });
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(root);
    const found = try list(testing.allocator, testing.io, root);
    defer {
        for (found) |e| e.deinit(testing.allocator);
        testing.allocator.free(found);
    }
    try testing.expectEqual(@as(usize, 1), found.len);
    try testing.expectEqualStrings("/work/mine", found[0].root);

    // a directory that is not there is no editors, not an error
    const none = try list(testing.allocator, testing.io, "/nonexistent-fugon-runtime");
    testing.allocator.free(none);
}
