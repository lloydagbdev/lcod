//! The snapshot: everything a host needs to paint one frame of the editor, in one value, so a host does not ask for it
//! piece by piece. It is rows of text with annotations (which parts are selected, where the carets are, what the services
//! have said about a range) plus the few numbers and names a status line shows. Nothing in it is a color, a cell or a
//! pixel: the host decides how to draw it. It is the one channel the hosts read the editor through.
//!
//! It is built to cost little and to cross a process boundary as it is:
//!   - It holds only the rows the view shows (and a few extra the host asks for), never the whole text.
//!   - It owns everything in it, text and names included: nothing points into the editor, so it stays valid whatever
//!     commands run next, and a protocol would send it (or the part that changed) as it stands.
//!   - A `Snapshot` is a reusable buffer: `update` keeps its capacity, so once it has grown to the frame's size a frame
//!     allocates nothing.
//!   - `update` returns false, and does no work, when the editor has not changed since the last one (`Buffer.version`).
//!   - The rows are built by walking lines from the first visible one, not by asking for each line from the start.
//!   - Annotations per row are bounded where they come from the carets (`root.max_marks`); decorations are as many as the
//!     services set.
//!
//! What is about the buffer comes from `update` (text, carets, modes, view). What is about the document's place in the
//! workspace (its name and file, whether it is modified or in conflict, which of how many buffers it is) comes from
//! `setMeta`, which the runtime calls with what only it knows; `Runtime.snapshot` does both.
const std = @import("std");
const core = @import("root.zig");

pub const BreakpointKind = enum { plain, conditional, log };

/// One visible line.
pub const Row = struct {
    /// 0-based line number in the whole text.
    line: usize,
    /// The line without its newline. Owned by the snapshot: valid until its next `update`.
    text: []const u8,
    /// The selected ranges on this line, in bytes from the start of the line.
    ranges: []const core.Range,
    /// The extra carets on this line (the primary one is `primary`), in bytes from the start of the line.
    carets: []const usize,
    /// The primary caret, when it is on this line.
    primary: ?usize,
    /// What services said about ranges of this line (syntax classes, diagnostics, search matches), in bytes from the start
    /// of the line, in the order the owners set them. Empty until a service sets some.
    decorations: []const core.Decoration,
    /// There is a breakpoint on this line, and the debugger is stopped at this line: marks for the gutter and the line (`Buffer.toggleBreakpoint`,
    /// `Buffer.setExecutionLine`).
    breakpoint: bool = false,
    /// The line has a breakpoint the debug adapter said it could not place (no code there): drawn differently from a placed one. Only while a session exists and has said so.
    breakpoint_unverified: bool = false,
    /// The line has a user mark (`Command.mark_toggle`): drawn in the gutter's first column, below the debugger's marks in priority.
    user_mark: bool = false,
    /// The mark on the line is an agent's (`user_mark` is true too): a host draws it apart from the person's own.
    agent_mark: bool = false,
    /// What kind of breakpoint is on the line (when `breakpoint`): a plain one, one with a condition, or a logpoint (it has a log message, whatever else it has).
    breakpoint_kind: BreakpointKind = .plain,
    execution: bool = false,
    /// How this line differs from the committed text: the gutter's change bar (`Snapshot.setLineChanges`, set by the runtime).
    change: core.ChangeMark = .none,
    /// The tab stop width of the buffer this row is from (`Buffer.tab_width`): `cell` and a host that expands tabs to draw use it, so what is drawn and what the
    /// carets count agree.
    tab_width: u8 = core.default_tab_width,
    /// The first display cell the view shows (`Viewport.left`): what a host draws at its text area's first column. `cell` counts from
    /// the start of the line; `col` counts from this.
    left: usize = 0,
    /// The selection goes on past the end of this line, so its newline is selected: a host draws one more selected cell after the text.
    newline_selected: bool = false,

    /// Where a byte of this row is drawn, in cells from the text area's left edge: `cell` less `left`, and 0 when it is left of the view.
    pub fn col(row: Row, byte: usize) usize {
        return row.cell(byte) -| row.left;
    }

    /// The display cell a byte of this row lands on (tabs and wide characters counted): where to place a caret, a selection
    /// edge or a segment.
    pub fn cell(row: Row, byte: usize) usize {
        return core.cellOf(row.text, byte, core.clampTabWidth(row.tab_width));
    }
};

/// A stretch of a row that is drawn one way: the selection, a syntax class and a mark (a diagnostic or a search match)
/// each apply to all of it or none. Hosts turn these into styled text, so they all agree where one style ends and the next
/// begins.
pub const Segment = struct {
    /// Bytes from the start of the line.
    start: usize,
    end: usize,
    selected: bool,
    /// The class of the syntax decoration over it, if any.
    syntax: ?core.SyntaxClass,
    /// The strongest non-syntax decoration over it, if any: errors before warnings before hints, then the current match.
    mark: ?core.DecorationKind,
};

fn markRank(k: core.DecorationKind) u8 {
    return switch (k) {
        .syntax => 0,
        .pair => 1, // attributes only: any other mark over the same byte is stronger
        .match => 2,
        .match_current => 3,
        .diagnostic_hint => 4,
        .diagnostic_info => 5,
        .diagnostic_warning => 6,
        .diagnostic_error => 7,
        .breakpoint, .execution, .user_mark => 0, // line marks, never in a row's decorations
        .proposal => 0, // an anchor for a peer's proposal: not drawn
    };
}

/// Splits `row` into segments, in order and covering the whole line (an empty line has none). Appends to `out`.
pub fn segments(row: Row, gpa: std.mem.Allocator, out: *std.ArrayList(Segment)) !void {
    const n = row.text.len;
    if (n == 0) return;
    var cuts: std.ArrayList(usize) = .empty;
    defer cuts.deinit(gpa);
    try cuts.appendSlice(gpa, &.{ 0, n });
    for (row.ranges) |r| try cuts.appendSlice(gpa, &.{ @min(r.start, n), @min(r.end, n) });
    for (row.decorations) |d| try cuts.appendSlice(gpa, &.{ @min(d.start, n), @min(d.end, n) });
    std.mem.sort(usize, cuts.items, {}, std.sort.asc(usize));
    var prev: usize = 0;
    for (cuts.items) |c| {
        if (c <= prev) continue;
        var seg: Segment = .{ .start = prev, .end = c, .selected = false, .syntax = null, .mark = null };
        for (row.ranges) |r| {
            if (r.start <= prev and r.end >= c) seg.selected = true;
        }
        for (row.decorations) |d| {
            if (d.start > prev or d.end < c) continue;
            if (d.kind == .syntax) {
                if (seg.syntax == null) seg.syntax = d.class;
            } else if (seg.mark == null or markRank(d.kind) > markRank(seg.mark.?)) {
                seg.mark = d.kind;
            }
        }
        try out.append(gpa, seg);
        prev = c;
    }
}

/// One row of the completion list.
pub const CompletionRow = struct {
    label: []const u8,
    /// A short description (a signature, a type); empty when there is none.
    detail: []const u8,
    /// The language server protocol's `CompletionItemKind` number, 0 when unknown.
    kind: u8,
};

/// Where debugging is, for a status line (no panels): `off` when there is no debug session, and after one ended (the message then says how).
pub const DebugState = enum { off, starting, running, stopped };

/// What the debugger says: the state and a line of words ("stopped at a breakpoint in main (a.zig:12)", "exited with code 0", "no
/// .lcod/launch.zon"). Empty when there is nothing to say.
pub const Debug = struct { state: DebugState = .off, message: []const u8 = "" };

/// What a language server said about the place under the caret: how serious, and in words.
pub const Diagnostic = struct { kind: core.DecorationKind, message: []const u8 };

/// What the runtime knows about the current document that the buffer does not: where it sits in the workspace.
pub const Meta = struct {
    /// The buffer's name, as a tab or a picker shows it.
    name: []const u8,
    /// Its file (absolute), if it has one.
    path: ?[]const u8,
    /// Whether the text has changed since it was loaded or last saved.
    dirty: bool,
    /// The file changed on disk while this had unsaved changes: saving would overwrite it.
    conflict: bool,
    /// Which of how many buffers this is (0-based, in tab order).
    index: usize,
    count: usize,
    /// The file uses `\r\n` line endings (`eol.zig`): the text has none of the `\r`, and a save writes them back.
    crlf: bool = false,
    /// The language's name for a status bar (`syntax.Info.title`, `Text` when the file has none); static text, "" when nobody said.
    language: []const u8 = "",
    /// The file's bytes were valid UTF-8 when it was last read or written.
    utf8: bool = true,
};

pub const Snapshot = struct {
    gpa: std.mem.Allocator,

    /// The editor version this was built from; 0 until the first `update`.
    version: u64 = 0,
    /// The buffer it was built from: another buffer can be at the same version.
    buffer: core.BufferId = @fromBackingInt(@intCast(0)),
    /// The first visible line and how many rows the view has.
    top: usize = 0,
    /// The first display cell the view shows (`Viewport.left`); each `Row` carries it too.
    left: usize = 0,
    visible: usize = 0,
    /// Lines in the whole text.
    total_lines: usize = 0,
    /// The tab width of the buffer the rows are from (`Buffer.tab_width`): every row carries it, and the completion list uses it.
    tab_width: u8 = core.default_tab_width,
    /// Where the primary caret is.
    position: core.Position = .{ .line = 0, .col = 0, .cell = 0, .byte_in_line = 0 },
    selection_count: usize = 1,
    selecting: bool = false,
    recording: bool = false,
    /// Where the search of this buffer stands: whether there is one, how many matches, which is current.
    search: core.SearchStatus = .{},

    /// The completion list, when one is open: a window of at most `core.completion_rows_max` of the matches (owned here), which row of
    /// the window is selected, how many match in all, and where the word being completed starts (a line and a display cell
    /// from the view's left edge), so a host can put the list under it.
    completion_open: bool = false,
    completion_rows: []const CompletionRow = &.{},
    completion_selected: usize = 0,
    completion_total: usize = 0,
    completion_line: usize = 0,
    /// The display cell where the completed word starts, counted from the view's left edge (`left`): the same cells a `Row`
    /// draws in.
    completion_cell: usize = 0,
    completion_pool: std.ArrayList(u8) = .empty,
    completion_row_list: std.ArrayList(CompletionRow) = .empty,

    /// The most serious diagnostic under the primary caret, if any: how serious, and what it says (owned here).
    diagnostic_kind: ?core.DecorationKind = null,
    diagnostic_message: []const u8 = "",

    /// What the language server said about the place under the caret (owned here; empty when nothing is shown); see `setHover`.
    /// The checked-out branch (or `@` and the short commit when detached), "" when the directory is not in a repository (`setBranch`).
    branch: []const u8 = "",
    /// Whether the runtime looks at the open files on disk (`settings.disk_checks`); the status bar shows a dot for it.
    disk_checks: bool = true,
    branch_pool: std.ArrayList(u8) = .empty,
    /// The folder the editor works in, absolute, as the runtime has it (`setRoot`); "" until the first `Runtime.snapshot`.
    root: []const u8 = "",
    root_pool: std.ArrayList(u8) = .empty,
    /// The change marks of the current buffer, one per line (a copy), that `rows` take their `change` from.
    line_changes: std.ArrayList(core.ChangeMark) = .empty,
    /// New marks arrived and the rows built before them are stale, even when the buffer's version did not change.
    line_changes_new: bool = false,
    hover_text: []const u8 = "",
    hover_pool: std.ArrayList(u8) = .empty,

    /// The debugger's state and its last words (owned here); see `setDebug`.
    debug_state: DebugState = .off,
    debug_message: []const u8 = "",
    debug_pool: std.ArrayList(u8) = .empty,

    // from `setMeta`
    name: []const u8 = "",
    path: ?[]const u8 = null,
    dirty: bool = false,
    /// The buffer's file uses `\r\n` line endings (`Meta.crlf`).
    crlf: bool = false,
    /// `Meta.language` and `Meta.utf8`.
    language: []const u8 = "",
    utf8: bool = true,
    conflict: bool = false,
    buffer_index: usize = 0,
    buffer_count: usize = 1,

    rows_list: std.ArrayList(Row) = .empty,
    text_pool: std.ArrayList(u8) = .empty,
    ranges_pool: std.ArrayList(core.Range) = .empty,
    carets_pool: std.ArrayList(usize) = .empty,
    decos_pool: std.ArrayList(core.Decoration) = .empty,
    /// The name and the path, owned (`path_len` is how much of it is the path; `has_path` whether there is one).
    meta_pool: std.ArrayList(u8) = .empty,
    diag_pool: std.ArrayList(u8) = .empty,
    name_len: usize = 0,
    has_path: bool = false,
    /// How many rows were asked for the last time, so a different request rebuilds even when nothing else changed.
    asked: usize = std.math.maxInt(usize),
    /// Per row, where its pieces start in the pools, while the rows are being built.
    drafts: std.ArrayList(Draft) = .empty,

    const Draft = struct { line: usize, t0: usize, t1: usize, r0: usize, r1: usize, c0: usize, c1: usize, d0: usize, d1: usize, primary: ?usize, newline: bool, bp: bool, bp_kind: core.BreakpointKind, ex: bool, um: bool, am: bool };

    pub fn init(gpa: std.mem.Allocator) Snapshot {
        return .{ .gpa = gpa };
    }

    pub fn deinit(s: *Snapshot) void {
        s.rows_list.deinit(s.gpa);
        s.text_pool.deinit(s.gpa);
        s.ranges_pool.deinit(s.gpa);
        s.carets_pool.deinit(s.gpa);
        s.decos_pool.deinit(s.gpa);
        s.meta_pool.deinit(s.gpa);
        s.diag_pool.deinit(s.gpa);
        s.debug_pool.deinit(s.gpa);
        s.hover_pool.deinit(s.gpa);
        s.branch_pool.deinit(s.gpa);
        s.root_pool.deinit(s.gpa);
        s.line_changes.deinit(s.gpa);
        s.completion_pool.deinit(s.gpa);
        s.completion_row_list.deinit(s.gpa);
        s.drafts.deinit(s.gpa);
    }

    /// The rows to draw, top to bottom.
    pub fn rows(s: *const Snapshot) []const Row {
        return s.rows_list.items;
    }

    /// Says which editor version this snapshot stands for, without rebuilding it (`update`): a caller that lays a view out without counting
    /// it as a change (`Runtime.snapshotOf` shows a parked view and puts the buffer's counter back) tells the next `update` what to compare
    /// against, so asking again with nothing changed does no work.
    pub fn settleVersion(s: *Snapshot, version: u64) void {
        s.version = version;
    }

    /// Brings the snapshot up to date: lays the view out for `visible` rows, then holds those and `extra` more below (a
    /// partly visible row), as far as the text goes. `ed` is any buffer (any storage). False, and nothing done, when
    /// nothing has changed since the last update. Fails only when memory runs out; the snapshot is then empty, and the
    /// next update builds it again.
    pub fn update(s: *Snapshot, ed: anytype, visible: usize, extra: usize) !bool {
        ed.setViewSize(visible); // may move the view, which counts as a change
        const wanted = visible + extra;
        const tab_width: u8 = @intCast(core.clampTabWidth(ed.tab_width));
        if (s.version == ed.version() and s.buffer == ed.id and s.asked == wanted and s.tab_width == tab_width and !s.line_changes_new) return false;

        const buf = ed.text();
        const view = ed.viewport();
        const total = buf.lineCount();
        const first = view.top;
        const count = @min(wanted, total -| first);

        // the pools are rewritten under the rows from here: if anything fails, the snapshot is left empty and "never
        // updated" (not pointing at pools that changed), and the next call rebuilds it
        s.rows_list.clearRetainingCapacity();
        s.version = 0;
        s.asked = std.math.maxInt(usize);

        // build into the drafts and the pools first, and fit them to the rows only when nothing more can fail
        s.drafts.clearRetainingCapacity();
        s.text_pool.clearRetainingCapacity();
        s.ranges_pool.clearRetainingCapacity();
        s.carets_pool.clearRetainingCapacity();
        s.decos_pool.clearRetainingCapacity();
        try s.drafts.ensureTotalCapacity(s.gpa, count);
        var ls = buf.lineStart(first);
        for (0..count) |i| {
            const line = first + i;
            const t0 = s.text_pool.items.len;
            try s.text_pool.appendSlice(s.gpa, buf.line(line)); // copied: nothing here points into the editor
            const text_len = s.text_pool.items.len - t0;
            const marks = ed.marksBetween(ls, ls + text_len);
            const r0 = s.ranges_pool.items.len;
            try s.ranges_pool.appendSlice(s.gpa, marks.selected());
            const c0 = s.carets_pool.items.len;
            try s.carets_pool.appendSlice(s.gpa, marks.extraCarets());
            const d0 = s.decos_pool.items.len;
            try ed.decorationsBetween(s.gpa, ls, ls + text_len, &s.decos_pool);
            // line marks of the debug owner: on this line when they start from its first byte through its newline
            var bp = false;
            var bp_kind: core.BreakpointKind = .plain;
            var ex = false;
            for (ed.decos.get(.debug).items) |d| {
                if (d.start < ls) continue;
                if (d.start > ls + text_len) break;
                if (d.kind == .breakpoint) {
                    bp = true;
                    if (ed.breakpointDetail(d.id)) |detail| {
                        if (detail.log_message.len > 0) {
                            bp_kind = .log; // a log message wins over a condition
                        } else if (detail.condition.len > 0 and bp_kind != .log) {
                            bp_kind = .conditional;
                        }
                    }
                }
                if (d.kind == .execution) ex = true;
            }
            // the user's line marks: the same first byte of the line, from their own owner and kind
            var um = false;
            var am = false;
            for (ed.decos.get(.mark).items) |d| {
                if (d.start < ls) continue;
                if (d.start > ls + text_len) break;
                if (d.kind == .user_mark) {
                    um = true;
                    if (ed.userMarkIsAgent(d.id)) am = true;
                }
            }
            s.drafts.appendAssumeCapacity(.{
                .line = line,
                .t0 = t0,
                .t1 = t0 + text_len,
                .r0 = r0,
                .r1 = s.ranges_pool.items.len,
                .c0 = c0,
                .c1 = s.carets_pool.items.len,
                .d0 = d0,
                .d1 = s.decos_pool.items.len,
                .primary = marks.primary,
                .newline = marks.newline,
                .bp = bp,
                .bp_kind = bp_kind,
                .ex = ex,
                .um = um,
                .am = am,
            });
            ls += text_len + 1;
        }
        try s.rows_list.ensureTotalCapacity(s.gpa, count);

        // from here nothing fails
        s.rows_list.clearRetainingCapacity();
        s.tab_width = tab_width;
        s.top = view.top;
        s.left = view.left;
        s.visible = view.visible;
        for (s.drafts.items) |d| s.rows_list.appendAssumeCapacity(.{
            .line = d.line,
            .text = s.text_pool.items[d.t0..d.t1],
            .ranges = s.ranges_pool.items[d.r0..d.r1],
            .carets = s.carets_pool.items[d.c0..d.c1],
            .primary = d.primary,
            .newline_selected = d.newline,
            .decorations = s.decos_pool.items[d.d0..d.d1],
            .breakpoint = d.bp,
            .breakpoint_kind = d.bp_kind,
            .execution = d.ex,
            .user_mark = d.um,
            .agent_mark = d.am,
            .change = if (d.line < s.line_changes.items.len) s.line_changes.items[d.line] else .none,
            .tab_width = s.tab_width,
            .left = s.left,
        });
        s.total_lines = total;
        s.position = ed.position();
        s.selection_count = ed.selections().len;
        s.selecting = ed.isSelecting();
        s.recording = ed.isRecording();
        s.search = ed.searchStatus();
        try s.updateCompletion(ed);
        s.version = ed.version();
        s.buffer = ed.id;
        s.asked = wanted;
        s.line_changes_new = false;
        return true;
    }

    /// Copies the completion list of `ed` (its window of rows, the selection, the anchor) into the snapshot, or marks it closed.
    fn updateCompletion(s: *Snapshot, ed: anytype) !void {
        if (!ed.completionOpen()) {
            s.completion_open = false;
            s.completion_rows = &.{};
            s.completion_selected = 0;
            s.completion_total = 0;
            return;
        }
        const w = ed.completionWindow(core.completion_rows_max).?;
        const end = @min(w.start + core.completion_rows_max, w.total);
        const count = end - w.start;

        // Two passes: the pool must not move under slices already taken from it.
        var bytes: usize = 0;
        for (w.start..end) |n| {
            const item = ed.completion.items.items[ed.completion.shown.items[n]];
            bytes += item.label.len + item.detail.len;
        }

        s.completion_rows = &.{};
        s.completion_row_list.clearRetainingCapacity();
        s.completion_pool.clearRetainingCapacity();
        try s.completion_pool.ensureTotalCapacity(s.gpa, bytes);
        try s.completion_row_list.ensureTotalCapacity(s.gpa, count);

        // Nothing below can fail.
        for (w.start..end) |n| {
            const item = ed.completion.items.items[ed.completion.shown.items[n]];
            const l0 = s.completion_pool.items.len;
            s.completion_pool.appendSliceAssumeCapacity(item.label);
            const l1 = s.completion_pool.items.len;
            s.completion_pool.appendSliceAssumeCapacity(item.detail);
            const l2 = s.completion_pool.items.len;
            s.completion_row_list.appendAssumeCapacity(.{
                .label = s.completion_pool.items[l0..l1],
                .detail = s.completion_pool.items[l1..l2],
                .kind = item.kind,
            });
        }
        s.completion_rows = s.completion_row_list.items;
        s.completion_open = true;
        s.completion_selected = w.selected - w.start;
        s.completion_total = w.total;
        s.completion_line = w.line;
        s.completion_cell = w.cell -| s.left;
    }

    /// Sets the root folder's path (copied). True if it changed.
    pub fn setRoot(s: *Snapshot, path: []const u8) !bool {
        if (std.mem.eql(u8, path, s.root)) return false;
        var fresh: std.ArrayList(u8) = .empty;
        errdefer fresh.deinit(s.gpa);
        try fresh.appendSlice(s.gpa, path);
        s.root_pool.deinit(s.gpa);
        s.root_pool = fresh;
        s.root = s.root_pool.items;
        return true;
    }

    /// Sets the branch text ("" for none). True if it changed.
    pub fn setBranch(s: *Snapshot, text: []const u8) !bool {
        if (std.mem.eql(u8, text, s.branch)) return false;
        var fresh: std.ArrayList(u8) = .empty;
        errdefer fresh.deinit(s.gpa);
        try fresh.appendSlice(s.gpa, text);
        s.branch_pool.deinit(s.gpa);
        s.branch_pool = fresh;
        s.branch = s.branch_pool.items;
        return true;
    }

    /// Sets the change marks of the current buffer (copied); the `change` of each row built afterwards is the mark of its line, `.none` past the
    /// end of the marks. True if they changed. The rows already built are not touched: call it before `update`.
    pub fn setLineChanges(s: *Snapshot, marks: []const core.ChangeMark) !bool {
        if (std.mem.eql(core.ChangeMark, marks, s.line_changes.items)) return false;
        var fresh: std.ArrayList(core.ChangeMark) = .empty;
        errdefer fresh.deinit(s.gpa);
        try fresh.appendSlice(s.gpa, marks);
        s.line_changes.deinit(s.gpa);
        s.line_changes = fresh;
        s.line_changes_new = true;
        return true;
    }

    /// Sets the hover text ("" for none). True if it changed.
    pub fn setHover(s: *Snapshot, text: []const u8) !bool {
        if (std.mem.eql(u8, text, s.hover_text)) return false;
        var fresh: std.ArrayList(u8) = .empty;
        errdefer fresh.deinit(s.gpa);
        try fresh.appendSlice(s.gpa, text);
        s.hover_pool.deinit(s.gpa);
        s.hover_pool = fresh;
        s.hover_text = s.hover_pool.items;
        return true;
    }

    /// Sets what the debugger says. True if it changed.
    pub fn setDebug(s: *Snapshot, d: Debug) !bool {
        if (d.state == s.debug_state and std.mem.eql(u8, d.message, s.debug_message)) return false;
        var fresh: std.ArrayList(u8) = .empty;
        errdefer fresh.deinit(s.gpa);
        try fresh.appendSlice(s.gpa, d.message);
        s.debug_pool.deinit(s.gpa);
        s.debug_pool = fresh;
        s.debug_message = s.debug_pool.items;
        s.debug_state = d.state;
        return true;
    }

    /// Marks the rows whose breakpoint the session could not place (`session.breakpointVerified`, with the lines as they were sent)
    /// and clears the mark on the others. True if a row changed. The rows are left as they are otherwise: this needs no rebuild.
    pub fn setUnverified(s: *Snapshot, session: anytype, path: []const u8) bool {
        var changed = false;
        for (s.rows_list.items) |*row| {
            const line = std.math.cast(u32, row.line + 1);
            const want = row.breakpoint and line != null and !session.breakpointVerified(path, line.?);
            if (row.breakpoint_unverified != want) {
                row.breakpoint_unverified = want;
                changed = true;
            }
        }
        return changed;
    }

    /// Clears `breakpoint_unverified` on every row (there is no session to say otherwise). True if a row changed.
    pub fn clearUnverified(s: *Snapshot) bool {
        var changed = false;
        for (s.rows_list.items) |*row| {
            if (!row.breakpoint_unverified) continue;
            row.breakpoint_unverified = false;
            changed = true;
        }
        return changed;
    }

    /// Sets the diagnostic under the caret (null for none). True if it changed.
    pub fn setDiagnostic(s: *Snapshot, d: ?Diagnostic) !bool {
        const kind: ?core.DecorationKind = if (d) |x| x.kind else null;
        const message: []const u8 = if (d) |x| x.message else "";
        if (kind == s.diagnostic_kind and std.mem.eql(u8, message, s.diagnostic_message)) return false;
        var fresh: std.ArrayList(u8) = .empty;
        errdefer fresh.deinit(s.gpa);
        try fresh.appendSlice(s.gpa, message);
        s.diag_pool.deinit(s.gpa);
        s.diag_pool = fresh;
        s.diagnostic_message = s.diag_pool.items;
        s.diagnostic_kind = kind;
        return true;
    }

    /// Sets what is about the document's place in the workspace. True if anything changed (the host redraws its status).
    /// Fails only when memory runs out, and then nothing has changed.
    pub fn setMeta(s: *Snapshot, m: Meta) !bool {
        const path_now: ?[]const u8 = if (s.has_path) s.meta_pool.items[s.name_len..] else null;
        const same_path = (m.path == null and path_now == null) or
            (m.path != null and path_now != null and std.mem.eql(u8, m.path.?, path_now.?));
        if (same_path and std.mem.eql(u8, m.name, s.name) and m.dirty == s.dirty and m.conflict == s.conflict and
            m.crlf == s.crlf and m.index == s.buffer_index and m.count == s.buffer_count and
            m.utf8 == s.utf8 and std.mem.eql(u8, m.language, s.language)) return false;
        var fresh: std.ArrayList(u8) = .empty;
        errdefer fresh.deinit(s.gpa);
        try fresh.ensureTotalCapacity(s.gpa, m.name.len + (if (m.path) |p| p.len else 0));
        fresh.appendSliceAssumeCapacity(m.name);
        if (m.path) |p| fresh.appendSliceAssumeCapacity(p);
        s.meta_pool.deinit(s.gpa);
        s.meta_pool = fresh;
        s.name_len = m.name.len;
        s.has_path = m.path != null;
        s.name = s.meta_pool.items[0..s.name_len];
        s.path = if (s.has_path) s.meta_pool.items[s.name_len..] else null;
        s.dirty = m.dirty;
        s.conflict = m.conflict;
        s.crlf = m.crlf;
        s.language = m.language;
        s.utf8 = m.utf8;
        s.buffer_index = m.index;
        s.buffer_count = m.count;
        return true;
    }
};

fn make(contents: []const u8) !core.Buffer {
    var ed = try core.Buffer.init(std.testing.allocator);
    errdefer ed.deinit();
    try ed.load(contents);
    return ed;
}

test "the rows are the visible lines, with the selected ranges and the carets on each" {
    var ed = try make("abcd\nef\ngh\nij");
    defer ed.deinit();
    var snap = Snapshot.init(std.testing.allocator);
    defer snap.deinit();

    try ed.run(.{ .move = .right });
    try ed.run(.{ .extend = .right });
    try ed.run(.{ .extend = .right }); // "bc" selected on line 0
    try ed.run(.add_cursor_below); // a caret on line 1, the new primary

    try std.testing.expect(try snap.update(&ed, 3, 0));
    try std.testing.expectEqual(@as(usize, 3), snap.rows().len);
    try std.testing.expectEqual(@as(usize, 4), snap.total_lines);
    try std.testing.expectEqual(@as(usize, 2), snap.selection_count);

    const first = snap.rows()[0];
    try std.testing.expectEqual(@as(usize, 0), first.line);
    try std.testing.expectEqualStrings("abcd", first.text);
    try std.testing.expectEqual(@as(usize, 1), first.ranges.len);
    try std.testing.expectEqual(core.Range{ .start = 1, .end = 3 }, first.ranges[0]);
    try std.testing.expectEqualSlices(usize, &.{3}, first.carets); // the head of the selection, not the primary
    try std.testing.expectEqual(@as(?usize, null), first.primary);

    const second = snap.rows()[1];
    try std.testing.expectEqualStrings("ef", second.text);
    try std.testing.expectEqual(@as(?usize, 2), second.primary);
    try std.testing.expectEqual(@as(usize, 0), second.ranges.len);
    try std.testing.expectEqual(@as(usize, 1), snap.position.line);
}

test "it has nothing to do when the editor has not changed, and redoes the work when it has" {
    var ed = try make("a\nb\nc");
    defer ed.deinit();
    var snap = Snapshot.init(std.testing.allocator);
    defer snap.deinit();

    try std.testing.expect(try snap.update(&ed, 3, 0));
    try std.testing.expect(!try snap.update(&ed, 3, 0)); // the same editor, the same request
    try std.testing.expect(try snap.update(&ed, 3, 1)); // a different request, rebuilt
    try std.testing.expect(!try snap.update(&ed, 3, 1));

    try ed.run(.{ .insert = "x" });
    try std.testing.expect(try snap.update(&ed, 3, 1));
    try std.testing.expectEqualStrings("xa", snap.rows()[0].text);

    try ed.run(.toggle_selecting); // a mode counts too: the status line shows it
    try std.testing.expect(try snap.update(&ed, 3, 1));
    try std.testing.expect(snap.selecting);
}

test "a short text gives fewer rows, an extra row is held when there is one, and the wheel changes the rows" {
    var ed = try make("1\n2\n3\n4\n5\n6");
    defer ed.deinit();
    var snap = Snapshot.init(std.testing.allocator);
    defer snap.deinit();

    _ = try snap.update(&ed, 4, 1); // four visible rows and one partly visible
    try std.testing.expectEqual(@as(usize, 5), snap.rows().len);
    try std.testing.expectEqual(@as(usize, 4), snap.visible);

    try ed.run(.{ .scroll_lines = 4 });
    _ = try snap.update(&ed, 4, 1);
    try std.testing.expectEqual(@as(usize, 4), snap.top);
    try std.testing.expectEqual(@as(usize, 2), snap.rows().len); // only two lines are left
    try std.testing.expectEqualStrings("5", snap.rows()[0].text);

    var short = try make("only");
    defer short.deinit();
    _ = try snap.update(&short, 10, 1);
    try std.testing.expectEqual(@as(usize, 1), snap.rows().len);
}

test "a selection across lines is one range on each line it touches" {
    var ed = try make("abc\ndef\nghi");
    defer ed.deinit();
    var snap = Snapshot.init(std.testing.allocator);
    defer snap.deinit();

    try ed.run(.{ .move = .{ .to = 1 } });
    try ed.run(.{ .extend = .{ .to = 9 } }); // from b to h
    _ = try snap.update(&ed, 3, 0);
    try std.testing.expectEqual(core.Range{ .start = 1, .end = 3 }, snap.rows()[0].ranges[0]);
    try std.testing.expectEqual(core.Range{ .start = 0, .end = 3 }, snap.rows()[1].ranges[0]);
    try std.testing.expectEqual(core.Range{ .start = 0, .end = 1 }, snap.rows()[2].ranges[0]);
    try std.testing.expectEqual(@as(?usize, 1), snap.rows()[2].primary);
}

test "a selection that goes past a line's end marks that row's newline as selected, an empty line included" {
    var ed = try make("abc\n\ndef");
    defer ed.deinit();
    var snap = Snapshot.init(std.testing.allocator);
    defer snap.deinit();

    try ed.run(.{ .move = .{ .to = 1 } });
    try ed.run(.{ .extend = .{ .to = 6 } }); // from b into the middle of "def"
    _ = try snap.update(&ed, 3, 0);
    try std.testing.expect(snap.rows()[0].newline_selected);
    try std.testing.expect(snap.rows()[1].newline_selected); // the empty line has no text to select, only its newline
    for (snap.rows()[1].ranges) |r| try std.testing.expectEqual(r.start, r.end); // nothing to paint but the newline
    try std.testing.expect(!snap.rows()[2].newline_selected); // the selection ends inside it

    try ed.run(.{ .move = .{ .to = 1 } });
    try ed.run(.{ .extend = .{ .to = 3 } }); // up to the end of "abc", newline not included
    _ = try snap.update(&ed, 3, 0);
    try std.testing.expect(!snap.rows()[0].newline_selected);
}

test "once it has grown to a frame's size, a frame allocates nothing" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var ed = try make("one\ntwo\nthree\nfour\nfive\nsix\nseven");
    defer ed.deinit();
    var snap = Snapshot.init(failing.allocator());
    defer snap.deinit();

    try ed.run(.add_cursor_below);
    _ = try snap.update(&ed, 5, 1); // grows to this frame's size
    failing.fail_index = failing.alloc_index; // from now on any allocation fails

    for (0..5) |_| {
        try ed.run(.{ .move = .right }); // changes what is shown, with the same number of carets and rows
        try std.testing.expect(try snap.update(&ed, 5, 1));
    }
}

test "running out of memory while updating leaves the snapshot empty, and the next update builds it again" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var ed = try make("a\nb\nc");
    defer ed.deinit();
    var snap = Snapshot.init(failing.allocator());
    defer snap.deinit();
    _ = try snap.update(&ed, 3, 0);
    try std.testing.expectEqual(@as(usize, 3), snap.rows().len);

    try ed.run(.add_cursor_below); // an extra caret: the carets pool has to grow
    failing.fail_index = failing.alloc_index;
    try std.testing.expectError(error.OutOfMemory, snap.update(&ed, 3, 0));
    try std.testing.expectEqual(@as(usize, 0), snap.rows().len); // not rows pointing at a half-rewritten pool
    try std.testing.expectEqual(@as(u64, 0), snap.version);

    failing.fail_index = std.math.maxInt(usize);
    try std.testing.expect(try snap.update(&ed, 3, 0));
    try std.testing.expectEqual(@as(usize, 3), snap.rows().len);
    try std.testing.expectEqualSlices(usize, &.{0}, snap.rows()[0].carets);
}

test "the snapshot owns its text and names: they outlive the commands that follow" {
    var ed = try make("abc\ndef");
    defer ed.deinit();
    var snap = Snapshot.init(std.testing.allocator);
    defer snap.deinit();
    _ = try snap.update(&ed, 2, 0);
    try std.testing.expect(try snap.setMeta(.{ .name = "a.zig", .path = "/p/a.zig", .dirty = true, .conflict = false, .index = 1, .count = 3 }));
    try std.testing.expect(!try snap.setMeta(.{ .name = "a.zig", .path = "/p/a.zig", .dirty = true, .conflict = false, .index = 1, .count = 3 }));
    const row = snap.rows()[0];
    try ed.run(.{ .insert = "ZZZ" }); // the buffer changes; the snapshot still holds what it took
    try std.testing.expectEqualStrings("abc", row.text);
    try std.testing.expectEqualStrings("a.zig", snap.name);
    try std.testing.expectEqualStrings("/p/a.zig", snap.path.?);
    try std.testing.expect(snap.dirty and !snap.conflict);
    try std.testing.expectEqual(@as(usize, 3), snap.buffer_count);
    try std.testing.expect(try snap.setMeta(.{ .name = "b", .path = null, .dirty = false, .conflict = true, .index = 0, .count = 1 }));
    try std.testing.expectEqual(@as(?[]const u8, null), snap.path);
    try std.testing.expectEqualStrings("b", snap.name);
}

test "decorations reach the rows clipped to each line, and move with the text when it changes" {
    var ed = try make("let x = 1\nlet y");
    defer ed.deinit();
    var snap = Snapshot.init(std.testing.allocator);
    defer snap.deinit();
    try ed.setDecorations(.syntax, &.{
        .{ .start = 0, .end = 3, .kind = .syntax, .class = .keyword },
        .{ .start = 10, .end = 13, .kind = .syntax, .class = .keyword },
    });
    try ed.setDecorations(.diagnostics, &.{.{ .start = 8, .end = 12, .kind = .diagnostic_error }}); // across the newline
    try std.testing.expect(try snap.update(&ed, 2, 0));
    const r0 = snap.rows()[0];
    const r1 = snap.rows()[1];
    try std.testing.expectEqual(@as(usize, 2), r0.decorations.len);
    try std.testing.expectEqual(core.SyntaxClass.keyword, r0.decorations[0].class);
    try std.testing.expectEqual(core.Decoration{ .start = 8, .end = 9, .kind = .diagnostic_error }, r0.decorations[1]); // clipped
    try std.testing.expectEqual(@as(usize, 2), r1.decorations.len);
    try std.testing.expectEqual(core.Decoration{ .start = 0, .end = 2, .kind = .diagnostic_error }, r1.decorations[1]);

    var segs: std.ArrayList(Segment) = .empty;
    defer segs.deinit(std.testing.allocator);
    try segments(r0, std.testing.allocator, &segs);
    try std.testing.expectEqual(@as(usize, 3), segs.items.len); // "let" | " x = " | "1"
    try std.testing.expectEqual(@as(?core.SyntaxClass, .keyword), segs.items[0].syntax);
    try std.testing.expectEqual(@as(?core.SyntaxClass, null), segs.items[1].syntax);
    try std.testing.expectEqual(@as(?core.DecorationKind, .diagnostic_error), segs.items[2].mark);

    try ed.run(.{ .insert = "x" }); // at the start: everything after it shifts by one
    try std.testing.expect(try snap.update(&ed, 2, 0));
    try std.testing.expectEqual(core.Decoration{ .start = 1, .end = 4, .kind = .syntax, .class = .keyword }, snap.rows()[0].decorations[0]);
    try std.testing.expectEqual(core.Decoration{ .start = 9, .end = 10, .kind = .diagnostic_error }, snap.rows()[0].decorations[1]);
}

test "a selection and a decoration split a row into segments where either starts or ends" {
    var ed = try make("abcdefgh");
    defer ed.deinit();
    var snap = Snapshot.init(std.testing.allocator);
    defer snap.deinit();
    try ed.run(.{ .move = .{ .to = 2 } });
    try ed.run(.{ .extend = .{ .to = 5 } }); // "cde" selected
    try ed.setDecorations(.search, &.{.{ .start = 4, .end = 7, .kind = .match }}); // "efg"
    _ = try snap.update(&ed, 1, 0);
    var segs: std.ArrayList(Segment) = .empty;
    defer segs.deinit(std.testing.allocator);
    try segments(snap.rows()[0], std.testing.allocator, &segs);
    // ab | cd (selected) | e (selected, match) | fg (match) | h
    try std.testing.expectEqual(@as(usize, 5), segs.items.len);
    try std.testing.expect(segs.items[1].selected and segs.items[1].mark == null);
    try std.testing.expect(segs.items[2].selected and segs.items[2].mark == .match);
    try std.testing.expect(!segs.items[3].selected and segs.items[3].mark == .match);
    try std.testing.expectEqual(@as(usize, 8), segs.items[4].end);
}

test "the search shows as match decorations on the rows, and its status is in the snapshot" {
    var ed = try make("one two\nthree one\nfour");
    defer ed.deinit();
    var snap = Snapshot.init(std.testing.allocator);
    defer snap.deinit();
    try ed.run(.{ .search = .{ .query = "one" } });
    try std.testing.expect(try snap.update(&ed, 3, 0));
    try std.testing.expect(snap.search.active);
    try std.testing.expectEqual(@as(usize, 2), snap.search.count);
    try std.testing.expectEqual(@as(usize, 1), snap.search.index);
    try std.testing.expectEqual(core.DecorationKind.match_current, snap.rows()[0].decorations[0].kind); // the one selected
    try std.testing.expectEqual(core.Decoration{ .start = 6, .end = 9, .kind = .match }, snap.rows()[1].decorations[0]);
    try ed.run(.search_next);
    try std.testing.expect(try snap.update(&ed, 3, 0));
    try std.testing.expectEqual(@as(usize, 2), snap.search.index);
    try std.testing.expectEqual(core.DecorationKind.match, snap.rows()[0].decorations[0].kind);
    try std.testing.expectEqual(core.DecorationKind.match_current, snap.rows()[1].decorations[0].kind);
    try ed.run(.search_clear);
    try std.testing.expect(try snap.update(&ed, 3, 0));
    try std.testing.expect(!snap.search.active);
    try std.testing.expectEqual(@as(usize, 0), snap.rows()[1].decorations.len);
}

test "a snapshot's rows carry the buffer's tab width, and a row's cell follows it" {
    var ed = try core.BufferOf(core.Text).init(std.testing.allocator);
    defer ed.deinit();
    try ed.load("\tx\n");
    var snap = Snapshot.init(std.testing.allocator);
    defer snap.deinit();
    _ = try snap.update(&ed, 4, 0);
    try std.testing.expectEqual(@as(u8, 4), snap.rows()[0].tab_width);
    try std.testing.expectEqual(@as(usize, 4), snap.rows()[0].cell(1));
    ed.tab_width = 2;
    _ = try snap.update(&ed, 4, 0);
    try std.testing.expectEqual(@as(u8, 2), snap.rows()[0].tab_width);
    try std.testing.expectEqual(@as(usize, 2), snap.rows()[0].cell(1));
}

test "scrolled sideways: the rows say where the view starts, and the caret, the completion and the columns follow" {
    var ed = try make("0123456789012345678901234567890123456789\nab");
    defer ed.deinit();
    var snap = Snapshot.init(std.testing.allocator);
    defer snap.deinit();

    // no width told: no sideways scroll
    try ed.run(.{ .move = .line_end });
    _ = try snap.update(&ed, 3, 0);
    try std.testing.expectEqual(@as(usize, 0), snap.rows()[0].left);
    try std.testing.expectEqual(@as(usize, 40), snap.rows()[0].col(40));

    ed.setViewWidth(10); // margin 4: the caret at cell 40 puts the view's left at 40 + 4 + 1 - 10
    try std.testing.expect(try snap.update(&ed, 3, 0)); // the view moved: a change
    try std.testing.expectEqual(@as(usize, 35), snap.left);
    const row = snap.rows()[0];
    try std.testing.expectEqual(@as(usize, 35), row.left);
    try std.testing.expectEqual(@as(usize, 40), row.cell(40)); // cells still count from the line's start
    try std.testing.expectEqual(@as(usize, 5), row.col(40)); // columns from the view's
    try std.testing.expectEqual(@as(usize, 0), row.col(10)); // left of the view: 0
    try std.testing.expectEqual(@as(usize, 35), snap.rows()[1].left); // every row of the frame

    try ed.run(.{ .insert = "x" }); // typing past the edge goes on following
    _ = try snap.update(&ed, 3, 0);
    try std.testing.expectEqual(@as(usize, 36), snap.left);

    try ed.run(.{ .move = .line_start });
    _ = try snap.update(&ed, 3, 0);
    try std.testing.expectEqual(@as(usize, 0), snap.left);
    try std.testing.expect(!try snap.update(&ed, 3, 0)); // nothing changed since
}

test "a completion list is placed relative to the view's left edge" {
    var ed = try make("0123456789012345678901234567890123456789fo");
    defer ed.deinit();
    var snap = Snapshot.init(std.testing.allocator);
    defer snap.deinit();
    ed.setViewWidth(10);
    try ed.run(.{ .move = .line_end });
    _ = try snap.update(&ed, 3, 0);
    try ed.offerCompletion(40, false, &.{.{ .label = "foo", .filter_text = "foo", .new_text = "foo" }}); // the word "fo" starts at byte 40, cell 40
    _ = try snap.update(&ed, 3, 0);
    try std.testing.expect(snap.completion_open);
    try std.testing.expectEqual(@as(usize, 40 -| snap.left), snap.completion_cell);
}

test "setRoot copies the path, and says whether it changed" {
    var snap = Snapshot.init(std.testing.allocator);
    defer snap.deinit();
    try std.testing.expectEqualStrings("", snap.root);
    var path = [_]u8{ '/', 'a', '/', 'b' };
    try std.testing.expect(try snap.setRoot(&path));
    path[1] = 'x'; // the snapshot has its own copy
    try std.testing.expectEqualStrings("/a/b", snap.root);
    try std.testing.expect(!(try snap.setRoot("/a/b")));
    try std.testing.expect(try snap.setRoot("/c"));
    try std.testing.expectEqualStrings("/c", snap.root);
    try std.testing.expect(try snap.setRoot(""));
    try std.testing.expectEqualStrings("", snap.root);
}
