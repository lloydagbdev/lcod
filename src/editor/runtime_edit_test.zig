//! Changing a buffer by its id for a peer that is not the user, and the anchors a proposal keeps on the text (`runtime_edit.zig`). These tests are the
//! specification; the design is `docs/design-listen-write.md`.
const std = @import("std");
const core = @import("root.zig");

const testing = std.testing;
const Runtime = core.Runtime;

const peer: core.Author = 7;
const other_peer: core.Author = 9;

const Fx = struct {
    tmp: testing.TmpDir,
    root: [:0]u8,
    rt: Runtime,

    fn init(fx: *Fx) !void {
        fx.tmp = testing.tmpDir(.{ .iterate = true });
        errdefer fx.tmp.cleanup();
        fx.root = try fx.tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
        errdefer testing.allocator.free(fx.root);
        fx.rt = try Runtime.init(testing.allocator, testing.io, fx.root, "scratch", "");
        fx.rt.syn.enabled = false;
    }

    fn deinit(fx: *Fx) void {
        fx.rt.deinit();
        testing.allocator.free(fx.root);
        fx.tmp.cleanup();
    }

    /// Writes the file and opens it; the new buffer is the current one.
    fn open(fx: *Fx, name: []const u8, data: []const u8) !core.BufferId {
        try fx.tmp.dir.writeFile(testing.io, .{ .sub_path = name, .data = data });
        return (try fx.rt.open(name)) orelse error.NotOpened;
    }

    fn text(fx: *Fx, id: core.BufferId) ![]u8 {
        const t = (try fx.rt.readBytes(testing.allocator, id, 0, std.math.maxInt(usize))).?;
        return t.text;
    }

    fn expectText(fx: *Fx, id: core.BufferId, want: []const u8) !void {
        const got = try fx.text(id);
        defer testing.allocator.free(got);
        try testing.expectEqualStrings(want, got);
    }

    fn caret(fx: *Fx) usize {
        return fx.rt.selections()[0].head;
    }

    fn carets(fx: *Fx, view: core.ViewId) !core.Runtime.ViewCarets {
        return (try fx.rt.selectionsOf(testing.allocator, view)).?;
    }
};

// ---- applyEdits ----

test "applyEdits changes a buffer that is not the current one, in place: the current buffer, the focus and its text stay" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const a = try fx.open("a.txt", "hello world\n");
    const b = try fx.open("b.txt", "other\n");
    try testing.expectEqual(b, fx.rt.ws.currentId());
    const v0 = fx.rt.versionOf(a).?;
    const view = fx.rt.focusedView();

    try fx.rt.applyEdits(a, &.{.{ .start = 0, .end = 5, .text = "HOWDY" }}, peer);

    try fx.expectText(a, "HOWDY world\n");
    try fx.expectText(b, "other\n");
    try testing.expectEqual(b, fx.rt.ws.currentId());
    try testing.expectEqual(view, fx.rt.focusedView());
    try testing.expectEqual(v0 + 1, fx.rt.versionOf(a).?); // one change, one number
}

test "applyEdits applies every edit of a call, and the carets of the user are mapped through, not moved to the change" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const id = try fx.open("a.txt", "hello world\n");
    try fx.rt.run(.{ .move = .{ .to = 8 } }); // in "world"
    const v0 = fx.rt.versionOf(id).?;

    try fx.rt.applyEdits(id, &.{
        .{ .start = 0, .end = 5, .text = "hi" }, // 3 bytes shorter, before the caret
        .{ .start = 11, .end = 11, .text = "!" }, // after it
    }, peer);

    try fx.expectText(id, "hi world!\n");
    try testing.expectEqual(@as(usize, 5), fx.caret()); // 8 - 3: the same place in the text, not the end of an edit
    try testing.expectEqual(v0 + 1, fx.rt.versionOf(id).?);
    try testing.expect(fx.rt.ws.bufferOf(id).?.isDirty());
}

test "applyEdits is one undo step, and undoing it takes every edit back" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const id = try fx.open("a.txt", "hello world\n");
    try fx.rt.applyEdits(id, &.{
        .{ .start = 0, .end = 5, .text = "hi" },
        .{ .start = 6, .end = 11, .text = "there" },
    }, peer);
    try fx.expectText(id, "hi there\n");
    try fx.rt.run(.undo);
    try fx.expectText(id, "hello world\n");
    try fx.rt.run(.undo); // nothing more to undo: not a second half of the proposal
    try fx.expectText(id, "hello world\n");
    try fx.rt.run(.redo);
    try fx.expectText(id, "hi there\n");
}

test "undoing a peer's change maps the user's carets through the undo instead of putting back the ones from before it" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const id = try fx.open("a.txt", "0123456789\n");
    try fx.rt.applyEdits(id, &.{.{ .start = 0, .end = 0, .text = "abc" }}, peer);
    try fx.rt.run(.{ .move = .{ .to = 8 } }); // the user has gone on since: this is where they are
    try fx.rt.run(.undo);
    try fx.expectText(id, "0123456789\n");
    try testing.expectEqual(@as(usize, 5), fx.caret()); // 8 - 3, not 0 (where the caret was when the peer's change came)
    try fx.rt.run(.redo);
    try testing.expectEqual(@as(usize, 8), fx.caret()); // and back through the redo
}

test "a peer's change reaches the carets of a pane that is not focused, and undoing it moves them back" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const id = try fx.open("a.txt", "hello world\nsecond line\n");
    const first = fx.rt.focusedView();
    try fx.rt.run(.{ .move = .{ .to = 3 } });
    try fx.rt.run(.{ .view = .split });
    const second = fx.rt.focusedView();
    try fx.rt.run(.{ .move = .{ .to = 9 } });

    try fx.rt.applyEdits(id, &.{.{ .start = 0, .end = 0, .text = "abc" }}, peer);
    {
        const a = try fx.carets(first);
        defer a.deinit(testing.allocator);
        try testing.expectEqual(@as(usize, 6), a.carets[0].head);
        const b = try fx.carets(second);
        defer b.deinit(testing.allocator);
        try testing.expectEqual(@as(usize, 12), b.carets[0].head);
    }
    try testing.expectEqual(second, fx.rt.focusedView()); // the focus did not move
    try fx.rt.run(.undo);
    {
        const a = try fx.carets(first);
        defer a.deinit(testing.allocator);
        try testing.expectEqual(@as(usize, 3), a.carets[0].head);
        const b = try fx.carets(second);
        defer b.deinit(testing.allocator);
        try testing.expectEqual(@as(usize, 9), b.carets[0].head);
    }
}

test "undoAuthor says whose change undo would take back" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const id = try fx.open("a.txt", "hello\n");
    try testing.expectEqual(@as(?core.Author, null), fx.rt.undoAuthor(id)); // nothing to undo
    try fx.rt.run(.{ .insert = "x" });
    try testing.expectEqual(@as(?core.Author, core.user_author), fx.rt.undoAuthor(id));
    try fx.rt.applyEdits(id, &.{.{ .start = 0, .end = 0, .text = "p" }}, peer);
    try testing.expectEqual(@as(?core.Author, peer), fx.rt.undoAuthor(id));
    try fx.rt.applyEdits(id, &.{.{ .start = 0, .end = 0, .text = "q" }}, other_peer);
    try testing.expectEqual(@as(?core.Author, other_peer), fx.rt.undoAuthor(id));
    try fx.rt.run(.undo);
    try testing.expectEqual(@as(?core.Author, peer), fx.rt.undoAuthor(id));
    try fx.rt.run(.undo);
    try testing.expectEqual(@as(?core.Author, core.user_author), fx.rt.undoAuthor(id)); // the user's own, below
    try testing.expectEqual(@as(?core.Author, null), fx.rt.undoAuthor(@fromBackingInt(@as(u32, 9999))));
}

test "the user's own undo is unchanged by authorship: it puts the carets back as they were" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const id = try fx.open("a.txt", "0123456789\n");
    try fx.rt.run(.{ .move = .{ .to = 4 } });
    try fx.rt.run(.{ .insert = "xy" });
    try testing.expectEqual(@as(usize, 6), fx.caret());
    try fx.rt.run(.undo);
    try testing.expectEqual(@as(usize, 4), fx.caret());
    // and `transactBy` with the user is `transact`: the same step, the same restore
    try fx.rt.ws.bufferOf(id).?.transactBy(&.{.{ .start = 0, .end = 0, .text = "zz" }}, .cursor_after, core.user_author);
    try testing.expectEqual(@as(usize, 2), fx.caret());
    try fx.rt.run(.undo);
    try testing.expectEqual(@as(usize, 4), fx.caret());
    try testing.expectEqual(@as(?core.Author, null), fx.rt.undoAuthor(id));
}

test "edits that are not valid are refused whole: nothing changes, not even the version" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const id = try fx.open("a.txt", "hello world\n"); // 12 bytes
    const v0 = fx.rt.versionOf(id).?;
    const bad = [_][]const core.Edit{
        &.{}, // none
        &.{.{ .start = 5, .end = 13, .text = "x" }}, // past the end
        &.{.{ .start = 13, .end = 13, .text = "x" }}, // starts past the end
        &.{.{ .start = 5, .end = 3, .text = "x" }}, // backwards
        &.{ .{ .start = 4, .end = 8, .text = "x" }, .{ .start = 6, .end = 9, .text = "y" } }, // overlapping
        &.{ .{ .start = 6, .end = 8, .text = "x" }, .{ .start = 0, .end = 2, .text = "y" } }, // not ascending
    };
    for (bad) |edits| {
        try testing.expectError(error.InvalidEdit, fx.rt.applyEdits(id, edits, peer));
        try fx.expectText(id, "hello world\n");
        try testing.expectEqual(v0, fx.rt.versionOf(id).?);
        try testing.expectEqual(@as(?core.Author, null), fx.rt.undoAuthor(id));
    }
    // two edits that touch (one ends where the next starts) are not overlapping
    try fx.rt.applyEdits(id, &.{ .{ .start = 0, .end = 5, .text = "A" }, .{ .start = 5, .end = 6, .text = "B" } }, peer);
    try fx.expectText(id, "ABworld\n");
}

test "applyEdits for a buffer that is not open says so" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    _ = try fx.open("a.txt", "hello\n");
    try testing.expectError(error.NoSuchBuffer, fx.rt.applyEdits(@fromBackingInt(@as(u32, 9999)), &.{.{ .start = 0, .end = 0, .text = "x" }}, peer));
}

test "applyEdits takes any bytes: not valid UTF-8, and a cut inside a character" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const id = try fx.open("a.txt", "h\xc3\xa9llo\n"); // é is two bytes
    try fx.rt.applyEdits(id, &.{.{ .start = 2, .end = 3, .text = "\xff\xfe" }}, peer); // from the middle of é
    try fx.expectText(id, "h\xc3\xff\xfello\n");
    try fx.rt.run(.undo);
    try fx.expectText(id, "h\xc3\xa9llo\n");
}

test "applyEdits on the current buffer keeps what is shown consistent: the snapshot has the new text and the search matches follow" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const id = try fx.open("a.txt", "one two one\n");
    try fx.rt.run(.{ .search = .{ .query = "one" } });
    try fx.rt.applyEdits(id, &.{.{ .start = 0, .end = 3, .text = "three" }}, peer);
    var snap = core.Snapshot.init(testing.allocator);
    defer snap.deinit();
    _ = try fx.rt.snapshot(&snap, 10, 40);
    try testing.expectEqualStrings("three two one", snap.rows()[0].text);
    var matches: usize = 0;
    for (snap.rows()[0].decorations) |d| {
        if (d.kind == .match or d.kind == .match_current) matches += 1;
    }
    try testing.expectEqual(@as(usize, 1), matches); // the one that is left, found again at its new place
}

// ---- anchors ----

fn anchorList(fx: *Fx, id: core.BufferId) ![]core.Anchor {
    return (try fx.rt.anchors(testing.allocator, id)).?;
}

test "anchors are set, listed sorted with their tags, and replaced as a whole; setting them is not a change of the text" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const id = try fx.open("a.txt", "hello world\n");
    const v0 = fx.rt.versionOf(id).?;
    try fx.rt.setAnchors(id, &.{
        .{ .start = 6, .end = 11, .tag = 2 },
        .{ .start = 0, .end = 5, .tag = 1 },
        .{ .start = 3, .end = 3, .tag = 3 }, // empty: dropped
        .{ .start = 8, .end = 999, .tag = 4 }, // clipped to the text
    });
    {
        const list = try anchorList(&fx, id);
        defer testing.allocator.free(list);
        try testing.expectEqual(@as(usize, 3), list.len);
        try testing.expectEqual(core.Anchor{ .start = 0, .end = 5, .tag = 1 }, list[0]);
        try testing.expectEqual(core.Anchor{ .start = 6, .end = 11, .tag = 2 }, list[1]);
        try testing.expectEqual(core.Anchor{ .start = 8, .end = 12, .tag = 4 }, list[2]);
    }
    try testing.expectEqual(v0, fx.rt.versionOf(id).?);
    try testing.expectEqual(@as(?core.Author, null), fx.rt.undoAuthor(id));
    try fx.rt.setAnchors(id, &.{.{ .start = 1, .end = 2, .tag = 9 }}); // replaces
    {
        const list = try anchorList(&fx, id);
        defer testing.allocator.free(list);
        try testing.expectEqual(@as(usize, 1), list.len);
        try testing.expectEqual(@as(u32, 9), list[0].tag);
    }
    try fx.rt.setAnchors(id, &.{});
    {
        const list = try anchorList(&fx, id);
        defer testing.allocator.free(list);
        try testing.expectEqual(@as(usize, 0), list.len);
    }
    try testing.expectError(error.NoSuchBuffer, fx.rt.setAnchors(@fromBackingInt(@as(u32, 9999)), &.{}));
    try testing.expectEqual(@as(?[]core.Anchor, null), try fx.rt.anchors(testing.allocator, @fromBackingInt(@as(u32, 9999))));
}

test "an anchor is not a decoration the editor draws: no row carries it" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const id = try fx.open("a.txt", "hello world\n");
    try fx.rt.setAnchors(id, &.{.{ .start = 0, .end = 5, .tag = 1 }});
    var snap = core.Snapshot.init(testing.allocator);
    defer snap.deinit();
    _ = try fx.rt.snapshot(&snap, 10, 40);
    for (snap.rows()[0].decorations) |d| try testing.expect(d.kind != .proposal);
}

test "anchors follow the text through typing, an edit by a peer, undo and redo" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const id = try fx.open("a.txt", "aaa bbb ccc\n");
    try fx.rt.setAnchors(id, &.{.{ .start = 4, .end = 7, .tag = 1 }}); // "bbb"

    try fx.rt.run(.{ .move = .{ .to = 0 } });
    try fx.rt.run(.{ .insert = "XY" }); // before it: it moves
    {
        const list = try anchorList(&fx, id);
        defer testing.allocator.free(list);
        try testing.expectEqual(core.Anchor{ .start = 6, .end = 9, .tag = 1 }, list[0]);
    }
    try fx.rt.applyEdits(id, &.{.{ .start = 10, .end = 13, .text = "z" }}, peer); // after it ("ccc" -> "z"): it stays
    {
        const list = try anchorList(&fx, id);
        defer testing.allocator.free(list);
        try testing.expectEqual(core.Anchor{ .start = 6, .end = 9, .tag = 1 }, list[0]);
    }
    try fx.rt.run(.undo); // the peer's change
    try fx.rt.run(.undo); // the user's XY
    {
        const list = try anchorList(&fx, id);
        defer testing.allocator.free(list);
        try testing.expectEqual(core.Anchor{ .start = 4, .end = 7, .tag = 1 }, list[0]);
    }
    try fx.rt.run(.redo);
    {
        const list = try anchorList(&fx, id);
        defer testing.allocator.free(list);
        try testing.expectEqual(core.Anchor{ .start = 6, .end = 9, .tag = 1 }, list[0]);
    }
}

test "an insertion at the start of an anchor pushes it right, one at its end leaves it alone" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const id = try fx.open("a.txt", "aaa bbb ccc\n");
    try fx.rt.setAnchors(id, &.{.{ .start = 4, .end = 7, .tag = 1 }});
    try fx.rt.applyEdits(id, &.{.{ .start = 7, .end = 7, .text = "!!" }}, peer); // at its end
    {
        const list = try anchorList(&fx, id);
        defer testing.allocator.free(list);
        try testing.expectEqual(core.Anchor{ .start = 4, .end = 7, .tag = 1 }, list[0]);
    }
    try fx.rt.applyEdits(id, &.{.{ .start = 4, .end = 4, .text = "??" }}, peer); // at its start
    {
        const list = try anchorList(&fx, id);
        defer testing.allocator.free(list);
        try testing.expectEqual(core.Anchor{ .start = 6, .end = 9, .tag = 1 }, list[0]);
    }
    try fx.expectText(id, "aaa ??bbb!! ccc\n");
}

test "an edit that replaces an anchor whole drops it; one strictly inside leaves it, changed in length, for the caller to compare" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const id = try fx.open("a.txt", "aaa bbb ccc\n");
    try fx.rt.setAnchors(id, &.{ .{ .start = 0, .end = 3, .tag = 1 }, .{ .start = 4, .end = 7, .tag = 2 }, .{ .start = 8, .end = 11, .tag = 3 } });
    try fx.rt.applyEdits(id, &.{.{ .start = 0, .end = 3, .text = "A" }}, peer); // exactly the first one
    try fx.rt.applyEdits(id, &.{.{ .start = 3, .end = 3, .text = "--" }}, peer); // strictly inside what was "bbb" (now at 2..5)
    const list = try anchorList(&fx, id);
    defer testing.allocator.free(list);
    try testing.expectEqual(@as(usize, 2), list.len);
    try testing.expectEqual(@as(u32, 2), list[0].tag);
    try testing.expectEqual(@as(u32, 3), list[1].tag);
    const got = (try fx.rt.readBytes(testing.allocator, id, list[0].start, list[0].end)).?;
    defer testing.allocator.free(got.text);
    try testing.expectEqualStrings("b--bb", got.text); // the caller sees the text is no longer what it proposed against
}

test "a revert clears the anchors: the text was replaced whole" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const id = try fx.open("a.txt", "hello\n");
    try fx.rt.setAnchors(id, &.{.{ .start = 0, .end = 5, .tag = 1 }});
    try fx.rt.run(.{ .file = .revert }); // reads the file again: the text is replaced whole
    const list = try anchorList(&fx, id);
    defer testing.allocator.free(list);
    try testing.expectEqual(@as(usize, 0), list.len);
}

test "anchors of one buffer are not those of another" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const a = try fx.open("a.txt", "hello\n");
    const b = try fx.open("b.txt", "hello\n");
    try fx.rt.setAnchors(a, &.{.{ .start = 0, .end = 5, .tag = 1 }});
    const list = try anchorList(&fx, b);
    defer testing.allocator.free(list);
    try testing.expectEqual(@as(usize, 0), list.len);
}
