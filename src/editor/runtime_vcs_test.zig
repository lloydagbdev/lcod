//! Version control in the runtime: these tests are the specification of `runtime_vcs.zig` and its wiring in `runtime.zig` and the snapshot. They run
//! against a real temporary git repository and are skipped when `git` cannot run.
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

fn branchIsMain(fx: *Fx) bool {
    return std.mem.eql(u8, fx.snap.branch, "main");
}

test "the branch is in the snapshot, and nothing is marked in a file that is as committed" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    _ = try fx.rt.open("a.txt");
    try fx.waitUntil("the branch", branchIsMain);
    for (0..4) |line| try testing.expectEqual(core.ChangeMark.none, fx.changeOf(line));
    try testing.expectEqualStrings("main", fx.rt.vcsBranch());
}

test "a crlf file as committed has no marks: the base is compared without its carriage returns" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.put("b.txt", "one\r\ntwo\r\n");
    try fx.commit("crlf");
    _ = try fx.rt.open("b.txt");
    try fx.waitUntil("the branch", branchIsMain);
    _ = try fx.rt.snapshot(&fx.snap, 20, 0);
    try testing.expect(fx.snap.crlf);
    for (0..2) |line| try testing.expectEqual(core.ChangeMark.none, fx.changeOf(line));
}

fn line1Modified(fx: *Fx) bool {
    return fx.changeOf(1) == .modified;
}
fn line4Added(fx: *Fx) bool {
    return fx.changeOf(4) == .added or fx.changeOf(3) == .added;
}
fn marksGone(fx: *Fx) bool {
    for (fx.snap.rows()) |r| if (r.change != .none) return false;
    return true;
}

test "the marks follow the text as it is typed: modified, added, removed, and gone when it is as committed again" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    _ = try fx.rt.open("a.txt");
    try fx.waitUntil("the branch", branchIsMain);

    try fx.rt.run(.{ .move = .{ .to_line_col = .{ .line = 1, .col = 0 } } });
    try fx.rt.run(.{ .insert = "X" }); // "Xtwo"
    try fx.waitUntil("line 1 modified", line1Modified);
    try testing.expectEqual(core.ChangeMark.none, fx.changeOf(0));
    try testing.expectEqual(core.ChangeMark.none, fx.changeOf(2));

    try fx.rt.run(.undo);
    try fx.waitUntil("the marks gone after undo", marksGone);

    // a line added at the end
    try fx.rt.run(.{ .move = .doc_end });
    try fx.rt.run(.{ .insert = "five\n" });
    try fx.waitUntil("an added line", line4Added);

    // a line removed: the mark is on the line that follows it
    try fx.rt.run(.undo);
    try fx.waitUntil("gone again", marksGone);
    try fx.rt.run(.{ .move = .{ .to_line_col = .{ .line = 1, .col = 0 } } });
    try fx.rt.run(.delete_lines);
    try fx.waitUntil("a removal", struct {
        fn f(f2: *Fx) bool {
            return f2.changeOf(1) == .removed;
        }
    }.f);
}

test "saving does not change what the file is compared with: the commit is the base" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    _ = try fx.rt.open("a.txt");
    try fx.waitUntil("the branch", branchIsMain);
    try fx.rt.run(.{ .move = .{ .to_line_col = .{ .line = 1, .col = 0 } } });
    try fx.rt.run(.{ .insert = "X" });
    try fx.waitUntil("line 1 modified", line1Modified);
    try fx.rt.run(.{ .file = .save });
    try fx.waitUntil("still modified after the save", line1Modified);
}

test "the next and previous change commands go through the runtime to the buffer" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    _ = try fx.rt.open("a.txt");
    try fx.waitUntil("the branch", branchIsMain);
    try testing.expect(!fx.rt.available(.vcs_next_change)); // no changes yet
    try fx.rt.run(.{ .move = .{ .to_line_col = .{ .line = 2, .col = 0 } } });
    try fx.rt.run(.{ .insert = "X" });
    try fx.waitUntil("line 2 modified", struct {
        fn f(f2: *Fx) bool {
            return f2.changeOf(2) == .modified;
        }
    }.f);
    try testing.expect(fx.rt.available(.vcs_next_change));
    try fx.rt.run(.{ .move = .doc_start });
    try fx.rt.run(.vcs_next_change);
    _ = try fx.rt.snapshot(&fx.snap, 20, 0);
    try testing.expectEqual(@as(usize, 2), fx.snap.position.line);
}

fn branchIsFeature(fx: *Fx) bool {
    return std.mem.eql(u8, fx.snap.branch, "feature/x");
}

test "a new commit or another branch is noticed: the marks and the branch are made again" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    _ = try fx.rt.open("a.txt");
    try fx.waitUntil("the branch", branchIsMain);
    try fx.rt.run(.{ .move = .{ .to_line_col = .{ .line = 1, .col = 0 } } });
    try fx.rt.run(.{ .insert = "X" });
    try fx.waitUntil("line 1 modified", line1Modified);
    try fx.rt.run(.{ .file = .save });

    // the change is committed from outside: the file is now as committed
    try fx.git(&.{ "checkout", "-q", "-b", "feature/x" });
    try fx.commit("second");
    try fx.waitUntil("the other branch", branchIsFeature);
    try fx.waitUntil("no marks: the buffer is the commit", marksGone);
}

test "a commit on the current branch is noticed: the marks go and the branch stays main" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    _ = try fx.rt.open("a.txt");
    try fx.waitUntil("the branch", branchIsMain);
    try fx.rt.run(.{ .move = .{ .to_line_col = .{ .line = 1, .col = 0 } } });
    try fx.rt.run(.{ .insert = "X" });
    try fx.waitUntil("line 1 modified", line1Modified);
    try fx.rt.run(.{ .file = .save });

    // committed from a terminal on the same branch: `HEAD` still says `ref: refs/heads/main`, the ref file is what changed
    try fx.commit("second");
    try fx.waitUntil("no marks after the commit", marksGone);
    try testing.expectEqualStrings("main", fx.snap.branch);
    try testing.expect(branchIsMain(&fx));
}

test "a file that is not committed, and a directory that is not a repository, have no marks and no branch" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.put("new.txt", "brand\nnew\n");
    _ = try fx.rt.open("new.txt");
    try fx.waitUntil("the branch", branchIsMain);
    try fx.rt.run(.{ .insert = "x" });
    try fx.rt.poll();
    _ = try fx.rt.snapshot(&fx.snap, 20, 0);
    try testing.expect(marksGone(&fx)); // untracked: nothing is shown

    // a runtime whose root is not in a repository (the temporary directory is made outside any: a directory with its own, empty .git marker is no
    // repository either, so use a directory that has none above it)
    var plain = testing.tmpDir(.{ .iterate = true });
    defer plain.cleanup();
    try plain.dir.writeFile(testing.io, .{ .sub_path = "p.txt", .data = "p\n" });
    const proot = try plain.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(proot);
    var rt = try core.Runtime.init(testing.allocator, testing.io, proot, "scratch", "");
    defer rt.deinit();
    rt.vcs.enabled = true;
    rt.vcs.head_poll_ms = 0;
    var snap = core.Snapshot.init(testing.allocator);
    defer snap.deinit();
    _ = try rt.open("p.txt");
    try rt.poll();
    _ = try rt.snapshot(&snap, 20, 0);
    // (when the machine's temporary files live inside a repository, that repository is found: then there is a branch and the test says nothing)
    if (snap.branch.len == 0) try testing.expectEqualStrings("", rt.vcsBranch());
}

test "version control is off unless turned on: no branch, no marks, no process" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    fx.rt.vcs.enabled = false;
    _ = try fx.rt.open("a.txt");
    try fx.rt.run(.{ .insert = "X" });
    for (0..5) |_| try fx.rt.poll();
    _ = try fx.rt.snapshot(&fx.snap, 20, 0);
    try testing.expectEqualStrings("", fx.snap.branch);
    try testing.expect(marksGone(&fx));
    try testing.expect(!fx.rt.available(.vcs_next_change));
}
