//! Restoring a session through the runtime (`runtime_session.zig`). These tests are the specification.
const std = @import("std");
const core = @import("root.zig");

const testing = std.testing;
const Runtime = core.Runtime;

const Fx = struct {
    tmp: testing.TmpDir,
    root: [:0]u8,
    rt: Runtime,
    snap: core.Snapshot,

    fn init(fx: *Fx) !void {
        fx.tmp = testing.tmpDir(.{ .iterate = true });
        errdefer fx.tmp.cleanup();
        fx.root = try fx.tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
        errdefer testing.allocator.free(fx.root);
        try fx.tmp.dir.writeFile(testing.io, .{ .sub_path = "a.zig", .data = "a1\na2\na3\na4\na5\n" });
        try fx.tmp.dir.writeFile(testing.io, .{ .sub_path = "b.zig", .data = "b1\nb2 long line\nb3\n" });
        try fx.tmp.dir.createDir(testing.io, "sub", .default_dir);
        try fx.tmp.dir.writeFile(testing.io, .{ .sub_path = "sub/c.zig", .data = "c1\nc2\n" });
        try fx.start();
    }

    fn start(fx: *Fx) !void {
        fx.rt = try Runtime.init(testing.allocator, testing.io, fx.root, "scratch", "");
        fx.rt.lsp.enabled = false;
        fx.rt.syn.enabled = false;
        fx.rt.dap.enabled = false;
        fx.snap = core.Snapshot.init(testing.allocator);
    }

    fn stop(fx: *Fx) void {
        fx.snap.deinit();
        fx.rt.deinit();
    }

    fn deinit(fx: *Fx) void {
        fx.stop();
        testing.allocator.free(fx.root);
        fx.tmp.cleanup();
    }

    fn at(fx: *Fx, line: usize, cell: usize) !void {
        try fx.rt.run(.{ .move = .{ .to_line_cell = .{ .line = line, .cell = cell } } });
    }

    /// The names of the open file-backed buffers, in order, joined with ",", and which is current.
    fn names(fx: *Fx, out: *std.ArrayList(u8), current: *[]const u8) !void {
        out.clearRetainingCapacity();
        const infos = try fx.rt.buffers(testing.allocator);
        defer testing.allocator.free(infos);
        for (infos) |b| {
            if (b.path == null) continue;
            if (out.items.len > 0) try out.append(testing.allocator, ',');
            try out.appendSlice(testing.allocator, b.name);
        }
        current.* = "";
        for (infos) |b| if (b.current and b.path != null) {
            current.* = if (std.mem.eql(u8, b.name, "a.zig")) "a.zig" else if (std.mem.eql(u8, b.name, "b.zig")) "b.zig" else "other";
        };
    }

    fn caret(fx: *Fx) !struct { line: usize, col: usize } {
        fx.snap.version = 0;
        _ = try fx.rt.snapshot(&fx.snap, 10, 0);
        return .{ .line = fx.snap.position.line, .col = fx.snap.position.col };
    }
};

test "the files, the carets and the current buffer come back" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    _ = try fx.rt.open("a.zig");
    try fx.at(3, 1);
    _ = try fx.rt.open("b.zig");
    try fx.at(1, 5);
    _ = try fx.rt.open("sub/c.zig");
    try fx.at(1, 0);
    _ = try fx.rt.open("a.zig"); // a.zig is the current one at the end
    try fx.rt.sessionSave();
    fx.stop();
    try fx.start();
    try testing.expectEqual(@as(usize, 3), try fx.rt.sessionRestore());
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    var current: []const u8 = "";
    try fx.names(&out, &current);
    try testing.expectEqualStrings("a.zig,b.zig,sub/c.zig", out.items);
    try testing.expectEqualStrings("a.zig", current);
    const a = try fx.caret();
    try testing.expectEqual(@as(usize, 3), a.line);
    try testing.expectEqual(@as(usize, 1), a.col);
    _ = try fx.rt.open("b.zig");
    const b = try fx.caret();
    try testing.expectEqual(@as(usize, 1), b.line);
    try testing.expectEqual(@as(usize, 5), b.col);
}

test "unsaved text is not part of a session, and a buffer with no file is left out" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    _ = try fx.rt.open("a.zig");
    try fx.rt.run(.{ .insert = "NEW" });
    try fx.rt.sessionSave();
    const kept = try fx.tmp.dir.readFileAlloc(testing.io, ".fugon/session.zon", testing.allocator, .limited(1 << 16));
    defer testing.allocator.free(kept);
    try testing.expect(std.mem.indexOf(u8, kept, "NEW") == null);
    try testing.expect(std.mem.indexOf(u8, kept, "a.zig") != null);
    try testing.expect(std.mem.indexOf(u8, kept, "scratch") == null);
}

test "a file that is gone is skipped, a caret past the end of a shorter file is clamped, a bad session file is no session" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    _ = try fx.rt.open("a.zig");
    try fx.at(4, 1);
    _ = try fx.rt.open("b.zig");
    try fx.rt.sessionSave();
    fx.stop();
    try fx.tmp.dir.deleteFile(testing.io, "b.zig");
    try fx.tmp.dir.writeFile(testing.io, .{ .sub_path = "a.zig", .data = "short\n" });
    try fx.start();
    try testing.expectEqual(@as(usize, 1), try fx.rt.sessionRestore());
    const c = try fx.caret();
    try testing.expect(c.line <= 1);
    try testing.expect(c.col <= 5);
    fx.stop();
    try fx.tmp.dir.writeFile(testing.io, .{ .sub_path = ".fugon/session.zon", .data = "}{ not zon \xff" });
    try fx.start();
    try testing.expectEqual(@as(usize, 0), try fx.rt.sessionRestore());
    fx.stop();
    try fx.tmp.dir.deleteFile(testing.io, ".fugon/session.zon");
    try fx.start();
    try testing.expectEqual(@as(usize, 0), try fx.rt.sessionRestore()); // no file at all
}

test "with nothing open the old session file is removed; buffers that are already open stay and are not opened twice" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    _ = try fx.rt.open("a.zig");
    try fx.rt.sessionSave();
    fx.stop();
    try fx.start();
    _ = try fx.rt.open("a.zig"); // already named on the command line, say
    try testing.expectEqual(@as(usize, 0), try fx.rt.sessionRestore()); // nothing new to open: a.zig is already there
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    var current: []const u8 = "";
    try fx.names(&out, &current);
    try testing.expectEqualStrings("a.zig", out.items);
    // saving with no file-backed buffer left removes the file
    fx.stop();
    try fx.start();
    try fx.rt.sessionSave();
    try testing.expectError(error.FileNotFound, fx.tmp.dir.access(testing.io, ".fugon/session.zon", .{}));
}

test "a session file with more than max_files entries opens at most max_files" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(testing.allocator);
    try body.appendSlice(testing.allocator, ".{ .current = \"a.zig\", .files = .{");
    for (0..200) |_| try body.appendSlice(testing.allocator, " .{ .path = \"a.zig\", .line = 0, .col = 0 },");
    try body.appendSlice(testing.allocator, " } }");
    try fx.tmp.dir.createDir(testing.io, ".fugon", .default_dir);
    try fx.tmp.dir.writeFile(testing.io, .{ .sub_path = ".fugon/session.zon", .data = body.items });
    try testing.expect((try fx.rt.sessionRestore()) <= 64);
}
