//! Blame of the caret's line in the status bar (`Runtime.blameText`, `Snapshot.blame`), against a real temporary git repository with two commits (skipped when
//! `git` cannot run). These tests are the specification; the implementation is `serviceBlame` and `blameText` in `runtime_vcs.zig`.
//! The repository: `a.txt` is `one two three four`; the first commit (message `first`, author `Ada`) has all four lines and the second (`second`, author `Bob`)
//! changed line 3 to `THREE`. `untracked.txt` is not committed.
const std = @import("std");
const core = @import("root.zig");

const testing = std.testing;

const Fx = struct {
    tmp: testing.TmpDir,
    root: [:0]u8,
    rt: core.Runtime,
    snap: core.Snapshot,

    fn git(fx: *Fx, argv: []const []const u8) !void {
        var full: [24][]const u8 = undefined;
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

    fn commit(fx: *Fx, who: []const u8, message: []const u8) !void {
        var name: [64]u8 = undefined;
        const user = try std.fmt.bufPrint(&name, "user.name={s}", .{who});
        try fx.git(&.{ "add", "." });
        try fx.git(&.{ "-c", user, "-c", "user.email=t@example.com", "-c", "commit.gpgsign=false", "commit", "-q", "-m", message });
    }

    fn put(fx: *Fx, path: []const u8, data: []const u8) !void {
        try fx.tmp.dir.writeFile(testing.io, .{ .sub_path = path, .data = data });
    }

    fn init(fx: *Fx) !void {
        fx.tmp = testing.tmpDir(.{ .iterate = true });
        errdefer fx.tmp.cleanup();
        fx.root = try fx.tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
        errdefer testing.allocator.free(fx.root);
        try fx.git(&.{ "init", "-q" });
        try fx.git(&.{ "symbolic-ref", "HEAD", "refs/heads/main" });
        try fx.put("a.txt", "one\ntwo\nthree\nfour\n");
        try fx.commit("Ada", "first");
        try fx.put("a.txt", "one\ntwo\nTHREE\nfour\n");
        try fx.commit("Bob", "second");
        try fx.put("untracked.txt", "x\n");
        fx.rt = try core.Runtime.init(testing.allocator, testing.io, fx.root, "scratch", "");
        errdefer fx.rt.deinit();
        fx.rt.vcs.enabled = true;
        fx.rt.vcs.quiet_ms = 0;
        fx.rt.vcs.head_poll_ms = 0;
        fx.rt.vcs.changed_poll_ms = 0;
        fx.rt.vcs.blame_quiet_ms = 0;
        fx.snap = core.Snapshot.init(testing.allocator);
    }

    fn deinit(fx: *Fx) void {
        fx.snap.deinit();
        fx.rt.deinit();
        testing.allocator.free(fx.root);
        fx.tmp.cleanup();
    }

    /// Polls (and takes a snapshot) until the blame text satisfies `ok` (a few seconds at most), then returns it (borrowed until the next poll).
    fn waitBlame(fx: *Fx, what: []const u8, ok: *const fn ([]const u8) bool) ![]const u8 {
        for (0..400) |_| {
            try fx.rt.poll();
            _ = try fx.rt.snapshot(&fx.snap, 20, 0);
            if (ok(fx.rt.blameText())) return fx.rt.blameText();
            const d: std.Io.Clock.Duration = .{ .raw = .{ .nanoseconds = 10 * std.time.ns_per_ms }, .clock = .awake };
            d.sleep(testing.io) catch {};
        }
        std.debug.print("never: {s} (last: '{s}')\n", .{ what, fx.rt.blameText() });
        return error.TestUnexpectedResult;
    }

    /// Polls a few times and says nothing was found: for the cases where the text must stay empty.
    fn staysEmpty(fx: *Fx) !void {
        for (0..40) |_| {
            try fx.rt.poll();
            _ = try fx.rt.snapshot(&fx.snap, 20, 0);
            try testing.expectEqualStrings("", fx.rt.blameText());
            try testing.expectEqualStrings("", fx.snap.blame);
            const d: std.Io.Clock.Duration = .{ .raw = .{ .nanoseconds = 5 * std.time.ns_per_ms }, .clock = .awake };
            d.sleep(testing.io) catch {};
        }
    }
};

fn go(fx: *Fx, line: usize) !void {
    try fx.rt.run(.{ .move = .{ .to_line_cell = .{ .line = line - 1, .cell = 0 } } });
}

fn isFirst(t: []const u8) bool {
    return std.mem.startsWith(u8, t, "Ada, ") and std.mem.endsWith(u8, t, ": first");
}

fn isSecond(t: []const u8) bool {
    return std.mem.startsWith(u8, t, "Bob, ") and std.mem.endsWith(u8, t, ": second");
}

fn isNotCommitted(t: []const u8) bool {
    return std.mem.eql(u8, t, "Not committed yet");
}

fn nonEmpty(t: []const u8) bool {
    return t.len > 0;
}

test "the caret's line is blamed: the author, the age and the summary, in the runtime and in the snapshot" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    _ = try fx.rt.open("a.txt");
    try go(&fx, 1);
    const t = try fx.waitBlame("line 1 blamed to the first commit", isFirst);
    try testing.expect(std.mem.indexOf(u8, t, "just now") != null); // the commits were made seconds ago
    try testing.expectEqualStrings(fx.rt.blameText(), fx.snap.blame);
}

test "moving the caret to a line of another commit changes the text" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    _ = try fx.rt.open("a.txt");
    try go(&fx, 1);
    _ = try fx.waitBlame("first", isFirst);
    try go(&fx, 3);
    try testing.expectEqualStrings("", fx.rt.blameText()); // at once: the old text is for another line, so it is not shown
    _ = try fx.waitBlame("second", isSecond);
    try go(&fx, 4);
    _ = try fx.waitBlame("first again", isFirst);
}

test "the caret must stay on a line before git is asked: while it keeps moving no text is made" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    fx.rt.vcs.blame_quiet_ms = 60_000; // never within this test
    _ = try fx.rt.open("a.txt");
    try go(&fx, 3);
    try fx.staysEmpty();
}

test "a changed line of an unsaved buffer says Not committed yet, the other lines say nothing, and saving brings the blame back" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    _ = try fx.rt.open("a.txt");
    try go(&fx, 1);
    _ = try fx.waitBlame("first", isFirst);
    try go(&fx, 2);
    try fx.rt.run(.{ .move = .line_end });
    try fx.rt.run(.{ .insert = "X" }); // line 2 changed, the buffer is dirty
    _ = try fx.waitBlame("not committed", isNotCommitted);
    try go(&fx, 4);
    for (0..40) |_| { // the disk file's line numbers are not the buffer's now unless nothing moved; the rule is: only changed lines speak
        try fx.rt.poll();
        _ = try fx.rt.snapshot(&fx.snap, 20, 0);
        try testing.expectEqualStrings("", fx.rt.blameText());
    }
    try go(&fx, 2);
    _ = try fx.waitBlame("not committed again", isNotCommitted);
    try fx.rt.run(.{ .file = .save });
    _ = try fx.waitBlame("after the save the line is blamed on the disk file: still not committed", isNotCommitted);
    try go(&fx, 1);
    _ = try fx.waitBlame("first after the save", isFirst);
}

test "a new commit is noticed: the line's text follows the repository" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    // line 4 is changed on disk and not committed when the file is opened; committing it leaves the file as it is, so the buffer is not read again
    try fx.put("a.txt", "one\ntwo\nTHREE\nFOUR\n");
    _ = try fx.rt.open("a.txt");
    try go(&fx, 4);
    _ = try fx.waitBlame("not committed", isNotCommitted);
    try fx.commit("Bob", "second");
    _ = try fx.waitBlame("second after the commit", isSecond);
}

test "no text: an untracked file, a buffer with no file, version control off, blame off, no repository" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    _ = try fx.rt.open("untracked.txt");
    try fx.staysEmpty();

    _ = try fx.rt.open("a.txt");
    try go(&fx, 1);
    _ = try fx.waitBlame("first", isFirst);
    fx.rt.vcs.blame_enabled = false;
    try fx.rt.poll();
    try testing.expectEqualStrings("", fx.rt.blameText()); // off: nothing, at once
    fx.rt.vcs.blame_enabled = true;
    _ = try fx.waitBlame("first again", isFirst);
    fx.rt.vcs.enabled = false;
    try testing.expectEqualStrings("", fx.rt.blameText());
}

test "outside a repository the text is empty and nothing fails" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(root);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.txt", .data = "one\n" });
    var rt = try core.Runtime.init(testing.allocator, testing.io, root, "scratch", "");
    defer rt.deinit();
    rt.vcs.enabled = true;
    rt.vcs.blame_quiet_ms = 0;
    _ = try rt.open("a.txt");
    for (0..20) |_| {
        try rt.poll();
        try testing.expectEqualStrings("", rt.blameText());
    }
}
