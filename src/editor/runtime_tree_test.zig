//! What the files tree reads from the runtime (`runtime_tree.zig`): a directory's entries in order with git's ignore answers, the `.git` folder left out, the counter that
//! moves when a watched folder changes, and the one that moves when `git status` says something else. Against a real temporary git repository (skipped when `git`
//! cannot run).
const std = @import("std");
const core = @import("root.zig");

const testing = std.testing;

const Fx = struct {
    tmp: testing.TmpDir,
    root: [:0]u8,
    rt: core.Runtime,

    fn git(fx: *Fx, argv: []const []const u8) !void {
        var full: [16][]const u8 = undefined;
        full[0] = "git";
        @memcpy(full[1 .. 1 + argv.len], argv);
        const res = std.process.run(testing.allocator, testing.io, .{ .argv = full[0 .. 1 + argv.len], .cwd = .{ .path = fx.root } }) catch return error.SkipZigTest;
        defer testing.allocator.free(res.stdout);
        defer testing.allocator.free(res.stderr);
        switch (res.term) {
            .exited => |c| if (c != 0) return error.SkipZigTest,
            else => return error.SkipZigTest,
        }
    }

    fn put(fx: *Fx, path: []const u8, data: []const u8) !void {
        if (std.fs.path.dirname(path)) |d| try fx.tmp.dir.createDirPath(testing.io, d);
        try fx.tmp.dir.writeFile(testing.io, .{ .sub_path = path, .data = data });
    }

    fn init(fx: *Fx) !void {
        fx.tmp = testing.tmpDir(.{ .iterate = true });
        errdefer fx.tmp.cleanup();
        fx.root = try fx.tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
        errdefer testing.allocator.free(fx.root);
        try fx.git(&.{ "init", "-q" });
        try fx.put(".gitignore", "*.log\nbuild/\n");
        try fx.put("b.txt", "b\n");
        try fx.put("a.log", "ignored\n");
        try fx.put("build/out.o", "x");
        try fx.put("src/main.zig", "pub fn main() void {}\n");
        try fx.put("src/inner/deep.zig", "");
        fx.rt = try core.Runtime.init(testing.allocator, testing.io, fx.root, "scratch", "");
        errdefer fx.rt.deinit();
        fx.rt.vcs.enabled = true;
        fx.rt.vcs.quiet_ms = 0;
        fx.rt.vcs.head_poll_ms = 0;
        fx.rt.vcs.changed_poll_ms = 0;
    }

    fn deinit(fx: *Fx) void {
        fx.rt.deinit();
        testing.allocator.free(fx.root);
        fx.tmp.cleanup();
    }

    fn pause() void {
        const d: std.Io.Clock.Duration = .{ .raw = .{ .nanoseconds = 10 * std.time.ns_per_ms }, .clock = .awake };
        d.sleep(testing.io) catch {};
    }
};

test "a directory lists folders first, then files, each by name, without .git, and says what git ignores" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const list = (try fx.rt.treeList(arena.allocator(), "")).?;
    const names = [_][]const u8{ "build", "src", ".gitignore", "a.log", "b.txt" };
    try testing.expectEqual(names.len, list.len);
    for (names, list) |want, got| try testing.expectEqualStrings(want, got.name);
    try testing.expectEqual(core.DirEntry.Kind.directory, list[0].kind);
    try testing.expect(list[0].ignored); // `build/` names directories
    try testing.expect(!list[1].ignored); // src
    try testing.expect(!list[2].ignored); // .gitignore
    try testing.expect(list[3].ignored); // *.log
    try testing.expect(!list[4].ignored);
    // inside an ignored folder everything is ignored
    const inside = (try fx.rt.treeList(arena.allocator(), "build")).?;
    try testing.expectEqual(@as(usize, 1), inside.len);
    try testing.expect(inside[0].ignored);
    // a nested folder
    const sub = (try fx.rt.treeList(arena.allocator(), "src")).?;
    try testing.expectEqualStrings("inner", sub[0].name);
    try testing.expectEqualStrings("main.zig", sub[1].name);
    // a folder that is not there is null, and no event is made of it
    try testing.expect((try fx.rt.treeList(arena.allocator(), "nope")) == null);
}

test "the epoch moves when a shown folder changes on disk, and not for one that is not shown" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.rt.setTreeDirs(&.{ "", "src" });
    try fx.rt.poll();
    try fx.rt.poll();
    if (!fx.rt.watch.active()) return error.SkipZigTest; // no directory watcher here: only the interval's safety net moves it
    const before = fx.rt.treeEpoch();
    try fx.put("src/new.zig", "");
    var moved = false;
    for (0..300) |_| {
        try fx.rt.poll();
        if (fx.rt.treeEpoch() != before) {
            moved = true;
            break;
        }
        Fx.pause();
    }
    try testing.expect(moved);
    // hidden: nothing is watched, and the epoch stays
    try fx.rt.setTreeDirs(&.{});
    try fx.rt.poll();
    const quiet = fx.rt.treeEpoch();
    try fx.put("src/newer.zig", "");
    for (0..20) |_| {
        try fx.rt.poll();
        Fx.pause();
    }
    try testing.expectEqual(quiet, fx.rt.treeEpoch());
}

test "the changed-files version moves only when git status says something different" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    for (0..5) |_| try fx.rt.poll();
    const first = fx.rt.changedVersion();
    for (0..5) |_| try fx.rt.poll(); // asked again, same answer
    try testing.expectEqual(first, fx.rt.changedVersion());
    try fx.put("c.txt", "new\n");
    var moved = false;
    for (0..300) |_| {
        try fx.rt.poll();
        if (fx.rt.changedVersion() != first) {
            moved = true;
            break;
        }
        Fx.pause();
    }
    try testing.expect(moved);
}

test "a project inside a folder git ignores shows nothing as ignored" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    // the repository's own root is `fx.root`; the project is its `build/` folder, which the ignore file names
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const inner = try std.fs.path.join(arena.allocator(), &.{ fx.root, "build" });
    try fx.rt.run(.{ .file = .{ .set_root = inner } });
    const list = (try fx.rt.treeList(arena.allocator(), "")).?;
    try testing.expectEqual(@as(usize, 1), list.len);
    try testing.expectEqualStrings("out.o", list[0].name);
    try testing.expect(!list[0].ignored);
}

fn exists(fx: *Fx, rel: []const u8) bool {
    _ = fx.tmp.dir.statFile(testing.io, rel, .{}) catch return false;
    return true;
}

test "making a file or a folder: nothing is overwritten, folders above are made, and paths outside the project are refused" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.rt.treeCreate("notes/todo.txt", false);
    try testing.expect(exists(&fx, "notes/todo.txt"));
    try fx.rt.treeCreate("empty/dir", true);
    try testing.expect(exists(&fx, "empty/dir"));
    try fx.rt.treeCreate("b.txt", false); // there already: untouched
    try testing.expect(std.mem.indexOf(u8, fx.rt.note, "exists already") != null);
    var buf: [8]u8 = undefined;
    const kept = try fx.tmp.dir.readFile(testing.io, "b.txt", &buf);
    try testing.expectEqualStrings("b\n", kept);
    for ([_][]const u8{ "../x", "a/../../x", "/etc/x", "", ".git/x", "a//b", "." }) |bad| {
        try fx.rt.treeCreate(bad, false);
        try testing.expect(std.mem.indexOf(u8, fx.rt.note, "not a path") != null);
    }
    try testing.expect(!exists(&fx, "../x"));
}

test "moving a file or a folder carries the open buffers along, and refuses to overwrite or to move a folder into itself" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    _ = try fx.rt.open("src/main.zig");
    try fx.rt.treeRename("src", "lib/code");
    try testing.expect(!exists(&fx, "src") and exists(&fx, "lib/code/main.zig") and exists(&fx, "lib/code/inner/deep.zig"));
    try testing.expect(std.mem.endsWith(u8, fx.rt.currentPath().?, "lib/code/main.zig")); // the buffer followed its file
    try fx.rt.treeRename("lib", "lib/code/x");
    try testing.expect(std.mem.indexOf(u8, fx.rt.note, "into itself") != null);
    try fx.rt.treeRename("lib/code/main.zig", "b.txt"); // exists
    try testing.expect(std.mem.indexOf(u8, fx.rt.note, "exists already") != null);
    try testing.expect(exists(&fx, "lib/code/main.zig"));
    try fx.rt.treeRename("nope", "other");
    try testing.expect(std.mem.indexOf(u8, fx.rt.note, "not there") != null);
}

test "deleting a file or a folder with what is in it; .git and the root cannot be deleted" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.rt.treeDelete("b.txt");
    try testing.expect(!exists(&fx, "b.txt"));
    try fx.rt.treeDelete("src");
    try testing.expect(!exists(&fx, "src"));
    try fx.rt.treeDelete(".git");
    try testing.expect(exists(&fx, ".git"));
    try fx.rt.treeDelete("");
    try testing.expect(std.mem.indexOf(u8, fx.rt.note, "not a path") != null);
    try fx.rt.treeDelete("gone");
    try testing.expect(std.mem.indexOf(u8, fx.rt.note, "not there") != null);
}
