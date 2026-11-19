//! Search in files: these tests are the specification of `runtime_search.zig`.
const std = @import("std");
const core = @import("root.zig");

const testing = std.testing;

const Fixture = struct {
    tmp: testing.TmpDir,
    root: [:0]u8,
    rt: core.Runtime,

    fn init(fx: *Fixture) !void {
        fx.tmp = testing.tmpDir(.{ .iterate = true });
        errdefer fx.tmp.cleanup();
        fx.root = try fx.tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
        errdefer testing.allocator.free(fx.root);
        fx.rt = try core.Runtime.init(testing.allocator, testing.io, fx.root, "scratch", "");
    }

    fn deinit(fx: *Fixture) void {
        fx.rt.deinit();
        testing.allocator.free(fx.root);
        fx.tmp.cleanup();
    }

    fn put(fx: *Fixture, path: []const u8, data: []const u8) !void {
        if (std.fs.path.dirname(path)) |d| try fx.tmp.dir.createDirPath(testing.io, d);
        try fx.tmp.dir.writeFile(testing.io, .{ .sub_path = path, .data = data });
    }
};

test "the matching lines of every file: relative paths, 0-based line and column, the line without its leading blanks" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.put("a.txt", "alpha\nneedle one\nbeta\n");
    try fx.put("sub/b.zig", "x\n  Needle two Needle\r\nlast needle");
    const hits = try fx.rt.searchProject(testing.allocator, .{ .query = "needle" }); // all lower case: case does not matter
    defer core.Runtime.freeHits(testing.allocator, hits);
    try testing.expect(!hits.truncated);
    try testing.expectEqual(@as(usize, 3), hits.items.len);
    try testing.expectEqualStrings("a.txt", hits.items[0].path);
    try testing.expectEqual(@as(usize, 1), hits.items[0].line);
    try testing.expectEqual(@as(usize, 0), hits.items[0].col);
    try testing.expectEqualStrings("needle one", hits.items[0].text);
    try testing.expectEqualStrings("sub/b.zig", hits.items[1].path); // one hit per line: the first match of it
    try testing.expectEqual(@as(usize, 1), hits.items[1].line);
    try testing.expectEqual(@as(usize, 2), hits.items[1].col);
    try testing.expectEqualStrings("Needle two Needle", hits.items[1].text); // no leading blanks, no \r
    try testing.expectEqual(@as(usize, 2), hits.items[2].line);
    try testing.expectEqual(@as(usize, 5), hits.items[2].col);
    try testing.expectEqualStrings("last needle", hits.items[2].text);
}

test "a crlf file's hit text has no carriage return" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.put("crlf.txt", "one\r\ntwo needle\r\n");
    const hits = try fx.rt.searchProject(testing.allocator, .{ .query = "needle" });
    defer core.Runtime.freeHits(testing.allocator, hits);
    try testing.expectEqual(@as(usize, 1), hits.items.len);
    try testing.expectEqual(@as(usize, 1), hits.items[0].line);
    try testing.expectEqualStrings("two needle", hits.items[0].text);
}

test "smart case: a capital in the query makes it case sensitive; the options of the search spec apply" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.put("a.txt", "needle\nNeedle\nneedles\n");
    {
        const hits = try fx.rt.searchProject(testing.allocator, .{ .query = "Needle" });
        defer core.Runtime.freeHits(testing.allocator, hits);
        try testing.expectEqual(@as(usize, 1), hits.items.len);
        try testing.expectEqual(@as(usize, 1), hits.items[0].line);
    }
    {
        const hits = try fx.rt.searchProject(testing.allocator, .{ .query = "needle", .whole_word = true });
        defer core.Runtime.freeHits(testing.allocator, hits);
        try testing.expectEqual(@as(usize, 2), hits.items.len); // not "needles"
    }
}

test "the column counts codepoints, not bytes" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.put("u.txt", "éé本 hit");
    const hits = try fx.rt.searchProject(testing.allocator, .{ .query = "hit" });
    defer core.Runtime.freeHits(testing.allocator, hits);
    try testing.expectEqual(@as(usize, 1), hits.items.len);
    try testing.expectEqual(@as(usize, 4), hits.items[0].col);
}

test "binary files, dot directories, build output and an empty query give nothing" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.put("bin.dat", "needle\x00needle");
    try fx.put(".git/config", "needle");
    try fx.put("zig-out/x.txt", "needle");
    try fx.put("node_modules/y.js", "needle");
    try fx.put("ok.txt", "needle");
    {
        const hits = try fx.rt.searchProject(testing.allocator, .{ .query = "needle" });
        defer core.Runtime.freeHits(testing.allocator, hits);
        try testing.expectEqual(@as(usize, 1), hits.items.len);
        try testing.expectEqualStrings("ok.txt", hits.items[0].path);
    }
    {
        const hits = try fx.rt.searchProject(testing.allocator, .{ .query = "" });
        defer core.Runtime.freeHits(testing.allocator, hits);
        try testing.expectEqual(@as(usize, 0), hits.items.len);
        try testing.expect(!hits.truncated);
    }
}

test "a file that is too big is skipped, a very long line is cut, and many hits are capped" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    const big = try testing.allocator.alloc(u8, @import("runtime_search.zig").file_size_max + 1);
    defer testing.allocator.free(big);
    @memset(big, 'a');
    @memcpy(big[0..6], "needle");
    try fx.put("big.txt", big);
    var long: std.ArrayList(u8) = .empty;
    defer long.deinit(testing.allocator);
    try long.appendSlice(testing.allocator, "needle ");
    try long.appendNTimes(testing.allocator, 'é', 300);
    try fx.put("long.txt", long.items);
    var many: std.ArrayList(u8) = .empty;
    defer many.deinit(testing.allocator);
    for (0..@import("runtime_search.zig").hits_max + 100) |_| try many.appendSlice(testing.allocator, "needle\n");
    try fx.put("many.txt", many.items);

    const hits = try fx.rt.searchProject(testing.allocator, .{ .query = "needle" });
    defer core.Runtime.freeHits(testing.allocator, hits);
    try testing.expect(hits.truncated);
    try testing.expectEqual(@import("runtime_search.zig").hits_max, hits.items.len);
    for (hits.items) |h| {
        try testing.expect(!std.mem.eql(u8, h.path, "big.txt"));
        try testing.expect(h.text.len <= @import("runtime_search.zig").hit_text_max);
        try testing.expect(std.unicode.utf8ValidateSlice(h.text)); // cut on a codepoint boundary
    }
}
