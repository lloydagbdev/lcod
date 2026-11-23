//! Breakpoints and the execution line as line marks in the buffer: setting and clearing them, how they move with the text, and the flags
//! the snapshot puts on a row. These tests are the specification; the implementation is in `root.zig` (`Buffer`) and `snapshot.zig`. They
//! run on both storages.
const std = @import("std");
const core = @import("root.zig");

const testing = std.testing;

fn made(comptime B: type, text: []const u8, caret: usize) !B {
    var ed = try B.init(testing.allocator);
    errdefer ed.deinit();
    try ed.load(text);
    try ed.run(.{ .move = .{ .to = caret } });
    return ed;
}

fn expectDoc(ed: anytype, want: []const u8) !void {
    try core.expectText(ed.text(), want);
}

/// Rebuilds the snapshot from `ed` (the buffers here are all alone, with the same id and version: forget what the snapshot saw before).
fn view(snap: *core.Snapshot, ed: anytype) !void {
    snap.version = 0;
    _ = try snap.update(ed, 8, 0);
}

fn expectLines(ed: anytype, want: []const u32) !void {
    const got = try ed.breakpointLines(testing.allocator);
    defer testing.allocator.free(got);
    try testing.expectEqualSlices(u32, want, got);
}

pub fn suite(comptime B: type) !void {
    var snap = core.Snapshot.init(testing.allocator);
    defer snap.deinit();

    // setting and clearing, on the line of the caret; the lines are 1-based and ascending
    {
        var ed = try made(B, "a\nb\nc\n", 2); // the caret is on line 2
        defer ed.deinit();
        try expectLines(&ed, &.{});
        try testing.expect(try ed.toggleBreakpoint());
        try expectLines(&ed, &.{2});
        try testing.expect(!(try ed.toggleBreakpoint())); // again: gone
        try expectLines(&ed, &.{});
        try ed.run(.{ .move = .{ .to = 4 } }); // line 3
        try testing.expect(try ed.toggleBreakpoint());
        try ed.run(.{ .move = .{ .to = 0 } }); // line 1
        try testing.expect(try ed.toggleBreakpoint());
        try ed.run(.{ .move = .{ .to = 1 } }); // still line 1 (the end of "a"): toggling again clears it
        try testing.expect(!(try ed.toggleBreakpoint()));
        try ed.run(.{ .move = .{ .to = 0 } });
        try testing.expect(try ed.toggleBreakpoint());
        try expectLines(&ed, &.{ 1, 3 });
    }
    // an empty line can have one, the empty last line cannot, and the one without a final newline can
    {
        var ed = try made(B, "a\n\nb", 2); // line 2 is empty
        defer ed.deinit();
        try testing.expect(try ed.toggleBreakpoint());
        try ed.run(.{ .move = .{ .to = 4 } }); // line 3, "b", the last, without a newline
        try testing.expect(try ed.toggleBreakpoint());
        try expectLines(&ed, &.{ 2, 3 });
    }
    {
        var ed = try made(B, "a\n", 2); // the caret is on line 2, which is empty and at the very end
        defer ed.deinit();
        try testing.expect(!(try ed.toggleBreakpoint()));
        try expectLines(&ed, &.{});
    }
    // the snapshot flags the rows
    {
        var ed = try made(B, "a\nb\nc\n", 2);
        defer ed.deinit();
        _ = try ed.toggleBreakpoint(); // line 2
        try view(&snap, &ed);
        try testing.expect(!snap.rows()[0].breakpoint);
        try testing.expect(snap.rows()[1].breakpoint);
        try testing.expect(!snap.rows()[2].breakpoint);
        try testing.expect(!snap.rows()[1].execution);
        // and nothing about them is in the rows' decorations: those are for ranges to draw
        for (snap.rows()) |r| try testing.expectEqual(@as(usize, 0), r.decorations.len);
    }
    // they move with the text
    {
        var ed = try made(B, "a\nb\nc\n", 2);
        defer ed.deinit();
        _ = try ed.toggleBreakpoint(); // line 2
        try ed.run(.{ .move = .{ .to = 0 } });
        try ed.run(.{ .insert = "new\n" }); // a line before it: it is line 3 now
        try expectLines(&ed, &.{3});
        try ed.run(.{ .move = .{ .to = 0 } });
        try ed.run(.delete_forward); // delete the "n" of "new": the line count is the same
        try expectLines(&ed, &.{3});
        try ed.run(.{ .move = .{ .to = 0 } });
        try ed.run(.select_all);
        try ed.run(.{ .insert = "a\nb\nc\n" }); // everything replaced: the mark was inside what went away
        try expectLines(&ed, &.{});
    }
    {
        var ed = try made(B, "one\ntwo\nthree\n", 4); // the start of line 2
        defer ed.deinit();
        _ = try ed.toggleBreakpoint();
        try ed.run(.{ .insert = "xx" }); // typed at the start of the line: still on that line
        try expectLines(&ed, &.{2});
        try ed.run(.{ .move = .{ .to = 4 } });
        try ed.run(.newline); // Enter at the start of the line: the line moves down, and the mark with it
        try expectLines(&ed, &.{3});
        try ed.run(.undo);
        try ed.run(.undo);
        try expectLines(&ed, &.{2});
    }
    {
        var ed = try made(B, "one\ntwo\nthree\n", 4);
        defer ed.deinit();
        _ = try ed.toggleBreakpoint();
        try ed.run(.{ .move = .{ .to = 4 } });
        try ed.run(.{ .extend = .{ .to = 8 } }); // the whole of line 2 and its newline
        try ed.run(.delete_selection);
        try expectDoc(&ed, "one\nthree\n");
        try expectLines(&ed, &.{}); // the line it was on is gone
    }
    // the execution line: one at a time, any line, on top of a breakpoint, without moving the caret
    {
        var ed = try made(B, "a\nb\nc\n", 0);
        defer ed.deinit();
        try testing.expectEqual(@as(?usize, null), ed.executionLine());
        try ed.run(.{ .move = .{ .to = 2 } });
        _ = try ed.toggleBreakpoint(); // line 2
        try ed.run(.{ .move = .{ .to = 0 } });
        const before = ed.position();
        try ed.setExecutionLine(2);
        try testing.expectEqual(@as(?usize, 2), ed.executionLine());
        try testing.expectEqual(before.line, ed.position().line); // the caret stayed
        try testing.expectEqual(before.col, ed.position().col);
        try view(&snap, &ed);
        try testing.expect(snap.rows()[1].execution);
        try testing.expect(snap.rows()[1].breakpoint); // both marks on the one line
        try testing.expect(!snap.rows()[0].execution);
        try ed.setExecutionLine(3); // it moves
        try testing.expectEqual(@as(?usize, 3), ed.executionLine());
        try view(&snap, &ed);
        try testing.expect(!snap.rows()[1].execution);
        try testing.expect(snap.rows()[2].execution);
        try expectLines(&ed, &.{2}); // the breakpoint is still there
        try ed.setExecutionLine(99); // past the end: no mark
        try testing.expectEqual(@as(?usize, null), ed.executionLine());
        try ed.setExecutionLine(1);
        try ed.setExecutionLine(null);
        try testing.expectEqual(@as(?usize, null), ed.executionLine());
        try expectLines(&ed, &.{2});
    }
    // removing one breakpoint by its line: only that one goes, and neither the caret nor the execution mark moves
    {
        var ed = try made(B, "a\nb\nc\n", 0);
        defer ed.deinit();
        try ed.run(.{ .move = .{ .to = 2 } });
        _ = try ed.toggleBreakpoint(); // line 2
        try ed.run(.{ .move = .{ .to = 4 } });
        _ = try ed.toggleBreakpoint(); // line 3
        try ed.setExecutionLine(2);
        try ed.run(.{ .move = .{ .to = 0 } }); // line 1
        const before = ed.position();
        const hash = ed.breakpointsHash();
        try testing.expect(hash != 0);
        try testing.expect(try ed.removeBreakpointLine(2));
        try expectLines(&ed, &.{3});
        try testing.expect(!(try ed.removeBreakpointLine(2))); // there is none there any more
        try testing.expectEqual(before.line, ed.position().line); // the caret stayed
        try testing.expectEqual(before.col, ed.position().col);
        try testing.expectEqual(@as(?usize, 2), ed.executionLine()); // and so did the execution mark
        try testing.expect(ed.breakpointsHash() != hash); // another set of lines, another number
        try testing.expect(try ed.removeBreakpointLine(3));
        try testing.expectEqual(@as(u64, 0), ed.breakpointsHash()); // no breakpoint at all: 0
        try expectLines(&ed, &.{});
    }
    // loading new text clears the marks
    {
        var ed = try made(B, "a\nb\n", 2);
        defer ed.deinit();
        _ = try ed.toggleBreakpoint();
        try ed.setExecutionLine(1);
        try ed.load("x\ny\n");
        try expectLines(&ed, &.{});
        try testing.expectEqual(@as(?usize, null), ed.executionLine());
    }
}

test "line marks in the buffer: on the flat storage" {
    try suite(core.BufferOf(core.Text));
}

test "line marks in the buffer: on the gap buffer" {
    try suite(core.BufferOf(core.GapText));
}
