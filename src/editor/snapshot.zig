//! The snapshot: everything a host needs to paint one frame of the editor, in one value, so a host does not ask for it
//! piece by piece. It is rows of text with annotations (which parts are selected, where the carets are) plus the few
//! numbers a status line shows. Nothing in it is a color, a cell or a pixel: the host decides how to draw it.
//!
//! It is built to cost little and to carry over to a separate process:
//!   - It holds only the rows the view shows (and a few extra the host asks for), never the whole text.
//!   - A `Snapshot` is a reusable buffer: `update` keeps its capacity, so once it has grown to the frame's size a frame
//!     allocates nothing.
//!   - `update` returns false, and does no work, when the editor has not changed since the last one (`Buffer.version`).
//!   - The rows are built by walking lines from the first visible one, not by asking for each line from the start.
//!   - The text of a row is borrowed from the editor: it is valid until the next command. A protocol would copy it.
//!   - Annotations per row are bounded (`root.max_marks`), so a frame's size is bounded too.
//! Highlight spans and diagnostics will be more per-row annotations, in the same pools.
const std = @import("std");
const core = @import("root.zig");

/// One visible line.
pub const Row = struct {
    /// 0-based line number in the whole text.
    line: usize,
    /// The line without its newline. Borrowed from the editor: valid until the next command.
    text: []const u8,
    /// The selected ranges on this line, in bytes from the start of the line.
    ranges: []const core.Range,
    /// The extra carets on this line (the primary one is `primary`), in bytes from the start of the line.
    carets: []const usize,
    /// The primary caret, when it is on this line.
    primary: ?usize,
};

pub const Snapshot = struct {
    gpa: std.mem.Allocator,

    /// The editor version this was built from; 0 until the first `update`.
    version: u64 = 0,
    /// The buffer it was built from: another buffer can be at the same version.
    buffer: core.BufferId = @fromBackingInt(@intCast(0)),
    /// The first visible line and how many rows the view has.
    top: usize = 0,
    visible: usize = 0,
    /// Lines in the whole text.
    total_lines: usize = 0,
    /// Where the primary caret is.
    position: core.Buffer.Position = .{ .line = 0, .col = 0, .byte_in_line = 0 },
    selection_count: usize = 1,
    selecting: bool = false,
    recording: bool = false,

    rows_list: std.ArrayList(Row) = .empty,
    ranges_pool: std.ArrayList(core.Range) = .empty,
    carets_pool: std.ArrayList(usize) = .empty,
    /// How many rows were asked for the last time, so a different request rebuilds even when nothing else changed.
    asked: usize = std.math.maxInt(usize),
    /// Per row, where its annotations start in the pools, while the rows are being built.
    drafts: std.ArrayList(Draft) = .empty,

    const Draft = struct { line: usize, text: []const u8, r0: usize, r1: usize, c0: usize, c1: usize, primary: ?usize };

    pub fn init(gpa: std.mem.Allocator) Snapshot {
        return .{ .gpa = gpa };
    }

    pub fn deinit(s: *Snapshot) void {
        s.rows_list.deinit(s.gpa);
        s.ranges_pool.deinit(s.gpa);
        s.carets_pool.deinit(s.gpa);
        s.drafts.deinit(s.gpa);
    }

    /// The rows to draw, top to bottom.
    pub fn rows(s: *const Snapshot) []const Row {
        return s.rows_list.items;
    }

    /// Brings the snapshot up to date: lays the view out for `visible` rows, then holds those and `extra` more below (a
    /// partly visible row), as far as the text goes. False, and nothing done, when nothing has changed since the last
    /// update. Fails only when memory runs out; the snapshot is then empty, and the next update builds it again.
    pub fn update(s: *Snapshot, ed: *core.Buffer, visible: usize, extra: usize) !bool {
        ed.setViewSize(visible); // may move the view, which counts as a change
        const wanted = visible + extra;
        if (s.version == ed.version() and s.buffer == ed.id and s.asked == wanted) return false;

        const buf = ed.text();
        const view = ed.viewport();
        const total = buf.lineCount();
        const first = view.top;
        const count = @min(wanted, total -| first);

        // the pools are rewritten under the rows from here: if anything fails, the snapshot is left empty and "never
        // updated" (not pointing at pools that changed), and the next call rebuilds it
        s.rows_list.clearRetainingCapacity();
        s.version = 0;
        s.asked = std.math.maxInt(usize);

        // build into the drafts and the pools first, and fit them to the rows only when nothing more can fail
        s.drafts.clearRetainingCapacity();
        s.ranges_pool.clearRetainingCapacity();
        s.carets_pool.clearRetainingCapacity();
        try s.drafts.ensureTotalCapacity(s.gpa, count);
        var ls = buf.lineStart(first);
        for (0..count) |i| {
            const line = first + i;
            const text = buf.line(line);
            const marks = ed.marksBetween(ls, ls + text.len);
            const r0 = s.ranges_pool.items.len;
            try s.ranges_pool.appendSlice(s.gpa, marks.selected());
            const c0 = s.carets_pool.items.len;
            try s.carets_pool.appendSlice(s.gpa, marks.extraCarets());
            s.drafts.appendAssumeCapacity(.{
                .line = line,
                .text = text,
                .r0 = r0,
                .r1 = s.ranges_pool.items.len,
                .c0 = c0,
                .c1 = s.carets_pool.items.len,
                .primary = marks.primary,
            });
            ls += text.len + 1;
        }
        try s.rows_list.ensureTotalCapacity(s.gpa, count);

        // from here nothing fails
        s.rows_list.clearRetainingCapacity();
        for (s.drafts.items) |d| s.rows_list.appendAssumeCapacity(.{
            .line = d.line,
            .text = d.text,
            .ranges = s.ranges_pool.items[d.r0..d.r1],
            .carets = s.carets_pool.items[d.c0..d.c1],
            .primary = d.primary,
        });
        s.top = view.top;
        s.visible = view.visible;
        s.total_lines = total;
        s.position = ed.position();
        s.selection_count = ed.selections().len;
        s.selecting = ed.isSelecting();
        s.recording = ed.isRecording();
        s.version = ed.version();
        s.buffer = ed.id;
        s.asked = wanted;
        return true;
    }
};

fn make(contents: []const u8) !core.Buffer {
    var ed = try core.Buffer.init(std.testing.allocator);
    errdefer ed.deinit();
    try ed.load(contents);
    return ed;
}

test "the rows are the visible lines, with the selected ranges and the carets on each" {
    var ed = try make("abcd\nef\ngh\nij");
    defer ed.deinit();
    var snap = Snapshot.init(std.testing.allocator);
    defer snap.deinit();

    try ed.run(.{ .move = .right });
    try ed.run(.{ .extend = .right });
    try ed.run(.{ .extend = .right }); // "bc" selected on line 0
    try ed.run(.add_cursor_below); // a caret on line 1, the new primary

    try std.testing.expect(try snap.update(&ed, 3, 0));
    try std.testing.expectEqual(@as(usize, 3), snap.rows().len);
    try std.testing.expectEqual(@as(usize, 4), snap.total_lines);
    try std.testing.expectEqual(@as(usize, 2), snap.selection_count);

    const first = snap.rows()[0];
    try std.testing.expectEqual(@as(usize, 0), first.line);
    try std.testing.expectEqualStrings("abcd", first.text);
    try std.testing.expectEqual(@as(usize, 1), first.ranges.len);
    try std.testing.expectEqual(core.Range{ .start = 1, .end = 3 }, first.ranges[0]);
    try std.testing.expectEqualSlices(usize, &.{3}, first.carets); // the head of the selection, not the primary
    try std.testing.expectEqual(@as(?usize, null), first.primary);

    const second = snap.rows()[1];
    try std.testing.expectEqualStrings("ef", second.text);
    try std.testing.expectEqual(@as(?usize, 2), second.primary);
    try std.testing.expectEqual(@as(usize, 0), second.ranges.len);
    try std.testing.expectEqual(@as(usize, 1), snap.position.line);
}

test "it has nothing to do when the editor has not changed, and redoes the work when it has" {
    var ed = try make("a\nb\nc");
    defer ed.deinit();
    var snap = Snapshot.init(std.testing.allocator);
    defer snap.deinit();

    try std.testing.expect(try snap.update(&ed, 3, 0));
    try std.testing.expect(!try snap.update(&ed, 3, 0)); // the same editor, the same request
    try std.testing.expect(try snap.update(&ed, 3, 1)); // a different request, rebuilt
    try std.testing.expect(!try snap.update(&ed, 3, 1));

    try ed.run(.{ .insert = "x" });
    try std.testing.expect(try snap.update(&ed, 3, 1));
    try std.testing.expectEqualStrings("xa", snap.rows()[0].text);

    try ed.run(.toggle_selecting); // a mode counts too: the status line shows it
    try std.testing.expect(try snap.update(&ed, 3, 1));
    try std.testing.expect(snap.selecting);
}

test "a short text gives fewer rows, an extra row is held when there is one, and the wheel changes the rows" {
    var ed = try make("1\n2\n3\n4\n5\n6");
    defer ed.deinit();
    var snap = Snapshot.init(std.testing.allocator);
    defer snap.deinit();

    _ = try snap.update(&ed, 4, 1); // four visible rows and one partly visible
    try std.testing.expectEqual(@as(usize, 5), snap.rows().len);
    try std.testing.expectEqual(@as(usize, 4), snap.visible);

    try ed.run(.{ .scroll_lines = 4 });
    _ = try snap.update(&ed, 4, 1);
    try std.testing.expectEqual(@as(usize, 4), snap.top);
    try std.testing.expectEqual(@as(usize, 2), snap.rows().len); // only two lines are left
    try std.testing.expectEqualStrings("5", snap.rows()[0].text);

    var short = try make("only");
    defer short.deinit();
    _ = try snap.update(&short, 10, 1);
    try std.testing.expectEqual(@as(usize, 1), snap.rows().len);
}

test "a selection across lines is one range on each line it touches" {
    var ed = try make("abc\ndef\nghi");
    defer ed.deinit();
    var snap = Snapshot.init(std.testing.allocator);
    defer snap.deinit();

    try ed.run(.{ .move = .{ .to = 1 } });
    try ed.run(.{ .extend = .{ .to = 9 } }); // from b to h
    _ = try snap.update(&ed, 3, 0);
    try std.testing.expectEqual(core.Range{ .start = 1, .end = 3 }, snap.rows()[0].ranges[0]);
    try std.testing.expectEqual(core.Range{ .start = 0, .end = 3 }, snap.rows()[1].ranges[0]);
    try std.testing.expectEqual(core.Range{ .start = 0, .end = 1 }, snap.rows()[2].ranges[0]);
    try std.testing.expectEqual(@as(?usize, 1), snap.rows()[2].primary);
}

test "once it has grown to a frame's size, a frame allocates nothing" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var ed = try make("one\ntwo\nthree\nfour\nfive\nsix\nseven");
    defer ed.deinit();
    var snap = Snapshot.init(failing.allocator());
    defer snap.deinit();

    try ed.run(.add_cursor_below);
    _ = try snap.update(&ed, 5, 1); // grows to this frame's size
    failing.fail_index = failing.alloc_index; // from now on any allocation fails

    for (0..5) |_| {
        try ed.run(.{ .move = .right }); // changes what is shown, with the same number of carets and rows
        try std.testing.expect(try snap.update(&ed, 5, 1));
    }
}

test "running out of memory while updating leaves the snapshot empty, and the next update builds it again" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var ed = try make("a\nb\nc");
    defer ed.deinit();
    var snap = Snapshot.init(failing.allocator());
    defer snap.deinit();
    _ = try snap.update(&ed, 3, 0);
    try std.testing.expectEqual(@as(usize, 3), snap.rows().len);

    try ed.run(.add_cursor_below); // an extra caret: the carets pool has to grow
    failing.fail_index = failing.alloc_index;
    try std.testing.expectError(error.OutOfMemory, snap.update(&ed, 3, 0));
    try std.testing.expectEqual(@as(usize, 0), snap.rows().len); // not rows pointing at a half-rewritten pool
    try std.testing.expectEqual(@as(u64, 0), snap.version);

    failing.fail_index = std.math.maxInt(usize);
    try std.testing.expect(try snap.update(&ed, 3, 0));
    try std.testing.expectEqual(@as(usize, 3), snap.rows().len);
    try std.testing.expectEqualSlices(usize, &.{0}, snap.rows()[0].carets);
}
