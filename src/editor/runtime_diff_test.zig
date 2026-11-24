//! `Runtime.diffView` and `diffVersion`: the current file against its committed text as unified hunks, against a real temporary git repository (skipped when
//! `git` cannot run). These tests are the specification.
const std = @import("std");
const core = @import("root.zig");

const testing = std.testing;

const Fx = struct {
    tmp: testing.TmpDir,
    root: [:0]u8,
    rt: core.Runtime,
    snap: core.Snapshot,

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

    fn commit(fx: *Fx, message: []const u8) !void {
        try fx.git(&.{ "add", "." });
        try fx.git(&.{ "-c", "user.name=t", "-c", "user.email=t@example.com", "-c", "commit.gpgsign=false", "commit", "-q", "-m", message });
    }

    fn put(fx: *Fx, path: []const u8, data: []const u8) !void {
        if (std.fs.path.dirname(path)) |d| try fx.tmp.dir.createDirPath(testing.io, d);
        try fx.tmp.dir.writeFile(testing.io, .{ .sub_path = path, .data = data });
    }

    /// A repository on the branch `main` with `a.txt` committed, a runtime in it with version control on and no waiting before marks are made.
    fn init(fx: *Fx) !void {
        fx.tmp = testing.tmpDir(.{ .iterate = true });
        errdefer fx.tmp.cleanup();
        fx.root = try fx.tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
        errdefer testing.allocator.free(fx.root);
        try fx.git(&.{ "init", "-q" });
        try fx.git(&.{ "symbolic-ref", "HEAD", "refs/heads/main" });
        try fx.put("a.txt", "one\ntwo\nthree\nfour\n");
        try fx.commit("first");
        fx.rt = try core.Runtime.init(testing.allocator, testing.io, fx.root, "scratch", "");
        errdefer fx.rt.deinit();
        fx.rt.vcs.enabled = true;
        fx.rt.vcs.quiet_ms = 0;
        fx.rt.vcs.head_poll_ms = 0;
        fx.rt.vcs.changed_poll_ms = 0;
        fx.snap = core.Snapshot.init(testing.allocator);
    }

    fn deinit(fx: *Fx) void {
        fx.snap.deinit();
        fx.rt.deinit();
        testing.allocator.free(fx.root);
        fx.tmp.cleanup();
    }

    /// Polls and takes a snapshot until `ok` says so (a few seconds at most).
    fn waitUntil(fx: *Fx, what: []const u8, ok: *const fn (*Fx) bool) !void {
        for (0..400) |_| {
            try fx.rt.poll();
            _ = try fx.rt.snapshot(&fx.snap, 20, 0);
            if (ok(fx)) return;
            const d: std.Io.Clock.Duration = .{ .raw = .{ .nanoseconds = 10 * std.time.ns_per_ms }, .clock = .awake };
            d.sleep(testing.io) catch {};
        }
        std.debug.print("never: {s}\n", .{what});
        return error.TestUnexpectedResult;
    }

    fn changeOf(fx: *Fx, line: usize) core.ChangeMark {
        for (fx.snap.rows()) |r| if (r.line == line) return r.change;
        return .none;
    }
};

fn go(fx: *Fx, line: usize) !void {
    try fx.rt.run(.{ .move = .{ .to_line_cell = .{ .line = line - 1, .cell = 0 } } });
}

fn view(fx: *Fx, arena: std.mem.Allocator) !core.DiffView {
    return fx.rt.diffView(arena);
}

test "an unchanged file has no hunks" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    _ = try fx.rt.open("a.txt");
    const v = try view(&fx, arena.allocator());
    try testing.expectEqual(core.DiffStatus.unchanged, v.status);
    try testing.expectEqual(@as(usize, 0), v.hunks.len);
}

test "a changed line is one hunk: context, the old line removed, the new one added, context" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    _ = try fx.rt.open("a.txt");
    try go(&fx, 2);
    try fx.rt.run(.{ .move = .line_end });
    try fx.rt.run(.{ .insert = "X" }); // no waiting: the view is made from the text now
    const v = try view(&fx, arena.allocator());
    try testing.expectEqual(core.DiffStatus.changed, v.status);
    try testing.expectEqual(@as(usize, 1), v.hunks.len);
    const h = v.hunks[0];
    try testing.expectEqualStrings("@@ -1,4 +1,4 @@", h.header);
    try testing.expectEqual(@as(usize, 2), h.goto_line);
    try testing.expectEqual(@as(usize, 5), h.lines.len);
    const want = [_]struct { k: core.DiffLine.Kind, o: usize, n: usize, t: []const u8 }{
        .{ .k = .context, .o = 1, .n = 1, .t = "one" },
        .{ .k = .removed, .o = 2, .n = 0, .t = "two" },
        .{ .k = .added, .o = 0, .n = 2, .t = "twoX" },
        .{ .k = .context, .o = 3, .n = 3, .t = "three" },
        .{ .k = .context, .o = 4, .n = 4, .t = "four" },
    };
    for (want, h.lines) |w, l| {
        try testing.expectEqual(w.k, l.kind);
        try testing.expectEqual(w.o, l.old_line);
        try testing.expectEqual(w.n, l.new_line);
        try testing.expectEqualStrings(w.t, l.text);
    }
}

test "an added stretch and a removed one" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    _ = try fx.rt.open("a.txt");
    try go(&fx, 2);
    try fx.rt.run(.{ .move = .line_end });
    try fx.rt.run(.{ .insert = "\nnew1\nnew2" });
    var v = try view(&fx, arena.allocator());
    try testing.expectEqual(@as(usize, 1), v.hunks.len);
    try testing.expectEqual(@as(usize, 3), v.hunks[0].goto_line);
    var added: usize = 0;
    for (v.hunks[0].lines) |l| {
        if (l.kind == .added) added += 1;
        try testing.expect(l.kind != .removed);
    }
    try testing.expectEqual(@as(usize, 2), added);
    try testing.expectEqualStrings("@@ -1,4 +1,6 @@", v.hunks[0].header);
    // delete line 3 ("new1") and the added ones: back to the committed text but "three" removed
    try fx.rt.run(.undo);
    try go(&fx, 3);
    try fx.rt.run(.delete_lines);
    v = try view(&fx, arena.allocator());
    try testing.expectEqual(@as(usize, 1), v.hunks.len);
    var removed: usize = 0;
    for (v.hunks[0].lines) |l| if (l.kind == .removed) {
        removed += 1;
        try testing.expectEqualStrings("three", l.text);
    };
    try testing.expectEqual(@as(usize, 1), removed);
    try testing.expectEqual(@as(usize, 3), v.hunks[0].goto_line); // the line that now follows the removal
}

test "far apart changes are two hunks and near ones are one" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(testing.allocator);
    for (1..21) |i| try text.print(testing.allocator, "line{d}\n", .{i});
    try fx.put("b.txt", text.items);
    try fx.commit("second");
    _ = try fx.rt.open("b.txt");
    try go(&fx, 2);
    try fx.rt.run(.{ .move = .line_end });
    try fx.rt.run(.{ .insert = "X" });
    try go(&fx, 18);
    try fx.rt.run(.{ .move = .line_end });
    try fx.rt.run(.{ .insert = "Y" });
    var v = try view(&fx, arena.allocator());
    try testing.expectEqual(@as(usize, 2), v.hunks.len);
    try testing.expectEqual(@as(usize, 2), v.hunks[0].goto_line);
    try testing.expectEqual(@as(usize, 18), v.hunks[1].goto_line);
    // a change on line 6: its context (lines 3 to 9) touches the first one (up to line 5), so there is one hunk
    try fx.rt.run(.undo);
    try go(&fx, 6);
    try fx.rt.run(.{ .move = .line_end });
    try fx.rt.run(.{ .insert = "Z" });
    v = try view(&fx, arena.allocator());
    try testing.expectEqual(@as(usize, 1), v.hunks.len);
    try testing.expectEqual(@as(usize, 2), v.hunks[0].goto_line);
}

test "a new file is untracked, and with version control off nothing is available" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try fx.put("new.txt", "hello\n");
    _ = try fx.rt.open("new.txt");
    try fx.rt.poll(); // the entry for the file is made by a poll
    try testing.expectEqual(core.DiffStatus.untracked, (try view(&fx, arena.allocator())).status);
    fx.rt.vcs.enabled = false;
    try testing.expectEqual(core.DiffStatus.unavailable, (try view(&fx, arena.allocator())).status);
}

test "the version moves with the text and with the buffer, and not otherwise" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    _ = try fx.rt.open("a.txt");
    try fx.rt.poll();
    const v0 = fx.rt.diffVersion();
    try testing.expectEqual(v0, fx.rt.diffVersion());
    try fx.rt.run(.{ .insert = "X" });
    const v1 = fx.rt.diffVersion();
    try testing.expect(v1 != v0);
    try testing.expectEqual(v1, fx.rt.diffVersion());
    try fx.rt.run(.undo);
    try testing.expect(fx.rt.diffVersion() != v1);
}
