//! Keeping and bringing back unsaved text (`runtime_recover.zig`). These tests are the specification. A "crash" here is `deinit` without `recoverDiscard`.
const std = @import("std");
const core = @import("root.zig");
const recover = @import("runtime_recover.zig");

const testing = std.testing;
const Runtime = core.Runtime;
const gpa = testing.allocator;
const io = testing.io;

const Fx = struct {
    tmp: testing.TmpDir,
    base: [:0]u8,
    root: []u8,
    env: std.process.Environ.Map,

    fn init(fx: *Fx) !void {
        fx.tmp = testing.tmpDir(.{ .iterate = true });
        fx.base = try fx.tmp.dir.realPathFileAlloc(io, ".", gpa);
        try fx.tmp.dir.createDir(io, "project", .default_dir);
        try fx.tmp.dir.createDir(io, "config", .default_dir);
        fx.root = try std.fs.path.join(gpa, &.{ fx.base, "project" });
        try fx.put("a.txt", "one\ntwo\n");
        const settings = try std.fs.path.join(gpa, &.{ fx.base, "config", "settings.zon" });
        defer gpa.free(settings);
        fx.env = std.process.Environ.Map.init(gpa);
        try fx.env.put("LCOD_CONFIG", settings);
    }

    fn deinit(fx: *Fx) void {
        fx.env.deinit();
        gpa.free(fx.root);
        gpa.free(fx.base);
        fx.tmp.cleanup();
    }

    /// An editor on the project with recovery on and no quiet time. The caller deinits it.
    fn start(fx: *Fx) !Runtime {
        var rt = try Runtime.init(gpa, io, fx.root, "scratch", "");
        errdefer rt.deinit();
        rt.lsp.enabled = false;
        rt.syn.enabled = false;
        rt.dap.enabled = false;
        try testing.expect((try rt.loadSettings(&fx.env)) == null);
        try rt.recoverEnable();
        rt.recovery.quiet_ms = 0;
        return rt;
    }

    fn put(fx: *Fx, name: []const u8, data: []const u8) !void {
        const path = try std.fs.path.join(gpa, &.{ "project", name });
        defer gpa.free(path);
        try fx.tmp.dir.writeFile(io, .{ .sub_path = path, .data = data });
    }

    fn disk(fx: *Fx, name: []const u8) ![]u8 {
        const path = try std.fs.path.join(gpa, &.{ "project", name });
        defer gpa.free(path);
        return fx.tmp.dir.readFileAlloc(io, path, gpa, .limited(1 << 20));
    }

    /// The contents of every `.txt` kept, in no order. Free with `freeKept`.
    fn kept(fx: *Fx) ![][]u8 {
        var out: std.ArrayList([]u8) = .empty;
        errdefer {
            for (out.items) |k| gpa.free(k);
            out.deinit(gpa);
        }
        var dir = fx.tmp.dir.openDir(io, "config/recovery", .{ .iterate = true }) catch |err| switch (err) {
            error.FileNotFound => return out.toOwnedSlice(gpa),
            else => |e| return e,
        };
        defer dir.close(io);
        var walker = try dir.walk(gpa);
        defer walker.deinit();
        while (try walker.next(io)) |entry| {
            if (entry.kind != .file or !std.mem.endsWith(u8, entry.basename, ".txt")) continue;
            try out.append(gpa, try entry.dir.readFileAlloc(io, entry.basename, gpa, .limited(1 << 20)));
        }
        return out.toOwnedSlice(gpa);
    }

    fn freeKept(list: [][]u8) void {
        for (list) |k| gpa.free(k);
        gpa.free(list);
    }

    fn expectKept(fx: *Fx, expected: []const []const u8) !void {
        const got = try fx.kept();
        defer freeKept(got);
        try testing.expectEqual(expected.len, got.len);
        for (expected) |want| {
            for (got) |have| {
                if (std.mem.eql(u8, want, have)) break;
            } else return error.TestExpectedKeptText;
        }
    }
};

fn expectText(rt: *Runtime, expected: []const u8) !void {
    const got = try rt.ws.current().text().toOwned(gpa);
    defer gpa.free(got);
    try testing.expectEqualStrings(expected, got);
}

/// Types `text` at the start of `name` and polls once, which writes it.
fn edit(rt: *Runtime, name: []const u8, text: []const u8) !void {
    _ = try rt.open(name);
    try rt.run(.{ .move = .{ .to = 0 } });
    try rt.run(.{ .insert = text });
    try rt.poll();
}

test "an edited buffer is kept outside the project, byte for byte, and the file is not written" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.put("bytes.txt", "\xff\xfe raw\n");
    var rt = try fx.start();
    defer rt.deinit();
    try edit(&rt, "bytes.txt", "new ");
    try fx.expectKept(&.{"new \xff\xfe raw\n"});
    const on_disk = try fx.disk("bytes.txt");
    defer gpa.free(on_disk);
    try testing.expectEqualStrings("\xff\xfe raw\n", on_disk);
    try testing.expectError(error.FileNotFound, fx.tmp.dir.statFile(io, "project/.lcod", .{}));
}

test "a clean buffer is not kept" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    var rt = try fx.start();
    defer rt.deinit();
    _ = try rt.open("a.txt");
    try rt.poll();
    try fx.expectKept(&.{});
}

test "recovery that was not enabled keeps nothing" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    var rt = try Runtime.init(gpa, io, fx.root, "scratch", "");
    defer rt.deinit();
    rt.lsp.enabled = false;
    rt.syn.enabled = false;
    rt.dap.enabled = false;
    try testing.expect((try rt.loadSettings(&fx.env)) == null);
    try edit(&rt, "a.txt", "x");
    try testing.expectEqual(@as(usize, 0), try rt.recoverRestore());
    try fx.expectKept(&.{});
}

test "later changes replace the copy" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    var rt = try fx.start();
    defer rt.deinit();
    try edit(&rt, "a.txt", "x");
    try rt.run(.{ .insert = "y" });
    try rt.poll();
    try fx.expectKept(&.{"xyone\ntwo\n"});
}

test "saving, undoing to the saved text and closing the buffer each remove the copy" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    var rt = try fx.start();
    defer rt.deinit();

    try edit(&rt, "a.txt", "x");
    try rt.run(.{ .file = .save });
    try rt.poll();
    try fx.expectKept(&.{});

    try edit(&rt, "a.txt", "y");
    try fx.expectKept(&.{"yxone\ntwo\n"});
    try rt.run(.undo);
    try rt.poll();
    try fx.expectKept(&.{});

    try edit(&rt, "a.txt", "z");
    try rt.run(.{ .buffer = .close });
    try rt.poll();
    try fx.expectKept(&.{});
}

test "a quit that was meant discards the copies" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    {
        var rt = try fx.start();
        defer rt.deinit();
        try edit(&rt, "a.txt", "x");
        rt.recoverDiscard();
        try fx.expectKept(&.{});
    }
    var rt = try fx.start();
    defer rt.deinit();
    try testing.expectEqual(@as(usize, 0), try rt.recoverRestore());
}

test "after a crash the text comes back unsaved, with a note, and one undo gives the disk's text" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    {
        var rt = try fx.start();
        defer rt.deinit();
        try edit(&rt, "a.txt", "x");
    }
    var rt = try fx.start();
    defer rt.deinit();
    try testing.expectEqual(@as(usize, 1), try rt.recoverRestore());
    try expectText(&rt, "xone\ntwo\n");
    try testing.expect(rt.ws.current().isDirty());
    const note = rt.takeNote() orelse return error.TestExpectedNote;
    try testing.expect(std.mem.indexOf(u8, note, "recovered") != null);
    // adopted: kept once, by this instance, before any poll
    try fx.expectKept(&.{"xone\ntwo\n"});
    try rt.run(.undo);
    try expectText(&rt, "one\ntwo\n");
}

test "text recovered once and crashed again comes back again" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    {
        var rt = try fx.start();
        defer rt.deinit();
        try edit(&rt, "a.txt", "x");
    }
    {
        var rt = try fx.start();
        defer rt.deinit();
        try testing.expectEqual(@as(usize, 1), try rt.recoverRestore());
    }
    var rt = try fx.start();
    defer rt.deinit();
    try testing.expectEqual(@as(usize, 1), try rt.recoverRestore());
    try expectText(&rt, "xone\ntwo\n");
}

test "a scratch buffer comes back, and CRLF files keep their line ends" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.put("win.txt", "a\r\nb\r\n");
    {
        var rt = try fx.start();
        defer rt.deinit();
        try rt.run(.{ .insert = "unnamed words" });
        try rt.run(.{ .buffer = .new });
        try edit(&rt, "win.txt", "x");
        try rt.poll();
        try fx.expectKept(&.{ "unnamed words", "xa\nb\n" });
    }
    var rt = try fx.start();
    defer rt.deinit();
    try testing.expectEqual(@as(usize, 2), try rt.recoverRestore());
    const infos = try rt.buffers(gpa);
    defer gpa.free(infos);
    var scratch = false;
    for (infos) |info| {
        try rt.run(.{ .buffer = .{ .switch_to = info.id } });
        if (info.path == null) {
            if (!info.dirty) continue;
            scratch = true;
            try expectText(&rt, "unnamed words");
        } else {
            try rt.run(.{ .file = .save });
        }
    }
    try testing.expect(scratch);
    const on_disk = try fx.disk("win.txt");
    defer gpa.free(on_disk);
    try testing.expectEqualStrings("xa\r\nb\r\n", on_disk);
}

test "when the file changed since the crash, a plain save is refused" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    {
        var rt = try fx.start();
        defer rt.deinit();
        try edit(&rt, "a.txt", "x");
    }
    try fx.put("a.txt", "somebody else wrote this\n");
    var rt = try fx.start();
    defer rt.deinit();
    try testing.expectEqual(@as(usize, 1), try rt.recoverRestore());
    try rt.run(.{ .file = .save });
    const on_disk = try fx.disk("a.txt");
    defer gpa.free(on_disk);
    try testing.expectEqualStrings("somebody else wrote this\n", on_disk);
    try expectText(&rt, "xone\ntwo\n");
}

test "another running editor's copies are left alone" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    var first = try fx.start();
    defer first.deinit();
    try edit(&first, "a.txt", "x");
    var second = try fx.start();
    defer second.deinit();
    try testing.expectEqual(@as(usize, 0), try second.recoverRestore());
    second.recoverDiscard();
    try fx.expectKept(&.{"xone\ntwo\n"});
}

test "copies made under another root stay where they are" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    {
        var rt = try fx.start();
        defer rt.deinit();
        try edit(&rt, "a.txt", "x");
    }
    try fx.tmp.dir.createDir(io, "other", .default_dir);
    const other = try std.fs.path.join(gpa, &.{ fx.base, "other" });
    defer gpa.free(other);
    var rt = try fx.start();
    defer rt.deinit();
    try rt.run(.{ .file = .{ .set_root = other } });
    try testing.expectEqual(@as(usize, 0), try rt.recoverRestore());
    try fx.expectKept(&.{"xone\ntwo\n"});
}

test "a broken recovery folder is skipped, never a crash" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.tmp.dir.createDirPath(io, "config/recovery/junk");
    try fx.tmp.dir.writeFile(io, .{ .sub_path = "config/recovery/stray-file", .data = "?" });
    try fx.tmp.dir.writeFile(io, .{ .sub_path = "config/recovery/junk/1.zon", .data = ".{ .root = \xff" });
    try fx.tmp.dir.writeFile(io, .{ .sub_path = "config/recovery/junk/1.txt", .data = "text" });
    var deep: [8000]u8 = undefined;
    for (&deep, 0..) |*b, i| b.* = if (i % 2 == 0) '.' else '{';
    try fx.tmp.dir.writeFile(io, .{ .sub_path = "config/recovery/junk/2.zon", .data = &deep });
    var rt = try fx.start();
    defer rt.deinit();
    try testing.expectEqual(@as(usize, 0), try rt.recoverRestore());
}

test "the host is woken in time to write, and not for nothing" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    var rt = try fx.start();
    defer rt.deinit();
    rt.recovery.quiet_ms = 2000;
    rt.recovery.max_wait_ms = 60_000;
    rt.settings.disk_checks = false;
    _ = try rt.open("a.txt");
    const clean = rt.idleWake();
    try testing.expect(clean > 2.0);
    try rt.run(.{ .insert = "x" });
    try testing.expect(rt.idleWake() <= 2.0);
    try rt.poll();
    try testing.expect(rt.idleWake() <= 2.0);
    try fx.expectKept(&.{}); // not quiet long enough yet
}

test "typing without a pause is still written" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    var rt = try fx.start();
    defer rt.deinit();
    rt.recovery.quiet_ms = 60_000;
    rt.recovery.max_wait_ms = 0;
    try edit(&rt, "a.txt", "x");
    try fx.expectKept(&.{"xone\ntwo\n"});
}

test "typing that never pauses is written again each time the longest wait passes" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    var rt = try fx.start();
    defer rt.deinit();
    rt.recovery.quiet_ms = 60_000;
    rt.recovery.max_wait_ms = 50;
    var typed: usize = 0;
    while (typed < 40) : (typed += 1) {
        try edit(&rt, "a.txt", "x");
        testing.io.sleep(.fromMilliseconds(10), .awake) catch {};
    }
    const got = try fx.kept();
    defer Fx.freeKept(got);
    try testing.expectEqual(1, got.len);
    // Not only the first write: the copy follows the typing.
    try testing.expect(std.mem.count(u8, got[0], "x") >= 20);
}

test "a buffer too large to keep does not keep the host awake" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    var rt = try fx.start();
    defer rt.deinit();
    rt.settings.disk_checks = false;
    rt.recovery.max_bytes = 4;
    _ = try rt.open("a.txt");
    const clean = rt.idleWake();
    try rt.run(.{ .insert = "x" });
    try rt.poll();
    try testing.expectEqual(clean, rt.idleWake());
    try fx.expectKept(&.{});
}

test "a recovery folder that cannot be made does not keep the host awake" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.tmp.dir.writeFile(io, .{ .sub_path = "config/recovery", .data = "not a folder" });
    var rt = try fx.start();
    defer rt.deinit();
    rt.settings.disk_checks = false;
    _ = try rt.open("a.txt");
    const clean = rt.idleWake();
    try rt.run(.{ .insert = "x" });
    try rt.poll();
    try testing.expectEqual(clean, rt.idleWake());
}

test "folders left empty by killed editors are cleared away and hide nothing" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    {
        var rt = try fx.start();
        defer rt.deinit();
        try edit(&rt, "a.txt", "x");
    }
    var i: usize = 0;
    while (i < 300) : (i += 1) {
        var buf: [64]u8 = undefined;
        try fx.tmp.dir.createDirPath(io, try std.fmt.bufPrint(&buf, "config/recovery/empty{d}", .{i}));
        try fx.tmp.dir.writeFile(io, .{ .sub_path = try std.fmt.bufPrint(&buf, "config/recovery/empty{d}/lock", .{i}), .data = "" });
    }
    var rt = try fx.start();
    defer rt.deinit();
    try testing.expectEqual(@as(usize, 1), try rt.recoverRestore());
    var dir = try fx.tmp.dir.openDir(io, "config/recovery", .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    var folders: usize = 0;
    while (try it.next(io)) |_| folders += 1;
    try testing.expectEqual(@as(usize, 1), folders); // this instance's own
}
