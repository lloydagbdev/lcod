//! The files tree in the left dock, through `Ui`: showing it, following the current file, keys that open a file, clicks, and hiding it. A temporary folder with no repository
//! (what the tree shows of git is `files_pane_test.zig`'s). These tests are the specification of `Ui.treeSync`, `treeView`, `treeOwnsKeys`, `treeKey` and `treeClick`.
const std = @import("std");
const editor = @import("editor");
const keymap = @import("root.zig");
const Ui = @import("ui.zig").Ui;

const testing = std.testing;
const gpa = testing.allocator;

const Fx = struct {
    tmp: testing.TmpDir,
    root: [:0]u8,
    rt: editor.Runtime,
    ui: Ui,

    fn init(fx: *Fx) !void {
        fx.tmp = testing.tmpDir(.{ .iterate = true });
        errdefer fx.tmp.cleanup();
        fx.root = try fx.tmp.dir.realPathFileAlloc(testing.io, ".", gpa);
        errdefer gpa.free(fx.root);
        try fx.tmp.dir.createDirPath(testing.io, "sub");
        try fx.tmp.dir.writeFile(testing.io, .{ .sub_path = "a.txt", .data = "alpha\n" });
        try fx.tmp.dir.writeFile(testing.io, .{ .sub_path = "b.txt", .data = "bravo\n" });
        try fx.tmp.dir.writeFile(testing.io, .{ .sub_path = "sub/c.txt", .data = "charlie\n" });
        fx.rt = try editor.Runtime.init(gpa, testing.io, fx.root, "scratch", "");
        errdefer fx.rt.deinit();
        fx.rt.lsp.enabled = false;
        fx.rt.syn.enabled = false;
        fx.rt.dap.enabled = false;
        fx.ui = .{};
        _ = try fx.rt.open("a.txt");
        fx.ui.setPaneArea(.{ .x = 0, .y = 0, .w = 100, .h = 40 }, 1);
        try fx.ui.syncPanes(gpa, &fx.rt);
    }

    fn deinit(fx: *Fx) void {
        fx.ui.deinit(gpa);
        fx.rt.deinit();
        gpa.free(fx.root);
        fx.tmp.cleanup();
    }

    fn turn(fx: *Fx) !void {
        try fx.rt.poll();
        try fx.ui.syncPanes(gpa, &fx.rt);
        try fx.ui.treeSync(gpa, &fx.rt);
    }

    fn row(fx: *Fx, path: []const u8) bool {
        for (fx.ui.tree.rows) |r| if (std.mem.eql(u8, r.path, path)) return true;
        return false;
    }
};

test "showing the tree builds the rows and puts the cursor on the current file; hiding it keeps nothing and stops the watching" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try testing.expect(!fx.ui.panelShown(.files));
    try fx.ui.togglePanel(gpa, &fx.rt, .files);
    try fx.turn();
    try testing.expect(fx.ui.panelShown(.files) and fx.ui.treeOwnsKeys());
    try testing.expect(fx.row("sub") and fx.row("a.txt") and fx.row("b.txt") and !fx.row("sub/c.txt"));
    try testing.expectEqualStrings("a.txt", fx.ui.tree.rows[fx.ui.tree.cursor].path);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const v = (try fx.ui.treeView(arena.allocator(), 20)).?;
    try testing.expectEqual(@as(usize, 3), v.lines.len);
    try testing.expect(v.lines[1].cursor); // sub first (folders come first), then a.txt
    try fx.ui.togglePanel(gpa, &fx.rt, .files); // hide
    try fx.turn();
    try testing.expect(!fx.ui.panelShown(.files));
    try testing.expectEqual(@as(usize, 0), fx.ui.tree.rows.len);
    try testing.expectEqual(@as(usize, 0), fx.rt.tree.dirs.items.len);
}

test "Enter on a file opens it and the focus goes to the panes; Right opens a folder; a click does the same" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.ui.togglePanel(gpa, &fx.rt, .files);
    try fx.turn();
    try fx.ui.treeKey(gpa, &fx.rt, .down, 10); // b.txt
    try fx.ui.treeKey(gpa, &fx.rt, .enter, 10);
    try fx.turn();
    try testing.expect(std.mem.endsWith(u8, fx.rt.currentPath().?, "b.txt"));
    try testing.expectEqual(@as(?keymap.panes.Dock, null), fx.ui.dockFocused()); // the focus went back to the panes
    try testing.expect(!fx.ui.treeOwnsKeys());
    // the tree follows the file now under the caret, while it has no focus
    try testing.expectEqualStrings("b.txt", fx.ui.tree.rows[fx.ui.tree.cursor].path);
    // a click on the folder's row opens it (the dock gets the focus first, as the hosts do)
    try fx.ui.paneAction(gpa, &fx.rt, .{ .dock_toggle = .left });
    try fx.ui.paneAction(gpa, &fx.rt, .{ .dock_toggle = .left });
    try fx.turn();
    try testing.expect(fx.ui.treeOwnsKeys());
    try fx.ui.treeClick(gpa, &fx.rt, 0); // sub
    try fx.turn();
    try testing.expect(fx.row("sub/c.txt"));
    try fx.ui.treeClick(gpa, &fx.rt, 1); // sub/c.txt
    try fx.turn();
    try testing.expect(std.mem.endsWith(u8, fx.rt.currentPath().?, "c.txt"));
}

test "a tree that is not the shown tab of its dock takes no keys, and its letters are the tree's own" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.ui.togglePanel(gpa, &fx.rt, .files);
    try fx.turn();
    try fx.ui.treeKey(gpa, &fx.rt, .toggle_ignored, 10);
    try testing.expect(fx.ui.tree.show_ignored);
    try testing.expectEqual(@as(?keymap.files_pane.Key, .toggle_ignored), keymap.files_pane.Pane.charKey('i'));
    try testing.expectEqual(@as(?keymap.files_pane.Key, null), keymap.files_pane.Pane.charKey('x'));
    // send the left dock to the bottom: the tree is still the shown tab of its dock
    try fx.ui.paneAction(gpa, &fx.rt, .{ .dock_send = .bottom });
    try testing.expectEqual(@as(?keymap.panes.Dock, .bottom), fx.ui.dock_tabs.dockOf(.files));
    // stepping tabs where the dock has one says so and changes nothing
    try fx.ui.paneAction(gpa, &fx.rt, .{ .dock_tab = 1 });
    try testing.expectEqual(@as(?keymap.dock_tabs.Panel, .files), fx.ui.dock_tabs.shown(.bottom));
}

fn exists(fx: *Fx, rel: []const u8) bool {
    _ = fx.tmp.dir.statFile(testing.io, rel, .{}) catch return false;
    return true;
}

fn answer(fx: *Fx, text: []const u8) !void {
    try fx.ui.prompt.insert(gpa, text);
    _ = try fx.ui.modalKey(gpa, &fx.rt, .enter);
    try fx.turn();
}

test "n makes a file in the folder under the cursor and opens it; N makes a folder; the tree shows both" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.ui.togglePanel(gpa, &fx.rt, .files);
    try fx.turn();
    try fx.ui.treeKey(gpa, &fx.rt, .home, 10); // sub
    try fx.ui.treeKey(gpa, &fx.rt, .new_file, 10);
    try testing.expect(fx.ui.prompt.open and fx.ui.prompt.kind == .tree_new_file);
    try testing.expectEqualStrings("sub/", fx.ui.prompt.text()); // the folder of the row is filled in (and opened)
    try answer(&fx, "d.txt");
    try testing.expect(exists(&fx, "sub/d.txt"));
    try testing.expect(std.mem.endsWith(u8, fx.rt.currentPath().?, "sub/d.txt")); // the new file is open, in the panes
    try testing.expect(fx.row("sub/d.txt"));
    // N on a file: beside it, in the root here
    try fx.ui.paneAction(gpa, &fx.rt, .{ .dock_toggle = .left });
    try fx.ui.paneAction(gpa, &fx.rt, .{ .dock_toggle = .left });
    try fx.turn();
    fx.ui.tree.cursor = fx.ui.tree.rows.len - 1;
    try fx.ui.treeKey(gpa, &fx.rt, .new_folder, 10);
    try testing.expect(fx.ui.prompt.kind == .tree_new_folder);
    try answer(&fx, "fresh");
    try testing.expect(exists(&fx, "fresh"));
    try testing.expect(fx.row("fresh"));
    // a name that is only the folder does nothing
    try fx.ui.treeKey(gpa, &fx.rt, .home, 10);
    try fx.ui.treeKey(gpa, &fx.rt, .new_file, 10);
    _ = try fx.ui.modalKey(gpa, &fx.rt, .enter);
    try testing.expect(!fx.ui.prompt.open);
}

test "m moves what is under the cursor and the open buffer follows; d asks, and only y deletes" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.ui.togglePanel(gpa, &fx.rt, .files);
    try fx.turn();
    // a.txt is under the cursor (the current file)
    try fx.ui.treeKey(gpa, &fx.rt, .rename, 10);
    try testing.expect(fx.ui.prompt.kind == .tree_rename);
    try testing.expectEqualStrings("a.txt", fx.ui.prompt.text());
    fx.ui.prompt.input.clearRetainingCapacity();
    fx.ui.prompt.caret = 0;
    try answer(&fx, "sub/z.txt");
    try testing.expect(!exists(&fx, "a.txt") and exists(&fx, "sub/z.txt"));
    try testing.expect(std.mem.endsWith(u8, fx.rt.currentPath().?, "sub/z.txt"));
    try testing.expect(fx.ui.treeOwnsKeys()); // the focus stayed in the tree
    // delete: anything but y keeps it
    try fx.ui.treeKey(gpa, &fx.rt, .delete, 10);
    try testing.expect(fx.ui.prompt.kind == .tree_delete);
    try answer(&fx, "n");
    try testing.expect(exists(&fx, "sub/z.txt"));
    try fx.ui.treeKey(gpa, &fx.rt, .delete, 10);
    try answer(&fx, "y");
    try testing.expect(!exists(&fx, "sub/z.txt"));
    try testing.expect(!fx.row("sub/z.txt"));
    // a folder goes with what is in it
    try fx.ui.treeKey(gpa, &fx.rt, .home, 10); // sub
    try fx.ui.treeKey(gpa, &fx.rt, .delete, 10);
    try answer(&fx, "y");
    try testing.expect(!exists(&fx, "sub"));
}
