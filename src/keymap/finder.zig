//! The state of a fuzzy list the user narrows by typing: the command palette and the quick-open list are both one. It is the host's: the core
//! knows nothing of it. It is given the items, keeps the typed query, which items match (best first, `fuzzy.rank` on the labels) and which row is
//! selected, and says which item was chosen; the host draws it and does what the choice means. Shared so the two hosts behave the same.
const std = @import("std");
const fuzzy = @import("fuzzy.zig");

pub const Item = struct {
    /// What is matched against and shown first.
    label: []const u8,
    /// Shown dimmed after the label (a description, a chord); not matched.
    detail: []const u8 = "",
    /// Whatever the opener needs to act on the choice (an index into its own table).
    value: usize = 0,
};

pub const Finder = struct {
    open: bool = false,
    /// What it is for, shown in its header (`Run`, `Open`). Borrowed (a literal).
    title: []const u8 = "",
    /// The typed text (owned).
    query: std.ArrayList(u8) = .empty,
    /// All the items, copied (labels and details owned).
    items: std.ArrayList(Item) = .empty,
    /// The indices into `items` that match the query, best first.
    shown: std.ArrayList(usize) = .empty,
    /// A row of `shown`.
    selected: usize = 0,

    /// Opens on `list` (copied; `Item`s are cloned including their strings), with an empty query, everything shown in the order given and the first
    /// row selected. Replaces what was there.
    pub fn show(f: *Finder, gpa: std.mem.Allocator, title: []const u8, list: []const Item) !void {
        _ = .{ f, gpa, title, list };
    }

    /// Closes it and frees what it kept.
    pub fn hide(f: *Finder, gpa: std.mem.Allocator) void {
        _ = .{ f, gpa };
    }

    /// Adds typed text to the query, narrows the list, selects the first row.
    pub fn typeText(f: *Finder, gpa: std.mem.Allocator, text: []const u8) !void {
        _ = .{ f, gpa, text };
    }

    /// Removes the last character (a whole UTF-8 sequence) of the query and widens the list; selects the first row. Nothing when the query is empty.
    pub fn backspace(f: *Finder, gpa: std.mem.Allocator) !void {
        _ = .{ f, gpa };
    }

    /// Clears the query.
    pub fn clearQuery(f: *Finder, gpa: std.mem.Allocator) !void {
        _ = .{ f, gpa };
    }

    /// Up or down in the shown rows, stopping at the ends.
    pub fn move(f: *Finder, delta: isize) void {
        _ = .{ f, delta };
    }

    /// How many rows match.
    pub fn count(f: *const Finder) usize {
        return f.shown.items.len;
    }

    /// The item in row `row` of those that match; null past the end.
    pub fn at(f: *const Finder, row: usize) ?Item {
        _ = .{ f, row };
        return null;
    }

    /// The selected item; null when nothing matches.
    pub fn chosen(f: *const Finder) ?Item {
        _ = f;
        return null;
    }
};

const testing = std.testing;

const sample = [_]Item{
    .{ .label = "src/main.zig", .detail = "a", .value = 10 },
    .{ .label = "main.zig", .detail = "b", .value = 11 },
    .{ .label = "build.zig", .detail = "c", .value = 12 },
};

test "it opens on everything in the order given, with the first row selected" {
    var f: Finder = .{};
    defer f.hide(testing.allocator);
    try f.show(testing.allocator, "Open", &sample);
    try testing.expect(f.open);
    try testing.expectEqualStrings("Open", f.title);
    try testing.expectEqual(@as(usize, 3), f.count());
    try testing.expectEqualStrings("src/main.zig", f.at(0).?.label);
    try testing.expectEqualStrings("c", f.at(2).?.detail);
    try testing.expect(f.at(3) == null);
    try testing.expectEqual(@as(usize, 10), f.chosen().?.value);
    try testing.expectEqualStrings("", f.query.items);
}

test "typing narrows and orders the list, backspace widens it, and each resets the selection" {
    var f: Finder = .{};
    defer f.hide(testing.allocator);
    try f.show(testing.allocator, "Open", &sample);
    f.move(2);
    try testing.expectEqual(@as(usize, 12), f.chosen().?.value);
    try f.typeText(testing.allocator, "ma");
    try testing.expectEqualStrings("ma", f.query.items);
    try testing.expectEqual(@as(usize, 2), f.count());
    try testing.expectEqualStrings("main.zig", f.at(0).?.label); // the better match first
    try testing.expectEqualStrings("src/main.zig", f.at(1).?.label);
    try testing.expectEqual(@as(usize, 0), f.selected);
    try testing.expectEqual(@as(usize, 11), f.chosen().?.value);
    try f.typeText(testing.allocator, "x");
    try testing.expectEqual(@as(usize, 0), f.count());
    try testing.expect(f.chosen() == null);
    try f.backspace(testing.allocator);
    try testing.expectEqual(@as(usize, 2), f.count());
    try f.clearQuery(testing.allocator);
    try testing.expectEqual(@as(usize, 3), f.count());
    try f.backspace(testing.allocator); // nothing to remove: fine
    try testing.expectEqual(@as(usize, 3), f.count());
}

test "backspace takes a whole character" {
    var f: Finder = .{};
    defer f.hide(testing.allocator);
    try f.show(testing.allocator, "Open", &sample);
    try f.typeText(testing.allocator, "é");
    try testing.expectEqual(@as(usize, 2), f.query.items.len);
    try f.backspace(testing.allocator);
    try testing.expectEqual(@as(usize, 0), f.query.items.len);
}

test "moving stops at the ends, and showing again replaces everything" {
    var f: Finder = .{};
    defer f.hide(testing.allocator);
    try f.show(testing.allocator, "Open", &sample);
    f.move(10);
    try testing.expectEqual(@as(usize, 2), f.selected);
    f.move(-10);
    try testing.expectEqual(@as(usize, 0), f.selected);
    try f.typeText(testing.allocator, "bu");
    try f.show(testing.allocator, "Run", sample[0..1]);
    try testing.expectEqualStrings("Run", f.title);
    try testing.expectEqualStrings("", f.query.items);
    try testing.expectEqual(@as(usize, 1), f.count());
    f.hide(testing.allocator);
    try testing.expect(!f.open);
    try testing.expect(f.chosen() == null);
    try testing.expectEqual(@as(usize, 0), f.count());
}
