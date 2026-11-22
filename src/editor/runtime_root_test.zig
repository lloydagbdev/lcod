//! The root folder in the snapshot: what the global status bar shows before the branch.
const std = @import("std");
const core = @import("root.zig");

const testing = std.testing;

test "the snapshot carries the root, and follows a change of root" {
    var a = testing.tmpDir(.{ .iterate = true });
    defer a.cleanup();
    var b = testing.tmpDir(.{ .iterate = true });
    defer b.cleanup();
    const root_a = try a.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(root_a);
    const root_b = try b.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(root_b);
    var rt = try core.Runtime.init(testing.allocator, testing.io, root_a, "scratch", "");
    defer rt.deinit();
    var snap = core.Snapshot.init(testing.allocator);
    defer snap.deinit();

    _ = try rt.snapshot(&snap, 10, 0);
    try testing.expectEqualStrings(root_a, snap.root);

    try rt.run(.{ .file = .{ .set_root = root_b } });
    try testing.expect(try rt.snapshot(&snap, 10, 0)); // a new root is a change
    try testing.expectEqualStrings(root_b, snap.root);
}
