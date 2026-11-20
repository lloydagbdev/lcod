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
    }

    fn free(ws: *Workspace, e: Entry) void {
        e.ed.deinit();
        ws.gpa.destroy(e.ed);
        ws.gpa.free(e.name);
        if (e.path) |p| ws.gpa.free(p);
    }

    /// Builds a buffer without adding it, so that whatever fails does so before anything changes.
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
        return .{ .id = id, .name = owned, .ed = ed, .last_used = 0 };
    }

    /// Opens a new buffer holding `contents` (the host read them), makes it the current one, and returns its id.
    pub fn open(ws: *Workspace, name: []const u8, contents: []const u8) !core.BufferId {
        try ws.entries.ensureUnusedCapacity(ws.gpa, 1);
        var e = try ws.make(name, contents);
        ws.next_id += 1;
        ws.clock += 1;
        e.last_used = ws.clock;
        ws.entries.appendAssumeCapacity(e);
        ws.cur = ws.entries.items.len - 1;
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

    fn indexOf(ws: *const Workspace, id: core.BufferId) ?usize {
        for (ws.entries.items, 0..) |e, i| if (e.id == id) return i;
        return null;
    }

    // ---- views ----

    /// The view that has the focus.
    pub fn focusedView(ws: *const Workspace) core.ViewId {
        _ = ws;
        @panic("TODO");
    }

    /// How many views are shown (the hidden ones are not counted).
    pub fn viewCount(ws: *const Workspace) usize {
        _ = ws;
        @panic("TODO");
    }

    /// The shown views, in the order they were made.
    pub fn views(ws: *const Workspace, gpa: std.mem.Allocator) ![]ViewInfo {
        _ = .{ ws, gpa };
        @panic("TODO");
    }

    /// The buffer a shown view shows; null for an unknown or a hidden view.
    pub fn viewBuffer(ws: *const Workspace, id: core.ViewId) ?core.BufferId {
        _ = .{ ws, id };
        @panic("TODO");
    }

    // ---- doing ----

    /// Runs a command: the buffer commands here, and everything else on the current buffer. It fails only when memory
    /// runs out, and then nothing has changed.
    pub fn run(ws: *Workspace, cmd: core.Command) error{OutOfMemory}!void {
        switch (cmd) {
            .buffer => |b| switch (b) {
                .new => _ = try ws.open("untitled", ""),
                .close => try ws.closeCurrent(),
                .next => ws.step(1),
                .previous => ws.step(-1),
                .switch_to => |id| if (ws.indexOf(id)) |i| ws.makeCurrent(i),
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
            },
            else => return ws.entries.items[ws.cur].ed.available(cmd),
        }
    }

    fn makeCurrent(ws: *Workspace, index: usize) void {
        ws.cur = index;
        ws.clock += 1;
        ws.entries.items[index].last_used = ws.clock;
    }

    fn step(ws: *Workspace, delta: isize) void {
        const n: isize = @intCast(ws.entries.items.len);
        const next = @mod(@as(isize, @intCast(ws.cur)) + delta, n);
        ws.makeCurrent(@intCast(next));
    }

    fn closeCurrent(ws: *Workspace) !void {
        if (ws.entries.items.len == 1) {
            // the last buffer is replaced by an empty one; it is built first, so a failure changes nothing
            var fresh = try ws.make("untitled", "");
            ws.next_id += 1;
            ws.clock += 1;
            fresh.last_used = ws.clock;
            ws.free(ws.entries.items[0]);
            ws.entries.items[0] = fresh;
            return;
        }
        ws.free(ws.entries.orderedRemove(ws.cur));
        var best: usize = 0;
        for (ws.entries.items, 0..) |e, i| {
            if (e.last_used > ws.entries.items[best].last_used) best = i;
        }
        ws.makeCurrent(best);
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
