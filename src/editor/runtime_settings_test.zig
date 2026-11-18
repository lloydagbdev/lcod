//! Loading the settings file through the runtime: what `Runtime.loadSettings` does with no file, a good file and a bad one, and that the settings are in force
//! (`auto_close`). The parsing itself is tested in `settings.zig`.
const std = @import("std");
const core = @import("root.zig");

const testing = std.testing;

const Fixture = struct {
    tmp: testing.TmpDir,
    root: [:0]u8,
    rt: core.Runtime,
    env: std.process.Environ.Map,

    fn init(fx: *Fixture) !void {
        fx.tmp = testing.tmpDir(.{ .iterate = true });
        errdefer fx.tmp.cleanup();
        fx.root = try fx.tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
        errdefer testing.allocator.free(fx.root);
        fx.rt = try core.Runtime.init(testing.allocator, testing.io, fx.root, "scratch", "");
        errdefer fx.rt.deinit();
        fx.env = std.process.Environ.Map.init(testing.allocator);
    }

    fn deinit(fx: *Fixture) void {
        fx.env.deinit();
        fx.rt.deinit();
        testing.allocator.free(fx.root);
        fx.tmp.cleanup();
    }

    /// Writes `data` as `settings.zon` in the folder and points `FUGON_CONFIG` at it.
    fn config(fx: *Fixture, data: []const u8) !void {
        try fx.tmp.dir.writeFile(testing.io, .{ .sub_path = "settings.zon", .data = data });
        const path = try std.fs.path.join(testing.allocator, &.{ fx.root, "settings.zon" });
        defer testing.allocator.free(path);
        try fx.env.put("FUGON_CONFIG", path);
    }
};

test "no environment, or no file: the defaults and no message" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    try testing.expect((try fx.rt.loadSettings(&fx.env)) == null); // the environment names no place
    try fx.env.put("FUGON_CONFIG", "/no/such/folder/for/fugon/settings.zon");
    try testing.expect((try fx.rt.loadSettings(&fx.env)) == null); // the place has no file
    try testing.expectEqual(@as(u8, 4), fx.rt.settings.tab_width);
    try testing.expect(fx.rt.settings.auto_close);
}

test "a good file is in force: the values are read" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.config(".{ .tab_width = 8, .syntax = \"rich:2\", .auto_close = false }");
    try testing.expect((try fx.rt.loadSettings(&fx.env)) == null);
    try testing.expectEqual(@as(u8, 8), fx.rt.settings.tab_width);
    try testing.expectEqualStrings("rich:2", fx.rt.settings.syntax);
    try testing.expect(!fx.rt.settings.auto_close);
}

test "a bad file is one message that names the file and the problem, and the defaults stay" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.config(".{ .tab_width = 8, .auto_clos = false }"); // the first field is fine, the second is a typo: none applies
    const msg = (try fx.rt.loadSettings(&fx.env)) orelse return error.TestExpectedMessage;
    defer testing.allocator.free(msg);
    try testing.expect(std.mem.indexOf(u8, msg, "settings.zon") != null);
    try testing.expect(std.mem.indexOf(u8, msg, "auto_clos") != null);
    try testing.expectEqual(@as(u8, 4), fx.rt.settings.tab_width);
    try testing.expect(fx.rt.settings.auto_close);
}

test "a settings file that is a folder or too big to be one is a message, not a crash" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.tmp.dir.createDir(testing.io, "dir.zon", .default_dir);
    const dir_path = try std.fs.path.join(testing.allocator, &.{ fx.root, "dir.zon" });
    defer testing.allocator.free(dir_path);
    try fx.env.put("FUGON_CONFIG", dir_path);
    const msg = (try fx.rt.loadSettings(&fx.env)) orelse return error.TestExpectedMessage;
    defer testing.allocator.free(msg);
    try testing.expect(msg.len > 0);
    try testing.expectEqual(@as(u8, 4), fx.rt.settings.tab_width);
}

test "loading twice replaces what the first load read, and leaks nothing" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.config(".{ .syntax = \"none\" }");
    try testing.expect((try fx.rt.loadSettings(&fx.env)) == null);
    try testing.expectEqualStrings("none", fx.rt.settings.syntax);
    try fx.config(".{ .syntax = \"rich:3\" }");
    try testing.expect((try fx.rt.loadSettings(&fx.env)) == null);
    try testing.expectEqualStrings("rich:3", fx.rt.settings.syntax);
}

test "auto_close = false: typing an opening bracket or a quote is the plain insert, and everything else about typing stays" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.config(".{ .auto_close = false }");
    try testing.expect((try fx.rt.loadSettings(&fx.env)) == null);
    try fx.tmp.dir.writeFile(testing.io, .{ .sub_path = "a.zig", .data = "x = " });
    _ = try fx.rt.open("a.zig");
    try fx.rt.run(.{ .move = .{ .to = 4 } });
    try fx.rt.run(.{ .insert = "(" });
    try fx.rt.run(.{ .insert = "\"" });
    const text = try fx.rt.documentText(testing.allocator);
    defer testing.allocator.free(text);
    try testing.expectEqualStrings("x = (\"", text);
    // a selection is still replaced, not wrapped
    try fx.rt.run(.{ .move = .{ .to = 0 } });
    try fx.rt.run(.{ .extend = .{ .to = 1 } });
    try fx.rt.run(.{ .insert = "[" });
    const after = try fx.rt.documentText(testing.allocator);
    defer testing.allocator.free(after);
    try testing.expectEqualStrings("[ = (\"", after);
    // Backspace between a pair is the plain one too
    try fx.rt.run(.{ .move = .{ .to = 0 } });
    try fx.rt.run(.{ .insert = "()" });
    try fx.rt.run(.{ .move = .{ .to = 1 } });
    try fx.rt.run(.delete_back);
    const last = try fx.rt.documentText(testing.allocator);
    defer testing.allocator.free(last);
    try testing.expectEqualStrings(")[ = (\"", last);
}

test "tab_width is in force: a Tab types that many spaces, in the buffers open before the load and in those opened after, and a snapshot says it" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.tmp.dir.writeFile(testing.io, .{ .sub_path = "before.txt", .data = "x" });
    try fx.tmp.dir.writeFile(testing.io, .{ .sub_path = "after.txt", .data = "\ty" });
    _ = try fx.rt.open("before.txt");
    try fx.config(".{ .tab_width = 2 }");
    try testing.expect((try fx.rt.loadSettings(&fx.env)) == null);
    try fx.rt.run(.{ .move = .{ .to = 0 } });
    try fx.rt.run(.tab);
    const first = try fx.rt.documentText(testing.allocator);
    defer testing.allocator.free(first);
    try testing.expectEqualStrings("  x", first);
    _ = try fx.rt.open("after.txt");
    try fx.rt.run(.{ .move = .{ .to = 1 } }); // after the tab
    try fx.rt.run(.tab);
    const second = try fx.rt.documentText(testing.allocator);
    defer testing.allocator.free(second);
    try testing.expectEqualStrings("\t  y", second);
    var snap = core.Snapshot.init(testing.allocator);
    defer snap.deinit();
    _ = try fx.rt.snapshot(&snap, 4, 0);
    try testing.expectEqual(@as(u8, 2), snap.rows()[0].tab_width);
    try testing.expectEqual(@as(usize, 4), snap.rows()[0].cell(3)); // the tab (2 cells) and two spaces
}

test "a load that fails keeps the tab width the earlier one set" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.config(".{ .tab_width = 3 }");
    try testing.expect((try fx.rt.loadSettings(&fx.env)) == null);
    try fx.config(".{ .tab_width = 99 }");
    const msg = (try fx.rt.loadSettings(&fx.env)) orelse return error.TestExpectedMessage;
    defer testing.allocator.free(msg);
    try testing.expectEqual(@as(u8, 3), fx.rt.settings.tab_width);
}
