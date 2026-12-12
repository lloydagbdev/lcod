//! The diff pane in the right dock, through `Ui` and a real temporary git repository (skipped when `git` cannot run). These tests are the specification of `Ui.diffSync`,
//! `diffDockShown`, `diffView`, `diffOwnsKeys` and `diffKey`; what a host draws from them is the host's.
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
        try fx.git(&.{ "symbolic-ref", "HEAD", "refs/heads/main" });
        try fx.tmp.dir.writeFile(testing.io, .{ .sub_path = "a.txt", .data = "one\ntwo\nthree\nfour\n" });
        try fx.git(&.{ "add", "." });
        try fx.git(&.{ "-c", "user.name=t", "-c", "user.email=t@example.com", "-c", "commit.gpgsign=false", "commit", "-q", "-m", "first" });
        fx.rt = try editor.Runtime.init(gpa, testing.io, fx.root, "scratch", "");
        errdefer fx.rt.deinit();
        fx.rt.lsp.enabled = false;
        fx.rt.syn.enabled = false;
        fx.rt.dap.enabled = false;
        fx.rt.vcs.enabled = true;
        fx.rt.vcs.quiet_ms = 0;
        fx.rt.vcs.head_poll_ms = 0;
        fx.rt.vcs.changed_poll_ms = 0;
        fx.ui = .{};
        _ = try fx.rt.open("a.txt");
        fx.ui.setPaneArea(.{ .x = 0, .y = 0, .w = 100, .h = 40 }, 1);
        try fx.ui.syncPanes(gpa, &fx.rt);
    }

    fn deinit(fx: *Fx) void {
        fx.ui.deinit(gpa);
        fx.rt.deinit();
        gpa.free(fx.root);
        fx.tmp.cleanup();
    }

    fn turn(fx: *Fx) !void {
        try fx.rt.poll();
        try fx.ui.syncPanes(gpa, &fx.rt);
        try fx.ui.diffSync(gpa, &fx.rt);
    }

    fn openDock(fx: *Fx) !void {
        try fx.ui.togglePanel(gpa, &fx.rt, .diff);
        try fx.ui.syncPanes(gpa, &fx.rt);
    }

    /// "twoX" typed on line 2.
    fn edit(fx: *Fx) !void {
        try fx.rt.run(.{ .move = .{ .to_line_cell = .{ .line = 1, .cell = 0 } } });
        try fx.rt.run(.{ .move = .line_end });
        try fx.rt.run(.{ .insert = "X" });
    }
};

test "a closed dock shows and keeps nothing" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.edit();
    try fx.turn();
    try testing.expect(!fx.ui.diffDockShown());
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    try testing.expect((try fx.ui.diffView(arena.allocator(), 10)) == null);
    try testing.expect(fx.ui.diff_arena == null);
}

test "an open dock shows the diff of the current file, and follows the text" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.edit();
    try fx.openDock();
    try fx.turn();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var v = (try fx.ui.diffView(arena.allocator(), 20)).?;
    try testing.expectEqual(@as(usize, 6), v.lines.len); // header, one, -two, +twoX, three, four
    try testing.expectEqual(@as(u8, '@'), v.lines[0].sign);
    try testing.expectEqualStrings("two", v.lines[2].text);
    try testing.expectEqualStrings("twoX", v.lines[3].text);
    // more typing: the diff is made again
    try fx.rt.run(.{ .insert = "Y" });
    try fx.turn();
    v = (try fx.ui.diffView(arena.allocator(), 20)).?;
    try testing.expectEqualStrings("twoXY", v.lines[3].text);
    // closing the dock drops it
    try fx.openDock();
    try fx.turn();
    try testing.expect(fx.ui.diff_arena == null);
}

test "a file that is not changed says so" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.openDock();
    try fx.turn();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const v = (try fx.ui.diffView(arena.allocator(), 20)).?;
    try testing.expectEqual(@as(usize, 0), v.lines.len);
    try testing.expectEqualStrings("no changes", v.note);
}

test "the pane owns the keys while its dock has the focus; Enter goes to the line and gives the focus back" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.edit();
    try fx.rt.run(.{ .move = .{ .to_line_cell = .{ .line = 0, .cell = 0 } } });
    try fx.openDock(); // opening gives it the focus
    try fx.turn();
    try testing.expect(fx.ui.diffOwnsKeys());
    try fx.ui.diffKey(gpa, &fx.rt, .down, 10);
    try fx.ui.diffKey(gpa, &fx.rt, .down, 10);
    try fx.ui.diffKey(gpa, &fx.rt, .down, 10); // the added line
    try fx.ui.diffKey(gpa, &fx.rt, .enter, 10);
    try testing.expect(!fx.ui.diffOwnsKeys());
    var snap = editor.Snapshot.init(gpa);
    defer snap.deinit();
    _ = try fx.rt.snapshot(&snap, 10, 0);
    var at: ?usize = null;
    for (snap.rows()) |r| if (r.primary != null) {
        at = r.line;
    };
    try testing.expectEqual(@as(?usize, 1), at); // line 2, 0-based
}

test "r reverts the hunk and the diff is empty after it; the pane keeps the focus" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.edit();
    try fx.openDock();
    try fx.turn();
    try fx.ui.diffKey(gpa, &fx.rt, .revert, 10);
    try fx.turn();
    try testing.expect(fx.ui.diffOwnsKeys());
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const v = (try fx.ui.diffView(arena.allocator(), 20)).?;
    try testing.expectEqual(@as(usize, 0), v.lines.len);
}

test "the diff view chord opens the dock" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try testing.expect(!fx.ui.dockOpen(.right));
    try fx.ui.togglePanel(gpa, &fx.rt, .diff);
    try testing.expect(fx.ui.dockOpen(.right));
    try testing.expect(fx.ui.diffDockShown()); // the diff is the right dock's second tab: showing it makes it the tab shown
    try fx.ui.togglePanel(gpa, &fx.rt, .diff);
    try testing.expect(!fx.ui.dockOpen(.right)); // and the same chord hides the dock
}
