//! `BufferCommand.close_id`: closing a buffer by its id, whichever is current. These tests are the specification; the implementation is `Workspace.closeById`.
const std = @import("std");
const core = @import("root.zig");

const testing = std.testing;
const Runtime = core.Runtime;

fn idOf(rt: *Runtime, name: []const u8) !core.BufferId {
    const infos = try rt.buffers(testing.allocator);
    defer testing.allocator.free(infos);
    for (infos) |i| if (std.mem.eql(u8, i.name, name)) return i.id;
    return error.NotFound;
}

fn names(rt: *Runtime, buf: []u8) ![]const u8 {
    const infos = try rt.buffers(testing.allocator);
    defer testing.allocator.free(infos);
    var n: usize = 0;
    for (infos, 0..) |i, k| {
        if (k > 0) {
            buf[n] = ',';
            n += 1;
        }
        @memcpy(buf[n..][0..i.name.len], i.name);
        n += i.name.len;
    }
    return buf[0..n];
}

test "closing another buffer by id leaves the current one current; the buffer is gone from the list" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(root);
    for ([_][]const u8{ "a.txt", "b.txt", "c.txt" }) |n| try tmp.dir.writeFile(testing.io, .{ .sub_path = n, .data = "x\n" });
    var rt = try Runtime.init(testing.allocator, testing.io, root, "scratch", "");
    defer rt.deinit();
    _ = try rt.open("a.txt");
    _ = try rt.open("b.txt");
    _ = try rt.open("c.txt"); // current
    const b = try idOf(&rt, "b.txt");
    try testing.expect(rt.available(.{ .buffer = .{ .close_id = b } }));
    try rt.run(.{ .buffer = .{ .close_id = b } });
    var buf: [128]u8 = undefined;
    const list = try names(&rt, &buf);
    try testing.expect(std.mem.indexOf(u8, list, "b.txt") == null);
    try testing.expect(std.mem.indexOf(u8, list, "a.txt") != null);
    try testing.expect(std.mem.endsWith(u8, rt.currentPath().?, "/c.txt")); // still the current one
    try testing.expect(!rt.available(.{ .buffer = .{ .close_id = b } })); // gone: not there to close
    try rt.run(.{ .buffer = .{ .close_id = b } }); // harmless
}

test "closing the current buffer by id is a close: the most recently used of the rest becomes current; the last buffer is replaced by an empty one" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(root);
    for ([_][]const u8{ "a.txt", "b.txt" }) |n| try tmp.dir.writeFile(testing.io, .{ .sub_path = n, .data = "x\n" });
    var rt = try Runtime.init(testing.allocator, testing.io, root, "scratch", "");
    defer rt.deinit();
    _ = try rt.open("a.txt");
    _ = try rt.open("b.txt"); // current
    try rt.run(.{ .buffer = .{ .close_id = try idOf(&rt, "b.txt") } });
    try testing.expect(std.mem.endsWith(u8, rt.currentPath().?, "/a.txt"));
    const last = try idOf(&rt, "a.txt");
    var infos = try rt.buffers(testing.allocator);
    const before = infos.len;
    testing.allocator.free(infos);
    try rt.run(.{ .buffer = .{ .close_id = last } });
    infos = try rt.buffers(testing.allocator);
    defer testing.allocator.free(infos);
    try testing.expect(before >= 1);
    try testing.expectEqual(@as(usize, 1), infos.len); // there is always one buffer
    try testing.expect(rt.currentPath() == null); // and it is an empty one, with no file
}

test "closing a buffer that a second pane shows: the pane follows to another buffer, and the editor goes on working" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(root);
    for ([_][]const u8{ "a.txt", "b.txt" }) |n| try tmp.dir.writeFile(testing.io, .{ .sub_path = n, .data = "one\ntwo\n" });
    var rt = try Runtime.init(testing.allocator, testing.io, root, "scratch", "");
    defer rt.deinit();
    _ = try rt.open("a.txt");
    try rt.run(.{ .view = .split }); // a second view of a.txt, focused
    _ = try rt.open("b.txt"); // the focused pane shows b.txt; the other pane still shows a.txt
    try rt.run(.{ .buffer = .{ .close_id = try idOf(&rt, "a.txt") } });
    var snap = core.Snapshot.init(testing.allocator);
    defer snap.deinit();
    const views = try rt.views(testing.allocator);
    defer testing.allocator.free(views);
    for (views) |v| _ = try rt.snapshotOf(v.id, &snap, 4, 0); // every pane still has a document to draw
    try rt.run(.{ .insert = "z" });
}
