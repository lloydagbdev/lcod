//! The changes list through the runtime, against a real temporary git repository (skipped when `git` cannot run). These tests are the specification; the implementation
//! is `runtime_changes.zig`.
const std = @import("std");
const core = @import("root.zig");

const testing = std.testing;
const Runtime = core.Runtime;

const Fx = struct {
    tmp: testing.TmpDir,
    root: [:0]u8,
    rt: Runtime,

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

    fn init(fx: *Fx) !void {
        fx.tmp = testing.tmpDir(.{ .iterate = true });
        errdefer fx.tmp.cleanup();
        fx.root = try fx.tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
        errdefer testing.allocator.free(fx.root);
        try fx.git(&.{ "init", "-q" });
        try fx.git(&.{ "symbolic-ref", "HEAD", "refs/heads/main" });
        try fx.tmp.dir.writeFile(testing.io, .{ .sub_path = "a.txt", .data = "one\ntwo\nthree\nfour\n" });
        try fx.tmp.dir.writeFile(testing.io, .{ .sub_path = "b.txt", .data = "alpha\nbeta\n" });
        try fx.git(&.{ "add", "." });
        try fx.git(&.{ "-c", "user.name=t", "-c", "user.email=t@example.com", "-c", "commit.gpgsign=false", "commit", "-q", "-m", "first" });
        fx.rt = try Runtime.init(testing.allocator, testing.io, fx.root, "scratch", "");
        fx.rt.vcs.enabled = true;
        fx.rt.vcs.quiet_ms = 0;
        fx.rt.vcs.head_poll_ms = 0;
    }

    fn deinit(fx: *Fx) void {
        fx.rt.deinit();
        testing.allocator.free(fx.root);
        fx.tmp.cleanup();
    }

    /// Polls until the list has `n` hits, then returns it (free with `Runtime.freeHits`).
    fn waitHits(fx: *Fx, n: usize) !core.SearchHits {
        for (0..400) |_| {
            try fx.rt.poll();
            const hits = try fx.rt.changeHits(testing.allocator);
            if (hits.items.len == n) return hits;
            Runtime.freeHits(testing.allocator, hits);
            testing.io.sleep(.fromMilliseconds(10), .awake) catch {};
        }
        return error.Timeout;
    }
};

test "nothing changed, or no version control: an empty list" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    _ = try fx.rt.open("a.txt");
    const hits = try fx.rt.changeHits(testing.allocator);
    defer Runtime.freeHits(testing.allocator, hits);
    try testing.expectEqual(@as(usize, 0), hits.items.len);
    try testing.expect(!hits.truncated);
}

test "one hit per hunk, by path then line, with the mark's word and the first line of the hunk" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    _ = try fx.rt.open("b.txt");
    try fx.rt.run(.{ .move = .{ .to_line_col = .{ .line = 0, .col = 0 } } });
    try fx.rt.run(.{ .insert = "X" }); // b.txt line 0: modified
    _ = try fx.rt.open("a.txt");
    try fx.rt.run(.{ .move = .{ .to_line_col = .{ .line = 1, .col = 0 } } });
    try fx.rt.run(.{ .insert = "TWO\n" }); // a.txt: a line added before `two` (line 1)
    try fx.rt.run(.{ .move = .doc_end });
    try fx.rt.run(.{ .insert = "five\nsix\n" }); // a.txt: two lines added at the end: ONE hunk
    const hits = try fx.waitHits(3);
    defer Runtime.freeHits(testing.allocator, hits);
    try testing.expectEqualStrings("a.txt", hits.items[0].path); // a.txt before b.txt although b.txt was opened first
    try testing.expectEqual(@as(usize, 1), hits.items[0].line);
    try testing.expectEqual(@as(usize, 0), hits.items[0].col);
    try testing.expectEqualStrings("added: TWO", hits.items[0].text);
    try testing.expectEqualStrings("a.txt", hits.items[1].path);
    try testing.expectEqual(@as(usize, 5), hits.items[1].line);
    try testing.expectEqualStrings("added: five", hits.items[1].text);
    try testing.expectEqualStrings("b.txt", hits.items[2].path);
    try testing.expectEqual(@as(usize, 0), hits.items[2].line);
    try testing.expectEqualStrings("modified: Xalpha", hits.items[2].text);
}

test "a removed line is a hunk of its own, on the line that follows it" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    _ = try fx.rt.open("a.txt");
    try fx.rt.run(.{ .move = .{ .to_line_col = .{ .line = 1, .col = 0 } } });
    try fx.rt.run(.delete_lines);
    const hits = try fx.waitHits(1);
    defer Runtime.freeHits(testing.allocator, hits);
    try testing.expectEqual(@as(usize, 1), hits.items[0].line);
    try testing.expectEqualStrings("removed: three", hits.items[0].text);
}
