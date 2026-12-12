//! A one-line text prompt, shared state: a title, what has been typed, a caret. The host draws it (the terminal on its
//! status row) and, on Enter, runs the command that `kind` says with `text()`.
const std = @import("std");

pub const Prompt = struct {
    open: bool = false,
    kind: Kind = .open_path,
    input: std.ArrayList(u8) = .empty,
    /// A byte offset on a codepoint boundary.
    caret: usize = 0,

    /// What Enter does with the text.
    pub const Kind = enum {
        /// Open this path (relative to the root, or absolute).
        open_path,
        /// Write the current buffer here; it becomes the buffer's file.
        save_as,
        /// Make this directory the root.
        set_root,
        /// The text to search for; the search follows every keystroke.
        find,
        /// What the current match is replaced with (it may be empty).
        replace,
        /// What every match is replaced with (it may be empty).
        replace_all,
        /// A line, or a line and column, to go to (`goto.parse`).
        goto_line,
        /// The text to search the project's files for; Enter lists the matching lines.
        project_search,
        /// Replace in files, step one: the text to find (the find bar's options apply). Enter asks for the replacement.
        project_replace,
        /// Replace in files, step two: what to replace it with (it may be empty). Enter does it.
        project_replace_with,
        /// The text to look for among the project's symbols (`Command.workspace_symbols`).
        workspace_symbols,
        /// The new name of the name under the caret; Enter renames it (`Command.rename`).
        rename,
        /// A watch expression for the debug pane (`Command.debug_inspect` `watch_add`).
        debug_watch,
        /// An expression to evaluate in the debug console (`debug_inspect` `eval`).
        debug_eval,
        /// The condition of a breakpoint (`debug_inspect` `breakpoint_condition`; empty clears it).
        debug_condition,
        /// The log message of a breakpoint, which makes it a logpoint (`breakpoint_log`; empty clears it).
        debug_log,
        /// A line for the debugged program's input (`debug_inspect` `program_input`; an empty line is sent too).
        debug_input,
        /// The note of the mark on the caret's line (`mark_note`; empty leaves the mark with no note).
        mark_note,
        /// A model id for the agent (`agent_set_model`).
        agent_model,
        /// The command line of an ACP agent (`agent_set_command`).
        agent_command,
        /// The path of a new file in the files tree (relative to the root; the folder of the row is filled in).
        tree_new_file,
        /// The path of a new folder in the files tree.
        tree_new_folder,
        /// The new path of the file or folder under the tree's cursor.
        tree_rename,
        /// A `y` confirms deleting what is under the tree's cursor.
        tree_delete,
    };

    pub fn title(p: *const Prompt) []const u8 {
        return switch (p.kind) {
            .open_path => "Open path",
            .save_as => "Save as",
            .set_root => "Root directory",
            .find => "Find",
            .replace => "Replace with",
            .replace_all => "Replace all with",
            .goto_line => "Go to line",
            .project_search => "Search in files",
            .project_replace => "Replace in files",
            .project_replace_with => "Replace with",
            .rename => "Rename to",
            .workspace_symbols => "Symbols in the project",
            .debug_watch => "Watch expression",
            .debug_eval => "Evaluate",
            .debug_condition => "Breakpoint condition (empty clears)",
            .debug_log => "Log message (empty clears)",
            .debug_input => "Program input",
            .mark_note => "Mark note",
            .agent_model => "Agent model (as the agent names it)",
            .agent_command => "Agent command line (ACP)",
            .tree_new_file => "New file",
            .tree_new_folder => "New folder",
            .tree_rename => "Move or rename to",
            .tree_delete => "Delete (type y to confirm)",
        };
    }

    pub fn show(p: *Prompt, gpa: std.mem.Allocator, kind: Kind, initial: []const u8) !void {
        p.input.clearRetainingCapacity();
        try p.input.appendSlice(gpa, initial);
        p.kind = kind;
        p.caret = initial.len;
        p.open = true;
    }

    pub fn hide(p: *Prompt, gpa: std.mem.Allocator) void {
        p.input.deinit(gpa);
        p.input = .empty;
        p.caret = 0;
        p.open = false;
    }

    pub fn text(p: *const Prompt) []const u8 {
        return p.input.items;
    }

    pub fn insert(p: *Prompt, gpa: std.mem.Allocator, s: []const u8) !void {
        try p.input.insertSlice(gpa, p.caret, s);
        p.caret += s.len;
    }

    pub fn backspace(p: *Prompt) void {
        if (p.caret == 0) return;
        const start = p.prev();
        p.input.replaceRangeAssumeCapacity(start, p.caret - start, &.{});
        p.caret = start;
    }

    pub fn delete(p: *Prompt) void {
        if (p.caret >= p.input.items.len) return;
        const after = p.next();
        p.input.replaceRangeAssumeCapacity(p.caret, after - p.caret, &.{});
    }

    pub fn left(p: *Prompt) void {
        p.caret = p.prev();
    }

    pub fn right(p: *Prompt) void {
        p.caret = p.next();
    }

    pub fn home(p: *Prompt) void {
        p.caret = 0;
    }

    pub fn end(p: *Prompt) void {
        p.caret = p.input.items.len;
    }

    /// Everything before the caret.
    pub fn clear(p: *Prompt) void {
        p.input.clearRetainingCapacity();
        p.caret = 0;
    }

    fn prev(p: *const Prompt) usize {
        var i = p.caret;
        if (i == 0) return 0;
        i -= 1;
        while (i > 0 and p.input.items[i] & 0xC0 == 0x80) i -= 1;
        return i;
    }

    fn next(p: *const Prompt) usize {
        var i = p.caret;
        if (i >= p.input.items.len) return i;
        i += 1;
        while (i < p.input.items.len and p.input.items[i] & 0xC0 == 0x80) i += 1;
        return i;
    }
};

test "typing, moving by codepoints, and deleting" {
    const gpa = std.testing.allocator;
    var p: Prompt = .{};
    defer p.hide(gpa);
    try p.show(gpa, .save_as, "ab");
    try p.insert(gpa, "é"); // two bytes
    try std.testing.expectEqualStrings("abé", p.text());
    p.left();
    try std.testing.expectEqual(@as(usize, 2), p.caret);
    p.backspace();
    try std.testing.expectEqualStrings("aé", p.text());
    p.delete();
    try std.testing.expectEqualStrings("a", p.text());
    p.home();
    try p.insert(gpa, "x");
    try std.testing.expectEqualStrings("xa", p.text());
    p.end();
    try std.testing.expectEqual(@as(usize, 2), p.caret);
    p.clear();
    try std.testing.expectEqualStrings("", p.text());
}
