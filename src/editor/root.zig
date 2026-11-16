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
pub const Runtime = @import("runtime.zig").Runtime;
/// What the runtime reports on its own: a file saved, reloaded, changed under unsaved edits, deleted, a command that failed.
pub const Event = @import("runtime.zig").Event;
pub const DirEntry = @import("runtime.zig").DirEntry;
/// The catalog of named actions a host can bind or list: ids, labels, descriptions.
pub const actions = @import("actions.zig");
/// Everything a host needs to paint one frame, in one reusable value that owns what is in it.
pub const Snapshot = @import("snapshot.zig").Snapshot;
pub const Row = @import("snapshot.zig").Row;
pub const CompletionRow = @import("snapshot.zig").CompletionRow;
pub const DebugState = @import("snapshot.zig").DebugState;
pub const Segment = @import("snapshot.zig").Segment;
/// Splits a snapshot row into stretches that are drawn one way (selected, syntax class, mark).
pub const segments = @import("snapshot.zig").segments;
/// What a picker or a tab bar shows for one open buffer (`Runtime.buffers`).
pub const BufferInfo = @import("workspace.zig").Info;

// ---- below the seam: the editor's own pieces (hosts do not name these) ----

pub const Viewport = @import("viewport.zig").Viewport;
/// Several open buffers: a registry with stable ids, and the commands to move between them. The runtime owns one.
pub const Workspace = @import("workspace.zig").Workspace;

// ---- text ----

/// The text and nothing else: the storage seam. `text.zig` has the contract and the flat implementation; `text_gap.zig`
/// is a second one, and `conformance.zig` is what both must pass.
pub const Text = @import("text.zig").Text;
const decoration = @import("decoration.zig");
pub const Decoration = decoration.Decoration;
pub const DecorationOwner = decoration.Owner;
pub const DecorationKind = decoration.Kind;
pub const SyntaxClass = decoration.Class;
const text_mod = @import("text.zig");
const words = @import("words.zig");
const width = @import("width.zig");
const search = @import("search.zig");
const completion = @import("completion.zig");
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
/// For tests, here and in the hosts: the text equals this, with a readable diff when it does not.
pub const expectText = text_mod.expectEqual;
pub const GapText = @import("text_gap.zig").GapText;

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

    pub fn selected(m: *const Marks) []const Range {
        return m.ranges[0..m.n_ranges];
    }

    pub fn extraCarets(m: *const Marks) []const usize {
        return m.carets[0..m.n_carets];
    }
};

// ---- commands ----

/// Spaces a `tab` inserts. A named constant for now; it becomes a setting the interface passes in.
pub const tab_width = 4;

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

    /// Starts or changes the search of this buffer: the matches of a literal query (see `search.zig`) are held, shown as
    /// `search` decorations (the current one marked), and the first one at or after the selection is selected. Called as the
    /// query is typed, it is an incremental search. An empty query clears the search. Takes its text from the moment: not
    /// in the catalog.
    search: SearchSpec,
    /// Selects the next match (or the previous), wrapping around.
    search_next,
    search_previous,
    /// Forgets the search and its decorations.
    search_clear,
    /// Replaces the current match with this text (one undo step), then selects the next one. Needs a search.
    replace_current: []const u8,
    /// Replaces every match with this text, in one undo step. Needs a search. The text is literal.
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
    /// debugging the program of `.fugon/launch.json`, run on, step over a line, into a call, out of the function, and stop.
    /// Language-server navigation, the runtime's like `complete`: what the server says about the place under the caret (shown in the
    /// status line until the text or the caret changes), go to where it is defined (opens the file, and remembers where it came from),
    /// go back to the place a jump came from, and switch asking for completions as you type on and off (off at first).
    hover,
    definition,
    definition_back,
    auto_complete,
    debug_breakpoint,
    debug_start,
    debug_continue,
    debug_next,
    debug_step_in,
    debug_step_out,
    debug_stop,

    undo,
    redo,

    /// Opening, closing and switching buffers: the workspace's.
    buffer: BufferCommand,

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
const Edit = struct { start: usize, end: usize, text: []const u8 };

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
};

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

/// An editor buffer over any storage that meets the contract in `text.zig` (`Text`, `GapText`). `Buffer` is the one the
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

/// The active search of a buffer: the query, the matches (absolute byte ranges, in order), which one is current, and the
/// text version they were found in (a change to the text makes them stale until they are found again).
const SearchState = struct {
    query: []u8,
    case: CaseMode,
    whole_word: bool,
    matches: std.ArrayList(search.Match) = .empty,
    current: ?usize = null,
    for_version: u64 = 0,
    truncated: bool = false,

    fn deinit(st: *SearchState, gpa: std.mem.Allocator) void {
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
    /// Which lines are shown. Read it through `viewport()`; the editor keeps it up to date.
    view: Viewport = .{},
    /// Changes whenever anything a host shows may have changed: the text, the carets, the view, the modes.
    version_counter: u64 = 1,
    /// This buffer's id in its `Workspace` (0 for an editor on its own).
    id: BufferId = @fromBackingInt(@intCast(0)),
    /// Counts changes to the text only, so a host can tell a modified buffer from one that merely scrolled.
    text_version: u64 = 1,
    saved_text_version: u64 = 1,
    undo_stack: std.ArrayList(Transaction) = .empty,
    redo_stack: std.ArrayList(Transaction) = .empty,
    recording: bool = false,
    macro: std.ArrayList(Command) = .empty,
    /// Owns the text of recorded `insert` commands.
    macro_arena: std.heap.ArenaAllocator,
    /// What services say about ranges of text (syntax, diagnostics, search), per owner: see `decoration.zig`.
    decos: std.EnumArray(decoration.Owner, std.ArrayList(Decoration)) = .initFill(.empty),
    /// The active search, if any.
    search: ?SearchState = null,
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
        if (ed.search) |*st| st.deinit(gpa);
        ed.changes.deinit(gpa);
        ed.completion.deinit();
        ed.store.deinit();
    }

    /// Replaces what `owner` has said about the text: ranges in bytes from the start of the text, on codepoint boundaries.
    /// Empty ranges are dropped, the rest clipped to the text and sorted by start. Nothing changes if it runs out of memory.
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
        var any = false;
        for (&ed.decos.values) |*list| {
            if (list.items.len > 0) any = true;
            list.clearRetainingCapacity();
        }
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
            if (owner == @intFromEnum(decoration.Owner.debug)) continue; // line marks: the snapshot flags the row, they are not ranges to draw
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
        return width.cellOf(ed.store.line(l), at - ls, tab_width);
    }

    /// The byte offset in `line` that display cell `cell` maps to (clamped to the line).
    pub fn offsetAtCell(ed: *const Self, line: usize, cell: usize) usize {
        const ls = ed.store.lineStart(line);
        return ls + width.offsetAtCell(ed.store.line(line), cell, tab_width);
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

    /// Whether the text has changed since it was loaded or last marked saved. Undoing back to the saved text still counts
    /// as modified: the placeholder cannot tell (a content hash or a history mark could).
    pub fn isDirty(ed: *const Self) bool {
        return ed.text_version != ed.saved_text_version;
    }

    /// The host has written the text out.
    pub fn markSaved(ed: *Self) void {
        ed.saved_text_version = ed.text_version;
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
            .buffer, .file, .complete, .hover, .definition, .definition_back, .auto_complete, .debug_breakpoint, .debug_start, .debug_continue, .debug_next, .debug_step_in, .debug_step_out, .debug_stop => false, // a buffer on its own has no other buffers, no files and no server; a `Workspace` or a `Runtime` answers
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
        ed.view.update(rows, ed.store.lineOf(ed.sels.items[ed.primary].head), ed.store.lineCount());
        if (ed.view.top != before_top or ed.view.visible != before_rows) ed.version_counter +%= 1;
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
                for (commands) |c| try ed.exec(c);
                ed.view.reveal();
                return;
            },
            else => {},
        }
        if (ed.recording) try ed.record(cmd);
        try ed.exec(cmd);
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
                    const spaces: [tab_width]u8 = @splat(' ');
                    try ed.insertEverywhere(&spaces);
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
            .buffer, .file, .complete, .hover, .definition, .definition_back, .auto_complete, .debug_breakpoint, .debug_start, .debug_continue, .debug_next, .debug_step_in, .debug_step_out, .debug_stop => {}, // the workspace's and the runtime's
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
            .search => |spec| owned = .{ .search = .{ .query = try ed.macro_arena.allocator().dupe(u8, spec.query), .case = spec.case, .whole_word = spec.whole_word } },
            .replace_current => |with| owned = .{ .replace_current = try ed.macro_arena.allocator().dupe(u8, with) },
            .replace_all => |with| owned = .{ .replace_all = try ed.macro_arena.allocator().dupe(u8, with) },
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
    fn normalize(ed: *Self) void {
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
        if (any) ed.version_counter +%= 1;
    }

    // ---- debug marks ----

    /// Toggles a breakpoint on the line of the primary caret and says whether there is one now. A line mark that moves with the text (it is
    /// a `debug` decoration covering the first byte of the line, `[line start, line start + 1)`; the newline counts as a byte, so an empty line
    /// can have one). The last line, when it is empty and at the end of the text, has no byte to mark: nothing is set and the answer is false.
    /// The `execution` mark, if there is one, is left as it is.
    pub fn toggleBreakpoint(ed: *Self) !bool {
        const caret = ed.sels.items[ed.primary].head;
        const line = ed.store.lineOf(caret);
        const ls = ed.store.lineStart(line);
        const le = ls + ed.store.line(line).len;
        if (ls >= ed.store.len()) return false; // the empty last line at the end of the text: no byte to mark

        var arena: std.heap.ArenaAllocator = .init(ed.store.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        var items: std.ArrayList(Decoration) = .empty;
        var found = false;
        for (ed.decos.get(.debug).items) |d| {
            if (d.kind == .breakpoint and d.start >= ls and d.start <= le) {
                found = true;
                continue;
            }
            try items.append(a, d);
        }
        if (!found) try items.append(a, .{ .start = ls, .end = ls + 1, .kind = .breakpoint });
        try ed.setDecorations(.debug, items.items);
        return !found;
    }

    /// The lines that have a breakpoint, 1-based, ascending. The caller frees the slice.
    pub fn breakpointLines(ed: *const Self, gpa: std.mem.Allocator) ![]u32 {
        var lines: std.ArrayList(u32) = .empty;
        errdefer lines.deinit(gpa);
        for (ed.decos.get(.debug).items) |d| {
            if (d.kind != .breakpoint) continue;
            const line: u32 = @intCast(ed.store.lineOf(d.start) + 1);
            var seen = false;
            for (lines.items) |l| {
                if (l == line) seen = true;
            }
            if (!seen) try lines.append(gpa, line);
        }
        std.mem.sort(u32, lines.items, {}, std.sort.asc(u32));
        return lines.toOwnedSlice(gpa);
    }

    /// Marks the line (1-based) the debugger has stopped at, replacing any earlier mark, or clears it with null. A line past the end of the
    /// text clears it. The caret does not move. The breakpoints are left as they are.
    pub fn setExecutionLine(ed: *Self, line: ?usize) !void {
        var arena: std.heap.ArenaAllocator = .init(ed.store.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        var items: std.ArrayList(Decoration) = .empty;
        for (ed.decos.get(.debug).items) |d| {
            if (d.kind == .execution) continue;
            try items.append(a, d);
        }
        if (line) |l| {
            if (l >= 1 and l - 1 < ed.store.lineCount()) {
                const ls = ed.store.lineStart(l - 1);
                if (ls < ed.store.len()) try items.append(a, .{ .start = ls, .end = ls + 1, .kind = .execution });
            }
        }
        try ed.setDecorations(.debug, items.items);
    }

    /// The line (1-based) the debugger has stopped at, if marked.
    pub fn executionLine(ed: *const Self) ?usize {
        for (ed.decos.get(.debug).items) |d| {
            if (d.kind == .execution) return ed.store.lineOf(d.start) + 1;
        }
        return null;
    }

    // ---- completion ----

    /// Whether the completion list is open.
    pub fn completionOpen(ed: *const Self) bool {
        return ed.completion_open;
    }

    /// Opens the completion list with what a language server offered. `anchor` is the byte offset where the word being completed
    /// starts; what has been typed since, up to the caret, narrows the list (see `completion.zig`). Replaces any list that was open.
    /// The list is not opened (and one that was open is closed) when it could not be shown: there is more than one caret, the caret is
    /// not on that word (before `anchor`, on another line, or the text between has something that is not a word byte), or nothing
    /// matches. Not being shown is not an error. If it runs out of memory nothing has changed.
    pub fn offerCompletion(ed: *Self, anchor: usize, is_incomplete: bool, offers: []const completion.Offer) !void {
        // A list can only stand for one caret on one word.
        if (ed.sels.items.len != 1) return ed.closeCompletion();
        const sel = ed.sels.items[ed.primary];
        if (!sel.isEmpty()) return ed.closeCompletion();
        const caret = sel.head;
        if (caret < anchor) return ed.closeCompletion();
        if (ed.store.lineOf(anchor) != ed.store.lineOf(caret)) return ed.closeCompletion();

        const gpa = ed.store.gpa;
        const prefix = try ed.store.copyRange(gpa, anchor, caret);
        defer gpa.free(prefix);
        for (prefix) |c| {
            if (!completion.isWordByte(c)) return ed.closeCompletion();
        }

        // Build the new list aside, so a failure leaves the old one (or no list) untouched.
        var fresh: completion.State = .init(gpa);
        errdefer fresh.deinit();
        try fresh.set(anchor, is_incomplete, offers);
        try fresh.refilter(prefix);
        if (fresh.count() == 0) {
            fresh.deinit();
            return ed.closeCompletion();
        }

        // Nothing below can fail.
        ed.completion.deinit();
        ed.completion = fresh;
        ed.completion_open = true;
        ed.completion_seq = ed.changeSeq();
        ed.completion_window = 0;
        ed.version_counter +%= 1;
    }

    /// Checks the open list against the text and the caret as they are now, after a command: it closes when there is more than one
    /// caret, when an edit since it was last checked started before the anchor (the anchor no longer means what it did; the change
    /// log says), when the caret is before the anchor or on another line, or when the text between the anchor and the caret has a byte
    /// that is not a word byte (`completion.isWordByte`); otherwise it narrows to what that text matches, and closes when nothing does.
    fn refreshCompletion(ed: *Self) !void {
        if (!ed.completion_open) return;
        if (ed.sels.items.len != 1) return ed.closeCompletion();
        const sel = ed.sels.items[ed.primary];
        if (!sel.isEmpty()) return ed.closeCompletion();
        const anchor = ed.completion.anchor;
        const caret = sel.head;
        const changes = ed.changesSince(ed.completion_seq) orelse return ed.closeCompletion();
        for (changes) |c| {
            if (c.start < anchor) return ed.closeCompletion();
        }
        if (caret < anchor) return ed.closeCompletion();
        if (ed.store.lineOf(anchor) != ed.store.lineOf(caret)) return ed.closeCompletion();

        const gpa = ed.store.gpa;
        const prefix: []const u8 = if (caret > anchor) try ed.store.copyRange(gpa, anchor, caret) else "";
        defer if (prefix.len != 0) gpa.free(prefix);
        for (prefix) |c| {
            if (!completion.isWordByte(c)) return ed.closeCompletion();
        }
        ed.completion_seq = ed.changeSeq();
        ed.completion.refilter(prefix) catch {
            ed.closeCompletion();
            return;
        };
        if (ed.completion.count() == 0) ed.closeCompletion();
    }

    fn closeCompletion(ed: *Self) void {
        ed.completion_open = false;
        ed.completion.clear();
        ed.completion_window = 0;
    }

    /// Moves the selection of the open list by `delta` rows.
    fn completionMove(ed: *Self, delta: isize) void {
        ed.completion.move(delta);
    }

    /// Puts the selected completion in: its text replaces the range the server named (from its start to the end of the range or to the
    /// caret, whichever is later, because more may have been typed since the server answered), or, when it named none, the word
    /// typed so far (from the anchor to the caret). The caret goes after the new text, as one undo step, and the list closes.
    fn acceptCompletion(ed: *Self) !void {
        if (!ed.completion_open) return;
        const item = ed.completion.selectedItem() orelse return ed.closeCompletion();
        const caret = ed.sels.items[ed.primary].head;
        const anchor = ed.completion.anchor;
        var start = anchor;
        var end = @max(caret, anchor);
        if (item.has_range and item.start <= caret) {
            start = item.start;
            end = @max(item.end, caret);
        }
        // The edit's text points into the list: `transact` copies it, so close only after it has run.
        var edit = [1]Edit{.{ .start = start, .end = end, .text = item.new_text }};
        try ed.transact(&edit, .cursor_after);
        ed.closeCompletion();
    }

    /// What the list looks like now, for a snapshot: the first row to draw out of a window of at most `rows`, the selected row's
    /// index among all that match, how many match, and the line and display cell where the word being completed starts. Null when
    /// the list is not open. Moves the stored window start as little as possible (see `completion.State.windowStart`).
    pub fn completionWindow(ed: *Self, rows: usize) ?struct { start: usize, selected: usize, total: usize, line: usize, cell: usize } {
        if (!ed.completion_open) return null;
        const start = ed.completion.windowStart(rows, ed.completion_window);
        ed.completion_window = start;
        return .{
            .start = start,
            .selected = ed.completion.selected,
            .total = ed.completion.count(),
            .line = ed.store.lineOf(ed.completion.anchor),
            .cell = ed.cellAt(ed.completion.anchor),
        };
    }

    // ---- search ----

    /// Where the search stands: whether there is one, how many matches, which is current.
    pub fn searchStatus(ed: *const Self) SearchStatus {
        const st = ed.search orelse return .{};
        return .{
            .active = true,
            .count = st.matches.items.len,
            .index = if (st.current) |c| c + 1 else 0,
            .truncated = st.truncated,
        };
    }

    /// Finds the matches of `st` again in the text as it is now.
    fn findInto(ed: *Self, st: *SearchState) !void {
        const gpa = ed.store.gpa;
        const hay = try ed.store.toOwned(gpa);
        defer gpa.free(hay);
        st.matches.clearRetainingCapacity();
        st.truncated = try search.findAll(gpa, hay, .{ .query = st.query, .case = st.case, .whole_word = st.whole_word }, &st.matches);
        st.for_version = ed.text_version;
    }

    /// The first match that starts at or after `pos`, else the first one, else none.
    fn matchFrom(st: *const SearchState, pos: usize) ?usize {
        for (st.matches.items, 0..) |m, i| {
            if (m.start >= pos) return i;
        }
        return if (st.matches.items.len > 0) 0 else null;
    }

    /// Shows the matches as decorations, the current one marked.
    fn publishSearch(ed: *Self) !void {
        const st = ed.search orelse return ed.setDecorations(.search, &.{});
        var arena: std.heap.ArenaAllocator = .init(ed.store.gpa);
        defer arena.deinit();
        const items = try arena.allocator().alloc(Decoration, st.matches.items.len);
        for (st.matches.items, items, 0..) |m, *d, i| {
            d.* = .{ .start = m.start, .end = m.end, .kind = if (st.current == i) .match_current else .match };
        }
        try ed.setDecorations(.search, items);
    }

    fn selectCurrentMatch(ed: *Self) void {
        const st = ed.search orelse return;
        const m = st.matches.items[st.current orelse return];
        ed.sels.items[0] = .{ .anchor = m.start, .head = m.end, .goal_col = ed.cellAt(m.end) };
        ed.sels.shrinkRetainingCapacity(1);
        ed.primary = 0;
        ed.selecting = false;
    }

    fn startSearch(ed: *Self, spec: SearchSpec) !void {
        if (spec.query.len == 0) return ed.clearSearch();
        const gpa = ed.store.gpa;
        var st: SearchState = .{ .query = try gpa.dupe(u8, spec.query), .case = spec.case, .whole_word = spec.whole_word };
        errdefer st.deinit(gpa);
        try ed.findInto(&st);
        // the first match at or after the start of the selection: typing more of the query keeps the one already there
        st.current = matchFrom(&st, ed.sels.items[ed.primary].start());
        if (ed.search) |*old| old.deinit(gpa);
        ed.search = st;
        try ed.publishSearch();
        ed.selectCurrentMatch();
    }

    fn clearSearch(ed: *Self) void {
        if (ed.search) |*st| st.deinit(ed.store.gpa);
        ed.search = null;
        ed.decos.getPtr(.search).clearRetainingCapacity();
        ed.version_counter +%= 1;
    }

    /// Finds the matches again when the text has changed since they were found.
    fn refreshSearch(ed: *Self) !void {
        const st = &(ed.search orelse return);
        if (st.for_version == ed.text_version) return;
        try ed.findInto(st);
        st.current = matchFrom(st, ed.sels.items[ed.primary].start());
        try ed.publishSearch();
    }

    /// The next match (or the previous) after the one the selection is on, or from the caret if it is on none; wraps.
    fn searchStep(ed: *Self, delta: i2) !void {
        const st = &(ed.search orelse return);
        const n = st.matches.items.len;
        if (n == 0) return;
        const sel = ed.sels.items[ed.primary];
        var on: ?usize = null; // the match the selection is exactly on
        for (st.matches.items, 0..) |m, i| {
            if (m.start == sel.start() and m.end == sel.end()) on = i;
        }
        var next: usize = undefined;
        if (delta > 0) {
            next = if (on) |i| (i + 1) % n else matchFrom(st, sel.end()) orelse 0;
        } else if (on) |i| {
            next = (i + n - 1) % n;
        } else {
            next = n - 1; // the last one that ends before the selection starts, else wrap to the last
            for (st.matches.items, 0..) |m, i| {
                if (m.end <= sel.start()) next = i;
            }
        }
        st.current = next;
        ed.selectCurrentMatch();
        try ed.publishSearch();
    }

    fn replaceCurrent(ed: *Self, with: []const u8) !void {
        const st = ed.search orelse return;
        const m = st.matches.items[st.current orelse return];
        var edit = [1]Edit{.{ .start = m.start, .end = m.end, .text = with }};
        try ed.transact(&edit, .cursor_after);
        try ed.refreshSearch(); // the text changed: the matches are found again, from the caret, which is after the replacement
        ed.selectCurrentMatch();
    }

    fn replaceAll(ed: *Self, with: []const u8) !void {
        const st = ed.search orelse return;
        if (st.matches.items.len == 0) return;
        const gpa = ed.store.gpa;
        const edits = try gpa.alloc(Edit, st.matches.items.len);
        defer gpa.free(edits);
        for (st.matches.items, edits) |m, *e| e.* = .{ .start = m.start, .end = m.end, .text = with };
        try ed.transact(edits, .keep);
        try ed.refreshSearch();
    }

    fn deleteEverywhere(ed: *Self, forward: bool) !void {
        const gpa = ed.store.gpa;
        var edits: std.ArrayList(Edit) = .empty;
        defer edits.deinit(gpa);
        for (ed.sels.items) |s| {
            var e: Edit = .{ .start = s.start(), .end = s.end(), .text = "" };
            if (s.isEmpty()) {
                if (forward) {
                    if (s.head >= ed.store.len()) continue;
                    e.end = ed.store.next(s.head);
                } else {
                    if (s.head == 0) continue;
                    e.start = ed.store.prev(s.head);
                }
            }
            // carets next to each other can ask for overlapping ranges: one deletion over the union
            if (edits.items.len > 0 and e.start < edits.items[edits.items.len - 1].end) {
                const last = &edits.items[edits.items.len - 1];
                last.end = @max(last.end, e.end);
                continue;
            }
            try edits.append(gpa, e);
        }
        try ed.transact(edits.items, .cursor_after);
    }

    // ---- words ----

    /// `.delete_word_back` and `.delete_word_forward`: for each caret that selects nothing, deletes between it and `words.wordLeft` or
    /// `words.wordRight` of it (one undo step for all of them, carets that touch merge like in `deleteEverywhere`); a selection is deleted as
    /// it is.
    fn deleteWord(ed: *Self, forward: bool) !void {
        const gpa = ed.store.gpa;
        var edits: std.ArrayList(Edit) = .empty;
        defer edits.deinit(gpa);
        for (ed.sels.items) |s| {
            var e: Edit = .{ .start = s.start(), .end = s.end(), .text = "" };
            if (s.isEmpty()) {
                if (forward) {
                    if (s.head >= ed.store.len()) continue;
                    e.end = words.wordRight(&ed.store, s.head);
                } else {
                    if (s.head == 0) continue;
                    e.start = words.wordLeft(&ed.store, s.head);
                }
                if (e.start == e.end) continue; // nothing between the caret and the end of the text
            }
            // carets next to each other can ask for overlapping or touching ranges: one deletion over the union
            if (edits.items.len > 0 and e.start <= edits.items[edits.items.len - 1].end) {
                const last = &edits.items[edits.items.len - 1];
                last.end = @max(last.end, e.end);
                continue;
            }
            try edits.append(gpa, e);
        }
        try ed.transact(edits.items, .cursor_after);
    }

    // ---- lines ----

    /// `.newline`: breaks the line at every caret like inserting "\n", and puts on the new line the indentation of the line the caret was on
    /// (its leading spaces and tabs, no more than the caret's column), plus one level (`tab_width` spaces) when the byte before the caret is `{`,
    /// `(` or `[`; when the byte after it is the matching closer, the closer goes on a line of its own after that, at the original indentation
    /// (`{|}` becomes `{`, an indented empty line with the caret on it, `}`). A selection is replaced as in the plain insert.
    fn newlineEverywhere(ed: *Self) !void {
        var arena: std.heap.ArenaAllocator = .init(ed.store.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const b = &ed.store;
        const n = ed.sels.items.len;
        const primary = ed.primary;
        const edits = try a.alloc(Edit, n);
        const carets = try a.alloc(usize, n);
        var delta: isize = 0;
        for (ed.sels.items, edits, carets) |s, *e, *caret| {
            const start = s.start();
            const end = s.end();
            const line = b.lineOf(start);
            const ls = b.lineStart(line);
            const lt = b.line(line);
            var ws: usize = 0;
            while (ws < lt.len and (lt[ws] == ' ' or lt[ws] == '\t')) ws += 1;
            var indent: []const u8 = lt[0..@min(ws, start - ls)];
            const open: ?u8 = if (start > 0) switch (b.byteAt(start - 1)) {
                '{', '(', '[' => b.byteAt(start - 1),
                else => null,
            } else null;
            const pair = open != null and start == end and end < b.len() and switch (open.?) {
                '{' => b.byteAt(end) == '}',
                '(' => b.byteAt(end) == ')',
                '[' => b.byteAt(end) == ']',
                else => false,
            };
            var ins: []const u8 = undefined;
            var rel: usize = undefined;
            if (pair) {
                const inner = try std.fmt.allocPrint(a, "{s}    ", .{indent});
                ins = try std.fmt.allocPrint(a, "\n{s}\n{s}", .{ inner, lt[0..ws] });
                rel = 1 + inner.len;
            } else {
                if (open != null) indent = try std.fmt.allocPrint(a, "{s}    ", .{indent});
                ins = try std.fmt.allocPrint(a, "\n{s}", .{indent});
                rel = ins.len;
            }
            const at = @as(usize, @intCast(@as(isize, @intCast(start)) + delta));
            caret.* = at + rel;
            e.* = .{ .start = start, .end = end, .text = ins };
            delta += @as(isize, @intCast(ins.len)) - @as(isize, @intCast(end - start));
        }
        try ed.transact(edits, .keep);
        const sels = try a.alloc(Selection, n);
        for (carets, sels) |caret, *out| out.* = .{ .anchor = caret, .head = caret, .goal_col = ed.cellAt(caret) };
        ed.setSelectionsAfter(sels, primary);
    }

    /// `.duplicate_lines`: for the lines each selection touches (a caret's line; selections that share a line count once), inserts a copy of them
    /// after the last of them, and moves the carets and selections onto the copy (same columns). When the last line has no newline at the end, a
    /// newline is put before the copy so the copy is a line of its own.
    fn duplicateLines(ed: *Self) !void {
        var arena: std.heap.ArenaAllocator = .init(ed.store.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const b = &ed.store;
        var blocks: std.ArrayList(LineBlock) = .empty;
        defer blocks.deinit(ed.store.gpa);
        try ed.lineBlocks(false, &blocks);
        if (blocks.items.len == 0) return;

        const n = ed.sels.items.len;
        const primary = ed.primary;
        const edits = try a.alloc(Edit, blocks.items.len);
        const bases = try a.alloc(usize, blocks.items.len);
        var delta: usize = 0;
        for (blocks.items, edits, bases) |blk, *e, *base| {
            const ls = b.lineStart(blk.first);
            const content_end = b.lineStart(blk.last) + b.line(blk.last).len;
            const content = try b.copyRange(a, ls, content_end);
            if (content_end < b.len()) {
                e.* = .{ .start = content_end + 1, .end = content_end + 1, .text = try std.fmt.allocPrint(a, "{s}\n", .{content}) };
            } else {
                e.* = .{ .start = content_end, .end = content_end, .text = try std.fmt.allocPrint(a, "\n{s}", .{content}) };
            }
            base.* = content_end + 1 + delta;
            delta += e.text.len;
        }
        const sels = try a.alloc(Selection, n);
        for (ed.sels.items, 0..) |s, i| {
            const k = blockOf(blocks.items, b.lineOf(s.start()));
            const ls = b.lineStart(blocks.items[k].first);
            const base = bases[k];
            sels[i] = .{ .anchor = s.anchor - ls + base, .head = s.head - ls + base };
        }
        try ed.transact(edits, .keep);
        for (sels) |*s| s.goal_col = ed.cellAt(s.head);
        ed.setSelectionsAfter(sels, primary);
    }

    /// `.delete_lines`: removes the lines the selections touch, newline included; the caret goes to the same column (in cells) of the line that
    /// took the place of the (first) removed one, clamped to its length. When the removed lines include the last of the text, the newline before
    /// them goes instead, and the caret goes to the same column of the new last line, clamped.
    fn deleteLines(ed: *Self) !void {
        var arena: std.heap.ArenaAllocator = .init(ed.store.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const b = &ed.store;
        var blocks: std.ArrayList(LineBlock) = .empty;
        defer blocks.deinit(ed.store.gpa);
        try ed.lineBlocks(false, &blocks);
        if (blocks.items.len == 0) return;

        const n = ed.sels.items.len;
        const primary = ed.primary;
        const last_line = b.lineCount() - 1;
        const targets = try a.alloc(usize, blocks.items.len);
        const cells = try a.alloc(usize, n);
        const lines = try a.alloc(usize, n);
        var edits: std.ArrayList(Edit) = .empty;
        defer edits.deinit(ed.store.gpa);
        var removed: usize = 0;
        var prev_end: usize = 0;
        for (blocks.items, 0..) |blk, k| {
            var start: usize = undefined;
            var end: usize = undefined;
            if (blk.last == last_line) {
                targets[k] = if (blk.first > removed) blk.first - 1 - removed else 0;
                start = if (blk.first == 0) 0 else b.lineStart(blk.first) - 1;
                end = b.len();
            } else {
                targets[k] = blk.first - removed;
                start = b.lineStart(blk.first);
                end = b.lineStart(blk.last + 1);
                removed += blk.last - blk.first + 1;
            }
            if (start < prev_end) start = prev_end; // blocks that touch: the newline between them goes once
            if (end > start) try edits.append(ed.store.gpa, .{ .start = start, .end = end, .text = "" });
            prev_end = end;
        }
        for (ed.sels.items, 0..) |s, i| {
            cells[i] = ed.cellAt(s.start());
            const k = blockOf(blocks.items, b.lineOf(s.start()));
            lines[i] = targets[k];
        }
        if (edits.items.len == 0) return;
        try ed.transact(edits.items, .keep);
        const count = ed.store.lineCount();
        const sels = try a.alloc(Selection, n);
        for (cells, lines, sels) |cell, tline, *out| {
            const head = ed.offsetAtCell(@min(tline, count - 1), cell);
            out.* = .{ .anchor = head, .head = head, .goal_col = ed.cellAt(head) };
        }
        ed.setSelectionsAfter(sels, primary);
    }

    /// `.move_lines_up` (`delta` -1) and `.move_lines_down` (1): swaps the block of lines the selections touch with the line above or below it,
    /// the carets and selections going along (same columns). Nothing when the block is already at the edge. For several selections each separate
    /// block moves; blocks that touch merge into one. When the last line has no newline, the swap still leaves the text ending the same way (the
    /// last line stays the one without it).
    fn moveLines(ed: *Self, delta: isize) !void {
        var arena: std.heap.ArenaAllocator = .init(ed.store.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const b = &ed.store;
        var blocks: std.ArrayList(LineBlock) = .empty;
        defer blocks.deinit(ed.store.gpa);
        try ed.lineBlocks(true, &blocks);
        if (blocks.items.len == 0) return;

        const n = ed.sels.items.len;
        const primary = ed.primary;
        const shifts = try a.alloc(isize, blocks.items.len);
        var edits: std.ArrayList(Edit) = .empty;
        defer edits.deinit(ed.store.gpa);
        for (blocks.items, 0..) |blk, k| {
            shifts[k] = 0;
            var region_first: usize = undefined;
            var region_last: usize = undefined;
            var neighbour: usize = undefined;
            if (delta < 0) {
                if (blk.first == 0) continue;
                neighbour = blk.first - 1;
                region_first = blk.first - 1;
                region_last = blk.last;
            } else {
                if (blk.last + 1 >= b.lineCount()) continue;
                neighbour = blk.last + 1;
                region_first = blk.first;
                region_last = blk.last + 1;
            }
            const nlen = b.line(neighbour).len;
            shifts[k] = if (delta < 0) -@as(isize, @intCast(nlen + 1)) else @intCast(nlen + 1);
            const region_end = b.lineStart(region_last) + b.line(region_last).len;
            const has_nl = region_end < b.len();
            var joined: std.ArrayList(u8) = .empty;
            var first = true;
            if (delta < 0) {
                for (blk.first..blk.last + 1) |line| {
                    try appendLineText(a, b, &joined, line, first);
                    first = false;
                }
                try appendLineText(a, b, &joined, neighbour, first);
            } else {
                try appendLineText(a, b, &joined, neighbour, first);
                first = false;
                for (blk.first..blk.last + 1) |line| {
                    try appendLineText(a, b, &joined, line, first);
                    first = false;
                }
            }
            if (has_nl) try joined.append(a, '\n');
            try edits.append(ed.store.gpa, .{
                .start = b.lineStart(region_first),
                .end = if (has_nl) region_end + 1 else region_end,
                .text = joined.items,
            });
        }
        if (edits.items.len == 0) return;
        const sels = try a.alloc(Selection, n);
        for (ed.sels.items, 0..) |s, i| {
            const k = blockOf(blocks.items, b.lineOf(s.start()));
            const sh = shifts[k];
            const anchor = @as(usize, @intCast(@as(isize, @intCast(s.anchor)) + sh));
            const head = @as(usize, @intCast(@as(isize, @intCast(s.head)) + sh));
            sels[i] = .{ .anchor = anchor, .head = head };
        }
        try ed.transact(edits.items, .keep);
        for (sels) |*s| s.goal_col = ed.cellAt(s.head);
        ed.setSelectionsAfter(sels, primary);
    }

    /// `.indent` and `.outdent` (`out`): for the lines each selection touches (a caret's line; a selection that ends at the very start of a line
    /// does not touch that line), puts `tab_width` spaces at the start, or takes one level off: one leading tab, or up to `tab_width` leading spaces.
    /// The carets and selections keep their text (they shift with the line). Blank lines are left alone when indenting. `.tab` calls `indent` when
    /// any selection spans more than one line, and inserts spaces as before otherwise.
    fn indentLines(ed: *Self, out: bool) !void {
        const b = &ed.store;
        const spaces: [tab_width]u8 = @splat(' ');
        var edits: std.ArrayList(Edit) = .empty;
        defer edits.deinit(ed.store.gpa);
        var next_line: usize = 0;
        for (ed.sels.items) |s| {
            const first = b.lineOf(s.start());
            const last = b.lineOf(lastByte(b, s));
            var line = @max(first, next_line);
            while (line <= last) : (line += 1) {
                const ls = b.lineStart(line);
                const lt = b.line(line);
                if (out) {
                    var n: usize = 0;
                    if (lt.len > 0 and lt[0] == '\t') {
                        n = 1;
                    } else {
                        while (n < lt.len and n < tab_width and lt[n] == ' ') n += 1;
                    }
                    if (n > 0) try edits.append(ed.store.gpa, .{ .start = ls, .end = ls + n, .text = "" });
                } else {
                    if (std.mem.trim(u8, lt, " \t").len == 0) continue;
                    try edits.append(ed.store.gpa, .{ .start = ls, .end = ls, .text = &spaces });
                }
            }
            next_line = @max(next_line, last + 1);
        }
        try ed.transact(edits.items, .keep);
    }

    /// `.toggle_comment`: with `comment_prefix` empty nothing. Otherwise, for the lines the selections touch (as in `indentLines`) that are not
    /// blank: when all of them have the prefix as their first non-blank text (with or without one space after it), the prefix and that space are
    /// removed; otherwise the prefix and a space are put in front of the text at the smallest indentation among them (blank lines untouched).
    fn toggleComment(ed: *Self) !void {
        if (ed.comment_prefix.len == 0) return;
        var arena: std.heap.ArenaAllocator = .init(ed.store.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const b = &ed.store;
        const Line = struct { line: usize, indent: usize };
        var lines: std.ArrayList(Line) = .empty;
        var next_line: usize = 0;
        for (ed.sels.items) |s| {
            const first = b.lineOf(s.start());
            const last = b.lineOf(lastByte(b, s));
            var line = @max(first, next_line);
            while (line <= last) : (line += 1) {
                const lt = b.line(line);
                var indent: usize = 0;
                while (indent < lt.len and (lt[indent] == ' ' or lt[indent] == '\t')) indent += 1;
                if (std.mem.trim(u8, lt, " \t").len == 0) continue; // blank
                try lines.append(a, .{ .line = line, .indent = indent });
            }
            next_line = @max(next_line, last + 1);
        }
        if (lines.items.len == 0) return;

        var all = true;
        for (lines.items) |ln| {
            const lt = b.line(ln.line);
            if (!std.mem.startsWith(u8, lt[ln.indent..], ed.comment_prefix)) {
                all = false;
                break;
            }
        }
        var edits: std.ArrayList(Edit) = .empty;
        defer edits.deinit(ed.store.gpa);
        if (all) {
            for (lines.items) |ln| {
                const ls = b.lineStart(ln.line);
                const lt = b.line(ln.line);
                const at = ls + ln.indent;
                const end = at + ed.comment_prefix.len;
                const space: usize = if (end < ls + lt.len and lt[end - ls] == ' ') 1 else 0;
                try edits.append(ed.store.gpa, .{ .start = at, .end = end + space, .text = "" });
            }
        } else {
            var min_indent: usize = std.math.maxInt(usize);
            for (lines.items) |ln| min_indent = @min(min_indent, ln.indent);
            const pre = try std.fmt.allocPrint(a, "{s} ", .{ed.comment_prefix});
            for (lines.items) |ln| {
                const at = b.lineStart(ln.line) + min_indent;
                try edits.append(ed.store.gpa, .{ .start = at, .end = at, .text = pre });
            }
        }
        try ed.transact(edits.items, .keep);
    }

    const LineBlock = struct { first: usize, last: usize };

    /// The blocks of lines the selections touch (see `lastByte`), in order. Overlapping blocks are merged; `join_adjacent` also
    /// merges ones that only touch (as `moveLines` does).
    fn lineBlocks(ed: *const Self, join_adjacent: bool, out: *std.ArrayList(LineBlock)) !void {
        for (ed.sels.items) |s| {
            const first = ed.store.lineOf(s.start());
            const last = ed.store.lineOf(lastByte(&ed.store, s));
            if (out.items.len > 0) {
                const prev = &out.items[out.items.len - 1];
                const join = if (join_adjacent) first <= prev.last + 1 else first <= prev.last;
                if (join) {
                    prev.last = @max(prev.last, last);
                    continue;
                }
            }
            try out.append(ed.store.gpa, .{ .first = first, .last = last });
        }
    }

    /// Which of `blocks` holds `line` (selections and blocks are both in text order).
    fn blockOf(blocks: []const LineBlock, line: usize) usize {
        for (blocks, 0..) |blk, i| {
            if (line >= blk.first and line <= blk.last) return i;
        }
        return blocks.len - 1;
    }

    /// Appends the text of `line` (no newline) to `out`, with a newline first when it is not the first line written.
    fn appendLineText(a: std.mem.Allocator, b: *const Store, out: *std.ArrayList(u8), line: usize, first: bool) !void {
        if (!first) try out.append(a, '\n');
        const ls = b.lineStart(line);
        const le = ls + b.line(line).len;
        var parts = b.chunks(ls, le);
        while (parts.next()) |part| try out.appendSlice(a, part);
    }

    /// Puts the selections where an edit that moved them (duplicate, delete, move, newline) has to, recording them for redo too.
    fn setSelectionsAfter(ed: *Self, sels: []const Selection, primary: usize) void {
        ed.sels.clearRetainingCapacity();
        ed.sels.appendSliceAssumeCapacity(sels);
        ed.primary = @min(primary, ed.sels.items.len - 1);
        ed.normalize();
        const t = &ed.undo_stack.items[ed.undo_stack.items.len - 1];
        const n = @min(ed.sels.items.len, t.after.len);
        @memcpy(t.after[0..n], ed.sels.items[0..n]);
        t.after_len = n;
        t.primary_after = ed.primary;
    }

    fn changeCase(ed: *Self, kind: CaseKind) !void {
        var arena: std.heap.ArenaAllocator = .init(ed.store.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        var edits: std.ArrayList(Edit) = .empty;
        for (ed.sels.items) |s| {
            if (s.isEmpty()) continue;
            const src = try ed.store.copyRange(a, s.start(), s.end());
            const out = try a.alloc(u8, src.len);
            var word_start = true;
            for (src, out) |c, *o| {
                o.* = switch (kind) {
                    .upper => std.ascii.toUpper(c),
                    .lower => std.ascii.toLower(c),
                    .title => if (word_start) std.ascii.toUpper(c) else std.ascii.toLower(c),
                };
                word_start = !std.ascii.isAlphanumeric(c);
            }
            if (!std.mem.eql(u8, src, out)) try edits.append(a, .{ .start = s.start(), .end = s.end(), .text = out });
        }
        try ed.transact(edits.items, .keep);
    }

    fn insertSequence(ed: *Self, q: Sequence) !void {
        var arena: std.heap.ArenaAllocator = .init(ed.store.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const edits = try a.alloc(Edit, ed.sels.items.len);
        for (ed.sels.items, edits, 0..) |s, *e, i| {
            const value = q.start + q.step * @as(i64, @intCast(i));
            e.* = .{ .start = s.start(), .end = s.end(), .text = try sequenceText(a, q.kind, value) };
        }
        try ed.transact(edits, .cursor_after);
    }

    fn trimTrailing(ed: *Self) !void {
        var arena: std.heap.ArenaAllocator = .init(ed.store.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        var edits: std.ArrayList(Edit) = .empty;
        var next_line: usize = 0; // the first line not yet looked at: two carets on a line trim it once
        for (ed.sels.items) |s| {
            const first = ed.store.lineOf(s.start());
            var line = @max(first, next_line);
            const last = ed.store.lineOf(lastByte(&ed.store, s));
            while (line <= last) : (line += 1) {
                const ls = ed.store.lineStart(line);
                const text_line = ed.store.line(line);
                const kept = std.mem.trimEnd(u8, text_line, " \t");
                if (kept.len != text_line.len) {
                    try edits.append(a, .{ .start = ls + kept.len, .end = ls + text_line.len, .text = "" });
                }
            }
            next_line = last + 1;
        }
        try ed.transact(edits.items, .keep);
    }

    fn sortLines(ed: *Self, opts: SortOptions) !void {
        var arena: std.heap.ArenaAllocator = .init(ed.store.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        var edits: std.ArrayList(Edit) = .empty;
        var next_line: usize = 0;
        for (ed.sels.items) |s| {
            const first = ed.store.lineOf(s.start());
            const last = ed.store.lineOf(lastByte(&ed.store, s));
            if (last == first or first < next_line) continue; // within one line there is nothing to sort
            const lines = try a.alloc([]const u8, last - first + 1);
            for (lines, first..) |*l, n| l.* = try a.dupe(u8, ed.store.line(n)); // copied: `line` lends one at a time
            std.mem.sort([]const u8, lines, opts.descending, lineLess);
            var joined: std.ArrayList(u8) = .empty;
            for (lines, 0..) |l, i| {
                if (i > 0) try joined.append(a, '\n');
                try joined.appendSlice(a, l);
            }
            const start = ed.store.lineStart(first);
            const end = ed.store.lineStart(last) + ed.store.line(last).len;
            try edits.append(a, .{ .start = start, .end = end, .text = joined.items });
            next_line = last + 1;
        }
        try ed.transact(edits.items, .keep);
    }

    fn lineLess(descending: bool, x: []const u8, y: []const u8) bool {
        return if (descending) std.mem.lessThan(u8, y, x) else std.mem.lessThan(u8, x, y);
    }

    /// The last byte a selection covers: one that ends at the start of a line does not touch that line.
    fn lastByte(b: *const Store, s: Selection) usize {
        const e = s.end();
        return if (e > s.start() and b.byteAt(e - 1) == '\n') e - 1 else e;
    }

    // ---- the one place text changes ----

    /// Applies `edits` (ascending and not overlapping) as one undo step. Everything that can fail is done before
    /// anything changes, so on an error nothing has.
    fn transact(ed: *Self, edits: []const Edit, after: After) !void {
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
        });
        for (ed.redo_stack.items) |t| freeTransaction(gpa, t);
        ed.redo_stack.clearRetainingCapacity();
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

    fn undo(ed: *Self) !void {
        const gpa = ed.store.gpa;
        if (ed.undo_stack.items.len == 0) return;
        const t = ed.undo_stack.items[ed.undo_stack.items.len - 1];
        var growth: usize = 0;
        for (t.edits) |r| growth += r.removed.len -| r.inserted.len;
        try ed.store.reserve(growth);
        try ed.sels.ensureTotalCapacity(gpa, t.before.len);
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
        ed.sels.clearRetainingCapacity();
        ed.sels.appendSliceAssumeCapacity(t.before);
        ed.primary = t.primary_before;
        ed.text_version +%= 1;
        ed.mapDecorations(maps);
        ed.noteChange(first, last_end, @intCast(@as(isize, @intCast(last_end)) + net), first_pt, last_end_pt);
        ed.redo_stack.appendAssumeCapacity(t);
    }

    fn redo(ed: *Self) !void {
        const gpa = ed.store.gpa;
        if (ed.redo_stack.items.len == 0) return;
        const t = ed.redo_stack.items[ed.redo_stack.items.len - 1];
        var growth: usize = 0;
        for (t.edits) |r| growth += r.inserted.len -| r.removed.len;
        try ed.store.reserve(growth);
        try ed.sels.ensureTotalCapacity(gpa, t.after_len);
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
        ed.sels.clearRetainingCapacity();
        ed.sels.appendSliceAssumeCapacity(t.after[0..t.after_len]);
        ed.primary = t.primary_after;
        ed.text_version +%= 1;
        ed.mapDecorations(maps);
        ed.noteChange(first, last_end, @intCast(@as(isize, @intCast(last_end)) + net), first_pt, last_end_pt);
        ed.undo_stack.appendAssumeCapacity(t);
    }

    /// Where edit `i` of a transaction starts in the text after the transaction.
    fn postStart(edits: []const EditRecord, i: usize) usize {
        var delta: isize = 0;
        for (edits[0..i]) |r| delta += @as(isize, @intCast(r.inserted.len)) - @as(isize, @intCast(r.removed.len));
        return @intCast(@as(isize, @intCast(edits[i].pre_start)) + delta);
    }
    };
}

pub const Buffer = BufferOf(Text);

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
fn sequenceText(a: std.mem.Allocator, kind: SequenceKind, value: i64) ![]const u8 {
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
    _ = @import("actions.zig");
    _ = @import("snapshot.zig");
    _ = @import("workspace.zig");
    _ = @import("runtime.zig");
    _ = @import("conformance.zig");
    _ = @import("completion.zig");
    _ = @import("completion_buffer_test.zig");
    _ = @import("debug_buffer_test.zig");
    _ = @import("runtime_completion_test.zig");
    _ = @import("runtime_debug_test.zig");
    _ = @import("runtime_navigation_test.zig");
    _ = @import("words.zig");
    _ = @import("words_test.zig");
    _ = @import("mouse_test.zig");
    _ = @import("lines_test.zig");
    _ = @import("runtime_files_test.zig");
    _ = @import("width.zig");
    _ = @import("search.zig");
}
