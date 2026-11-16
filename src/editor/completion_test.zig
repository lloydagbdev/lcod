//! What the completion list does. These tests are the specification; the implementation is in `completion.zig`.
const std = @import("std");
const completion = @import("completion.zig");
const State = completion.State;
const Offer = completion.Offer;

const testing = std.testing;

fn offer(label: []const u8) Offer {
    return .{ .label = label, .filter_text = label, .new_text = label };
}

fn shownLabels(s: *const State, out: [][]const u8) []const []const u8 {
    for (s.shown.items, 0..) |i, n| out[n] = s.items.items[i].label;
    return out[0..s.shown.items.len];
}

fn expectShown(s: *const State, want: []const []const u8) !void {
    var buf: [16][]const u8 = undefined;
    const got = shownLabels(s, &buf);
    try testing.expectEqual(want.len, got.len);
    for (want, got) |w, g| try testing.expectEqualStrings(w, g);
}

test "word bytes: letters, digits, underscore and the bytes of non-ASCII characters" {
    for ("azAZ09_") |c| try testing.expect(completion.isWordByte(c));
    try testing.expect(completion.isWordByte(0xc3)); // the first byte of é
    try testing.expect(completion.isWordByte(0xa9)); // its second
    for (" .(;-\n\t\"") |c| try testing.expect(!completion.isWordByte(c));
}

test "a prefix matches exactly (0), by case (1), or in order (2), and an empty one matches everything" {
    try testing.expectEqual(@as(?u8, 0), completion.matchRank("fo", "foobar"));
    try testing.expectEqual(@as(?u8, 1), completion.matchRank("FO", "foobar"));
    try testing.expectEqual(@as(?u8, 1), completion.matchRank("fo", "FooBar"));
    try testing.expectEqual(@as(?u8, 2), completion.matchRank("fbr", "foobar"));
    try testing.expectEqual(@as(?u8, 2), completion.matchRank("FBR", "foobar")); // in order, ignoring case
    try testing.expectEqual(@as(?u8, null), completion.matchRank("rb", "foobar")); // wrong order
    try testing.expectEqual(@as(?u8, null), completion.matchRank("x", "foobar"));
    try testing.expectEqual(@as(?u8, null), completion.matchRank("foobarr", "foobar")); // longer than the text
    try testing.expectEqual(@as(?u8, 0), completion.matchRank("", "anything"));
    try testing.expectEqual(@as(?u8, 0), completion.matchRank("", ""));
}

test "set copies the offers, shows them all in the order given, and selects the first" {
    var s = State.init(testing.allocator);
    defer s.deinit();
    var label = [_]u8{ 'a', 'l', 'p', 'h', 'a' };
    const offers = [_]Offer{
        .{ .label = &label, .kind = 6, .detail = "var", .filter_text = "alpha", .new_text = "alpha", .has_range = true, .start = 4, .end = 7 },
        offer("beta"),
    };
    try s.set(10, true, &offers);
    label[0] = 'X'; // the state does not point at the caller's memory
    try testing.expectEqual(@as(usize, 10), s.anchor);
    try testing.expect(s.is_incomplete);
    try testing.expectEqual(@as(usize, 2), s.count());
    try testing.expectEqual(@as(usize, 0), s.selected);
    try expectShown(&s, &.{ "alpha", "beta" });
    const first = s.selectedItem().?;
    try testing.expectEqual(@as(u8, 6), first.kind);
    try testing.expectEqualStrings("var", first.detail);
    try testing.expect(first.has_range);
    try testing.expectEqual(@as(usize, 4), first.start);
    try testing.expectEqual(@as(usize, 7), first.end);
}

test "set again replaces everything, and an empty offer shows nothing" {
    var s = State.init(testing.allocator);
    defer s.deinit();
    try s.set(1, false, &.{ offer("one"), offer("two") });
    try s.set(5, false, &.{offer("three")});
    try testing.expectEqual(@as(usize, 5), s.anchor);
    try expectShown(&s, &.{"three"});
    try s.set(5, false, &.{});
    try testing.expectEqual(@as(usize, 0), s.count());
    try testing.expect(s.selectedItem() == null);
}

test "refilter keeps what matches, best first and in the order offered within a rank" {
    var s = State.init(testing.allocator);
    defer s.deinit();
    try s.set(0, false, &.{
        offer("print"), // matches "pr" exactly (rank 0)
        offer("xpr"), // contains p then r: rank 2
        offer("Process"), // matches ignoring case (rank 1)
        offer("printf"), // rank 0
        offer("rp"), // r before p: no match
        offer("parse_r"), // p ... r: rank 2
    });
    try s.refilter("pr");
    try expectShown(&s, &.{ "print", "printf", "Process", "xpr", "parse_r" });
    try s.refilter("pri");
    try expectShown(&s, &.{ "print", "printf" });
    try s.refilter("");
    try testing.expectEqual(@as(usize, 6), s.count());
    try testing.expectEqualStrings("print", s.selectedItem().?.label);
    try s.refilter("zzz");
    try testing.expectEqual(@as(usize, 0), s.count());
    try testing.expect(s.selectedItem() == null);
}

test "refilter matches on the filter text, not the label" {
    var s = State.init(testing.allocator);
    defer s.deinit();
    try s.set(0, false, &.{
        .{ .label = "foo(…)", .filter_text = "foo", .new_text = "foo()" },
        .{ .label = "bar", .filter_text = "bar", .new_text = "bar" },
    });
    try s.refilter("fo");
    try expectShown(&s, &.{"foo(…)"});
}

test "the selection stays on the same item when the list narrows, and goes to the first when it is gone" {
    var s = State.init(testing.allocator);
    defer s.deinit();
    try s.set(0, false, &.{ offer("apple"), offer("apricot"), offer("banana"), offer("avocado") });
    s.move(1);
    s.move(1);
    s.move(1);
    try testing.expectEqualStrings("avocado", s.selectedItem().?.label);
    try s.refilter("a"); // apple, apricot, avocado (rank 0 for all three), banana (rank 2: it has an a)
    try testing.expectEqualStrings("avocado", s.selectedItem().?.label);
    try s.refilter("ap"); // avocado is out
    try testing.expectEqual(@as(usize, 0), s.selected);
    try testing.expectEqualStrings("apple", s.selectedItem().?.label);
}

test "move wraps around at both ends, and does nothing on an empty list" {
    var s = State.init(testing.allocator);
    defer s.deinit();
    s.move(1); // nothing shown
    s.move(-1);
    try testing.expectEqual(@as(usize, 0), s.selected);
    try s.set(0, false, &.{ offer("a"), offer("b"), offer("c") });
    s.move(-1); // up from the first goes to the last
    try testing.expectEqualStrings("c", s.selectedItem().?.label);
    s.move(1); // down from the last goes to the first
    try testing.expectEqualStrings("a", s.selectedItem().?.label);
    s.move(2);
    try testing.expectEqualStrings("c", s.selectedItem().?.label);
    s.move(-4); // more than a lap
    try testing.expectEqualStrings("b", s.selectedItem().?.label);
}

test "the window follows the selection and moves only as far as it must" {
    var s = State.init(testing.allocator);
    defer s.deinit();
    var names: [20][2]u8 = undefined;
    var offers: [20]Offer = undefined;
    for (&offers, &names, 0..) |*o, *n, i| {
        n.* = .{ 'a' + @as(u8, @intCast(i)), 'x' };
        o.* = offer(n);
    }
    try s.set(0, false, &offers);
    var start: usize = 0;
    // at the top, the window is at the top
    start = s.windowStart(5, start);
    try testing.expectEqual(@as(usize, 0), start);
    // going down: the window stays until the selection would leave it, then moves one row at a time
    for (0..4) |_| s.move(1);
    try testing.expectEqual(@as(usize, 0), s.windowStart(5, start)); // row 4 is the last of rows 0..4
    s.move(1);
    start = s.windowStart(5, start);
    try testing.expectEqual(@as(usize, 1), start); // row 5: rows 1..5
    s.move(1);
    start = s.windowStart(5, start);
    try testing.expectEqual(@as(usize, 2), start);
    // going back up does not move it until the selection leaves the top
    s.move(-1);
    try testing.expectEqual(@as(usize, 2), s.windowStart(5, start)); // row 5 is inside rows 2..6
    s.move(-3); // row 2: the top
    try testing.expectEqual(@as(usize, 2), s.windowStart(5, start));
    s.move(-1); // row 1: above the window
    start = s.windowStart(5, start);
    try testing.expectEqual(@as(usize, 1), start);
    // wrapping to the end puts the last rows in view
    s.move(-2); // row 19 (wraps from row... 1 - 2 = -1 -> 19)
    try testing.expectEqual(@as(usize, 15), s.windowStart(5, start));
    // a list that fits needs no window; a stale start is pulled back
    try s.refilter("a");
    try testing.expectEqual(@as(usize, 0), s.windowStart(30, 7));
}

test "the state is empty again after clear, and clear can be called twice" {
    var s = State.init(testing.allocator);
    defer s.deinit();
    try s.set(3, true, &.{offer("x")});
    s.clear();
    s.clear();
    try testing.expectEqual(@as(usize, 0), s.count());
    try testing.expectEqual(@as(usize, 0), s.anchor);
    try testing.expect(!s.is_incomplete);
    try testing.expect(s.selectedItem() == null);
}
