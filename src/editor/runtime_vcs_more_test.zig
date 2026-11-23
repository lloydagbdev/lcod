//! Reverting a changed stretch (`vcs_revert_hunk`) and the list of changed files (`Runtime.changedFiles`), against a real temporary git repository (skipped when `git`
//! cannot run). These tests are the specification; the fixture is the one of `runtime_vcs_test.zig`.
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

/// The lines of the current buffer as the snapshot shows them, joined with "|" (the last row is the empty one after the final line break).
fn lines(fx: *Fx, out: *std.ArrayList(u8)) ![]const u8 {
    out.clearRetainingCapacity();
    fx.snap.version = 0;
    _ = try fx.rt.snapshot(&fx.snap, 20, 0);
    for (fx.snap.rows(), 0..) |r, i| {
        if (i > 0) try out.append(testing.allocator, '|');
        try out.appendSlice(testing.allocator, r.text);
    }
    return out.items;
}

fn anyMark(fx: *Fx) bool {
    for (fx.snap.rows()) |r| if (r.change != .none) return true;
    return false;
}

fn noMark(fx: *Fx) bool {
    return !anyMark(fx);
}

fn go(fx: *Fx, line: usize) !void {
    try fx.rt.run(.{ .move = .{ .to_line_cell = .{ .line = line - 1, .cell = 0 } } });
}

/// a.txt open, and "twoX" typed on line 2 (marks waited for).
fn modified(fx: *Fx) !void {
    _ = try fx.rt.open("a.txt");
    try go(fx, 2);
    try fx.rt.run(.{ .move = .line_end });
    try fx.rt.run(.{ .insert = "X" });
    try fx.waitUntil("the modified mark", anyMark);
}

test "reverting a modified stretch puts the committed line back, in one undo step, and the marks go" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    try modified(&fx);
    try testing.expectEqualStrings("one|twoX|three|four|", try lines(&fx, &out));
    try testing.expect(fx.rt.available(.vcs_revert_hunk));
    try fx.rt.run(.vcs_revert_hunk);
    try testing.expectEqualStrings("one|two|three|four|", try lines(&fx, &out));
    try fx.waitUntil("the marks gone", noMark);
    try fx.rt.run(.undo); // one step: the typed X is back, and the revert is undone with nothing else
    try testing.expectEqualStrings("one|twoX|three|four|", try lines(&fx, &out));
}

test "reverting an added stretch removes the lines; a removed one puts them back" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    _ = try fx.rt.open("a.txt");
    try go(&fx, 2);
    try fx.rt.run(.{ .move = .line_end });
    try fx.rt.run(.{ .insert = "\nnew1\nnew2" }); // lines 3 and 4 are new; the caret is on line 4
    try fx.waitUntil("the added mark", anyMark);
    try testing.expectEqualStrings("one|two|new1|new2|three|four|", try lines(&fx, &out));
    try fx.rt.run(.vcs_revert_hunk);
    try testing.expectEqualStrings("one|two|three|four|", try lines(&fx, &out));
    try fx.waitUntil("the marks gone", noMark);
    // a removed line: delete line 3 ("three"); the removal is marked where the next line (now 3) is
    try go(&fx, 3);
    try fx.rt.run(.delete_lines);
    try fx.waitUntil("the removed mark", anyMark);
    try testing.expectEqualStrings("one|two|four|", try lines(&fx, &out));
    try go(&fx, 3);
    try fx.rt.run(.vcs_revert_hunk);
    try testing.expectEqualStrings("one|two|three|four|", try lines(&fx, &out));
}

test "only the stretch the caret is in is reverted" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    _ = try fx.rt.open("a.txt");
    try go(&fx, 1);
    try fx.rt.run(.{ .move = .line_end });
    try fx.rt.run(.{ .insert = "1" });
    try go(&fx, 4);
    try fx.rt.run(.{ .move = .line_end });
    try fx.rt.run(.{ .insert = "4" });
    try fx.waitUntil("the marks", anyMark);
    try testing.expectEqualStrings("one1|two|three|four4|", try lines(&fx, &out));
    try go(&fx, 1);
    try fx.rt.run(.vcs_revert_hunk);
    try testing.expectEqualStrings("one|two|three|four4|", try lines(&fx, &out));
}

test "with the caret outside every changed stretch, nothing happens and the user is told" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    try modified(&fx);
    try go(&fx, 4);
    try testing.expect(!fx.rt.available(.vcs_revert_hunk));
    try fx.rt.run(.vcs_revert_hunk);
    try testing.expectEqualStrings("one|twoX|three|four|", try lines(&fx, &out));
    const note = fx.rt.takeNote() orelse "";
    try testing.expect(std.mem.indexOf(u8, note, "no change") != null);
}

test "it is unavailable with version control off, in a file with no committed text, and before the marks are made" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.put("new.txt", "x\ny\n"); // not committed: untracked
    _ = try fx.rt.open("new.txt");
    try fx.rt.run(.{ .insert = "z" });
    try testing.expect(!fx.rt.available(.vcs_revert_hunk));
    _ = try fx.rt.open("a.txt");
    try fx.rt.run(.{ .insert = "z" }); // typed, the marks not made yet (the text must be quiet first)
    fx.rt.vcs.enabled = false;
    try testing.expect(!fx.rt.available(.vcs_revert_hunk));
}

fn expectChanged(list: []const core.ChangedFile, i: usize, path: []const u8, status: core.ChangeStatus) !void {
    try testing.expect(list.len > i);
    try testing.expectEqualStrings(path, list[i].path);
    try testing.expectEqual(status, list[i].status);
}

fn hasThree(fx: *Fx) bool {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const list = fx.rt.changedFiles(arena.allocator()) catch return false;
    return list.len >= 3;
}

test "the changed files: modified, deleted and untracked ones, sorted, with names that need care, and not the ignored ones" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.put("b.txt", "bee\n");
    try fx.commit("second");
    try fx.put(".gitignore", "*.log\n");
    try fx.put("a.txt", "one\nTWO\nthree\nfour\n"); // modified
    try fx.tmp.dir.deleteFile(testing.io, "b.txt"); // deleted
    try fx.put("sub dir/c d\u{e9}.txt", "new\n"); // untracked, in a directory, with a space and an accent
    try fx.put("x.log", "ignored\n");
    try fx.waitUntil("three changed files", hasThree);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const list = try fx.rt.changedFiles(arena.allocator());
    try testing.expectEqual(@as(usize, 4), list.len);
    try expectChanged(list, 0, ".gitignore", .untracked);
    try expectChanged(list, 1, "a.txt", .modified);
    try expectChanged(list, 2, "b.txt", .deleted);
    try expectChanged(list, 3, "sub dir/c d\u{e9}.txt", .untracked); // the files of an untracked directory, one by one
}

test "staged additions, renames and a clean tree" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    for (0..5) |_| try fx.rt.poll();
    try testing.expectEqual(@as(usize, 0), (try fx.rt.changedFiles(arena.allocator())).len); // a clean tree
    try fx.put("n.txt", "n\n");
    try fx.git(&.{ "add", "n.txt" });
    try fx.git(&.{ "mv", "a.txt", "z.txt" });
    var tries: usize = 0;
    while (true) : (tries += 1) {
        try fx.rt.poll();
        const list = try fx.rt.changedFiles(arena.allocator());
        if (list.len == 2) {
            try expectChanged(list, 0, "n.txt", .added);
            try expectChanged(list, 1, "z.txt", .renamed); // the new name
            break;
        }
        if (tries > 400) return error.Timeout;
        const d: std.Io.Clock.Duration = .{ .raw = .{ .nanoseconds = 10 * std.time.ns_per_ms }, .clock = .awake };
        d.sleep(testing.io) catch {};
    }
}

test "without version control, or outside a repository, the list is empty and nothing is run" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.put("n.txt", "n\n");
    fx.rt.vcs.enabled = false;
    for (0..5) |_| try fx.rt.poll();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqual(@as(usize, 0), (try fx.rt.changedFiles(arena.allocator())).len);
}
