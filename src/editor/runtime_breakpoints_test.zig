//! The breakpoints list through the runtime. These tests are the specification; the implementation is `runtime_breakpoints.zig`.
const std = @import("std");
const core = @import("root.zig");

const testing = std.testing;
const Runtime = core.Runtime;

test "no breakpoints: an empty list; each toggle adds or takes one; by path then line, with the line's text, following edits" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(root);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.txt", .data = "  zero\none\ntwo\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "b.txt", .data = "bee\n" });
    var rt = try Runtime.init(testing.allocator, testing.io, root, "scratch", "");
    defer rt.deinit();

    {
        const none = try rt.breakpointHits(testing.allocator);
        defer Runtime.freeHits(testing.allocator, none);
        try testing.expectEqual(@as(usize, 0), none.items.len);
    }
    _ = try rt.open("b.txt");
    try rt.run(.debug_breakpoint);
    _ = try rt.open("a.txt");
    try rt.run(.{ .move = .{ .to_line_col = .{ .line = 2, .col = 0 } } });
    try rt.run(.debug_breakpoint);
    try rt.run(.{ .move = .{ .to_line_col = .{ .line = 0, .col = 0 } } });
    try rt.run(.debug_breakpoint);

    {
        const hits = try rt.breakpointHits(testing.allocator);
        defer Runtime.freeHits(testing.allocator, hits);
        try testing.expectEqual(@as(usize, 3), hits.items.len);
        try testing.expectEqualStrings("a.txt", hits.items[0].path);
        try testing.expectEqual(@as(usize, 0), hits.items[0].line);
        try testing.expectEqualStrings("zero", hits.items[0].text); // without the leading blanks
        try testing.expectEqualStrings("a.txt", hits.items[1].path);
        try testing.expectEqual(@as(usize, 2), hits.items[1].line);
        try testing.expectEqualStrings("two", hits.items[1].text);
        try testing.expectEqualStrings("b.txt", hits.items[2].path);
        try testing.expectEqual(@as(usize, 0), hits.items[2].line);
    }

    // a line added above moves the breakpoints with their lines
    try rt.run(.{ .move = .{ .to_line_col = .{ .line = 0, .col = 0 } } });
    try rt.run(.{ .insert = "new\n" });
    const moved = try rt.breakpointHits(testing.allocator);
    defer Runtime.freeHits(testing.allocator, moved);
    try testing.expectEqual(@as(usize, 1), moved.items[0].line);
    try testing.expectEqual(@as(usize, 3), moved.items[1].line);
}
