//! The state of a fuzzy list the user narrows by typing: the command palette and the quick-open list are both one. It is the host's: the core
//! knows nothing of it. It is given the items, keeps the typed query, which items match (best first, `fuzzy.rank` on the labels) and which row is
//! selected, and says which item was chosen; the host draws it and does what the choice means. Shared so the two hosts behave the same.
const std = @import("std");
const fuzzy = @import("fuzzy.zig");

pub const Item = struct {
    /// What is matched against and shown first.
    label: []const u8,
    /// Shown dimmed after the label (a description); not matched by the label's fuzzy match.
    detail: []const u8 = "",
    /// The keys that run it, for a column of its own (`Ctrl+S, Alt+K f s`); empty for none. Matched as a plain, case-insensitive
    /// substring when the label does not match well (so typing `ctrl+s` finds Save).
    keys: []const u8 = "",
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
        f.hide(gpa);
        f.title = title;
        errdefer f.hide(gpa);
        for (list) |item| {
            const label = try gpa.dupe(u8, item.label);
            errdefer gpa.free(label);
            const detail = try gpa.dupe(u8, item.detail);
            errdefer gpa.free(detail);
            const keys = try gpa.dupe(u8, item.keys);
            errdefer gpa.free(keys);
            try f.items.append(gpa, .{ .label = label, .detail = detail, .keys = keys, .value = item.value });
        }
        f.open = true;
        try f.refilter(gpa);
    }

    /// Closes it and frees what it kept.
    pub fn hide(f: *Finder, gpa: std.mem.Allocator) void {
        for (f.items.items) |item| {
            gpa.free(item.label);
            gpa.free(item.detail);
            gpa.free(item.keys);
        }
        f.items.deinit(gpa);
        f.items = .empty;
        f.query.deinit(gpa);
        f.query = .empty;
        f.shown.deinit(gpa);
        f.shown = .empty;
        f.title = "";
        f.selected = 0;
        f.open = false;
    }

    /// Adds typed text to the query, narrows the list, selects the first row.
    pub fn typeText(f: *Finder, gpa: std.mem.Allocator, text: []const u8) !void {
        try f.query.appendSlice(gpa, text);
        try f.refilter(gpa);
    }

    /// Removes the last character (a whole UTF-8 sequence) of the query and widens the list; selects the first row. Nothing when the query is empty.
    pub fn backspace(f: *Finder, gpa: std.mem.Allocator) !void {
        if (f.query.items.len == 0) return;
        var start = f.query.items.len - 1;
        while (start > 0 and f.query.items[start] & 0xC0 == 0x80) start -= 1;
        f.query.shrinkRetainingCapacity(start);
        try f.refilter(gpa);
    }

    /// Clears the query.
    pub fn clearQuery(f: *Finder, gpa: std.mem.Allocator) !void {
        f.query.clearRetainingCapacity();
        try f.refilter(gpa);
    }

    /// Up or down in the shown rows, stopping at the ends.
    pub fn move(f: *Finder, delta: isize) void {
        if (f.shown.items.len == 0) {
            f.selected = 0;
            return;
        }
        const last: isize = @intCast(f.shown.items.len - 1);
        f.selected = @intCast(std.math.clamp(@as(isize, @intCast(f.selected)) + delta, 0, last));
    }

    /// How many rows match.
    pub fn count(f: *const Finder) usize {
        return f.shown.items.len;
    }

    /// The item in row `row` of those that match; null past the end.
    pub fn at(f: *const Finder, row: usize) ?Item {
        if (row >= f.shown.items.len) return null;
        const index = f.shown.items[row];
        if (index >= f.items.items.len) return null;
        return f.items.items[index];
    }

    /// The selected item; null when nothing matches.
    pub fn chosen(f: *const Finder) ?Item {
        return f.at(f.selected);
    }

    /// Works out which items match the query (best first) and selects the first row.
    fn refilter(f: *Finder, gpa: std.mem.Allocator) !void {
        const labels = try gpa.alloc([]const u8, f.items.items.len);
        defer gpa.free(labels);
        for (f.items.items, 0..) |item, i| labels[i] = item.label;

        const order = try fuzzy.rank(gpa, f.query.items, labels);
        defer gpa.free(order);
        try f.shown.ensureTotalCapacity(gpa, order.len);
        f.shown.clearRetainingCapacity();
        f.shown.appendSliceAssumeCapacity(order);
        f.selected = 0;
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

const keyed = [_]Item{
    .{ .label = "Save", .keys = "Ctrl+S, Alt+K f s", .value = 0 },
    .{ .label = "Select all", .keys = "Ctrl+A, Alt+K e a", .value = 1 },
    .{ .label = "Start of line", .value = 2 },
    .{ .label = "Zoom", .keys = "Ctrl+Plus", .value = 3 },
};

test "show keeps each item's keys" {
    var f: Finder = .{};
    defer f.hide(testing.allocator);
    try f.show(testing.allocator, "Run", &keyed);
    try testing.expectEqualStrings("Ctrl+S, Alt+K f s", f.at(0).?.keys);
    try testing.expectEqualStrings("", f.at(2).?.keys);
}

test "typing keys finds the action they run, after the labels that match" {
    var f: Finder = .{};
    defer f.hide(testing.allocator);
    try f.show(testing.allocator, "Run", &keyed);
    try f.typeText(testing.allocator, "ctrl+s"); // no label has it; Save's keys do
    try testing.expectEqual(@as(usize, 1), f.count());
    try testing.expectEqual(@as(usize, 0), f.chosen().?.value);
    try f.clearQuery(testing.allocator);
    try f.typeText(testing.allocator, "ALT+K E"); // any case, and a chord is a substring
    try testing.expectEqual(@as(usize, 1), f.count());
    try testing.expectEqual(@as(usize, 1), f.chosen().?.value);
    try f.clearQuery(testing.allocator);
    try f.typeText(testing.allocator, "ctrl");
    try testing.expectEqual(@as(usize, 3), f.count()); // three have `ctrl` in their keys, in the order given
    try testing.expectEqual(@as(usize, 0), f.at(0).?.value);
    try testing.expectEqual(@as(usize, 1), f.at(1).?.value);
    try testing.expectEqual(@as(usize, 3), f.at(2).?.value);
}

test "a label match comes before a keys match, and a one letter query does not look at keys" {
    var f: Finder = .{};
    defer f.hide(testing.allocator);
    try f.show(testing.allocator, "Run", &keyed);
    try f.typeText(testing.allocator, "sa"); // Save and Select all by label (tight); Start of line is scattered and left out
    try testing.expectEqual(@as(usize, 2), f.count());
    try testing.expectEqual(@as(usize, 0), f.at(0).?.value);
    try testing.expectEqual(@as(usize, 1), f.at(1).?.value);
    try f.clearQuery(testing.allocator);
    try f.typeText(testing.allocator, "z"); // Zoom by label; no other item has a z in its keys either way
    try testing.expectEqual(@as(usize, 1), f.count());
    try f.clearQuery(testing.allocator);
    try f.typeText(testing.allocator, "p"); // `Ctrl+Plus` has a p, but one letter does not search keys: nothing has a p in its label
    try testing.expectEqual(@as(usize, 0), f.count());
}

test "a loose label match is left out when a keys match exists, and kept when nothing else matches" {
    var f: Finder = .{};
    defer f.hide(testing.allocator);
    try f.show(testing.allocator, "Run", &.{
        .{ .label = "Cut", .keys = "Ctrl+X" }, // c...t: scattered in `Cut`? no: `ct` is not tight (u between)
        .{ .label = "Paste", .keys = "Alt+K e v" },
    });
    try f.typeText(testing.allocator, "ct");
    try testing.expectEqual(@as(usize, 1), f.count()); // only the loose label match: kept
    try f.clearQuery(testing.allocator);
    try f.typeText(testing.allocator, "ctrl+x");
    try testing.expectEqual(@as(usize, 1), f.count());
    try f.clearQuery(testing.allocator);
    try f.typeText(testing.allocator, "ctrl");
    try testing.expectEqual(@as(usize, 1), f.count()); // `Cut` has the keys; its label `ctrl` does not match
}
