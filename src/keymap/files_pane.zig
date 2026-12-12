//! The files tree's model, shared by both hosts: the project's folders and files as one list of rows, a cursor that follows a path (so it stays where it was when the
//! disk changes under it), the folders that are open, and what a key does to it. It reads one directory at a time from the runtime (`Runtime.treeList`), marks what git says
//! changed (`Runtime.changedFiles`: modified, added, deleted, renamed, untracked, conflicted, and a dot on every folder that holds one), and builds again when the runtime's
//! counters say the disk or the status moved (`Runtime.treeEpoch`, `Runtime.changedVersion`). A file git deleted is shown where it was, struck as deleted. The host draws
//! `view`; it owns no colours here, only `Tone`s. The tests in `files_pane_test.zig` are the specification.
const std = @import("std");
const editor = @import("editor");

pub const Key = enum { up, down, page_up, page_down, home, end, left, right, enter, toggle_ignored, collapse_all, reveal, toggle_follow, new_file, new_folder, rename, delete };

/// What the host does after a key.
pub const Effect = union(enum) {
    none,
    /// Open this file (relative to the root; valid until the pane is used again) and give the panes the focus.
    open: []const u8,
    /// Show the file of the current buffer: the host knows its path (`reveal`).
    reveal,
    /// Ask the person for a name or a confirmation, then change the disk (`Ask`).
    ask: Ask,
};

/// A change to the disk the tree asks for. `path` is the folder a new file or folder goes in ("" for the root; valid until the pane is used again), or the file or folder
/// to rename or delete.
pub const Ask = struct {
    what: enum { new_file, new_folder, rename, delete },
    path: []const u8,
};

pub const Tone = enum { normal, folder, dim, modified, added, deleted, conflicted };

pub const Line = struct {
    /// Indent, the folder's glyph and the name (made in the frame's memory).
    text: []const u8,
    /// What git says: one letter (`M`, `A`, `D`, `R`, `?`, `!`), or a dot on a folder that holds changes; empty for nothing. Static text.
    mark: []const u8,
    tone: Tone,
    mark_tone: Tone,
    cursor: bool,
};

pub const View = struct {
    /// At most `rows` lines from the scroll position, the cursor's among them.
    lines: []const Line,
    /// Shown when there are no lines: "empty". Never empty when `lines` is.
    note: []const u8,
};

pub const Row = struct {
    depth: u16,
    name: []const u8,
    /// Relative to the root, `/` between names.
    path: []const u8,
    folder: bool,
    expanded: bool,
    ignored: bool,
    /// Git deleted it: it is not on disk, and is shown where it was.
    ghost: bool,
    status: ?editor.ChangeStatus,
    /// A folder with a changed file somewhere below it.
    holds_changes: bool,
};

/// Folders below this depth are not opened (a loop of links, or a tree nobody reads): the row is a plain one.
pub const max_depth: u16 = 32;

/// The most rows built: a tree this long is not browsed by scrolling.
pub const max_rows: usize = 50_000;

/// More changed files than this and the ghosts of deleted ones are not looked for (a checkout in trouble, not a tree to read).
const max_ghost_scan: usize = 5000;

pub const Pane = struct {
    /// The rows, in the arena they were built in; replaced whole at each build.
    arena: ?std.heap.ArenaAllocator = null,
    rows: []const Row = &.{},
    /// The folders that are open, by path (owned keys).
    expanded: std.StringHashMapUnmanaged(void) = .empty,
    /// The path the cursor is on (owned), kept across builds; `cursor` is where it was last found.
    cursor_path: ?[]u8 = null,
    cursor: usize = 0,
    top: usize = 0,
    /// Show what git ignores (dimmed).
    show_ignored: bool = false,
    /// The cursor goes to the file of the current buffer when it changes (the host does it; see `Ui.filesSync`).
    follow: bool = true,
    /// A build is wanted whatever the runtime's counters say; and the counters the rows were built for.
    dirty: bool = true,
    seen_epoch: u64 = 0,
    seen_changed: u64 = 0,

    pub fn deinit(p: *Pane, gpa: std.mem.Allocator) void {
        if (p.arena) |*a| a.deinit();
        var it = p.expanded.keyIterator();
        while (it.next()) |k| gpa.free(k.*);
        p.expanded.deinit(gpa);
        if (p.cursor_path) |c| gpa.free(c);
        p.* = .{};
    }

    /// Forgets the rows (the tree is hidden) and tells the runtime to stop watching; what is open and where the cursor is stay.
    pub fn hide(p: *Pane, rt: *editor.Runtime) void {
        if (p.arena) |*a| a.deinit();
        p.arena = null;
        p.rows = &.{};
        p.dirty = true;
        rt.setTreeDirs(&.{}) catch {};
    }

    /// Builds again when it must: first use, a key that changed what is shown, or the runtime's counters moved. True when the rows are new.
    pub fn sync(p: *Pane, gpa: std.mem.Allocator, rt: *editor.Runtime) !bool {
        const epoch = rt.treeEpoch();
        const changed = rt.changedVersion();
        if (!p.dirty and epoch == p.seen_epoch and changed == p.seen_changed) return false;
        try p.build(gpa, rt);
        p.seen_epoch = epoch;
        p.seen_changed = changed;
        p.dirty = false;
        return true;
    }

    const Build = struct {
        gpa: std.mem.Allocator,
        rt: *editor.Runtime,
        arena: std.mem.Allocator,
        rows: std.ArrayList(Row) = .empty,
        status: std.StringHashMapUnmanaged(editor.ChangeStatus) = .empty,
        /// Every folder that has a changed file below it, by path.
        holds: std.StringHashMapUnmanaged(void) = .empty,
        changed: []const editor.ChangedFile = &.{},
        /// The open folders that could not be read any more (they were deleted): forgotten after the build.
        gone: std.ArrayList([]const u8) = .empty,
        /// The open folders that were read, for the watcher.
        shown: std.ArrayList([]const u8) = .empty,
    };

    fn build(p: *Pane, gpa: std.mem.Allocator, rt: *editor.Runtime) !void {
        var fresh: std.heap.ArenaAllocator = .init(gpa);
        errdefer fresh.deinit();
        const arena = fresh.allocator();
        var b: Build = .{ .gpa = gpa, .rt = rt, .arena = arena };
        b.changed = try rt.changedFiles(arena);
        for (b.changed) |f| {
            try b.status.put(arena, f.path, f.status);
            var end = f.path.len;
            while (std.mem.lastIndexOfScalar(u8, f.path[0..end], '/')) |slash| {
                try b.holds.put(arena, f.path[0..slash], {});
                end = slash;
            }
        }
        try b.shown.append(arena, "");
        try p.addDir(&b, "", 0);

        // Folders that are gone are not open any more.
        for (b.gone.items) |path| {
            if (p.expanded.fetchRemove(path)) |kv| gpa.free(kv.key);
        }
        try rt.setTreeDirs(b.shown.items);

        if (p.arena) |*old| old.deinit();
        p.arena = fresh;
        p.rows = b.rows.items;
        p.placeCursor();
    }

    fn addDir(p: *Pane, b: *Build, rel: []const u8, depth: u16) !void {
        const listing = (try b.rt.treeList(b.arena, rel)) orelse {
            if (rel.len > 0) try b.gone.append(b.arena, try b.arena.dupe(u8, rel));
            return;
        };
        const Item = struct { name: []const u8, folder: bool, ignored: bool, ghost: bool };
        var items: std.ArrayList(Item) = .empty;
        for (listing) |e| try items.append(b.arena, .{ .name = e.name, .folder = e.kind == .directory, .ignored = e.ignored, .ghost = false });

        // What git deleted, where this folder would have had it: the first name below this folder of each deleted path that the listing does not have.
        if (b.changed.len <= max_ghost_scan) {
            for (b.changed) |f| {
                if (f.status != .deleted) continue;
                const rest = if (rel.len == 0) f.path else if (f.path.len > rel.len + 1 and std.mem.startsWith(u8, f.path, rel) and f.path[rel.len] == '/') f.path[rel.len + 1 ..] else continue;
                const slash = std.mem.indexOfScalar(u8, rest, '/');
                const name = if (slash) |s| rest[0..s] else rest;
                var present = false;
                for (items.items) |it| {
                    if (std.mem.eql(u8, it.name, name)) {
                        present = true;
                        break;
                    }
                }
                if (!present) try items.append(b.arena, .{ .name = name, .folder = slash != null, .ignored = false, .ghost = true });
            }
        }
        std.mem.sort(Item, items.items, {}, struct {
            fn less(_: void, x: Item, y: Item) bool {
                if (x.folder != y.folder) return x.folder;
                return std.mem.lessThan(u8, x.name, y.name);
            }
        }.less);

        for (items.items) |it| {
            if (it.ignored and !p.show_ignored) continue;
            if (b.rows.items.len >= max_rows) return;
            const path = if (rel.len == 0) it.name else try std.fmt.allocPrint(b.arena, "{s}/{s}", .{ rel, it.name });
            if (it.ghost and it.folder and p.expanded.contains(path)) try b.gone.append(b.arena, path); // deleted while open
            const open = it.folder and !it.ghost and depth < max_depth and p.expanded.contains(path);
            try b.rows.append(b.arena, .{
                .depth = depth,
                .name = it.name,
                .path = path,
                .folder = it.folder,
                .expanded = open,
                .ignored = it.ignored,
                .ghost = it.ghost,
                .status = if (it.folder) null else b.status.get(path),
                .holds_changes = it.folder and b.holds.contains(path),
            });
            if (open) {
                try b.shown.append(b.arena, path);
                try p.addDir(b, path, depth + 1);
            }
        }
    }

    /// Finds the cursor's path in the new rows; when it is gone the cursor stays at the same place in the list, and the path follows it.
    fn placeCursor(p: *Pane) void {
        if (p.rows.len == 0) {
            p.cursor = 0;
            return;
        }
        if (p.cursor_path) |path| {
            for (p.rows, 0..) |r, i| {
                if (std.mem.eql(u8, r.path, path)) {
                    p.cursor = i;
                    return;
                }
            }
        }
        p.cursor = @min(p.cursor, p.rows.len - 1);
    }

    fn remember(p: *Pane, gpa: std.mem.Allocator) !void {
        if (p.rows.len == 0) return;
        const row = p.rows[@min(p.cursor, p.rows.len - 1)];
        if (p.cursor_path) |old| {
            if (std.mem.eql(u8, old, row.path)) return;
            gpa.free(old);
            p.cursor_path = null;
        }
        p.cursor_path = try gpa.dupe(u8, row.path);
    }

    fn setOpen(p: *Pane, gpa: std.mem.Allocator, path: []const u8, on: bool) !void {
        if (on) {
            if (p.expanded.contains(path)) return;
            try p.expanded.put(gpa, try gpa.dupe(u8, path), {});
        } else if (p.expanded.fetchRemove(path)) |kv| gpa.free(kv.key);
        p.dirty = true;
    }

    /// The cursor goes to `path` (relative to the root), every folder above it opens, and the file is shown at the next `sync`. For "show the current file".
    pub fn reveal(p: *Pane, gpa: std.mem.Allocator, path: []const u8) !void {
        var end: usize = 0;
        while (std.mem.indexOfScalarPos(u8, path, end, '/')) |slash| {
            try p.setOpen(gpa, path[0..slash], true);
            end = slash + 1;
        }
        if (p.cursor_path) |old| gpa.free(old);
        p.cursor_path = try gpa.dupe(u8, path);
        p.dirty = true;
    }

    /// A key; `rows` is how many rows the host can show (the page keys move by it, and the scroll keeps the cursor in view).
    pub fn key(p: *Pane, gpa: std.mem.Allocator, k: Key, rows: usize) !Effect {
        const count = p.rows.len;
        p.clamp(rows);
        const last = count -| 1;
        switch (k) {
            .up => p.cursor -|= 1,
            .down => p.cursor = @min(p.cursor + 1, last),
            .page_up => p.cursor -|= @max(1, rows),
            .page_down => p.cursor = @min(p.cursor +| @max(1, rows), last),
            .home => p.cursor = 0,
            .end => p.cursor = last,
            .toggle_ignored => {
                p.show_ignored = !p.show_ignored;
                p.dirty = true;
            },
            .collapse_all => {
                var it = p.expanded.keyIterator();
                while (it.next()) |key_ptr| gpa.free(key_ptr.*);
                p.expanded.clearRetainingCapacity();
                p.dirty = true;
            },
            .toggle_follow => p.follow = !p.follow,
            .reveal => return .reveal,
            .new_file, .new_folder => {
                // In the folder under the cursor when it is open, else beside the row under it.
                var base: []const u8 = "";
                if (count > 0) {
                    const row = p.rows[p.cursor];
                    if (row.folder and !row.ghost) {
                        base = row.path;
                        if (!row.expanded) try p.setOpen(gpa, row.path, true);
                    } else if (std.mem.lastIndexOfScalar(u8, row.path, '/')) |slash| {
                        base = row.path[0..slash];
                    }
                }
                return .{ .ask = .{ .what = if (k == .new_file) .new_file else .new_folder, .path = base } };
            },
            .rename, .delete => {
                if (count == 0) return .none;
                const row = p.rows[p.cursor];
                if (row.ghost) return .none; // it is not on disk
                return .{ .ask = .{ .what = if (k == .rename) .rename else .delete, .path = row.path } };
            },
            .right, .left, .enter => {
                if (count == 0) return .none;
                const row = p.rows[p.cursor];
                switch (k) {
                    .right => if (row.folder and !row.ghost) {
                        if (!row.expanded) {
                            try p.setOpen(gpa, row.path, true);
                        } else if (p.cursor + 1 < count and p.rows[p.cursor + 1].depth > row.depth) {
                            p.cursor += 1; // into the folder
                        }
                    },
                    .left => if (row.folder and row.expanded) {
                        try p.setOpen(gpa, row.path, false);
                    } else if (row.depth > 0) {
                        var i = p.cursor;
                        while (i > 0) {
                            i -= 1;
                            if (p.rows[i].depth < row.depth) {
                                p.cursor = i;
                                break;
                            }
                        }
                    },
                    else => if (row.folder) {
                        if (!row.ghost) try p.setOpen(gpa, row.path, !row.expanded);
                    } else if (!row.ghost) {
                        try p.remember(gpa);
                        return .{ .open = row.path };
                    },
                }
            },
        }
        try p.remember(gpa);
        p.clamp(rows);
        return .none;
    }

    /// Whether `cp` is a letter the pane takes while it has the focus; the keys of `Key` that are letters.
    pub fn charKey(cp: u21) ?Key {
        return switch (cp) {
            'i' => .toggle_ignored,
            'c' => .collapse_all,
            'r' => .reveal,
            'f' => .toggle_follow,
            'n' => .new_file,
            'N' => .new_folder,
            'm' => .rename,
            'd' => .delete,
            else => null,
        };
    }

    /// Puts the cursor on the row `i` (a click), and remembers it.
    pub fn select(p: *Pane, gpa: std.mem.Allocator, i: usize) !void {
        if (p.rows.len == 0) return;
        p.cursor = @min(i, p.rows.len - 1);
        try p.remember(gpa);
    }

    /// Keeps the cursor on a row and the scroll so that it shows.
    fn clamp(p: *Pane, rows: usize) void {
        const count = p.rows.len;
        if (count == 0) {
            p.cursor = 0;
            p.top = 0;
            return;
        }
        p.cursor = @min(p.cursor, count - 1);
        const room = @max(1, rows);
        if (p.cursor < p.top) p.top = p.cursor;
        if (p.cursor >= p.top + room) p.top = p.cursor + 1 - room;
        p.top = @min(p.top, count -| room);
    }

    fn markOf(row: Row) []const u8 {
        if (row.ghost and row.status == null and !row.folder) return "D";
        if (row.holds_changes and row.folder) return "\u{2022}";
        const s = row.status orelse return "";
        return switch (s) {
            .modified => "M",
            .added => "A",
            .deleted => "D",
            .renamed => "R",
            .untracked => "?",
            .conflicted => "!",
        };
    }

    fn toneOf(s: editor.ChangeStatus) Tone {
        return switch (s) {
            .modified, .renamed => .modified,
            .added, .untracked => .added,
            .deleted => .deleted,
            .conflicted => .conflicted,
        };
    }

    /// The rows from the scroll position, `rows` of them at most, in `frame`'s memory.
    pub fn view(p: *Pane, frame: std.mem.Allocator, rows: usize) !View {
        p.clamp(rows);
        if (p.rows.len == 0) return .{ .lines = &.{}, .note = "empty" };
        const end = @min(p.rows.len, p.top + rows);
        const lines = try frame.alloc(Line, end - p.top);
        for (p.rows[p.top..end], lines, p.top..) |row, *line, i| {
            const glyph: []const u8 = if (!row.folder) "  " else if (row.expanded) "\u{25be} " else "\u{25b8} ";
            const indent = try frame.alloc(u8, 2 * @as(usize, row.depth));
            @memset(indent, ' ');
            var tone: Tone = if (row.folder) .folder else .normal;
            var mark_tone: Tone = .normal;
            if (row.status) |s| {
                tone = toneOf(s);
                mark_tone = tone;
            } else if (row.ghost) {
                tone = .deleted;
                mark_tone = .deleted;
            } else if (row.holds_changes) {
                mark_tone = .modified;
            }
            if (row.ignored) tone = .dim;
            line.* = .{
                .text = try std.fmt.allocPrint(frame, "{s}{s}{s}", .{ indent, glyph, row.name }),
                .mark = markOf(row),
                .tone = tone,
                .mark_tone = mark_tone,
                .cursor = i == p.cursor,
            };
        }
        return .{ .lines = lines, .note = "" };
    }
};
