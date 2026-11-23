//! The changed-files list (`changed.zig`, `Alt+K h f`) against a real temporary git repository (skipped when `git` cannot run).
const std = @import("std");
const editor = @import("editor");
const keymap = @import("root.zig");
const Ui = @import("ui.zig").Ui;

const testing = std.testing;
const gpa = testing.allocator;

const Fx = struct {
    tmp: testing.TmpDir,
    root: [:0]u8,
    rt: editor.Runtime,
    ui: Ui,

    fn git(fx: *Fx, argv: []const []const u8) !void {
        var full: [16][]const u8 = undefined;
        full[0] = "git";
        @memcpy(full[1 .. 1 + argv.len], argv);
        const res = std.process.run(gpa, testing.io, .{ .argv = full[0 .. 1 + argv.len], .cwd = .{ .path = fx.root } }) catch return error.SkipZigTest;
        defer gpa.free(res.stdout);
        defer gpa.free(res.stderr);
        switch (res.term) {
            .exited => |c| if (c != 0) return error.SkipZigTest,
            else => return error.SkipZigTest,
        }
    }

    fn init(fx: *Fx) !void {
        fx.tmp = testing.tmpDir(.{ .iterate = true });
        errdefer fx.tmp.cleanup();
        fx.root = try fx.tmp.dir.realPathFileAlloc(testing.io, ".", gpa);
        errdefer gpa.free(fx.root);
        try fx.git(&.{ "init", "-q" });
        try fx.tmp.dir.writeFile(testing.io, .{ .sub_path = "a.txt", .data = "one\ntwo\n" });
        try fx.tmp.dir.writeFile(testing.io, .{ .sub_path = "gone.txt", .data = "bye\n" });
        try fx.git(&.{ "add", "." });
        try fx.git(&.{ "-c", "user.name=t", "-c", "user.email=t@example.com", "-c", "commit.gpgsign=false", "commit", "-q", "-m", "first" });
        fx.rt = try editor.Runtime.init(gpa, testing.io, fx.root, "t", "");
        errdefer fx.rt.deinit();
        fx.rt.vcs.enabled = true;
        fx.rt.vcs.head_poll_ms = 0;
        fx.rt.vcs.changed_poll_ms = 0;
        fx.ui = .{};
    }

    fn deinit(fx: *Fx) void {
        fx.ui.deinit(gpa);
        fx.rt.deinit();
        gpa.free(fx.root);
        fx.tmp.cleanup();
    }

    fn waitChanged(fx: *Fx, want: usize) !void {
        var tries: usize = 0;
        while (true) : (tries += 1) {
            try fx.rt.poll();
            var arena = std.heap.ArenaAllocator.init(gpa);
            defer arena.deinit();
            if ((try fx.rt.changedFiles(arena.allocator())).len >= want) return;
            if (tries > 400) return error.Timeout;
            const d: std.Io.Clock.Duration = .{ .raw = .{ .nanoseconds = 10 * std.time.ns_per_ms }, .clock = .awake };
            d.sleep(testing.io) catch {};
        }
    }
};

test "the list shows a letter and the path of each changed file, Enter opens one, and a deleted one says so" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.tmp.dir.writeFile(testing.io, .{ .sub_path = "a.txt", .data = "one\nTWO\n" });
    try fx.tmp.dir.writeFile(testing.io, .{ .sub_path = "new.txt", .data = "n\n" });
    try fx.tmp.dir.deleteFile(testing.io, "gone.txt");
    try fx.waitChanged(3);

    try fx.ui.runBinding(gpa, &fx.rt, .{ .shell = .changed_files });
    try testing.expect(fx.ui.finder.open);
    try testing.expectEqual(Ui.FinderKind.changed_files, fx.ui.finder_kind);
    try testing.expectEqual(@as(usize, 3), fx.ui.finder_paths.len);
    const items = fx.ui.finder.items.items;
    try testing.expectEqualStrings("M  a.txt", items[0].label);
    try testing.expectEqualStrings("D  gone.txt", items[1].label);
    try testing.expectEqualStrings("?  new.txt", items[2].label);

    try keymap.changed.choose(&fx.ui, gpa, &fx.rt, 1); // the deleted file
    try testing.expect(!fx.ui.finder.open);
    try testing.expect(std.mem.indexOf(u8, fx.ui.message.items, "gone.txt") != null);
    try fx.ui.runBinding(gpa, &fx.rt, .{ .shell = .changed_files });
    try keymap.changed.choose(&fx.ui, gpa, &fx.rt, 0);
    const infos = try fx.rt.buffers(gpa);
    defer gpa.free(infos);
    var found = false;
    for (infos) |b| if (std.mem.indexOf(u8, b.name, "a.txt") != null) {
        found = true;
    };
    try testing.expect(found);
}

test "no changed files: no list, and the message says so" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    for (0..3) |_| try fx.rt.poll();
    try fx.ui.runBinding(gpa, &fx.rt, .{ .shell = .changed_files });
    try testing.expect(!fx.ui.finder.open);
    try testing.expectEqualStrings("no changed files", fx.ui.message.items);
}
