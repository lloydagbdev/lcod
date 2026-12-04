//! Actions on the selected row of a list: Tab on a row of the buffer list (`Alt+K b b`), the file browser (`f b`), quick open (`f f`), the recent files and directories and the
//! lists of places opens a small list of what can be done to it, one row per action: its letter, its name and what it does. A letter does its action at once; Up and Down move
//! and Enter does the selected one; Esc, Left or Backspace go back to the list without doing anything. The list underneath keeps its rows, its filter and its selected row the
//! whole time. A list that has no such actions (the palette, the code actions, the syntax picker) ignores Tab. Shared code: both interfaces get it through `Ui`.
//!
//! - `Copy path` puts the absolute path on the clipboard (the ordinary one and, where the host has one, the system's: as `Ui.copySystem` does) and says `copied path`.
//!   `Copy relative path` puts the path relative to the root (`relativePath`; an absolute path when the file is not under the root) and says `copied relative path`.
//!   `Copy name` puts the last part of the path and says `copied name`. A row with no path (a buffer that has no file, the `..` row of the file browser) has none of them.
//! - `Open in a split beside` / `below` splits the focused pane (`Ui.paneAction`) and opens the row there: a buffer, a file, or a place at its line. A list that is a choice
//!   closes, a list of places stays. When no more panes fit, or the file is gone, nothing is split. Directories have neither.
//! - `Show in file browser` replaces the list with the file browser on the row's directory, the row selected. The file browser's own rows do not have it.
//! - `Close buffer` (the buffer list only; first in its menu) closes it and shows the list again as it is now (the closed buffer gone, the same row selected
//!   or the last one when it was the last). A buffer with unsaved changes is asked about first (`guards.zig`).
//! - Which path a row means: the buffer's file; the file picker's entry in its directory; quick open's and the recent files' paths (absolute: `Ui.finder_paths`; the recent
//!   directories' too); a place's file (`Ui.finder_hits`, relative to the root unless absolute).
//! - A configuration row of the launch picker (`Alt+K d s`) has `Start` (the same as Enter on it), `Copy program path` (the program as written, saying `copied program path`)
//!   and `Open launch.zon` (opens `.lcod/launch.zon` under the root; the picker closes). The built-in and create rows have no menu.
const std = @import("std");
const editor = @import("editor");
const keymap = @import("root.zig");
const guards = @import("guards.zig");

const Ui = keymap.Ui;

pub const Action = enum { close_buffer, copy_path, copy_relative_path, split_beside, split_below, copy_name, reveal, check_health, copy_server_command, copy_install_hint, start_config, copy_program, open_launch_file };

/// The letter that does the action; no two actions of one menu share one.
pub fn letterOf(a: Action) u8 {
    return switch (a) {
        .close_buffer => 'c',
        .copy_path, .copy_program => 'p',
        .copy_relative_path => 'y',
        .split_beside, .copy_server_command, .start_config => 's',
        .split_below => 'u',
        .copy_name => 'w',
        .reveal => 'f',
        .check_health => 'h',
        .copy_install_hint => 'i',
        .open_launch_file => 'o',
    };
}

pub fn description(a: Action) []const u8 {
    return switch (a) {
        .close_buffer => "Close it; unsaved changes are asked about.",
        .copy_path => "Copy the full path.",
        .copy_relative_path => "Copy the path from the root.",
        .split_beside => "Split the pane and open it on the right.",
        .split_below => "Split the pane and open it underneath.",
        .copy_name => "Copy the name without its directory.",
        .reveal => "Select it in the file browser.",
        .check_health => "See whether its server works.",
        .copy_server_command => "Copy the command line the editor runs.",
        .copy_install_hint => "Copy how to install the server.",
        .start_config => "Start debugging with it.",
        .copy_program => "Copy the program as written.",
        .open_launch_file => "Open the file the configurations are in.",
    };
}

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
        .split_beside => "Open in a split beside",
        .split_below => "Open in a split below",
        .copy_name => "Copy name",
        .reveal => "Show in file browser",
    };
}

/// `abs` relative to `root` (without a leading separator) when it is under it, else `abs` itself. A path equal to the root is `.`. Borrowed from `abs`.
pub fn relativePath(root: []const u8, abs: []const u8) []const u8 {
    if (std.mem.eql(u8, abs, root)) return ".";
    if (abs.len > root.len and std.mem.startsWith(u8, abs, root) and std.fs.path.isSep(abs[root.len])) return abs[root.len + 1 ..];
    return abs;
}

/// The most actions one row has (a buffer with a file).
const max_actions = 7;

/// The menu: what it is for and what it offers. Owned strings.
pub const Menu = struct {
    open: bool = false,
    selected: usize = 0,
    actions: [max_actions]Action = undefined,
    len: usize = 0,
    /// The line and column a place is at, for the splits.
    at: ?struct { line: usize, col: usize } = null,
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
        add(&m, &.{ .copy_path, .copy_relative_path });
        if (item.kind != .directory) add(&m, &.{ .split_beside, .split_below });
        add(&m, &.{.copy_name});
    } else if (ui.finder.open) {
        const item = ui.finder.chosen() orelse return false;
        switch (ui.finder_kind) {
            // a choice of actions or a style: no row to act on
            .palette, .syntax_style, .code_actions, .language_report, .themes, .marks, .agent_models, .agents => return false,
            .launch => {
                if (item.value >= ui.launch_items.entries.len) return false; // the built-in and create rows have no menu
                m.title = try gpa.dupe(u8, ui.launch_items.entries[item.value].name);
                m.launch = item.value;
                add(&m, &.{ .start_config, .copy_program, .open_launch_file });
            },
            .languages => {
                if (item.value >= ui.language_items.len) return false;
                const h = ui.language_items[item.value];
                m.title = try gpa.dupe(u8, h.title);
                m.language = item.value;
                add(&m, &.{.check_health});
                if (h.command.len > 0) add(&m, &.{.copy_server_command});
                if (h.hint.len > 0) add(&m, &.{.copy_install_hint});
            },
            .quick_open, .recent_files, .recent_dirs, .changed_files => {
                if (item.value >= ui.finder_paths.len) return false;
                m.title = try gpa.dupe(u8, item.label);
                m.path = try absolute(gpa, rt.root, ui.finder_paths[item.value]);
                add(&m, &.{ .copy_path, .copy_relative_path });
                if (ui.finder_kind != .recent_dirs) add(&m, &.{ .split_beside, .split_below });
                add(&m, &.{ .copy_name, .reveal });
            },
            .project_hits => {
                if (item.value >= ui.finder_hits.len) return false;
                m.title = try gpa.dupe(u8, item.label);
                const hit = ui.finder_hits[item.value];
                m.path = try absolute(gpa, rt.root, hit.path);
                m.at = .{ .line = hit.line, .col = hit.col };
                add(&m, &.{ .copy_path, .copy_relative_path, .split_beside, .split_below, .copy_name, .reveal });
            },
        }
    } else if (ui.picker.open) {
        if (ui.picker.selected >= ui.picker.items.len) return false;
        const item = ui.picker.items[ui.picker.selected];
        m.title = try gpa.dupe(u8, item.name);
        m.buffer = item.id;
        add(&m, &.{.close_buffer});
        if (item.path) |path| {
            m.path = try gpa.dupe(u8, path);
            add(&m, &.{ .copy_path, .copy_relative_path, .split_beside, .split_below, .copy_name, .reveal });
        } else add(&m, &.{ .split_beside, .split_below });
    } else return false;

    m.open = true;
    m.selected = 0;
    ui.row_menu = m;
    return true;
}

/// A key while the menu is open: the letter of an action does it (either case); Up and Down move (wrapping) and Enter does the selected action; all go back to the list.
/// Esc, Left and Backspace go back without doing anything; any other key is ignored (typing does not reach the list underneath while the menu is open).
pub fn key(ui: *Ui, gpa: std.mem.Allocator, rt: *editor.Runtime, nav: Ui.Nav) !void {
    const m = &ui.row_menu;
    switch (nav) {
        .up => if (m.len > 0) {
            m.selected = if (m.selected == 0) m.len - 1 else m.selected - 1;
        },
        .down => if (m.len > 0) {
            m.selected = if (m.selected + 1 >= m.len) 0 else m.selected + 1;
        },
        .escape, .left, .backspace => m.hide(gpa),
        .enter => try run(ui, gpa, rt),
        .text => |t| {
            if (t.len != 1) return;
            for (m.actions[0..m.len], 0..) |action, i| {
                if (letterOf(action) != std.ascii.toLower(t[0])) continue;
                m.selected = i;
                return run(ui, gpa, rt);
            }
        },
        else => {},
    }
}

/// Does the selected action and closes the menu.
fn run(ui: *Ui, gpa: std.mem.Allocator, rt: *editor.Runtime) !void {
    const m = &ui.row_menu;
    defer m.hide(gpa);
    if (m.selected >= m.len) return;
    switch (m.actions[m.selected]) {
        .close_buffer => if (m.buffer) |id| try guards.close(ui, gpa, rt, id),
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
            _ = try rt.open(".lcod/launch.zon");
        },
        .split_beside => try openSplit(ui, gpa, rt, .right),
        .split_below => try openSplit(ui, gpa, rt, .down),
        .copy_name => try copyText(ui, gpa, std.fs.path.basename(m.path), "copied name"),
        .reveal => try reveal(ui, gpa, rt, m.path),
    }
}

fn add(m: *Menu, actions: []const Action) void {
    @memcpy(m.actions[m.len..][0..actions.len], actions);
    m.len += actions.len;
}

/// Splits the focused pane on `side` and opens the menu's row in the new one. The list closes unless it is one that stays open.
fn openSplit(ui: *Ui, gpa: std.mem.Allocator, rt: *editor.Runtime, side: @FieldType(Ui.PaneAction, "split")) !void {
    const m = &ui.row_menu;
    if (ui.hostPaneFocused()) return ui.say(gpa, "focus an editor pane first", .{});
    if (m.buffer == null) {
        std.Io.Dir.cwd().access(rt.io, m.path, .{}) catch return ui.say(gpa, "{s} is gone (deleted)", .{std.fs.path.basename(m.path)});
    }
    const before = rt.focusedView();
    try ui.paneAction(gpa, rt, .{ .split = side });
    if (rt.focusedView() == before) return; // refused: `paneAction` has said why
    if (!(ui.finder.open and Ui.keepsOpen(ui.finder_kind))) {
        if (ui.finder.open) ui.hideFinder(gpa);
        ui.picker.hide(gpa);
        ui.files.hide(gpa);
    }
    if (m.buffer) |id| return rt.run(.{ .buffer = .{ .switch_to = id } });
    // without something to show in it there is no new pane
    if (try rt.open(m.path) == null) return ui.paneAction(gpa, rt, .close);
    if (m.at) |at| try rt.run(.{ .move = .{ .to_line_col = .{ .line = at.line, .col = at.col } } });
}

/// Replaces the list with the file browser on `path`'s directory, `path` selected. The list stays if the directory cannot be listed.
fn reveal(ui: *Ui, gpa: std.mem.Allocator, rt: *editor.Runtime, path: []const u8) !void {
    const dir = std.fs.path.dirname(path) orelse return;
    ui.files.zone = if (ui.zone) |*z| z else null;
    if (!try ui.files.show(gpa, rt, dir)) return;
    try ui.files.select(gpa, std.fs.path.basename(path));
    ui.hideFinder(gpa);
    ui.picker.hide(gpa);
}

/// Puts `text` on the clipboard (the ordinary one, and the system's where the host has one, as `Ui.copySystem` does) and says `message`.
fn copyText(ui: *Ui, gpa: std.mem.Allocator, text: []const u8, message: []const u8) !void {
    _ = ui.clipboard.set(text);
    if (ui.clipboard.hasSystem()) _ = ui.clipboard.setSystem(text);
    try ui.say(gpa, "{s}", .{message});
}

/// Puts `path` on the clipboard (the ordinary one, and the system's where the host has one, as `Ui.copySystem` does) and says what was copied.
pub fn copy(ui: *Ui, gpa: std.mem.Allocator, rt: *editor.Runtime, path: []const u8, relative: bool) !void {
    const text = if (relative) relativePath(rt.root, path) else path;
    _ = ui.clipboard.set(text);
    if (ui.clipboard.hasSystem()) _ = ui.clipboard.setSystem(text);
    if (relative) return ui.say(gpa, "copied relative path", .{});
    try ui.say(gpa, "copied path", .{});
}

/// `path` made absolute against the runtime's root when it is relative (quick open's files are relative to it; a place's path may be either).
fn absolute(gpa: std.mem.Allocator, root: []const u8, path: []const u8) ![]u8 {
    if (std.fs.path.isAbsolute(path)) return gpa.dupe(u8, path);
    return std.fs.path.join(gpa, &.{ root, path });
}

/// The menu as a list at the bottom of the screen: the header ` {list} › {row}   Up/Down, Enter, Esc` and one row per action, `  {letter}  {name}` padded to the longest
/// name, with what it does as the detail; the selected row selected.
pub fn overlay(frame: std.mem.Allocator, ui: *const Ui) !keymap.overlay.Overlay {
    const m = &ui.row_menu;
    const list = if (ui.files.open) "Browse" else if (ui.finder.open) ui.finder.title else "Buffers";
    var width: usize = 0;
    for (m.actions[0..m.len]) |action| width = @max(width, label(action).len);
    const rows = try frame.alloc(keymap.overlay.Row, m.len);
    for (m.actions[0..m.len], rows) |action, *row| {
        const text = try frame.alloc(u8, 5 + width);
        @memset(text, ' ');
        text[2] = letterOf(action);
        @memcpy(text[5..][0..label(action).len], label(action));
        row.* = .{ .text = text, .detail = description(action) };
    }
    return .{
        .header = try std.fmt.allocPrint(frame, " {s} › {s}   Up/Down, Enter, Esc", .{ list, m.title }),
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
    try std.testing.expectEqual(@as(usize, 7), fx.ui.row_menu.len);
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

test "Close buffer closes the selected buffer and shows the list again without it; a buffer with unsaved changes is asked about" {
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
    try std.testing.expect(fx.ui.question != null); // it is asked about, not closed
    try fx.key(.escape);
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
    try expectActions(&fx, &.{ .close_buffer, .split_beside, .split_below });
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
    try expectActions(&fx, &.{ .copy_path, .copy_relative_path, .split_beside, .split_below, .copy_name });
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
    try std.testing.expectEqual(@as(usize, 7), ov.rows.len);
    try std.testing.expect(std.mem.indexOf(u8, ov.rows[0].text, "Close buffer") != null);
    try std.testing.expect(std.mem.indexOf(u8, ov.rows[2].text, "Copy relative path") != null);
    try std.testing.expectEqual(@as(?usize, 1), ov.selected);
}

fn expectActions(fx: *Fx, want: []const Action) !void {
    try std.testing.expect(fx.ui.row_menu.open);
    try std.testing.expectEqualSlices(Action, want, fx.ui.row_menu.actions[0..fx.ui.row_menu.len]);
}

fn letter(fx: *Fx, text: []const u8) !void {
    try fx.key(.{ .text = text });
}

test "a letter runs its action at once, in either case; other typing does nothing; Backspace goes back" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    _ = try fx.rt.open("sub/b.txt");
    try fx.ui.openQuickOpen(std.testing.allocator, &fx.rt);
    try letter(&fx, "b.txt");
    try fx.key(.tab);
    try letter(&fx, "x"); // not one of the menu's
    try letter(&fx, "yy"); // more than a key: a letter never comes out of a longer text
    try std.testing.expect(fx.ui.row_menu.open);
    try std.testing.expectEqualStrings("", fx.clip());
    try letter(&fx, "Y");
    try std.testing.expect(!fx.ui.row_menu.open);
    try std.testing.expectEqualStrings("sub/b.txt", fx.clip());
    try std.testing.expectEqualStrings("b.txt", fx.ui.finder.query.items);

    try fx.key(.tab);
    try letter(&fx, "w");
    try std.testing.expectEqualStrings("b.txt", fx.clip());
    try std.testing.expectEqualStrings("copied name", fx.ui.message.items);

    try fx.key(.tab);
    try fx.key(.backspace);
    try std.testing.expect(!fx.ui.row_menu.open);
    try std.testing.expectEqualStrings("b.txt", fx.ui.finder.query.items); // the list's filter is not touched
}

test "every menu's letters are different, and every action has words" {
    const menus = [_][]const Action{
        &.{ .close_buffer, .copy_path, .copy_relative_path, .split_beside, .split_below, .copy_name, .reveal },
        &.{ .check_health, .copy_server_command, .copy_install_hint },
        &.{ .start_config, .copy_program, .open_launch_file },
    };
    for (menus) |menu| for (menu, 0..) |a, i| {
        try std.testing.expect(label(a).len > 0 and description(a).len > 0);
        for (menu[i + 1 ..]) |b| try std.testing.expect(letterOf(a) != letterOf(b));
    };
}

test "s and u open the row in a split beside or below; the list closes" {
    const gpa = std.testing.allocator;
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    _ = try fx.rt.open("a.txt");
    const first = fx.rt.focusedView();

    try fx.ui.openQuickOpen(gpa, &fx.rt);
    try letter(&fx, "b.txt");
    try fx.key(.tab);
    try letter(&fx, "s");
    try std.testing.expect(!fx.ui.row_menu.open);
    try std.testing.expect(!fx.ui.finder.open);
    try std.testing.expect(fx.rt.focusedView() != first);
    try std.testing.expect(std.mem.endsWith(u8, fx.rt.currentPath().?, "b.txt"));
    try std.testing.expectEqual(@as(usize, 2), fx.ui.paneBackend().count());

    fx.ui.picker.show(gpa, try fx.rt.buffers(gpa)); // a.txt is the previous one, selected
    try fx.key(.tab);
    try letter(&fx, "u");
    try std.testing.expect(!fx.ui.picker.open);
    try std.testing.expectEqual(@as(usize, 3), fx.ui.paneBackend().count());
    try std.testing.expect(std.mem.endsWith(u8, fx.rt.currentPath().?, "a.txt"));
}

test "a split of a place goes to its line and the list of places stays; a file that is gone splits nothing" {
    const gpa = std.testing.allocator;
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "two.txt", .data = "one\ntwo\n" });
    const items = try gpa.alloc(editor.SearchHit, 2);
    items[0] = .{ .path = try gpa.dupe(u8, "two.txt"), .line = 1, .col = 1, .text = try gpa.dupe(u8, "two") };
    items[1] = .{ .path = try gpa.dupe(u8, "gone.txt"), .line = 0, .col = 0, .text = try gpa.dupe(u8, "x") };
    try fx.ui.showHits(gpa, .{ .items = items, .truncated = false }, "Search");
    try fx.key(.tab);
    try letter(&fx, "s");
    try std.testing.expect(fx.ui.finder.open);
    try std.testing.expect(std.mem.endsWith(u8, fx.rt.currentPath().?, "two.txt"));
    var snap = editor.Snapshot.init(gpa);
    defer snap.deinit();
    _ = try fx.rt.snapshot(&snap, 5, 0);
    try std.testing.expectEqual(@as(usize, 1), snap.position.line);

    try fx.key(.down);
    try fx.key(.tab);
    try letter(&fx, "s");
    try std.testing.expectEqual(@as(usize, 2), fx.ui.paneBackend().count());
    try std.testing.expectEqualStrings("gone.txt is gone (deleted)", fx.ui.message.items);
    try std.testing.expect(fx.ui.finder.open);
}

test "with every pane there can be, a split is refused and the list and the focus stay" {
    const gpa = std.testing.allocator;
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    var i: usize = 1;
    while (i < keymap.panes.max_panes) : (i += 1) try fx.ui.paneAction(gpa, &fx.rt, .{ .split = .right });
    const view = fx.rt.focusedView();
    try fx.ui.openQuickOpen(gpa, &fx.rt);
    try letter(&fx, "a.txt");
    try fx.key(.tab);
    try letter(&fx, "s");
    try std.testing.expect(fx.ui.finder.open);
    try std.testing.expectEqual(view, fx.rt.focusedView());
    try std.testing.expect(fx.rt.currentPath() == null);
}

test "f shows the row's file in the file browser, selected, a dot file too" {
    const gpa = std.testing.allocator;
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "sub/.env", .data = "" });
    for ([_][]const u8{ "sub/b.txt", "sub/.env" }) |name| {
        _ = try fx.rt.open(name);
        _ = try fx.rt.open("a.txt");
        fx.ui.picker.show(gpa, try fx.rt.buffers(gpa)); // the previous one, `name`, is selected
        try fx.key(.tab);
        try letter(&fx, "f");
        try std.testing.expect(!fx.ui.picker.open);
        try std.testing.expect(fx.ui.files.open);
        try std.testing.expectEqualStrings(std.fs.path.basename(name), fx.ui.files.shown.items[fx.ui.files.selected].name);
        fx.ui.files.hide(gpa);
    }
}

test "the menu's header is a trail, and a row shows its letter, its name and what it does" {
    const gpa = std.testing.allocator;
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    _ = try fx.rt.open("a.txt");
    _ = try fx.rt.open("sub/b.txt");
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    fx.ui.picker.show(gpa, try fx.rt.buffers(gpa));
    try fx.key(.tab);
    var ov = (try fx.ui.overlay(arena.allocator(), &fx.rt)).?;
    try std.testing.expectEqualStrings(" Buffers › a.txt   Up/Down, Enter, Esc", ov.header);
    try std.testing.expect(std.mem.startsWith(u8, ov.rows[0].text, "  c  Close buffer"));
    for (ov.rows) |r| {
        try std.testing.expectEqual(ov.rows[0].text.len, r.text.len); // the descriptions line up
        try std.testing.expect(r.detail.len > 0);
    }
    try fx.key(.escape);
    try fx.key(.escape);

    try fx.ui.openFilePicker(gpa, &fx.rt);
    try fx.key(.down);
    try fx.key(.tab); // the first entry after `..`
    ov = (try fx.ui.overlay(arena.allocator(), &fx.rt)).?;
    try std.testing.expect(std.mem.startsWith(u8, ov.header, " Browse › "));
}

fn heapLanguage(gpa: std.mem.Allocator, title: []const u8, command: []const []const u8, hint: []const u8, state: editor.ServerState, found: ?bool) !editor.LanguageHealth {
    const argv = try gpa.alloc([]const u8, command.len);
    for (command, argv) |c, *a| a.* = try gpa.dupe(u8, c);
    return .{
        .title = try gpa.dupe(u8, title),
        .variable = try gpa.dupe(u8, "LCOD_LSP_X"),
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
    try fx.tmp.dir.createDirPath(std.testing.io, ".lcod");
    try fx.tmp.dir.writeFile(std.testing.io, .{ .sub_path = ".lcod/launch.zon", .data = text });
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
    try std.testing.expectEqualStrings("Create .lcod/launch.zon for Zig", items[1].label);
    try std.testing.expectEqual(@as(usize, 0), fx.ui.finder.selected);

    try fx.key(.escape);
    try std.testing.expect(!fx.ui.finder.open);
    var none = try heapLaunchList(gpa, &.{}, false, false);
    gpa.free(none.language_title);
    none.language_title = try gpa.dupe(u8, "Python");
    try fx.ui.showLaunchPickerFrom(gpa, &none);
    none.deinit(gpa);
    try std.testing.expect(!fx.ui.finder.open);
    try std.testing.expectEqualStrings("no .lcod/launch.zon, and no default launch configuration for Python", fx.ui.message.items);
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
    fx.rt.dap.command_from_env = true; // stands in for LCOD_DAP: the adapter that is tried is this one, not a real lldb-dap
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
    fx.tmp.dir.access(std.testing.io, ".lcod/launch.zon", .{}) catch {}; // nothing is written for it
    try std.testing.expectError(error.FileNotFound, fx.tmp.dir.access(std.testing.io, ".lcod/launch.zon", .{}));

    try fx.ui.showLaunchPicker(gpa, &fx.rt);
    try fx.key(.down);
    try fx.key(.enter); // create
    try fx.tmp.dir.access(std.testing.io, ".lcod/launch.zon", .{}); // the file is there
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
    try std.testing.expect(std.mem.indexOf(u8, try adapterMessage(&fx, &snap), "no .lcod/launch.zon") != null);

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
