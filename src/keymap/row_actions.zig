//! Actions on the selected row of a list: Tab on a row of the buffer list (`Alt+K b b`), the file browser (`f b`), quick open (`f f`), the recent files and directories and the
//! lists of places opens a small list of what can be done to it (`Close buffer`, `Copy path`, `Copy relative path`); Up and Down move in it, Enter does the action and goes back
//! to the list, Esc (or Left) goes back to the list without doing anything. The list underneath keeps its rows, its filter and its selected row the whole time. A list that
//! has no such actions (the palette, the code actions, the syntax picker) ignores Tab. Shared code: both interfaces get it through `Ui`.
//!
//! - `Copy path` puts the absolute path on the clipboard (the ordinary one and, where the host has one, the system's: as `Ui.copySystem` does) and says `copied path`.
//!   `Copy relative path` puts the path relative to the root (`relativePath`; an absolute path when the file is not under the root) and says `copied relative path`. A row with no
//!   path (a buffer that has no file, the `..` row of the file browser) has neither action.
//! - `Close buffer` (the buffer list only; first in its menu) runs `Command.buffer.close_id` and shows the list again as it is now (the closed buffer gone, the same row selected
//!   or the last one when it was the last). A buffer with unsaved changes is not closed: the message is `<name> has unsaved changes: not closed`.
//! - Which path a row means: the buffer's file; the file picker's entry in its directory; quick open's and the recent files' paths (absolute: `Ui.finder_paths`; the recent
//!   directories' too); a place's file (`Ui.finder_hits`, relative to the root unless absolute).
//! - A configuration row of the launch picker (`Alt+K d s`) has `Start` (the same as Enter on it), `Copy program path` (the program as written, saying `copied program path`)
//!   and `Open launch.zon` (opens `.fugon/launch.zon` under the root; the picker closes). The built-in and create rows have no menu.
const std = @import("std");
const editor = @import("editor");
const keymap = @import("root.zig");

const Ui = keymap.Ui;

pub const Action = enum { close_buffer, copy_path, copy_relative_path, check_health, copy_server_command, copy_install_hint, start_config, copy_program, open_launch_file };

pub fn label(a: Action) []const u8 {
    return switch (a) {
        .close_buffer => "Close buffer",
        .copy_path => "Copy path",
        .copy_relative_path => "Copy relative path",
        .check_health => "Check health",
        .copy_server_command => "Copy server command",
        .copy_install_hint => "Copy install hint",
        .start_config => "Start",
        .copy_program => "Copy program path",
        .open_launch_file => "Open launch.zon",
    };
}

/// `abs` relative to `root` (without a leading separator) when it is under it, else `abs` itself. A path equal to the root is `.`. Borrowed from `abs`.
pub fn relativePath(root: []const u8, abs: []const u8) []const u8 {
    if (std.mem.eql(u8, abs, root)) return ".";
    if (abs.len > root.len and std.mem.startsWith(u8, abs, root) and std.fs.path.isSep(abs[root.len])) return abs[root.len + 1 ..];
    return abs;
}

/// The menu: what it is for and what it offers. Owned strings.
pub const Menu = struct {
    open: bool = false,
    selected: usize = 0,
    actions: [3]Action = undefined,
    len: usize = 0,
    /// The absolute path the copy actions copy ("" when the row has none).
    path: []u8 = &.{},
    /// The buffer `close_buffer` closes.
    buffer: ?editor.BufferId = null,
    /// The language of the list of languages the actions are about (an index into the Ui's kept copy).
    language: ?usize = null,
    /// The launch entry the actions are about (an index into the Ui's kept launch list).
    launch: ?usize = null,
    /// What the header shows: the row's name.
    title: []u8 = &.{},

    pub fn hide(m: *Menu, gpa: std.mem.Allocator) void {
        gpa.free(m.path);
        gpa.free(m.title);
        m.* = .{};
    }
};

/// Tab in a list: opens the menu for the selected row of the list that has the keys (the file browser, the fuzzy list, the buffer list: in the order `Ui.overlay` picks).
/// False, and nothing changes, when that list has no actions or has no selected row. The menu starts on its first action.
pub fn open(ui: *Ui, gpa: std.mem.Allocator, rt: *editor.Runtime) !bool {
    ui.row_menu.hide(gpa); // nothing takes a menu that is already open, but its strings must not be lost if it happens
    var m: Menu = .{};
    errdefer m.hide(gpa);

    if (ui.files.open) {
        if (ui.files.selected >= ui.files.shown.items.len) return false;
        const item = ui.files.shown.items[ui.files.selected];
        if (item.is_parent) return false; // `..` goes up: there is nothing to act on
        m.title = try gpa.dupe(u8, item.name);
        m.path = try std.fs.path.join(gpa, &.{ ui.files.dir, item.name });
        m.actions[0] = .copy_path;
        m.actions[1] = .copy_relative_path;
        m.len = 2;
    } else if (ui.finder.open) {
        const item = ui.finder.chosen() orelse return false;
        switch (ui.finder_kind) {
            // a choice of actions or a style: no row to act on
            .palette, .syntax_style, .code_actions, .language_report, .themes, .marks => return false,
            .launch => {
                if (item.value >= ui.launch_items.entries.len) return false; // the built-in and create rows have no menu
                m.title = try gpa.dupe(u8, ui.launch_items.entries[item.value].name);
                m.launch = item.value;
                m.actions[0] = .start_config;
                m.actions[1] = .copy_program;
                m.actions[2] = .open_launch_file;
                m.len = 3;
            },
            .languages => {
                if (item.value >= ui.language_items.len) return false;
                const h = ui.language_items[item.value];
                m.title = try gpa.dupe(u8, h.title);
                m.language = item.value;
                m.actions[0] = .check_health;
                m.len = 1;
                if (h.command.len > 0) {
                    m.actions[m.len] = .copy_server_command;
                    m.len += 1;
                }
                if (h.hint.len > 0) {
                    m.actions[m.len] = .copy_install_hint;
                    m.len += 1;
                }
            },
            .quick_open, .recent_files, .recent_dirs, .changed_files => {
                if (item.value >= ui.finder_paths.len) return false;
                m.title = try gpa.dupe(u8, item.label);
                m.path = try absolute(gpa, rt.root, ui.finder_paths[item.value]);
                m.actions[0] = .copy_path;
                m.actions[1] = .copy_relative_path;
                m.len = 2;
            },
            .project_hits => {
                if (item.value >= ui.finder_hits.len) return false;
                m.title = try gpa.dupe(u8, item.label);
                m.path = try absolute(gpa, rt.root, ui.finder_hits[item.value].path);
                m.actions[0] = .copy_path;
                m.actions[1] = .copy_relative_path;
                m.len = 2;
            },
        }
    } else if (ui.picker.open) {
        if (ui.picker.selected >= ui.picker.items.len) return false;
        const item = ui.picker.items[ui.picker.selected];
        m.title = try gpa.dupe(u8, item.name);
        m.buffer = item.id;
        m.actions[0] = .close_buffer;
        m.len = 1;
        if (item.path) |path| {
            m.path = try gpa.dupe(u8, path);
            m.actions[m.len] = .copy_path;
            m.len += 1;
            m.actions[m.len] = .copy_relative_path;
            m.len += 1;
        }
    } else return false;

    m.open = true;
    m.selected = 0;
    ui.row_menu = m;
    return true;
}

/// A key while the menu is open: Up and Down move (wrapping), Enter does the selected action and goes back to the list, Esc and Left go back without doing anything; any other key
/// is not the menu's and is ignored (typing does not reach the list underneath while the menu is open).
pub fn key(ui: *Ui, gpa: std.mem.Allocator, rt: *editor.Runtime, nav: Ui.Nav) !void {
    const m = &ui.row_menu;
    switch (nav) {
        .up => if (m.len > 0) {
            m.selected = if (m.selected == 0) m.len - 1 else m.selected - 1;
        },
        .down => if (m.len > 0) {
            m.selected = if (m.selected + 1 >= m.len) 0 else m.selected + 1;
        },
        .escape, .left => m.hide(gpa),
        .enter => {
            defer m.hide(gpa);
            if (m.selected >= m.len) return;
            switch (m.actions[m.selected]) {
                .close_buffer => if (m.buffer) |id| try closeBuffer(ui, gpa, rt, id, m.title),
                .copy_path => try copy(ui, gpa, rt, m.path, false),
                .copy_relative_path => try copy(ui, gpa, rt, m.path, true),
                .check_health => if (m.language) |index| try ui.showLanguageReport(gpa, index),
                .copy_server_command => if (m.language) |index| {
                    if (index >= ui.language_items.len) return;
                    const command = try keymap.languages.commandLine(gpa, ui.language_items[index]);
                    defer gpa.free(command);
                    try copyText(ui, gpa, command, "copied server command");
                },
                .copy_install_hint => if (m.language) |index| {
                    if (index >= ui.language_items.len) return;
                    try copyText(ui, gpa, ui.language_items[index].hint, "copied install hint");
                },
                .start_config => if (m.launch) |index| {
                    if (index >= ui.launch_items.entries.len) return;
                    const file_index = ui.launch_items.entries[index].index;
                    ui.hideFinder(gpa); // first: the command may open a prompt or a list of its own
                    try rt.run(.{ .debug_start_with = file_index });
                },
                .copy_program => if (m.launch) |index| {
                    if (index >= ui.launch_items.entries.len) return;
                    try copyText(ui, gpa, ui.launch_items.entries[index].program, "copied program path");
                },
                .open_launch_file => {
                    ui.hideFinder(gpa);
                    _ = try rt.open(".fugon/launch.zon");
                },
            }
        },
        else => {},
    }
}

/// Puts `text` on the clipboard (the ordinary one, and the system's where the host has one, as `Ui.copySystem` does) and says `message`.
fn copyText(ui: *Ui, gpa: std.mem.Allocator, text: []const u8, message: []const u8) !void {
    _ = ui.clipboard.set(text);
    if (ui.clipboard.hasSystem()) _ = ui.clipboard.setSystem(text);
    try ui.say(gpa, "{s}", .{message});
}

/// Puts `path` on the clipboard (the ordinary one, and the system's where the host has one, as `Ui.copySystem` does) and says what was copied.
fn copy(ui: *Ui, gpa: std.mem.Allocator, rt: *editor.Runtime, path: []const u8, relative: bool) !void {
    const text = if (relative) relativePath(rt.root, path) else path;
    _ = ui.clipboard.set(text);
    if (ui.clipboard.hasSystem()) _ = ui.clipboard.setSystem(text);
    if (relative) return ui.say(gpa, "copied relative path", .{});
    try ui.say(gpa, "copied path", .{});
}

/// `Close buffer`: closes the buffer `id` unless it has unsaved changes (then the message says so and it stays), and shows the buffer list again from the
/// runtime's buffers with the same row selected or, when it was the last, the one before.
fn closeBuffer(ui: *Ui, gpa: std.mem.Allocator, rt: *editor.Runtime, id: editor.BufferId, name: []const u8) !void {
    const infos = try rt.buffers(gpa);
    defer gpa.free(infos);
    for (infos) |info| {
        if (info.id != id) continue;
        if (info.dirty) return ui.say(gpa, "{s} has unsaved changes: not closed", .{name});
        break;
    }
    const selected = ui.picker.selected;
    try rt.run(.{ .buffer = .{ .close_id = id } });
    ui.picker.show(gpa, try rt.buffers(gpa));
    ui.picker.selected = @min(selected, ui.picker.items.len -| 1);
}

/// `path` made absolute against the runtime's root when it is relative (quick open's files are relative to it; a place's path may be either).
fn absolute(gpa: std.mem.Allocator, root: []const u8, path: []const u8) ![]u8 {
    if (std.fs.path.isAbsolute(path)) return gpa.dupe(u8, path);
    return std.fs.path.join(gpa, &.{ root, path });
}

/// The menu as a list at the bottom of the screen: the header ` {title}   Up/Down, Enter, Esc` and one row per action (` {label}`), the selected row selected.
pub fn overlay(frame: std.mem.Allocator, m: *const Menu) !keymap.overlay.Overlay {
    const rows = try frame.alloc(keymap.overlay.Row, m.len);
    for (m.actions[0..m.len], rows) |action, *row| {
        row.* = .{ .text = try std.fmt.allocPrint(frame, " {s}", .{label(action)}) };
    }
    return .{
        .header = try std.fmt.allocPrint(frame, " {s}   Up/Down, Enter, Esc", .{m.title}),
        .rows = rows,
        .selected = m.selected,
    };
}

test "relativePath: under the root it is the rest, else the path itself, the root is a dot" {
    try std.testing.expectEqualStrings("a/b.txt", relativePath("/r", "/r/a/b.txt"));
    try std.testing.expectEqualStrings("/other/b.txt", relativePath("/r", "/other/b.txt"));
    try std.testing.expectEqualStrings("/rr/b.txt", relativePath("/r", "/rr/b.txt")); // a longer name that starts the same is not under it
    try std.testing.expectEqualStrings(".", relativePath("/r", "/r"));
}

const Fx = struct {
    tmp: std.testing.TmpDir,
    root: [:0]u8,
    rt: editor.Runtime,
    ui: Ui = .{},
    mem: keymap.MemoryClipboard,

    fn init(fx: *Fx) !void {
        const gpa = std.testing.allocator;
        fx.tmp = std.testing.tmpDir(.{ .iterate = true });
        errdefer fx.tmp.cleanup();
        fx.root = try fx.tmp.dir.realPathFileAlloc(std.testing.io, ".", gpa);
        errdefer gpa.free(fx.root);
        try fx.tmp.dir.createDir(std.testing.io, "sub", .default_dir);
        try fx.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "a.txt", .data = "A\n" });
        try fx.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "sub/b.txt", .data = "B\n" });
        fx.rt = try editor.Runtime.init(gpa, std.testing.io, fx.root, "scratch", "");
        errdefer fx.rt.deinit();
        fx.mem = keymap.MemoryClipboard.init(gpa);
        fx.ui = .{};
        fx.ui.clipboard = fx.mem.clipboard();
    }

    fn deinit(fx: *Fx) void {
        fx.ui.deinit(std.testing.allocator);
        fx.mem.deinit();
        fx.rt.deinit();
        std.testing.allocator.free(fx.root);
        fx.tmp.cleanup();
    }

    fn key(fx: *Fx, nav: Ui.Nav) !void {
        _ = try fx.ui.modalKey(std.testing.allocator, &fx.rt, nav);
    }

    /// What is on the clipboard now ("" when nothing).
    fn clip(fx: *Fx) []const u8 {
        return fx.mem.text.items;
    }
};

test "Tab on a row of the buffer list opens its menu: close first, then the copies; a copy goes to the clipboard and back to the list" {
    const gpa = std.testing.allocator;
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    _ = try fx.rt.open("a.txt");
    _ = try fx.rt.open("sub/b.txt");
    fx.ui.picker.show(gpa, try fx.rt.buffers(gpa)); // b.txt current, a.txt selected (the previous one)

    try fx.key(.tab);
    try std.testing.expect(fx.ui.row_menu.open);
    try std.testing.expectEqual(@as(usize, 3), fx.ui.row_menu.len);
    try std.testing.expectEqual(Action.close_buffer, fx.ui.row_menu.actions[0]);
    try std.testing.expectEqual(Action.copy_path, fx.ui.row_menu.actions[1]);
    try std.testing.expectEqual(Action.copy_relative_path, fx.ui.row_menu.actions[2]);

    try fx.key(.down); // Copy path
    try fx.key(.enter);
    try std.testing.expect(!fx.ui.row_menu.open); // back to the list
    try std.testing.expect(fx.ui.picker.open); // which is still open, on the same row
    try std.testing.expectEqual(@as(usize, 1), fx.ui.picker.selected);
    const want = try std.fs.path.join(gpa, &.{ fx.root, "a.txt" });
    defer gpa.free(want);
    try std.testing.expectEqualStrings(want, fx.clip());
    try std.testing.expectEqualStrings("copied path", fx.ui.message.items);

    try fx.key(.tab);
    try fx.key(.down);
    try fx.key(.down); // Copy relative path
    try fx.key(.enter);
    try std.testing.expectEqualStrings("a.txt", fx.clip());
    try std.testing.expectEqualStrings("copied relative path", fx.ui.message.items);
}

test "Esc in the menu goes back to the list without doing anything, and the next Esc closes the list" {
    const gpa = std.testing.allocator;
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    _ = try fx.rt.open("a.txt");
    _ = try fx.rt.open("sub/b.txt");
    fx.ui.picker.show(gpa, try fx.rt.buffers(gpa));
    try fx.key(.tab);
    try fx.key(.{ .text = "x" }); // typing does not reach anything while the menu is open
    try fx.key(.escape);
    try std.testing.expect(!fx.ui.row_menu.open);
    try std.testing.expect(fx.ui.picker.open);
    try std.testing.expectEqualStrings("", fx.clip());
    try fx.key(.tab);
    try fx.key(.left); // Left goes back as well
    try std.testing.expect(!fx.ui.row_menu.open);
    try std.testing.expect(fx.ui.picker.open);
    try fx.key(.escape);
    try std.testing.expect(!fx.ui.picker.open);
}

test "Close buffer closes the selected buffer and shows the list again without it; a buffer with unsaved changes is not closed" {
    const gpa = std.testing.allocator;
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    _ = try fx.rt.open("a.txt");
    _ = try fx.rt.open("sub/b.txt");
    try fx.rt.run(.{ .insert = "dirty" }); // b.txt, the current one, has unsaved changes
    fx.ui.picker.show(gpa, try fx.rt.buffers(gpa));
    const before = fx.ui.picker.items.len;

    try fx.key(.tab); // a.txt is selected: it is clean
    try fx.key(.enter); // Close buffer
    try std.testing.expect(!fx.ui.row_menu.open);
    try std.testing.expect(fx.ui.picker.open);
    try std.testing.expectEqual(before - 1, fx.ui.picker.items.len);
    for (fx.ui.picker.items) |item| try std.testing.expect(!std.mem.eql(u8, item.name, "a.txt"));

    // now the dirty one
    fx.ui.picker.selected = 0;
    for (fx.ui.picker.items, 0..) |item, i| if (std.mem.eql(u8, item.name, "sub/b.txt")) {
        fx.ui.picker.selected = i;
    };
    try fx.key(.tab);
    try fx.key(.enter);
    try std.testing.expectEqualStrings("sub/b.txt has unsaved changes: not closed", fx.ui.message.items);
    var found = false;
    for (fx.ui.picker.items) |item| if (std.mem.eql(u8, item.name, "sub/b.txt")) {
        found = true;
    };
    try std.testing.expect(found);
}

test "a buffer with no file has only Close; the file browser's rows have the copies; the parent row has no menu" {
    const gpa = std.testing.allocator;
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    fx.ui.picker.show(gpa, try fx.rt.buffers(gpa)); // only `scratch`
    try fx.key(.tab);
    try std.testing.expectEqual(@as(usize, 1), fx.ui.row_menu.len);
    try std.testing.expectEqual(Action.close_buffer, fx.ui.row_menu.actions[0]);
    try fx.key(.escape);
    try fx.key(.escape);

    try fx.ui.openFilePicker(gpa, &fx.rt); // the root: `..`, then `sub/`, then `a.txt`
    try std.testing.expect(fx.ui.files.open);
    try fx.key(.tab); // on `..`
    try std.testing.expect(!fx.ui.row_menu.open);
    try fx.key(.down);
    try fx.key(.down); // a.txt
    try fx.key(.tab);
    try std.testing.expect(fx.ui.row_menu.open);
    try std.testing.expectEqual(@as(usize, 2), fx.ui.row_menu.len);
    try std.testing.expectEqual(Action.copy_path, fx.ui.row_menu.actions[0]);
    try fx.key(.enter);
    const want = try std.fs.path.join(gpa, &.{ fx.root, "a.txt" });
    defer gpa.free(want);
    try std.testing.expectEqualStrings(want, fx.clip());
    try std.testing.expect(fx.ui.files.open); // the file browser stays where it was
}

test "quick open, the recent files and the lists of places have the copies; the palette has no menu" {
    const gpa = std.testing.allocator;
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    _ = try fx.rt.open("sub/b.txt");

    try fx.ui.openQuickOpen(gpa, &fx.rt);
    try fx.key(.{ .text = "b.txt" });
    try fx.key(.tab);
    try std.testing.expect(fx.ui.row_menu.open);
    try fx.key(.down); // Copy relative path
    try fx.key(.enter);
    try std.testing.expectEqualStrings("sub/b.txt", fx.clip());
    try std.testing.expect(fx.ui.finder.open); // quick open stays, with its filter
    try std.testing.expectEqualStrings("b.txt", fx.ui.finder.query.items);
    try fx.key(.escape);

    try fx.ui.runBinding(gpa, &fx.rt, .{ .shell = .recent_files });
    try fx.key(.tab);
    try fx.key(.enter); // Copy path
    const abs = try std.fs.path.join(gpa, &.{ fx.root, "sub", "b.txt" });
    defer gpa.free(abs);
    try std.testing.expectEqualStrings(abs, fx.clip());
    try fx.key(.escape);

    const items = try gpa.alloc(editor.SearchHit, 1);
    items[0] = .{ .path = try gpa.dupe(u8, "sub/b.txt"), .line = 0, .col = 0, .text = try gpa.dupe(u8, "B") };
    try fx.ui.showHits(gpa, .{ .items = items, .truncated = false }, "Search");
    try fx.key(.tab);
    try fx.key(.enter); // Copy path: the hit's path is relative to the root, the copy is absolute
    try std.testing.expectEqualStrings(abs, fx.clip());
    try std.testing.expect(fx.ui.finder.open);
    try fx.key(.escape);

    try fx.ui.runBinding(gpa, &fx.rt, .{ .shell = .palette });
    try fx.key(.tab);
    try std.testing.expect(!fx.ui.row_menu.open); // the palette has no row actions
    try std.testing.expect(fx.ui.finder.open);
}

test "the menu is drawn as a list: the row's name in the header and one row per action, the selected one marked" {
    const gpa = std.testing.allocator;
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    _ = try fx.rt.open("a.txt");
    _ = try fx.rt.open("sub/b.txt");
    fx.ui.picker.show(gpa, try fx.rt.buffers(gpa));
    try fx.key(.tab);
    try fx.key(.down);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const ov = (try fx.ui.overlay(arena.allocator(), &fx.rt)).?;
    try std.testing.expect(std.mem.indexOf(u8, ov.header, "a.txt") != null);
    try std.testing.expectEqual(@as(usize, 3), ov.rows.len);
    try std.testing.expect(std.mem.indexOf(u8, ov.rows[0].text, "Close buffer") != null);
    try std.testing.expect(std.mem.indexOf(u8, ov.rows[2].text, "Copy relative path") != null);
    try std.testing.expectEqual(@as(?usize, 1), ov.selected);
}

fn heapLanguage(gpa: std.mem.Allocator, title: []const u8, command: []const []const u8, hint: []const u8, state: editor.ServerState, found: ?bool) !editor.LanguageHealth {
    const argv = try gpa.alloc([]const u8, command.len);
    for (command, argv) |c, *a| a.* = try gpa.dupe(u8, c);
    return .{
        .title = try gpa.dupe(u8, title),
        .variable = try gpa.dupe(u8, "FUGON_LSP_X"),
        .command = argv,
        .state = state,
        .found = found,
        .hint = try gpa.dupe(u8, hint),
        .features = .{ .completion = true },
    };
}

fn freeHeapLanguage(gpa: std.mem.Allocator, h: editor.LanguageHealth) void {
    gpa.free(h.title);
    gpa.free(h.variable);
    for (h.command) |c| gpa.free(c);
    gpa.free(h.command);
    gpa.free(h.hint);
}

test "the languages list: a row per language, Enter shows the health check, Esc goes back; the menu copies the server command and the install hint" {
    const gpa = std.testing.allocator;
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    // the data is the caller's and goes away as soon as the list is shown: the Ui keeps its own copy
    var items = [_]editor.LanguageHealth{
        try heapLanguage(gpa, "Python", &.{ "pyright-langserver", "--stdio" }, "pip install pyright", .running, true),
        try heapLanguage(gpa, "SQL", &.{}, "", .none, null),
        try heapLanguage(gpa, "Rust", &.{"rust-analyzer"}, "rustup component add rust-analyzer", .not_started, false),
    };
    items[0].open_buffers = 2;
    const tools: editor.ToolHealth = .{ .debugger_enabled = false, .git_enabled = false };
    try fx.ui.showLanguagesFrom(gpa, &items, tools);
    var rows: [3][]const u8 = undefined;
    for (items, &rows) |h, *r| r.* = try keymap.languages.rowText(gpa, h);
    defer for (rows) |r| gpa.free(r);
    const python_lines = try keymap.languages.report(gpa, items[0], tools);
    defer {
        for (python_lines) |l| gpa.free(l.text);
        gpa.free(python_lines);
    }
    for (items) |h| freeHeapLanguage(gpa, h);

    try std.testing.expect(fx.ui.finder.open);
    try std.testing.expectEqual(Ui.FinderKind.languages, fx.ui.finder_kind);
    try std.testing.expectEqualStrings("Languages", fx.ui.finder.title);
    try std.testing.expectEqual(@as(usize, 3), fx.ui.finder.items.items.len);
    for (rows, 0..) |r, i| {
        try std.testing.expectEqualStrings(r, fx.ui.finder.items.items[i].label);
        try std.testing.expectEqual(i, fx.ui.finder.items.items[i].value);
    }

    // Tab on Python: check, the command, the hint
    try fx.key(.tab);
    try std.testing.expect(fx.ui.row_menu.open);
    try std.testing.expectEqual(@as(usize, 3), fx.ui.row_menu.len);
    try std.testing.expectEqual(Action.check_health, fx.ui.row_menu.actions[0]);
    try std.testing.expectEqual(Action.copy_server_command, fx.ui.row_menu.actions[1]);
    try std.testing.expectEqual(Action.copy_install_hint, fx.ui.row_menu.actions[2]);
    try fx.key(.down);
    try fx.key(.enter);
    try std.testing.expectEqualStrings("pyright-langserver --stdio", fx.clip());
    try std.testing.expectEqualStrings("copied server command", fx.ui.message.items);
    try std.testing.expect(!fx.ui.row_menu.open);
    try std.testing.expect(fx.ui.finder.open and fx.ui.finder_kind == .languages); // the list stays, on the same row
    try fx.key(.tab);
    try fx.key(.down);
    try fx.key(.down);
    try fx.key(.enter);
    try std.testing.expectEqualStrings("pip install pyright", fx.clip());
    try std.testing.expectEqualStrings("copied install hint", fx.ui.message.items);

    // Enter on the row (no menu): the report of that language, as a list
    try fx.key(.enter);
    try std.testing.expect(fx.ui.finder.open);
    try std.testing.expectEqual(Ui.FinderKind.language_report, fx.ui.finder_kind);
    try std.testing.expectEqualStrings("Python: health", fx.ui.finder.title);
    try std.testing.expectEqual(python_lines.len, fx.ui.finder.items.items.len);
    for (python_lines, fx.ui.finder.items.items) |l, item| {
        try std.testing.expectEqualStrings(l.text, item.label);
        try std.testing.expectEqualStrings(@tagName(l.tone), item.detail);
    }
    try fx.key(.tab); // a report has no menu
    try std.testing.expect(!fx.ui.row_menu.open);

    // Esc: back to the languages list, on the same row; Down moves to SQL, which has no command and no hint: only the check
    try fx.key(.escape);
    try std.testing.expect(fx.ui.finder.open);
    try std.testing.expectEqual(Ui.FinderKind.languages, fx.ui.finder_kind);
    try std.testing.expectEqual(@as(usize, 3), fx.ui.finder.items.items.len);
    try fx.key(.down);
    try fx.key(.tab);
    try std.testing.expectEqual(@as(usize, 1), fx.ui.row_menu.len);
    try std.testing.expectEqual(Action.check_health, fx.ui.row_menu.actions[0]);
    try fx.key(.enter); // Check health from the menu: the same report list
    try std.testing.expectEqual(Ui.FinderKind.language_report, fx.ui.finder_kind);
    try std.testing.expectEqualStrings("SQL: health", fx.ui.finder.title);

    // Esc, Esc: the report, then the list, close
    try fx.key(.escape);
    try std.testing.expectEqual(Ui.FinderKind.languages, fx.ui.finder_kind);
    try fx.key(.escape);
    try std.testing.expect(!fx.ui.finder.open);
}

test "the languages list: Rust, not installed, offers all three; the list can be shown again, replacing the first" {
    const gpa = std.testing.allocator;
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const rust = try heapLanguage(gpa, "Rust", &.{"rust-analyzer"}, "rustup component add rust-analyzer", .not_started, false);
    defer freeHeapLanguage(gpa, rust);
    try fx.ui.showLanguagesFrom(gpa, &.{rust}, .{});
    try fx.ui.showLanguagesFrom(gpa, &.{rust}, .{}); // again: the first copy is freed (the testing allocator says if not)
    try std.testing.expectEqual(@as(usize, 1), fx.ui.finder.items.items.len);
    try fx.key(.tab);
    try std.testing.expectEqual(@as(usize, 3), fx.ui.row_menu.len);
    try fx.key(.down);
    try fx.key(.down);
    try fx.key(.enter);
    try std.testing.expectEqualStrings("rustup component add rust-analyzer", fx.clip());
}

test "the languages list keeps its own copy of what the server said and where it runs from, and shows it in the report" {
    const gpa = std.testing.allocator;
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    var py = try heapLanguage(gpa, "Python", &.{ "pyright-langserver", "--stdio" }, "npm i -g pyright", .failed, true);
    py.said = try gpa.dupe(u8, "ModuleNotFoundError: No module named 'pyright'");
    py.path = try gpa.dupe(u8, "/home/me/.local/bin/pyright-langserver");
    py.also_on_path = 1;
    try fx.ui.showLanguagesFrom(gpa, &.{py}, .{});
    gpa.free(py.said);
    gpa.free(py.path);
    freeHeapLanguage(gpa, py);
    try fx.key(.enter);
    var said = false;
    var behind = false;
    for (fx.ui.finder.items.items) |item| {
        if (std.mem.eql(u8, item.label, "server said: ModuleNotFoundError: No module named 'pyright'")) said = true;
        if (std.mem.eql(u8, item.label, "1 more on PATH behind it (which -a pyright-langserver)")) behind = true;
    }
    try std.testing.expect(said and behind);
}

// ---------------------------------------------------------------- the launch picker (`Alt+K d s`)

fn heapEntry(gpa: std.mem.Allocator, index: usize, name: []const u8, language: []const u8, program: []const u8) !editor.LaunchEntry {
    return .{ .index = index, .name = try gpa.dupe(u8, name), .language = try gpa.dupe(u8, language), .program = try gpa.dupe(u8, program) };
}

fn heapLaunchList(gpa: std.mem.Allocator, entries: []const editor.LaunchEntry, present: bool, can_default: bool) !editor.LaunchList {
    const owned = try gpa.alloc(editor.LaunchEntry, entries.len);
    for (entries, owned) |e, *o| o.* = try heapEntry(gpa, e.index, e.name, e.language, e.program);
    return .{
        .present = present,
        .entries = owned,
        .language = try gpa.dupe(u8, "zig"),
        .language_title = try gpa.dupe(u8, "Zig"),
        .can_default = can_default,
    };
}

fn adapterMessage(fx: *Fx, snap: *editor.Snapshot) ![]const u8 {
    snap.version = 0;
    _ = try fx.rt.snapshot(snap, 8, 0);
    return snap.debug_message;
}

fn writeLaunch(fx: *Fx, text: []const u8) !void {
    try fx.tmp.dir.createDirPath(std.testing.io, ".fugon");
    try fx.tmp.dir.writeFile(std.testing.io, .{ .sub_path = ".fugon/launch.zon", .data = text });
}

const two_adapters =
    \\.{
    \\    .configurations = .{
    \\        .{ .name = "first", .program = "${workspaceFolder}/one", .adapter = .{"/no/such/a1"} },
    \\        .{ .name = "second", .language = "zig", .program = "${workspaceFolder}/two", .adapter = .{"/no/such/a2"} },
    \\    },
    \\}
;

test "the launch picker: a row per configuration, the default and the last used marked, the last used selected, the built-in default last" {
    const gpa = std.testing.allocator;
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const entries = [_]editor.LaunchEntry{
        .{ .index = 0, .name = "py", .language = "python", .program = "${file}" },
        .{ .index = 1, .name = "main", .language = "zig", .program = "${workspaceFolder}/prog" },
        .{ .index = 2, .name = "any", .language = "", .program = "/bin/true" },
    };
    var list = try heapLaunchList(gpa, &entries, true, true);
    list.default_entry = 1;
    list.last_entry = 2;
    try fx.ui.showLaunchPickerFrom(gpa, &list);
    list.deinit(gpa); // the Ui keeps its own copy

    try std.testing.expect(fx.ui.finder.open);
    try std.testing.expectEqual(Ui.FinderKind.launch, fx.ui.finder_kind);
    try std.testing.expectEqualStrings("Launch", fx.ui.finder.title);
    const items = fx.ui.finder.items.items;
    try std.testing.expectEqual(@as(usize, 4), items.len);
    try std.testing.expectEqualStrings("py  python  ${file}", items[0].label);
    try std.testing.expectEqualStrings("main  zig  ${workspaceFolder}/prog", items[1].label);
    try std.testing.expectEqualStrings("default", items[1].detail);
    try std.testing.expectEqualStrings("any  any  /bin/true", items[2].label);
    try std.testing.expectEqualStrings("last used", items[2].detail);
    try std.testing.expectEqualStrings("Run the built-in default for Zig", items[3].label);
    try std.testing.expectEqual(@as(usize, 2), fx.ui.finder.selected); // the last used
}

test "the launch picker with no file offers to run the language's default or to create a file; with nothing to offer it says so" {
    const gpa = std.testing.allocator;
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    var list = try heapLaunchList(gpa, &.{}, false, true);
    try fx.ui.showLaunchPickerFrom(gpa, &list);
    list.deinit(gpa);
    const items = fx.ui.finder.items.items;
    try std.testing.expectEqual(@as(usize, 2), items.len);
    try std.testing.expectEqualStrings("Run the built-in default for Zig", items[0].label);
    try std.testing.expectEqualStrings("Create .fugon/launch.zon for Zig", items[1].label);
    try std.testing.expectEqual(@as(usize, 0), fx.ui.finder.selected);

    try fx.key(.escape);
    try std.testing.expect(!fx.ui.finder.open);
    var none = try heapLaunchList(gpa, &.{}, false, false);
    gpa.free(none.language_title);
    none.language_title = try gpa.dupe(u8, "Python");
    try fx.ui.showLaunchPickerFrom(gpa, &none);
    none.deinit(gpa);
    try std.testing.expect(!fx.ui.finder.open);
    try std.testing.expectEqualStrings("no .fugon/launch.zon, and no default launch configuration for Python", fx.ui.message.items);
}

test "Enter on a configuration starts that one (the file's index, not the row's) and closes the picker" {
    const gpa = std.testing.allocator;
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    fx.rt.dap.enabled = true;
    try fx.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "a.zig", .data = "x\n" });
    _ = try fx.rt.open("a.zig");
    try writeLaunch(&fx, two_adapters);
    var snap = editor.Snapshot.init(gpa);
    defer snap.deinit();

    try fx.ui.showLaunchPicker(gpa, &fx.rt); // the zig one first: "second", file index 1
    try std.testing.expectEqualStrings("second  zig  ${workspaceFolder}/two", fx.ui.finder.items.items[0].label);
    try fx.key(.enter);
    try std.testing.expect(!fx.ui.finder.open);
    try std.testing.expect(std.mem.indexOf(u8, try adapterMessage(&fx, &snap), "/no/such/a2") != null);

    try fx.ui.showLaunchPicker(gpa, &fx.rt);
    try std.testing.expectEqual(@as(usize, 0), fx.ui.finder.selected + 0 * 1); // the last used is "second": the first row
    try fx.key(.down);
    try fx.key(.enter);
    try std.testing.expect(std.mem.indexOf(u8, try adapterMessage(&fx, &snap), "/no/such/a1") != null);
}

test "the built-in row runs the default from memory; the create row writes the file and opens the picker again with its row" {
    const gpa = std.testing.allocator;
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    fx.rt.dap.enabled = true;
    fx.rt.dap.command_from_env = true; // stands in for FUGON_DAP: the adapter that is tried is this one, not a real lldb-dap
    fx.rt.dap.command = &.{"/no/such/adapter"};
    try fx.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "a.zig", .data = "x\n" });
    _ = try fx.rt.open("a.zig");
    var snap = editor.Snapshot.init(gpa);
    defer snap.deinit();

    try fx.ui.showLaunchPicker(gpa, &fx.rt);
    try std.testing.expectEqual(@as(usize, 2), fx.ui.finder.items.items.len);
    try fx.key(.enter); // the built-in default
    try std.testing.expect(!fx.ui.finder.open);
    try std.testing.expect(std.mem.indexOf(u8, try adapterMessage(&fx, &snap), "/no/such/adapter") != null);
    fx.tmp.dir.access(std.testing.io, ".fugon/launch.zon", .{}) catch {}; // nothing is written for it
    try std.testing.expectError(error.FileNotFound, fx.tmp.dir.access(std.testing.io, ".fugon/launch.zon", .{}));

    try fx.ui.showLaunchPicker(gpa, &fx.rt);
    try fx.key(.down);
    try fx.key(.enter); // create
    try fx.tmp.dir.access(std.testing.io, ".fugon/launch.zon", .{}); // the file is there
    try std.testing.expect(fx.ui.finder.open); // the picker again, from the runtime's new list
    try std.testing.expectEqual(Ui.FinderKind.launch, fx.ui.finder_kind);
    try std.testing.expect(std.mem.startsWith(u8, fx.ui.finder.items.items[0].label, "Zig (default)  zig  ${workspaceFolder}/zig-out/bin/"));
    try std.testing.expectEqual(@as(usize, 2), fx.ui.finder.items.items.len); // the entry, and the built-in default (the file is there now: no create row)
}

test "Tab on a configuration: Start, Copy program path and Open launch.zon; the built-in and create rows have no menu" {
    const gpa = std.testing.allocator;
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    fx.rt.dap.enabled = true;
    try fx.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "a.zig", .data = "x\n" });
    _ = try fx.rt.open("a.zig");
    try writeLaunch(&fx, two_adapters);
    var snap = editor.Snapshot.init(gpa);
    defer snap.deinit();
    try fx.ui.showLaunchPicker(gpa, &fx.rt);

    try fx.key(.tab);
    try std.testing.expect(fx.ui.row_menu.open);
    try std.testing.expectEqual(@as(usize, 3), fx.ui.row_menu.len);
    try std.testing.expectEqual(Action.start_config, fx.ui.row_menu.actions[0]);
    try std.testing.expectEqual(Action.copy_program, fx.ui.row_menu.actions[1]);
    try std.testing.expectEqual(Action.open_launch_file, fx.ui.row_menu.actions[2]);
    try fx.key(.down);
    try fx.key(.enter); // Copy program path: the program as written
    try std.testing.expectEqualStrings("${workspaceFolder}/two", fx.clip());
    try std.testing.expectEqualStrings("copied program path", fx.ui.message.items);
    try std.testing.expect(fx.ui.finder.open); // the picker stays

    try fx.key(.tab);
    try fx.key(.down);
    try fx.key(.down);
    try fx.key(.enter); // Open launch.zon
    try std.testing.expect(!fx.ui.finder.open);
    try std.testing.expect(std.mem.endsWith(u8, fx.rt.currentPath().?, "launch.zon"));

    _ = try fx.rt.open("a.zig");
    try fx.ui.showLaunchPicker(gpa, &fx.rt);
    try fx.key(.tab);
    try fx.key(.enter); // Start: the same as Enter on the row
    try std.testing.expect(std.mem.indexOf(u8, try adapterMessage(&fx, &snap), "/no/such/a2") != null);

    fx.rt.dap.client = null;
    try fx.ui.showLaunchPicker(gpa, &fx.rt);
    try fx.key(.down);
    try fx.key(.down);
    try fx.key(.down); // the built-in row
    try fx.key(.tab);
    try std.testing.expect(!fx.ui.row_menu.open);
}

test "F5 and Alt+K d s: no file asks (the picker) or says so by the setting; the only configuration starts; several ask; a bad file says why" {
    const gpa = std.testing.allocator;
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    fx.rt.dap.enabled = true;
    try fx.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "a.zig", .data = "x\n" });
    _ = try fx.rt.open("a.zig");
    var snap = editor.Snapshot.init(gpa);
    defer snap.deinit();

    fx.rt.settings.launch_default = .ask;
    try fx.ui.debug(gpa, &fx.rt, .run); // no file, ask: the picker
    try std.testing.expect(fx.ui.finder.open and fx.ui.finder_kind == .launch);
    try fx.key(.escape);

    fx.rt.settings.launch_default = .off;
    try fx.ui.debug(gpa, &fx.rt, .run);
    try std.testing.expect(!fx.ui.finder.open);
    try std.testing.expect(std.mem.indexOf(u8, try adapterMessage(&fx, &snap), "no .fugon/launch.zon") != null);

    try writeLaunch(&fx, ".{ .configurations = .{ .{ .name = \"only\", .program = \"p\", .adapter = .{\"/no/such/only\"} } } }");
    try fx.ui.debug(gpa, &fx.rt, .run); // the only configuration: started, no picker
    try std.testing.expect(!fx.ui.finder.open);
    try std.testing.expect(std.mem.indexOf(u8, try adapterMessage(&fx, &snap), "/no/such/only") != null);
    try fx.ui.runBinding(gpa, &fx.rt, .{ .shell = .launch_pick }); // Alt+K d s always asks
    try std.testing.expect(fx.ui.finder.open and fx.ui.finder_kind == .launch);
    try fx.key(.escape);

    try writeLaunch(&fx, two_adapters);
    try fx.ui.debug(gpa, &fx.rt, .run); // several, none chosen: the picker
    try std.testing.expect(fx.ui.finder.open and fx.ui.finder_kind == .launch);
    try fx.key(.escape);

    try writeLaunch(&fx, ".{ not zon");
    try fx.ui.debug(gpa, &fx.rt, .run); // a bad file: its line, no picker
    try std.testing.expect(!fx.ui.finder.open);
    try std.testing.expect(std.mem.indexOf(u8, try adapterMessage(&fx, &snap), "launch.zon:") != null);
}
