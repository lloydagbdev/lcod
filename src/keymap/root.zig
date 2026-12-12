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
/// The tree of panes: where each view is drawn, who is next to whom, split, close, resize, exchange (pure geometry; both editors use it).
pub const panes = @import("panes.zig");
/// What each dock holds: its tabs and the one shown (pure; both editors use it through `Ui`).
pub const dock_tabs = @import("dock_tabs.zig");
/// The debug pane's model: sections, rows, the cursor and what a key does (pure; both editors draw it).
pub const debug_pane = @import("debug_pane.zig");
pub const agent_pane = @import("agent_pane.zig");
pub const diff_pane = @import("diff_pane.zig");
/// The files tree's model: rows, cursor, open folders, git marks (pure; both editors draw it).
pub const files_pane = @import("files_pane.zig");
/// The user's markers, as a list to choose from.
pub const marks = @import("marks.zig");
/// The changed files (git), as a list to choose from.
pub const changed = @import("changed.zig");
pub const Mouse = @import("mouse.zig").Mouse;
/// The direct keys of a host, as data the menus show beside an action: see `shortcuts.zig`.
pub const shortcuts = @import("shortcuts.zig");
pub const Shortcut = shortcuts.Shortcut;
/// What the status bar says, as parts with tones, so both hosts draw the same words.
pub const status = @import("status.zig");
/// Which syntax colours the terminal editor uses: how much is coloured and which hues, as a number.
pub const SyntaxStyle = @import("syntax_style.zig").Style;
pub const syntax_choices = @import("syntax_style.zig").choices;
pub const syntax_table = @import("syntax_style.zig").table;
pub const SyntaxDensity = @import("syntax_style.zig").Density;
/// How many syntax variants there are.
pub const variants_count = @import("syntax_style.zig").variants;
/// The command line both editors share: files to open, `--version`, `--help`, an unknown option.
pub const cli = @import("cli.zig");
/// The words of the list of languages and its health check.
pub const languages = @import("languages.zig");
/// All of that and the logic over it, in one place for the hosts: quit guard, keys for the pickers, the status message.
pub const Ui = @import("ui.zig").Ui;
pub const Review = @import("ui.zig").Review;
pub const ListenControl = @import("ui.zig").ListenControl;
pub const Diff = @import("ui.zig").Diff;

/// What a text-size key or chord asks of the window: the buffer text one pixel bigger, one smaller, or the size of the setting. The terminal has none (the terminal owns its font).
pub const FontAction = enum { bigger, smaller, reset };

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
    /// Replace in files: a prompt for the text to find (with the find bar's options: case, whole word, regex), then one for what to replace it with; the files with
    /// matches are edited in buffers, unsaved (`Runtime.replaceInProject`).
    project_replace,
    /// A list of the diagnostics of every open file (errors first): a list of places, it stays open until Esc.
    diagnostics,
    /// A prompt for a text, then the list of the project's symbols that match it (the language server's `workspace/symbol`).
    workspace_symbols,
    /// The window's text size: the buffer text bigger, smaller, or back to the setting (`Ui.fontRequest`; the terminal says its font is its own).
    font_bigger,
    font_smaller,
    font_reset,
    /// The window's theme: a list of the built-in themes and the theme files (`Ui.showThemePicker`), and a reload of the current one from its file. The terminal says themes are the window's.
    theme_pick,
    theme_reload,
    /// The launch picker (`Alt+K d s`): the configurations of `.lcod/launch.zon`, to start one, or when there is no file what can be made instead (`Ui.showLaunchPicker`).
    launch_pick,
    /// Shows again the last list of places that was shown (search in files, references, diagnostics, symbols, changes, breakpoints), as it was.
    last_places,
    /// The changed hunks of the open files (git), and the breakpoints: lists of places, they stay open until Esc.
    changes,
    breakpoints,
    /// Recently opened files, and recently used root directories (kept between sessions): a choice, Enter closes the list.
    recent_files,
    recent_dirs,
    /// The current file's path onto the clipboard: absolute, or from the root.
    copy_path,
    copy_relative_path,
    /// The files that differ from the last commit (git), to open one.
    changed_files,
    /// The user's marks, to go to one; and a prompt for the note of the mark on the caret's line.
    marks_list,
    mark_note_prompt,
    /// A prompt for the new name of the name under the caret (it starts with the old one); Enter asks the language server to rename it.
    rename,
    /// Syntax colours of the terminal editor: the next density (quiet, rich, none) and the next variant (the hues). The window editor has none.
    syntax_next_density,
    syntax_next_variant,
    /// A picker over every syntax style, with what each colours; the choice is applied when picked.
    syntax_pick,
    /// The list of the languages the editor knows, with the state of each one's server; Enter on one runs its health check (`languages.zig`, `Ui.showLanguages`).
    languages,
    /// Panes (split views): a new pane on that side of the focused one, the focus to the neighbouring pane on that side, and the focused pane trading places
    /// with its neighbour there. The host's layout is `keymap.panes`; the editor's views are the core's (`docs/design-views.md`).
    /// The `Alt+W` mode, and the mode where arrows move the seams (resize). The window and the terminal have both.
    pane_mode,
    pane_resize,
    /// The `Alt+B` mode, one key per buffer command, and the commands that close several buffers (each unsaved one is asked about).
    buffer_mode,
    buffer_close_all,
    buffer_close_others,
    buffer_close_saved,
    pane_split_left,
    pane_split_right,
    pane_split_up,
    pane_split_down,
    pane_focus_left,
    pane_focus_right,
    pane_focus_up,
    pane_focus_down,
    pane_exchange_left,
    pane_exchange_right,
    /// The move mode (`Alt+W m`): arrows choose where the focused pane goes, Enter moves it.
    pane_move,
    /// The window's terminal panes (`docs/design-terminal.md`): open one below the focused pane, and give the focused one every key.
    terminal_open,
    terminal_lock,
    pane_exchange_up,
    pane_exchange_down,
    /// Docks: show or hide the left, right or bottom dock (`Alt+1`, `Alt+2`, `Alt+3`), and send the focused dock's contents to another dock (`Alt+Shift+1/2/3`).
    diff_pane,
    /// The agent pane in the left dock: show it (and give it the focus) or hide it.
    agent_pane,
    /// The files tree (a dock's tab): show it and give it the focus, or hide it.
    files_pane,
    /// The focused dock shows its next / previous tab.
    dock_tab_next,
    dock_tab_previous,
    dock_left,
    dock_right,
    dock_bottom,
    dock_send_left,
    dock_send_right,
    dock_send_bottom,
    /// The listener of the terminal editor (`lcod --listen`): disconnect every peer and refuse new ones, accept them again, and stop listening altogether (the socket
    /// is closed and removed until the editor is started again with `--listen`). In a host that does not listen they say so.
    /// Proposals of agents (`--listen`): show the oldest one waiting, accept it (one undo step, marked as the agent's), reject it.
    /// The agent's model and the agent itself, chosen at runtime (`Alt+K i m` and `Alt+K i a`); the environment (`LCOD_ACP_MODEL`, `LCOD_ACP`) only sets the first ones.
    agent_model,
    agent_program,
    proposal_show,
    proposal_accept,
    proposal_reject,
    listen_drop,
    listen_resume,
    listen_stop,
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
    .{ .key = 'f', .label = "files", .node = .{ .menu = &.{
        .{ .key = 'f', .label = "find file...", .node = .{ .run = .{ .shell = .quick_open } } },
        .{ .key = 'b', .label = "browse files...", .node = .{ .run = .{ .shell = .file_open } } },
        .{ .key = 'p', .label = "open path...", .node = .{ .run = .{ .shell = .file_open_path } } },
        .{ .key = 's', .node = .{ .run = .{ .editor = "file.save" } } },
        .{ .key = 'a', .label = "save as...", .node = .{ .run = .{ .shell = .file_save_as } } },
        .{ .key = 'o', .node = .{ .run = .{ .editor = "file.save_overwrite" } } },
        .{ .key = 'r', .node = .{ .run = .{ .editor = "file.reload" } } },
        .{ .key = 'v', .node = .{ .run = .{ .editor = "file.revert" } } },
        .{ .key = 'c', .node = .{ .run = .{ .editor = "file.open_settings" } } },
        .{ .key = 'l', .node = .{ .run = .{ .editor = "file.save_all" } } },
        .{ .key = 'd', .label = "change root directory...", .node = .{ .run = .{ .shell = .file_set_root } } },
        .{ .key = 'e', .label = "recent files...", .node = .{ .run = .{ .shell = .recent_files } } },
        .{ .key = 't', .label = "recent directories...", .node = .{ .run = .{ .shell = .recent_dirs } } },
        .{ .key = 'y', .label = "copy path", .node = .{ .menu = &.{
            .{ .key = 'p', .label = "full path", .node = .{ .run = .{ .shell = .copy_path } } },
            .{ .key = 'y', .label = "path from the root", .node = .{ .run = .{ .shell = .copy_relative_path } } },
        } } },
        .{ .key = 'x', .label = "files tree", .node = .{ .run = .{ .shell = .files_pane } } },
        .{ .key = 'w', .label = "watch the disk (on/off)", .node = .{ .run = .{ .editor = "file.disk_checks" } } },
    } } },
    .{ .key = 'b', .label = "buffers", .node = .{ .menu = &.{
        .{ .key = 'b', .label = "buffers...", .node = .{ .run = .{ .shell = .buffer_list } } },
        .{ .key = 'n', .node = .{ .run = .{ .editor = "buffer.next" } } },
        .{ .key = 'p', .node = .{ .run = .{ .editor = "buffer.previous" } } },
        .{ .key = 'c', .node = .{ .run = .{ .editor = "buffer.new" } } },
        .{ .key = 'd', .node = .{ .run = .{ .editor = "buffer.close" } } },
        .{ .key = 'a', .label = "close all", .node = .{ .run = .{ .shell = .buffer_close_all } } },
        .{ .key = 'o', .label = "close others", .node = .{ .run = .{ .shell = .buffer_close_others } } },
        .{ .key = 'u', .label = "close saved", .node = .{ .run = .{ .shell = .buffer_close_saved } } },
    } } },
    .{ .key = 'e', .label = "edit", .node = .{ .menu = &.{
        .{ .key = 'c', .label = "copy", .node = .{ .run = .{ .shell = .copy } } },
        .{ .key = 'x', .label = "cut", .node = .{ .run = .{ .shell = .cut } } },
        .{ .key = 'v', .label = "paste", .node = .{ .run = .{ .shell = .paste } } },
        .{ .key = 'd', .node = .{ .run = .{ .editor = "edit.delete_selection" } } },
        .{ .key = 'u', .node = .{ .run = .{ .editor = "history.undo" } } },
        .{ .key = 'r', .node = .{ .run = .{ .editor = "history.redo" } } },
        .{ .key = 'a', .node = .{ .run = .{ .editor = "select.all" } } },
        .{ .key = 'k', .node = .{ .run = .{ .editor = "cursor.collapse" } } },
        .{ .key = 'l', .label = "lines", .node = .{ .menu = &.{
            .{ .key = 'd', .node = .{ .run = .{ .editor = "edit.duplicate_lines" } } },
            .{ .key = 'k', .node = .{ .run = .{ .editor = "edit.delete_lines" } } },
            .{ .key = 'u', .node = .{ .run = .{ .editor = "edit.move_lines_up" } } },
            .{ .key = 'j', .node = .{ .run = .{ .editor = "edit.move_lines_down" } } },
        } } },
        .{ .key = 's', .label = "system clipboard", .node = .{ .menu = &.{
            .{ .key = 'c', .label = "copy to the system clipboard", .node = .{ .run = .{ .shell = .copy_system } } },
            .{ .key = 'x', .label = "cut to the system clipboard", .node = .{ .run = .{ .shell = .cut_system } } },
            .{ .key = 'v', .label = "paste from the system clipboard", .node = .{ .run = .{ .shell = .paste_system } } },
        } } },
    } } },
    .{ .key = 't', .label = "text", .node = .{ .menu = &.{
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
        .{ .key = 'i', .node = .{ .run = .{ .editor = "edit.indent" } } },
        .{ .key = 'o', .node = .{ .run = .{ .editor = "edit.outdent" } } },
        .{ .key = 'm', .node = .{ .run = .{ .editor = "edit.toggle_comment" } } },
    } } },
    .{ .key = 's', .label = "search", .node = .{ .menu = &.{
        .{ .key = 'f', .label = "find...", .node = .{ .run = .{ .shell = .find } } },
        .{ .key = 'n', .node = .{ .run = .{ .editor = "search.next" } } },
        .{ .key = 'p', .node = .{ .run = .{ .editor = "search.previous" } } },
        .{ .key = 'r', .label = "replace...", .node = .{ .run = .{ .shell = .replace } } },
        .{ .key = 'a', .label = "replace all...", .node = .{ .run = .{ .shell = .replace_all } } },
        .{ .key = 'c', .node = .{ .run = .{ .editor = "search.clear" } } },
        .{ .key = 's', .label = "search in files...", .node = .{ .run = .{ .shell = .project_search } } },
        .{ .key = 'e', .label = "replace in files...", .node = .{ .run = .{ .shell = .project_replace } } },
        .{ .key = 'l', .label = "last list of places...", .node = .{ .run = .{ .shell = .last_places } } },
    } } },
    .{ .key = 'g', .label = "go to line...", .node = .{ .run = .{ .shell = .goto_line } } },
    .{ .key = 'l', .label = "language", .node = .{ .menu = &.{
        .{ .key = 'c', .node = .{ .run = .{ .editor = "completion.request" } } },
        .{ .key = 'h', .node = .{ .run = .{ .editor = "lsp.hover" } } },
        .{ .key = 'd', .node = .{ .run = .{ .editor = "lsp.definition" } } },
        .{ .key = 'b', .node = .{ .run = .{ .editor = "lsp.back" } } },
        .{ .key = 'f', .node = .{ .run = .{ .editor = "lsp.format" } } },
        .{ .key = 'v', .node = .{ .run = .{ .editor = "lsp.format_selection" } } },
        .{ .key = 'x', .node = .{ .run = .{ .editor = "lsp.code_actions" } } },
        .{ .key = 'r', .node = .{ .run = .{ .editor = "lsp.references" } } },
        .{ .key = 'n', .label = "rename symbol...", .node = .{ .run = .{ .shell = .rename } } },
        .{ .key = 'a', .node = .{ .run = .{ .editor = "lsp.auto_complete" } } },
        .{ .key = 's', .label = "syntax colours...", .node = .{ .run = .{ .shell = .syntax_pick } } },
        .{ .key = 'l', .label = "languages...", .node = .{ .run = .{ .shell = .languages } } },
        .{ .key = 'e', .label = "diagnostics...", .node = .{ .run = .{ .shell = .diagnostics } } },
        .{ .key = 'o', .node = .{ .run = .{ .editor = "lsp.symbols" } } },
        .{ .key = 'w', .label = "symbols in the project...", .node = .{ .run = .{ .shell = .workspace_symbols } } },
        .{ .key = 'i', .node = .{ .run = .{ .editor = "lsp.implementations" } } },
        .{ .key = 't', .node = .{ .run = .{ .editor = "lsp.type_definition" } } },
    } } },
    .{ .key = 'c', .label = "code", .node = .{ .menu = &.{
        .{ .key = 'b', .node = .{ .run = .{ .editor = "move.pair" } } },
        .{ .key = 's', .node = .{ .run = .{ .editor = "select.pair" } } },
        .{ .key = 'e', .node = .{ .run = .{ .editor = "select.expand" } } },
        .{ .key = 'r', .node = .{ .run = .{ .editor = "select.shrink" } } },
    } } },
    .{ .key = 'd', .label = "debug", .node = .{ .menu = &.{
        .{ .key = 'b', .node = .{ .run = .{ .editor = "debug.breakpoint" } } },
        .{ .key = 's', .label = "launch...", .node = .{ .run = .{ .shell = .launch_pick } } },
        .{ .key = 'r', .node = .{ .run = .{ .editor = "debug.start" } } },
        .{ .key = 'c', .node = .{ .run = .{ .editor = "debug.continue" } } },
        .{ .key = 'n', .node = .{ .run = .{ .editor = "debug.next" } } },
        .{ .key = 'i', .node = .{ .run = .{ .editor = "debug.step_in" } } },
        .{ .key = 'o', .node = .{ .run = .{ .editor = "debug.step_out" } } },
        .{ .key = 'x', .node = .{ .run = .{ .editor = "debug.stop" } } },
        .{ .key = 'l', .label = "breakpoints...", .node = .{ .run = .{ .shell = .breakpoints } } },
    } } },
    .{ .key = 'h', .label = "changes (git)", .node = .{ .menu = &.{
        .{ .key = 'n', .node = .{ .run = .{ .editor = "vcs.next_change" } } },
        .{ .key = 'p', .node = .{ .run = .{ .editor = "vcs.previous_change" } } },
        .{ .key = 'r', .node = .{ .run = .{ .editor = "vcs.revert_hunk" } } },
        .{ .key = 'f', .label = "changed files...", .node = .{ .run = .{ .shell = .changed_files } } },
        .{ .key = 'd', .label = "diff view", .node = .{ .run = .{ .shell = .diff_pane } } },
        .{ .key = 'h', .label = "changes...", .node = .{ .run = .{ .shell = .changes } } },
    } } },
    .{ .key = 'm', .label = "marks", .node = .{ .menu = &.{
        .{ .key = 't', .node = .{ .run = .{ .editor = "mark.toggle" } } },
        .{ .key = 'n', .node = .{ .run = .{ .editor = "mark.next" } } },
        .{ .key = 'p', .node = .{ .run = .{ .editor = "mark.previous" } } },
        .{ .key = 'l', .label = "marks...", .node = .{ .run = .{ .shell = .marks_list } } },
        .{ .key = 'e', .label = "note...", .node = .{ .run = .{ .shell = .mark_note_prompt } } },
        .{ .key = 'c', .node = .{ .run = .{ .editor = "mark.clear_file" } } },
    } } },
    .{ .key = 'r', .label = "recording", .node = .{ .menu = &.{
        .{ .key = 'r', .node = .{ .run = .{ .editor = "macro.record" } } },
        .{ .key = 's', .node = .{ .run = .{ .editor = "macro.stop" } } },
        .{ .key = 'p', .node = .{ .run = .{ .editor = "macro.replay" } } },
    } } },
    .{ .key = 'w', .label = "panes", .node = .{ .menu = &.{
        .{ .key = 'h', .label = "split left", .node = .{ .run = .{ .shell = .pane_split_left } } },
        .{ .key = 'j', .label = "split down", .node = .{ .run = .{ .shell = .pane_split_down } } },
        .{ .key = 'k', .label = "split up", .node = .{ .run = .{ .shell = .pane_split_up } } },
        .{ .key = 'l', .label = "split right", .node = .{ .run = .{ .shell = .pane_split_right } } },
        .{ .key = 'f', .label = "focus", .node = .{ .menu = &.{
            .{ .key = 'h', .label = "left", .node = .{ .run = .{ .shell = .pane_focus_left } } },
            .{ .key = 'j', .label = "down", .node = .{ .run = .{ .shell = .pane_focus_down } } },
            .{ .key = 'k', .label = "up", .node = .{ .run = .{ .shell = .pane_focus_up } } },
            .{ .key = 'l', .label = "right", .node = .{ .run = .{ .shell = .pane_focus_right } } },
        } } },
        .{ .key = 'm', .label = "move (exchange)", .node = .{ .menu = &.{
            .{ .key = 'h', .label = "left", .node = .{ .run = .{ .shell = .pane_exchange_left } } },
            .{ .key = 'j', .label = "down", .node = .{ .run = .{ .shell = .pane_exchange_down } } },
            .{ .key = 'k', .label = "up", .node = .{ .run = .{ .shell = .pane_exchange_up } } },
            .{ .key = 'l', .label = "right", .node = .{ .run = .{ .shell = .pane_exchange_right } } },
            .{ .key = 'm', .label = "choose a place...", .node = .{ .run = .{ .shell = .pane_move } } },
        } } },
        .{ .key = 'd', .label = "docks", .node = .{ .menu = &.{
            .{ .key = 'l', .label = "left", .node = .{ .run = .{ .shell = .dock_left } } },
            .{ .key = 'r', .label = "right", .node = .{ .run = .{ .shell = .dock_right } } },
            .{ .key = 'b', .label = "bottom", .node = .{ .run = .{ .shell = .dock_bottom } } },
            .{ .key = 'n', .label = "next tab", .node = .{ .run = .{ .shell = .dock_tab_next } } },
            .{ .key = 'p', .label = "previous tab", .node = .{ .run = .{ .shell = .dock_tab_previous } } },
        } } },
        .{ .key = 'o', .label = "send dock to", .node = .{ .menu = &.{
            .{ .key = 'l', .label = "left", .node = .{ .run = .{ .shell = .dock_send_left } } },
            .{ .key = 'r', .label = "right", .node = .{ .run = .{ .shell = .dock_send_right } } },
            .{ .key = 'b', .label = "bottom", .node = .{ .run = .{ .shell = .dock_send_bottom } } },
        } } },
        .{ .key = 's', .label = "resize", .node = .{ .run = .{ .shell = .pane_resize } } },
        .{ .key = 't', .label = "terminal (window)", .node = .{ .run = .{ .shell = .terminal_open } } },
        .{ .key = 'i', .label = "lock terminal input", .node = .{ .run = .{ .shell = .terminal_lock } } },
        .{ .key = 'c', .node = .{ .run = .{ .editor = "view.close" } } },
        .{ .key = 'n', .node = .{ .run = .{ .editor = "view.next" } } },
        .{ .key = 'p', .node = .{ .run = .{ .editor = "view.previous" } } },
    } } },
    .{ .key = 'a', .label = "appearance (window)", .node = .{ .menu = &.{
        .{ .key = 'i', .label = "bigger text", .node = .{ .run = .{ .shell = .font_bigger } } },
        .{ .key = 'o', .label = "smaller text", .node = .{ .run = .{ .shell = .font_smaller } } },
        .{ .key = 'r', .label = "reset text size", .node = .{ .run = .{ .shell = .font_reset } } },
        .{ .key = 't', .label = "themes...", .node = .{ .run = .{ .shell = .theme_pick } } },
        .{ .key = 'l', .label = "reload theme", .node = .{ .run = .{ .shell = .theme_reload } } },
    } } },
    .{ .key = 'i', .label = "agent", .node = .{ .menu = &.{
        .{ .key = 'o', .label = "open or hide the agent pane", .node = .{ .run = .{ .shell = .agent_pane } } },
        .{ .key = 'c', .node = .{ .run = .{ .editor = "agent.cancel" } } },
        .{ .key = 'n', .node = .{ .run = .{ .editor = "agent.new_thread" } } },
        .{ .key = 'm', .label = "choose the agent's model", .node = .{ .run = .{ .shell = .agent_model } } },
        .{ .key = 'a', .label = "choose the agent", .node = .{ .run = .{ .shell = .agent_program } } },
        .{ .key = 'v', .label = "review the oldest proposal of an agent", .node = .{ .run = .{ .shell = .proposal_show } } },
        .{ .key = 'y', .label = "accept that proposal", .node = .{ .run = .{ .shell = .proposal_accept } } },
        .{ .key = 'x', .label = "reject that proposal", .node = .{ .run = .{ .shell = .proposal_reject } } },
        .{ .key = 'd', .label = "disconnect every peer and refuse new ones", .node = .{ .run = .{ .shell = .listen_drop } } },
        .{ .key = 'r', .label = "let agents connect again", .node = .{ .run = .{ .shell = .listen_resume } } },
        .{ .key = 's', .label = "stop listening", .node = .{ .run = .{ .shell = .listen_stop } } },
    } } },
    .{ .key = 'v', .node = .{ .run = .{ .editor = "select.toggle_mode" } } },
    .{ .key = 'p', .label = "command palette", .node = .{ .run = .{ .shell = .palette } } },
    .{ .key = 'q', .label = "quit", .node = .{ .run = .{ .shell = .quit } } },
};

/// The words for a shell action in the palette (and anywhere a name is wanted).
pub fn shellLabel(s: Shell) []const u8 {
    return switch (s) {
        .quit => "Quit",
        .buffer_list => "Buffers...",
        .file_open => "Browse files...",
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
        .quick_open => "Find file...",
        .goto_line => "Go to line...",
        .project_search => "Search in files...",
        .rename => "Rename symbol...",
        .diagnostics => "Diagnostics...",
        .last_places => "Last list of places...",
        .launch_pick => "Launch configurations...",
        .theme_pick => "Themes...",
        .theme_reload => "Reload theme",
        .font_bigger => "Bigger text",
        .font_smaller => "Smaller text",
        .font_reset => "Reset text size",
        .workspace_symbols => "Symbols in the project...",
        .changes => "Changes...",
        .breakpoints => "Breakpoints...",
        .recent_files => "Recent files...",
        .changed_files => "Changed files...",
        .marks_list => "Marks...",
        .mark_note_prompt => "Mark note...",
        .recent_dirs => "Recent directories...",
        .copy_path => "Copy file path",
        .copy_relative_path => "Copy file relative path",
        .project_replace => "Replace in files...",
        .syntax_next_density => "Syntax colours: next density",
        .syntax_next_variant => "Syntax colours: next variant",
        .syntax_pick => "Syntax colours...",
        .languages => "Languages...",
        .buffer_mode => "Buffer mode",
        .buffer_close_all => "Close all buffers",
        .buffer_close_others => "Close other buffers",
        .buffer_close_saved => "Close saved buffers",
        .pane_mode => "Pane mode",
        .pane_resize => "Resize panes",
        .pane_split_left => "Split pane left",
        .pane_split_right => "Split pane right",
        .pane_split_up => "Split pane up",
        .pane_split_down => "Split pane down",
        .diff_pane => "Diff view",
        .agent_pane => "Agent pane",
        .files_pane => "Files tree",
        .dock_tab_next => "Next dock tab",
        .dock_tab_previous => "Previous dock tab",
        .terminal_open => "Open terminal",
        .terminal_lock => "Lock terminal input",
        .dock_left => "Left dock",
        .dock_right => "Right dock",
        .dock_bottom => "Bottom dock",
        .dock_send_left => "Send dock to the left",
        .dock_send_right => "Send dock to the right",
        .dock_send_bottom => "Send dock to the bottom",
        .pane_focus_left => "Focus pane left",
        .pane_focus_right => "Focus pane right",
        .pane_focus_up => "Focus pane up",
        .pane_focus_down => "Focus pane down",
        .pane_move => "Move pane...",
        .pane_exchange_left => "Exchange pane left",
        .pane_exchange_right => "Exchange pane right",
        .pane_exchange_up => "Exchange pane up",
        .pane_exchange_down => "Exchange pane down",
        .agent_model => "Choose the agent's model",
        .agent_program => "Choose the agent",
        .proposal_show => "Review an agent's proposal",
        .proposal_accept => "Accept an agent's proposal",
        .proposal_reject => "Reject an agent's proposal",
        .listen_drop => "Disconnect agents and other peers",
        .listen_resume => "Let agents connect again",
        .listen_stop => "Stop listening for agents",
    };
}

/// One sentence for what a shell action does, for the which-key list and the palette (the editor's actions have theirs in the catalog).
pub fn shellDescription(s: Shell) []const u8 {
    return switch (s) {
        .copy_path => "Copy the current file's full path.",
        .copy_relative_path => "Copy the current file's path from the root.",
        .pane_move => "Choose where the focused pane goes with the arrows; Enter moves it, Esc leaves it.",
        .terminal_open => "Open a terminal in a new pane below this one (window editor).",
        .terminal_lock => "Give the focused terminal every key, lcod's own included, until Ctrl+Shift+Delete.",
        .quit => "Quit; asks about each unsaved buffer first.",
        .buffer_list => "Show the open buffers in a picker.",
        .file_open => "Open the file picker.",
        .file_open_path => "Ask for a path to open.",
        .file_save_as => "Ask for a file name and save the buffer there.",
        .file_set_root => "Ask for a new root directory.",
        .copy => "Copy the selection to the editor's clipboard.",
        .cut => "Cut the selection to the editor's clipboard.",
        .paste => "Paste the editor's clipboard at the carets.",
        .copy_system => "Copy the selection to the system clipboard (and the editor's).",
        .cut_system => "Cut the selection to the system clipboard (and the editor's).",
        .paste_system => "Paste the system clipboard; the terminal asks for it.",
        .find => "Open the find bar.",
        .replace => "Ask for the replacement of the current match.",
        .replace_all => "Ask for the replacement of every match.",
        .palette => "List every action that applies now.",
        .quick_open => "List the project's files.",
        .goto_line => "Ask for a line and column.",
        .project_search => "Ask for text to find in the project's files.",
        .project_replace => "Ask for a text and its replacement, and replace it in every file of the project (in buffers, unsaved).",
        .workspace_symbols => "Ask for a text and list the symbols of the whole project that match it, to open one.",
        .font_bigger => "Make the text of the buffers one pixel bigger in the window editor (Ctrl+=); the terminal's font is the terminal's.",
        .font_smaller => "Make the text of the buffers one pixel smaller in the window editor (Ctrl+-).",
        .font_reset => "Put the text of the buffers back to the font_size setting in the window editor (Ctrl+0).",
        .theme_pick => "List the window's themes (the built-in dark and light, and the files of the themes folder next to the settings file) and switch to one.",
        .theme_reload => "Read the current theme again, from its file when it is one (to see a change of a theme file without restarting).",
        .launch_pick => "List the launch configurations of .lcod/launch.zon to start one; with no file, offer to create one for this file's language or to run the language's default.",
        .last_places => "Show again the last list of places (search in files, references, diagnostics, ...), without searching again.",
        .changes => "List the changed hunks of the open files against the last commit, to open one.",
        .breakpoints => "List the breakpoints of the open files, to open one.",
        .diagnostics => "List the language server's errors, warnings and hints of every open file, errors first, to open one.",
        .recent_files => "List the files opened recently, most recent first, to open one.",
        .changed_files => "List the files that differ from the last commit (git status), to open one.",
        .marks_list => "List the marks of the project, to go to one.",
        .mark_note_prompt => "Write the note of the mark on the caret's line (the mark is made when there is none).",
        .recent_dirs => "List the root directories used recently, most recent first, to make one the root.",
        .rename => "Ask for a new name for the name under the caret and rename it everywhere, as the language server does.",
        .syntax_next_density => "Cycle how much the terminal editor colours: quiet, rich, none.",
        .syntax_next_variant => "Cycle which hues the terminal editor uses for syntax: variants 1 to 6.",
        .languages => "List the languages with the state of their servers; Tab on one offers its health check, and to copy the server command or how to install it.",
        .syntax_pick => "Pick how much the terminal editor colours and which hues, from a list that says what each colours.",
        .buffer_mode => "Buffer commands, one key each: close, close all or others, save, step through them.",
        .buffer_close_all => "Close every buffer, asking about each unsaved one; an empty buffer is left.",
        .buffer_close_others => "Close every buffer but this one, asking about each unsaved one.",
        .buffer_close_saved => "Close every buffer that has no unsaved changes.",
        .pane_mode => "Pane commands, one key each: an arrow splits that way, w closes, s resizes, Shift+arrow moves, Esc cancels.",
        .pane_resize => "Resize the panes: arrows move the focused pane's edges, Esc ends. The mouse drags a seam.",
        .pane_split_left => "Show the current buffer in a new pane on the left of this one.",
        .pane_split_right => "Show the current buffer in a new pane on the right of this one.",
        .pane_split_up => "Show the current buffer in a new pane on the up of this one.",
        .pane_split_down => "Show the current buffer in a new pane on the down of this one.",
        .diff_pane => "Show the current file against its last commit in the right dock (hunks with context), or hide it. In it: Up/Down, PageUp/PageDown, n and p for the next and previous hunk, Enter goes to the line, r reverts the hunk.",
        .files_pane => "Show the files tree in the left dock and give it the focus, or hide it. Up/Down move, Right opens a folder and Left closes it, Enter opens the file, i shows or hides what git ignores. Files git sees as changed are marked.",
        .dock_tab_next => "The focused dock shows its next tab (with no dock focused, the first open dock with several).",
        .dock_tab_previous => "The focused dock shows its previous tab.",
        .agent_pane => "Show the agent pane in the left dock and give it the focus, or hide it. Type a message and press Enter to send it; Esc stops a running turn. Needs LCOD_ACP to name an agent.",
        .dock_left => "Show the left dock, or hide it when it is shown. A dock is empty until something is put in it.",
        .dock_right => "Show the right dock, or hide it when it is shown. A dock is empty until something is put in it.",
        .dock_bottom => "Show the bottom dock, or hide it when it is shown. A dock is empty until something is put in it.",
        .dock_send_left => "Move what the focused dock holds to the left dock.",
        .dock_send_right => "Move what the focused dock holds to the right dock.",
        .dock_send_bottom => "Move what the focused dock holds to the bottom dock.",
        .pane_focus_left => "Give the focus to the pane on the left of this one.",
        .pane_focus_right => "Give the focus to the pane on the right of this one.",
        .pane_focus_up => "Give the focus to the pane on the up of this one.",
        .pane_focus_down => "Give the focus to the pane on the down of this one.",
        .pane_exchange_left => "Trade places with the pane on the left of this one.",
        .pane_exchange_right => "Trade places with the pane on the right of this one.",
        .pane_exchange_up => "Trade places with the pane on the up of this one.",
        .pane_exchange_down => "Trade places with the pane on the down of this one.",
        .agent_model => "List the models the agent offers and ask it for the one chosen (or type a model id); it changes at once, and is kept for new threads.",
        .agent_program => "Choose which ACP agent runs (opencode, gemini, ... or any command line); the thread starts afresh. The environment's LCOD_ACP is only the one it starts with.",
        .proposal_show => "Say what the oldest pending proposal of an agent would change: who, why, and the first edit. Needs `--listen` or an agent.",
        .proposal_accept => "Apply the oldest pending proposal of an agent as one undo step marked as the agent's. Refused when the text changed under it.",
        .proposal_reject => "Reject the oldest pending proposal of an agent; the agent is told.",
        .listen_drop => "Close the connection of every program that is attached to this editor through `--listen`, and refuse new ones until they are allowed again.",
        .listen_resume => "Accept connections again, after they were refused by disconnecting the agents.",
        .listen_stop => "Stop listening: close the socket and remove it, until the editor is started again with `--listen`.",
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

pub fn sameBinding(a: Binding, b: Binding) bool {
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
    /// What follows the leader: `root`, or that tree with the user's chords merged in (`Ui.applyBindings`).
    tree: []const Entry = root,
    /// The menu at each depth; `stack[0]` is `tree`.
    stack: [max_depth][]const Entry = undefined,
    /// The keys pressed after the leader, for the header of the which-key list.
    pressed: [max_depth]u8 = undefined,
    depth: usize = 0,
    /// The selected row of the menu at each depth: an index into that menu's entries. A menu is entered with its first row selected; going
    /// back to a menu finds the row that was selected when it was left (the one that was entered).
    selected: [max_depth]usize = @splat(0),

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
        c.stack[0] = c.tree;
        c.depth = 1;
        c.selected[0] = 0;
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

    /// The menu entered at `level` (0 is the first after the leader); `level` is below `path().len`.
    pub fn entered(c: *const Chord, level: usize) Entry {
        return c.stack[level][c.selected[level]];
    }

    /// The selected row of the current menu: an index into `entries()`.
    pub fn selection(c: *const Chord) usize {
        if (c.depth == 0) return 0;
        return c.selected[c.depth - 1];
    }

    /// Moves the selection by `delta` rows, wrapping round the ends of the menu (Up on the first row selects the last).
    pub fn move(c: *Chord, delta: isize) void {
        if (c.depth == 0) return;
        const len = c.entries().len;
        if (len == 0) return;
        const rows: isize = @intCast(len);
        const current: isize = @intCast(c.selected[c.depth - 1]);
        c.selected[c.depth - 1] = @intCast(@mod(current + delta, rows));
    }

    /// Selects the first row (`last` false) or the last (`last` true).
    pub fn selectEdge(c: *Chord, last: bool) void {
        if (c.depth == 0) return;
        const len = c.entries().len;
        if (len == 0) return;
        c.selected[c.depth - 1] = if (last) len - 1 else 0;
    }

    /// What Enter (`menus_only` false) or Right (`menus_only` true) does to the selected row. A menu is entered (`.pending`, its first row
    /// selected, the row left behind remembered). An action runs, as when its letter is pressed (the chord ends, `.run`), unless
    /// `menus_only`: Right on an action does nothing (`.pending`, the chord goes on). At `max_depth` a menu is not entered (`.pending`).
    pub fn activate(c: *Chord, menus_only: bool) Result {
        if (c.depth == 0) return .cancelled;
        const row = c.selection();
        const entry = c.entries()[row];
        switch (entry.node) {
            .menu => |sub| {
                if (c.depth >= max_depth) return .pending;
                // the row stays selected in this menu, so going back lands on it
                c.pressed[c.depth - 1] = entry.key;
                c.stack[c.depth] = sub;
                c.depth += 1;
                c.selected[c.depth - 1] = 0;
                return .pending;
            },
            .run => |b| {
                if (menus_only) return .pending;
                c.cancel();
                return .{ .run = b };
            },
        }
    }

    /// A letter was pressed.
    pub fn press(c: *Chord, cp: u21) Result {
        const key: u8 = if (cp < 128) std.ascii.toLower(@intCast(cp)) else {
            c.cancel();
            return .cancelled;
        };
        for (c.entries(), 0..) |e, i| {
            if (e.key != key) continue;
            switch (e.node) {
                .menu => |sub| {
                    if (c.depth >= max_depth) break;
                    c.selected[c.depth - 1] = i; // back to this menu lands on the row that was entered
                    c.pressed[c.depth - 1] = key;
                    c.stack[c.depth] = sub;
                    c.depth += 1;
                    c.selected[c.depth - 1] = 0;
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
    try std.testing.expectEqual(Chord.Result.pending, c.press('t'));
    try std.testing.expectEqual(Chord.Result.pending, c.press('c'));
    try std.testing.expectEqualStrings("tc", c.path());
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
    try std.testing.expectEqualStrings("files", labelOf(root[0])); // a menu has its own
    for (root) |e| {
        if (e.key == 'v') try std.testing.expectEqualStrings("Selection mode", labelOf(e)); // an action's comes from the catalog
    }
}

test "the file chords are where the leader's files menu says" {
    var c: Chord = .{};
    c.begin();
    try std.testing.expectEqual(Chord.Result.pending, c.press('f'));
    try std.testing.expectEqual(Shell.file_open, c.press('b').run.shell);
    c.begin();
    _ = c.press('f');
    try std.testing.expectEqualStrings("file.save", c.press('s').run.editor);
}

test "every shell action has a name" {
    inline for (@typeInfo(Shell).@"enum".field_names) |name| {
        try std.testing.expect(shellLabel(@field(Shell, name)).len > 0);
    }
}

test "every shell action has a description, and it is not its label" {
    inline for (@typeInfo(Shell).@"enum".field_names) |name| {
        const s = @field(Shell, name);
        try std.testing.expect(shellDescription(s).len > 10);
        try std.testing.expect(!std.mem.eql(u8, shellDescription(s), shellLabel(s)));
    }
}

test "the chord of a binding is written out, and an action with none has none" {
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("Alt+K q", chordHint(&buf, .{ .shell = .quit }).?);
    try std.testing.expectEqualStrings("Alt+K e u", chordHint(&buf, .{ .editor = "history.undo" }).?);
    try std.testing.expectEqualStrings("Alt+K l c", chordHint(&buf, .{ .editor = "completion.request" }).?);
    try std.testing.expectEqualStrings("Alt+K p", chordHint(&buf, .{ .shell = .palette }).?);
    try std.testing.expectEqualStrings("Alt+K f f", chordHint(&buf, .{ .shell = .quick_open }).?);
    try std.testing.expectEqualStrings("Alt+K g", chordHint(&buf, .{ .shell = .goto_line }).?);
    try std.testing.expect(chordHint(&buf, .{ .editor = "no.such.action" }) == null);
    var tiny: [3]u8 = undefined;
    try std.testing.expect(chordHint(&tiny, .{ .shell = .quit }) == null); // does not fit
}

fn indexOfKey(menu: []const Entry, key: u8) usize {
    for (menu, 0..) |e, i| if (e.key == key) return i;
    unreachable;
}

test "the selection starts on the first row, moves with Up and Down, and wraps round the ends" {
    var c: Chord = .{};
    c.begin();
    try std.testing.expectEqual(@as(usize, 0), c.selection());
    c.move(1);
    try std.testing.expectEqual(@as(usize, 1), c.selection());
    c.move(-1);
    c.move(-1); // Up on the first row: the last
    try std.testing.expectEqual(root.len - 1, c.selection());
    c.move(1); // Down on the last row: the first
    try std.testing.expectEqual(@as(usize, 0), c.selection());
    c.selectEdge(true);
    try std.testing.expectEqual(root.len - 1, c.selection());
    c.selectEdge(false);
    try std.testing.expectEqual(@as(usize, 0), c.selection());
    c.move(@as(isize, @intCast(root.len)) + 2); // more than a lap
    try std.testing.expectEqual(@as(usize, 2), c.selection());
}

test "Enter enters the selected menu or runs the selected action, and Right only enters menus" {
    var c: Chord = .{};
    c.begin();
    c.move(@intCast(indexOfKey(root, 't')));
    try std.testing.expectEqual(Chord.Result.pending, c.activate(true)); // Right: into text
    try std.testing.expectEqualStrings("t", c.path());
    try std.testing.expectEqual(@as(usize, 0), c.selection()); // its first row
    c.move(@intCast(indexOfKey(c.entries(), 't'))); // trim trailing spaces
    try std.testing.expectEqual(Chord.Result.pending, c.activate(true)); // Right on an action: nothing
    try std.testing.expect(c.active());
    try std.testing.expectEqualStrings("t", c.path());
    try std.testing.expectEqualStrings("text.trim_trailing", c.activate(false).run.editor); // Enter: runs it
    try std.testing.expect(!c.active());

    c.begin();
    c.move(@intCast(indexOfKey(root, 'q')));
    try std.testing.expectEqual(Shell.quit, c.activate(false).run.shell); // a shell action too
}

test "going back lands on the row that was entered, however it was entered" {
    var c: Chord = .{};
    c.begin();
    _ = c.press('t'); // by its letter
    c.back();
    try std.testing.expect(c.active());
    try std.testing.expectEqual(indexOfKey(root, 't'), c.selection());

    c.move(-@as(isize, @intCast(c.selection()))); // to the first row, then in with Enter
    c.move(@intCast(indexOfKey(root, 'e')));
    try std.testing.expectEqual(Chord.Result.pending, c.activate(false));
    c.move(2);
    _ = c.activate(false); // the third row of edit is an action: the chord ends
    c.begin();
    try std.testing.expectEqual(@as(usize, 0), c.selection()); // a new chord starts on the first row
}

/// Every chord, by what it runs: an editor action's id, or `shell:` and the shell action's name. This is the user's muscle memory: a change
/// to this table is a change of keys, so it is made on purpose, with the user guide beside it.
const golden = [_]struct { chord: []const u8, runs: []const u8 }{
    .{ .chord = "ff", .runs = "shell:quick_open" },
    .{ .chord = "fb", .runs = "shell:file_open" },
    .{ .chord = "fp", .runs = "shell:file_open_path" },
    .{ .chord = "fs", .runs = "file.save" },
    .{ .chord = "fa", .runs = "shell:file_save_as" },
    .{ .chord = "fo", .runs = "file.save_overwrite" },
    .{ .chord = "fr", .runs = "file.reload" },
    .{ .chord = "fv", .runs = "file.revert" },
    .{ .chord = "fc", .runs = "file.open_settings" },
    .{ .chord = "fl", .runs = "file.save_all" },
    .{ .chord = "fd", .runs = "shell:file_set_root" },
    .{ .chord = "fe", .runs = "shell:recent_files" },
    .{ .chord = "ft", .runs = "shell:recent_dirs" },
    .{ .chord = "fyp", .runs = "shell:copy_path" },
    .{ .chord = "fyy", .runs = "shell:copy_relative_path" },
    .{ .chord = "fw", .runs = "file.disk_checks" },
    .{ .chord = "bb", .runs = "shell:buffer_list" },
    .{ .chord = "bn", .runs = "buffer.next" },
    .{ .chord = "bp", .runs = "buffer.previous" },
    .{ .chord = "bc", .runs = "buffer.new" },
    .{ .chord = "bd", .runs = "buffer.close" },
    .{ .chord = "ec", .runs = "shell:copy" },
    .{ .chord = "ex", .runs = "shell:cut" },
    .{ .chord = "ev", .runs = "shell:paste" },
    .{ .chord = "ed", .runs = "edit.delete_selection" },
    .{ .chord = "eu", .runs = "history.undo" },
    .{ .chord = "er", .runs = "history.redo" },
    .{ .chord = "ea", .runs = "select.all" },
    .{ .chord = "ek", .runs = "cursor.collapse" },
    .{ .chord = "eld", .runs = "edit.duplicate_lines" },
    .{ .chord = "elk", .runs = "edit.delete_lines" },
    .{ .chord = "elu", .runs = "edit.move_lines_up" },
    .{ .chord = "elj", .runs = "edit.move_lines_down" },
    .{ .chord = "esc", .runs = "shell:copy_system" },
    .{ .chord = "esx", .runs = "shell:cut_system" },
    .{ .chord = "esv", .runs = "shell:paste_system" },
    .{ .chord = "tcu", .runs = "text.upper" },
    .{ .chord = "tcl", .runs = "text.lower" },
    .{ .chord = "tct", .runs = "text.title" },
    .{ .chord = "tsa", .runs = "text.sort_asc" },
    .{ .chord = "tsd", .runs = "text.sort_desc" },
    .{ .chord = "tnn", .runs = "text.sequence_numbers" },
    .{ .chord = "tnl", .runs = "text.sequence_letters" },
    .{ .chord = "tt", .runs = "text.trim_trailing" },
    .{ .chord = "ti", .runs = "edit.indent" },
    .{ .chord = "to", .runs = "edit.outdent" },
    .{ .chord = "tm", .runs = "edit.toggle_comment" },
    .{ .chord = "sf", .runs = "shell:find" },
    .{ .chord = "sn", .runs = "search.next" },
    .{ .chord = "sp", .runs = "search.previous" },
    .{ .chord = "sr", .runs = "shell:replace" },
    .{ .chord = "sa", .runs = "shell:replace_all" },
    .{ .chord = "sc", .runs = "search.clear" },
    .{ .chord = "ss", .runs = "shell:project_search" },
    .{ .chord = "g", .runs = "shell:goto_line" },
    .{ .chord = "cb", .runs = "move.pair" },
    .{ .chord = "cs", .runs = "select.pair" },
    .{ .chord = "ce", .runs = "select.expand" },
    .{ .chord = "cr", .runs = "select.shrink" },
    .{ .chord = "ls", .runs = "shell:syntax_pick" },
    .{ .chord = "ll", .runs = "shell:languages" },
    .{ .chord = "lc", .runs = "completion.request" },
    .{ .chord = "lh", .runs = "lsp.hover" },
    .{ .chord = "ld", .runs = "lsp.definition" },
    .{ .chord = "lf", .runs = "lsp.format" },
    .{ .chord = "lx", .runs = "lsp.code_actions" },
    .{ .chord = "lv", .runs = "lsp.format_selection" },
    .{ .chord = "lr", .runs = "lsp.references" },
    .{ .chord = "ln", .runs = "shell:rename" },
    .{ .chord = "se", .runs = "shell:project_replace" },
    .{ .chord = "sl", .runs = "shell:last_places" },
    .{ .chord = "lb", .runs = "lsp.back" },
    .{ .chord = "la", .runs = "lsp.auto_complete" },
    .{ .chord = "le", .runs = "shell:diagnostics" },
    .{ .chord = "hh", .runs = "shell:changes" },
    .{ .chord = "dl", .runs = "shell:breakpoints" },
    .{ .chord = "lo", .runs = "lsp.symbols" },
    .{ .chord = "lw", .runs = "shell:workspace_symbols" },
    .{ .chord = "li", .runs = "lsp.implementations" },
    .{ .chord = "lt", .runs = "lsp.type_definition" },
    .{ .chord = "db", .runs = "debug.breakpoint" },
    .{ .chord = "ai", .runs = "shell:font_bigger" },
    .{ .chord = "ao", .runs = "shell:font_smaller" },
    .{ .chord = "ar", .runs = "shell:font_reset" },
    .{ .chord = "at", .runs = "shell:theme_pick" },
    .{ .chord = "al", .runs = "shell:theme_reload" },
    .{ .chord = "ds", .runs = "shell:launch_pick" },
    .{ .chord = "dr", .runs = "debug.start" },
    .{ .chord = "dc", .runs = "debug.continue" },
    .{ .chord = "dn", .runs = "debug.next" },
    .{ .chord = "di", .runs = "debug.step_in" },
    .{ .chord = "do", .runs = "debug.step_out" },
    .{ .chord = "dx", .runs = "debug.stop" },
    .{ .chord = "hn", .runs = "vcs.next_change" },
    .{ .chord = "hp", .runs = "vcs.previous_change" },
    .{ .chord = "hr", .runs = "vcs.revert_hunk" },
    .{ .chord = "hf", .runs = "shell:changed_files" },
    .{ .chord = "hd", .runs = "shell:diff_pane" },
    .{ .chord = "io", .runs = "shell:agent_pane" },
    .{ .chord = "ic", .runs = "agent.cancel" },
    .{ .chord = "in", .runs = "agent.new_thread" },
    .{ .chord = "mt", .runs = "mark.toggle" },
    .{ .chord = "mn", .runs = "mark.next" },
    .{ .chord = "mp", .runs = "mark.previous" },
    .{ .chord = "ml", .runs = "shell:marks_list" },
    .{ .chord = "me", .runs = "shell:mark_note_prompt" },
    .{ .chord = "mc", .runs = "mark.clear_file" },
    .{ .chord = "rr", .runs = "macro.record" },
    .{ .chord = "rs", .runs = "macro.stop" },
    .{ .chord = "rp", .runs = "macro.replay" },
    .{ .chord = "wh", .runs = "shell:pane_split_left" },
    .{ .chord = "wj", .runs = "shell:pane_split_down" },
    .{ .chord = "wk", .runs = "shell:pane_split_up" },
    .{ .chord = "wl", .runs = "shell:pane_split_right" },
    .{ .chord = "wfh", .runs = "shell:pane_focus_left" },
    .{ .chord = "wfj", .runs = "shell:pane_focus_down" },
    .{ .chord = "wfk", .runs = "shell:pane_focus_up" },
    .{ .chord = "wfl", .runs = "shell:pane_focus_right" },
    .{ .chord = "wmh", .runs = "shell:pane_exchange_left" },
    .{ .chord = "wmj", .runs = "shell:pane_exchange_down" },
    .{ .chord = "im", .runs = "shell:agent_model" },
    .{ .chord = "ia", .runs = "shell:agent_program" },
    .{ .chord = "iv", .runs = "shell:proposal_show" },
    .{ .chord = "iy", .runs = "shell:proposal_accept" },
    .{ .chord = "ix", .runs = "shell:proposal_reject" },
    .{ .chord = "id", .runs = "shell:listen_drop" },
    .{ .chord = "ir", .runs = "shell:listen_resume" },
    .{ .chord = "is", .runs = "shell:listen_stop" },
    .{ .chord = "wmk", .runs = "shell:pane_exchange_up" },
    .{ .chord = "wml", .runs = "shell:pane_exchange_right" },
    .{ .chord = "wmm", .runs = "shell:pane_move" },
    .{ .chord = "wt", .runs = "shell:terminal_open" },
    .{ .chord = "wi", .runs = "shell:terminal_lock" },
    .{ .chord = "wdl", .runs = "shell:dock_left" },
    .{ .chord = "wdr", .runs = "shell:dock_right" },
    .{ .chord = "wdb", .runs = "shell:dock_bottom" },
    .{ .chord = "wdn", .runs = "shell:dock_tab_next" },
    .{ .chord = "wdp", .runs = "shell:dock_tab_previous" },
    .{ .chord = "fx", .runs = "shell:files_pane" },
    .{ .chord = "wol", .runs = "shell:dock_send_left" },
    .{ .chord = "wor", .runs = "shell:dock_send_right" },
    .{ .chord = "wob", .runs = "shell:dock_send_bottom" },
    .{ .chord = "ws", .runs = "shell:pane_resize" },
    .{ .chord = "ba", .runs = "shell:buffer_close_all" },
    .{ .chord = "bo", .runs = "shell:buffer_close_others" },
    .{ .chord = "bu", .runs = "shell:buffer_close_saved" },
    .{ .chord = "wc", .runs = "view.close" },
    .{ .chord = "wn", .runs = "view.next" },
    .{ .chord = "wp", .runs = "view.previous" },
    .{ .chord = "v", .runs = "select.toggle_mode" },
    .{ .chord = "p", .runs = "shell:palette" },
    .{ .chord = "q", .runs = "shell:quit" },
};

/// What a binding is called in `golden`.
fn bindingName(buf: []u8, b: Binding) []const u8 {
    return switch (b) {
        .editor => |id| id,
        .shell => |s| std.fmt.bufPrint(buf, "shell:{s}", .{@tagName(s)}) catch "?",
    };
}

/// Every leaf of `menu` as `"chord runs"`, appended to `out` (each owned by the caller).
fn collect(menu: []const Entry, prefix: []const u8, out: *std.ArrayList([]u8), gpa: std.mem.Allocator) !void {
    for (menu) |e| {
        const chord = try std.fmt.allocPrint(gpa, "{s}{c}", .{ prefix, e.key });
        defer gpa.free(chord);
        switch (e.node) {
            .menu => |sub| try collect(sub, chord, out, gpa),
            .run => |b| {
                var buf: [64]u8 = undefined;
                try out.append(gpa, try std.fmt.allocPrint(gpa, "{s} {s}", .{ chord, bindingName(&buf, b) }));
            },
        }
    }
}

test "the leader tree is exactly the golden chord map, in both directions" {
    const gpa = std.testing.allocator;
    var found: std.ArrayList([]u8) = .empty;
    defer {
        for (found.items) |line| gpa.free(line);
        found.deinit(gpa);
    }
    try collect(root, "", &found, gpa);
    try std.testing.expectEqual(golden.len, found.items.len);
    for (golden) |g| {
        const want = try std.fmt.allocPrint(gpa, "{s} {s}", .{ g.chord, g.runs });
        defer gpa.free(want);
        var seen = false;
        for (found.items) |line| {
            if (std.mem.eql(u8, line, want)) seen = true;
        }
        if (!seen) std.debug.print("missing from the tree: {s}\n", .{want});
        try std.testing.expect(seen);
    }
}

test "the top menu is in this order, and its menus are named" {
    var keys: [32]u8 = undefined;
    for (root, 0..) |e, i| keys[i] = e.key;
    try std.testing.expectEqualStrings("fbetsglcdhmrwaivpq", keys[0..root.len]); // `i` is the agent menu; `a` is the window's appearance menu (text size now, themes later)
    const names = [_]struct { key: u8, label: []const u8 }{
        .{ .key = 'f', .label = "files" },
        .{ .key = 'b', .label = "buffers" },
        .{ .key = 'e', .label = "edit" },
        .{ .key = 't', .label = "text" },
        .{ .key = 's', .label = "search" },
        .{ .key = 'g', .label = "go to line..." },
        .{ .key = 'w', .label = "panes" },
    };
    for (names) |n| {
        for (root) |e| {
            if (e.key == n.key) try std.testing.expectEqualStrings(n.label, labelOf(e));
        }
    }
}

test "every action that was reachable by a chord in 0.0.1a still is" {
    // by catalog id and shell name, from the old tree: it moved, it did not go away
    const old = [_][]const u8{
        "select.toggle_mode",    "text.upper",            "text.lower",           "text.title",       "text.sort_asc",         "text.sort_desc",
        "text.sequence_numbers", "text.sequence_letters", "text.trim_trailing",   "macro.record",     "macro.stop",            "macro.replay",
        "buffer.next",           "buffer.previous",       "buffer.new",           "buffer.close",     "edit.delete_selection", "edit.duplicate_lines",
        "edit.delete_lines",     "edit.move_lines_up",    "edit.move_lines_down", "edit.indent",      "edit.outdent",          "edit.toggle_comment",
        "completion.request",    "lsp.hover",             "lsp.definition",       "lsp.back",         "lsp.auto_complete",     "debug.breakpoint",
        "debug.start",           "debug.continue",        "debug.next",           "debug.step_in",    "debug.step_out",        "debug.stop",
        "vcs.next_change",       "vcs.previous_change",   "search.next",          "search.previous",  "search.clear",          "file.save",
        "file.save_overwrite",   "file.reload",           "file.revert",          "history.undo",     "history.redo",          "select.all",
        "cursor.collapse",       "shell:quit",            "shell:buffer_list",    "shell:copy",       "shell:cut",             "shell:paste",
        "shell:copy_system",     "shell:cut_system",      "shell:paste_system",   "shell:find",       "shell:replace",         "shell:replace_all",
        "shell:goto_line",       "shell:project_search",  "shell:file_open",      "shell:quick_open", "shell:file_open_path",  "shell:file_save_as",
        "shell:file_set_root",   "shell:palette",
    };
    for (old) |name| {
        var seen = false;
        for (golden) |g| {
            if (std.mem.eql(u8, g.runs, name)) seen = true;
        }
        if (!seen) std.debug.print("no chord any more: {s}\n", .{name});
        try std.testing.expect(seen);
    }
}

test {
    _ = @import("syntax_style.zig");
    _ = @import("user_keys.zig");
    _ = @import("picker.zig");
    _ = @import("file_picker.zig");
    _ = @import("prompt.zig");
    _ = @import("clipboard.zig");
    _ = @import("ui.zig");
    _ = @import("recent.zig");
    _ = @import("row_actions.zig");
    _ = @import("guards.zig");
    _ = @import("path_complete.zig");
    _ = @import("fuzzy.zig");
    _ = @import("fold.zig");
    _ = @import("file_info.zig");
    _ = @import("status.zig");
    _ = @import("cli.zig");
    _ = @import("languages.zig");
    _ = @import("goto.zig");
    _ = @import("finder.zig");
    _ = @import("ui_term_panes_test.zig");
    _ = @import("ui_pane_move_test.zig");
    _ = @import("mouse.zig");
    _ = @import("overlay.zig");
    _ = @import("shortcuts.zig");
    _ = @import("hover.zig");
}

test {
    _ = @import("dock_tabs.zig");
    _ = @import("panes_test.zig");
    _ = @import("ui_panes_test.zig");
    _ = @import("ui_docks_test.zig");
    _ = @import("ui_buffers_test.zig");
    _ = @import("docks_extra_test.zig");
    _ = @import("debug_pane_test.zig");
    _ = @import("diff_pane_test.zig");
    _ = @import("files_pane_test.zig");
    _ = @import("ui_tree_test.zig");
    _ = @import("agent_pane_test.zig");
    _ = @import("ui_agent_pane_test.zig");
    _ = @import("changed_test.zig");
    _ = @import("marks_test.zig");
    _ = @import("ui_debug_pane_test.zig");
    _ = @import("ui_diff_pane_test.zig");
}
