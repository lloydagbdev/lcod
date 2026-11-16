//! What both hosts keep that the core knows nothing about, and the logic over it that must not differ between them: the
//! chord in progress, the buffer picker, the file picker, the prompt, the message in the status bar, and the quit guard.
//! A host translates its own keys into `Nav` and calls in; it draws the state however it likes.
//!
//! The file operations themselves are the core's (`editor.Runtime`): this only decides which one a key asks for, and
//! turns what the runtime reports (`Event`s) into a line of text.
const std = @import("std");
const editor = @import("editor");
const keymap = @import("root.zig");

pub const Ui = struct {
    chord: keymap.Chord = .{},
    picker: keymap.Picker = .{},
    files: keymap.FilePicker = .{},
    prompt: keymap.Prompt = .{},
    /// The host's clipboard, filled in at startup; empty, copies go nowhere and pastes find nothing.
    clipboard: keymap.Clipboard = .{},
    /// Shown in the status bar in place of the position, until the next key.
    message: std.ArrayList(u8) = .empty,
    /// Quit was asked while there was unsaved work: asking again quits.
    quit_armed: bool = false,
    running: bool = true,

    /// The keys a picker or a prompt understands, whichever host they came from.
    pub const Nav = union(enum) {
        escape,
        enter,
        backspace,
        delete,
        up,
        down,
        left,
        right,
        home,
        end,
        page_up,
        page_down,
        /// Clears a prompt's line.
        kill_line,
        /// Printable text.
        text: []const u8,
    };

    pub fn deinit(ui: *Ui, gpa: std.mem.Allocator) void {
        ui.picker.hide(gpa);
        ui.files.hide(gpa);
        ui.prompt.hide(gpa);
        ui.message.deinit(gpa);
    }

    /// Whether a picker or the prompt has the keys.
    pub fn modal(ui: *const Ui) bool {
        return ui.picker.open or ui.files.open or ui.prompt.open;
    }

    pub fn say(ui: *Ui, gpa: std.mem.Allocator, comptime fmt: []const u8, args: anytype) !void {
        ui.message.clearRetainingCapacity();
        try ui.message.print(gpa, fmt, args);
    }

    // ---- one key press ----

    /// Call first for every key press. The message of the last key goes; the quit that was armed stays armed only for
    /// the leader and the letters after it (`Alt+K q` twice is two chords). Returns whether quit was armed.
    pub fn beginKey(ui: *Ui, is_leader: bool) bool {
        const was_armed = ui.quit_armed;
        if (!is_leader and !ui.chord.active()) ui.quit_armed = false;
        ui.message.clearRetainingCapacity();
        return was_armed;
    }

    /// The direct quit shortcut (Ctrl+Q), after `beginKey`.
    pub fn quitKey(ui: *Ui, gpa: std.mem.Allocator, rt: *editor.Runtime, was_armed: bool) !void {
        ui.quit_armed = was_armed;
        try ui.requestQuit(gpa, rt);
    }

    /// Quitting with unsaved work asks once more first.
    pub fn requestQuit(ui: *Ui, gpa: std.mem.Allocator, rt: *editor.Runtime) !void {
        const infos = try rt.buffers(gpa);
        defer gpa.free(infos);
        var dirty: usize = 0;
        for (infos) |info| {
            if (info.dirty) dirty += 1;
        }
        if (dirty == 0 or ui.quit_armed) {
            ui.running = false;
        } else {
            ui.quit_armed = true;
            try ui.say(gpa, "{d} buffer(s) with unsaved changes: quit again to discard them", .{dirty});
        }
    }

    /// A key while a picker or the prompt is open. False if none is (the key is not for them).
    pub fn modalKey(ui: *Ui, gpa: std.mem.Allocator, rt: *editor.Runtime, nav: Nav) !bool {
        if (ui.prompt.open) {
            try ui.promptKey(gpa, rt, nav);
        } else if (ui.files.open) {
            try ui.filesKey(gpa, rt, nav);
        } else if (ui.picker.open) {
            try ui.bufferKey(gpa, rt, nav);
        } else return false;
        return true;
    }

    fn promptKey(ui: *Ui, gpa: std.mem.Allocator, rt: *editor.Runtime, nav: Nav) !void {
        const pr = &ui.prompt;
        switch (nav) {
            .escape => pr.hide(gpa),
            .enter => {
                const kind = pr.kind;
                const text = try gpa.dupe(u8, pr.text());
                defer gpa.free(text);
                pr.hide(gpa);
                if (text.len > 0) try rt.run(.{ .file = switch (kind) {
                    .open_path => .{ .open = text },
                    .save_as => .{ .save_as = text },
                    .set_root => .{ .set_root = text },
                } });
            },
            .backspace => pr.backspace(),
            .delete => pr.delete(),
            .left => pr.left(),
            .right => pr.right(),
            .home => pr.home(),
            .end => pr.end(),
            .kill_line => pr.clear(),
            .text => |t| try pr.insert(gpa, t),
            .up, .down, .page_up, .page_down => {},
        }
    }

    /// The file picker: type to filter, Up and Down move, Enter opens or goes into a directory, Backspace goes up.
    fn filesKey(ui: *Ui, gpa: std.mem.Allocator, rt: *editor.Runtime, nav: Nav) !void {
        const fp = &ui.files;
        switch (nav) {
            .escape => fp.hide(gpa),
            .up => fp.move(-1),
            .down => fp.move(1),
            .page_up => fp.move(-10),
            .page_down => fp.move(10),
            .enter => if (try fp.enter(gpa, rt)) |path| {
                defer gpa.free(path);
                fp.hide(gpa);
                try rt.run(.{ .file = .{ .open = path } });
            },
            .backspace => try fp.backspace(gpa, rt),
            .text => |t| try fp.type_(gpa, t),
            .left, .right, .home, .end, .delete, .kill_line => {},
        }
    }

    /// The buffer picker: Up and Down move, Enter switches to the selected buffer, Esc leaves.
    fn bufferKey(ui: *Ui, gpa: std.mem.Allocator, rt: *editor.Runtime, nav: Nav) !void {
        switch (nav) {
            .escape => ui.picker.hide(gpa),
            .up => ui.picker.move(-1),
            .down => ui.picker.move(1),
            .enter => {
                if (ui.picker.chosen()) |id| try rt.run(.{ .buffer = .{ .switch_to = id } });
                ui.picker.hide(gpa);
            },
            else => {},
        }
    }

    // ---- chords ----

    /// A letter after the leader. Esc leaving and Backspace going up a level are the host's to call on the chord.
    pub fn chordLetter(ui: *Ui, gpa: std.mem.Allocator, rt: *editor.Runtime, letter: u21) !void {
        switch (ui.chord.press(letter)) {
            .pending, .cancelled => {},
            .run => |binding| {
                if (!(binding == .shell and binding.shell == .quit)) ui.quit_armed = false;
                try ui.runBinding(gpa, rt, binding);
            },
        }
    }

    /// Runs what a chord asked for: an editor action if it applies right now (the file ones are the runtime's), or a
    /// shell action.
    pub fn runBinding(ui: *Ui, gpa: std.mem.Allocator, rt: *editor.Runtime, binding: keymap.Binding) !void {
        switch (binding) {
            .editor => |id| if (editor.actions.byId(id)) |action| {
                if (rt.available(action.command)) try rt.run(action.command);
            },
            .shell => |s| switch (s) {
                .quit => try ui.requestQuit(gpa, rt),
                .buffer_list => ui.picker.show(gpa, try rt.buffers(gpa)),
                .file_open => try ui.openFilePicker(gpa, rt),
                .file_open_path => try ui.prompt.show(gpa, .open_path, ""),
                .file_save_as => try ui.prompt.show(gpa, .save_as, rt.currentPath() orelse ""),
                .file_set_root => try ui.prompt.show(gpa, .set_root, rt.root),
                .copy => try ui.copy(gpa, rt),
                .cut => try ui.cut(gpa, rt),
                .paste => try ui.paste(gpa, rt),
                .copy_system => try ui.copySystem(gpa, rt, false),
                .cut_system => try ui.copySystem(gpa, rt, true),
                .paste_system => try ui.pasteSystem(gpa, rt),
            },
        }
    }

    /// Opens the file picker on the directory of the current file, or the root.
    pub fn openFilePicker(ui: *Ui, gpa: std.mem.Allocator, rt: *editor.Runtime) !void {
        const here = if (rt.currentPath()) |path| std.fs.path.dirname(path) orelse rt.root else rt.root;
        _ = try ui.files.show(gpa, rt, here);
    }

    // ---- the clipboard ----

    /// Puts the selected text on the clipboard.
    pub fn copy(ui: *Ui, gpa: std.mem.Allocator, rt: *editor.Runtime) !void {
        const text = (try rt.copyText(gpa)) orelse return ui.say(gpa, "nothing selected to copy", .{});
        defer gpa.free(text);
        try ui.took(gpa, "copied", text);
    }

    /// Puts the selected text on the clipboard and deletes it (one undo step).
    pub fn cut(ui: *Ui, gpa: std.mem.Allocator, rt: *editor.Runtime) !void {
        const text = (try rt.cut(gpa)) orelse return ui.say(gpa, "nothing selected to cut", .{});
        defer gpa.free(text);
        try ui.took(gpa, "cut", text);
    }

    fn took(ui: *Ui, gpa: std.mem.Allocator, verb: []const u8, text: []const u8) !void {
        if (!ui.clipboard.set(text)) return ui.say(gpa, "{s}: there is no clipboard to put it on", .{verb});
        const chars = std.unicode.utf8CountCodepoints(text) catch text.len;
        try ui.say(gpa, "{s} {d} characters", .{ verb, chars });
    }

    /// Pastes what is on the clipboard at the carets (see `Command.paste` for how it is spread over several).
    pub fn paste(ui: *Ui, gpa: std.mem.Allocator, rt: *editor.Runtime) !void {
        const text = ui.clipboard.get(gpa) orelse return ui.say(gpa, "the clipboard is empty", .{});
        defer gpa.free(text);
        try rt.run(.{ .paste = text });
    }

    /// Copy or cut to the system clipboard. Where that is the ordinary clipboard this is the same as `copy` and `cut`;
    /// otherwise the text goes to both, so Ctrl+V still has it.
    pub fn copySystem(ui: *Ui, gpa: std.mem.Allocator, rt: *editor.Runtime, delete: bool) !void {
        if (!ui.clipboard.hasSystem()) return if (delete) ui.cut(gpa, rt) else ui.copy(gpa, rt);
        const text = (if (delete) try rt.cut(gpa) else try rt.copyText(gpa)) orelse
            return ui.say(gpa, "nothing selected to {s}", .{if (delete) "cut" else "copy"});
        defer gpa.free(text);
        _ = ui.clipboard.set(text);
        _ = ui.clipboard.setSystem(text);
        const chars = std.unicode.utf8CountCodepoints(text) catch text.len;
        try ui.say(gpa, "{s} {d} characters to the system clipboard", .{ if (delete) "cut" else "copied", chars });
    }

    /// Paste from the system clipboard. Where that is the ordinary clipboard this is `paste`; otherwise it asks, and the text
    /// arrives later as a paste (`pasted`), if the system answers.
    pub fn pasteSystem(ui: *Ui, gpa: std.mem.Allocator, rt: *editor.Runtime) !void {
        if (!ui.clipboard.hasSystem() and ui.clipboard.requestSystemFn == null) return ui.paste(gpa, rt);
        if (ui.clipboard.requestSystem()) {
            try ui.say(gpa, "asked for the system clipboard (the terminal may not allow it)", .{});
        } else {
            try ui.say(gpa, "cannot ask for the system clipboard here", .{});
        }
    }

    /// Text that arrived from outside as one piece (a terminal's bracketed paste): into the prompt or the file picker's filter
    /// when one is open (the first line only, those are one line), else into the buffer as one paste.
    pub fn pasted(ui: *Ui, gpa: std.mem.Allocator, rt: *editor.Runtime, text: []const u8) !void {
        const first = text[0 .. std.mem.indexOfScalar(u8, text, '\n') orelse text.len];
        if (ui.prompt.open) {
            try ui.prompt.insert(gpa, std.mem.trimEnd(u8, first, "\r"));
        } else if (ui.files.open) {
            try ui.files.type_(gpa, std.mem.trimEnd(u8, first, "\r"));
        } else if (!ui.modal() and !ui.chord.active()) {
            try rt.run(.{ .paste = text });
        }
    }

    // ---- what the runtime says ----

    /// What the runtime reported, as one line for the status bar. Clears the events.
    pub fn reportEvents(ui: *Ui, gpa: std.mem.Allocator, rt: *editor.Runtime) !void {
        defer rt.clearEvents();
        if (rt.events().len == 0) return;
        const infos = try rt.buffers(gpa);
        defer gpa.free(infos);
        ui.message.clearRetainingCapacity();
        for (rt.events()) |event| {
            if (ui.message.items.len > 0) try ui.message.appendSlice(gpa, "  |  ");
            switch (event) {
                .saved => |id| try ui.message.print(gpa, "saved {s}", .{nameOf(infos, id)}),
                .reloaded => |id| try ui.message.print(gpa, "{s} reloaded from disk", .{nameOf(infos, id)}),
                .conflict => |id| try ui.message.print(gpa, "{s} changed on disk: Alt+K f o saves over it, f v discards your changes", .{nameOf(infos, id)}),
                .deleted => |id| try ui.message.print(gpa, "{s} was deleted on disk (saving writes it again)", .{nameOf(infos, id)}),
                .failed => |f| try ui.message.print(gpa, "{s} failed: {s}", .{ @tagName(f.op), reasonText(f.reason) }),
            }
        }
    }
};

fn nameOf(infos: []const editor.BufferInfo, id: editor.BufferId) []const u8 {
    for (infos) |info| if (info.id == id) return info.name;
    return "a buffer";
}

pub fn reasonText(reason: editor.Event.Reason) []const u8 {
    return switch (reason) {
        .not_found => "no such file or directory",
        .access_denied => "permission denied",
        .is_directory => "it is a directory",
        .not_a_directory => "not a directory",
        .exists => "the file already exists",
        .changed_on_disk => "the file changed on disk (Alt+K f o saves over it)",
        .unsaved_changes => "unsaved changes (Alt+K f v discards them)",
        .no_path => "the buffer has no file (Alt+K f a saves it as one)",
        .too_big => "the file is too big",
        .not_utf8 => "the file is not UTF-8 text",
        .io => "read or write error",
    };
}

fn runtime() !editor.Runtime {
    return editor.Runtime.init(std.testing.allocator, std.testing.io, ".", "t", "");
}

test "quitting with unsaved changes asks twice, and the leader keeps the ask armed" {
    const gpa = std.testing.allocator;
    var rt = try runtime();
    defer rt.deinit();
    try rt.run(.{ .insert = "x" });
    var ui: Ui = .{};
    defer ui.deinit(gpa);

    var armed = ui.beginKey(false);
    try ui.quitKey(gpa, &rt, armed);
    try std.testing.expect(ui.running and ui.quit_armed);
    try std.testing.expect(std.mem.indexOf(u8, ui.message.items, "quit again") != null);

    armed = ui.beginKey(true); // the leader
    try std.testing.expect(ui.quit_armed);
    ui.chord.begin();
    armed = ui.beginKey(false); // a letter of the chord
    try std.testing.expect(ui.quit_armed);
    try ui.requestQuit(gpa, &rt);
    try std.testing.expect(!ui.running);
}

test "any other key disarms the quit" {
    const gpa = std.testing.allocator;
    var rt = try runtime();
    defer rt.deinit();
    try rt.run(.{ .insert = "x" });
    var ui: Ui = .{};
    defer ui.deinit(gpa);
    try ui.requestQuit(gpa, &rt);
    try std.testing.expect(ui.quit_armed);
    _ = ui.beginKey(false);
    try std.testing.expect(!ui.quit_armed);
    try ui.requestQuit(gpa, &rt);
    try std.testing.expect(ui.running);
}

test "copy, cut and paste go through the host's clipboard" {
    const gpa = std.testing.allocator;
    var rt = try runtime();
    defer rt.deinit();
    var mem = keymap.MemoryClipboard.init(gpa);
    defer mem.deinit();
    var ui: Ui = .{ .clipboard = mem.clipboard() };
    defer ui.deinit(gpa);

    try rt.run(.{ .insert = "hello world" });
    try ui.copy(gpa, &rt);
    try std.testing.expectEqualStrings("nothing selected to copy", ui.message.items);
    try rt.run(.{ .move = .{ .to = 0 } });
    for (0..5) |_| try rt.run(.{ .extend = .right });
    try ui.copy(gpa, &rt);
    try std.testing.expectEqualStrings("copied 5 characters", ui.message.items);
    try std.testing.expectEqualStrings("hello", mem.text.items);

    try ui.cut(gpa, &rt); // takes "hello" out
    try std.testing.expectEqualStrings("cut 5 characters", ui.message.items);
    try rt.run(.{ .move = .line_end });
    try ui.paste(gpa, &rt);
    var snap = editor.Snapshot.init(gpa);
    defer snap.deinit();
    _ = try rt.snapshot(&snap, 3, 0);
    try std.testing.expectEqualStrings(" worldhello", snap.rows()[0].text);

    var empty: Ui = .{};
    defer empty.deinit(gpa);
    try empty.paste(gpa, &rt);
    try std.testing.expectEqualStrings("the clipboard is empty", empty.message.items);
    try rt.run(.select_all);
    try empty.copy(gpa, &rt);
    try std.testing.expect(std.mem.indexOf(u8, empty.message.items, "no clipboard") != null);
}

test "the system clipboard menu falls back to the ordinary one where they are the same" {
    const gpa = std.testing.allocator;
    var rt = try runtime();
    defer rt.deinit();
    var mem = keymap.MemoryClipboard.init(gpa);
    defer mem.deinit();
    var ui: Ui = .{ .clipboard = mem.clipboard() };
    defer ui.deinit(gpa);
    try rt.run(.{ .insert = "abc" });
    try rt.run(.select_all);
    try ui.copySystem(gpa, &rt, false); // no separate system clipboard: a plain copy
    try std.testing.expectEqualStrings("copied 3 characters", ui.message.items);
    try rt.run(.{ .move = .line_end });
    try ui.pasteSystem(gpa, &rt); // and a plain paste
    var snap = editor.Snapshot.init(gpa);
    defer snap.deinit();
    _ = try rt.snapshot(&snap, 2, 0);
    try std.testing.expectEqualStrings("abcabc", snap.rows()[0].text);
}

const FakeSystem = struct {
    wrote: std.ArrayList(u8) = .empty,
    asked: bool = false,

    fn setSystem(ctx: ?*anyopaque, text: []const u8) void {
        const f: *FakeSystem = @ptrCast(@alignCast(ctx.?));
        f.wrote.appendSlice(std.testing.allocator, text) catch unreachable;
    }

    fn request(ctx: ?*anyopaque) bool {
        const f: *FakeSystem = @ptrCast(@alignCast(ctx.?));
        f.asked = true;
        return true;
    }
};

test "with a separate system clipboard, copy and cut write it and paste asks for it" {
    const gpa = std.testing.allocator;
    var rt = try runtime();
    defer rt.deinit();
    var fake: FakeSystem = .{};
    defer fake.wrote.deinit(gpa);
    var ui: Ui = .{ .clipboard = .{ .ctx = &fake, .setSystemFn = FakeSystem.setSystem, .requestSystemFn = FakeSystem.request } };
    defer ui.deinit(gpa);
    try rt.run(.{ .insert = "hello" });
    try rt.run(.select_all);
    try ui.copySystem(gpa, &rt, true); // a cut: it also deletes
    try std.testing.expectEqualStrings("hello", fake.wrote.items);
    try std.testing.expect(std.mem.indexOf(u8, ui.message.items, "system clipboard") != null);
    var snap = editor.Snapshot.init(gpa);
    defer snap.deinit();
    _ = try rt.snapshot(&snap, 2, 0);
    try std.testing.expectEqualStrings("", snap.rows()[0].text);
    try ui.pasteSystem(gpa, &rt);
    try std.testing.expect(fake.asked);
    try ui.pasted(gpa, &rt, "back"); // the answer arrives as a paste
    _ = try rt.snapshot(&snap, 2, 0);
    try std.testing.expectEqualStrings("back", snap.rows()[0].text);
}
