//! The changed files (git), as a list to choose from: what `git status` said (`Runtime.changedFiles`), a row for each as `M a.zig`, Enter opens the file. Shared code of both
//! interfaces; the core gives the list, this makes the rows and does what a choice means. The list is what the runtime last looked at (it asks git now and then, off the key path).
const std = @import("std");
const editor = @import("editor");
const keymap = @import("root.zig");

const Ui = keymap.Ui;

/// The letter before a path: M modified, A added, D deleted, R renamed, ? untracked, U conflicted.
pub fn letter(status: editor.ChangeStatus) u8 {
    return switch (status) {
        .modified => 'M',
        .added => 'A',
        .deleted => 'D',
        .renamed => 'R',
        .untracked => '?',
        .conflicted => 'U',
    };
}

/// Shows the changed files in the fuzzy list (title `Changed files`, `Ui.finder_kind` `.changed_files`), sorted by path; the row's `value` is its index in `ui.finder_paths`
/// (the absolute paths, freed when the list closes). No changed files (or version control off, or no repository): no list, and the message `no changed files`. Dropped,
/// with `changed files: close the prompt first`, while a prompt or a picker has the keys.
pub fn show(ui: *Ui, gpa: std.mem.Allocator, rt: *editor.Runtime) !void {
    if (ui.prompt.open or ui.picker.open or ui.files.open) return ui.say(gpa, "changed files: close the prompt first", .{});
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const list = try rt.changedFiles(arena.allocator());
    if (list.len == 0) return ui.say(gpa, "no changed files", .{});

    ui.hideFinder(gpa);
    const paths = try gpa.alloc([]u8, list.len);
    var made: usize = 0;
    errdefer {
        for (paths[0..made]) |p| gpa.free(p);
        gpa.free(paths);
    }
    for (list, paths) |file, *slot| {
        slot.* = try std.fs.path.join(gpa, &.{ rt.root, file.path });
        made += 1;
    }
    ui.finder_paths = paths;
    errdefer ui.hideFinder(gpa);

    var items: std.ArrayList(keymap.FinderItem) = .empty;
    defer items.deinit(gpa);
    for (list, 0..) |file, i| {
        const label = try std.fmt.allocPrint(arena.allocator(), "{c}  {s}", .{ letter(file.status), file.path });
        try items.append(gpa, .{ .label = label, .value = i });
    }
    ui.finder_kind = .changed_files;
    try ui.finder.show(gpa, "Changed files", items.items);
}

/// What Enter on the row with this `index` does: the list closes, then the file is opened; a deleted file has nothing to open, and the message says so.
/// `deleted` says which rows are (the status of each row, by index, as it was when the list was made).
pub fn choose(ui: *Ui, gpa: std.mem.Allocator, rt: *editor.Runtime, index: usize) !void {
    if (index >= ui.finder_paths.len) return;
    const path = try gpa.dupe(u8, ui.finder_paths[index]);
    defer gpa.free(path);
    ui.hideFinder(gpa);
    if (std.Io.Dir.cwd().access(rt.io, path, .{})) |_| {
        _ = try rt.open(path);
    } else |_| {
        try ui.say(gpa, "{s} is gone (deleted)", .{std.fs.path.basename(path)});
    }
}
