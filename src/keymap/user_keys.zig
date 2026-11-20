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
const Binding = keymap.Binding;

/// The built-in tree with `bindings` merged in. Everything allocated (the menus, the problem lines) is from `arena`. One line per entry that could not be applied is
/// appended to `problems`.
pub fn build(arena: std.mem.Allocator, bindings: []const editor.settings.Bind, problems: *std.ArrayList([]const u8)) std.mem.Allocator.Error![]const Entry {
    // With nothing to merge the built-in tree is the answer itself: no allocation, and the hosts' `keymap.root.len` stays the same tree.
    if (bindings.len == 0) return keymap.root;

    const top = try copyMenu(arena, keymap.root);
    for (bindings) |entry| {
        const line = try applyEntry(arena, top, entry);
        if (line) |text| try problems.append(arena, text);
    }
    return toTree(arena, top);
}

/// A menu being built: the same shape as `Entry`, but a menu this build owns is a list that can grow. A menu no entry has walked into yet is still the
/// built-in `[]const Entry`: it is copied into the arena the first time an entry changes it, so the menus left alone stay the built-in ones.
const TempNode = union(enum) {
    run: Binding,
    menu: *std.ArrayList(TempEntry),
    original: []const Entry,
};

const TempEntry = struct {
    key: u8,
    label: []const u8,
    node: TempNode,
};

/// `menu` as a menu the build can change, one level deep: a submenu stays the built-in slice until `thaw` copies it.
fn copyMenu(arena: std.mem.Allocator, menu: []const Entry) std.mem.Allocator.Error!*std.ArrayList(TempEntry) {
    const list = try arena.create(std.ArrayList(TempEntry));
    list.* = .empty;
    try list.ensureTotalCapacity(arena, menu.len);
    for (menu) |e| {
        const node: TempNode = switch (e.node) {
            .run => |b| .{ .run = b },
            .menu => |sub| .{ .original = sub },
        };
        list.appendAssumeCapacity(.{ .key = e.key, .label = e.label, .node = node });
    }
    return list;
}

/// `node` as a menu the build can change, copying the built-in menu it still is into the arena. `node` must not be an action.
fn thaw(arena: std.mem.Allocator, node: *TempNode) std.mem.Allocator.Error!*std.ArrayList(TempEntry) {
    switch (node.*) {
        .menu => |sub| return sub,
        .run => unreachable,
        .original => |menu| {
            const sub = try copyMenu(arena, menu);
            node.* = .{ .menu = sub };
            return sub;
        },
    }
}

/// `list` as the `[]const Entry` a host walks. A menu no entry touched is the built-in slice itself; the ones that were copied are arena-owned.
fn toTree(arena: std.mem.Allocator, list: *const std.ArrayList(TempEntry)) std.mem.Allocator.Error![]const Entry {
    const out = try arena.alloc(Entry, list.items.len);
    for (list.items, 0..) |e, i| {
        out[i] = .{
            .key = e.key,
            .label = e.label,
            .node = switch (e.node) {
                .run => |b| .{ .run = b },
                .menu => |sub| .{ .menu = try toTree(arena, sub) },
                .original => |menu| .{ .menu = menu },
            },
        };
    }
    return out;
}

fn indexOf(menu: []const TempEntry, key: u8) ?usize {
    for (menu, 0..) |e, i| if (e.key == key) return i;
    return null;
}

/// What an entry's `action` names, or null when it names nothing.
const Act = union(enum) {
    none,
    run: Binding,
};

fn parseAction(arena: std.mem.Allocator, text: []const u8) std.mem.Allocator.Error!?Act {
    if (std.mem.eql(u8, text, "none")) return Act.none;
    if (std.mem.startsWith(u8, text, "shell:")) {
        const name = text["shell:".len..];
        const shell = std.meta.stringToEnum(keymap.Shell, name) orelse return null;
        return .{ .run = .{ .shell = shell } };
    }
    if (editor.actions.byId(text) == null) return null;
    // The id lives in the settings' arena; the tree lives in this one, so copy it and the two cannot outlive each other.
    return .{ .run = .{ .editor = try arena.dupe(u8, text) } };
}

/// The label an entry gets when it is put in the tree: none for an editor action (the catalog's label is shown), the shell action's own for a shell one.
fn labelFor(b: Binding) []const u8 {
    return switch (b) {
        .editor => "",
        .shell => |s| keymap.shellLabel(s),
    };
}

/// `text` with its control bytes written out (`\n`, `\r`, `\t`, `\xNN`), so a problem stays one line whatever the file held.
fn oneLine(arena: std.mem.Allocator, text: []const u8) std.mem.Allocator.Error![]const u8 {
    for (text) |c| if (c < 0x20 or c == 0x7f) {
        var out: std.ArrayList(u8) = .empty;
        for (text) |b| switch (b) {
            '\n' => try out.appendSlice(arena, "\\n"),
            '\r' => try out.appendSlice(arena, "\\r"),
            '\t' => try out.appendSlice(arena, "\\t"),
            0x20...0x7e, 0x80...0xff => try out.append(arena, b),
            else => try out.print(arena, "\\x{x:0>2}", .{b}),
        };
        return out.toOwnedSlice(arena);
    };
    return text;
}

/// One entry's problem as the one line that names the chord.
fn problem(arena: std.mem.Allocator, chord: []const u8, comptime fmt: []const u8, args: anytype) std.mem.Allocator.Error![]const u8 {
    return std.fmt.allocPrint(arena, "chord \"{s}\": " ++ fmt, .{try oneLine(arena, chord)} ++ args);
}

/// Merges one binding into `top`; null when it applied, else the line that says why it did not (nothing of it applied then).
fn applyEntry(arena: std.mem.Allocator, top: *std.ArrayList(TempEntry), entry: editor.settings.Bind) std.mem.Allocator.Error!?[]const u8 {
    const chord = entry.chord;
    if (chord.len == 0 or chord.len > keymap.max_depth)
        return try problem(arena, chord, "a chord is 1 to {d} letters", .{keymap.max_depth});
    for (chord) |c| if (!std.ascii.isLower(c))
        return try problem(arena, chord, "a chord is lower case letters a-z only", .{});

    const act = (try parseAction(arena, entry.action)) orelse
        return try problem(arena, chord, "\"{s}\" is not an action (a catalog id, shell:<name>, or none)", .{try oneLine(arena, entry.action)});

    const prefix = chord[0 .. chord.len - 1];
    const last = chord[chord.len - 1];

    // Walk the letters before the last one. A menu is entered; a key that is not there makes the menus still needed (for an action: `none` has nothing to take
    // away); an action blocks the way, and nothing of the entry applies.
    var menu = top;
    for (prefix, 0..) |key, at| {
        if (indexOf(menu.items, key)) |i| {
            switch (menu.items[i].node) {
                .run => return try problem(arena, chord, "\"{s}\" is an action, not a menu", .{prefix[0 .. at + 1]}),
                .menu => |sub| menu = sub,
                .original => menu = try thaw(arena, &menu.items[i].node),
            }
        } else {
            if (act == .none) return null; // nothing there to take away
            menu = try makeChain(arena, menu, chord, prefix[at..], at);
            break;
        }
    }

    switch (act) {
        .none => {
            const i = indexOf(menu.items, last) orelse return null;
            switch (menu.items[i].node) {
                .menu, .original => return try problem(arena, chord, "that chord is a menu: a menu cannot be taken away", .{}),
                .run => _ = menu.orderedRemove(i),
            }
        },
        .run => |b| {
            if (indexOf(menu.items, last)) |i| {
                switch (menu.items[i].node) {
                    .menu, .original => return try problem(arena, chord, "that chord is a menu: an action cannot replace it", .{}),
                    .run => {
                        menu.items[i].label = labelFor(b);
                        menu.items[i].node = .{ .run = b };
                    },
                }
            } else {
                try menu.append(arena, .{ .key = last, .label = labelFor(b), .node = .{ .run = b } });
            }
        },
    }
    return null;
}

/// Adds the menus for the rest of the prefix (`keys`, the first one at `at` in `chord`) under `parent`, and returns the last of them. A menu is labelled with
/// the letters pressed so far ("x", "xy").
fn makeChain(
    arena: std.mem.Allocator,
    parent: *std.ArrayList(TempEntry),
    chord: []const u8,
    keys: []const u8,
    at: usize,
) std.mem.Allocator.Error!*std.ArrayList(TempEntry) {
    var menu = parent;
    for (keys, 0..) |key, i| {
        const sub = try arena.create(std.ArrayList(TempEntry));
        sub.* = .empty;
        try menu.append(arena, .{
            .key = key,
            .label = try arena.dupe(u8, chord[0 .. at + i + 1]),
            .node = .{ .menu = sub },
        });
        menu = sub;
    }
    return menu;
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
