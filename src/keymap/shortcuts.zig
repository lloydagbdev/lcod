//! The direct keys of a host (`Ctrl+Z`, `F1`, ...) as data, so the menus the hosts share can show them beside an action: the which-key list
//! and the command palette. Each host has its own table (the keys differ: `Ctrl+/` is a terminal key, `Ctrl+Backspace` a window one) and gives
//! it to the `Ui` at startup. A table must not lie: `expectTruthful` is the check each host runs in its tests.
const std = @import("std");
const editor = @import("editor");
const keymap = @import("root.zig");

/// A direct key and what it does. `keys` is how it is written for the user: `Ctrl+Z`, `Alt+Shift+Up`, `F3`.
pub const Shortcut = struct {
    binding: keymap.Binding,
    keys: []const u8,
};

/// The keys written for `binding`: the first entry of `table` for it (`keymap.sameBinding`), or null when it has none.
pub fn lookup(table: []const Shortcut, binding: keymap.Binding) ?[]const u8 {
    for (table) |s| {
        if (keymap.sameBinding(s.binding, binding)) return s.keys;
    }
    return null;
}

test "lookup finds the keys of an editor action or a shell action, the first when there are two, and none otherwise" {
    const table = [_]Shortcut{
        .{ .binding = .{ .editor = "history.undo" }, .keys = "Ctrl+Z" },
        .{ .binding = .{ .shell = .palette }, .keys = "F1" },
        .{ .binding = .{ .shell = .palette }, .keys = "Ctrl+Shift+P" },
    };
    try std.testing.expectEqualStrings("Ctrl+Z", lookup(&table, .{ .editor = "history.undo" }).?);
    try std.testing.expectEqualStrings("F1", lookup(&table, .{ .shell = .palette }).?);
    try std.testing.expect(lookup(&table, .{ .editor = "history.redo" }) == null);
    try std.testing.expect(lookup(&table, .{ .shell = .quit }) == null);
    try std.testing.expect(lookup(&.{}, .{ .shell = .quit }) == null);
}

// ---- the check a host runs ----

/// A host's way to press a shortcut: translate `keys` into its own key event and give it to its key handler, with this `rt` and `ui`.
pub const PressFn = *const fn (ctx: *anyopaque, gpa: std.mem.Allocator, rt: *editor.Runtime, ui: *keymap.Ui, keys: []const u8) anyerror!void;

/// Everything about the editor and the `Ui` that a key or an action can change, as text: the first rows with their selections and carets,
/// the position, the search, the pickers and prompts, the message, the clipboard.
fn observe(gpa: std.mem.Allocator, rt: *editor.Runtime, ui: *keymap.Ui, out: *std.ArrayList(u8)) !void {
    var snap = editor.Snapshot.init(gpa);
    defer snap.deinit();
    _ = try rt.snapshot(&snap, 6, 0);
    for (snap.rows()) |r| {
        try out.print(gpa, "{d}|{s}|{any}|{any}|{any}\n", .{ r.line, r.text, r.ranges, r.carets, r.primary });
    }
    try out.print(gpa, "pos {d}:{d} carets {d} selecting {} recording {} dirty {} search {any} total {d}\n", .{
        snap.position.line,
        snap.position.col,
        snap.selection_count,
        snap.selecting,
        snap.recording,
        snap.dirty,
        snap.search,
        snap.total_lines,
    });
    try out.print(gpa, "ui running {} asking {} prompt {} {s} {s} finder {} {d} files {} picker {} chord {} message {s}\n", .{
        ui.running,
        ui.question != null,
        ui.prompt.open,
        @tagName(ui.prompt.kind),
        ui.prompt.text(),
        ui.finder.open,
        ui.finder.count(),
        ui.files.open,
        ui.picker.open,
        ui.chord.active(),
        ui.message.items,
    });
    if (ui.clipboard.get(gpa)) |text| {
        defer gpa.free(text);
        try out.print(gpa, "clipboard {s}\n", .{text});
    }
}

/// A runtime, a `Ui` and the clipboard it uses, in one of the states the check tries.
const Rig = struct {
    rt: editor.Runtime,
    ui: keymap.Ui = .{},
    clip: keymap.MemoryClipboard,

    const states = 3;

    fn create(gpa: std.mem.Allocator, state: usize) !*Rig {
        const rig = try gpa.create(Rig);
        errdefer gpa.destroy(rig);
        rig.* = .{
            .rt = try editor.Runtime.init(gpa, std.testing.io, ".", "t", "alpha beta\ngamma delta\nepsilon zeta"),
            .clip = .init(gpa),
        };
        errdefer rig.rt.deinit();
        rig.ui.clipboard = rig.clip.clipboard();
        const rt = &rig.rt;
        // every state: the caret in the middle of the second line, an edit made, another made and undone (so both undo and redo can act)
        try rt.run(.{ .move = .{ .lines = 1 } });
        for (0..3) |_| try rt.run(.{ .move = .right });
        try rt.run(.{ .insert = "X" });
        try rt.run(.{ .insert = "Y" });
        try rt.run(.undo);
        switch (state) {
            0 => {}, // no selection
            1 => { // a selection, and a search that is going
                try rt.run(.{ .search = .{ .query = "a" } });
                try rt.run(.{ .extend = .word_right });
            },
            else => { // two carets, and something on the clipboard
                try rt.run(.add_cursor_below);
                rig.clip.put("clip");
            },
        }
        return rig;
    }

    fn destroy(rig: *Rig, gpa: std.mem.Allocator) void {
        rig.ui.deinit(gpa);
        rig.clip.deinit();
        rig.rt.deinit();
        gpa.destroy(rig);
    }
};

/// Fails when a shortcut in `table` does not do what its binding does. For each entry and each of three prepared states, one editor gets the
/// key (through the host's own handler, by `press`) and another gets the binding (`Ui.runBinding`); what can be seen of the two must be the
/// same. It cannot tell two actions apart in a state where both do nothing, which is why the states have a selection or not, history to undo
/// and redo, a search and more than one caret.
pub fn expectTruthful(gpa: std.mem.Allocator, table: []const Shortcut, ctx: *anyopaque, press: PressFn) !void {
    for (table) |s| {
        for (0..Rig.states) |state| {
            const by_key = try Rig.create(gpa, state);
            defer by_key.destroy(gpa);
            const by_binding = try Rig.create(gpa, state);
            defer by_binding.destroy(gpa);
            try press(ctx, gpa, &by_key.rt, &by_key.ui, s.keys);
            try by_binding.ui.runBinding(gpa, &by_binding.rt, s.binding);

            var seen_key: std.ArrayList(u8) = .empty;
            defer seen_key.deinit(gpa);
            var seen_binding: std.ArrayList(u8) = .empty;
            defer seen_binding.deinit(gpa);
            try observe(gpa, &by_key.rt, &by_key.ui, &seen_key);
            try observe(gpa, &by_binding.rt, &by_binding.ui, &seen_binding);
            if (!std.mem.eql(u8, seen_key.items, seen_binding.items)) {
                std.debug.print("\nshortcut {s} is not what its binding does, in state {d}\n--- the key:\n{s}--- the binding:\n{s}\n", .{ s.keys, state, seen_key.items, seen_binding.items });
                return error.ShortcutIsNotItsBinding;
            }
        }
    }
}

fn pressUndo(ctx: *anyopaque, gpa: std.mem.Allocator, rt: *editor.Runtime, ui: *keymap.Ui, keys: []const u8) anyerror!void {
    _ = ctx;
    _ = gpa;
    _ = ui;
    if (std.mem.eql(u8, keys, "ok")) try rt.run(.redo) else try rt.run(.undo);
}

test "the check passes a shortcut that does what its binding does, and fails one that does something else" {
    const gpa = std.testing.allocator;
    var ctx: u8 = 0;
    // the stand-in host runs redo for "ok" and undo for anything else
    try expectTruthful(gpa, &.{.{ .binding = .{ .editor = "history.redo" }, .keys = "ok" }}, &ctx, pressUndo);
    try std.testing.expectError(error.ShortcutIsNotItsBinding, expectTruthful(gpa, &.{.{ .binding = .{ .editor = "history.redo" }, .keys = "lies" }}, &ctx, pressUndo));
}
