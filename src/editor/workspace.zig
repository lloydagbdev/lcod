//! Several buffers, managed by the core: a registry with stable ids, and the commands to open, close, switch, and step
//! through them (`BufferCommand`, run on a `Workspace`; they are in the catalog like any other action). Each buffer is
//! an `Buffer`, so it keeps its own text, carets, undo history, recording and view.
//!
//! What the core does not do is choose or show them: the buffer picker, a tab bar, where the list sits on the screen
//! are the host's. A host asks for the list (`buffers`), shows it however it likes, and runs `switch_to` with the id of
//! the one picked. Reading a file into a buffer, and writing it out, are not done here either, nor by the host: this is
//! the pure tier, with no I/O. `open` takes the bytes, a file's path and state are data the `Runtime` (runtime.zig) sets,
//! and the runtime is what reads, writes and watches.
//!
//! There is always at least one buffer. A host fetches `current()` each frame (a command can change it) and keeps ids,
//! never pointers, across commands.
const std = @import("std");
const core = @import("root.zig");
const Eol = @import("eol.zig").Eol;

/// What a host needs to list one buffer (in a picker or a tab bar).
pub const Info = struct {
    id: core.BufferId,
    /// Borrowed: valid until the next command or `open`.
    name: []const u8,
    dirty: bool,
    lines: usize,
    /// Rises with every time the buffer becomes current, so a host can sort a picker most recently used first.
    last_used: u64,
    current: bool,
    /// The buffer's file (absolute), if it has one. Borrowed, like `name`.
    path: ?[]const u8,
    /// The file changed (or went away) on disk while the buffer had unsaved changes: a save would overwrite it.
    conflict: bool,
    /// The buffer's text version (`Runtime.versionOf`): it changes whenever the text does, and a peer that read the text at one version knows by it whether what it
    /// holds is still what the buffer holds.
    version: u64,
    /// The size of the text in bytes.
    bytes: usize,
};

/// What a file looked like when it was last read or written. A change in either means it changed on disk.
pub const Disk = struct { mtime_ns: i96, size: u64 };

/// What a host needs to know about one shown view: which pane's `ViewId` shows which buffer, and which has the focus.
pub const ViewInfo = struct { id: core.ViewId, buffer: core.BufferId, focused: bool };

pub const Workspace = struct {
    gpa: std.mem.Allocator,
    entries: std.ArrayList(Entry) = .empty,
    /// Every view of every document, in the order they were made; the hidden ones keep a document's state while no pane shows it
    /// (`docs/design-views.md`, "Step 2").
    views_list: std.ArrayList(ViewEntry) = .empty,
    /// The view that has the focus: the document it shows is the current one.
    focused: core.ViewId = core.first_view,
    next_view: u32 = 0,
    /// Index of the current buffer in `entries`.
    cur: usize = 0,
    next_id: u32 = 1,
    clock: u64 = 0,

    const ViewEntry = struct { id: core.ViewId, doc: core.BufferId, hidden: bool, last_used: u64 };

    const Entry = struct {
        id: core.BufferId,
        name: []u8,
        ed: *core.Buffer,
        last_used: u64,
        /// The file this buffer is for, once it has one (set by a `Runtime`; this type does no I/O).
        path: ?[]u8 = null,
        /// What the file looked like when it was read or written; null for a file that does not exist yet.
        disk: ?Disk = null,
        conflict: bool = false,
        /// The line endings of the buffer's text as the file has them (`eol.zig`): a save writes them back this way.
        eol: Eol = .lf,
        /// Whether the file's bytes were valid UTF-8 when it was last read or written; only for showing (the bytes are kept either way).
        utf8: bool = true,
    };

    /// A workspace with one buffer, holding `contents`.
    pub fn init(gpa: std.mem.Allocator, name: []const u8, contents: []const u8) !Workspace {
        var ws: Workspace = .{ .gpa = gpa };
        errdefer ws.deinit();
        _ = try ws.open(name, contents);
        return ws;
    }

    pub fn deinit(ws: *Workspace) void {
        for (ws.entries.items) |e| ws.free(e);
        ws.entries.deinit(ws.gpa);
        ws.views_list.deinit(ws.gpa);
    }

    fn free(ws: *Workspace, e: Entry) void {
        e.ed.deinit();
        ws.gpa.destroy(e.ed);
        ws.gpa.free(e.name);
        if (e.path) |p| ws.gpa.free(p);
    }

    /// Builds a buffer without adding it, so that whatever fails does so before anything changes. The buffer is given the
    /// focused view: a document always has a view, and a new one starts on the pane that will show it.
    fn make(ws: *Workspace, name: []const u8, contents: []const u8) !Entry {
        const ed = try ws.gpa.create(core.Buffer);
        errdefer ws.gpa.destroy(ed);
        ed.* = try core.Buffer.init(ws.gpa);
        errdefer ed.deinit();
        try ed.load(contents);
        const owned = try ws.gpa.dupe(u8, name);
        errdefer ws.gpa.free(owned);
        const id: core.BufferId = @fromBackingInt(@intCast(ws.next_id));
        ed.id = id;
        ed.active_view = ws.focused;
        return .{ .id = id, .name = owned, .ed = ed, .last_used = 0 };
    }

    /// Opens a new buffer holding `contents` (the host read them), makes it the current one, and returns its id. The
    /// focused view is retargeted to it (a pane keeps its `ViewId`); the document it leaves keeps a hidden view if that was
    /// its last one.
    pub fn open(ws: *Workspace, name: []const u8, contents: []const u8) !core.BufferId {
        try ws.entries.ensureUnusedCapacity(ws.gpa, 1);
        try ws.views_list.ensureUnusedCapacity(ws.gpa, 1);
        var e = try ws.make(name, contents);
        errdefer ws.free(e);
        const pane = ws.focused;

        if (ws.entries.items.len == 0) {
            // the first document is the one the focused view shows
            ws.next_id += 1;
            ws.clock += 1;
            e.last_used = ws.clock;
            ws.entries.appendAssumeCapacity(e);
            ws.cur = 0;
            ws.views_list.appendAssumeCapacity(.{ .id = pane, .doc = e.id, .hidden = false, .last_used = ws.clock });
            ws.focused = pane;
            ws.next_view = @max(ws.next_view, @backingInt(pane) + 1);
            return e.id;
        }

        const old = ws.entries.items[ws.cur];
        const old_last = ws.docViewCount(old.id) == 1;
        const pane_idx = ws.viewIndex(pane) orelse return error.OutOfMemory; // the focus is always a view
        var hidden: ?core.ViewId = null;
        if (old_last) {
            // the old document keeps the view's state, without a pane
            const h = ws.freshViewId();
            if (!old.ed.renameView(pane, h)) unreachable;
            hidden = h;
        } else {
            if (old.ed.activeView() == pane) {
                const repl = ws.otherViewOf(old.id, pane) orelse unreachable;
                try old.ed.activateView(repl);
            }
            _ = old.ed.dropView(pane);
        }

        // from here nothing can fail: the new buffer takes the focused view and the old document lets it go
        ws.next_id += 1;
        ws.clock += 1;
        e.last_used = ws.clock;
        ws.entries.appendAssumeCapacity(e);
        const was = ws.views_list.items[pane_idx].last_used;
        if (hidden) |h| {
            ws.views_list.items[pane_idx] = .{ .id = h, .doc = old.id, .hidden = true, .last_used = was };
            ws.views_list.appendAssumeCapacity(.{ .id = pane, .doc = e.id, .hidden = false, .last_used = ws.clock });
        } else {
            ws.views_list.items[pane_idx] = .{ .id = pane, .doc = e.id, .hidden = false, .last_used = ws.clock };
        }
        ws.cur = ws.entries.items.len - 1;
        ws.focused = pane;
        return e.id;
    }

    // ---- reading ----

    /// The current buffer, to run commands on and take a snapshot of. A command can change which one it is: fetch it again
    /// after running one.
    pub fn current(ws: *const Workspace) *core.Buffer {
        return ws.entries.items[ws.cur].ed;
    }

    pub fn currentId(ws: *const Workspace) core.BufferId {
        return ws.entries.items[ws.cur].id;
    }

    pub fn currentName(ws: *const Workspace) []const u8 {
        return ws.entries.items[ws.cur].name;
    }

    /// Where the current buffer is in the list `buffers` returns (tab order), 0-based.
    pub fn currentIndex(ws: *const Workspace) usize {
        return ws.cur;
    }

    /// The id and the file of the `i`th buffer in tab order, for a service that goes over all of them.
    pub fn idAt(ws: *const Workspace, i: usize) core.BufferId {
        return ws.entries.items[i].id;
    }

    pub fn pathAtIndex(ws: *const Workspace, i: usize) ?[]const u8 {
        return ws.entries.items[i].path;
    }

    pub fn count(ws: *const Workspace) usize {
        return ws.entries.items.len;
    }

    /// The buffers in tab order (the order they were opened in). The caller frees the slice; the names in it are
    /// borrowed from the workspace.
    pub fn buffers(ws: *const Workspace, gpa: std.mem.Allocator) ![]Info {
        const out = try gpa.alloc(Info, ws.entries.items.len);
        for (ws.entries.items, out, 0..) |e, *info, i| info.* = .{
            .id = e.id,
            .name = e.name,
            .dirty = e.ed.isDirty(),
            .lines = e.ed.text().lineCount(),
            .last_used = e.last_used,
            .current = i == ws.cur,
            .path = e.path,
            .conflict = e.conflict,
            .version = e.ed.textVersion(),
            .bytes = e.ed.text().len(),
        };
        return out;
    }

    // ---- files: data only, set by the runtime ----

    fn entryOf(ws: *const Workspace, id: core.BufferId) ?*Entry {
        for (ws.entries.items) |*e| if (e.id == id) return e;
        return null;
    }

    /// The buffer whose file is `path` (absolute), if one is open.
    pub fn findByPath(ws: *const Workspace, path: []const u8) ?core.BufferId {
        for (ws.entries.items) |e| {
            if (e.path) |p| if (std.mem.eql(u8, p, path)) return e.id;
        }
        return null;
    }

    pub fn bufferOf(ws: *const Workspace, id: core.BufferId) ?*core.Buffer {
        return if (ws.entryOf(id)) |e| e.ed else null;
    }

    pub fn pathOf(ws: *const Workspace, id: core.BufferId) ?[]const u8 {
        return if (ws.entryOf(id)) |e| e.path else null;
    }

    /// The name of the buffer `id`, for a view that shows a buffer which is not the current one (`currentName` covers that); null for an
    /// unknown id.
    pub fn nameOf(ws: *const Workspace, id: core.BufferId) ?[]const u8 {
        return if (ws.entryOf(id)) |e| e.name else null;
    }

    pub fn diskOf(ws: *const Workspace, id: core.BufferId) ?Disk {
        return if (ws.entryOf(id)) |e| e.disk else null;
    }

    pub fn conflictOf(ws: *const Workspace, id: core.BufferId) bool {
        return if (ws.entryOf(id)) |e| e.conflict else false;
    }

    pub fn eolOf(ws: *const Workspace, id: core.BufferId) Eol {
        return if (ws.entryOf(id)) |e| e.eol else .lf;
    }

    /// Gives a buffer its file and name. On failure nothing has changed.
    pub fn setFile(ws: *Workspace, id: core.BufferId, path: []const u8, name: []const u8, disk: ?Disk) !void {
        const e = ws.entryOf(id) orelse return;
        const new_path = try ws.gpa.dupe(u8, path);
        errdefer ws.gpa.free(new_path);
        const new_name = try ws.gpa.dupe(u8, name);
        if (e.path) |old| ws.gpa.free(old);
        ws.gpa.free(e.name);
        e.path = new_path;
        e.name = new_name;
        e.disk = disk;
        e.conflict = false;
    }

    pub fn setName(ws: *Workspace, id: core.BufferId, name: []const u8) !void {
        const e = ws.entryOf(id) orelse return;
        const new_name = try ws.gpa.dupe(u8, name);
        ws.gpa.free(e.name);
        e.name = new_name;
    }

    pub fn setDisk(ws: *Workspace, id: core.BufferId, disk: ?Disk) void {
        if (ws.entryOf(id)) |e| e.disk = disk;
    }

    pub fn setEol(ws: *Workspace, id: core.BufferId, value: Eol) void {
        if (ws.entryOf(id)) |e| e.eol = value;
    }

    pub fn utf8Of(ws: *const Workspace, id: core.BufferId) bool {
        return if (ws.entryOf(id)) |e| e.utf8 else true;
    }

    pub fn setUtf8(ws: *Workspace, id: core.BufferId, value: bool) void {
        if (ws.entryOf(id)) |e| e.utf8 = value;
    }

    pub fn setConflict(ws: *Workspace, id: core.BufferId, conflict: bool) void {
        if (ws.entryOf(id)) |e| e.conflict = conflict;
    }

    /// Whether the current buffer is the untouched, unnamed one a fresh workspace starts with (a host replaces it when
    /// the first real file is opened).
    pub fn isPristineScratch(ws: *const Workspace) bool {
        if (ws.entries.items.len != 1) return false;
        const e = ws.entries.items[0];
        return e.path == null and !e.ed.isDirty() and e.ed.text().len() == 0;
    }

    /// Where the buffer `id` is in the list `buffers` returns (tab order), 0-based; null for an unknown id.
    pub fn indexOf(ws: *const Workspace, id: core.BufferId) ?usize {
        for (ws.entries.items, 0..) |e, i| if (e.id == id) return i;
        return null;
    }

    // ---- views ----

    /// The view that has the focus.
    pub fn focusedView(ws: *const Workspace) core.ViewId {
        return ws.focused;
    }

    /// How many views are shown (the hidden ones are not counted).
    pub fn viewCount(ws: *const Workspace) usize {
        var n: usize = 0;
        for (ws.views_list.items) |v| if (!v.hidden) {
            n += 1;
        };
        return n;
    }

    /// The shown views, in the order they were made.
    pub fn views(ws: *const Workspace, gpa: std.mem.Allocator) ![]ViewInfo {
        const out = try gpa.alloc(ViewInfo, ws.viewCount());
        var n: usize = 0;
        for (ws.views_list.items) |v| {
            if (v.hidden) continue;
            out[n] = .{ .id = v.id, .buffer = v.doc, .focused = v.id == ws.focused };
            n += 1;
        }
        return out;
    }

    /// The buffer a shown view shows; null for an unknown or a hidden view.
    pub fn viewBuffer(ws: *const Workspace, id: core.ViewId) ?core.BufferId {
        for (ws.views_list.items) |v| {
            if (v.id != id or v.hidden) continue;
            return v.doc;
        }
        return null;
    }

    fn viewIndex(ws: *const Workspace, id: core.ViewId) ?usize {
        for (ws.views_list.items, 0..) |v, i| if (v.id == id) return i;
        return null;
    }

    /// How many views `doc` has, shown and hidden.
    fn docViewCount(ws: *const Workspace, doc: core.BufferId) usize {
        var n: usize = 0;
        for (ws.views_list.items) |v| if (v.doc == doc) {
            n += 1;
        };
        return n;
    }

    /// A view id no view has ever had.
    fn freshViewId(ws: *Workspace) core.ViewId {
        const id: core.ViewId = @fromBackingInt(@intCast(ws.next_view));
        ws.next_view += 1;
        return id;
    }

    /// The hidden view of `doc` that had the focus most recently: the one a pane that comes back to the document adopts.
    fn hiddenOf(ws: *const Workspace, doc: core.BufferId) ?usize {
        var best: ?usize = null;
        for (ws.views_list.items, 0..) |v, i| {
            if (v.doc != doc or !v.hidden) continue;
            if (best == null or v.last_used > ws.views_list.items[best.?].last_used) best = i;
        }
        return best;
    }

    /// The most recently focused view of `doc` other than `except`.
    fn otherViewOf(ws: *const Workspace, doc: core.BufferId, except: core.ViewId) ?core.ViewId {
        var best: ?usize = null;
        for (ws.views_list.items, 0..) |v, i| {
            if (v.doc != doc or v.id == except) continue;
            if (best == null or v.last_used > ws.views_list.items[best.?].last_used) best = i;
        }
        return if (best) |i| ws.views_list.items[i].id else null;
    }

    /// The shown view other than `except` that had the focus most recently.
    fn shownBefore(ws: *const Workspace, except: core.ViewId) ?usize {
        var best: ?usize = null;
        for (ws.views_list.items, 0..) |v, i| {
            if (v.hidden or v.id == except) continue;
            if (best == null or v.last_used > ws.views_list.items[best.?].last_used) best = i;
        }
        return best;
    }

    /// Gives a shown view the focus: its document becomes the current one and the view the document's active one.
    fn focusEntry(ws: *Workspace, idx: usize) !void {
        if (idx >= ws.views_list.items.len) return;
        const v = ws.views_list.items[idx];
        if (v.hidden) return;
        const doc_idx = ws.indexOf(v.doc) orelse return;
        const ed = ws.entries.items[doc_idx].ed;
        if (ed.activeView() != v.id) try ed.activateView(v.id);
        ws.cur = doc_idx;
        ws.focused = v.id;
        ws.clock += 1;
        ws.views_list.items[idx].last_used = ws.clock;
        ws.entries.items[doc_idx].last_used = ws.clock;
    }

    // ---- doing ----

    /// Runs a command: the buffer and view commands here, and everything else on the current buffer. It fails only when
    /// memory runs out, and then nothing has changed.
    pub fn run(ws: *Workspace, cmd: core.Command) error{OutOfMemory}!void {
        switch (cmd) {
            .buffer => |b| switch (b) {
                .new => _ = try ws.open("untitled", ""),
                .close => try ws.closeCurrent(),
                .next => try ws.step(1),
                .previous => try ws.step(-1),
                .switch_to => |id| if (ws.indexOf(id)) |i| try ws.retargetTo(i),
                .close_id => |id| try ws.closeById(id),
            },
            .view => |v| switch (v) {
                .split => try ws.splitView(),
                .close => try ws.closeView(),
                .next => try ws.stepView(1),
                .previous => try ws.stepView(-1),
                .focus => |id| if (ws.viewIndex(id)) |i| try ws.focusEntry(i),
            },
            else => try ws.current().run(cmd),
        }
    }

    /// Whether `cmd` would do something right now.
    pub fn available(ws: *const Workspace, cmd: core.Command) bool {
        switch (cmd) {
            .buffer => |b| return switch (b) {
                .new, .close => true,
                .next, .previous => ws.entries.items.len > 1,
                .switch_to => |id| if (ws.indexOf(id)) |i| i != ws.cur else false,
                .close_id => |id| ws.indexOf(id) != null,
            },
            .view => |v| return switch (v) {
                .split => true,
                .close, .next, .previous => ws.viewCount() > 1,
                .focus => |id| if (ws.viewIndex(id)) |i| !ws.views_list.items[i].hidden and id != ws.focused else false,
            },
            else => return ws.entries.items[ws.cur].ed.available(cmd),
        }
    }

    /// Gives the focused view `target_index`'s document: the view keeps its id (rule 2); the document it leaves keeps a
    /// hidden view when that was its last one.
    fn retargetTo(ws: *Workspace, target_index: usize) !void {
        if (target_index == ws.cur or target_index >= ws.entries.items.len) return;
        try ws.views_list.ensureUnusedCapacity(ws.gpa, 1);
        const pane = ws.focused;
        const pane_idx = ws.viewIndex(pane) orelse return;
        const old_doc = ws.entries.items[ws.cur].id;
        const target_doc = ws.entries.items[target_index].id;
        const old_ed = ws.entries.items[ws.cur].ed;
        const target_ed = ws.entries.items[target_index].ed;
        const old_last = ws.docViewCount(old_doc) == 1;
        const hidx = ws.hiddenOf(target_doc);

        // the document it goes to gives it its hidden view, or a copy of its active one
        if (hidx) |h| {
            const hid = ws.views_list.items[h].id;
            if (!target_ed.renameView(hid, pane)) return;
        } else {
            try target_ed.addView(pane);
        }
        try target_ed.activateView(pane);

        // the document it leaves loses the view
        var hidden: ?core.ViewId = null;
        if (old_last) {
            const h = ws.freshViewId();
            if (!old_ed.renameView(pane, h)) unreachable;
            hidden = h;
        } else {
            if (old_ed.activeView() == pane) {
                const repl = ws.otherViewOf(old_doc, pane) orelse unreachable;
                try old_ed.activateView(repl);
            }
            _ = old_ed.dropView(pane);
        }

        // the workspace's records
        if (hidx) |h| {
            if (hidden) |hnew| {
                const was = ws.views_list.items[pane_idx].last_used;
                ws.views_list.items[pane_idx] = .{ .id = hnew, .doc = old_doc, .hidden = true, .last_used = was };
                ws.views_list.items[h] = .{ .id = pane, .doc = target_doc, .hidden = false, .last_used = 0 };
            } else {
                ws.views_list.items[h] = .{ .id = pane, .doc = target_doc, .hidden = false, .last_used = 0 };
                _ = ws.views_list.orderedRemove(pane_idx);
            }
        } else if (hidden) |hnew| {
            const was = ws.views_list.items[pane_idx].last_used;
            ws.views_list.items[pane_idx] = .{ .id = hnew, .doc = old_doc, .hidden = true, .last_used = was };
            ws.views_list.appendAssumeCapacity(.{ .id = pane, .doc = target_doc, .hidden = false, .last_used = 0 });
        } else {
            ws.views_list.items[pane_idx] = .{ .id = pane, .doc = target_doc, .hidden = false, .last_used = 0 };
        }

        ws.cur = target_index;
        ws.focused = pane;
        ws.clock += 1;
        ws.entries.items[target_index].last_used = ws.clock;
        if (ws.viewIndex(pane)) |i| ws.views_list.items[i].last_used = ws.clock;
    }

    /// `view.split`: a copy of the focused view, of the same document, shown and focused.
    fn splitView(ws: *Workspace) !void {
        try ws.views_list.ensureUnusedCapacity(ws.gpa, 1);
        const doc = ws.currentId();
        const ed = ws.current();
        const id = ws.freshViewId();
        try ed.addView(id);
        errdefer _ = ed.dropView(id);
        try ed.activateView(id);
        ws.views_list.appendAssumeCapacity(.{ .id = id, .doc = doc, .hidden = false, .last_used = 0 });
        ws.focused = id;
        ws.clock += 1;
        ws.entries.items[ws.cur].last_used = ws.clock;
        ws.views_list.items[ws.views_list.items.len - 1].last_used = ws.clock;
    }

    /// `view.close`: the focused view goes; the focus moves to the shown view that had it before. A document whose last
    /// view goes keeps it, hidden, with a fresh id.
    fn closeView(ws: *Workspace) !void {
        if (ws.viewCount() < 2) return;
        const pane = ws.focused;
        const pane_idx = ws.viewIndex(pane) orelse return;
        const before = ws.shownBefore(pane) orelse return;
        const next_id = ws.views_list.items[before].id;
        const doc = ws.views_list.items[pane_idx].doc;
        const entry = ws.entryOf(doc) orelse return;
        if (ws.docViewCount(doc) == 1) {
            const h = ws.freshViewId();
            if (!entry.ed.renameView(pane, h)) return;
            const was = ws.views_list.items[pane_idx].last_used;
            ws.views_list.items[pane_idx] = .{ .id = h, .doc = doc, .hidden = true, .last_used = was };
        } else {
            if (entry.ed.activeView() == pane) {
                const repl = ws.otherViewOf(doc, pane) orelse unreachable;
                try entry.ed.activateView(repl);
            }
            _ = entry.ed.dropView(pane);
            _ = ws.views_list.orderedRemove(pane_idx);
        }
        if (ws.viewIndex(next_id)) |i| try ws.focusEntry(i);
    }

    /// `view.next`/`view.previous`: round the shown views in the order they were made.
    fn stepView(ws: *Workspace, delta: isize) !void {
        if (ws.viewCount() < 2) return;
        const n: isize = @intCast(ws.views_list.items.len);
        var i: isize = @intCast(ws.viewIndex(ws.focused) orelse return);
        while (true) {
            i = @mod(i + delta, n);
            const idx: usize = @intCast(i);
            if (ws.views_list.items[idx].hidden) continue;
            try ws.focusEntry(idx);
            return;
        }
    }

    fn step(ws: *Workspace, delta: isize) !void {
        const n: isize = @intCast(ws.entries.items.len);
        const next = @mod(@as(isize, @intCast(ws.cur)) + delta, n);
        try ws.retargetTo(@intCast(next));
    }

    /// `buffer.close_id`: the document with this id goes, current or not (see `BufferCommand.close_id`). The views that showed it are retargeted as `closeCurrent` does; the
    /// document the focus is in stays the focused one unless it is the one closed.
    fn closeById(ws: *Workspace, id: core.BufferId) !void {
        const closed_idx = ws.indexOf(id) orelse return;
        try ws.closeDocument(closed_idx);
    }

    /// `buffer.close`: the focused view's document goes. Its other views (the panes that show it) are retargeted to the
    /// most recently used remaining document; the last document is replaced by an empty one, its views staying.
    fn closeCurrent(ws: *Workspace) !void {
        try ws.closeDocument(ws.cur);
    }

    /// Closes the document at `closed_idx` (see `closeCurrent` and `closeById`): when it is not the current one, its views go to the current document,
    /// whose focus does not move; when it is, to the most recently used of the rest.
    fn closeDocument(ws: *Workspace, closed_idx: usize) !void {
        if (ws.entries.items.len == 1) return ws.replaceCurrent();

        const closed_doc = ws.entries.items[closed_idx].id;
        var target_index = ws.cur;
        if (closed_idx == ws.cur) {
            var best: ?usize = null;
            for (ws.entries.items, 0..) |e, i| {
                if (i == closed_idx) continue;
                if (best == null or e.last_used > ws.entries.items[best.?].last_used) best = i;
            }
            target_index = best.?;
        }

        // every view the closed document had is retargeted, the hidden ones staying hidden
        while (true) {
            var moving: ?core.ViewId = null;
            for (ws.views_list.items) |v| {
                if (v.doc == closed_doc) {
                    moving = v.id;
                    break;
                }
            }
            try ws.retargetView(moving orelse break, target_index);
        }

        ws.free(ws.entries.orderedRemove(closed_idx));
        if (ws.viewIndex(ws.focused)) |i| try ws.focusEntry(i);
    }

    /// Moves one view (shown or hidden) to `target_index`'s document: its hidden view when it has one, else a copy of its
    /// active view. The workspace's records follow; the source buffer still holds the view (it is the one being closed).
    fn retargetView(ws: *Workspace, id: core.ViewId, target_index: usize) !void {
        const src_idx = ws.viewIndex(id) orelse return;
        const src = ws.views_list.items[src_idx];
        const target_doc = ws.entries.items[target_index].id;
        const target_ed = ws.entries.items[target_index].ed;
        const hidx = ws.hiddenOf(target_doc);
        if (hidx) |h| {
            const hid = ws.views_list.items[h].id;
            if (!target_ed.renameView(hid, id)) try target_ed.addView(id);
        } else {
            try target_ed.addView(id);
        }
        ws.views_list.items[src_idx] = .{ .id = id, .doc = target_doc, .hidden = src.hidden, .last_used = src.last_used };
        if (hidx) |h| _ = ws.views_list.orderedRemove(h);
    }

    /// With one document left: it becomes an empty one, keeping the views (their ids and which are shown).
    fn replaceCurrent(ws: *Workspace) !void {
        const old = ws.entries.items[0];
        var fresh = try ws.make("untitled", "");
        errdefer ws.free(fresh);
        for (ws.views_list.items) |v| {
            if (v.doc != old.id or v.id == ws.focused) continue;
            try fresh.ed.addView(v.id);
        }
        ws.next_id += 1;
        ws.clock += 1;
        fresh.last_used = ws.clock;
        ws.free(old);
        ws.entries.items[0] = fresh;
        for (ws.views_list.items) |*v| {
            if (v.doc == old.id) v.doc = fresh.id;
        }
        ws.cur = 0;
        if (ws.viewIndex(ws.focused)) |i| ws.views_list.items[i].last_used = ws.clock;
    }
};

fn expectCurrent(ws: *Workspace, name: []const u8) !void {
    try std.testing.expectEqualStrings(name, ws.currentName());
}

test "it starts with one buffer, and opening another makes it the current one" {
    var ws = try Workspace.init(std.testing.allocator, "one.zig", "alpha");
    defer ws.deinit();
    try std.testing.expectEqual(@as(usize, 1), ws.count());
    try expectCurrent(&ws, "one.zig");

    const second = try ws.open("two.zig", "beta");
    try std.testing.expectEqual(@as(usize, 2), ws.count());
    try expectCurrent(&ws, "two.zig");
    try std.testing.expectEqual(second, ws.currentId());
    try core.expectText(ws.current().text(), "beta");
}

test "the list is in tab order, with what a picker needs" {
    var ws = try Workspace.init(std.testing.allocator, "one", "a\nb\nc");
    defer ws.deinit();
    _ = try ws.open("two", "x");
    try ws.run(.{ .insert = "!" }); // modifies the current one (two)

    const list = try ws.buffers(std.testing.allocator);
    defer std.testing.allocator.free(list);
    try std.testing.expectEqual(@as(usize, 2), list.len);
    try std.testing.expectEqualStrings("one", list[0].name);
    try std.testing.expectEqual(@as(usize, 3), list[0].lines);
    try std.testing.expect(!list[0].dirty and !list[0].current);
    try std.testing.expectEqualStrings("two", list[1].name);
    try std.testing.expect(list[1].dirty and list[1].current);
    try std.testing.expect(list[1].last_used > list[0].last_used);

    ws.current().markSaved();
    const again = try ws.buffers(std.testing.allocator);
    defer std.testing.allocator.free(again);
    try std.testing.expect(!again[1].dirty);
}

test "next and previous cycle through the buffers, and need more than one" {
    var ws = try Workspace.init(std.testing.allocator, "a", "");
    defer ws.deinit();
    const next: core.Command = .{ .buffer = .next };
    try std.testing.expect(!ws.available(next));

    _ = try ws.open("b", "");
    _ = try ws.open("c", "");
    try std.testing.expect(ws.available(next));
    try expectCurrent(&ws, "c");
    try ws.run(next);
    try expectCurrent(&ws, "a"); // around
    try ws.run(.{ .buffer = .previous });
    try expectCurrent(&ws, "c");
    try ws.run(.{ .buffer = .previous });
    try expectCurrent(&ws, "b");
}

test "switching by id, and an id that is not there does nothing" {
    var ws = try Workspace.init(std.testing.allocator, "a", "");
    defer ws.deinit();
    const first = ws.currentId();
    const second = try ws.open("b", "");

    try std.testing.expect(ws.available(.{ .buffer = .{ .switch_to = first } }));
    try std.testing.expect(!ws.available(.{ .buffer = .{ .switch_to = second } })); // already current
    try ws.run(.{ .buffer = .{ .switch_to = first } });
    try expectCurrent(&ws, "a");

    const gone: core.BufferId = @fromBackingInt(@intCast(999));
    try std.testing.expect(!ws.available(.{ .buffer = .{ .switch_to = gone } }));
    try ws.run(.{ .buffer = .{ .switch_to = gone } });
    try expectCurrent(&ws, "a");
}

test "each buffer keeps its own text, carets and undo history" {
    var ws = try Workspace.init(std.testing.allocator, "a", "one");
    defer ws.deinit();
    try ws.run(.{ .insert = "A" });
    _ = try ws.open("b", "two");
    try ws.run(.{ .insert = "B" });
    try core.expectText(ws.current().text(), "Btwo");

    try ws.run(.{ .buffer = .previous });
    try core.expectText(ws.current().text(), "Aone");
    try ws.run(.undo); // undoes the edit made in this buffer, not the one made in the other
    try core.expectText(ws.current().text(), "one");

    try ws.run(.{ .buffer = .next });
    try core.expectText(ws.current().text(), "Btwo");
}

test "a new buffer is empty, and ids are never reused" {
    var ws = try Workspace.init(std.testing.allocator, "a", "text");
    defer ws.deinit();
    const a = ws.currentId();
    try ws.run(.{ .buffer = .new });
    try std.testing.expectEqual(@as(usize, 2), ws.count());
    try expectCurrent(&ws, "untitled");
    try core.expectText(ws.current().text(), "");
    const b = ws.currentId();

    try ws.run(.{ .buffer = .close });
    try std.testing.expectEqual(@as(usize, 1), ws.count());
    try std.testing.expectEqual(a, ws.currentId());
    try ws.run(.{ .buffer = .new });
    try std.testing.expect(ws.currentId() != a and ws.currentId() != b); // not the closed one's id again
}

test "closing goes back to the most recently used, and the last buffer is replaced by an empty one" {
    var ws = try Workspace.init(std.testing.allocator, "a", "");
    defer ws.deinit();
    _ = try ws.open("b", "");
    _ = try ws.open("c", "");
    try ws.run(.{ .buffer = .next }); // a
    try ws.run(.{ .buffer = .previous }); // c
    try ws.run(.{ .buffer = .previous }); // b
    try ws.run(.{ .buffer = .{ .switch_to = ws.entries.items[2].id } }); // c again; b was used just before
    try ws.run(.{ .buffer = .close });
    try expectCurrent(&ws, "b"); // the most recently used of a and b

    try ws.run(.{ .buffer = .close });
    try ws.run(.{ .buffer = .close }); // the last one
    try std.testing.expectEqual(@as(usize, 1), ws.count());
    try expectCurrent(&ws, "untitled");
    try std.testing.expect(!ws.current().isDirty());
}

test "commands that are not about buffers go to the current one, and are available as it says" {
    var ws = try Workspace.init(std.testing.allocator, "a", "abc");
    defer ws.deinit();
    try std.testing.expect(!ws.available(.{ .change_case = .upper })); // nothing selected
    try ws.run(.select_all);
    try std.testing.expect(ws.available(.{ .change_case = .upper }));
    _ = try ws.open("b", "xyz");
    try std.testing.expect(!ws.available(.{ .change_case = .upper })); // the other buffer has no selection
}

test "a snapshot of one buffer is not reused for another with the same version" {
    var ws = try Workspace.init(std.testing.allocator, "a", "first");
    defer ws.deinit();
    _ = try ws.open("b", "second"); // the same number of commands run on each: their versions can be equal
    var snap = core.Snapshot.init(std.testing.allocator);
    defer snap.deinit();

    _ = try snap.update(ws.current(), 3, 0);
    try std.testing.expectEqualStrings("second", snap.rows()[0].text);
    try ws.run(.{ .buffer = .previous });
    try std.testing.expect(try snap.update(ws.current(), 3, 0)); // rebuilt: it is another buffer
    try std.testing.expectEqualStrings("first", snap.rows()[0].text);
}

fn buffersScenario(gpa: std.mem.Allocator) !void {
    var ws = try Workspace.init(gpa, "a", "one\ntwo");
    defer ws.deinit();
    _ = try ws.open("b", "three");
    try ws.run(.{ .buffer = .new });
    try ws.run(.{ .insert = "x" });
    try ws.run(.{ .buffer = .next });
    const list = try ws.buffers(gpa);
    defer gpa.free(list);
    try ws.run(.{ .buffer = .{ .switch_to = list[1].id } });
    try ws.run(.{ .buffer = .close });
    try ws.run(.{ .buffer = .close });
    try ws.run(.{ .buffer = .close });
}

test "running out of memory while managing buffers leaks nothing" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, buffersScenario, .{});
}
