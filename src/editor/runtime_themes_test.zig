//! The theme files, through the runtime: which `themes/<name>.zon` files are next to the settings file and their text. The window parses them (`src/desktop/theme_file.zig`); the core only lists and reads
//! (rule: the hosts do no file I/O). These tests are the specification.
const std = @import("std");
const core = @import("root.zig");

const testing = std.testing;
const Runtime = core.Runtime;

const Fx = struct {
    tmp: testing.TmpDir,
    root: [:0]u8,
    rt: Runtime,
    arena: std.heap.ArenaAllocator,
    env: std.process.Environ.Map,

    fn init(fx: *Fx) !void {
        fx.tmp = testing.tmpDir(.{ .iterate = true });
        errdefer fx.tmp.cleanup();
        fx.root = try fx.tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
        errdefer testing.allocator.free(fx.root);
        fx.rt = try Runtime.init(testing.allocator, testing.io, fx.root, "scratch", "");
        errdefer fx.rt.deinit();
        fx.arena = .init(testing.allocator);
        fx.env = std.process.Environ.Map.init(testing.allocator);
    }

    fn deinit(fx: *Fx) void {
        fx.env.deinit();
        fx.arena.deinit();
        fx.rt.deinit();
        testing.allocator.free(fx.root);
        fx.tmp.cleanup();
    }

    fn put(fx: *Fx, sub: []const u8, data: []const u8) !void {
        if (std.fs.path.dirname(sub)) |d| try fx.tmp.dir.createDirPath(testing.io, d);
        try fx.tmp.dir.writeFile(testing.io, .{ .sub_path = sub, .data = data });
    }

    /// Points `FUGON_CONFIG` at `<root>/cfg/settings.zon` and loads the settings (which need not exist).
    fn load(fx: *Fx) !void {
        const path = try std.fs.path.join(testing.allocator, &.{ fx.root, "cfg", "settings.zon" });
        defer testing.allocator.free(path);
        try fx.env.put("FUGON_CONFIG", path);
        const problem = try fx.rt.loadSettings(&fx.env);
        if (problem) |p| testing.allocator.free(p);
    }
};

test "the theme files next to the settings file: only .zon files, no folders, sorted, without the extension" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.put("cfg/themes/night.zon", ".{}");
    try fx.put("cfg/themes/Amber.zon", ".{}");
    try fx.put("cfg/themes/notes.txt", "not a theme");
    try fx.put("cfg/themes/folder.zon/inner.zon", ".{}"); // a folder named like a theme is not one
    try fx.put("cfg/themes/.hidden.zon", ".{}"); // nor is a dot file
    try fx.load();
    const names = try fx.rt.themeNames(testing.allocator);
    defer Runtime.freeNames(testing.allocator, names);
    try testing.expectEqual(@as(usize, 2), names.len);
    try testing.expectEqualStrings("Amber", names[0]); // byte order: capitals first
    try testing.expectEqualStrings("night", names[1]);
}

test "no settings place, no themes folder, or an empty one: no names and no error" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    {
        const names = try fx.rt.themeNames(testing.allocator); // nothing loaded: no place
        defer Runtime.freeNames(testing.allocator, names);
        try testing.expectEqual(@as(usize, 0), names.len);
    }
    try fx.load(); // a place, no folder
    {
        const names = try fx.rt.themeNames(testing.allocator);
        defer Runtime.freeNames(testing.allocator, names);
        try testing.expectEqual(@as(usize, 0), names.len);
    }
    try fx.tmp.dir.createDirPath(testing.io, "cfg/themes");
    {
        const names = try fx.rt.themeNames(testing.allocator);
        defer Runtime.freeNames(testing.allocator, names);
        try testing.expectEqual(@as(usize, 0), names.len);
    }
}

test "the list is capped, so a folder of thousands of files is not a problem" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    var i: usize = 0;
    while (i < core.max_theme_files + 30) : (i += 1) {
        var buf: [32]u8 = undefined;
        const sub = try std.fmt.bufPrint(&buf, "cfg/themes/t{d:0>4}.zon", .{i});
        try fx.put(sub, ".{}");
    }
    try fx.load();
    const names = try fx.rt.themeNames(testing.allocator);
    defer Runtime.freeNames(testing.allocator, names);
    try testing.expectEqual(core.max_theme_files, names.len);
    // which of the files are kept depends on the order the file system lists them: what is kept is sorted
    for (names[1..], 0..) |n, k| try testing.expect(std.mem.lessThan(u8, names[k], n));
}

test "a theme's text is read; a missing one, a big one and a name that is not a file name are errors" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.put("cfg/themes/night.zon", ".{ .accent = \"#f80\" }");
    try fx.put("secret.zon", "outside the themes folder");
    try fx.load();
    const text = try fx.rt.readTheme(testing.allocator, "night");
    defer testing.allocator.free(text);
    try testing.expectEqualStrings(".{ .accent = \"#f80\" }", text);
    try testing.expectError(error.NotFound, fx.rt.readTheme(testing.allocator, "absent"));
    for ([_][]const u8{ "", "..", "../secret", "a/b", "a\\b", ".hidden", "night.zon" }) |bad| {
        try testing.expectError(error.BadName, fx.rt.readTheme(testing.allocator, bad));
    }
    var long: [70]u8 = undefined;
    @memset(&long, 'a');
    try testing.expectError(error.BadName, fx.rt.readTheme(testing.allocator, &long));
    const big = try testing.allocator.alloc(u8, core.max_theme_bytes + 1);
    defer testing.allocator.free(big);
    @memset(big, ' ');
    try fx.put("cfg/themes/big.zon", big);
    try testing.expectError(error.TooBig, fx.rt.readTheme(testing.allocator, "big"));
}
