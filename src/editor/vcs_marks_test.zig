//! The change marks of a buffer and the jump between changed stretches (`Buffer.setChangeMarks`, `.vcs_next_change`, `.vcs_previous_change`).
//! These tests are the specification; the code is in `buffer_marks.zig` and `root.zig`. They run on both storages.
const std = @import("std");
const core = @import("root.zig");

const testing = std.testing;
const M = core.ChangeMark;

// line:   0 1 2 3 4 5 6 7 8 9
// text:   a b c d e f g h i j
// marks:  . + + . ~ ~ . - . +      stretches start at lines 1 (added), 4 (modified), 7 (removed), 9 (added)
const text = "a\nb\nc\nd\ne\nf\ng\nh\ni\nj";
const marks = [_]M{ .none, .added, .added, .none, .modified, .modified, .none, .removed, .none, .added };

fn made(comptime B: type, at_line: usize) !B {
    var ed = try B.init(testing.allocator);
    errdefer ed.deinit();
    try ed.load(text);
    try ed.setChangeMarks(&marks);
    try ed.run(.{ .move = .{ .to_line_col = .{ .line = at_line, .col = 0 } } });
    return ed;
}

fn lineOfCaret(ed: anytype) usize {
    return ed.position().line;
}

fn suite(comptime B: type) !void {
    { // forward: the next stretch that starts after the caret's line, one at a time
        var ed = try made(B, 0);
        defer ed.deinit();
        const want = [_]usize{ 1, 4, 7, 9, 1 }; // and round to the first
        for (want) |line| {
            try ed.run(.vcs_next_change);
            try testing.expectEqual(line, lineOfCaret(&ed));
            try testing.expectEqual(@as(usize, 0), ed.position().col);
        }
    }
    { // from inside a stretch: the next one, not the rest of this one
        var ed = try made(B, 2);
        defer ed.deinit();
        try ed.run(.vcs_next_change);
        try testing.expectEqual(@as(usize, 4), lineOfCaret(&ed));
    }
    { // backward, and round to the last
        var ed = try made(B, 8);
        defer ed.deinit();
        const want = [_]usize{ 7, 4, 1, 9, 7 };
        for (want) |line| {
            try ed.run(.vcs_previous_change);
            try testing.expectEqual(line, lineOfCaret(&ed));
        }
    }
    { // from inside a stretch backward: the start of the stretch before it, not this one's own start
        var ed = try made(B, 5);
        defer ed.deinit();
        try ed.run(.vcs_previous_change);
        try testing.expectEqual(@as(usize, 4), lineOfCaret(&ed)); // line 5 is in the stretch that starts at 4: the previous start before the caret
        try ed.run(.vcs_previous_change);
        try testing.expectEqual(@as(usize, 1), lineOfCaret(&ed));
    }
    { // one caret and no selection afterwards
        var ed = try made(B, 0);
        defer ed.deinit();
        try ed.run(.{ .extend = .{ .to = 6 } });
        try ed.run(.add_cursor_below);
        try ed.run(.vcs_next_change);
        try testing.expectEqual(@as(usize, 1), ed.selections().len);
        try testing.expect(ed.selections()[0].isEmpty());
    }
    { // no marks: not available, and nothing moves; setting none clears them
        var ed = try made(B, 3);
        defer ed.deinit();
        try testing.expect(ed.available(.vcs_next_change));
        try ed.setChangeMarks(&.{});
        try testing.expect(!ed.available(.vcs_next_change));
        try testing.expect(!ed.available(.vcs_previous_change));
        try ed.run(.vcs_next_change);
        try testing.expectEqual(@as(usize, 3), lineOfCaret(&ed));
        try testing.expectEqual(@as(usize, 0), ed.changeMarks().len);
    }
    { // marks of only some lines (fewer than the text has): the rest are none; the marks are a copy
        var ed = try B.init(testing.allocator);
        defer ed.deinit();
        try ed.load(text);
        var short = [_]M{ .none, .none, .modified };
        try ed.setChangeMarks(&short);
        short[2] = .none; // the buffer's copy does not change
        try testing.expectEqual(M.modified, ed.changeMarks()[2]);
        try ed.run(.vcs_next_change);
        try testing.expectEqual(@as(usize, 2), lineOfCaret(&ed));
    }
    { // setting marks is not an edit: no undo step, the text is the same, and a host sees a new version
        var ed = try made(B, 0);
        defer ed.deinit();
        const before = ed.version();
        try ed.setChangeMarks(&marks);
        try testing.expect(ed.version() != before);
        try testing.expect(!ed.available(.undo));
        try core.expectText(ed.text(), text);
    }
}

test "change marks and the jump between changes on the flat storage" {
    try suite(core.BufferOf(core.Text));
}

test "change marks and the jump between changes on the gap buffer" {
    try suite(core.BufferOf(core.GapText));
}

test "both commands are in the catalog and say whether they apply" {
    try testing.expect(core.actions.byId("vcs.next_change") != null);
    try testing.expect(core.actions.byId("vcs.previous_change") != null);
    try testing.expectEqual(core.actions.Group.vcs, core.actions.byId("vcs.next_change").?.group);
}
