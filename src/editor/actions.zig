//! The catalog of named actions: the commands a host can bind to a chord, put in a menu or list in a palette, each with
//! a stable id, a label and a description. The host decides which chord runs which action; the core only says what
//! exists (this catalog) and what applies right now (`Buffer.available`). A host's own actions (show the file tree, open
//! a picker) are not here: they are the shell's, and sit beside these in the host's chord map.
//!
//! Not in the catalog on purpose: commands whose argument comes from the moment (typed text, a click, the wheel). A new
//! `Command` that is neither listed here nor named as an exception in the test below fails the build, so adding one
//! means deciding whether a host can bind it.
const std = @import("std");
const core = @import("root.zig");

pub const Group = enum { move, select, cursor, edit, text, history, buffer, file, search, completion, language, debug, macro, vcs, mark, agent };

pub const Action = struct {
    /// Stable, dotted, lower case: `text.upper`. A host's settings refer to actions by it, so it never changes.
    id: []const u8,
    group: Group,
    /// Short, for a menu or a which-key list.
    label: []const u8,
    /// One sentence, for a palette.
    description: []const u8,
    command: core.Command,
};

pub const catalog = [_]Action{
    // move
    .{ .id = "move.left", .group = .move, .label = "Move left", .description = "Move every caret one character left.", .command = .{ .move = .left } },
    .{ .id = "move.right", .group = .move, .label = "Move right", .description = "Move every caret one character right.", .command = .{ .move = .right } },
    .{ .id = "move.up", .group = .move, .label = "Move up", .description = "Move every caret one line up.", .command = .{ .move = .{ .lines = -1 } } },
    .{ .id = "move.down", .group = .move, .label = "Move down", .description = "Move every caret one line down.", .command = .{ .move = .{ .lines = 1 } } },
    .{ .id = "move.page_up", .group = .move, .label = "Page up", .description = "Move every caret up by a screenful.", .command = .{ .move = .page_up } },
    .{ .id = "move.page_down", .group = .move, .label = "Page down", .description = "Move every caret down by a screenful.", .command = .{ .move = .page_down } },
    .{ .id = "move.line_start", .group = .move, .label = "Start of line", .description = "Move every caret to the start of its line.", .command = .{ .move = .line_start } },
    .{ .id = "move.line_end", .group = .move, .label = "End of line", .description = "Move every caret to the end of its line.", .command = .{ .move = .line_end } },

    .{ .id = "move.word_left", .group = .move, .label = "Word left", .description = "Move every caret to the start of the word before it.", .command = .{ .move = .word_left } },
    .{ .id = "move.word_right", .group = .move, .label = "Word right", .description = "Move every caret to the end of the next word.", .command = .{ .move = .word_right } },
    .{ .id = "move.doc_start", .group = .move, .label = "Start of text", .description = "Move to the very start of the text.", .command = .{ .move = .doc_start } },
    .{ .id = "move.doc_end", .group = .move, .label = "End of text", .description = "Move to the very end of the text.", .command = .{ .move = .doc_end } },

    // select
    .{ .id = "select.left", .group = .select, .label = "Extend left", .description = "Extend every selection one character left.", .command = .{ .extend = .left } },
    .{ .id = "select.right", .group = .select, .label = "Extend right", .description = "Extend every selection one character right.", .command = .{ .extend = .right } },
    .{ .id = "select.up", .group = .select, .label = "Extend up", .description = "Extend every selection one line up.", .command = .{ .extend = .{ .lines = -1 } } },
    .{ .id = "select.down", .group = .select, .label = "Extend down", .description = "Extend every selection one line down.", .command = .{ .extend = .{ .lines = 1 } } },
    .{ .id = "select.page_up", .group = .select, .label = "Extend page up", .description = "Extend every selection up by a screenful.", .command = .{ .extend = .page_up } },
    .{ .id = "select.page_down", .group = .select, .label = "Extend page down", .description = "Extend every selection down by a screenful.", .command = .{ .extend = .page_down } },
    .{ .id = "select.line_start", .group = .select, .label = "Extend to line start", .description = "Extend every selection to the start of its line.", .command = .{ .extend = .line_start } },
    .{ .id = "select.line_end", .group = .select, .label = "Extend to line end", .description = "Extend every selection to the end of its line.", .command = .{ .extend = .line_end } },
    .{ .id = "select.word_left", .group = .select, .label = "Extend word left", .description = "Extend every selection to the start of the word before it.", .command = .{ .extend = .word_left } },
    .{ .id = "select.word_right", .group = .select, .label = "Extend word right", .description = "Extend every selection to the end of the next word.", .command = .{ .extend = .word_right } },
    .{ .id = "select.doc_start", .group = .select, .label = "Extend to text start", .description = "Extend every selection to the very start of the text.", .command = .{ .extend = .doc_start } },
    .{ .id = "select.doc_end", .group = .select, .label = "Extend to text end", .description = "Extend every selection to the very end of the text.", .command = .{ .extend = .doc_end } },
    .{ .id = "select.all", .group = .select, .label = "Select all", .description = "Select the whole text.", .command = .select_all },
    .{ .id = "select.toggle_mode", .group = .select, .label = "Selection mode", .description = "Toggle selection mode: moves extend the selection until it is turned off.", .command = .toggle_selecting },

    // structure
    .{ .id = "move.pair", .group = .move, .label = "Go to matching bracket", .description = "Move each caret next to a bracket or a quote to its partner, on the same side of it.", .command = .goto_pair },
    .{ .id = "select.pair", .group = .select, .label = "Select bracket pair", .description = "Select from a bracket or a quote next to each caret to its partner, both included.", .command = .select_pair },
    .{ .id = "select.expand", .group = .select, .label = "Expand selection", .description = "Grow each selection to the next larger piece of the syntax tree.", .command = .expand_selection },
    .{ .id = "select.shrink", .group = .select, .label = "Shrink selection", .description = "Undo the last expansion of the selection.", .command = .shrink_selection },

    // cursor
    .{ .id = "cursor.add_above", .group = .cursor, .label = "Add caret above", .description = "Add a caret on the line above the newest one.", .command = .add_cursor_above },
    .{ .id = "cursor.add_below", .group = .cursor, .label = "Add caret below", .description = "Add a caret on the line below the newest one.", .command = .add_cursor_below },
    .{ .id = "cursor.collapse", .group = .cursor, .label = "Collapse to one caret", .description = "Keep only the newest caret and clear the selection.", .command = .collapse },

    // edit
    .{ .id = "edit.newline", .group = .edit, .label = "New line", .description = "Break the line at every caret.", .command = .newline },
    .{ .id = "edit.tab", .group = .edit, .label = "Insert tab", .description = "Insert a tab's worth of spaces at every caret.", .command = .tab },
    .{ .id = "edit.delete_back", .group = .edit, .label = "Delete backward", .description = "Delete the character before every caret, or the selection.", .command = .delete_back },
    .{ .id = "edit.delete_forward", .group = .edit, .label = "Delete forward", .description = "Delete the character after every caret, or the selection.", .command = .delete_forward },
    .{ .id = "edit.delete_word_back", .group = .edit, .label = "Delete word backward", .description = "Delete back to the start of the word before every caret, or the selection.", .command = .delete_word_back },
    .{ .id = "edit.delete_word_forward", .group = .edit, .label = "Delete word forward", .description = "Delete forward to the end of the next word after every caret, or the selection.", .command = .delete_word_forward },
    .{ .id = "edit.duplicate_lines", .group = .edit, .label = "Duplicate lines", .description = "Copy the lines the carets touch below them.", .command = .duplicate_lines },
    .{ .id = "edit.delete_lines", .group = .edit, .label = "Delete lines", .description = "Remove the lines the carets touch.", .command = .delete_lines },
    .{ .id = "edit.move_lines_up", .group = .edit, .label = "Move lines up", .description = "Swap the lines the carets touch with the line above.", .command = .move_lines_up },
    .{ .id = "edit.move_lines_down", .group = .edit, .label = "Move lines down", .description = "Swap the lines the carets touch with the line below.", .command = .move_lines_down },
    .{ .id = "edit.indent", .group = .edit, .label = "Indent lines", .description = "Put a tab's worth of spaces at the start of the lines the carets touch.", .command = .indent },
    .{ .id = "edit.outdent", .group = .edit, .label = "Outdent lines", .description = "Take one level of indentation off the lines the carets touch.", .command = .outdent },
    .{ .id = "vcs.revert_hunk", .group = .vcs, .label = "Revert change", .description = "Put the committed lines back over the changed stretch the caret is in (one undo step).", .command = .vcs_revert_hunk },
    // user markers
    .{ .id = "mark.toggle", .group = .mark, .label = "Toggle mark", .description = "Put a mark on the caret's line, or take it off.", .command = .mark_toggle },
    .{ .id = "mark.next", .group = .mark, .label = "Next mark", .description = "Go to the next mark of the project.", .command = .mark_next },
    .{ .id = "mark.previous", .group = .mark, .label = "Previous mark", .description = "Go to the previous mark of the project.", .command = .mark_previous },
    .{ .id = "mark.clear_file", .group = .mark, .label = "Clear marks in this file", .description = "Take off every mark of the current file.", .command = .mark_clear_file },
    .{ .id = "vcs.next_change", .group = .vcs, .label = "Next change", .description = "Go to the next changed stretch of lines against the last commit.", .command = .vcs_next_change },
    .{ .id = "vcs.previous_change", .group = .vcs, .label = "Previous change", .description = "Go to the previous changed stretch of lines against the last commit.", .command = .vcs_previous_change },
    .{ .id = "edit.toggle_comment", .group = .edit, .label = "Toggle comment", .description = "Comment or uncomment the lines the carets touch.", .command = .toggle_comment },
    .{ .id = "edit.delete_selection", .group = .edit, .label = "Delete selection", .description = "Delete what is selected; carets that select nothing are left alone.", .command = .delete_selection },

    // text tools
    .{ .id = "text.upper", .group = .text, .label = "Upper case", .description = "Change the selected text to upper case.", .command = .{ .change_case = .upper } },
    .{ .id = "text.lower", .group = .text, .label = "Lower case", .description = "Change the selected text to lower case.", .command = .{ .change_case = .lower } },
    .{ .id = "text.title", .group = .text, .label = "Title case", .description = "Change the selected text to title case.", .command = .{ .change_case = .title } },
    .{ .id = "text.trim_trailing", .group = .text, .label = "Trim trailing spaces", .description = "Remove trailing spaces and tabs from every line a selection touches.", .command = .trim_trailing },
    .{ .id = "text.sort_asc", .group = .text, .label = "Sort lines ascending", .description = "Sort the lines each selection spans, A to Z.", .command = .{ .sort_lines = .{} } },
    .{ .id = "text.sort_desc", .group = .text, .label = "Sort lines descending", .description = "Sort the lines each selection spans, Z to A.", .command = .{ .sort_lines = .{ .descending = true } } },
    .{ .id = "text.sequence_numbers", .group = .text, .label = "Number sequence", .description = "Write 1, 2, 3, ... at the carets, top to bottom.", .command = .{ .insert_sequence = .{} } },
    .{ .id = "text.sequence_letters", .group = .text, .label = "Letter sequence", .description = "Write A, B, C, ... at the carets, top to bottom.", .command = .{ .insert_sequence = .{ .kind = .letters_upper } } },

    // history
    .{ .id = "history.undo", .group = .history, .label = "Undo", .description = "Undo the last change, at every caret it touched.", .command = .undo },
    .{ .id = "history.redo", .group = .history, .label = "Redo", .description = "Redo the change that was undone.", .command = .redo },

    // buffers
    .{ .id = "buffer.new", .group = .buffer, .label = "New buffer", .description = "Open a new, empty buffer.", .command = .{ .buffer = .new } },
    .{ .id = "buffer.close", .group = .buffer, .label = "Close buffer", .description = "Close the current buffer; the last one is replaced by an empty one.", .command = .{ .buffer = .close } },
    .{ .id = "buffer.next", .group = .buffer, .label = "Next buffer", .description = "Switch to the next buffer, in the order they were opened.", .command = .{ .buffer = .next } },
    .{ .id = "buffer.previous", .group = .buffer, .label = "Previous buffer", .description = "Switch to the previous buffer, in the order they were opened.", .command = .{ .buffer = .previous } },
    .{ .id = "view.split", .group = .buffer, .label = "Split view", .description = "Show the current buffer in a new view, a copy of this one, which takes the focus.", .command = .{ .view = .split } },
    .{ .id = "view.close", .group = .buffer, .label = "Close view", .description = "Close the focused view; the buffer stays open.", .command = .{ .view = .close } },
    .{ .id = "view.next", .group = .buffer, .label = "Next view", .description = "Give the focus to the next view, in the order they were made.", .command = .{ .view = .next } },
    .{ .id = "view.previous", .group = .buffer, .label = "Previous view", .description = "Give the focus to the previous view, in the order they were made.", .command = .{ .view = .previous } },

    // files (on a Runtime)
    .{ .id = "file.save", .group = .file, .label = "Save", .description = "Write the current buffer to its file; refuses if the file changed on disk.", .command = .{ .file = .save } },
    .{ .id = "file.save_overwrite", .group = .file, .label = "Save over changes on disk", .description = "Write the current buffer even though the file changed on disk.", .command = .{ .file = .save_overwrite } },
    .{ .id = "file.reload", .group = .file, .label = "Reload from disk", .description = "Read the file again, if the buffer has no unsaved changes.", .command = .{ .file = .reload } },
    .{ .id = "file.open_settings", .group = .file, .label = "Open settings file", .description = "Open settings.zon, creating it with every setting as a commented example if it is not there; changes apply after a restart.", .command = .{ .file = .open_settings } },
    .{ .id = "file.save_all", .group = .file, .label = "Save all", .description = "Write every buffer that has a file and unsaved changes.", .command = .{ .file = .save_all } },
    .{ .id = "file.revert", .group = .file, .label = "Discard changes and reload", .description = "Read the file again, throwing away unsaved changes.", .command = .{ .file = .revert } },

    // search (the query and the replacement text come from the moment, so they are not here)
    .{ .id = "search.next", .group = .search, .label = "Next match", .description = "Select the next match of the search, wrapping around.", .command = .search_next },
    .{ .id = "search.previous", .group = .search, .label = "Previous match", .description = "Select the previous match of the search, wrapping around.", .command = .search_previous },
    .{ .id = "search.clear", .group = .search, .label = "Clear search", .description = "Forget the search and stop highlighting its matches.", .command = .search_clear },

    // the completion list (what is in it comes from the language server; moving in it and putting one in do not need an argument)
    .{ .id = "completion.request", .group = .completion, .label = "Complete", .description = "Ask the language server for completions at the caret.", .command = .complete },
    .{ .id = "completion.next", .group = .completion, .label = "Next completion", .description = "Move down the completion list, wrapping around.", .command = .completion_next },
    .{ .id = "completion.previous", .group = .completion, .label = "Previous completion", .description = "Move up the completion list, wrapping around.", .command = .completion_previous },
    .{ .id = "completion.accept", .group = .completion, .label = "Accept completion", .description = "Put in the selected completion.", .command = .completion_accept },
    .{ .id = "completion.dismiss", .group = .completion, .label = "Dismiss completion", .description = "Close the completion list.", .command = .completion_dismiss },

    // the language server's navigation (the runtime does them)
    .{ .id = "lsp.hover", .group = .language, .label = "Hover", .description = "Show what the language server says about the place under the caret.", .command = .hover },
    .{ .id = "lsp.definition", .group = .language, .label = "Go to definition", .description = "Open where the name under the caret is defined.", .command = .definition },
    .{ .id = "lsp.format", .group = .language, .label = "Format document", .description = "Format the whole file as the language server does; one undo step.", .command = .format },
    .{ .id = "lsp.format_selection", .group = .language, .label = "Format selection", .description = "Format the selected lines as the language server does; one undo step.", .command = .format_selection },
    .{ .id = "lsp.code_actions", .group = .language, .label = "Code actions", .description = "List what the language server can do here (quick fixes, refactorings), to apply one.", .command = .code_actions },
    .{ .id = "lsp.symbols", .group = .language, .label = "Document symbols", .description = "List the functions, types and fields of this file, to open one.", .command = .symbols },
    .{ .id = "lsp.type_definition", .group = .language, .label = "Go to type definition", .description = "Go to where the type of the name under the caret is defined.", .command = .type_definition },
    .{ .id = "lsp.implementations", .group = .language, .label = "Find implementations", .description = "List the places that implement the name under the caret, to open one.", .command = .implementations },
    .{ .id = "lsp.references", .group = .language, .label = "Find references", .description = "List every place the name under the caret is used, to open one.", .command = .references },
    .{ .id = "lsp.back", .group = .language, .label = "Go back", .description = "Return to where the last jump to a definition came from.", .command = .definition_back },
    .{ .id = "file.disk_checks", .group = .file, .label = "Toggle disk checks", .description = "Look at the open files on disk now and then, and read again the ones that changed (on at first; the setting disk_checks says where it starts).", .command = .disk_checks },
    .{ .id = "lsp.auto_complete", .group = .language, .label = "Toggle completion as you type", .description = "Ask for completions while typing (off at first, not remembered).", .command = .auto_complete },

    // debugging (the runtime does them: the program, the breakpoints and the adapter are its)
    .{ .id = "debug.breakpoint", .group = .debug, .label = "Toggle breakpoint", .description = "Set or remove a breakpoint on the caret's line.", .command = .debug_breakpoint },
    .{ .id = "debug.start", .group = .debug, .label = "Start debugging", .description = "Run the program of .lcod/launch.zon under the debugger: the one used last, or the default one.", .command = .debug_start },
    .{ .id = "debug.start_builtin", .group = .debug, .label = "Start debugging with the language's default", .description = "Run the built-in default configuration of this file's language under the debugger, without a launch file.", .command = .debug_start_builtin },
    .{ .id = "debug.create_launch", .group = .debug, .label = "Create launch.zon", .description = "Write .lcod/launch.zon with the default configuration of this file's language (never over a file that is there).", .command = .debug_create_launch },
    .{ .id = "debug.continue", .group = .debug, .label = "Continue", .description = "Run on to the next breakpoint.", .command = .debug_continue },
    .{ .id = "debug.next", .group = .debug, .label = "Step over", .description = "Run to the next line of this function.", .command = .debug_next },
    .{ .id = "debug.step_in", .group = .debug, .label = "Step into", .description = "Run to the first line of the call on this line.", .command = .debug_step_in },
    .{ .id = "debug.step_out", .group = .debug, .label = "Step out", .description = "Run until this function returns.", .command = .debug_step_out },
    .{ .id = "debug.stop", .group = .debug, .label = "Stop debugging", .description = "End the program and the debugging.", .command = .debug_stop },

    // agent (the runtime does them: the process and the thread are its)
    .{ .id = "agent.new_thread", .group = .agent, .label = "New agent thread", .description = "Forget the conversation with the agent and end its process; the next message starts a new one.", .command = .agent_new_thread },
    .{ .id = "agent.cancel", .group = .agent, .label = "Cancel agent turn", .description = "Ask the agent to stop what it is doing.", .command = .agent_cancel },

    // macro
    .{ .id = "macro.record", .group = .macro, .label = "Start recording", .description = "Record the commands that follow.", .command = .record_start },
    .{ .id = "macro.stop", .group = .macro, .label = "Stop recording", .description = "Stop recording.", .command = .record_stop },
    .{ .id = "macro.replay", .group = .macro, .label = "Play recording", .description = "Run the recorded commands again.", .command = .replay },
};

/// The action with this id, or null.
pub fn byId(id: []const u8) ?*const Action {
    for (&catalog) |*a| {
        if (std.mem.eql(u8, a.id, id)) return a;
    }
    return null;
}

/// Commands that take their argument from the moment and so are not in the catalog.
const not_catalogued = [_][]const u8{ "insert", "paste", "scroll_lines", "select_word_at", "select_line_at", "search", "replace_current", "replace_all", "rename", "code_action", "workspace_symbols", "debug_start_with", "debug_inspect", "mark_goto", "mark_remove", "mark_note", "agent_send", "agent_answer", "agent_set_command", "agent_set_model", "agent_connect" };

test "ids are unique, lower case and dotted, with a label and a description" {
    for (catalog, 0..) |a, i| {
        try std.testing.expect(a.label.len > 0);
        try std.testing.expect(a.description.len > 0);
        try std.testing.expect(std.mem.indexOfScalar(u8, a.id, '.') != null);
        for (a.id) |c| try std.testing.expect(std.ascii.isLower(c) or c == '.' or c == '_');
        for (catalog[0..i]) |b| try std.testing.expect(!std.mem.eql(u8, a.id, b.id));
    }
}

test "every command is either in the catalog or named as taking its argument from the moment" {
    inline for (comptime std.meta.fieldNames(core.Command)) |name| {
        var listed = false;
        for (catalog) |a| {
            if (std.mem.eql(u8, @tagName(std.meta.activeTag(a.command)), name)) listed = true;
        }
        for (not_catalogued) |exception| {
            if (std.mem.eql(u8, exception, name)) listed = true;
        }
        if (!listed) {
            std.debug.print("Command.{s} is in neither the catalog nor the exceptions\n", .{name});
            return error.CommandNotCatalogued;
        }
    }
}

test "an action is found by its id" {
    try std.testing.expect(byId("text.upper") != null);
    try std.testing.expectEqualStrings("Upper case", byId("text.upper").?.label);
    try std.testing.expect(byId("text.nope") == null);
}

test "what applies changes with the state of the editor" {
    var ed = try core.Buffer.init(std.testing.allocator);
    defer ed.deinit();
    try ed.load("b\na\nc");
    const upper = byId("text.upper").?.command;
    const sort = byId("text.sort_asc").?.command;
    const undo = byId("history.undo").?.command;
    const redo = byId("history.redo").?.command;
    const collapse = byId("cursor.collapse").?.command;
    const stop = byId("macro.stop").?.command;
    const replay = byId("macro.replay").?.command;

    // a fresh text with a caret: nothing is selected, nothing to undo, nothing recorded
    try std.testing.expect(!ed.available(upper));
    try std.testing.expect(!ed.available(sort));
    try std.testing.expect(!ed.available(undo));
    try std.testing.expect(!ed.available(collapse));
    try std.testing.expect(!ed.available(stop));
    try std.testing.expect(!ed.available(replay));
    try std.testing.expect(ed.available(byId("cursor.add_below").?.command));
    try std.testing.expect(!ed.available(byId("cursor.add_above").?.command)); // already on the first line

    try ed.run(.select_all);
    try std.testing.expect(ed.available(upper));
    try std.testing.expect(ed.available(sort)); // the selection spans lines
    try std.testing.expect(ed.available(collapse));

    try ed.run(sort);
    try std.testing.expect(ed.available(undo));
    try std.testing.expect(!ed.available(redo));
    try ed.run(undo);
    try std.testing.expect(ed.available(redo));

    try ed.run(.record_start);
    try std.testing.expect(ed.available(stop));
    try std.testing.expect(!ed.available(byId("macro.record").?.command));
    try ed.run(.{ .insert = "x" });
    try ed.run(.record_stop);
    try std.testing.expect(ed.available(replay));
}
