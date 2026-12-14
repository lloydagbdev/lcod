//! The editor core: the text, what editing it means, and which part of it a view shows. No window system, no
//! terminal, no drawing, and nothing about how a person drives it or what it looks like: no keys, menus, colors, fonts
//! or pixels. A view is measured in rows of text, not in anything a screen has.
//!
//! A host sees the core as one `Runtime` and the data that goes in and out of it, and nothing else:
//!   in:  `Command` (`Runtime.run`; `Runtime.available` asks whether one would do anything);
//!   out: `Snapshot` (`Runtime.snapshot`: rows, carets, decorations, name and state), `Event` (`Runtime.poll`, `events`),
//!        `BufferInfo` (`Runtime.buffers`), `DirEntry` (`Runtime.listDir`), and the catalog of `actions`.
//! An interface (the desktop editor in `src/desktop/` on gris, the terminal editor in `src/tui/` on libvaxis) maps its own
//! input to commands, tells the editor how big its view is, and draws what it reads. A type from either interface
//! appearing in this file is a leak in the seam, and so is a host naming anything below the `Runtime`: `tests/seam_check.zig`
//! fails when one does.
//!
//! Multiple selections are first-class: the editor always holds N >= 1 selections, every command is written for N, and
//! one command is one undo step however many carets it touched. Commands are data (a union with no callbacks), so they
//! serialize, and recording a macro is storing them.
//!
//! The core is two tiers: the pure one (`Buffer`, `Workspace`, `Snapshot`, `Text`: no I/O, clock or threads) and the
//! `Runtime` above it, which does the files and, later, the language servers and debug adapters. The implementation behind
//! the seams (a flat buffer or a gap buffer, whole-text scans, ASCII-only case mapping, polling for changes) is a
//! placeholder; the seams are what is being shaped, and `conformance.zig` is what any storage has to pass.
const std = @import("std");

// ---- the seam: what a host uses ----

/// The core as a host sees it: `run`, `available`, `snapshot`, `poll`, `events`, `buffers`, `listDir`. See `runtime.zig`.
pub const CodeActionItem = @import("runtime.zig").CodeActionItem;
pub const Runtime = @import("runtime.zig").Runtime;
/// How many theme files the window lists, and the biggest it reads (`Runtime.themeNames`, `readTheme`).
pub const max_theme_files = @import("runtime.zig").max_theme_files;
pub const max_theme_bytes = @import("runtime.zig").max_theme_bytes;
/// What the editor says about its languages and tools (the list of languages and its health check): see `health.zig`.
pub const LanguageHealth = @import("health.zig").LanguageHealth;
/// What the launch picker is built from: `Runtime.launchList`, `launchPlan` (see `launch_info.zig`).
pub const LaunchEntry = @import("launch_info.zig").LaunchEntry;
pub const LaunchList = @import("launch_info.zig").LaunchList;
pub const LaunchPlan = @import("launch_info.zig").LaunchPlan;
/// What the debug pane shows (`Runtime.fillDebugPanel`, see `debug_panel.zig`) and the actions on it (`Command.debug_inspect`).
pub const DebugPanel = @import("debug_panel.zig").Panel;
/// What the agent pane shows (`Runtime.agentPanel`, see `agent_panel.zig`) and the actions on it (`Command.agent_send`).
pub const AgentPanel = @import("agent_panel.zig").Panel;
pub const AgentRow = @import("agent_panel.zig").Row;
pub const AgentAnswer = enum { allow, allow_always, deny };
/// A model the agent offers, as `Runtime.agentModels` lists them: its id (what `agent_set_model` takes), its name (may be empty) and whether it is the one in use.
/// Where the list of models stands (`Runtime.agentModelState`): no agent running, a session opening, the agent's list is in, or the session is open and the agent lists none.
pub const AgentModelState = enum { idle, loading, listed, none };
pub const AgentModel = struct { id: []const u8, name: []const u8, current: bool };
pub const AgentRowKind = @import("agent_panel.zig").RowKind;
pub const DiffView = @import("diff_view.zig").View;
pub const DiffHunk = @import("diff_view.zig").Hunk;
pub const DiffLine = @import("diff_view.zig").Line;
pub const DiffStatus = @import("diff_view.zig").Status;
pub const DebugFrameRow = @import("debug_panel.zig").FrameRow;
pub const DebugThreadRow = @import("debug_panel.zig").ThreadRow;
pub const DebugVariableRow = @import("debug_panel.zig").VariableRow;
pub const DebugWatchRow = @import("debug_panel.zig").WatchRow;
pub const DebugConsoleRow = @import("debug_panel.zig").ConsoleRow;
pub const DebugBreakpointRow = @import("debug_panel.zig").BreakpointRow;

/// An index into the debug pane's breakpoint list and the text to give it (borrowed: the runtime copies what it keeps).
pub const BreakpointText = struct { index: usize, text: []const u8 };

/// What a host asks of the debug session besides moving the program (`Command.debug_inspect`). Strings are borrowed: the runtime copies what it keeps.
pub const DebugInspect = union(enum) {
    /// The host shows the debug pane (true) or stopped showing it: while it does, every stop is inspected (frames, threads, variables, watches), and when it
    /// does not nothing beyond the stop's top frame is asked of the adapter.
    panel: bool,
    /// Looks at frame `index` of the stack: the execution mark and the caret go to it, and the variables are its.
    select_frame: usize,
    /// Makes this thread the one stepping and the stack are about.
    select_thread: i64,
    /// Shows or hides the children of a scope or a variable (by the reference of its row); showing asks for them when they are not known.
    toggle_variable: i64,
    watch_add: []const u8,
    watch_remove: usize,
    /// Evaluates an expression for the debug console.
    eval: []const u8,
    /// Opens breakpoint `index` of the panel's list (`DebugPanel.breakpoints`) and puts the caret on its line. Needs no session.
    goto_breakpoint: usize,
    /// Removes breakpoint `index` of the list (the adapter is told when there is a session). Needs no session.
    remove_breakpoint: usize,
    /// Sets (or, with empty text, clears) the condition of breakpoint `index` of the list; the adapter is told when there is a session. Needs no session.
    breakpoint_condition: BreakpointText,
    /// Sets (or clears) the log message of breakpoint `index`: it becomes a logpoint. Needs no session.
    breakpoint_log: BreakpointText,
    /// A line for the program's standard input (the line break is added). Needs a session whose configuration has `.input`.
    program_input: []const u8,
};
pub const ToolHealth = @import("health.zig").ToolHealth;
pub const ServerState = @import("health.zig").ServerState;
pub const ServerFeatures = @import("health.zig").Features;
pub const CommandSource = @import("health.zig").CommandSource;
/// The longest line a server said that the health report keeps.
pub const said_max = @import("health.zig").said_max;
/// The environment variables that replace a language server (`LCOD_LSP_ZIG`, ...), for a host's `--help`.
pub const server_env_names = @import("syntax").server_env_names;
/// What the runtime reports on its own: a file saved, reloaded, changed under unsaved edits, deleted, a command that failed.
pub const Event = @import("runtime.zig").Event;
pub const DirEntry = @import("runtime.zig").DirEntry;
pub const TreeEntry = @import("runtime_tree.zig").TreeEntry;
pub const SearchHit = @import("runtime_search.zig").Hit;
/// The most recent files and directories kept (`runtime_recent.zig`).
pub const runtime_recent_files_max = @import("runtime_recent.zig").files_max;
pub const runtime_recent_dirs_max = @import("runtime_recent.zig").dirs_max;
pub const SearchHits = @import("runtime_search.zig").Hits;
pub const ReplaceReport = @import("runtime_search.zig").ReplaceReport;
/// The catalog of named actions a host can bind or list: ids, labels, descriptions.
pub const actions = @import("actions.zig");
/// Everything a host needs to paint one frame, in one reusable value that owns what is in it.
pub const Snapshot = @import("snapshot.zig").Snapshot;
pub const Row = @import("snapshot.zig").Row;
/// A file that differs from the last commit (`Runtime.changedFiles`).
pub const ChangedFile = @import("runtime_vcs.zig").ChangedFile;
pub const ChangeStatus = @import("runtime_vcs.zig").ChangeStatus;
/// A user mark as the list shows it (`Runtime.markList`).
pub const ChangeRun = @import("runtime_read.zig").ChangeRun;
pub const MarkAddOutcome = @import("runtime_marks.zig").AddOutcome;
pub const MarkOwner = @import("runtime_marks.zig").Owner;
pub const MarkRemoveOutcome = @import("runtime_marks.zig").RemoveOutcome;
pub const MarkStatusOutcome = @import("runtime_marks.zig").StatusOutcome;
pub const MarkInfo = @import("runtime_marks.zig").MarkInfo;
/// What kind of breakpoint a row has: plain, conditional or a logpoint (`Row.breakpoint_kind`).
pub const BreakpointKind = @import("snapshot.zig").BreakpointKind;
pub const CompletionRow = @import("snapshot.zig").CompletionRow;
pub const DebugState = @import("snapshot.zig").DebugState;
pub const Segment = @import("snapshot.zig").Segment;
/// Splits a snapshot row into stretches that are drawn one way (selected, syntax class, mark).
pub const segments = @import("snapshot.zig").segments;
/// What a picker or a tab bar shows for one open buffer (`Runtime.buffers`).
pub const BufferInfo = @import("workspace.zig").Info;
/// What a peer that is not the user reads of a buffer by its id (`Runtime.readBytes`, `lineSpan`, `positionOf`, `diagnosticsOf`): see `runtime_read.zig`.
pub const EditError = @import("runtime_edit.zig").EditError;
pub const Anchor = @import("runtime_edit.zig").Anchor;
pub const BufferText = @import("runtime_read.zig").BufferText;
pub const LineSpan = @import("runtime_read.zig").LineSpan;
pub const TextPosition = @import("runtime_read.zig").TextPosition;
pub const DiagnosticSeverity = @import("runtime_read.zig").DiagnosticSeverity;
pub const DiagnosticItem = @import("runtime_read.zig").DiagnosticItem;

// ---- below the seam: the editor's own pieces (hosts do not name these) ----

pub const Viewport = @import("viewport.zig").Viewport;
/// Several open buffers: a registry with stable ids, and the commands to move between them. The runtime owns one.
pub const Workspace = @import("workspace.zig").Workspace;
/// What a host needs to know about one shown view (`Workspace.views`).
pub const ViewInfo = @import("workspace.zig").ViewInfo;

// ---- text ----

/// The text and nothing else: the storage seam. `text.zig` has the contract and the flat implementation; `text_chunktree.zig`
/// is the one `Buffer` uses, and `conformance.zig` is what both must pass.
pub const Text = @import("text.zig").Text;
/// The user's settings file: the fields, the parser, where the file is (`Runtime.loadSettings` reads it).
pub const settings = @import("settings.zig");
const decoration = @import("decoration.zig");
pub const Decoration = decoration.Decoration;
pub const DecorationOwner = decoration.Owner;
pub const DecorationKind = decoration.Kind;
pub const SyntaxClass = decoration.Class;
const text_mod = @import("text.zig");
pub const words = @import("words.zig");
const width = @import("width.zig");
pub const search = @import("search.zig");
pub const regex = @import("regex.zig");
pub const completion = @import("completion.zig");
/// A completion as the runtime offers it to a buffer (see `Buffer.offerCompletion`).
pub const CompletionOffer = completion.Offer;
/// How many rows of the completion list a snapshot carries at most.
pub const completion_rows_max = 8;
/// What to look for, how case is treated, and where a search stands: see `search.zig`.
pub const SearchSpec = search.Spec;
pub const CaseMode = search.CaseMode;
pub const SearchStatus = search.Status;
/// Cells a character takes on the screen, and tabs and wide characters in a line: see `width.zig`.
pub const cellWidth = width.cellWidth;
pub const cellOf = width.cellOf;
pub const offsetAtCell = width.offsetAtCell;
pub const expandTabs = width.expandTabs;
pub const dropCells = width.dropCells;
/// The bytes drawn for the character at a byte of a line: U+FFFD for a byte that is not valid UTF-8 or a control, a space for a tab.
pub const shownAt = width.shownAt;
/// For tests, here and in the hosts: the text equals this, with a readable diff when it does not.
pub const expectText = text_mod.expectEqual;
pub const ChunkTreeText = @import("text_chunktree.zig").ChunkTreeText;

// Sections of BufferOf moved out to their own files; each is generic in the buffer type.
const MarksOf = @import("buffer_marks.zig").MarksOf;
const vcs = @import("vcs");
/// What the gutter shows for a line against the committed text (see the `vcs` module).
pub const ChangeMark = vcs.diff.Mark;
const CompletionOf = @import("buffer_completion.zig").CompletionOf;
const SearchOf = @import("buffer_search.zig").SearchOf;
const LinesOf = @import("buffer_lines.zig").LinesOf;

// ---- selections ----

/// A selection: `anchor` stays put, `head` is the end that moves (the caret). Empty when they are equal, which is a plain
/// caret.
pub const Selection = struct {
    anchor: usize,
    head: usize,
    /// The display cell (see `width.zig`: tabs, wide characters) vertical moves aim for, so a short line in between does
    /// not lose it.
    goal_col: usize = 0,

    pub fn start(s: Selection) usize {
        return @min(s.anchor, s.head);
    }

    pub fn end(s: Selection) usize {
        return @max(s.anchor, s.head);
    }

    pub fn isEmpty(s: Selection) bool {
        return s.anchor == s.head;
    }
};

/// A byte range inside one line.
pub const Range = struct { start: usize, end: usize };

/// The most selected ranges or carets `marks` reports for one line; more are dropped (a line cannot show them anyway).
pub const max_marks = 32;

/// What to draw on one line: the selected ranges, the extra carets, and the primary caret. Offsets are bytes from the
/// start of the line, so an interface measures `line[0..offset]` to place them.
pub const Marks = struct {
    ranges: [max_marks]Range = undefined,
    n_ranges: usize = 0,
    carets: [max_marks]usize = undefined,
    n_carets: usize = 0,
    primary: ?usize = null,
    /// A selection runs past the end of the line: its newline is selected too (hosts draw one more cell for it).
    newline: bool = false,

    pub fn selected(m: *const Marks) []const Range {
        return m.ranges[0..m.n_ranges];
    }

    pub fn extraCarets(m: *const Marks) []const usize {
        return m.carets[0..m.n_carets];
    }
};

// ---- commands ----

/// Spaces a `tab` inserts, and the width of a tab stop, until a setting (`settings.zig`) says otherwise: every buffer starts with this as its `tab_width`.
pub const default_tab_width = 4;

/// `tab_width`, a buffer's field, clamped to what `settings.zig` accepts (`tab_width_min` to `tab_width_max`): code that sets the field
/// to another value cannot then overflow the arrays that hold a tab's spaces or make the tab arithmetic divide by zero.
pub fn clampTabWidth(tab_width: u8) usize {
    return std.math.clamp(@as(usize, tab_width), settings.tab_width_min, settings.tab_width_max);
}

/// Where a caret goes. `to` and `to_line_col` (a click) leave one caret; the others act on every selection.
pub const Motion = union(enum) {
    left,
    right,
    /// By logical lines, keeping the column the caret aimed for. Asked to go past the first or the last line from that
    /// line, it goes to the very start or the very end of the text.
    lines: isize,
    /// By the rows the view shows (see `Buffer.setViewSize`), like `lines`.
    page_up,
    page_down,
    line_start,
    line_end,
    /// By words: to the end of the next one (right) or the start of the previous one (left), see `wordRight` and `wordLeft` in `words.zig`.
    word_left,
    word_right,
    /// To the very start and the very end of the text.
    doc_start,
    doc_end,
    /// To a byte offset (on a codepoint boundary, as the `Text` queries return them).
    to: usize,
    /// To `line` at `col` codepoints, clamped to the text (a click).
    to_line_col: struct { line: usize, col: usize },
    /// To `line` at display cell `cell` (see `width.zig`), clamped to the text: what a click is, in a view of cells. Lands
    /// before or after a wide character or a tab according to the half of it that was hit.
    to_line_cell: struct { line: usize, cell: usize },
};

/// What typing one character does at one selection, decided by the runtime (`Buffer.typeWith`).
pub const TypedAction = union(enum) {
    /// The plain insert (a selection is replaced).
    plain,
    /// The electric closer: the base indentation to put before the typed closer.
    dedent: []const u8,
    /// Auto-closing: insert the typed byte and then this closing byte, with the caret between them.
    pair: u8,
    /// Typing over a closer that is already there: insert nothing, the caret goes past the next byte.
    step,
    /// A selection that selects something and an opening bracket or quote was typed: surround it. The typed byte goes before the selection, this
    /// closing byte after it, and the selection stays on the same text (shifted by one byte, same direction).
    wrap: u8,
};

/// How the line Enter starts is indented, for one selection, when the runtime knows better than the text rule (`Buffer.newlineWith`).
pub const IndentHint = union(enum) {
    /// The line's own indentation as far as the caret, and nothing more after a bracket: for a caret in a comment or a string.
    keep,
    /// No indentation: the top level.
    top,
    /// Inside a bracket pair: the leading blanks of the line where the innermost pair around the caret opens (its indentation).
    inside: []const u8,
};

pub const CaseKind = enum { upper, lower, title };

pub const SequenceKind = enum { numbers, letters_upper, letters_lower };

/// What `insert_sequence` writes at each selection, top to bottom: `start`, `start + step`, ... Letters count like a
/// spreadsheet (A, B, ... Z, AA, ...); a value below 1 gives nothing.
pub const Sequence = struct {
    kind: SequenceKind = .numbers,
    start: i64 = 1,
    step: i64 = 1,
};

pub const SortOptions = struct { descending: bool = false };

/// A buffer's stable id: handed out by the `Workspace`, never reused. A host keeps these (in a picker, a tab bar), not
/// pointers.
pub const BufferId = enum(u32) { _ };

/// A view's stable id: a window onto one document with its own carets, scroll and search (`docs/design-views.md`). Handed out by the `Workspace`, never
/// reused. A buffer on its own has one view, `first_view`.
pub const ViewId = enum(u32) { _ };

/// The view a buffer has when it is made.
pub const first_view: ViewId = @fromBackingInt(@intCast(0));

/// The state of a view that does not have the focus: what the `Buffer`'s own fields (`sels`, `primary`, `selecting`, `view`, `search`) hold for the one that does.
/// Edits made through the focused view move these carets (`mapParked`), so a parked view is always consistent with the text.
pub const ParkedView = struct {
    id: ViewId,
    sels: std.ArrayList(Selection) = .empty,
    primary: usize = 0,
    selecting: bool = false,
    view: Viewport = .{},
    /// The search the view had, without its matches (they are found again when the view gets the focus); null when it had none.
    search: ?ParkedSearch = null,
};

pub const ParkedSearch = struct { query: []u8, case: CaseMode, whole_word: bool, regex: bool };

/// Views of the open documents (`docs/design-views.md`). Run on a `Workspace`; a `Buffer` on its own ignores them.
pub const ViewCommand = union(enum) {
    /// A new view of the focused view's document, a copy of it, which takes the focus.
    split,
    /// Closes the focused view; the document stays open. Needs two or more shown views.
    close,
    /// The next and the previous shown view, in the order they were made, round.
    next,
    previous,
    /// The shown view with this id. Not in the catalog: the id comes from the moment, a host's choice of pane.
    focus: ViewId,
};

/// Moving between the open buffers. Run on a `Workspace`; an `Buffer` on its own has no other buffers and ignores them.
pub const BufferCommand = union(enum) {
    /// A new, empty buffer, made the current one.
    new,
    /// Closes the current buffer, and the most recently used of the rest becomes current. The last one is replaced by an
    /// empty buffer: there is always one.
    close,
    next,
    previous,
    /// The buffer with this id. Not in the catalog: the id comes from the moment, a picker's choice.
    switch_to: BufferId,
    /// Closes the buffer with this id, whichever buffer is current (the current one stays current unless it is the one closed: then as `close`). The last buffer is replaced by an
    /// empty one, as in `close`. An id that is not there does nothing. Unsaved changes are not asked about here: a host asks first (the buffer list refuses a buffer that has them).
    /// Not in the catalog: the id comes from the moment, a picker's choice.
    close_id: BufferId,
};

/// Working with files, on a `Runtime` (the layer that does the I/O). A `Workspace` or a `Buffer` on its own has no files
/// and ignores these. Paths are relative to the runtime's root directory, or absolute.
pub const FileCommand = union(enum) {
    /// Opens the file in a buffer, or switches to the buffer that already has it. A path that does not exist opens an
    /// empty buffer that will create the file when saved. Not in the catalog: the path comes from the moment.
    open: []const u8,
    /// Writes the current buffer to its file. If the file changed on disk since it was read, nothing is written and the
    /// buffer is marked as in conflict: see `save_overwrite`.
    save,
    /// Writes the current buffer even though the file changed on disk.
    save_overwrite,
    /// Writes the current buffer to this path, which becomes its file. It refuses a path that already exists.
    save_as: []const u8,
    /// Reads the file again into the current buffer, if the buffer has no unsaved changes.
    reload,
    /// Reads the file again, discarding unsaved changes.
    revert,
    /// Changes the root directory. Open buffers keep their files; their names are recomputed.
    set_root: []const u8,
    /// Opens the user's settings file (`settings.zig`) in a buffer. A file that is not there yet is created first, holding `settings.template` (every setting
    /// as a comment with its default), so the user has something to edit. The settings are read at startup: a change applies after a restart. Fails with
    /// `no_path` when the environment names no place for the file (no `HOME`, `XDG_CONFIG_HOME` or `LCOD_CONFIG`), and when the host did not call
    /// `Runtime.loadSettings` (`--embed`).
    open_settings,
    /// Writes every buffer that has a file and unsaved changes, as `save` does for the current one (a file that changed on disk is not overwritten: it is
    /// left in conflict and reported, as a save does). The runtime's.
    save_all,
};

/// What the editor can be told to do. Data, so a keymap, a menu or a macro is a table or a list of them. After every
/// command but `scroll_lines` the primary caret is brought into view. Each command that changes the text is one undo
/// step, however many selections it touched.
pub const Command = union(enum) {
    /// Move every caret. While `toggle_selecting` is on, this extends instead.
    move: Motion,
    /// Move the head of every selection, keeping the anchor (shift + a move).
    extend: Motion,
    /// Scrolls the view (the wheel) without moving any caret, clamped to the text.
    scroll_lines: isize,
    /// A double click: one caret's selection becomes the word (or the run of blanks or punctuation) under display cell `cell` of `line`
    /// (see `words.wordAt`), with the head at its end. Dragging on from there extends it. Not in the catalog: the place comes from the click.
    select_word_at: struct { line: usize, cell: usize },
    /// A triple click: the selection becomes the whole line, its newline included (the last line has none), head at the end.
    select_line_at: usize,

    /// Typed or pasted text, at every selection (replacing what it selects).
    insert: []const u8,
    /// Inserts pasted text, replacing the selections. With several carets, and as many lines as carets (a trailing newline
    /// does not count as one more), each caret gets its own line; otherwise every caret gets the whole text. `\r\n` becomes
    /// `\n`. One undo step. Where the text comes from (the clipboard) is the host's: not in the catalog.
    paste: []const u8,
    /// Deletes what is selected, leaving carets that select nothing alone: what a cut does after the host has taken the text
    /// (`Runtime.cut` does both).
    delete_selection,
    newline,
    tab,
    delete_back,
    delete_forward,
    /// Delete from the caret back to the start of the word before it (`wordLeft`), or forward to the end of the next one (`wordRight`); a
    /// selection is deleted instead.
    delete_word_back,
    delete_word_forward,
    /// Line operations on the lines the selections touch (a caret touches its own line): copy them below (the carets go to the copy), remove
    /// them whole, swap them with the line above or below, indent them by a tab's worth of spaces, take one level of indent off, and add or
    /// remove the comment prefix (`Buffer.comment_prefix`, empty for a text with none: then there is nothing to toggle).
    duplicate_lines,
    delete_lines,
    move_lines_up,
    move_lines_down,
    indent,
    outdent,
    toggle_comment,
    /// Moves the caret to the first line of the next / the previous changed stretch (a run of lines with the same change mark) of the buffer
    /// against the committed text (`setChangeMarks`), wrapping at the ends of the text. Nothing when the buffer has no marks.
    vcs_next_change,
    vcs_previous_change,
    /// Puts the committed lines back over the changed stretch (hunk) the caret is in: an added stretch is removed, a modified one gets its old lines, a removed one is
    /// inserted again. One undo step; the marks are made again. The runtime's (it holds the committed text): `runtime_vcs.zig`.
    vcs_revert_hunk,

    /// Structure (the runtime's: they need the syntax tree or the text around the caret, see `runtime_pairs.zig` and `runtime_expand.zig`).
    /// Every caret next to a bracket or a quote moves to its partner, keeping which side of the delimiter it was on (inside or outside).
    goto_pair,
    /// Every caret next to a bracket or a quote selects from the opener to the closer, delimiters included.
    select_pair,
    /// Every selection grows to the next larger piece of the syntax tree, and shrinks back, as long as nothing else was done in between.
    expand_selection,
    shrink_selection,

    /// A caret on the line above or below the primary one.
    add_cursor_above,
    add_cursor_below,
    /// Back to the primary caret alone, with nothing selected.
    collapse,
    select_all,
    /// Selection mode: moves extend until it is toggled off.
    toggle_selecting,

    // text tools: each is one command for N selections
    /// The text each non-empty selection covers, in this case (ASCII only for now).
    change_case: CaseKind,
    /// A sequence of numbers or letters, one per selection.
    insert_sequence: Sequence,
    /// Trailing spaces and tabs, on every line a selection touches.
    trim_trailing,
    /// The lines a selection spans, sorted (a selection within one line has nothing to sort).
    sort_lines: SortOptions,

    /// Starts or changes the search of this buffer: the matches of the query (a literal, or a regular expression when
    /// `regex` is set: see `search.zig`) are held, shown as `search` decorations (the current one marked), and the first one
    /// at or after the selection is selected. Called as the query is typed, it is an incremental search. An empty query clears
    /// the search; a pattern that is not valid keeps the search active with no matches and says so. Takes its text from the
    /// moment: not in the catalog.
    search: SearchSpec,
    /// Selects the next match (or the previous), wrapping around.
    search_next,
    search_previous,
    /// Forgets the search and its decorations.
    search_clear,
    /// Replaces the current match with this text (one undo step), then selects the next one. Needs a search. For a regex
    /// search `$0`, `$1`..`$9` and `$$` in the text are the match, its groups and a dollar sign (`search.Replacer`).
    replace_current: []const u8,
    /// Replaces every match with this text, in one undo step. Needs a search. A regex search expands `$0`, `$1`..`$9` and
    /// `$$` in it; for a literal search the text is literal.
    replace_all: []const u8,
    /// The completion list (see `Buffer.offerCompletion`): the selection moves down or up (wrapping), the selected one goes in
    /// (replacing the word typed so far, or the range the server named; one undo step) and the list closes, or the list closes.
    completion_next,
    completion_previous,
    completion_accept,
    completion_dismiss,
    /// Asks the language server for completions at the caret; the answer opens the completion list (`completion_*`). The runtime's: a
    /// buffer alone has no server and ignores it.
    complete,
    /// Debugging, all the runtime's (a buffer alone has no debugger and ignores them): toggle a breakpoint on the caret's line, start
    /// debugging the program of `.lcod/launch.zon`, run on, step over a line, into a call, out of the function, and stop.
    /// Language-server navigation, the runtime's like `complete`: what the server says about the place under the caret (shown in the
    /// status line until the text or the caret changes), go to where it is defined (opens the file, and remembers where it came from),
    /// go back to the place a jump came from, and switch asking for completions as you type on and off (off at first).
    hover,
    definition,
    definition_back,
    auto_complete,
    /// Switches the looking at the open files' disk copies on or off for the session (`settings.disk_checks` is where it starts).
    disk_checks,
    /// Formats the whole document as the language server says (`textDocument/formatting`): its edits are applied in one undo step when the
    /// answer comes, if the text has not changed since it was asked. The runtime's, like `hover`.
    format,
    /// Format only what the selection covers, as the language server does (`textDocument/rangeFormatting`); one undo step. Available with a ready server and a selection that selects something.
    format_selection,
    /// Asks the language server for every place the name under the caret is used (`textDocument/references`); the answer is a list of places the
    /// runtime hands out once (`Runtime.takeReferences`), for a host to show and open. The runtime's, like `definition`.
    references,
    /// Asks the language server for the symbols of the current document (`textDocument/documentSymbol`: functions, types, fields, in the order of the text); the answer is a list of
    /// places the runtime hands out once (`Runtime.takeSymbols`), for a host to show and open. The runtime's, like `references`.
    symbols,
    /// Goes to where the type of the name under the caret is defined (`textDocument/typeDefinition`), like `definition` (opens the file, remembers where it came from). The runtime's.
    type_definition,
    /// Asks the language server for the places that implement the name under the caret (`textDocument/implementation`); the answer is a list of places the runtime hands out
    /// once (`Runtime.takeImplementations`), like `references`. The runtime's.
    implementations,
    /// Asks the language server for the symbols of the whole project whose names match this text (`workspace/symbol`); the answer is a list of places the runtime hands out once
    /// (`Runtime.takeWorkspaceSymbols`): one hit per symbol, `text` the kind word and the name, `path` the file the symbol is in. Takes its text from the moment (the prompt):
    /// not in the catalog. The runtime's, like `rename`.
    workspace_symbols: []const u8,
    /// Renames the name under the caret to this text, as the language server says (`textDocument/rename`): its edits, in this file and in others, are
    /// applied when the answer comes (each file in one undo step; files that were not open are opened, and left unsaved), if the text has not changed
    /// since it was asked. Takes its text from the moment (the prompt): not in the catalog. The runtime's, like `definition`.
    rename: []const u8,
    /// Asks the language server what it can do at the selection, or at the caret when nothing is selected (`textDocument/codeAction`): quick fixes, refactorings, source actions. The
    /// actions that carry an edit are kept (`Runtime.takeCodeActions` hands their titles to a host once, to show a list); the runtime's, like `references`. An action
    /// that is only a command, or that needs `codeAction/resolve` (real servers send those), is not kept: this client has no way to run or resolve one yet.
    code_actions,
    /// Applies the action of that index in the list the last `code_actions` handed over: its edits, in this file and in others, in one undo step per file, as a rename's are. Takes its
    /// index from the moment (the host's list): not in the catalog.
    code_action: usize,
    debug_breakpoint,
    /// `F5`: starts the configuration used last in this session, else the one the launch file names as `.default`; with neither (or no file) it says what to do (`Runtime.launchPlan` tells a host which).
    debug_start,
    /// Starts the configuration of that index of `.lcod/launch.zon` (`Runtime.launchList`'s `LaunchEntry.index`), and remembers it as the last. Takes its index from the moment (the host's picker): not in the catalog.
    debug_start_with: usize,
    /// Runs the current buffer's language's built-in default configuration from memory, writing nothing.
    debug_start_builtin,
    /// Writes `.lcod/launch.zon` with the current buffer's language's default configuration; never over a file that is there.
    debug_create_launch,
    debug_continue,
    debug_next,
    debug_step_in,
    debug_step_out,
    debug_stop,
    /// Looking at a stop: the debug pane's actions (`DebugInspect`).
    debug_inspect: DebugInspect,

    /// User markers (`runtime_marks.zig`, docs/ROADMAP.md "User markers"): a place in the code the user marks, with an optional note. The runtime's.
    /// Toggles a mark on the caret's line.
    mark_toggle,
    /// Goes to the next / previous mark in the project's list (files by path, lines in order; wraps; opens the file when it is not the current one).
    mark_next,
    mark_previous,
    /// Removes every mark of the current buffer.
    mark_clear_file,
    /// Goes to mark `index` of `Runtime.markList`.
    mark_goto: usize,
    /// Removes mark `index` of `Runtime.markList`.
    mark_remove: usize,
    /// Sets the note of the mark on the caret's line (creating the mark when there is none); an empty note leaves the mark with no note.
    mark_note: []const u8,

    /// The agent thread (`runtime_agent.zig`, docs/design-agents.md): the runtime's. Sends this text to the agent, starting it on first use.
    /// With no agent configured it only sets a note.
    agent_send: []const u8,
    /// Asks the agent to stop the turn it is on.
    agent_cancel,
    /// Drops the thread and the agent process; the next `agent_send` starts a new one.
    agent_new_thread,
    /// The person's answer to the agent's oldest question (`LCOD_ACP_PERMISSIONS=ask`): allow it once, allow it for the session, or refuse it.
    agent_answer: AgentAnswer,
    /// Makes this command line (`opencode acp`: words split on spaces) the agent: the running one is stopped, the thread starts afresh, the model is the new agent's own.
    agent_set_command: []const u8,
    /// Asks for this model, as the agent names it: the running session changes at once, else it is asked for when the session opens.
    agent_set_model: []const u8,
    /// Starts the agent (and so a session, which tells its models) without sending anything. Does nothing when it runs or none is set.
    agent_connect,

    undo,
    redo,

    /// Opening, closing and switching buffers: the workspace's.
    buffer: BufferCommand,

    /// Views of the documents: the workspace's.
    view: ViewCommand,

    /// Loading, saving, reloading and the root directory: the runtime's.
    file: FileCommand,

    /// Records the commands that follow, until `record_stop`. Replaces the previous recording.
    record_start,
    record_stop,
    /// Runs the recorded commands again.
    replay,
};

// ---- the editor ----

/// A replacement: `[start, end)` becomes `text`.
pub const Edit = struct { start: usize, end: usize, text: []const u8 };

/// Who made a change to a buffer's text: 0 is the user (typing, commands, the editor's own features), any other number is a peer the host named (a session of
/// a listener). The editor never trusts or shows the number as a name: the host that issued it keeps the names.
pub const Author = u32;
pub const user_author: Author = 0;

/// What the selections are afterwards.
const After = enum {
    /// One caret after the text each edit wrote (typing, deleting, sequences).
    cursor_after,
    /// The selections stay around what they covered, mapped through the edits (trimming, sorting, case).
    keep,
};

const EditRecord = struct { pre_start: usize, removed: []u8, inserted: []u8 };

const Transaction = struct {
    edits: []EditRecord,
    before: []Selection,
    /// Allocated for as many selections as the edit started with; the first `after_len` are the end state.
    after: []Selection,
    after_len: usize,
    primary_before: usize,
    primary_after: usize,
    /// The view that made the change: undo puts its carets back (see `docs/design-views.md`, decision 2). A change by a peer (`author != user_author`) has no
    /// view (`no_view`): undoing it moves every view's carets through the undo, like an edit made in another pane, and restores none.
    view: ViewId = first_view,
    /// Names this step for good (undo and redo move the same step; a new edit gets a new number): `isDirty` compares the step on top of the
    /// history with the one that was on top when the text was saved.
    serial: u64 = 0,
    author: Author = user_author,
};

/// The view of a change nobody's pane made: never a real view (ids count up from `first_view` and are not reused).
const no_view: ViewId = @fromBackingInt(@as(u32, std.math.maxInt(u32)));

/// Where the primary caret is, in the terms every interface needs for a status line.
pub const Position = struct {
    /// 0-based.
    line: usize,
    /// Codepoints from the start of the line, 0-based.
    col: usize,
    /// Display cells from the start of the line (tabs and wide characters counted): where the caret is on the screen.
    cell: usize,
    /// Bytes from the start of the line: the prefix of the line before the caret is `line[0..byte_in_line]`.
    byte_in_line: usize,
};

/// An editor buffer over any storage that meets the contract in `text.zig` (`Text`, `ChunkTreeText`). `Buffer` is the one the
/// editor uses; the others exist to prove the seam (`conformance.zig`).
/// A place in the text as a parser wants it: a line and the byte offset into it (not a display cell or a character).
pub const Point = struct { row: usize, col: usize };

/// One change to the text, in the form tree-sitter's `ts_tree_edit` takes and a language server can be told: a range of the
/// old text, `[start, old_end)`, was replaced by a range of the new, `[start, new_end)`, with the same positions as lines
/// and bytes into the line. A transaction that touches several places is one change from the first start to the last end
/// (so a replace-all costs one note, not thousands). Offsets are the text's before (`old_end`) and after (`new_end`).
pub const Change = struct {
    start: usize,
    old_end: usize,
    new_end: usize,
    start_pt: Point,
    old_end_pt: Point,
    new_end_pt: Point,
};

/// How many changes a buffer remembers. A consumer that falls further behind than this starts over from the whole text.
const max_changes = 512;

/// A breakpoint's condition and log message, keyed by the id of its `.breakpoint` decoration (`buffer_marks.zig`). The decoration's id
/// survives edits, so the details follow the line the breakpoint moves to; the buffer owns the strings.
pub const BreakpointDetail = struct {
    id: u32,
    condition: []u8 = &.{},
    log_message: []u8 = &.{},
};

/// The note of a user mark, keyed by the id of its `.user_mark` decoration (`runtime_marks.zig`). The id survives edits, so the
/// note follows the line the mark moves to; the buffer owns the string.
pub const MarkNote = struct {
    id: u32,
    note: []u8 = &.{},
    /// Who made the mark and what it is (`MarkMeta`); owned strings. A mark the person made, a pin and open has none of this: it has an entry only when it has a note.
    author: []u8 = &.{},
    source: []u8 = &.{},
    author_kind: MarkAuthorKind = .user,
    kind: MarkKind = .pin,
    status: MarkStatus = .open,
    created: i64 = 0,

    pub fn deinit(m: MarkNote, gpa: std.mem.Allocator) void {
        gpa.free(m.note);
        gpa.free(m.author);
        gpa.free(m.source);
    }

    /// Whether the entry says nothing but its note (so an empty note makes it useless).
    pub fn plain(m: MarkNote) bool {
        return m.author_kind == .user and m.kind == .pin and m.status == .open and m.author.len == 0 and m.source.len == 0 and m.created == 0;
    }
};

/// Who a mark is from: the person, an agent (`author` is its name) or another tool. `docs/design-annotations.md`; a host never lets a caller choose it.
pub const MarkAuthorKind = enum { user, agent, tool };

/// What a mark is for. `pin` is the person's plain mark.
pub const MarkKind = enum { pin, todo, finding, question, change, warning };

pub const MarkStatus = enum { open, resolved, dismissed };

/// What a mark says besides its line and note, as the lists and the file have it. Strings are borrowed.
pub const MarkMeta = struct {
    author_kind: MarkAuthorKind = .user,
    /// The agent's or tool's name; "" for the person.
    author: []const u8 = "",
    /// The thread or connection the mark came from; "" when none.
    source: []const u8 = "",
    kind: MarkKind = .pin,
    status: MarkStatus = .open,
    /// Unix seconds; 0 when not known (a mark the person made has none).
    created: i64 = 0,
};

/// The active search of a buffer: the query, the matches (absolute byte ranges, in order), which one is current, and the
/// text version they were found in (a change to the text makes them stale until they are found again).
pub const SearchState = struct {
    query: []u8,
    case: CaseMode,
    whole_word: bool,
    regex: bool = false,
    /// The query is a regex that is not valid (`search.isValid`): no matches because of it.
    invalid: bool = false,
    matches: std.ArrayList(search.Match) = .empty,
    current: ?usize = null,
    for_version: u64 = 0,
    truncated: bool = false,

    pub fn deinit(st: *SearchState, gpa: std.mem.Allocator) void {
        gpa.free(st.query);
        st.matches.deinit(gpa);
    }
};

pub fn BufferOf(comptime Store: type) type {
    return struct {
        const Self = @This();

        /// Read the text through `text()`; only the editor changes it (through `run` and `load`).
        store: Store,
        sels: std.ArrayList(Selection) = .empty,
        /// The selection the status line, the view and `position()` follow.
        primary: usize = 0,
        selecting: bool = false,
        /// What starts a comment in this text (`//`), borrowed; empty when the text has no comments to toggle (the runtime sets it from the file's language).
        comment_prefix: []const u8 = "",
        /// How wide a tab stop is, and how many spaces a Tab, a new indentation level and an outdent count: `settings.tab_width_min` to `settings.tab_width_max`
        /// (the runtime sets it from the user's settings, `Runtime.loadSettings`). Display columns, goal columns and the snapshot's rows follow it.
        tab_width: u8 = default_tab_width,
        /// Which lines are shown. Read it through `viewport()`; the editor keeps it up to date.
        view: Viewport = .{},
        /// Changes whenever anything a host shows may have changed: the text, the carets, the view, the modes.
        version_counter: u64 = 1,
        /// This buffer's id in its `Workspace` (0 for an editor on its own).
        id: BufferId = @fromBackingInt(@intCast(0)),
        /// Counts changes to the text only, so a host can tell a modified buffer from one that merely scrolled.
        text_version: u64 = 1,
        saved_text_version: u64 = 1,
        /// Serial of the step on top of the undo stack when the text was loaded or saved (0: an empty history).
        saved_serial: u64 = 0,
        next_serial: u64 = 1,
        undo_stack: std.ArrayList(Transaction) = .empty,
        redo_stack: std.ArrayList(Transaction) = .empty,
        recording: bool = false,
        macro: std.ArrayList(Command) = .empty,
        /// Owns the text of recorded `insert` commands.
        macro_arena: std.heap.ArenaAllocator,
        /// What services say about ranges of text (syntax, diagnostics, search), per owner: see `decoration.zig`.
        decos: std.EnumArray(decoration.Owner, std.ArrayList(Decoration)) = .initFill(.empty),
        /// A breakpoint's condition and log message, keyed by the id of its `.breakpoint` decoration: the id survives edits, so a detail
        /// follows its breakpoint's line.
        breakpoint_details: std.ArrayList(BreakpointDetail) = .empty,
        /// The id the next breakpoint decoration gets: never 0, and not reused within a buffer's life (a detail is keyed by it).
        next_breakpoint_id: u32 = 1,
        /// The note of each user mark, keyed by the id of its `.user_mark` decoration (the same pattern as `breakpoint_details`).
        mark_notes: std.ArrayList(MarkNote) = .empty,
        /// The id the next `.user_mark` decoration gets: never 0, and not reused within a buffer's life (a note is keyed by it).
        next_mark_id: u32 = 1,
        /// What the gutter shows for each line against the committed text, set by the runtime (`setChangeMarks`); empty when there is no comparison.
        change_marks: std.ArrayList(vcs.diff.Mark) = .empty,
        /// The active search, if any.
        search: ?SearchState = null,
        /// The view whose state the fields above hold, and the views that do not have the focus (`addView`, `activateView`, `dropView`).
        active_view: ViewId = first_view,
        parked: std.ArrayList(ParkedView) = .empty,
        /// The changes to the text, oldest first: `change_base` is the sequence number of the first, so a consumer (the syntax
        /// parser, a language server) that remembers the number it has seen up to asks for the rest with `changesSince`.
        changes: std.ArrayList(Change) = .empty,
        change_base: u64 = 0,
        /// The completion list, when `completion_open`: see `offerCompletion`.
        completion: completion.State,
        completion_open: bool = false,
        /// The change-log number up to which the open list has checked the edits (an edit before the anchor closes it).
        completion_seq: u64 = 0,
        /// The first row of the list the last snapshot drew (the window moves only as far as it must).
        completion_window: usize = 0,

        pub fn init(gpa: std.mem.Allocator) !Self {
            var ed: Self = .{ .store = .{ .gpa = gpa }, .macro_arena = .init(gpa), .completion = .init(gpa) };
            errdefer ed.deinit();
            try ed.sels.append(gpa, .{ .anchor = 0, .head = 0 });
            return ed;
        }

        pub fn deinit(ed: *Self) void {
            const gpa = ed.store.gpa;
            for (ed.undo_stack.items) |t| freeTransaction(gpa, t);
            ed.undo_stack.deinit(gpa);
            for (ed.redo_stack.items) |t| freeTransaction(gpa, t);
            ed.redo_stack.deinit(gpa);
            ed.macro.deinit(gpa);
            ed.macro_arena.deinit();
            ed.sels.deinit(gpa);
            for (&ed.decos.values) |*list| list.deinit(gpa);
            for (ed.breakpoint_details.items) |d| {
                gpa.free(d.condition);
                gpa.free(d.log_message);
            }
            ed.breakpoint_details.deinit(gpa);
            for (ed.mark_notes.items) |m| m.deinit(gpa);
            ed.mark_notes.deinit(gpa);
            ed.change_marks.deinit(gpa);
            if (ed.search) |*st| st.deinit(gpa);
            for (ed.parked.items) |*p| {
                p.sels.deinit(gpa);
                if (p.search) |ps| gpa.free(ps.query);
            }
            ed.parked.deinit(gpa);
            ed.changes.deinit(gpa);
            ed.completion.deinit();
            ed.store.deinit();
        }

        /// Replaces what `owner` has said about the text: ranges in bytes from the start of the text (the caller's, so not checked for codepoint
        /// boundaries: a peer's anchors are bytes as sent). Empty ranges are dropped, the rest clipped to the text and sorted by start. Nothing
        /// changes if it runs out of memory.
        pub fn setDecorations(ed: *Self, owner: decoration.Owner, items: []const Decoration) !void {
            const gpa = ed.store.gpa;
            const list = ed.decos.getPtr(owner);
            try list.ensureTotalCapacity(gpa, items.len);
            list.clearRetainingCapacity();
            const total = ed.store.len();
            for (items) |d| {
                const end = @min(d.end, total);
                if (d.start >= end) continue;
                var clipped = d;
                clipped.end = end;
                list.appendAssumeCapacity(clipped);
            }
            std.mem.sort(Decoration, list.items, {}, decoration.lessThan);
            ed.version_counter +%= 1;
        }

        /// Drops every decoration. Every change to the text does it, until decorations are mapped through edits.
        pub fn clearDecorations(ed: *Self) void {
            const gpa = ed.store.gpa;
            var any = false;
            for (&ed.decos.values) |*list| {
                if (list.items.len > 0) any = true;
                list.clearRetainingCapacity();
            }
            for (ed.breakpoint_details.items) |d| {
                gpa.free(d.condition);
                gpa.free(d.log_message);
            }
            if (ed.breakpoint_details.items.len > 0) any = true;
            ed.breakpoint_details.clearRetainingCapacity();
            for (ed.mark_notes.items) |m| m.deinit(gpa);
            if (ed.mark_notes.items.len > 0) any = true;
            ed.mark_notes.clearRetainingCapacity();
            if (any) ed.version_counter +%= 1;
        }

        /// Changes whenever the text does (not for carets, view or modes): an owner of decorations asks when to recompute.
        pub fn textVersion(ed: *const Self) u64 {
            return ed.text_version;
        }

        /// Appends the decorations that touch the line `[ls, le]` to `out`, clipped to it and relative to `ls`. A scan of every
        /// range for now: the real store is searched.
        pub fn decorationsBetween(ed: *const Self, gpa: std.mem.Allocator, ls: usize, le: usize, out: *std.ArrayList(Decoration)) !void {
            for (ed.decos.values, 0..) |list, owner| {
                // line marks and proposal anchors are not ranges to draw: the snapshot flags a row from the former, and the latter are the listener's
                if (owner == @backingInt(decoration.Owner.debug) or owner == @backingInt(decoration.Owner.mark) or owner == @backingInt(decoration.Owner.proposal)) continue;
                for (list.items) |d| {
                    if (d.start > le) break; // sorted by start: nothing after this one reaches the line
                    if (d.end <= ls) continue;
                    var rel = d;
                    rel.start = @max(d.start, ls) - ls;
                    rel.end = @min(d.end, le) - ls;
                    if (rel.end > rel.start) try out.append(gpa, rel);
                }
            }
        }

        /// Replaces the whole text (opening a document): one caret at the start, no history, a fresh view.
        pub fn load(ed: *Self, contents: []const u8) !void {
            const gpa = ed.store.gpa;
            try ed.store.setAll(contents);
            ed.sels.clearRetainingCapacity();
            ed.sels.appendAssumeCapacity(.{ .anchor = 0, .head = 0 }); // capacity was kept
            ed.primary = 0;
            ed.selecting = false;
            ed.view = .{};
            ed.version_counter +%= 1;
            ed.text_version +%= 1;
            ed.clearDecorations();
            // the whole text is new: every consumer of the change log starts over
            ed.change_base = ed.changeSeq() + 1;
            ed.changes.clearRetainingCapacity();
            ed.saved_text_version = ed.text_version;
            ed.saved_serial = 0;
            for (ed.undo_stack.items) |t| freeTransaction(gpa, t);
            ed.undo_stack.clearRetainingCapacity();
            for (ed.redo_stack.items) |t| freeTransaction(gpa, t);
            ed.redo_stack.clearRetainingCapacity();
            ed.refreshSearch() catch {}; // out of memory: the search keeps its old matches, which a later change finds again
            ed.closeCompletion(); // the text it was about is gone
        }

        // ---- reading ----

        /// The text, for reading: lines, positions, columns. It is const, so an interface cannot change it.
        pub fn text(ed: *const Self) *const Store {
            return &ed.store;
        }

        /// Every selection, sorted by position and never overlapping. Read-only; there is always at least one.
        pub fn selections(ed: *const Self) []const Selection {
            return ed.sels.items;
        }

        /// Replaces the selections (a move, not an edit: nothing is recorded for undo). Sorted and merged as ever (`normalize`), `primary` the index
        /// of the one that keeps the primary caret; the column each caret aims for vertical moves is where it is now. Nothing when `sels` is empty.
        pub fn setSelections(ed: *Self, sels: []const Selection, primary: usize) error{OutOfMemory}!void {
            if (sels.len == 0) return;
            ed.sels.clearRetainingCapacity();
            try ed.sels.appendSlice(ed.store.gpa, sels);
            ed.primary = @min(primary, ed.sels.items.len - 1);
            ed.normalize();
            for (ed.sels.items) |*s| s.goal_col = ed.cellAt(s.head);
        }

        /// Whether moves extend the selection (selection mode is on).
        pub fn isSelecting(ed: *const Self) bool {
            return ed.selecting;
        }

        /// Whether commands are being recorded.
        pub fn isRecording(ed: *const Self) bool {
            return ed.recording;
        }

        /// Which lines the view shows: `top` is the first, `visible` how many rows it has. Read-only.
        pub fn viewport(ed: *const Self) *const Viewport {
            return &ed.view;
        }

        /// The display cell of the byte offset `at` on its line.
        pub fn cellAt(ed: *const Self, at: usize) usize {
            const l = ed.store.lineOf(at);
            const ls = ed.store.lineStart(l);
            return width.cellOf(ed.store.line(l), at - ls, clampTabWidth(ed.tab_width));
        }

        /// The byte offset in `line` that display cell `cell` maps to (clamped to the line).
        pub fn offsetAtCell(ed: *const Self, line: usize, cell: usize) usize {
            const ls = ed.store.lineStart(line);
            return ls + width.offsetAtCell(ed.store.line(line), cell, clampTabWidth(ed.tab_width));
        }

        pub fn position(ed: *const Self) Position {
            const head = ed.sels.items[ed.primary].head;
            const line = ed.store.lineOf(head);
            return .{ .line = line, .col = ed.store.column(head), .cell = ed.cellAt(head), .byte_in_line = head - ed.store.lineStart(line) };
        }

        /// What to draw on `line`: the selected ranges and the carets.
        pub fn marks(ed: *const Self, line: usize) Marks {
            const ls = ed.store.lineStart(line);
            return ed.marksBetween(ls, ls + ed.store.line(line).len);
        }

        /// `marks` for the line that spans `[ls, le]` (without its newline), when the caller already knows where it is.
        pub fn marksBetween(ed: *const Self, ls: usize, le: usize) Marks {
            var m: Marks = .{};
            for (ed.sels.items, 0..) |s, i| {
                if (s.start() > le or s.end() < ls) continue;
                if (s.start() <= le and s.end() > le) m.newline = true; // the byte at `le` is the newline
                if (!s.isEmpty() and m.n_ranges < max_marks) {
                    m.ranges[m.n_ranges] = .{ .start = @max(s.start(), ls) - ls, .end = @min(s.end(), le) - ls };
                    m.n_ranges += 1;
                }
                if (s.head >= ls and s.head <= le) {
                    if (i == ed.primary) {
                        m.primary = s.head - ls;
                    } else if (m.n_carets < max_marks) {
                        m.carets[m.n_carets] = s.head - ls;
                        m.n_carets += 1;
                    }
                }
            }
            return m;
        }

        /// Whether the text differs from what was loaded or last marked saved. Undoing (or redoing) back to the saved step is not
        /// modified: the history position is compared, not a counter, so a new edit after undoing is modified again.
        pub fn isDirty(ed: *const Self) bool {
            return ed.topSerial() != ed.saved_serial;
        }

        fn topSerial(ed: *const Self) u64 {
            const n = ed.undo_stack.items.len;
            return if (n == 0) 0 else ed.undo_stack.items[n - 1].serial;
        }

        /// The host has written the text out.
        pub fn markSaved(ed: *Self) void {
            ed.saved_text_version = ed.text_version;
            ed.saved_serial = ed.topSerial();
            ed.version_counter +%= 1;
        }

        /// Whether `cmd` would do something right now. A host greys out, or leaves out, what does not apply in a menu, a
        /// which-key list or a palette; running it anyway is harmless.
        pub fn available(ed: *const Self, cmd: Command) bool {
            const head_line = ed.store.lineOf(ed.sels.items[ed.primary].head);
            return switch (cmd) {
                .move, .extend, .scroll_lines, .select_word_at, .select_line_at, .insert, .paste, .newline, .tab, .delete_back, .delete_forward, .delete_word_back, .delete_word_forward => true,
                .duplicate_lines, .delete_lines, .move_lines_up, .move_lines_down, .indent, .outdent => true,
                .toggle_comment => ed.comment_prefix.len > 0,
                .vcs_next_change, .vcs_previous_change => for (ed.change_marks.items) |m| {
                    if (m != .none) break true;
                } else false,
                .delete_selection => for (ed.sels.items) |s| {
                    if (!s.isEmpty()) break true;
                } else false,
                .select_all, .toggle_selecting, .insert_sequence, .trim_trailing => true,
                .add_cursor_above => head_line > 0,
                .add_cursor_below => head_line + 1 < ed.store.lineCount(),
                .collapse => ed.sels.items.len > 1 or !ed.sels.items[0].isEmpty(),
                .change_case => for (ed.sels.items) |s| {
                    if (!s.isEmpty()) break true;
                } else false,
                .sort_lines => for (ed.sels.items) |s| {
                    if (ed.store.lineOf(s.start()) != ed.store.lineOf(lastByte(&ed.store, s))) break true;
                } else false,
                .search => true,
                .search_next, .search_previous => if (ed.search) |st| st.matches.items.len > 0 else false,
                .search_clear => ed.search != null,
                .replace_current => if (ed.search) |st| st.current != null else false,
                .replace_all => if (ed.search) |st| st.matches.items.len > 0 else false,
                .completion_next, .completion_previous, .completion_accept, .completion_dismiss => ed.completion_open,
                .undo => ed.undo_stack.items.len > 0,
                .redo => ed.redo_stack.items.len > 0,
                .buffer, .view, .file, .complete, .hover, .definition, .definition_back, .auto_complete, .disk_checks, .format, .format_selection, .references, .symbols, .type_definition, .implementations, .workspace_symbols, .rename, .code_actions, .code_action, .debug_inspect, .vcs_revert_hunk, .mark_toggle, .mark_next, .mark_previous, .mark_clear_file, .mark_goto, .mark_remove, .mark_note, .agent_send, .agent_cancel, .agent_new_thread, .agent_answer, .agent_set_command, .agent_set_model, .agent_connect, .debug_breakpoint, .debug_start, .debug_start_with, .debug_start_builtin, .debug_create_launch, .debug_continue, .debug_next, .debug_step_in, .debug_step_out, .debug_stop, .goto_pair, .select_pair, .expand_selection, .shrink_selection => false, // a buffer on its own has no other buffers, no files and no server; a `Workspace` or a `Runtime` answers
                .record_start => !ed.recording,
                .record_stop => ed.recording,
                .replay => !ed.recording and ed.macro.items.len > 0,
            };
        }

        /// Tells the editor how many rows of text the view has (call it when laying out a frame; it is cheap when nothing
        /// changed). A change of size keeps the primary caret in view.
        pub fn setViewSize(ed: *Self, rows: usize) void {
            // the same size and no caret to bring into view: nothing to lay out, and no need to count lines to find out
            if (@max(rows, 1) == ed.view.visible and !ed.view.reveal_pending) return;
            const before_top = ed.view.top;
            const before_rows = ed.view.visible;
            const before_left = ed.view.left;
            ed.view.update(rows, ed.store.lineOf(ed.sels.items[ed.primary].head), ed.cellAt(ed.sels.items[ed.primary].head), ed.store.lineCount());
            if (ed.view.top != before_top or ed.view.visible != before_rows or ed.view.left != before_left) ed.version_counter +%= 1;
        }

        /// Tells the editor how many display cells wide the text area is (call it when laying out a frame, with `setViewSize`).
        /// Until a host does, the view never scrolls sideways. A change of width keeps the primary caret in view: it makes the
        /// next `setViewSize` do the layout.
        pub fn setViewWidth(ed: *Self, cols: usize) void {
            ed.view.setCols(cols);
        }

        /// Changes whenever anything a host shows may have changed (a command ran, the text was loaded, the view moved).
        /// A host that sees the same value twice has nothing new to draw from the editor.
        pub fn version(ed: *const Self) u64 {
            return ed.version_counter;
        }

        // ---- doing ----

        /// Runs a command. It fails only when memory runs out, and then nothing has changed.
        pub fn run(ed: *Self, cmd: Command) error{OutOfMemory}!void {
            try ed.runCommand(cmd);
            try ed.refreshSearch(); // the text may have changed under the matches
            try ed.refreshCompletion(); // and under the completion list, and the caret may have left its word
            ed.version_counter +%= 1;
        }

        fn runCommand(ed: *Self, cmd: Command) error{OutOfMemory}!void {
            switch (cmd) {
                .record_start => return ed.startRecording(),
                .record_stop => {
                    ed.recording = false;
                    return;
                },
                .replay => {
                    // a copy of the list: running the commands must not see a list that changes under it
                    const commands = try ed.store.gpa.dupe(Command, ed.macro.items);
                    defer ed.store.gpa.free(commands);
                    // each one as a live command is: the view revealed, then the matches and the completion list made right for the text it left, so
                    // the next one (a `search_next`, a page move) sees what it would have seen typed by hand
                    for (commands) |c| {
                        try ed.exec(c);
                        ed.settleView(c);
                        try ed.refreshSearch();
                        try ed.refreshCompletion();
                    }
                    return;
                },
                else => {},
            }
            if (ed.recording) try ed.record(cmd);
            try ed.exec(cmd);
            ed.settleView(cmd);
        }

        /// What follows a command that ran, live or replayed from a recording: the view shows the caret again, unless the wheel put it where it is.
        fn settleView(ed: *Self, cmd: Command) void {
            switch (cmd) {
                .scroll_lines => {}, // the wheel leaves the carets where they are, and the view where the wheel put it
                else => ed.view.reveal(),
            }
        }

        fn exec(ed: *Self, cmd: Command) !void {
            const b = &ed.store;
            switch (cmd) {
                .move => |m| try ed.moveAll(m, false),
                .extend => |m| try ed.moveAll(m, true),
                .scroll_lines => |n| ed.view.scrollBy(n, b.lineCount()),
                .select_word_at => |at| try ed.selectWordAt(at.line, at.cell),
                .select_line_at => |line| try ed.selectLineAt(line),
                .insert => |typed| try ed.insertEverywhere(typed),
                .paste => |pasted| try ed.pasteEverywhere(pasted),
                .delete_selection => try ed.deleteSelections(),
                .newline => try ed.newlineEverywhere(),
                .tab => {
                    var spans = false;
                    for (ed.sels.items) |s| {
                        if (b.lineOf(s.start()) != b.lineOf(s.end())) {
                            spans = true;
                            break;
                        }
                    }
                    if (spans) {
                        try ed.indentLines(false);
                    } else {
                        const spaces: [settings.tab_width_max]u8 = @splat(' ');
                        try ed.insertEverywhere(spaces[0..clampTabWidth(ed.tab_width)]);
                    }
                },
                .delete_back => try ed.deleteEverywhere(false),
                .delete_forward => try ed.deleteEverywhere(true),
                .delete_word_back => try ed.deleteWord(false),
                .delete_word_forward => try ed.deleteWord(true),
                .duplicate_lines => try ed.duplicateLines(),
                .delete_lines => try ed.deleteLines(),
                .move_lines_up => try ed.moveLines(-1),
                .move_lines_down => try ed.moveLines(1),
                .indent => try ed.indentLines(false),
                .outdent => try ed.indentLines(true),
                .toggle_comment => try ed.toggleComment(),
                .vcs_next_change => ed.jumpToChange(true),
                .vcs_previous_change => ed.jumpToChange(false),
                .add_cursor_above => try ed.addCursor(-1),
                .add_cursor_below => try ed.addCursor(1),
                .collapse => {
                    const p = ed.sels.items[ed.primary];
                    ed.sels.items[0] = .{ .anchor = p.head, .head = p.head, .goal_col = p.goal_col };
                    ed.sels.shrinkRetainingCapacity(1);
                    ed.primary = 0;
                    ed.selecting = false;
                },
                .select_all => {
                    ed.sels.items[0] = .{ .anchor = 0, .head = b.len(), .goal_col = ed.cellAt(b.len()) };
                    ed.sels.shrinkRetainingCapacity(1);
                    ed.primary = 0;
                },
                .toggle_selecting => ed.selecting = !ed.selecting,
                .change_case => |k| try ed.changeCase(k),
                .insert_sequence => |q| try ed.insertSequence(q),
                .trim_trailing => try ed.trimTrailing(),
                .sort_lines => |o| try ed.sortLines(o),
                .search => |spec| try ed.startSearch(spec),
                .search_next => try ed.searchStep(1),
                .search_previous => try ed.searchStep(-1),
                .search_clear => ed.clearSearch(),
                .replace_current => |with| try ed.replaceCurrent(with),
                .replace_all => |with| try ed.replaceAll(with),
                .completion_next => ed.completionMove(1),
                .completion_previous => ed.completionMove(-1),
                .completion_accept => try ed.acceptCompletion(),
                .completion_dismiss => ed.closeCompletion(),
                .undo => try ed.undo(),
                .redo => try ed.redo(),
                .buffer, .view, .file, .complete, .hover, .definition, .definition_back, .auto_complete, .disk_checks, .format, .format_selection, .references, .symbols, .type_definition, .implementations, .workspace_symbols, .rename, .code_actions, .code_action, .debug_inspect, .vcs_revert_hunk, .mark_toggle, .mark_next, .mark_previous, .mark_clear_file, .mark_goto, .mark_remove, .mark_note, .agent_send, .agent_cancel, .agent_new_thread, .agent_answer, .agent_set_command, .agent_set_model, .agent_connect, .debug_breakpoint, .debug_start, .debug_start_with, .debug_start_builtin, .debug_create_launch, .debug_continue, .debug_next, .debug_step_in, .debug_step_out, .debug_stop, .goto_pair, .select_pair, .expand_selection, .shrink_selection => {}, // the workspace's and the runtime's
                .record_start, .record_stop, .replay => {},
            }
        }

        // ---- recording ----

        fn startRecording(ed: *Self) !void {
            ed.recording = false;
            ed.macro.clearRetainingCapacity();
            _ = ed.macro_arena.reset(.retain_capacity);
            ed.recording = true;
        }

        fn record(ed: *Self, cmd: Command) !void {
            var owned = cmd;
            switch (cmd) {
                .insert => |typed| owned = .{ .insert = try ed.macro_arena.allocator().dupe(u8, typed) },
                .paste => |pasted| owned = .{ .paste = try ed.macro_arena.allocator().dupe(u8, pasted) },
                .search => |spec| owned = .{ .search = .{ .query = try ed.macro_arena.allocator().dupe(u8, spec.query), .case = spec.case, .whole_word = spec.whole_word, .regex = spec.regex } },
                .replace_current => |with| owned = .{ .replace_current = try ed.macro_arena.allocator().dupe(u8, with) },
                .replace_all => |with| owned = .{ .replace_all = try ed.macro_arena.allocator().dupe(u8, with) },
                .rename => |name| owned = .{ .rename = try ed.macro_arena.allocator().dupe(u8, name) },
                .workspace_symbols => |query| owned = .{ .workspace_symbols = try ed.macro_arena.allocator().dupe(u8, query) },
                else => {},
            }
            try ed.macro.append(ed.store.gpa, owned);
        }

        // ---- moving ----

        const Target = struct { head: usize, keeps_goal: bool };

        fn target(ed: *const Self, s: Selection, m: Motion) Target {
            const b = &ed.store;
            switch (m) {
                .left => return .{ .head = b.prev(s.head), .keeps_goal = false },
                .right => return .{ .head = b.next(s.head), .keeps_goal = false },
                .lines => |n| return ed.targetLines(s, n),
                .page_up => return ed.targetLines(s, -@as(isize, @intCast(ed.view.visible))),
                .page_down => return ed.targetLines(s, @intCast(ed.view.visible)),
                .line_start => return .{ .head = b.lineStart(b.lineOf(s.head)), .keeps_goal = false },
                .line_end => {
                    const l = b.lineOf(s.head);
                    return .{ .head = b.lineStart(l) + b.line(l).len, .keeps_goal = false };
                },
                .word_left => return .{ .head = words.wordLeft(&ed.store, s.head), .keeps_goal = false },
                .word_right => return .{ .head = words.wordRight(&ed.store, s.head), .keeps_goal = false },
                .doc_start => return .{ .head = 0, .keeps_goal = false },
                .doc_end => return .{ .head = b.len(), .keeps_goal = false },
                .to => |at| return .{ .head = @min(at, b.len()), .keeps_goal = false },
                .to_line_col => |p| {
                    const l = @min(p.line, b.lineCount() - 1);
                    return .{ .head = b.offsetAt(l, p.col), .keeps_goal = false };
                },
                .to_line_cell => |p| {
                    const l = @min(p.line, b.lineCount() - 1);
                    return .{ .head = ed.offsetAtCell(l, p.cell), .keeps_goal = false };
                },
            }
        }

        fn targetLines(ed: *const Self, s: Selection, delta: isize) Target {
            const b = &ed.store;
            const cur: isize = @intCast(b.lineOf(s.head));
            const last: isize = @intCast(b.lineCount() - 1);
            if (delta < 0 and cur == 0) return .{ .head = 0, .keeps_goal = false };
            if (delta > 0 and cur == last) return .{ .head = b.len(), .keeps_goal = false };
            const line: usize = @intCast(std.math.clamp(cur + delta, 0, last));
            return .{ .head = ed.offsetAtCell(line, s.goal_col), .keeps_goal = true };
        }

        /// `.select_word_at`: see the command.
        fn selectWordAt(ed: *Self, line: usize, cell: usize) !void {
            const l = @min(line, ed.store.lineCount() - 1);
            const offset = ed.offsetAtCell(l, cell);
            const found = words.wordAt(&ed.store, offset);
            ed.sels.items[0] = .{ .anchor = found.start, .head = found.end, .goal_col = ed.cellAt(found.end) };
            ed.sels.shrinkRetainingCapacity(1);
            ed.primary = 0;
        }

        /// `.select_line_at`: see the command.
        fn selectLineAt(ed: *Self, line: usize) !void {
            const l = @min(line, ed.store.lineCount() - 1);
            const start = ed.store.lineStart(l);
            const head = if (l + 1 < ed.store.lineCount()) ed.store.lineStart(l + 1) else ed.store.len();
            ed.sels.items[0] = .{ .anchor = start, .head = head, .goal_col = ed.cellAt(head) };
            ed.sels.shrinkRetainingCapacity(1);
            ed.primary = 0;
        }

        fn moveAll(ed: *Self, m: Motion, extend: bool) !void {
            const ext = extend or ed.selecting;
            switch (m) {
                .to, .to_line_col, .to_line_cell => { // a click: one caret, or the primary selection extended to it
                    const p = ed.sels.items[ed.primary];
                    const t = ed.target(p, m);
                    const col = ed.cellAt(t.head);
                    ed.sels.items[0] = .{ .anchor = if (ext) p.anchor else t.head, .head = t.head, .goal_col = col };
                    ed.sels.shrinkRetainingCapacity(1);
                    ed.primary = 0;
                    return;
                },
                else => {},
            }
            for (ed.sels.items) |*s| {
                // a plain move left or right from a selection goes to its edge instead of one step past it
                if (!ext and !s.isEmpty() and (m == .left or m == .right)) {
                    const at = if (m == .left) s.start() else s.end();
                    s.* = .{ .anchor = at, .head = at, .goal_col = ed.cellAt(at) };
                    continue;
                }
                const t = ed.target(s.*, m);
                s.head = t.head;
                if (!t.keeps_goal) s.goal_col = ed.cellAt(t.head);
                if (!ext) s.anchor = s.head;
            }
            ed.normalize();
        }

        fn addCursor(ed: *Self, delta: isize) !void {
            const p = ed.sels.items[ed.primary];
            const line: isize = @as(isize, @intCast(ed.store.lineOf(p.head))) + delta;
            if (line < 0 or line >= @as(isize, @intCast(ed.store.lineCount()))) return;
            const head = ed.offsetAtCell(@intCast(line), p.goal_col);
            try ed.sels.append(ed.store.gpa, .{ .anchor = head, .head = head, .goal_col = p.goal_col });
            ed.primary = ed.sels.items.len - 1;
            ed.normalize();
        }

        fn lessThan(_: void, a: Selection, b: Selection) bool {
            return a.start() < b.start();
        }

        /// Sorts the selections by position and merges the ones that overlap or are the same caret, keeping `primary` on
        /// the selection that holds the primary caret.
        pub fn normalize(ed: *Self) void {
            const items = ed.sels.items;
            const primary_head = items[ed.primary].head;
            std.mem.sort(Selection, items, {}, lessThan);
            var n: usize = 0;
            for (items) |s| {
                if (n > 0) {
                    const last = &items[n - 1];
                    const touching = s.start() < last.end() or (s.start() == last.end() and (s.isEmpty() or last.isEmpty()));
                    if (touching) {
                        // the union; the head end of the one that came later wins, so the caret does not jump
                        const lo = @min(last.start(), s.start());
                        const hi = @max(last.end(), s.end());
                        last.* = .{ .anchor = lo, .head = hi, .goal_col = s.goal_col };
                        if (s.isEmpty() and last.isEmpty()) last.anchor = last.head;
                        continue;
                    }
                }
                items[n] = s;
                n += 1;
            }
            ed.sels.shrinkRetainingCapacity(n);
            ed.primary = 0;
            for (ed.sels.items, 0..) |s, i| {
                if (primary_head >= s.start() and primary_head <= s.end()) {
                    ed.primary = i;
                    break;
                }
            }
        }

        // ---- editing: every edit goes through `transact` ----

        fn insertEverywhere(ed: *Self, typed: []const u8) !void {
            var edits = try ed.store.gpa.alloc(Edit, ed.sels.items.len);
            defer ed.store.gpa.free(edits);
            for (ed.sels.items, 0..) |s, i| edits[i] = .{ .start = s.start(), .end = s.end(), .text = typed };
            try ed.transact(edits, .cursor_after);
        }

        /// Pastes `text`: see `Command.paste`.
        fn pasteEverywhere(ed: *Self, pasted: []const u8) !void {
            const gpa = ed.store.gpa;
            var arena: std.heap.ArenaAllocator = .init(gpa);
            defer arena.deinit();
            const a = arena.allocator();
            // line ends are `\n` inside the editor
            var clean: []const u8 = pasted;
            if (std.mem.indexOf(u8, pasted, "\r\n") != null) clean = try std.mem.replaceOwned(u8, a, pasted, "\r\n", "\n");
            const n = ed.sels.items.len;
            const edits = try a.alloc(Edit, n);
            const lines = std.mem.count(u8, clean, "\n") + 1;
            const each = n > 1 and (lines == n or (lines == n + 1 and clean[clean.len - 1] == '\n'));
            var parts = std.mem.splitScalar(u8, clean, '\n');
            for (ed.sels.items, edits) |sel, *e| {
                e.* = .{ .start = sel.start(), .end = sel.end(), .text = if (each) parts.next().? else clean };
            }
            try ed.transact(edits, .cursor_after);
        }

        fn deleteSelections(ed: *Self) !void {
            const gpa = ed.store.gpa;
            var edits: std.ArrayList(Edit) = .empty;
            defer edits.deinit(gpa);
            for (ed.sels.items) |s| {
                if (!s.isEmpty()) try edits.append(gpa, .{ .start = s.start(), .end = s.end(), .text = "" });
            }
            try ed.transact(edits.items, .cursor_after);
        }

        /// What a copy puts on the clipboard: the selected text, each selection in order with a newline between them; null when
        /// nothing is selected. The caller frees it.
        pub fn selectedText(ed: *const Self, gpa: std.mem.Allocator) !?[]u8 {
            var out: std.ArrayList(u8) = .empty;
            errdefer out.deinit(gpa);
            var any = false;
            for (ed.sels.items) |s| {
                if (s.isEmpty()) continue;
                if (any) try out.append(gpa, '\n');
                any = true;
                var parts = ed.store.chunks(s.start(), s.end());
                while (parts.next()) |part| try out.appendSlice(gpa, part);
            }
            if (!any) return null;
            return try out.toOwnedSlice(gpa);
        }

        // ---- changes ----

        /// The sequence number after the last change: what a consumer keeps, and passes to `changesSince` next time.
        pub fn changeSeq(ed: *const Self) u64 {
            return ed.change_base + ed.changes.items.len;
        }

        /// The changes made since the consumer last looked (`seq` is what `changeSeq` returned then), oldest first, valid until
        /// the next command. Null when they cannot be had: the buffer was loaded again, or the consumer fell too far behind. It
        /// then starts over from the whole text.
        pub fn changesSince(ed: *const Self, seq: u64) ?[]const Change {
            if (seq < ed.change_base or seq > ed.changeSeq()) return null;
            return ed.changes.items[@intCast(seq - ed.change_base)..];
        }

        fn pointAt(ed: *const Self, off: usize) Point {
            const l = ed.store.lineOf(off);
            return .{ .row = l, .col = off - ed.store.lineStart(l) };
        }

        /// Records a change; room was made first, so it cannot fail. Call it after the text has changed.
        fn noteChange(ed: *Self, start: usize, old_end: usize, new_end: usize, start_pt: Point, old_end_pt: Point) void {
            if (ed.changes.items.len >= max_changes) {
                const drop = max_changes / 2;
                ed.changes.replaceRangeAssumeCapacity(0, drop, &.{});
                ed.change_base += drop;
            }
            ed.changes.appendAssumeCapacity(.{
                .start = start,
                .old_end = old_end,
                .new_end = new_end,
                .start_pt = start_pt,
                .old_end_pt = old_end_pt,
                .new_end_pt = ed.pointAt(new_end),
            });
        }

        /// Moves the decorations through edits (ascending, not overlapping, in the old text's offsets) so they keep covering what
        /// they covered while the services that set them catch up with the change. Ones that were replaced away are dropped.
        fn mapDecorations(ed: *Self, edits: []const Edit) void {
            var any = false;
            for (&ed.decos.values) |*list| {
                if (list.items.len == 0) continue;
                any = true;
                var n: usize = 0;
                for (list.items) |d| {
                    // entirely inside what an edit replaced: it described text that is gone
                    var gone = false;
                    for (edits) |e| {
                        if (e.end > e.start and d.start >= e.start and d.end <= e.end) gone = true;
                    }
                    if (gone) continue;
                    var m = d;
                    m.start = mapStart(edits, d.start);
                    m.end = mapEnd(edits, d.end);
                    if (m.end <= m.start) continue;
                    list.items[n] = m;
                    n += 1;
                }
                list.shrinkRetainingCapacity(n);
            }
            // A breakpoint the edit removed loses its details with it.
            if (ed.breakpoint_details.items.len > 0) {
                const gpa = ed.store.gpa;
                var n: usize = 0;
                for (ed.breakpoint_details.items) |detail| {
                    var live = false;
                    for (ed.decos.get(.debug).items) |deco| {
                        if (deco.kind == .breakpoint and deco.id == detail.id) {
                            live = true;
                            break;
                        }
                    }
                    if (live) {
                        ed.breakpoint_details.items[n] = detail;
                        n += 1;
                    } else {
                        gpa.free(detail.condition);
                        gpa.free(detail.log_message);
                    }
                }
                ed.breakpoint_details.shrinkRetainingCapacity(n);
            }
            // A user mark the edit removed loses its note with it.
            if (ed.mark_notes.items.len > 0) {
                const gpa = ed.store.gpa;
                var n: usize = 0;
                for (ed.mark_notes.items) |note| {
                    var live = false;
                    for (ed.decos.get(.mark).items) |deco| {
                        if (deco.kind == .user_mark and deco.id == note.id) {
                            live = true;
                            break;
                        }
                    }
                    if (live) {
                        ed.mark_notes.items[n] = note;
                        n += 1;
                    } else {
                        note.deinit(gpa);
                    }
                }
                ed.mark_notes.shrinkRetainingCapacity(n);
            }
            if (any) ed.version_counter +%= 1;
        }

        // ---- views ---- (`docs/design-views.md`)

        pub fn activeView(ed: *const Self) ViewId {
            return ed.active_view;
        }

        /// How many views the document has: the focused one and the parked ones.
        pub fn viewCount(ed: *const Self) usize {
            return 1 + ed.parked.items.len;
        }

        pub fn hasView(ed: *const Self, id: ViewId) bool {
            if (id == ed.active_view) return true;
            for (ed.parked.items) |p| if (p.id == id) return true;
            return false;
        }

        /// The carets of a view that does not have the focus; null for the focused view and for an unknown id.
        pub fn parkedCarets(ed: *const Self, id: ViewId) ?[]const Selection {
            for (ed.parked.items) |p| if (p.id == id) return p.sels.items;
            return null;
        }

        /// The selections of any view of this document, the focused one included, and its primary's index; null for an unknown id. Borrowed: valid until the next command.
        pub fn viewSelections(ed: *const Self, id: ViewId) ?struct { sels: []const Selection, primary: usize } {
            if (id == ed.active_view) return .{ .sels = ed.sels.items, .primary = ed.primary };
            for (ed.parked.items) |p| if (p.id == id) return .{ .sels = p.sels.items, .primary = p.primary };
            return null;
        }

        /// The scroll of a view that does not have the focus; null for the focused view and for an unknown id.
        pub fn parkedViewport(ed: *const Self, id: ViewId) ?Viewport {
            for (ed.parked.items) |p| if (p.id == id) return p.view;
            return null;
        }

        /// A new view of this document, parked: a copy of the focused view's carets, scroll and search. `id` must not be in use (`hasView`).
        /// Nothing changes if it runs out of memory.
        pub fn addView(ed: *Self, id: ViewId) !void {
            if (ed.hasView(id)) return; // the ids are the workspace's and never reused: a stale one adds nothing
            const gpa = ed.store.gpa;
            var sels: std.ArrayList(Selection) = .empty;
            errdefer sels.deinit(gpa);
            try sels.appendSlice(gpa, ed.sels.items);
            var parked_search: ?ParkedSearch = null;
            if (ed.search) |st| parked_search = .{ .query = try gpa.dupe(u8, st.query), .case = st.case, .whole_word = st.whole_word, .regex = st.regex };
            errdefer if (parked_search) |ps| gpa.free(ps.query);
            try ed.parked.ensureUnusedCapacity(gpa, 1);
            ed.parked.appendAssumeCapacity(.{
                .id = id,
                .sels = sels,
                .primary = ed.primary,
                .selecting = ed.selecting,
                .view = ed.view,
                .search = parked_search,
            });
            ed.version_counter +%= 1;
        }

        /// Gives the focus to a parked view: its state and the focused view's trade places (the search matches of the one that comes in are
        /// found again, the completion list is dismissed). Does nothing for the focused view and for an unknown id.
        pub fn activateView(ed: *Self, id: ViewId) !void {
            return ed.swapView(id, true);
        }

        fn swapView(ed: *Self, id: ViewId, close_completion: bool) !void {
            if (id == ed.active_view) return;
            const idx = ed.parkedIndex(id) orelse return;
            const gpa = ed.store.gpa;
            // the search that comes in: the parked query and options, its matches found again. Everything it allocates is made before
            // anything changes, so a failure leaves the buffer as it was.
            var incoming: ?SearchState = null;
            if (ed.parked.items[idx].search) |ps| {
                var st: SearchState = .{ .query = try gpa.dupe(u8, ps.query), .case = ps.case, .whole_word = ps.whole_word, .regex = ps.regex };
                errdefer st.deinit(gpa);
                try ed.findInto(&st);
                incoming = st;
            }
            // from here the two states trade places; only the decorations of the incoming search can still fail to be made
            const p = &ed.parked.items[idx];
            var outgoing: ?ParkedSearch = null;
            if (ed.search) |*st| {
                // its query moves to the parked view (the matches are not kept), so no copy can fail
                outgoing = .{ .query = st.query, .case = st.case, .whole_word = st.whole_word, .regex = st.regex };
                st.matches.deinit(gpa);
            }
            if (p.search) |ps| gpa.free(ps.query);
            p.search = outgoing;
            std.mem.swap(std.ArrayList(Selection), &ed.sels, &p.sels);
            std.mem.swap(usize, &ed.primary, &p.primary);
            std.mem.swap(bool, &ed.selecting, &p.selecting);
            std.mem.swap(Viewport, &ed.view, &p.view);
            std.mem.swap(ViewId, &ed.active_view, &p.id); // the view that had the focus is the parked one now
            ed.search = incoming;
            if (close_completion) ed.closeCompletion(); // the one the focused view had was about its own caret; a look at another view leaves it
            if (ed.search) |*st| st.current = SearchOf(Self).matchFrom(st, ed.sels.items[ed.primary].start());
            try ed.publishSearch();
            ed.version_counter +%= 1;
        }

        /// `activateView` for a caller that only looks at another view (`Runtime.snapshotOf`, `Runtime.setViewWidthOf`): the completion list stays open (it is
        /// the focused view's), and the swap itself is not
        /// a change the other panes should see, so the version counter is put back as it was (`activateView` counts the swap). A layout the caller
        /// does between the two swaps (`setViewSize`) still counts; the caller puts the counter back itself (`restoreVersion`). On error nothing is
        /// counted either.
        pub fn activateViewQuiet(ed: *Self, id: ViewId) !void {
            const before = ed.version_counter;
            ed.swapView(id, false) catch |err| {
                ed.version_counter = before;
                return err;
            };
            ed.version_counter = before;
        }

        /// Sets the version counter (`version`) back to `v`: for a caller that showed a view with `activateViewQuiet` and must keep the counter
        /// steady across the round trip, so that drawing one pane does not make the other panes' snapshots look changed.
        pub fn restoreVersion(ed: *Self, v: u64) void {
            ed.version_counter = v;
        }

        /// Gives a view another id (the focused one or a parked one), keeping everything else. False, and nothing changes, for an unknown `old` and for a `new`
        /// that is already in use.
        pub fn renameView(ed: *Self, old: ViewId, new: ViewId) bool {
            if (!ed.hasView(old)) return false;
            if (ed.hasView(new)) return false;
            if (old == ed.active_view) {
                ed.active_view = new;
            } else {
                const idx = ed.parkedIndex(old) orelse return false;
                ed.parked.items[idx].id = new;
            }
            return true;
        }

        /// Forgets a parked view. False, and nothing changes, for the focused view and for an unknown id.
        pub fn dropView(ed: *Self, id: ViewId) bool {
            if (id == ed.active_view) return false;
            const idx = ed.parkedIndex(id) orelse return false;
            const gpa = ed.store.gpa;
            var gone = ed.parked.orderedRemove(idx);
            gone.sels.deinit(gpa);
            if (gone.search) |ps| gpa.free(ps.query);
            ed.version_counter +%= 1;
            return true;
        }

        fn parkedIndex(ed: *const Self, id: ViewId) ?usize {
            for (ed.parked.items, 0..) |p, i| if (p.id == id) return i;
            return null;
        }

        /// Moves every parked view's carets through `edits` (as `mapDecorations` does the decorations) and keeps its scroll inside the text.
        fn mapParked(ed: *Self, edits: []const Edit) void {
            for (ed.parked.items) |*p| {
                ed.mapSelections(p.sels.items, edits);
                ed.clampViewport(&p.view);
            }
        }

        /// Maps `sels` through `edits` in place, keeping each selection's direction and its goal column: the same arithmetic the focused view
        /// gets in `transact`. An empty selection (a caret) is a point, so both ends go where `mapStart` puts them: after text inserted at it,
        /// and at the start of a range that was replaced around it.
        fn mapSelections(ed: *Self, sels: []Selection, edits: []const Edit) void {
            for (sels) |*s| {
                if (s.isEmpty()) {
                    const at = mapStart(edits, s.head);
                    s.anchor = at;
                    s.head = at;
                } else {
                    const lo = mapStart(edits, s.start());
                    const hi = mapEnd(edits, s.end());
                    const forward = s.anchor <= s.head;
                    s.anchor = if (forward) lo else hi;
                    s.head = if (forward) hi else lo;
                }
                s.goal_col = ed.cellAt(s.head);
            }
        }

        /// Keeps a viewport inside the text as it is now: the first line is a line that exists, and the first cell is one a visible line has.
        fn clampViewport(ed: *const Self, v: *Viewport) void {
            const lines = ed.store.lineCount();
            v.top = @min(v.top, lines -| 1);
            if (v.cols == 0) {
                v.left = 0; // no width: the view cannot scroll sideways (as `Viewport.update` keeps it)
                return;
            }
            const tab = clampTabWidth(ed.tab_width);
            var widest: usize = 0;
            var l = v.top;
            const end = @min(v.top +| v.visible, lines);
            while (l < end) : (l += 1) {
                const line = ed.store.line(l);
                widest = @max(widest, width.cellOf(line, line.len, tab));
            }
            v.left = @min(v.left, widest);
        }

        // ---- debug marks ---- (moved to buffer_marks.zig)

        pub const toggleBreakpoint = MarksOf(Self).toggleBreakpoint;
        pub const removeBreakpointLine = MarksOf(Self).removeBreakpointLine;
        pub const breakpointsHash = MarksOf(Self).breakpointsHash;
        pub const breakpointLines = MarksOf(Self).breakpointLines;
        pub const breakpointInfos = MarksOf(Self).breakpointInfos;
        pub const breakpointDetail = MarksOf(Self).breakpointDetail;
        pub const setBreakpointCondition = MarksOf(Self).setBreakpointCondition;
        pub const setBreakpointLog = MarksOf(Self).setBreakpointLog;
        pub const setExecutionLine = MarksOf(Self).setExecutionLine;
        pub const executionLine = MarksOf(Self).executionLine;
        pub const setChangeMarks = MarksOf(Self).setChangeMarks;
        pub const changeMarks = MarksOf(Self).changeMarks;
        pub const jumpToChange = MarksOf(Self).jumpToChange;
        // ---- user marks ----
        pub const MarkSpec = MarksOf(Self).MarkSpec;
        pub const MarkEntry = MarksOf(Self).MarkEntry;
        pub const toggleUserMark = MarksOf(Self).toggleUserMark;
        pub const removeUserMarkLine = MarksOf(Self).removeUserMarkLine;
        pub const setMarkNote = MarksOf(Self).setMarkNote;
        pub const addMarkWithMeta = MarksOf(Self).addMarkWithMeta;
        pub const markMetaOnLine = MarksOf(Self).markMetaOnLine;
        pub const setMarkStatus = MarksOf(Self).setMarkStatus;
        pub const userMarkIsAgent = MarksOf(Self).userMarkIsAgent;
        pub const markNoteOnLine = MarksOf(Self).markNoteOnLine;
        pub const userMarkIdOnLine = MarksOf(Self).userMarkIdOnLine;
        pub const userMarkEntries = MarksOf(Self).userMarkEntries;
        pub const userMarkCount = MarksOf(Self).userMarkCount;
        pub const clearUserMarks = MarksOf(Self).clearUserMarks;
        pub const applyUserMarks = MarksOf(Self).applyUserMarks;

        // ---- completion ---- (moved to buffer_completion.zig)

        pub const completionOpen = CompletionOf(Self).completionOpen;
        pub const offerCompletion = CompletionOf(Self).offerCompletion;
        pub const refreshCompletion = CompletionOf(Self).refreshCompletion;
        pub const closeCompletion = CompletionOf(Self).closeCompletion;
        pub const completionMove = CompletionOf(Self).completionMove;
        pub const acceptCompletion = CompletionOf(Self).acceptCompletion;
        pub const completionWindow = CompletionOf(Self).completionWindow;

        // ---- search ---- (moved to buffer_search.zig)

        pub const searchStatus = SearchOf(Self).searchStatus;
        pub const findInto = SearchOf(Self).findInto;
        pub const matchFrom = SearchOf(Self).matchFrom;
        pub const publishSearch = SearchOf(Self).publishSearch;
        pub const selectCurrentMatch = SearchOf(Self).selectCurrentMatch;
        pub const startSearch = SearchOf(Self).startSearch;
        pub const clearSearch = SearchOf(Self).clearSearch;
        pub const refreshSearch = SearchOf(Self).refreshSearch;
        pub const searchStep = SearchOf(Self).searchStep;
        pub const replaceCurrent = SearchOf(Self).replaceCurrent;
        pub const replaceAll = SearchOf(Self).replaceAll;
        pub const deleteEverywhere = SearchOf(Self).deleteEverywhere;

        // ---- words ---- (moved to buffer_lines.zig)

        pub const deleteWord = LinesOf(Self).deleteWord;

        // ---- lines ---- (moved to buffer_lines.zig)

        pub const newlineEverywhere = LinesOf(Self).newlineEverywhere;
        pub const newlineWith = LinesOf(Self).newlineWith;
        pub const typeWith = LinesOf(Self).typeWith;
        pub const deleteBackWith = LinesOf(Self).deleteBackWith;
        pub const duplicateLines = LinesOf(Self).duplicateLines;
        pub const deleteLines = LinesOf(Self).deleteLines;
        pub const moveLines = LinesOf(Self).moveLines;
        pub const indentLines = LinesOf(Self).indentLines;
        pub const toggleComment = LinesOf(Self).toggleComment;
        pub const lineBlocks = LinesOf(Self).lineBlocks;
        pub const blockOf = LinesOf(Self).blockOf;
        pub const appendLineText = LinesOf(Self).appendLineText;
        pub const setSelectionsAfter = LinesOf(Self).setSelectionsAfter;
        pub const changeCase = LinesOf(Self).changeCase;
        pub const insertSequence = LinesOf(Self).insertSequence;
        pub const trimTrailing = LinesOf(Self).trimTrailing;
        pub const sortLines = LinesOf(Self).sortLines;
        pub const lineLess = LinesOf(Self).lineLess;
        pub const lastByte = LinesOf(Self).lastByte;

        // ---- the one place text changes ----

        /// `transact`, with the change marked as `author`'s. For `user_author` it is `transact` exactly (the view that made it is the focused one). For a peer the
        /// undo step has no view (`no_view`), so undoing it maps every view's carets and restores none; `topUndoAuthor` says whose it is.
        ///
        /// Applies `edits` (ascending and not overlapping) as one undo step. Everything that can fail is done before
        /// anything changes, so on an error nothing has.
        pub fn transactBy(ed: *Self, edits: []const Edit, after: After, author: Author) !void {
            if (edits.len == 0) return;
            const gpa = ed.store.gpa;

            var growth: usize = 0;
            for (edits) |e| growth += e.text.len -| (e.end - e.start);

            const before = try gpa.dupe(Selection, ed.sels.items);
            errdefer gpa.free(before);
            const records = try gpa.alloc(EditRecord, edits.len);
            var made: usize = 0;
            errdefer {
                for (records[0..made]) |r| {
                    gpa.free(r.removed);
                    gpa.free(r.inserted);
                }
                gpa.free(records);
            }
            for (edits, records) |e, *r| {
                const removed = try ed.store.copyRange(gpa, e.start, e.end);
                errdefer gpa.free(removed);
                const inserted = try gpa.dupe(u8, e.text);
                r.* = .{ .pre_start = e.start, .removed = removed, .inserted = inserted };
                made += 1;
            }
            const new_len = switch (after) {
                .cursor_after => edits.len,
                .keep => ed.sels.items.len,
            };
            const after_buf = try gpa.alloc(Selection, new_len);
            errdefer gpa.free(after_buf);
            try ed.store.reserve(growth);
            try ed.sels.ensureTotalCapacity(gpa, new_len);
            try ed.undo_stack.ensureUnusedCapacity(gpa, 1);
            try ed.changes.ensureUnusedCapacity(gpa, 1);

            // from here nothing fails
            const first = edits[0].start;
            const last_end = edits[edits.len - 1].end;
            const first_pt = ed.pointAt(first);
            const last_end_pt = ed.pointAt(last_end);
            const old_primary = ed.sels.items[ed.primary];
            const primary_before = ed.primary;
            var i = edits.len;
            while (i > 0) {
                i -= 1;
                ed.store.replace(edits[i].start, edits[i].end, edits[i].text) catch unreachable;
            }
            var primary: usize = 0;
            switch (after) {
                .cursor_after => {
                    var delta: isize = 0;
                    for (edits, after_buf, 0..) |e, *s, k| {
                        const pos: usize = @intCast(@as(isize, @intCast(e.start)) + delta + @as(isize, @intCast(e.text.len)));
                        delta += @as(isize, @intCast(e.text.len)) - @as(isize, @intCast(e.end - e.start));
                        s.* = .{ .anchor = pos, .head = pos, .goal_col = ed.cellAt(pos) };
                        if (e.start <= old_primary.start()) primary = k;
                    }
                },
                .keep => {
                    for (before, after_buf) |old, *s| {
                        const lo = mapStart(edits, old.start());
                        const hi = mapEnd(edits, old.end());
                        const forward = old.anchor <= old.head;
                        const head = if (forward) hi else lo;
                        s.* = .{ .anchor = if (forward) lo else hi, .head = head, .goal_col = ed.cellAt(head) };
                    }
                    primary = ed.primary;
                },
            }
            ed.sels.clearRetainingCapacity();
            ed.sels.appendSliceAssumeCapacity(after_buf);
            ed.primary = primary;
            ed.normalize();
            @memcpy(after_buf[0..ed.sels.items.len], ed.sels.items);

            ed.text_version +%= 1;
            ed.mapDecorations(edits);
            ed.mapParked(edits);
            var net: isize = 0;
            for (edits) |e| net += @as(isize, @intCast(e.text.len)) - @as(isize, @intCast(e.end - e.start));
            ed.noteChange(first, last_end, @intCast(@as(isize, @intCast(last_end)) + net), first_pt, last_end_pt);
            ed.undo_stack.appendAssumeCapacity(.{
                .edits = records,
                .before = before,
                .after = after_buf,
                .after_len = ed.sels.items.len,
                .primary_before = primary_before,
                .primary_after = ed.primary,
                .view = if (author == user_author) ed.active_view else no_view,
                .serial = ed.next_serial,
                .author = author,
            });
            ed.next_serial +%= 1;
            for (ed.redo_stack.items) |t| freeTransaction(gpa, t);
            ed.redo_stack.clearRetainingCapacity();
        }

        /// The user's own change: `transactBy` with `user_author`, so the view that made it gets its carets back on undo.
        pub fn transact(ed: *Self, edits: []const Edit, after: After) !void {
            return ed.transactBy(edits, after, user_author);
        }

        fn mapStart(edits: []const Edit, off: usize) usize {
            var delta: isize = 0;
            for (edits) |e| {
                if (off < e.start) break;
                if (off >= e.end) {
                    delta += @as(isize, @intCast(e.text.len)) - @as(isize, @intCast(e.end - e.start));
                    continue;
                }
                return @intCast(@as(isize, @intCast(e.start)) + delta); // inside a replaced range: its start
            }
            return @intCast(@as(isize, @intCast(off)) + delta);
        }

        fn mapEnd(edits: []const Edit, off: usize) usize {
            var delta: isize = 0;
            for (edits) |e| {
                if (off <= e.start) break;
                if (off >= e.end) {
                    delta += @as(isize, @intCast(e.text.len)) - @as(isize, @intCast(e.end - e.start));
                    continue;
                }
                return @intCast(@as(isize, @intCast(e.start)) + delta + @as(isize, @intCast(e.text.len))); // inside: its end
            }
            return @intCast(@as(isize, @intCast(off)) + delta);
        }

        /// Whose change `undo` would take back now: null when there is nothing to undo.
        pub fn topUndoAuthor(ed: *const Self) ?Author {
            if (ed.undo_stack.items.len == 0) return null;
            return ed.undo_stack.items[ed.undo_stack.items.len - 1].author;
        }

        fn undo(ed: *Self) !void {
            const gpa = ed.store.gpa;
            if (ed.undo_stack.items.len == 0) return;
            const t = ed.undo_stack.items[ed.undo_stack.items.len - 1];
            // the view that made the change has the focus: its carets go back as they were. Another view has it: that view's carets are
            // moved through the undo like any edit, and the carets the change started from go back to the parked view that made it
            // (`docs/design-views.md`, decision 2). A view that is gone restores nothing.
            const same_view = t.view == ed.active_view;
            const owner = if (same_view) null else ed.parkedIndex(t.view);
            var growth: usize = 0;
            for (t.edits) |r| growth += r.removed.len -| r.inserted.len;
            try ed.store.reserve(growth);
            if (same_view) try ed.sels.ensureTotalCapacity(gpa, t.before.len);
            if (owner) |oi| try ed.parked.items[oi].sels.ensureTotalCapacity(gpa, t.before.len);
            try ed.redo_stack.ensureUnusedCapacity(gpa, 1);
            try ed.changes.ensureUnusedCapacity(gpa, 1);
            // the undo as edits of the text as it is now, to move the decorations and describe the change
            const maps = try gpa.alloc(Edit, t.edits.len);
            defer gpa.free(maps);
            var net: isize = 0;
            for (t.edits, maps, 0..) |r, *m, k| {
                const at = postStart(t.edits, k);
                m.* = .{ .start = at, .end = at + r.inserted.len, .text = r.removed };
                net += @as(isize, @intCast(r.removed.len)) - @as(isize, @intCast(r.inserted.len));
            }
            // from here nothing fails
            const first = maps[0].start;
            const last_end = maps[maps.len - 1].end;
            const first_pt = ed.pointAt(first);
            const last_end_pt = ed.pointAt(last_end);
            _ = ed.undo_stack.pop();
            var i = t.edits.len;
            while (i > 0) {
                i -= 1;
                const at = postStart(t.edits, i);
                ed.store.replace(at, at + t.edits[i].inserted.len, t.edits[i].removed) catch unreachable;
            }
            if (same_view) {
                ed.sels.clearRetainingCapacity();
                ed.sels.appendSliceAssumeCapacity(t.before);
                ed.primary = t.primary_before;
            }
            ed.text_version +%= 1;
            ed.mapDecorations(maps);
            ed.mapParked(maps);
            if (!same_view) {
                ed.mapSelections(ed.sels.items, maps);
                if (owner) |oi| ed.restoreParked(oi, t.before, t.primary_before);
            }
            ed.noteChange(first, last_end, @intCast(@as(isize, @intCast(last_end)) + net), first_pt, last_end_pt);
            ed.redo_stack.appendAssumeCapacity(t);
        }

        fn redo(ed: *Self) !void {
            const gpa = ed.store.gpa;
            if (ed.redo_stack.items.len == 0) return;
            const t = ed.redo_stack.items[ed.redo_stack.items.len - 1];
            const same_view = t.view == ed.active_view;
            const owner = if (same_view) null else ed.parkedIndex(t.view);
            var growth: usize = 0;
            for (t.edits) |r| growth += r.inserted.len -| r.removed.len;
            try ed.store.reserve(growth);
            if (same_view) try ed.sels.ensureTotalCapacity(gpa, t.after_len);
            if (owner) |oi| try ed.parked.items[oi].sels.ensureTotalCapacity(gpa, t.after_len);
            try ed.undo_stack.ensureUnusedCapacity(gpa, 1);
            try ed.changes.ensureUnusedCapacity(gpa, 1);
            const maps = try gpa.alloc(Edit, t.edits.len);
            defer gpa.free(maps);
            var net: isize = 0;
            for (t.edits, maps) |r, *m| {
                m.* = .{ .start = r.pre_start, .end = r.pre_start + r.removed.len, .text = r.inserted };
                net += @as(isize, @intCast(r.inserted.len)) - @as(isize, @intCast(r.removed.len));
            }
            const first = maps[0].start;
            const last_end = maps[maps.len - 1].end;
            const first_pt = ed.pointAt(first);
            const last_end_pt = ed.pointAt(last_end);
            _ = ed.redo_stack.pop();
            var i = t.edits.len;
            while (i > 0) {
                i -= 1;
                const r = t.edits[i];
                ed.store.replace(r.pre_start, r.pre_start + r.removed.len, r.inserted) catch unreachable;
            }
            if (same_view) {
                ed.sels.clearRetainingCapacity();
                ed.sels.appendSliceAssumeCapacity(t.after[0..t.after_len]);
                ed.primary = t.primary_after;
            }
            ed.text_version +%= 1;
            ed.mapDecorations(maps);
            ed.mapParked(maps);
            if (!same_view) {
                ed.mapSelections(ed.sels.items, maps);
                if (owner) |oi| ed.restoreParked(oi, t.after[0..t.after_len], t.primary_after);
            }
            ed.noteChange(first, last_end, @intCast(@as(isize, @intCast(last_end)) + net), first_pt, last_end_pt);
            ed.undo_stack.appendAssumeCapacity(t);
        }

        /// Puts the carets a transaction started (undo) or ended (redo) with back on a parked view: the view that made the change.
        /// Its capacity was made before the text changed, so this cannot fail.
        fn restoreParked(ed: *Self, idx: usize, sels: []const Selection, primary: usize) void {
            const p = &ed.parked.items[idx];
            p.sels.clearRetainingCapacity();
            p.sels.appendSliceAssumeCapacity(sels);
            p.primary = @min(primary, p.sels.items.len - 1);
        }

        /// Where edit `i` of a transaction starts in the text after the transaction.
        fn postStart(edits: []const EditRecord, i: usize) usize {
            var delta: isize = 0;
            for (edits[0..i]) |r| delta += @as(isize, @intCast(r.inserted.len)) - @as(isize, @intCast(r.removed.len));
            return @intCast(@as(isize, @intCast(edits[i].pre_start)) + delta);
        }
    };
}

pub const Buffer = BufferOf(ChunkTreeText);

fn freeTransaction(gpa: std.mem.Allocator, t: Transaction) void {
    for (t.edits) |r| {
        gpa.free(r.removed);
        gpa.free(r.inserted);
    }
    gpa.free(t.edits);
    gpa.free(t.before);
    gpa.free(t.after);
}

/// The text of a sequence value: a decimal number, or a spreadsheet-style name (A, B, ... Z, AA, ...).
pub fn sequenceText(a: std.mem.Allocator, kind: SequenceKind, value: i64) ![]const u8 {
    switch (kind) {
        .numbers => return std.fmt.allocPrint(a, "{d}", .{value}),
        .letters_upper, .letters_lower => {
            if (value < 1) return "";
            const base: u8 = if (kind == .letters_upper) 'A' else 'a';
            var digits: std.ArrayList(u8) = .empty;
            var n: u64 = @intCast(value);
            while (n > 0) {
                n -= 1;
                try digits.append(a, base + @as(u8, @intCast(n % 26)));
                n /= 26;
            }
            std.mem.reverse(u8, digits.items);
            return digits.items;
        },
    }
}

// ---- tests ----

fn make(contents: []const u8) !Buffer {
    var ed = try Buffer.init(std.testing.allocator);
    errdefer ed.deinit();
    try ed.load(contents);
    return ed;
}

fn expectBufferText(ed: *const Buffer, want: []const u8) !void {
    try text_mod.expectEqual(ed.text(), want);
}

fn expectHeads(ed: *const Buffer, want: []const usize) !void {
    try std.testing.expectEqual(want.len, ed.selections().len);
    for (want, ed.selections()) |w, s| try std.testing.expectEqual(w, s.head);
}

test "inserting and removing keeps offsets on codepoint boundaries" {
    var b: Text = .{ .gpa = std.testing.allocator };
    defer b.deinit();
    try b.insert(0, "héllo\nworld");
    try std.testing.expectEqual(@as(usize, 2), b.lineCount());
    try std.testing.expectEqualStrings("héllo", b.line(0));
    try std.testing.expectEqual(@as(usize, 1), b.prev(3)); // back over the two bytes of é, to its start
    try std.testing.expectEqual(@as(usize, 3), b.next(1));
    try std.testing.expectEqual(@as(usize, 2), b.column(3)); // h, é: codepoints, not bytes
    b.remove(1, 3);
    try std.testing.expectEqualStrings("hllo", b.line(0));
}

test "up and down keep the column the caret aimed for across a short line" {
    var ed = try make("abcdef\nx\nabcdef");
    defer ed.deinit();
    try ed.run(.{ .move = .{ .to_line_col = .{ .line = 0, .col = 4 } } });
    try ed.run(.{ .move = .{ .lines = 1 } });
    try std.testing.expectEqual(@as(usize, 1), ed.position().line); // clamped to the short line
    try ed.run(.{ .move = .{ .lines = 1 } });
    try std.testing.expectEqual(@as(usize, 4), ed.position().col); // and the aim is back
}

test "typing, backspace over a multibyte character, and enter" {
    var ed = try make("");
    defer ed.deinit();
    try ed.run(.{ .insert = "aé" });
    try ed.run(.delete_back);
    try expectBufferText(&ed, "a");
    try ed.run(.newline);
    try ed.run(.{ .insert = "b" });
    try expectBufferText(&ed, "a\nb");
    try ed.run(.{ .move = .line_start });
    try expectHeads(&ed, &.{2});
}

test "going past the first or the last line ends at the very start or the very end" {
    var ed = try make("abc\nde\nfghij");
    defer ed.deinit();
    try ed.run(.{ .move = .{ .to_line_col = .{ .line = 1, .col = 1 } } });

    try ed.run(.{ .move = .{ .lines = -1 } }); // to the first line, same column
    try expectHeads(&ed, &.{1});
    try ed.run(.{ .move = .{ .lines = -1 } }); // nowhere further: the very start
    try expectHeads(&ed, &.{0});
    try ed.run(.{ .move = .{ .lines = -1 } });
    try expectHeads(&ed, &.{0});

    try ed.run(.{ .move = .{ .lines = 1 } });
    try ed.run(.{ .move = .{ .lines = 1 } });
    try std.testing.expectEqual(@as(usize, 2), ed.position().line);
    try ed.run(.{ .move = .{ .lines = 1 } }); // past the last line: the very end
    try expectHeads(&ed, &.{ed.text().len()});
    try ed.run(.{ .move = .{ .lines = 1 } });
    try expectHeads(&ed, &.{ed.text().len()});

    try ed.run(.{ .move = .{ .lines = -1 } }); // after the jump the aim is the new place
    try std.testing.expectEqual(@as(usize, 1), ed.position().line);
}

test "a page is the rows the view shows: one that does not fit goes to the line, and the next to the very start or end" {
    var ed = try make("1\n2\n3");
    defer ed.deinit();
    ed.setViewSize(10);
    try ed.run(.{ .move = .{ .to_line_col = .{ .line = 1, .col = 0 } } });
    try ed.run(.{ .move = .page_up });
    try expectHeads(&ed, &.{0});
    try ed.run(.{ .move = .page_down });
    try std.testing.expectEqual(@as(usize, 2), ed.position().line);
    try ed.run(.{ .move = .page_down });
    try expectHeads(&ed, &.{ed.text().len()});
}

test "a page moves by as many lines as the view has rows" {
    var ed = try make("a\nb\nc\nd\ne\nf\ng\nh\ni\nj");
    defer ed.deinit();
    ed.setViewSize(4);
    try ed.run(.{ .move = .page_down });
    try std.testing.expectEqual(@as(usize, 4), ed.position().line);
    try ed.run(.{ .move = .page_down });
    try std.testing.expectEqual(@as(usize, 8), ed.position().line);
    ed.setViewSize(2);
    try ed.run(.{ .move = .page_up });
    try std.testing.expectEqual(@as(usize, 6), ed.position().line);
}

test "a command brings the caret into view, and the wheel does not move it or get undone" {
    var ed = try make("1\n2\n3\n4\n5\n6\n7\n8");
    defer ed.deinit();
    ed.setViewSize(3);
    try std.testing.expectEqual(@as(usize, 0), ed.viewport().top);

    try ed.run(.{ .move = .{ .lines = 5 } }); // line 6, below a view of 3 rows: the view follows
    ed.setViewSize(3);
    try std.testing.expectEqual(@as(usize, 3), ed.viewport().top);

    try ed.run(.{ .scroll_lines = -100 }); // the wheel: to the top, the caret stays on line 6
    ed.setViewSize(3);
    try std.testing.expectEqual(@as(usize, 0), ed.viewport().top);
    try std.testing.expectEqual(@as(usize, 5), ed.position().line);

    try ed.run(.{ .insert = "x" }); // any other command shows the caret again
    ed.setViewSize(3);
    try std.testing.expectEqual(@as(usize, 3), ed.viewport().top);
}

test "a single line: up goes to the start, down to the end" {
    var ed = try make("hello");
    defer ed.deinit();
    try ed.run(.{ .move = .{ .to_line_col = .{ .line = 0, .col = 2 } } });
    try ed.run(.{ .move = .{ .lines = -1 } });
    try expectHeads(&ed, &.{0});
    try ed.run(.{ .move = .{ .lines = 1 } });
    try expectHeads(&ed, &.{5});
}

test "loading replaces the text and puts one caret at the start, with no history" {
    var ed = try make("one\ntwo");
    defer ed.deinit();
    try ed.run(.add_cursor_below);
    try ed.run(.{ .insert = "x" });
    try ed.load("héllo");
    try expectHeads(&ed, &.{0});
    try expectBufferText(&ed, "héllo");
    try ed.run(.undo); // nothing to undo: the history went with the old text
    try expectBufferText(&ed, "héllo");
}

test "undoing back to the saved text is not modified; a new edit after undoing is" {
    var ed = try make("abc");
    defer ed.deinit();
    try std.testing.expect(!ed.isDirty());
    try ed.run(.{ .insert = "x" });
    try std.testing.expect(ed.isDirty());
    try ed.run(.undo);
    try std.testing.expect(!ed.isDirty());
    try ed.run(.redo);
    try std.testing.expect(ed.isDirty());
    ed.markSaved();
    try std.testing.expect(!ed.isDirty());
    try ed.run(.{ .insert = "y" });
    try std.testing.expect(ed.isDirty());
    try ed.run(.undo);
    try std.testing.expect(!ed.isDirty()); // back to the saved step
    try ed.run(.undo);
    try std.testing.expect(ed.isDirty()); // before the saved step
    try ed.run(.{ .insert = "z" }); // a different step now where the saved one was
    try std.testing.expect(ed.isDirty());
    try ed.run(.undo);
    try ed.run(.redo);
    try std.testing.expect(ed.isDirty());
}

test "the position is in lines, codepoints and bytes" {
    var ed = try make("ab\nhéllo");
    defer ed.deinit();
    try ed.run(.{ .move = .{ .to_line_col = .{ .line = 1, .col = 3 } } }); // after h, é, l
    const p = ed.position();
    try std.testing.expectEqual(@as(usize, 1), p.line);
    try std.testing.expectEqual(@as(usize, 3), p.col);
    try std.testing.expectEqual(@as(usize, 4), p.byte_in_line); // é is two bytes
    try std.testing.expectEqualStrings("hél", ed.text().line(p.line)[0..p.byte_in_line]);
}

test "a caret on each line: typing goes to all of them, and it is one undo step" {
    var ed = try make("a\nb\nc");
    defer ed.deinit();
    try ed.run(.add_cursor_below);
    try ed.run(.add_cursor_below);
    try expectHeads(&ed, &.{ 0, 2, 4 });

    try ed.run(.{ .insert = "x" });
    try expectBufferText(&ed, "xa\nxb\nxc");
    try expectHeads(&ed, &.{ 1, 4, 7 });

    try ed.run(.undo); // one step for all three
    try expectBufferText(&ed, "a\nb\nc");
    try expectHeads(&ed, &.{ 0, 2, 4 });
    try ed.run(.redo);
    try expectBufferText(&ed, "xa\nxb\nxc");
    try expectHeads(&ed, &.{ 1, 4, 7 });
}

test "carets that land in the same place become one, and a click leaves a single caret" {
    var ed = try make("ab\nab");
    defer ed.deinit();
    try ed.run(.add_cursor_below);
    try std.testing.expectEqual(@as(usize, 2), ed.selections().len);
    try ed.run(.{ .move = .{ .lines = -1 } }); // both go to the start of the text
    try expectHeads(&ed, &.{0});

    try ed.run(.add_cursor_below);
    try ed.run(.{ .move = .{ .to = 4 } });
    try expectHeads(&ed, &.{4});
}

test "backspace with carets next to each other deletes each once, and undo brings them back" {
    var ed = try make("abc");
    defer ed.deinit();
    ed.sels.clearRetainingCapacity();
    try ed.sels.appendSlice(std.testing.allocator, &.{ .{ .anchor = 1, .head = 1 }, .{ .anchor = 2, .head = 2 } });
    try ed.run(.delete_back);
    try expectBufferText(&ed, "c");
    try expectHeads(&ed, &.{0}); // the two carets met
    try ed.run(.undo);
    try expectBufferText(&ed, "abc");
    try expectHeads(&ed, &.{ 1, 2 });
}

test "selection mode extends, a plain move collapses to the edge, and typing replaces the selection" {
    var ed = try make("hello world");
    defer ed.deinit();
    try ed.run(.toggle_selecting);
    for (0..5) |_| try ed.run(.{ .move = .right });
    try std.testing.expectEqual(@as(usize, 0), ed.selections()[0].anchor);
    try std.testing.expectEqual(@as(usize, 5), ed.selections()[0].head);
    try ed.run(.{ .insert = "X" });
    try expectBufferText(&ed, "X world");
    try expectHeads(&ed, &.{1});

    try ed.run(.toggle_selecting); // off: moves move again
    try ed.run(.{ .extend = .right }); // shift + a move extends anyway
    try ed.run(.{ .extend = .right });
    try std.testing.expectEqual(@as(usize, 3), ed.selections()[0].end());
    try ed.run(.{ .move = .left }); // a plain move from a selection goes to its edge
    try expectHeads(&ed, &.{1});
}

test "collapse keeps the primary caret alone, and select all covers the text" {
    var ed = try make("a\nb");
    defer ed.deinit();
    try ed.run(.add_cursor_below);
    try ed.run(.collapse);
    try std.testing.expectEqual(@as(usize, 1), ed.selections().len);
    try ed.run(.select_all);
    try std.testing.expectEqual(@as(usize, 0), ed.selections()[0].start());
    try std.testing.expectEqual(@as(usize, 3), ed.selections()[0].end());
}

test "change case acts on what is selected and keeps the selection" {
    var ed = try make("hello big world");
    defer ed.deinit();
    try ed.run(.select_all);
    try ed.run(.{ .change_case = .upper });
    try expectBufferText(&ed, "HELLO BIG WORLD");
    try ed.run(.{ .change_case = .title });
    try expectBufferText(&ed, "Hello Big World");
    try ed.run(.{ .change_case = .lower });
    try expectBufferText(&ed, "hello big world");
    try std.testing.expectEqual(@as(usize, 15), ed.selections()[0].end()); // still selected
    try ed.run(.undo);
    try expectBufferText(&ed, "Hello Big World");
}

test "a sequence goes one value to each caret, top to bottom" {
    var ed = try make("\n\n");
    defer ed.deinit();
    try ed.run(.add_cursor_below);
    try ed.run(.add_cursor_below);
    try ed.run(.{ .insert_sequence = .{} });
    try expectBufferText(&ed, "1\n2\n3");
    try ed.run(.undo);
    try expectBufferText(&ed, "\n\n");

    try ed.run(.{ .insert_sequence = .{ .kind = .letters_upper } });
    try expectBufferText(&ed, "A\nB\nC");
    try ed.run(.undo);
    try ed.run(.{ .insert_sequence = .{ .start = 10, .step = -5 } });
    try expectBufferText(&ed, "10\n5\n0");
}

test "sequence values: numbers and spreadsheet-style letters" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("-3", try sequenceText(a, .numbers, -3));
    try std.testing.expectEqualStrings("A", try sequenceText(a, .letters_upper, 1));
    try std.testing.expectEqualStrings("Z", try sequenceText(a, .letters_upper, 26));
    try std.testing.expectEqualStrings("AA", try sequenceText(a, .letters_upper, 27));
    try std.testing.expectEqualStrings("ab", try sequenceText(a, .letters_lower, 28));
    try std.testing.expectEqualStrings("", try sequenceText(a, .letters_upper, 0));
}

test "trimming takes the trailing spaces off every line a selection touches, once" {
    var ed = try make("a  \nb\t \nc");
    defer ed.deinit();
    try ed.run(.select_all);
    try ed.run(.trim_trailing);
    try expectBufferText(&ed, "a\nb\nc");
    try std.testing.expectEqual(@as(usize, 5), ed.selections()[0].end());
    try ed.run(.undo);
    try expectBufferText(&ed, "a  \nb\t \nc");
}

test "sorting orders the lines a selection spans, and leaves a one-line selection alone" {
    var ed = try make("c\na\nb");
    defer ed.deinit();
    try ed.run(.select_all);
    try ed.run(.{ .sort_lines = .{} });
    try expectBufferText(&ed, "a\nb\nc");
    try ed.run(.{ .sort_lines = .{ .descending = true } });
    try expectBufferText(&ed, "c\nb\na");

    try ed.run(.collapse);
    try ed.run(.{ .sort_lines = .{} }); // a caret: nothing to sort
    try expectBufferText(&ed, "c\nb\na");
}

test "a recording replays the commands, and a new recording replaces it" {
    var ed = try make("a\nb\nc");
    defer ed.deinit();
    try ed.run(.record_start);
    try ed.run(.{ .insert = "x" });
    try ed.run(.{ .move = .{ .lines = 1 } });
    try ed.run(.record_stop);
    try expectBufferText(&ed, "xa\nb\nc");

    try ed.run(.replay);
    try expectBufferText(&ed, "xa\nbx\nc");

    try ed.run(.record_start);
    try ed.run(.{ .insert = "-" });
    try ed.run(.record_stop);
    try ed.run(.replay);
    const whole = try ed.text().toOwned(std.testing.allocator);
    defer std.testing.allocator.free(whole);
    try std.testing.expect(std.mem.indexOf(u8, whole, "--") != null);
}

test "a replay finds the search matches again after each command, as typing does" {
    const start = "a b a b a";
    // typed by hand: the first match is replaced by text that holds another one, the next match is found in the text as it is now
    var live = try make(start);
    defer live.deinit();
    try live.run(.{ .search = .{ .query = "a" } });
    try live.run(.{ .insert = "a a" });
    try live.run(.search_next);
    try live.run(.{ .insert = "!" });
    const want = try live.text().toOwned(std.testing.allocator);
    defer std.testing.allocator.free(want);

    var rec = try make(start);
    defer rec.deinit();
    try rec.run(.{ .search = .{ .query = "a" } });
    try rec.run(.record_start);
    try rec.run(.{ .insert = "a a" });
    try rec.run(.search_next);
    try rec.run(.{ .insert = "!" });
    try rec.run(.record_stop);
    try expectBufferText(&rec, want);
    // back to where the recording started, and the same again from the recording
    try rec.load(start);
    try rec.run(.{ .search = .{ .query = "a" } });
    try rec.run(.replay);
    try expectBufferText(&rec, want);
}

test "what to draw on a line: the selected ranges, the extra carets and the primary caret" {
    var ed = try make("abcd\nef");
    defer ed.deinit();
    try ed.run(.{ .move = .right });
    try ed.run(.{ .extend = .right });
    try ed.run(.{ .extend = .right }); // selects "bc"
    try ed.run(.add_cursor_below); // a caret at the end of "ef", the new primary

    const first = ed.marks(0);
    try std.testing.expectEqual(@as(usize, 1), first.selected().len);
    try std.testing.expectEqual(Range{ .start = 1, .end = 3 }, first.selected()[0]);
    try std.testing.expectEqual(@as(?usize, null), first.primary);
    try std.testing.expectEqualSlices(usize, &.{3}, first.extraCarets());

    const second = ed.marks(1);
    try std.testing.expectEqual(@as(?usize, 2), second.primary);
    try std.testing.expectEqual(@as(usize, 0), second.selected().len);
}

fn everythingOnce(gpa: std.mem.Allocator) !void {
    var ed = try Buffer.init(gpa);
    defer ed.deinit();
    try ed.load("b\na\nc  ");
    try ed.run(.add_cursor_below);
    try ed.run(.add_cursor_below);
    try ed.run(.{ .insert = "x" });
    try ed.run(.undo);
    try ed.run(.redo);
    try ed.run(.select_all);
    try ed.run(.{ .sort_lines = .{} });
    try ed.run(.trim_trailing);
    try ed.run(.{ .change_case = .upper });
    try ed.run(.record_start);
    try ed.run(.{ .insert = "y" });
    try ed.run(.record_stop);
    try ed.run(.replay);
    try ed.run(.undo);
}

test "running out of memory at any point leaves nothing leaked and the editor usable" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, everythingOnce, .{});
}

test {
    _ = @import("viewport.zig");
    _ = @import("brackets.zig");
    _ = @import("runtime_structure_test.zig");
    _ = @import("runtime_autoclose_test.zig");
    _ = @import("actions.zig");
    _ = @import("snapshot.zig");
    _ = @import("workspace.zig");
    _ = @import("runtime.zig");
    _ = @import("conformance.zig");
    _ = @import("completion.zig");
    _ = @import("completion_buffer_test.zig");
    _ = @import("debug_buffer_test.zig");
    _ = @import("runtime_agent_test.zig");
    _ = @import("runtime_completion_test.zig");
    _ = @import("runtime_debug_test.zig");
    _ = @import("runtime_navigation_test.zig");
    _ = @import("runtime_format_test.zig");
    _ = @import("runtime_actions_test.zig");
    _ = @import("runtime_references_test.zig");
    _ = @import("runtime_diagnostics_test.zig");
    _ = @import("runtime_symbols_test.zig");
    _ = @import("runtime_places_test.zig");
    _ = @import("runtime_close_test.zig");
    _ = @import("runtime_recent_test.zig");
    _ = @import("runtime_changes_test.zig");
    _ = @import("runtime_breakpoints_test.zig");
    _ = @import("runtime_rename_test.zig");
    _ = @import("runtime_replace_test.zig");
    _ = @import("words.zig");
    _ = @import("words_test.zig");
    _ = @import("mouse_test.zig");
    _ = @import("runtime_search_test.zig");
    _ = @import("vcs_marks_test.zig");
    _ = @import("runtime_vcs_test.zig");
    _ = @import("lines_test.zig");
    _ = @import("runtime_files_test.zig");
    _ = @import("runtime_save_test.zig");
    _ = @import("runtime_eol_test.zig");
    _ = @import("eol.zig");
    _ = @import("runtime_file_facts_test.zig");
    _ = @import("runtime_settings_test.zig");
    _ = @import("runtime_servers_test.zig");
    _ = @import("runtime_fixes_test.zig");
    _ = @import("runtime_inject_test.zig");
    _ = @import("runtime_health_test.zig");
    _ = @import("runtime_launch_test.zig");
    _ = @import("runtime_debug_panel_test.zig");
    _ = @import("runtime_unverified_test.zig");
    _ = @import("runtime_breakpoint_rows_test.zig");
    _ = @import("runtime_breakpoint_details_test.zig");
    _ = @import("runtime_session_test.zig");
    _ = @import("runtime_recover_test.zig");
    _ = @import("runtime_diskchecks_test.zig");
    _ = @import("watcher_test.zig");
    _ = @import("runtime_watch_test.zig");
    _ = @import("runtime_watch_vcs_test.zig");
    _ = @import("runtime_diff_test.zig");
    _ = @import("runtime_vcs_more_test.zig");
    _ = @import("runtime_tree_test.zig");
    _ = @import("runtime_marks_test.zig");
    _ = @import("runtime_themes_test.zig");
    _ = @import("launch_default.zig");
    _ = @import("runtime_why_test.zig");
    _ = @import("runtime_shebang_test.zig");
    _ = @import("runtime_root_test.zig");
    _ = @import("runtime_tidy_test.zig");
    _ = @import("runtime_bytes_test.zig");
    _ = @import("runtime_read_test.zig");
    _ = @import("runtime_edit_test.zig");
    _ = @import("settings.zig");
    _ = @import("atomic_write.zig");
    _ = @import("width.zig");
    _ = @import("search.zig");
    _ = @import("regex.zig");
    _ = @import("runtime_regex_test.zig");
    _ = @import("views_test.zig");
    _ = @import("workspace_views_test.zig");
    _ = @import("runtime_views_test.zig");
    _ = @import("fuzz_test.zig");
}
