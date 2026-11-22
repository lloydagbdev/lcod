//! The lists of recent files and recent root directories, as the host shows them (`Ui` state in `ui.zig`): the shared code both interfaces use. The core gives the paths
//! (`Runtime.recentFiles`, `Runtime.recentDirs`); this makes the list and does what a choice means. A choice, not a list of places: Enter closes the list.
const std = @import("std");
const editor = @import("editor");
const keymap = @import("root.zig");

const Ui = keymap.Ui;

pub const Kind = enum { files, dirs };

/// Shows the recent files (`.files`, title `Recent files`) or directories (`.dirs`, title `Recent directories`) in the fuzzy list, most recent first: a row is the path
/// relative to the root when it is under it (the root itself is `.`) and the absolute path otherwise, the row's `value` is its index in `ui.finder_paths` (which owns
/// the absolute paths until the list closes: `Ui.hideFinder` frees them), and the `Ui.finder_kind` is `.recent_files` or `.recent_dirs`. A list that was open is
/// replaced. No paths: no list, and the message `no recent files` or `no recent directories`. Dropped, with that message's twin `recent files: close the prompt first`
/// (or `recent directories: ...`), while a prompt or a picker has the keys.
pub fn show(ui: *Ui, gpa: std.mem.Allocator, rt: *editor.Runtime, kind: Kind) !void {
    const what: []const u8 = switch (kind) {
        .files => "files",
        .dirs => "directories",
    };
    // What the user is typing keeps the keys: the list is dropped, not shown over it. The fuzzy list itself is not one of
    // these (a list that was open is replaced below).
    if (ui.prompt.open or ui.picker.open or ui.files.open) {
        return ui.say(gpa, "recent {s}: close the prompt first", .{what});
    }
    const paths = switch (kind) {
        .files => try rt.recentFiles(gpa),
        .dirs => try rt.recentDirs(gpa),
    };
    if (paths.len == 0) {
        editor.Runtime.freeRecent(gpa, paths);
        return ui.say(gpa, "no recent {s}", .{what});
    }
    ui.hideFinder(gpa); // the list that was open is replaced, and what it stood for is freed
    ui.finder_paths = paths;
    errdefer ui.hideFinder(gpa);

    var items: std.ArrayList(keymap.FinderItem) = .empty;
    defer items.deinit(gpa);
    try items.ensureTotalCapacity(gpa, paths.len);
    for (paths, 0..) |path, i| {
        items.appendAssumeCapacity(.{ .label = label(path, rt.root), .value = i });
    }

    ui.finder_kind = switch (kind) {
        .files => .recent_files,
        .dirs => .recent_dirs,
    };
    try ui.finder.show(gpa, switch (kind) {
        .files => "Recent files",
        .dirs => "Recent directories",
    }, items.items);
}

/// What Enter on the row with this `index` (its `value`) does: the list closes first, then a file is opened (`rt.open`), or a directory becomes the root
/// (`.file = .set_root`). A path that cannot be used any more (the file is gone, the directory too) is the core's message, not an error here.
pub fn choose(ui: *Ui, gpa: std.mem.Allocator, rt: *editor.Runtime, kind: Kind, index: usize) !void {
    if (index >= ui.finder_paths.len) return;
    // Copied out first: closing the list frees the paths it held.
    const path = try gpa.dupe(u8, ui.finder_paths[index]);
    defer gpa.free(path);
    ui.hideFinder(gpa);
    switch (kind) {
        .files => _ = try rt.open(path),
        .dirs => try rt.run(.{ .file = .{ .set_root = path } }),
    }
}

/// A row's label: the path relative to the root when it is under it (the root itself is `.`), the absolute path otherwise.
fn label(path: []const u8, root: []const u8) []const u8 {
    if (std.mem.eql(u8, path, root)) return ".";
    if (path.len > root.len and std.mem.startsWith(u8, path, root) and std.fs.path.isSep(path[root.len])) {
        return path[root.len + 1 ..];
    }
    return path;
}

const Fx = struct {
    tmp: std.testing.TmpDir,
    root: [:0]u8,
    rt: editor.Runtime,
    ui: Ui = .{},

    fn init(fx: *Fx) !void {
        fx.tmp = std.testing.tmpDir(.{ .iterate = true });
        errdefer fx.tmp.cleanup();
        fx.root = try fx.tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
        errdefer std.testing.allocator.free(fx.root);
        fx.rt = try editor.Runtime.init(std.testing.allocator, std.testing.io, fx.root, "t", "");
        fx.ui = .{};
    }

    fn deinit(fx: *Fx) void {
        fx.ui.deinit(std.testing.allocator);
        fx.rt.deinit();
        std.testing.allocator.free(fx.root);
        fx.tmp.cleanup();
    }
};

test "the recent files are listed most recent first, as paths relative to the root, and Enter opens one and closes the list" {
    const gpa = std.testing.allocator;
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.tmp.dir.createDir(std.testing.io, "sub", .default_dir);
    try fx.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "a.txt", .data = "A\n" });
    try fx.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "sub/b.txt", .data = "B\n" });
    _ = try fx.rt.open("a.txt");
    _ = try fx.rt.open("sub/b.txt");

    try show(&fx.ui, gpa, &fx.rt, .files);
    try std.testing.expect(fx.ui.finder.open);
    try std.testing.expectEqualStrings("Recent files", fx.ui.finder.title);
    try std.testing.expectEqual(@as(usize, 2), fx.ui.finder.count());
    try std.testing.expectEqualStrings("sub/b.txt", fx.ui.finder.at(0).?.label);
    try std.testing.expectEqualStrings("a.txt", fx.ui.finder.at(1).?.label);
    try std.testing.expect(!Ui.keepsOpen(.recent_files)); // a choice

    _ = try fx.ui.modalKey(gpa, &fx.rt, .down);
    _ = try fx.ui.modalKey(gpa, &fx.rt, .enter);
    try std.testing.expect(!fx.ui.finder.open);
    try std.testing.expect(std.mem.endsWith(u8, fx.rt.currentPath().?, "/a.txt"));
}

test "typing narrows the recent files, and Esc closes the list without opening anything" {
    const gpa = std.testing.allocator;
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "alpha.txt", .data = "A\n" });
    try fx.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "beta.txt", .data = "B\n" });
    _ = try fx.rt.open("alpha.txt");
    _ = try fx.rt.open("beta.txt");
    try show(&fx.ui, gpa, &fx.rt, .files);
    _ = try fx.ui.modalKey(gpa, &fx.rt, .{ .text = "alp" });
    try std.testing.expectEqual(@as(usize, 1), fx.ui.finder.count());
    _ = try fx.ui.modalKey(gpa, &fx.rt, .enter);
    try std.testing.expect(std.mem.endsWith(u8, fx.rt.currentPath().?, "/alpha.txt")); // the narrowed row, not the first of all

    try show(&fx.ui, gpa, &fx.rt, .files);
    _ = try fx.ui.modalKey(gpa, &fx.rt, .escape);
    try std.testing.expect(!fx.ui.finder.open);
    try std.testing.expect(std.mem.endsWith(u8, fx.rt.currentPath().?, "/alpha.txt")); // unchanged (the testing allocator checks the paths are freed)
}

test "the recent directories start with the current root, shown as a dot, and Enter on another makes it the root" {
    const gpa = std.testing.allocator;
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.tmp.dir.createDir(std.testing.io, "sub", .default_dir);
    try fx.rt.run(.{ .file = .{ .set_root = "sub" } });
    try show(&fx.ui, gpa, &fx.rt, .dirs);
    try std.testing.expectEqualStrings("Recent directories", fx.ui.finder.title);
    try std.testing.expectEqual(@as(usize, 2), fx.ui.finder.count());
    try std.testing.expectEqualStrings(".", fx.ui.finder.at(0).?.label); // the current root
    try std.testing.expectEqualStrings(fx.root, fx.ui.finder.at(1).?.label); // the first root is not under the current one: absolute
    try std.testing.expect(!Ui.keepsOpen(.recent_dirs));
    _ = try fx.ui.modalKey(gpa, &fx.rt, .down);
    _ = try fx.ui.modalKey(gpa, &fx.rt, .enter);
    try std.testing.expect(!fx.ui.finder.open);
    try std.testing.expectEqualStrings(fx.root, fx.rt.root);
}

test "no recent files: a message and no list; a prompt that has the keys keeps them" {
    const gpa = std.testing.allocator;
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try show(&fx.ui, gpa, &fx.rt, .files);
    try std.testing.expect(!fx.ui.finder.open);
    try std.testing.expectEqualStrings("no recent files", fx.ui.message.items);

    try fx.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "a.txt", .data = "A\n" });
    _ = try fx.rt.open("a.txt");
    try fx.ui.prompt.show(gpa, .open_path, "");
    try show(&fx.ui, gpa, &fx.rt, .files);
    try std.testing.expect(!fx.ui.finder.open);
    try std.testing.expectEqualStrings("recent files: close the prompt first", fx.ui.message.items);
}
