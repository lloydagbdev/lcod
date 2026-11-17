//! The chords the hosts share: what follows the leader, as a tree, and a small state machine that walks it. This is host
//! code, not the core's: the core exposes commands and a catalog of them (`editor.actions`), and says what applies right
//! now (`Buffer.available`); which chord runs which command, and the shell's own actions beside them, are decided here.
//! It lives in one place so the terminal and the desktop editors cannot drift apart; each host still owns what it is
//! bound to (detecting the leader key, drawing the which-key list, running the shell actions).
//!
//! Only plain letters follow the leader, so nothing depends on a layout that has to type a symbol (the author types
//! Spanish, where brackets and backslash are AltGr combinations). The leader itself is Alt+K, with Ctrl+K as a
//! fallback where Alt is awkward; each host recognizes it.
const std = @import("std");
const editor = @import("editor");

/// The picker over the open buffers: its state, shared by the hosts, each of which draws it.
pub const Picker = @import("picker.zig").Picker;
/// The file picker over a directory, and the one-line prompt: state shared by the hosts, each of which draws them.
pub const FilePicker = @import("file_picker.zig").FilePicker;
pub const Prompt = @import("prompt.zig").Prompt;
/// Where copied text goes and pasted text comes from: the host's, filled in at startup.
pub const Clipboard = @import("clipboard.zig").Clipboard;
pub const MemoryClipboard = @import("clipboard.zig").Memory;
/// Fuzzy matching, the list the user narrows by typing (palette and quick open), and the go-to-line prompt's parser.
pub const fuzzy = @import("fuzzy.zig");
pub const Finder = @import("finder.zig").Finder;
pub const FinderItem = @import("finder.zig").Item;
pub const goto = @import("goto.zig");
/// The lists a host draws at the bottom of the text area, as one shape.
pub const overlay = @import("overlay.zig");
/// The hover text in a box: wrapping, placing, scrolling.
pub const hover = @import("hover.zig");
/// The left mouse button: clicks, double and triple clicks, drags.
pub const Mouse = @import("mouse.zig").Mouse;
/// What the status bar says, as parts with tones, so both hosts draw the same words.
pub const status = @import("status.zig");
/// The command line both editors share: files to open, `--version`, `--help`, an unknown option.
pub const cli = @import("cli.zig");
/// All of that and the logic over it, in one place for the hosts: quit guard, keys for the pickers, the status message.
pub const Ui = @import("ui.zig").Ui;

/// Things a host shell does that the editor core knows nothing about.
pub const Shell = enum {
    quit,
    /// Show the list of buffers to pick one from: the host draws and runs the picker.
    buffer_list,
    /// The file picker, on the current file's directory (or the root).
    file_open,
    /// A prompt for a path to open.
    file_open_path,
    /// A prompt for a name to save the current buffer as.
    file_save_as,
    /// A prompt for a new root directory.
    file_set_root,
    /// The clipboard: copy the selection, cut it, paste at the carets.
    copy,
    cut,
    paste,
    /// The same on the system clipboard, for a host whose ordinary clipboard is something else (the terminal's is a register
    /// in the editor): copy and cut write it, paste asks for it, and the text arrives as a paste.
    copy_system,
    cut_system,
    paste_system,
    /// The find bar: a prompt for the text to search for, which the search follows as it is typed.
    find,
    /// Prompts for what to replace the current match, or every match, with.
    replace,
    replace_all,
    /// The command palette: every action by name, narrowed by typing.
    palette,
    /// Quick open: every file of the project by name, narrowed by typing.
    quick_open,
    /// A prompt for a line (and column) to go to.
    goto_line,
    /// A prompt for a text to search the project's files for; Enter lists the matching lines.
    project_search,
};

/// What a chord runs: an editor action by its catalog id, or a shell action.
pub const Binding = union(enum) { editor: []const u8, shell: Shell };

pub const Node = union(enum) { run: Binding, menu: []const Entry };

pub const Entry = struct {
    /// A lower case letter.
    key: u8,
    /// Shown in the which-key list. Optional for an editor action (its catalog label is used); needed for a menu and
    /// for a shell action.
    label: []const u8 = "",
    node: Node,
};

/// What follows the leader.
pub const root: []const Entry = &.{
    .{ .key = 'v', .node = .{ .run = .{ .editor = "select.toggle_mode" } } },
    .{ .key = 'c', .label = "case", .node = .{ .menu = &.{
        .{ .key = 'u', .node = .{ .run = .{ .editor = "text.upper" } } },
        .{ .key = 'l', .node = .{ .run = .{ .editor = "text.lower" } } },
        .{ .key = 't', .node = .{ .run = .{ .editor = "text.title" } } },
    } } },
    .{ .key = 's', .label = "sort lines", .node = .{ .menu = &.{
        .{ .key = 'a', .node = .{ .run = .{ .editor = "text.sort_asc" } } },
        .{ .key = 'd', .node = .{ .run = .{ .editor = "text.sort_desc" } } },
    } } },
    .{ .key = 'n', .label = "sequence", .node = .{ .menu = &.{
        .{ .key = 'n', .node = .{ .run = .{ .editor = "text.sequence_numbers" } } },
        .{ .key = 'l', .node = .{ .run = .{ .editor = "text.sequence_letters" } } },
    } } },
    .{ .key = 't', .node = .{ .run = .{ .editor = "text.trim_trailing" } } },
    .{ .key = 'r', .label = "recording", .node = .{ .menu = &.{
        .{ .key = 'r', .node = .{ .run = .{ .editor = "macro.record" } } },
        .{ .key = 's', .node = .{ .run = .{ .editor = "macro.stop" } } },
        .{ .key = 'p', .node = .{ .run = .{ .editor = "macro.replay" } } },
    } } },
    .{ .key = 'b', .label = "buffers", .node = .{ .menu = &.{
        .{ .key = 'l', .label = "list buffers", .node = .{ .run = .{ .shell = .buffer_list } } },
        .{ .key = 'n', .node = .{ .run = .{ .editor = "buffer.next" } } },
        .{ .key = 'p', .node = .{ .run = .{ .editor = "buffer.previous" } } },
        .{ .key = 'c', .node = .{ .run = .{ .editor = "buffer.new" } } },
        .{ .key = 'd', .node = .{ .run = .{ .editor = "buffer.close" } } },
    } } },
    .{ .key = 'e', .label = "edit", .node = .{ .menu = &.{
        .{ .key = 'c', .label = "copy", .node = .{ .run = .{ .shell = .copy } } },
        .{ .key = 'x', .label = "cut", .node = .{ .run = .{ .shell = .cut } } },
        .{ .key = 'v', .label = "paste", .node = .{ .run = .{ .shell = .paste } } },
        .{ .key = 'd', .node = .{ .run = .{ .editor = "edit.delete_selection" } } },
        .{ .key = 'l', .label = "lines", .node = .{ .menu = &.{
            .{ .key = 'd', .node = .{ .run = .{ .editor = "edit.duplicate_lines" } } },
            .{ .key = 'k', .node = .{ .run = .{ .editor = "edit.delete_lines" } } },
            .{ .key = 'u', .node = .{ .run = .{ .editor = "edit.move_lines_up" } } },
            .{ .key = 'j', .node = .{ .run = .{ .editor = "edit.move_lines_down" } } },
        } } },
        .{ .key = 'i', .node = .{ .run = .{ .editor = "edit.indent" } } },
        .{ .key = 'o', .node = .{ .run = .{ .editor = "edit.outdent" } } },
        .{ .key = 'm', .node = .{ .run = .{ .editor = "edit.toggle_comment" } } },
        .{ .key = 's', .label = "system clipboard", .node = .{ .menu = &.{
            .{ .key = 'c', .label = "copy to the system clipboard", .node = .{ .run = .{ .shell = .copy_system } } },
            .{ .key = 'x', .label = "cut to the system clipboard", .node = .{ .run = .{ .shell = .cut_system } } },
            .{ .key = 'v', .label = "paste from the system clipboard", .node = .{ .run = .{ .shell = .paste_system } } },
        } } },
    } } },
    .{ .key = 'l', .label = "language", .node = .{ .menu = &.{
        .{ .key = 'c', .node = .{ .run = .{ .editor = "completion.request" } } },
        .{ .key = 'h', .node = .{ .run = .{ .editor = "lsp.hover" } } },
        .{ .key = 'd', .node = .{ .run = .{ .editor = "lsp.definition" } } },
        .{ .key = 'b', .node = .{ .run = .{ .editor = "lsp.back" } } },
        .{ .key = 'a', .node = .{ .run = .{ .editor = "lsp.auto_complete" } } },
    } } },
    .{ .key = 'd', .label = "debug", .node = .{ .menu = &.{
        .{ .key = 'b', .node = .{ .run = .{ .editor = "debug.breakpoint" } } },
        .{ .key = 's', .node = .{ .run = .{ .editor = "debug.start" } } },
        .{ .key = 'c', .node = .{ .run = .{ .editor = "debug.continue" } } },
        .{ .key = 'n', .node = .{ .run = .{ .editor = "debug.next" } } },
        .{ .key = 'i', .node = .{ .run = .{ .editor = "debug.step_in" } } },
        .{ .key = 'o', .node = .{ .run = .{ .editor = "debug.step_out" } } },
        .{ .key = 'x', .node = .{ .run = .{ .editor = "debug.stop" } } },
    } } },
    .{ .key = 'h', .label = "changes (git)", .node = .{ .menu = &.{
        .{ .key = 'n', .node = .{ .run = .{ .editor = "vcs.next_change" } } },
        .{ .key = 'p', .node = .{ .run = .{ .editor = "vcs.previous_change" } } },
    } } },
    .{ .key = 'g', .label = "search", .node = .{ .menu = &.{
        .{ .key = 'f', .label = "find...", .node = .{ .run = .{ .shell = .find } } },
        .{ .key = 'n', .node = .{ .run = .{ .editor = "search.next" } } },
        .{ .key = 'p', .node = .{ .run = .{ .editor = "search.previous" } } },
        .{ .key = 'r', .label = "replace...", .node = .{ .run = .{ .shell = .replace } } },
        .{ .key = 'a', .label = "replace all...", .node = .{ .run = .{ .shell = .replace_all } } },
        .{ .key = 'c', .node = .{ .run = .{ .editor = "search.clear" } } },
        .{ .key = 'l', .label = "go to line...", .node = .{ .run = .{ .shell = .goto_line } } },
        .{ .key = 's', .label = "search in files...", .node = .{ .run = .{ .shell = .project_search } } },
    } } },
    .{ .key = 'f', .label = "files", .node = .{ .menu = &.{
        .{ .key = 'f', .label = "find file (picker)", .node = .{ .run = .{ .shell = .file_open } } },
        .{ .key = 'k', .label = "quick open...", .node = .{ .run = .{ .shell = .quick_open } } },
        .{ .key = 'p', .label = "open path...", .node = .{ .run = .{ .shell = .file_open_path } } },
        .{ .key = 's', .node = .{ .run = .{ .editor = "file.save" } } },
        .{ .key = 'a', .label = "save as...", .node = .{ .run = .{ .shell = .file_save_as } } },
        .{ .key = 'o', .node = .{ .run = .{ .editor = "file.save_overwrite" } } },
        .{ .key = 'r', .node = .{ .run = .{ .editor = "file.reload" } } },
        .{ .key = 'v', .node = .{ .run = .{ .editor = "file.revert" } } },
        .{ .key = 'd', .label = "change root directory...", .node = .{ .run = .{ .shell = .file_set_root } } },
    } } },
    .{ .key = 'p', .label = "command palette", .node = .{ .run = .{ .shell = .palette } } },
    .{ .key = 'u', .node = .{ .run = .{ .editor = "history.undo" } } },
    .{ .key = 'y', .node = .{ .run = .{ .editor = "history.redo" } } },
    .{ .key = 'a', .node = .{ .run = .{ .editor = "select.all" } } },
    .{ .key = 'x', .node = .{ .run = .{ .editor = "cursor.collapse" } } },
    .{ .key = 'q', .label = "quit", .node = .{ .run = .{ .shell = .quit } } },
};

/// The words for a shell action in the palette (and anywhere a name is wanted).
pub fn shellLabel(s: Shell) []const u8 {
    return switch (s) {
        .quit => "Quit",
        .buffer_list => "List buffers",
        .file_open => "Open file...",
        .file_open_path => "Open path...",
        .file_save_as => "Save as...",
        .file_set_root => "Change root directory...",
        .copy => "Copy",
        .cut => "Cut",
        .paste => "Paste",
        .copy_system => "Copy to the system clipboard",
        .cut_system => "Cut to the system clipboard",
        .paste_system => "Paste from the system clipboard",
        .find => "Find...",
        .replace => "Replace...",
        .replace_all => "Replace all...",
        .palette => "Command palette",
        .quick_open => "Quick open...",
        .goto_line => "Go to line...",
        .project_search => "Search in files...",
    };
}

/// The chord that runs `binding`, as the user presses it: `Alt+K` and the letters, such as `Alt+K e l d`, written into `buf`; null when no chord runs
/// it (or it does not fit `buf`). The first chord found walking the tree in order.
pub fn chordHint(buf: []u8, binding: Binding) ?[]const u8 {
    const leader = "Alt+K";
    if (buf.len < leader.len) return null;
    @memcpy(buf[0..leader.len], leader);
    var path: ChordPath = .{ .buf = buf, .len = leader.len };
    if (!walkChords(&path, root, binding)) return null;
    return buf[0..path.len];
}

const ChordPath = struct {
    buf: []u8,
    len: usize,

    fn push(p: *ChordPath, key: u8) bool {
        if (p.len + 2 > p.buf.len) return false;
        p.buf[p.len] = ' ';
        p.buf[p.len + 1] = key;
        p.len += 2;
        return true;
    }
};

fn walkChords(path: *ChordPath, menu: []const Entry, binding: Binding) bool {
    for (menu) |e| {
        const mark = path.len;
        if (!path.push(e.key)) return false;
        switch (e.node) {
            .run => |b| {
                if (sameBinding(b, binding)) return true;
            },
            .menu => |sub| {
                if (walkChords(path, sub, binding)) return true;
            },
        }
        path.len = mark;
    }
    return false;
}

fn sameBinding(a: Binding, b: Binding) bool {
    return switch (a) {
        .editor => |id| switch (b) {
            .editor => |other| std.mem.eql(u8, id, other),
            .shell => false,
        },
        .shell => |s| switch (b) {
            .shell => |other| s == other,
            .editor => false,
        },
    };
}

/// The label to show for an entry.
pub fn labelOf(e: Entry) []const u8 {
    if (e.label.len > 0) return e.label;
    switch (e.node) {
        .run => |b| switch (b) {
            .editor => |id| return if (editor.actions.byId(id)) |a| a.label else id,
            .shell => return "",
        },
        .menu => return "",
    }
}

/// The editor action an entry runs, if it runs one.
pub fn actionOf(e: Entry) ?*const editor.actions.Action {
    switch (e.node) {
        .run => |b| switch (b) {
            .editor => |id| return editor.actions.byId(id),
            .shell => return null,
        },
        .menu => return null,
    }
}

pub const max_depth = 4;

/// Where the user is in the chord tree. Idle until the leader is pressed.
pub const Chord = struct {
    /// The menu at each depth; `stack[0]` is `root`.
    stack: [max_depth][]const Entry = undefined,
    /// The keys pressed after the leader, for the header of the which-key list.
    pressed: [max_depth]u8 = undefined,
    depth: usize = 0,

    pub const Result = union(enum) {
        /// Into a submenu: the list changed.
        pending,
        /// A key that is not in this menu: back to idle.
        cancelled,
        run: Binding,
    };

    pub fn active(c: *const Chord) bool {
        return c.depth > 0;
    }

    /// The leader was pressed.
    pub fn begin(c: *Chord) void {
        c.stack[0] = root;
        c.depth = 1;
    }

    /// What can be pressed now.
    pub fn entries(c: *const Chord) []const Entry {
        return c.stack[c.depth - 1];
    }

    /// The keys pressed since the leader.
    pub fn path(c: *const Chord) []const u8 {
        return c.pressed[0 .. c.depth - 1];
    }

    pub fn cancel(c: *Chord) void {
        c.depth = 0;
    }

    /// One level up, or out of the chord from the first menu.
    pub fn back(c: *Chord) void {
        if (c.depth > 0) c.depth -= 1;
    }

    /// A letter was pressed.
    pub fn press(c: *Chord, cp: u21) Result {
        const key: u8 = if (cp < 128) std.ascii.toLower(@intCast(cp)) else {
            c.cancel();
            return .cancelled;
        };
        for (c.entries()) |e| {
            if (e.key != key) continue;
            switch (e.node) {
                .menu => |sub| {
                    if (c.depth >= max_depth) break;
                    c.pressed[c.depth - 1] = key;
                    c.stack[c.depth] = sub;
                    c.depth += 1;
                    return .pending;
                },
                .run => |b| {
                    c.cancel();
                    return .{ .run = b };
                },
            }
        }
        c.cancel();
        return .cancelled;
    }
};

fn checkMenu(menu: []const Entry, depth: usize) !void {
    try std.testing.expect(depth <= max_depth);
    for (menu, 0..) |e, i| {
        try std.testing.expect(std.ascii.isLower(e.key)); // a plain letter, on any layout
        for (menu[0..i]) |other| try std.testing.expect(other.key != e.key); // one meaning per key
        switch (e.node) {
            .menu => |sub| {
                try std.testing.expect(e.label.len > 0);
                try checkMenu(sub, depth + 1);
            },
            .run => |b| switch (b) {
                .editor => |id| try std.testing.expect(editor.actions.byId(id) != null), // it exists in the catalog
                .shell => try std.testing.expect(e.label.len > 0),
            },
        }
    }
}

test "every chord is a unique lower case letter and runs something that exists" {
    try checkMenu(root, 1);
}

test "a chord walks the tree: into a menu, then to an action" {
    var c: Chord = .{};
    try std.testing.expect(!c.active());
    c.begin();
    try std.testing.expect(c.active());
    try std.testing.expectEqual(Chord.Result.pending, c.press('c'));
    try std.testing.expectEqualStrings("c", c.path());
    try std.testing.expectEqualStrings("text.upper", c.press('U').run.editor); // case does not matter
    try std.testing.expect(!c.active());
}

test "an unknown key leaves the chord, and back goes up one level" {
    var c: Chord = .{};
    c.begin();
    try std.testing.expectEqual(Chord.Result.cancelled, c.press('z'));
    try std.testing.expect(!c.active());

    c.begin();
    _ = c.press('s');
    c.back();
    try std.testing.expectEqual(root.len, c.entries().len);
    c.back();
    try std.testing.expect(!c.active());
}

test "a shell action is a binding like any other" {
    var c: Chord = .{};
    c.begin();
    try std.testing.expectEqual(Shell.quit, c.press('q').run.shell);
}

test "labels come from the catalog unless the entry has its own" {
    try std.testing.expectEqualStrings("Selection mode", labelOf(root[0]));
    try std.testing.expectEqualStrings("case", labelOf(root[1]));
}

test "the file chords are where the leader's files menu says" {
    var c: Chord = .{};
    c.begin();
    try std.testing.expectEqual(Chord.Result.pending, c.press('f'));
    try std.testing.expectEqual(Shell.file_open, c.press('f').run.shell);
    c.begin();
    _ = c.press('f');
    try std.testing.expectEqualStrings("file.save", c.press('s').run.editor);
}

test "every shell action has a name" {
    inline for (@typeInfo(Shell).@"enum".field_names) |name| {
        try std.testing.expect(shellLabel(@field(Shell, name)).len > 0);
    }
}

test "the chord of a binding is written out, and an action with none has none" {
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("Alt+K q", chordHint(&buf, .{ .shell = .quit }).?);
    try std.testing.expectEqualStrings("Alt+K u", chordHint(&buf, .{ .editor = "history.undo" }).?);
    try std.testing.expectEqualStrings("Alt+K l c", chordHint(&buf, .{ .editor = "completion.request" }).?);
    try std.testing.expectEqualStrings("Alt+K p", chordHint(&buf, .{ .shell = .palette }).?);
    try std.testing.expectEqualStrings("Alt+K f k", chordHint(&buf, .{ .shell = .quick_open }).?);
    try std.testing.expectEqualStrings("Alt+K g l", chordHint(&buf, .{ .shell = .goto_line }).?);
    try std.testing.expect(chordHint(&buf, .{ .editor = "no.such.action" }) == null);
    var tiny: [3]u8 = undefined;
    try std.testing.expect(chordHint(&tiny, .{ .shell = .quit }) == null); // does not fit
}

test {
    _ = @import("picker.zig");
    _ = @import("file_picker.zig");
    _ = @import("prompt.zig");
    _ = @import("clipboard.zig");
    _ = @import("ui.zig");
    _ = @import("fuzzy.zig");
    _ = @import("goto.zig");
    _ = @import("finder.zig");
    _ = @import("mouse.zig");
    _ = @import("overlay.zig");
    _ = @import("hover.zig");
}
