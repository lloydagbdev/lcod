//! Questions asked before work is lost or a file is overwritten, answered with one key. Host code both interfaces share, through `Ui`.
//! While a question is up it has every key: the offered letters answer, Esc cancels, anything else is swallowed and the question stays
//! (Enter too: nothing is lost by habit). The buffer asked about is shown.
//!
//! - Closing a buffer with unsaved changes (`buffer.close`, the buffer list's `c`): `s` save (then close, if it saved), `d` discard, Esc.
//! - Closing several (all, others): each unsaved one in turn, as above; Esc stops there, what was closed stays closed.
//! - Quitting: the same for each unsaved buffer in turn; Esc keeps them all, also those already answered with `d`.
//! - Saving over a file that changed on disk: `o` overwrite, Esc.
//! - `file.reload` with unsaved changes: `d` discard and reload, Esc.
//!
//! Saving a buffer that has no file asks for a name first (the Save as prompt); what was asked for follows only if that save works.
const std = @import("std");
const editor = @import("editor");
const keymap = @import("root.zig");

const Ui = keymap.Ui;

pub const Kind = enum { close, quit, overwrite, reload };
/// What follows a save that worked.
pub const Then = enum { nothing, close, quit };

pub const Question = struct { kind: Kind, buffer: editor.BufferId, then: Then = .nothing };

/// What is known of the buffer `id` now; its name's last part, allocated from `gpa`. Null when there is no such buffer.
const State = struct { name: []u8, dirty: bool, conflict: bool, has_path: bool };

fn stateOf(gpa: std.mem.Allocator, rt: *const editor.Runtime, id: editor.BufferId) !?State {
    const infos = try rt.buffers(gpa);
    defer gpa.free(infos);
    for (infos) |info| {
        if (info.id != id) continue;
        return .{ .name = try gpa.dupe(u8, std.fs.path.basename(info.name)), .dirty = info.dirty, .conflict = info.conflict, .has_path = info.path != null };
    }
    return null;
}

const Flags = struct { dirty: bool = false, conflict: bool = false, has_path: bool = false };

fn flagsOf(gpa: std.mem.Allocator, rt: *const editor.Runtime, id: editor.BufferId) !Flags {
    const st = (try stateOf(gpa, rt, id)) orelse return .{};
    defer gpa.free(st.name);
    return .{ .dirty = st.dirty, .conflict = st.conflict, .has_path = st.has_path };
}

fn currentId(gpa: std.mem.Allocator, rt: *const editor.Runtime) !?editor.BufferId {
    const infos = try rt.buffers(gpa);
    defer gpa.free(infos);
    for (infos) |info| if (info.current) return info.id;
    return null;
}

/// Closes the buffer `id`, asking first when it has unsaved changes.
pub fn close(ui: *Ui, gpa: std.mem.Allocator, rt: *editor.Runtime, id: editor.BufferId) !void {
    ui.close_queue.clearRetainingCapacity(); // a single close is not the rest of an earlier "close all"
    try closeOne(ui, gpa, rt, id);
}

fn closeOne(ui: *Ui, gpa: std.mem.Allocator, rt: *editor.Runtime, id: editor.BufferId) !void {
    if (!(try flagsOf(gpa, rt, id)).dirty) return remove(ui, gpa, rt, id);
    try rt.run(.{ .buffer = .{ .switch_to = id } });
    ui.question = .{ .kind = .close, .buffer = id };
}

/// Which buffers `closeMany` closes.
pub const Which = enum { all, others, saved };

/// Closes several buffers in the order they were opened, asking about each unsaved one (`saved` has none to ask about).
pub fn closeMany(ui: *Ui, gpa: std.mem.Allocator, rt: *editor.Runtime, which: Which) !void {
    ui.close_queue.clearRetainingCapacity();
    const infos = try rt.buffers(gpa);
    defer gpa.free(infos);
    // last first: `closeNext` takes from the end
    var i = infos.len;
    while (i > 0) {
        i -= 1;
        const info = infos[i];
        const wanted = switch (which) {
            .all => true,
            .others => !info.current,
            .saved => !info.dirty,
        };
        if (wanted) try ui.close_queue.append(gpa, info.id);
    }
    try closeNext(ui, gpa, rt);
}

/// Goes on with `closeMany` until a question is up or nothing is left.
fn closeNext(ui: *Ui, gpa: std.mem.Allocator, rt: *editor.Runtime) !void {
    while (ui.question == null) {
        const id = ui.close_queue.pop() orelse return;
        try closeOne(ui, gpa, rt, id);
    }
}

/// Closes without asking; a buffer list that is open is read again, on the same row.
fn remove(ui: *Ui, gpa: std.mem.Allocator, rt: *editor.Runtime, id: editor.BufferId) !void {
    try rt.run(.{ .buffer = .{ .close_id = id } });
    if (!ui.picker.open) return;
    const selected = ui.picker.selected;
    ui.picker.show(gpa, try rt.buffers(gpa));
    ui.picker.selected = @min(selected, ui.picker.items.len -| 1);
}

/// `buffer.close` of the current buffer.
pub fn closeCurrent(ui: *Ui, gpa: std.mem.Allocator, rt: *editor.Runtime) !void {
    if (try currentId(gpa, rt)) |id| try close(ui, gpa, rt, id);
}

/// Quits, or asks about the first unsaved buffer that has not been answered with `d`.
pub fn quit(ui: *Ui, gpa: std.mem.Allocator, rt: *editor.Runtime) !void {
    if (ui.question) |q| if (q.kind == .quit) return;
    ui.close_queue.clearRetainingCapacity();
    // whatever was being typed gives way to the question
    ui.after_save_as = null;
    ui.prompt.hide(gpa);
    ui.row_menu.hide(gpa);
    const infos = try rt.buffers(gpa);
    defer gpa.free(infos);
    for (infos) |info| {
        if (!info.dirty or std.mem.indexOfScalar(editor.BufferId, ui.quit_discarded.items, info.id) != null) continue;
        const id = info.id;
        try rt.run(.{ .buffer = .{ .switch_to = id } });
        ui.question = .{ .kind = .quit, .buffer = id, .then = .quit };
        return;
    }
    ui.question = null;
    ui.running = false;
}

/// `file.save` of the current buffer; asks before writing over a change on disk. The hosts' Ctrl+S.
pub fn save(ui: *Ui, gpa: std.mem.Allocator, rt: *editor.Runtime) !void {
    try saveThen(ui, gpa, rt, .nothing);
}

fn saveThen(ui: *Ui, gpa: std.mem.Allocator, rt: *editor.Runtime, then: Then) !void {
    try rt.run(.{ .file = .save });
    const id = (try currentId(gpa, rt)) orelse return;
    const flags = try flagsOf(gpa, rt, id);
    if (flags.conflict) {
        ui.question = .{ .kind = .overwrite, .buffer = id, .then = then };
    } else if (!flags.dirty) {
        try follow(ui, gpa, rt, id, then);
    } else cancel(ui); // the save failed, and said why
}

fn follow(ui: *Ui, gpa: std.mem.Allocator, rt: *editor.Runtime, id: editor.BufferId, then: Then) !void {
    switch (then) {
        .nothing => {},
        .close => {
            try remove(ui, gpa, rt, id);
            try closeNext(ui, gpa, rt);
        },
        .quit => try quit(ui, gpa, rt),
    }
}

/// Drops what was asked: nothing follows, and a quit forgets what it was told to discard.
pub fn cancel(ui: *Ui) void {
    ui.question = null;
    ui.after_save_as = null;
    ui.quit_discarded.clearRetainingCapacity();
    ui.close_queue.clearRetainingCapacity();
}

/// The Save as prompt a question opened has been entered and run: what was asked for follows if the buffer is saved.
pub fn savedAs(ui: *Ui, gpa: std.mem.Allocator, rt: *editor.Runtime) !void {
    const q = ui.after_save_as orelse return;
    ui.after_save_as = null;
    const id = (try currentId(gpa, rt)) orelse return;
    const flags = try flagsOf(gpa, rt, id);
    if (id != q.buffer or flags.dirty or !flags.has_path) return cancel(ui);
    try follow(ui, gpa, rt, id, q.then);
}

/// A key while a question is up.
pub fn key(ui: *Ui, gpa: std.mem.Allocator, rt: *editor.Runtime, nav: Ui.Nav) !void {
    const q = ui.question orelse return;
    const letter: u8 = switch (nav) {
        .escape => return cancel(ui),
        .text => |t| if (t.len == 1) std.ascii.toLower(t[0]) else return,
        else => return,
    };
    switch (q.kind) {
        .close, .quit => {
            if (letter != 's' and letter != 'd') return;
            ui.question = null;
            // the buffer asked about is the one acted on, whatever has become current since
            try rt.run(.{ .buffer = .{ .switch_to = q.buffer } });
            const then: Then = if (q.kind == .close) .close else .quit;
            if (letter == 'd') {
                if (q.kind == .close) return follow(ui, gpa, rt, q.buffer, .close);
                try ui.quit_discarded.append(gpa, q.buffer);
                return quit(ui, gpa, rt);
            }
            if ((try flagsOf(gpa, rt, q.buffer)).has_path) return saveThen(ui, gpa, rt, then);
            try ui.prompt.show(gpa, .save_as, "");
            ui.after_save_as = .{ .kind = q.kind, .buffer = q.buffer, .then = then };
        },
        .overwrite => {
            if (letter != 'o') return;
            ui.question = null;
            try rt.run(.{ .buffer = .{ .switch_to = q.buffer } });
            try rt.run(.{ .file = .save_overwrite });
            if ((try flagsOf(gpa, rt, q.buffer)).dirty) return cancel(ui);
            try follow(ui, gpa, rt, q.buffer, q.then);
        },
        .reload => {
            if (letter != 'd') return;
            ui.question = null;
            try rt.run(.{ .buffer = .{ .switch_to = q.buffer } });
            try rt.run(.{ .file = .revert });
        },
    }
}

/// Whether `action` does something now, for the which-key list and the palette: what the core can run, and a reload over unsaved changes,
/// which the core refuses but is asked about here.
pub fn applies(rt: *const editor.Runtime, action: *const editor.actions.Action) bool {
    if (rt.available(action.command)) return true;
    return std.mem.eql(u8, action.id, "file.reload") and rt.available(.{ .file = .revert });
}

/// `file.reload`: asks when there are unsaved changes to lose.
pub fn reload(ui: *Ui, gpa: std.mem.Allocator, rt: *editor.Runtime) !void {
    const id = (try currentId(gpa, rt)) orelse return;
    const flags = try flagsOf(gpa, rt, id);
    if (flags.dirty and flags.has_path) {
        ui.question = .{ .kind = .reload, .buffer = id };
    } else if (rt.available(.{ .file = .reload })) try rt.run(.{ .file = .reload });
}

/// The question as a list with no rows: one line.
pub fn overlay(frame: std.mem.Allocator, rt: *const editor.Runtime, q: Question) !keymap.overlay.Overlay {
    const name = if (try stateOf(frame, rt, q.buffer)) |st| st.name else "";
    const words = switch (q.kind) {
        .close, .quit => "has unsaved changes: s save, d discard, Esc cancel",
        .overwrite => "changed on disk: o overwrite, Esc cancel",
        .reload => "has unsaved changes: d discard and reload, Esc cancel",
    };
    return .{ .header = try std.fmt.allocPrint(frame, " {s} {s}", .{ name, words }), .rows = &.{} };
}

// ---- tests ----

const testing = std.testing;

const Fx = struct {
    tmp: std.testing.TmpDir,
    root: [:0]u8,
    rt: editor.Runtime,
    ui: Ui = .{},
    arena: std.heap.ArenaAllocator,

    fn init(fx: *Fx) !void {
        fx.tmp = testing.tmpDir(.{ .iterate = true });
        errdefer fx.tmp.cleanup();
        fx.root = try fx.tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
        errdefer testing.allocator.free(fx.root);
        try fx.tmp.dir.writeFile(testing.io, .{ .sub_path = "a.txt", .data = "A\n" });
        try fx.tmp.dir.writeFile(testing.io, .{ .sub_path = "b.txt", .data = "B\n" });
        fx.rt = try editor.Runtime.init(testing.allocator, testing.io, fx.root, "scratch", "");
        fx.ui = .{};
        fx.arena = .init(testing.allocator);
    }

    fn deinit(fx: *Fx) void {
        fx.arena.deinit();
        fx.ui.deinit(testing.allocator);
        fx.rt.deinit();
        testing.allocator.free(fx.root);
        fx.tmp.cleanup();
    }

    /// Opens `name` and types `typed` into it.
    fn edit(fx: *Fx, name: []const u8, typed: []const u8) !void {
        _ = try fx.rt.open(name);
        try fx.rt.run(.{ .insert = typed });
    }

    fn run(fx: *Fx, id: []const u8) !void {
        try fx.ui.runBinding(testing.allocator, &fx.rt, .{ .editor = id });
    }

    fn quit(fx: *Fx) !void {
        try fx.ui.requestQuit(testing.allocator, &fx.rt);
    }

    fn key(fx: *Fx, nav: Ui.Nav) !void {
        try testing.expect(try fx.ui.modalKey(testing.allocator, &fx.rt, nav));
    }

    fn press(fx: *Fx, letter: []const u8) !void {
        try fx.key(.{ .text = letter });
    }

    fn asked(fx: *Fx) ![]const u8 {
        const ov = (try fx.ui.overlay(fx.arena.allocator(), &fx.rt)) orelse return "";
        return ov.header;
    }

    fn disk(fx: *Fx, name: []const u8) ![]const u8 {
        return fx.tmp.dir.readFileAlloc(testing.io, name, fx.arena.allocator(), .limited(1000));
    }

    fn open(fx: *Fx, name: []const u8) !bool {
        const infos = try fx.rt.buffers(fx.arena.allocator());
        for (infos) |i| if (std.mem.eql(u8, std.fs.path.basename(i.name), name)) return true;
        return false;
    }

    fn current(fx: *Fx) []const u8 {
        return std.fs.path.basename(fx.rt.currentPath() orelse "");
    }
};

test "closing a clean buffer asks nothing" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    _ = try fx.rt.open("a.txt");
    try fx.run("buffer.close");
    try testing.expect(!fx.ui.modal());
    try testing.expect(!try fx.open("a.txt"));
}

test "closing an unsaved buffer asks; Esc keeps it, other keys are swallowed" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.edit("a.txt", "x");
    try fx.run("buffer.close");
    try testing.expect(fx.ui.modal());
    try testing.expectEqualStrings(" a.txt has unsaved changes: s save, d discard, Esc cancel", try fx.asked());
    try testing.expectEqual(@as(usize, 1), (try fx.ui.overlay(fx.arena.allocator(), &fx.rt)).?.height(10)); // one line
    try fx.press("x");
    try fx.key(.enter);
    try fx.ui.pasted(testing.allocator, &fx.rt, "sd");
    try testing.expect(fx.ui.modal() and try fx.open("a.txt"));
    try fx.key(.escape);
    try testing.expect(!fx.ui.modal() and try fx.open("a.txt"));
    try testing.expectEqualStrings("A\n", try fx.disk("a.txt"));
}

test "d closes without saving; s saves and closes" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.edit("a.txt", "x");
    try fx.run("buffer.close");
    try fx.press("d");
    try testing.expect(!fx.ui.modal() and !try fx.open("a.txt"));
    try testing.expectEqualStrings("A\n", try fx.disk("a.txt"));
    try fx.edit("b.txt", "y");
    try fx.run("buffer.close");
    try fx.press("S");
    try testing.expect(!fx.ui.modal() and !try fx.open("b.txt"));
    try testing.expectEqualStrings("yB\n", try fx.disk("b.txt"));
}

test "s on a buffer with no file asks for a name and closes after that save; Esc or a failed save keeps it" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    _ = try fx.rt.open("a.txt"); // another buffer to be left with
    try fx.run("buffer.new");
    try fx.rt.run(.{ .insert = "new" });
    try fx.run("buffer.close");
    try fx.press("s");
    try testing.expect(fx.ui.prompt.open and fx.ui.prompt.kind == .save_as);
    try fx.key(.escape);
    try testing.expect(!fx.ui.modal() and try fx.open("untitled"));

    try fx.run("buffer.close");
    try fx.press("s");
    try fx.press("b.txt"); // exists: the save is refused
    try fx.key(.enter);
    try testing.expect(try fx.open("untitled"));
    try testing.expectEqualStrings("B\n", try fx.disk("b.txt"));

    // a later save as of that buffer does not close it
    try fx.ui.runBinding(testing.allocator, &fx.rt, .{ .shell = .file_save_as });
    try fx.press("c.txt");
    try fx.key(.enter);
    try testing.expect(try fx.open("c.txt"));

    try fx.run("buffer.new");
    try fx.rt.run(.{ .insert = "n" });
    try fx.run("buffer.close");
    try fx.press("s");
    try fx.press("d.txt");
    try fx.key(.enter);
    try testing.expect(!try fx.open("d.txt"));
    try testing.expectEqualStrings("n", try fx.disk("d.txt"));
}

test "the buffer list's close asks too, and the list shows what is left" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.edit("a.txt", "x");
    _ = try fx.rt.open("b.txt");
    fx.ui.picker.show(testing.allocator, try fx.rt.buffers(testing.allocator)); // a.txt, the previous one, is selected
    const before = fx.ui.picker.items.len;
    try fx.key(.tab);
    try fx.press("c");
    try testing.expect(std.mem.startsWith(u8, try fx.asked(), " a.txt has unsaved changes"));
    try testing.expectEqualStrings("a.txt", fx.current()); // shown
    try fx.press("d");
    try testing.expect(fx.ui.picker.open);
    try testing.expectEqual(before - 1, fx.ui.picker.items.len);
}

test "quit asks about each unsaved buffer; Esc keeps them all, the ones answered with d too" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.edit("a.txt", "x");
    try fx.edit("b.txt", "y");
    try fx.quit();
    try testing.expect(fx.ui.running);
    try testing.expect(std.mem.startsWith(u8, try fx.asked(), " a.txt "));
    try testing.expectEqualStrings("a.txt", fx.current());
    try fx.quit(); // asking again changes nothing
    try testing.expect(fx.ui.running);
    try fx.press("d");
    try testing.expect(std.mem.startsWith(u8, try fx.asked(), " b.txt "));
    try fx.key(.escape);
    try testing.expect(fx.ui.running and !fx.ui.modal());

    try fx.quit();
    try testing.expect(std.mem.startsWith(u8, try fx.asked(), " a.txt ")); // asked about again
    try fx.press("s");
    try testing.expect(fx.ui.running);
    try fx.press("d");
    try testing.expect(!fx.ui.running);
    try testing.expectEqualStrings("xA\n", try fx.disk("a.txt"));
    try testing.expectEqualStrings("B\n", try fx.disk("b.txt"));
}

test "quit with a buffer that has no file: s asks for the name and goes on to quit" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.rt.run(.{ .insert = "s" });
    try fx.quit();
    try fx.press("s");
    try fx.press("s.txt");
    try fx.key(.enter);
    try testing.expect(!fx.ui.running);
}

test "saving over a change on disk asks: o overwrites, Esc leaves both" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.edit("a.txt", "x");
    try fx.tmp.dir.writeFile(testing.io, .{ .sub_path = "a.txt", .data = "theirs, longer\n" });
    try fx.run("file.save");
    try testing.expectEqualStrings(" a.txt changed on disk: o overwrite, Esc cancel", try fx.asked());
    try fx.key(.escape);
    try testing.expectEqualStrings("theirs, longer\n", try fx.disk("a.txt"));
    try save(&fx.ui, testing.allocator, &fx.rt); // the hosts' Ctrl+S
    try fx.press("o");
    try testing.expect(!fx.ui.modal());
    try testing.expectEqualStrings("xA\n", try fx.disk("a.txt"));
}

test "close, s, and the file changed on disk: overwriting then closes, Esc keeps the buffer" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.edit("a.txt", "x");
    try fx.tmp.dir.writeFile(testing.io, .{ .sub_path = "a.txt", .data = "theirs, longer\n" });
    try fx.run("buffer.close");
    try fx.press("s");
    try testing.expect(std.mem.indexOf(u8, try fx.asked(), "changed on disk") != null);
    try testing.expect(try fx.open("a.txt"));
    try fx.press("o");
    try testing.expect(!try fx.open("a.txt"));
    try testing.expectEqualStrings("xA\n", try fx.disk("a.txt"));
}

test "reload with unsaved changes asks: d discards and reads the file again" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.edit("a.txt", "x");
    try fx.run("file.reload");
    try testing.expectEqualStrings(" a.txt has unsaved changes: d discard and reload, Esc cancel", try fx.asked());
    try fx.key(.escape);
    // the palette offers it, as the leader's list does
    try fx.ui.openPalette(testing.allocator, &fx.rt);
    try fx.ui.finder.typeText(testing.allocator, "reload from disk");
    try testing.expectEqualStrings("Reload from disk", fx.ui.finder.chosen().?.label);
    try fx.key(.enter);
    try testing.expect(fx.ui.question != null);
    try fx.press("s"); // not offered
    try testing.expect(fx.ui.modal());
    try fx.press("d");
    var snap = editor.Snapshot.init(testing.allocator);
    defer snap.deinit();
    _ = try fx.rt.snapshot(&snap, 3, 0);
    try testing.expect(!snap.dirty);
    try testing.expectEqualStrings("A", snap.rows()[0].text);
}
