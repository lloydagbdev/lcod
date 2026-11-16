//! The list of the project's files for quick open. These tests are the specification; the implementation is `Runtime.projectFiles`.
const std = @import("std");
const core = @import("root.zig");

const testing = std.testing;

fn put(tmp: *testing.TmpDir, path: []const u8) !void {
    if (std.fs.path.dirname(path)) |dir| try tmp.dir.createDirPath(testing.io, dir);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = path, .data = "x" });
}

test "the files under the root, relative, sorted, without the folders nobody wants" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    for ([_][]const u8{
        "build.zig",
        "src/main.zig",
        "src/editor/root.zig",
        "docs/README.md",
        ".git/config",
        ".zig-cache/o/x",
        "zig-out/bin/app",
        "zig-pkg/dep/a.zig",
        "node_modules/m/index.js",
        "target/debug/x",
        ".hidden",
        "src/.secret/y",
    }) |p| try put(&tmp, p);
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(root);
    var rt = try core.Runtime.init(testing.allocator, testing.io, root, "scratch", "");
    defer rt.deinit();

    const files = try rt.projectFiles(testing.allocator);
    defer core.Runtime.freeFiles(testing.allocator, files);
    const want = [_][]const u8{ ".hidden", "build.zig", "docs/README.md", "src/editor/root.zig", "src/main.zig" };
    try testing.expectEqual(want.len, files.len);
    for (want, files) |w, f| try testing.expectEqualStrings(w, f);
}

test "an empty folder has no files, and a missing root has none either" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(root);
    var rt = try core.Runtime.init(testing.allocator, testing.io, root, "scratch", "");
    defer rt.deinit();
    const none = try rt.projectFiles(testing.allocator);
    defer core.Runtime.freeFiles(testing.allocator, none);
    try testing.expectEqual(@as(usize, 0), none.len);

    var gone = try core.Runtime.init(testing.allocator, testing.io, "/no/such/folder/for/fugon", "scratch", "");
    defer gone.deinit();
    const nothing = try gone.projectFiles(testing.allocator);
    defer core.Runtime.freeFiles(testing.allocator, nothing);
    try testing.expectEqual(@as(usize, 0), nothing.len);
}
