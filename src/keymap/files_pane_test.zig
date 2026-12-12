//! The files tree's model (`files_pane.zig`): the rows of a real temporary git repository, the keys, the marks of what git says changed, and the tree following the disk.
//! These tests are the specification. They skip when `git` cannot run.
const std = @import("std");
const editor = @import("editor");
const keymap = @import("root.zig");

const testing = std.testing;
const gpa = testing.allocator;
const Pane = keymap.files_pane.Pane;

const Fx = struct {
    tmp: testing.TmpDir,
    root: [:0]u8,
    rt: editor.Runtime,
    pane: Pane = .{},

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

    fn put(fx: *Fx, path: []const u8, data: []const u8) !void {
        if (std.fs.path.dirname(path)) |d| try fx.tmp.dir.createDirPath(testing.io, d);
        try fx.tmp.dir.writeFile(testing.io, .{ .sub_path = path, .data = data });
    }

    /// A repository with `a.txt`, `docs/guide.md`, `src/main.zig` and `src/util.zig` committed, `*.log` and `out/` ignored, and a runtime with version control on.
    fn init(fx: *Fx) !void {
        fx.pane = .{};
        fx.tmp = testing.tmpDir(.{ .iterate = true });
        errdefer fx.tmp.cleanup();
        fx.root = try fx.tmp.dir.realPathFileAlloc(testing.io, ".", gpa);
        errdefer gpa.free(fx.root);
        try fx.git(&.{ "init", "-q" });
        try fx.put(".gitignore", "*.log\nout/\n");
        try fx.put("a.txt", "a\n");
        try fx.put("docs/guide.md", "g\n");
        try fx.put("src/main.zig", "m\n");
        try fx.put("src/util.zig", "u\n");
        try fx.put("run.log", "ignored\n");
        try fx.put("out/x.o", "ignored\n");
        try fx.git(&.{ "add", "." });
        try fx.git(&.{ "-c", "user.name=t", "-c", "user.email=t@example.com", "-c", "commit.gpgsign=false", "commit", "-q", "-m", "first" });
        fx.rt = try editor.Runtime.init(gpa, testing.io, fx.root, "scratch", "");
        errdefer fx.rt.deinit();
        fx.rt.vcs.enabled = true;
        fx.rt.vcs.quiet_ms = 0;
        fx.rt.vcs.head_poll_ms = 0;
        fx.rt.vcs.changed_poll_ms = 0;
    }

    fn deinit(fx: *Fx) void {
        fx.pane.deinit(gpa);
        fx.rt.deinit();
        gpa.free(fx.root);
        fx.tmp.cleanup();
    }

    fn sync(fx: *Fx) !bool {
        try fx.rt.poll();
        return fx.pane.sync(gpa, &fx.rt);
    }

    fn names(fx: *Fx, out: *std.ArrayList(u8)) !void {
        out.clearRetainingCapacity();
        for (fx.pane.rows) |r| {
            try out.appendSlice(gpa, r.path);
            if (r.folder) try out.append(gpa, '/');
            try out.append(gpa, ' ');
        }
    }

    fn key(fx: *Fx, k: keymap.files_pane.Key) !keymap.files_pane.Effect {
        return fx.pane.key(gpa, k, 10);
    }

    /// Polls and syncs until the rows spell `want` (the paths, folders with a slash, separated by spaces), a few seconds at most.
    fn waitRows(fx: *Fx, want: []const u8) !void {
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(gpa);
        for (0..400) |_| {
            _ = try fx.sync();
            try fx.names(&buf);
            if (std.mem.eql(u8, std.mem.trimEnd(u8, buf.items, " "), want)) return;
            const d: std.Io.Clock.Duration = .{ .raw = .{ .nanoseconds = 10 * std.time.ns_per_ms }, .clock = .awake };
            d.sleep(testing.io) catch {};
        }
        std.debug.print("never: {s}\nlast:  {s}\n", .{ want, buf.items });
        return error.TestUnexpectedResult;
    }

    fn rowOf(fx: *Fx, path: []const u8) ?keymap.files_pane.Row {
        for (fx.pane.rows) |r| if (std.mem.eql(u8, r.path, path)) return r;
        return null;
    }
};

test "the root lists folders first, then files by name; what git ignores is left out until asked for" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try testing.expect(try fx.sync());
    try fx.waitRows("docs/ src/ .gitignore a.txt");
    try testing.expect(!try fx.pane.sync(gpa, &fx.rt)); // nothing moved since: no new build
    _ = try fx.key(.toggle_ignored);
    try fx.waitRows("docs/ out/ src/ .gitignore a.txt run.log");
    try testing.expect(fx.rowOf("out").?.ignored and fx.rowOf("run.log").?.ignored);
    _ = try fx.key(.toggle_ignored);
    try fx.waitRows("docs/ src/ .gitignore a.txt");
}

test "Right opens a folder, again goes into it, Left closes it or goes to the parent, Enter on a file opens it" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.waitRows("docs/ src/ .gitignore a.txt");
    _ = try fx.key(.down); // src
    _ = try fx.key(.right);
    _ = try fx.sync();
    try fx.waitRows("docs/ src/ src/main.zig src/util.zig .gitignore a.txt");
    _ = try fx.key(.right); // into it
    try testing.expectEqualStrings("src/main.zig", fx.pane.rows[fx.pane.cursor].path);
    _ = try fx.key(.down);
    _ = try fx.key(.left); // a file: to its folder
    try testing.expectEqualStrings("src", fx.pane.rows[fx.pane.cursor].path);
    _ = try fx.key(.left); // closes it
    _ = try fx.sync();
    try fx.waitRows("docs/ src/ .gitignore a.txt");
    _ = try fx.key(.end);
    const effect = try fx.key(.enter);
    try testing.expectEqualStrings("a.txt", effect.open);
    // Enter on a folder opens it and does not open a file
    _ = try fx.key(.home);
    try testing.expect((try fx.key(.enter)) == .none);
    try fx.waitRows("docs/ docs/guide.md src/ .gitignore a.txt");
    _ = try fx.key(.collapse_all);
    try fx.waitRows("docs/ src/ .gitignore a.txt");
}

test "git's marks: modified, untracked, deleted (shown where it was) and a dot on the folders that hold them" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.waitRows("docs/ src/ .gitignore a.txt");
    _ = try fx.key(.down);
    _ = try fx.key(.right); // src
    try fx.put("a.txt", "changed\n");
    try fx.tmp.dir.deleteFile(testing.io, "src/util.zig");
    try fx.put("src/new.zig", "n\n");
    try fx.waitRows("docs/ src/ src/main.zig src/new.zig src/util.zig .gitignore a.txt");
    try testing.expectEqual(@as(?editor.ChangeStatus, .modified), fx.rowOf("a.txt").?.status);
    try testing.expectEqual(@as(?editor.ChangeStatus, .untracked), fx.rowOf("src/new.zig").?.status);
    const gone = fx.rowOf("src/util.zig").?;
    try testing.expectEqual(@as(?editor.ChangeStatus, .deleted), gone.status);
    try testing.expect(gone.ghost);
    try testing.expect(fx.rowOf("src").?.holds_changes);
    try testing.expect(!fx.rowOf("docs").?.holds_changes);
    // the view says it with a letter and a tone; a ghost has no way to be opened
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const v = try fx.pane.view(arena.allocator(), 20);
    try testing.expectEqualStrings("\u{2022}", v.lines[1].mark); // the dot on src/
    try testing.expectEqualStrings("?", v.lines[3].mark);
    try testing.expectEqualStrings("D", v.lines[4].mark);
    try testing.expectEqual(keymap.files_pane.Tone.deleted, v.lines[4].tone);
    try testing.expectEqualStrings("M", v.lines[6].mark);
    fx.pane.cursor = 4;
    try testing.expect((try fx.key(.enter)) == .none);
    // the mark goes when the change does
    try fx.put("a.txt", "a\n");
    try fx.put("src/util.zig", "u\n");
    try fx.tmp.dir.deleteFile(testing.io, "src/new.zig");
    for (0..400) |_| {
        _ = try fx.sync();
        if (fx.rowOf("a.txt").?.status == null and fx.rowOf("src") != null and !fx.rowOf("src").?.holds_changes) break;
        const d: std.Io.Clock.Duration = .{ .raw = .{ .nanoseconds = 10 * std.time.ns_per_ms }, .clock = .awake };
        d.sleep(testing.io) catch {};
    } else return error.TestUnexpectedResult;
    try testing.expect(!fx.rowOf("src/util.zig").?.ghost);
}

test "a folder git deleted whole is shown as a deleted folder" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.waitRows("docs/ src/ .gitignore a.txt");
    try fx.tmp.dir.deleteTree(testing.io, "docs");
    try fx.waitRows("docs/ src/ .gitignore a.txt"); // still there, as a ghost
    for (0..400) |_| {
        _ = try fx.sync();
        if (fx.rowOf("docs").?.ghost) break;
        const d: std.Io.Clock.Duration = .{ .raw = .{ .nanoseconds = 10 * std.time.ns_per_ms }, .clock = .awake };
        d.sleep(testing.io) catch {};
    } else return error.TestUnexpectedResult;
    try testing.expect(fx.rowOf("docs").?.holds_changes);
    try testing.expect((try fx.key(.enter)) == .none); // a ghost folder does not open
}

test "the tree follows the disk: a new file appears in an open folder and the cursor stays on its file" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.waitRows("docs/ src/ .gitignore a.txt");
    _ = try fx.key(.end); // a.txt
    try fx.put("b.txt", "b\n"); // below the cursor's file
    try fx.put("0.txt", "z\n"); // above it
    try fx.waitRows("docs/ src/ .gitignore 0.txt a.txt b.txt");
    try testing.expectEqualStrings("a.txt", fx.pane.rows[fx.pane.cursor].path); // the cursor moved down with its file
    // the file the cursor is on goes: the cursor stays at the same place in the list
    try fx.tmp.dir.deleteFile(testing.io, "a.txt");
    try fx.waitRows("docs/ src/ .gitignore 0.txt a.txt b.txt"); // git still knows it: shown as deleted
}

test "an open folder that is deleted on disk is not open any more, and reveal opens the folders above a path" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.waitRows("docs/ src/ .gitignore a.txt");
    try fx.pane.reveal(gpa, "src/main.zig");
    try fx.waitRows("docs/ src/ src/main.zig src/util.zig .gitignore a.txt");
    try testing.expectEqualStrings("src/main.zig", fx.pane.rows[fx.pane.cursor].path);
    try fx.tmp.dir.deleteTree(testing.io, "src");
    for (0..400) |_| {
        _ = try fx.sync();
        if (fx.rowOf("src") != null and fx.rowOf("src").?.ghost) break;
        const d: std.Io.Clock.Duration = .{ .raw = .{ .nanoseconds = 10 * std.time.ns_per_ms }, .clock = .awake };
        d.sleep(testing.io) catch {};
    } else return error.TestUnexpectedResult;
    try testing.expect(!fx.pane.expanded.contains("src"));
}

test "the view scrolls to keep the cursor in sight, and the page keys move by the room there is" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    for (0..30) |i| {
        var name: [16]u8 = undefined;
        try fx.put(try std.fmt.bufPrint(&name, "f{d:0>2}.txt", .{i}), "x\n");
    }
    for (0..400) |_| {
        _ = try fx.sync();
        if (fx.pane.rows.len >= 34) break;
    }
    try testing.expect(fx.pane.rows.len >= 34);
    _ = try fx.pane.key(gpa, .page_down, 5);
    try testing.expectEqual(@as(usize, 5), fx.pane.cursor);
    _ = try fx.pane.key(gpa, .end, 5);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const v = try fx.pane.view(arena.allocator(), 5);
    try testing.expectEqual(@as(usize, 5), v.lines.len);
    try testing.expect(v.lines[4].cursor);
    _ = try fx.pane.key(gpa, .home, 5);
    const top = try fx.pane.view(arena.allocator(), 5);
    try testing.expect(top.lines[0].cursor);
}

test "an empty folder says so, and hiding the tree stops the watching" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    _ = try fx.sync();
    try testing.expect(fx.rt.tree.dirs.items.len == 1);
    fx.pane.hide(&fx.rt);
    try testing.expectEqual(@as(usize, 0), fx.rt.tree.dirs.items.len);
    try testing.expectEqual(@as(usize, 0), fx.pane.rows.len);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const v = try fx.pane.view(arena.allocator(), 5);
    try testing.expectEqualStrings("empty", v.note);
}
