//! The completion list in the buffer: opening it with what the runtime was offered, narrowing and closing as the text and the caret
//! change, moving in it, putting one in, and what the snapshot shows. These tests are the specification; the implementation is in
//! `root.zig` (`Buffer`) and `snapshot.zig`. They run on both storages.
const std = @import("std");
const core = @import("root.zig");

const testing = std.testing;

fn offer(label: []const u8) core.CompletionOffer {
    return .{ .label = label, .filter_text = label, .new_text = label };
}

// For the text "let x = pri" (caret at the end, the word starts at byte 8):
//   exact prefix "pri": print, printf, println;  ignoring case: Print;  in order: spirit;  no match: zzz
const pri_offers = [_]core.CompletionOffer{ offer("print"), offer("printf"), offer("println"), offer("Print"), offer("spirit"), offer("zzz") };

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

/// Rebuilds the snapshot from `ed`. The buffers here are all alone (id 0) and start at the same version, so one snapshot that has looked
/// at another of them would take this one for unchanged: the version is forgotten first, so what is shown is what is there now.
fn view(snap: *core.Snapshot, ed: anytype) !void {
    snap.version = 0;
    _ = try snap.update(ed, 3, 0);
}

fn labels(snap: *const core.Snapshot, out: [][]const u8) []const []const u8 {
    for (snap.completion_rows, 0..) |r, i| out[i] = r.label;
    return out[0..snap.completion_rows.len];
}

fn expectRows(snap: *const core.Snapshot, want: []const []const u8) !void {
    var buf: [16][]const u8 = undefined;
    const got = labels(snap, &buf);
    try testing.expectEqual(want.len, got.len);
    for (want, got) |w, g| try testing.expectEqualStrings(w, g);
}

pub fn suite(comptime B: type) !void {
    var snap = core.Snapshot.init(testing.allocator);
    defer snap.deinit();

    // opening: the list is narrowed by what is typed since the anchor, and the snapshot shows it
    {
        var ed = try made(B, "let x = pri", 11);
        defer ed.deinit();
        try testing.expect(!ed.completionOpen());
        try testing.expect(!ed.available(.completion_accept)); // nothing to accept
        try ed.offerCompletion(8, false, &pri_offers);
        try testing.expect(ed.completionOpen());
        try testing.expect(ed.available(.completion_accept));
        try view(&snap, &ed);
        try testing.expect(snap.completion_open);
        try expectRows(&snap, &.{ "print", "printf", "println", "Print", "spirit" });
        try testing.expectEqual(@as(usize, 0), snap.completion_selected);
        try testing.expectEqual(@as(usize, 5), snap.completion_total);
        try testing.expectEqual(@as(usize, 0), snap.completion_line);
        try testing.expectEqual(@as(usize, 8), snap.completion_cell); // where "pri" starts
    }
    // row details reach the snapshot
    {
        var ed = try made(B, "pr", 2);
        defer ed.deinit();
        try ed.offerCompletion(0, false, &.{.{ .label = "print", .kind = 3, .detail = "fn (...) void", .filter_text = "print", .new_text = "print" }});
        try view(&snap, &ed);
        try testing.expectEqual(@as(usize, 1), snap.completion_rows.len);
        try testing.expectEqual(@as(u8, 3), snap.completion_rows[0].kind);
        try testing.expectEqualStrings("fn (...) void", snap.completion_rows[0].detail);
    }
    // typing narrows the list and keeps the selected item; deleting widens it again
    {
        var ed = try made(B, "let x = pri", 11);
        defer ed.deinit();
        try ed.offerCompletion(8, false, &pri_offers);
        try ed.run(.completion_next); // printf
        try ed.run(.{ .insert = "n" }); // "prin": spirit is out, Print stays
        try view(&snap, &ed);
        try expectRows(&snap, &.{ "print", "printf", "println", "Print" });
        try testing.expectEqual(@as(usize, 1), snap.completion_selected); // still printf
        try ed.run(.{ .insert = "tf" });
        try view(&snap, &ed);
        try expectRows(&snap, &.{"printf"});
        try ed.run(.delete_back);
        try ed.run(.delete_back);
        try ed.run(.delete_back);
        try view(&snap, &ed);
        try expectRows(&snap, &.{ "print", "printf", "println", "Print", "spirit" }); // "pri" again
        try testing.expect(ed.completionOpen());
    }
    // it closes when what is typed is not a word, or matches nothing
    {
        var ed = try made(B, "let x = pri", 11);
        defer ed.deinit();
        try ed.offerCompletion(8, false, &pri_offers);
        try ed.run(.{ .insert = "(" });
        try testing.expect(!ed.completionOpen());
        try view(&snap, &ed);
        try testing.expect(!snap.completion_open);
        try testing.expectEqual(@as(usize, 0), snap.completion_rows.len);
    }
    {
        var ed = try made(B, "let x = pri", 11);
        defer ed.deinit();
        try ed.offerCompletion(8, false, &pri_offers);
        try ed.run(.{ .insert = "q" }); // "priq": nothing matches
        try testing.expect(!ed.completionOpen());
    }
    // moving the caret within the word keeps it open; out of the word, or to another line, closes it
    {
        var ed = try made(B, "let x = pri\nnext", 11);
        defer ed.deinit();
        try ed.offerCompletion(8, false, &pri_offers);
        try ed.run(.{ .move = .left }); // "pr|i": the prefix is "pr"
        try testing.expect(ed.completionOpen());
        try ed.run(.{ .move = .left });
        try ed.run(.{ .move = .left }); // caret 8: the anchor itself, an empty prefix
        try testing.expect(ed.completionOpen());
        try ed.run(.{ .move = .left }); // caret 7: before the word
        try testing.expect(!ed.completionOpen());
    }
    {
        var ed = try made(B, "let x = pri\nnext", 11);
        defer ed.deinit();
        try ed.offerCompletion(8, false, &pri_offers);
        try ed.run(.{ .move = .{ .lines = 1 } });
        try testing.expect(!ed.completionOpen());
    }
    // an edit before the anchor closes it, even when the caret still looks like it is on the word
    {
        var ed = try made(B, "aaa pri", 7);
        defer ed.deinit();
        try ed.offerCompletion(4, false, &pri_offers);
        try testing.expect(ed.completionOpen());
        try ed.run(.{ .search = .{ .query = "aaa" } });
        try ed.run(.{ .replace_all = "a" }); // the text is now "a pri"; the anchor 4 is stale
        try testing.expect(!ed.completionOpen());
    }
    // more than one caret, and loading new text, close it
    {
        var ed = try made(B, "let x = pri\nlet y = pri", 11);
        defer ed.deinit();
        try ed.offerCompletion(8, false, &pri_offers);
        try ed.run(.add_cursor_below);
        try testing.expect(!ed.completionOpen());
    }
    {
        var ed = try made(B, "let x = pri", 11);
        defer ed.deinit();
        try ed.offerCompletion(8, false, &pri_offers);
        try ed.load("other text");
        try testing.expect(!ed.completionOpen());
    }
    // a list that cannot be shown is not opened, and closes one that was open
    {
        var ed = try made(B, "let x = pri", 11);
        defer ed.deinit();
        try ed.offerCompletion(8, false, &.{ offer("zzz"), offer("qqq") }); // nothing matches "pri"
        try testing.expect(!ed.completionOpen());
        try ed.offerCompletion(8, false, &pri_offers);
        try testing.expect(ed.completionOpen());
        try ed.offerCompletion(8, false, &.{}); // an empty answer
        try testing.expect(!ed.completionOpen());
        try ed.offerCompletion(30, false, &pri_offers); // the anchor is past the caret
        try testing.expect(!ed.completionOpen());
        try ed.offerCompletion(4, false, &pri_offers); // the text between has spaces: not a word
        try testing.expect(!ed.completionOpen());
    }
    // next and previous wrap around, and the snapshot follows
    {
        var ed = try made(B, "let x = pri", 11);
        defer ed.deinit();
        try ed.offerCompletion(8, false, &pri_offers);
        try ed.run(.completion_previous); // from the first: the last
        try view(&snap, &ed);
        try testing.expectEqual(@as(usize, 4), snap.completion_selected);
        try ed.run(.completion_next); // and around to the first
        try view(&snap, &ed);
        try testing.expectEqual(@as(usize, 0), snap.completion_selected);
    }
    // accepting puts the selected one in place of the word typed so far, in one undo step, and closes the list
    {
        var ed = try made(B, "let x = pri", 11);
        defer ed.deinit();
        try ed.offerCompletion(8, false, &pri_offers);
        try ed.run(.completion_next); // printf
        try ed.run(.completion_accept);
        try expectDoc(&ed, "let x = printf");
        try testing.expect(!ed.completionOpen());
        try testing.expectEqual(@as(usize, 14), ed.position().col); // the caret is after it
        try ed.run(.undo);
        try expectDoc(&ed, "let x = pri"); // one step
        try ed.run(.completion_accept); // closed: nothing happens
        try expectDoc(&ed, "let x = pri");
    }
    // a completion that names its range replaces that range, and more is replaced if more was typed since
    {
        var ed = try made(B, "a.foo", 5);
        defer ed.deinit();
        try ed.offerCompletion(2, false, &.{.{ .label = "foobar", .filter_text = "foobar", .new_text = "foobar", .has_range = true, .start = 2, .end = 5 }});
        try ed.run(.completion_accept);
        try expectDoc(&ed, "a.foobar");
    }
    {
        var ed = try made(B, "a.fo", 4);
        defer ed.deinit();
        try ed.offerCompletion(2, false, &.{.{ .label = "foobar", .filter_text = "foobar", .new_text = "foobar", .has_range = true, .start = 2, .end = 4 }});
        try ed.run(.{ .insert = "o" }); // typed after the server answered: the range it named ended before this
        try ed.run(.completion_accept);
        try expectDoc(&ed, "a.foobar"); // not "a.foobaro"
    }
    // dismissing closes it and does nothing else
    {
        var ed = try made(B, "let x = pri", 11);
        defer ed.deinit();
        try ed.offerCompletion(8, false, &pri_offers);
        try ed.run(.completion_dismiss);
        try testing.expect(!ed.completionOpen());
        try expectDoc(&ed, "let x = pri");
        try testing.expect(!ed.available(.completion_dismiss));
    }
    // a long list: the snapshot has a window of at most `completion_rows_max` rows that follows the selection
    {
        var ed = try made(B, "x", 1);
        defer ed.deinit();
        var names: [20][3]u8 = undefined;
        var offers: [20]core.CompletionOffer = undefined;
        for (&offers, &names, 0..) |*o, *n, i| {
            n.* = .{ 'x', 'a' + @as(u8, @intCast(i)), 'y' };
            o.* = offer(n);
        }
        try ed.offerCompletion(0, false, &offers);
        try view(&snap, &ed);
        try testing.expectEqual(@as(usize, core.completion_rows_max), snap.completion_rows.len);
        try testing.expectEqual(@as(usize, 20), snap.completion_total);
        try testing.expectEqualStrings("xay", snap.completion_rows[0].label);
        for (0..9) |_| try ed.run(.completion_next); // row 9: past the first window
        try view(&snap, &ed);
        try testing.expectEqual(@as(usize, core.completion_rows_max), snap.completion_rows.len);
        try testing.expectEqualStrings("xjy", snap.completion_rows[snap.completion_selected].label);
        try testing.expectEqual(@as(usize, core.completion_rows_max - 1), snap.completion_selected); // the last row of the window
        try testing.expectEqualStrings("xcy", snap.completion_rows[0].label); // the window moved down by 2
    }
}

test "completion in the buffer: on the flat storage" {
    try suite(core.BufferOf(core.Text));
}

test "completion in the buffer: on the gap buffer" {
    try suite(core.BufferOf(core.GapText));
}
