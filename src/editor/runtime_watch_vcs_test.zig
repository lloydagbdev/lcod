//! Version control driven by the directory watcher: a file written in a watched directory makes `git status` run without waiting for its
//! timer. Against a real temporary git repository; skipped when `git` cannot run. Modeled on `runtime_vcs_test.zig`.
const std = @import("std");
const builtin = @import("builtin");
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

    fn commit(fx: *Fx, message: []const u8) !void {
        try fx.git(&.{ "add", "." });
        try fx.git(&.{ "-c", "user.name=t", "-c", "user.email=t@example.com", "-c", "commit.gpgsign=false", "commit", "-q", "-m", message });
    }

    fn init(fx: *Fx) !void {
        fx.tmp = testing.tmpDir(.{ .iterate = true });
        errdefer fx.tmp.cleanup();
        fx.root = try fx.tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
        errdefer testing.allocator.free(fx.root);
        try fx.git(&.{ "init", "-q" });
        try fx.git(&.{ "symbolic-ref", "HEAD", "refs/heads/main" });
        try fx.tmp.dir.writeFile(testing.io, .{ .sub_path = "a.txt", .data = "one\n" });
        try fx.commit("first");
        fx.rt = try core.Runtime.init(testing.allocator, testing.io, fx.root, "scratch", "");
        errdefer fx.rt.deinit();
        fx.rt.lsp.enabled = false;
        fx.rt.syn.enabled = false;
        fx.rt.dap.enabled = false;
        fx.rt.vcs.enabled = true;
        fx.rt.vcs.quiet_ms = 0;
        fx.rt.vcs.head_poll_ms = 1_000_000; // only a watcher event (or the safety net) may look at HEAD
        fx.rt.vcs.changed_poll_ms = 1_000_000; // neither status timer comes due during the test
        fx.rt.poll_interval_ms = 1_000_000; // the disk timer never comes due either
    }

    fn deinit(fx: *Fx) void {
        fx.rt.deinit();
        testing.allocator.free(fx.root);
        fx.tmp.cleanup();
    }

    fn changed(fx: *Fx, name: []const u8) bool {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const list = fx.rt.changedFiles(arena.allocator()) catch return false;
        for (list) |f| if (std.mem.eql(u8, f.path, name)) return true;
        return false;
    }
};

test "a file written in a watched directory reaches the changed list without the status timer" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    // The first poll finds the repository; the second gives the watcher the git directory too.
    try fx.rt.poll();
    try fx.rt.poll();
    try testing.expect(!fx.changed("b.txt"));
    try fx.tmp.dir.writeFile(testing.io, .{ .sub_path = "b.txt", .data = "bee\n" });
    // Let the watcher report the write. With the interval at a virtual never, an event alone may not run `git status` yet.
    for (0..20) |_| {
        try fx.rt.poll();
        std.Io.sleep(testing.io, .fromMilliseconds(10), .awake) catch {};
    }
    try testing.expect(!fx.changed("b.txt"));
    // A short interval now: `git status` is due only if the watcher set the dirty flag (the event waits for its interval, then runs). A
    // watcher that said nothing would wait for the thirty-second safety net, far past this test.
    fx.rt.vcs.changed_poll_ms = 50;
    const started = std.Io.Timestamp.now(testing.io, .awake);
    var seen = false;
    for (0..300) |_| { // three seconds at most; the safety net is thirty, so only the event can be this quick
        try fx.rt.poll();
        if (fx.changed("b.txt")) {
            seen = true;
            break;
        }
        std.Io.sleep(testing.io, .fromMilliseconds(10), .awake) catch {};
    }
    try testing.expect(seen);
    // It was the watcher: with nothing said the status would wait for the safety net, long after this.
    try testing.expect(started.durationTo(std.Io.Timestamp.now(testing.io, .awake)).nanoseconds < 3 * std.time.ns_per_s);
}
