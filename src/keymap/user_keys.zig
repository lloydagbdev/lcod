//! The user's own leader chords (`settings.zon`'s `.bindings`): the built-in tree (`keymap.root`) with them merged in. Host code both interfaces share, so a chord means the
//! same in the terminal and in the window. The core only parses the entries (`editor.settings.Bind`); what a chord or an action id is, is decided here.
//!
//! The rules, per entry (entries are applied in order, a later one wins over an earlier one for the same chord):
//! - `chord` is 1 to `keymap.max_depth` lower case letters `a`-`z`: plain letters only, as the built-in tree, so a chord works on any layout. Anything else is a problem.
//! - `action` is a catalog id (`editor.actions.byId`), `"shell:<name>"` with the name of a `keymap.Shell` action, or `"none"`. Anything else is a problem.
//! - The letters before the last one walk the tree. A letter that is not there makes a new menu, labelled with the letters pressed so far (`"x"`, `"xy"`); a letter that is a
//!   menu is entered; a letter that is an action is a problem (`"tmx"` when `tm` runs something): nothing is applied for that entry.
//! - The last letter: a new action is appended at the end of its menu; one that is an action is replaced where it stands (the order of the which-key list does not change);
//!   one that is a menu is a problem. `"none"` takes an action away (nothing to take away is no problem); a menu cannot be taken away (a problem).
//! - A problem skips its entry only: every entry without one applies. Each problem is one line that names the chord, for the status line.
//! The tree is built from a copy: `keymap.root` is never changed, and with no entries the result is `keymap.root` itself.
const std = @import("std");
const editor = @import("editor");
const keymap = @import("root.zig");

const Entry = keymap.Entry;

/// The built-in tree with `bindings` merged in. Everything allocated (the menus, the problem lines) is from `arena`. One line per entry that could not be applied is
/// appended to `problems`.
pub fn build(arena: std.mem.Allocator, bindings: []const editor.settings.Bind, problems: *std.ArrayList([]const u8)) std.mem.Allocator.Error![]const Entry {
    _ = .{ arena, bindings, problems };
    return keymap.root; // TODO(keybindings)
}

const testing = std.testing;

const Built = struct {
    arena: std.heap.ArenaAllocator,
    tree: []const Entry,
    problems: std.ArrayList([]const u8),

    fn make(bindings: []const editor.settings.Bind) !Built {
        var b: Built = .{ .arena = .init(testing.allocator), .tree = undefined, .problems = .empty };
        errdefer b.arena.deinit();
        b.tree = try build(b.arena.allocator(), bindings, &b.problems);
        return b;
    }

    fn deinit(b: *Built) void {
        b.arena.deinit(); // the problem lines and the list's items are in it; the list's own buffer is the arena's too
    }
};

fn find(menu: []const Entry, key: u8) ?Entry {
    for (menu) |e| if (e.key == key) return e;
    return null;
}

fn bind(chord: []const u8, action: []const u8) editor.settings.Bind {
    return .{ .chord = chord, .action = action };
}

fn expectRuns(e: Entry, id: []const u8) !void {
    try testing.expectEqualStrings(id, e.node.run.editor);
}

test "no entries: the tree is the built-in one" {
    var b = try Built.make(&.{});
    defer b.deinit();
    try testing.expectEqual(keymap.root.ptr, b.tree.ptr);
    try testing.expectEqual(@as(usize, 0), b.problems.items.len);
}

test "a new chord is appended to the top menu, and the built-in ones stay as they were" {
    var b = try Built.make(&.{bind("x", "text.upper")});
    defer b.deinit();
    try testing.expectEqual(@as(usize, 0), b.problems.items.len);
    try testing.expectEqual(keymap.root.len + 1, b.tree.len);
    for (keymap.root, b.tree[0..keymap.root.len]) |want, got| try testing.expectEqual(want.key, got.key);
    const e = b.tree[b.tree.len - 1];
    try testing.expectEqual(@as(u8, 'x'), e.key);
    try expectRuns(e, "text.upper");
    try testing.expectEqualStrings(editor.actions.byId("text.upper").?.label, keymap.labelOf(e)); // the label is the catalog's
    try testing.expect(find(keymap.root, 'x') == null); // the built-in tree was not touched
}

test "a chord of several letters makes the menus it needs, labelled with the letters so far" {
    var b = try Built.make(&.{ bind("xy", "text.upper"), bind("xz", "text.lower") });
    defer b.deinit();
    try testing.expectEqual(@as(usize, 0), b.problems.items.len);
    const x = find(b.tree, 'x') orelse return error.NoMenu;
    try testing.expectEqualStrings("x", x.label);
    try testing.expectEqual(@as(usize, 2), x.node.menu.len);
    try expectRuns(find(x.node.menu, 'y').?, "text.upper");
    try expectRuns(find(x.node.menu, 'z').?, "text.lower");
    var b2 = try Built.make(&.{bind("abc", "text.upper")});
    defer b2.deinit();
    const a = find(b2.tree, 'a').?;
    const ab = find(a.node.menu, 'b').?;
    try testing.expectEqualStrings("ab", ab.label);
    try expectRuns(find(ab.node.menu, 'c').?, "text.upper");
}

test "a chord into a built-in menu is appended to it, and the others in it stay" {
    var b = try Built.make(&.{bind("tx", "edit.delete_lines")});
    defer b.deinit();
    try testing.expectEqual(@as(usize, 0), b.problems.items.len);
    const old = find(keymap.root, 't').?.node.menu;
    const t = find(b.tree, 't').?.node.menu;
    try testing.expectEqual(old.len + 1, t.len);
    for (old, t[0..old.len]) |want, got| try testing.expectEqual(want.key, got.key);
    try expectRuns(t[t.len - 1], "edit.delete_lines");
}

test "a chord that is already an action is replaced where it stands, and none takes it away" {
    var b = try Built.make(&.{bind("tm", "text.upper")});
    defer b.deinit();
    try testing.expectEqual(@as(usize, 0), b.problems.items.len);
    const old = find(keymap.root, 't').?.node.menu;
    const t = find(b.tree, 't').?.node.menu;
    try testing.expectEqual(old.len, t.len);
    for (old, t) |want, got| try testing.expectEqual(want.key, got.key); // same order
    try expectRuns(find(t, 'm').?, "text.upper");

    var gone = try Built.make(&.{bind("tm", "none")});
    defer gone.deinit();
    try testing.expectEqual(@as(usize, 0), gone.problems.items.len);
    const t2 = find(gone.tree, 't').?.node.menu;
    try testing.expectEqual(old.len - 1, t2.len);
    try testing.expect(find(t2, 'm') == null);

    var nothing = try Built.make(&.{bind("zz", "none")}); // nothing to take away: no problem, and no menu made for it
    defer nothing.deinit();
    try testing.expectEqual(@as(usize, 0), nothing.problems.items.len);
    try testing.expectEqual(keymap.root.len, nothing.tree.len);
    try testing.expect(find(nothing.tree, 'z') == null);
}

test "a shell action is bound as shell:<name>" {
    var b = try Built.make(&.{bind("xs", "shell:syntax_pick")});
    defer b.deinit();
    try testing.expectEqual(@as(usize, 0), b.problems.items.len);
    const e = find(find(b.tree, 'x').?.node.menu, 's').?;
    try testing.expectEqual(keymap.Shell.syntax_pick, e.node.run.shell);
    try testing.expectEqualStrings(keymap.shellLabel(.syntax_pick), keymap.labelOf(e));
}

test "a later entry for the same chord wins" {
    var b = try Built.make(&.{ bind("x", "text.upper"), bind("x", "text.lower") });
    defer b.deinit();
    try testing.expectEqual(@as(usize, 0), b.problems.items.len);
    try expectRuns(find(b.tree, 'x').?, "text.lower");
}

test "a bad entry is a problem that names its chord and is skipped; the good ones still apply" {
    var b = try Built.make(&.{
        bind("", "text.upper"), // no letters
        bind("abcde", "text.upper"), // deeper than the tree goes
        bind("X", "text.upper"), // not lower case
        bind("a1", "text.upper"), // not a letter
        bind("nn", "no.such.action"),
        bind("ns", "shell:nope"),
        bind("tmx", "text.upper"), // tm is an action, not a menu
        bind("t", "text.upper"), // t is a menu
        bind("f", "none"), // and so is f
        bind("g", "text.lower"), // this one is fine (g is the built-in go to line: replaced)
        bind("y", "text.upper"), // and this one
    });
    defer b.deinit();
    try testing.expectEqual(@as(usize, 9), b.problems.items.len);
    const chords = [_][]const u8{ "", "abcde", "X", "a1", "nn", "ns", "tmx", "t", "f" };
    for (chords, b.problems.items) |chord, line| {
        try testing.expect(line.len > 0);
        try testing.expect(std.mem.indexOfScalar(u8, line, '\n') == null);
        if (chord.len > 0) try testing.expect(std.mem.indexOf(u8, line, chord) != null);
    }
    try expectRuns(find(b.tree, 'g').?, "text.lower");
    try expectRuns(find(b.tree, 'y').?, "text.upper");
    try testing.expect(find(b.tree, 't').?.node == .menu); // untouched
    try testing.expect(find(b.tree, 'n') == null or find(b.tree, 'n').?.node == .menu); // no half-made `n` menu for a bad action
}

test "the Chord engine walks the merged tree, and the which-key list shows the new entries" {
    var b = try Built.make(&.{ bind("x", "text.upper"), bind("ty", "text.lower") });
    defer b.deinit();
    var c: keymap.Chord = .{ .tree = b.tree };
    c.begin();
    try testing.expect(find(c.entries(), 'x') != null);
    try testing.expectEqualStrings("text.upper", c.press('x').run.editor);
    c.begin();
    try testing.expectEqual(keymap.Chord.Result.pending, c.press('t'));
    try testing.expect(find(c.entries(), 'y') != null);
    try testing.expectEqualStrings("text.lower", c.press('y').run.editor);
    var plain: keymap.Chord = .{}; // a chord with no tree of its own still walks the built-in one
    plain.begin();
    try testing.expectEqual(keymap.Chord.Result.cancelled, plain.press('x'));
}

test "Ui.applyBindings: the chord walks the new tree, a problem comes back as one message, and applying again starts over" {
    var ui: keymap.Ui = .{};
    defer ui.deinit(testing.allocator);
    const none = try ui.applyBindings(testing.allocator, &.{bind("x", "text.upper")});
    try testing.expect(none == null);
    ui.chord.begin();
    try testing.expectEqualStrings("text.upper", ui.chord.press('x').run.editor);

    const msg = (try ui.applyBindings(testing.allocator, &.{ bind("x", "text.lower"), bind("qq1", "text.upper"), bind("y", "nope") })) orelse return error.NoMessage;
    defer testing.allocator.free(msg);
    try testing.expect(std.mem.indexOf(u8, msg, "settings.zon") != null);
    try testing.expect(std.mem.indexOf(u8, msg, "bindings") != null);
    try testing.expect(std.mem.indexOf(u8, msg, "qq1") != null); // the first problem
    ui.chord.begin();
    try testing.expectEqualStrings("text.lower", ui.chord.press('x').run.editor); // the good entry applied

    try testing.expect((try ui.applyBindings(testing.allocator, &.{})) == null);
    try testing.expectEqual(keymap.root.ptr, ui.chord.tree.ptr);
    ui.chord.begin();
    try testing.expectEqual(keymap.Chord.Result.cancelled, ui.chord.press('x'));
}
