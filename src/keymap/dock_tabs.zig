//! What each dock holds: an ordered list of panels (its tabs) and which one is shown. Pure data, no drawing and no layout: whether a dock is open, how big it is
//! and who has the focus are the layout's (`panes.DockState`, `tiles.Docks`); this says which panel a dock shows when it is open. Both editors use it through `Ui`.
//!
//! A panel is in exactly one dock. The first layout is the files tree on the left, the agent and the diff on the right, the debug pane at the bottom; a dock can be
//! sent to another (the two trade their tabs) and the tab shown is changed one step at a time.
const std = @import("std");
const panes = @import("panes.zig");

pub const Dock = panes.Dock;

/// What a dock can show.
pub const Panel = enum {
    files,
    agent,
    diff,
    debug,

    /// The letter that names the panel in a list of panels (`Alt+W d l`).
    pub fn key(p: Panel) u8 {
        return switch (p) {
            .files => 'f',
            .agent => 'a',
            .diff => 'd',
            .debug => 'b',
        };
    }

    /// The panel a list letter names, if any.
    pub fn ofKey(ch: u21) ?Panel {
        inline for (@typeInfo(Panel).@"enum".field_names) |name| {
            const p = @field(Panel, name);
            if (ch == p.key()) return p;
        }
        return null;
    }

    /// The name on the tab.
    pub fn label(p: Panel) []const u8 {
        return switch (p) {
            .files => "Files",
            .agent => "Agent",
            .diff => "Diff",
            .debug => "Debug",
        };
    }
};

/// A panel appears in one dock only, so no dock holds more than there are panels.
pub const max_tabs = @typeInfo(Panel).@"enum".field_names.len;

pub const Tabs = struct {
    items: [max_tabs]Panel = undefined,
    len: usize = 0,
    /// Index into `items` of the tab shown; always below `len` when `len` is not 0.
    active: usize = 0,

    pub fn slice(t: *const Tabs) []const Panel {
        return t.items[0..t.len];
    }

    pub fn shown(t: *const Tabs) ?Panel {
        if (t.len == 0) return null;
        return t.items[t.active];
    }

    fn indexOf(t: *const Tabs, p: Panel) ?usize {
        for (t.slice(), 0..) |q, i| if (q == p) return i;
        return null;
    }

    fn append(t: *Tabs, p: Panel) void {
        t.items[t.len] = p;
        t.len += 1;
    }

    fn remove(t: *Tabs, i: usize) void {
        var k = i;
        while (k + 1 < t.len) : (k += 1) t.items[k] = t.items[k + 1];
        t.len -= 1;
        if (t.len == 0) {
            t.active = 0;
        } else if (t.active > i or t.active >= t.len) {
            t.active -= 1;
        }
    }
};

pub const Set = struct {
    docks: [3]Tabs = defaults(),

    fn defaults() [3]Tabs {
        var d: [3]Tabs = @splat(.{});
        d[Dock.left.index()].append(.files);
        d[Dock.right.index()].append(.agent);
        d[Dock.right.index()].append(.diff);
        d[Dock.bottom.index()].append(.debug);
        return d;
    }

    pub fn tabs(s: *const Set, d: Dock) *const Tabs {
        return &s.docks[d.index()];
    }

    /// The panel the dock shows when it is open; null for a dock with no tab.
    pub fn shown(s: *const Set, d: Dock) ?Panel {
        return s.docks[d.index()].shown();
    }

    /// The dock that holds the panel.
    pub fn dockOf(s: *const Set, p: Panel) ?Dock {
        for (Dock.all) |d| if (s.docks[d.index()].indexOf(p) != null) return d;
        return null;
    }

    /// Whether the panel is the tab its dock shows.
    pub fn isShown(s: *const Set, p: Panel) bool {
        const d = s.dockOf(p) orelse return false;
        return s.shown(d) == p;
    }

    /// Makes the panel the tab shown in its dock. False when no dock holds it.
    pub fn show(s: *Set, p: Panel) bool {
        const d = s.dockOf(p) orelse return false;
        const t = &s.docks[d.index()];
        t.active = t.indexOf(p).?;
        return true;
    }

    /// The next tab (`delta` 1) or the previous one (-1) of the dock, going round. False when the dock has fewer than two.
    pub fn step(s: *Set, d: Dock, delta: i2) bool {
        const t = &s.docks[d.index()];
        if (t.len < 2) return false;
        const n: isize = @intCast(t.len);
        const next = @mod(@as(isize, @intCast(t.active)) + delta, n);
        t.active = @intCast(next);
        return true;
    }

    /// The two docks trade what they hold (a tab is never in two docks).
    pub fn swap(s: *Set, a: Dock, b: Dock) void {
        if (a == b) return;
        std.mem.swap(Tabs, &s.docks[a.index()], &s.docks[b.index()]);
    }

    /// The shown tab of dock `from` goes to dock `to` and becomes its shown tab. False when `from` is `to` or holds nothing.
    pub fn move(s: *Set, from: Dock, to: Dock) bool {
        if (from == to) return false;
        const src = &s.docks[from.index()];
        const p = src.shown() orelse return false;
        src.remove(src.active);
        const dst = &s.docks[to.index()];
        dst.append(p);
        dst.active = dst.len - 1;
        return true;
    }
};

test "the first layout: files left, agent and diff right, debug at the bottom" {
    const s: Set = .{};
    try std.testing.expectEqual(@as(?Panel, .files), s.shown(.left));
    try std.testing.expectEqual(@as(?Panel, .agent), s.shown(.right));
    try std.testing.expectEqual(@as(?Panel, .debug), s.shown(.bottom));
    try std.testing.expectEqual(@as(?Dock, .right), s.dockOf(.diff));
    try std.testing.expect(!s.isShown(.diff));
    try std.testing.expect(s.isShown(.agent));
}

test "show picks a tab of its dock and step goes round both ways" {
    var s: Set = .{};
    try std.testing.expect(s.show(.diff));
    try std.testing.expectEqual(@as(?Panel, .diff), s.shown(.right));
    try std.testing.expect(s.step(.right, 1)); // round to the first
    try std.testing.expectEqual(@as(?Panel, .agent), s.shown(.right));
    try std.testing.expect(s.step(.right, -1)); // and back round to the last
    try std.testing.expectEqual(@as(?Panel, .diff), s.shown(.right));
    try std.testing.expect(!s.step(.left, 1)); // one tab: nothing to step to
    try std.testing.expectEqual(@as(?Panel, .files), s.shown(.left));
}

test "swap trades the tabs, shown tab included" {
    var s: Set = .{};
    _ = s.show(.diff);
    s.swap(.right, .bottom);
    try std.testing.expectEqual(@as(?Dock, .bottom), s.dockOf(.diff));
    try std.testing.expectEqual(@as(?Dock, .right), s.dockOf(.debug));
    try std.testing.expectEqual(@as(?Panel, .diff), s.shown(.bottom));
    s.swap(.left, .left); // itself: nothing
    try std.testing.expectEqual(@as(?Panel, .files), s.shown(.left));
}

test "move takes the shown tab to another dock and shows it there; a dock may end up empty" {
    var s: Set = .{};
    try std.testing.expect(s.move(.left, .bottom)); // files joins debug
    try std.testing.expectEqual(@as(?Panel, null), s.shown(.left));
    try std.testing.expectEqual(@as(?Panel, .files), s.shown(.bottom));
    try std.testing.expectEqual(@as(usize, 2), s.tabs(.bottom).len);
    try std.testing.expect(!s.move(.left, .right)); // nothing to move
    try std.testing.expect(!s.move(.bottom, .bottom));
    // The right dock loses the agent: the diff, which was behind it, is shown.
    try std.testing.expect(s.move(.right, .left));
    try std.testing.expectEqual(@as(?Panel, .diff), s.shown(.right));
    try std.testing.expectEqual(@as(?Panel, .agent), s.shown(.left));
    // Every panel is still in exactly one dock.
    inline for (@typeInfo(Panel).@"enum".field_names) |name| {
        var n: usize = 0;
        for (Dock.all) |d| {
            for (s.tabs(d).slice()) |p| {
                if (p == @field(Panel, name)) n += 1;
            }
        }
        try std.testing.expectEqual(@as(usize, 1), n);
    }
}

test "removing a tab before the shown one keeps the same tab shown" {
    var s: Set = .{};
    _ = s.move(.left, .right); // right: agent, diff, files (files shown)
    var t = s.docks[Dock.right.index()];
    try std.testing.expectEqual(@as(?Panel, .files), t.shown());
    t.remove(0); // the agent goes
    try std.testing.expectEqual(@as(?Panel, .files), t.shown());
    t.remove(t.active); // the shown one goes: the one before it is shown
    try std.testing.expectEqual(@as(?Panel, .diff), t.shown());
}

test "every panel has its own list letter, and ofKey finds it back" {
    inline for (@typeInfo(Panel).@"enum".field_names) |name| {
        const p = @field(Panel, name);
        try std.testing.expectEqual(@as(?Panel, p), Panel.ofKey(p.key()));
    }
    try std.testing.expectEqual(@as(?Panel, null), Panel.ofKey('z'));
}
