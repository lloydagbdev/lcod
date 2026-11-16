//! Hover, go to definition (and back), and completion as you type, through the runtime, against the fake language server: it says `fn <word>` and
//! `hover <line>:<col>` for a word, and knows one definition, the word `jump`, which is in `b.zig` next to the document at line 2, column 4 (0-based).
//! These tests are the specification; the implementation is in `runtime.zig` (section `// ---- navigation ----`).
const std = @import("std");
const core = @import("root.zig");
const test_options = @import("test_options");

const testing = std.testing;
const Runtime = core.Runtime;

var fake_path_buf: [std.fs.max_path_bytes]u8 = undefined;
var fake_argv: [1][]const u8 = undefined;

fn fakeCommand() []const []const u8 {
    const n = std.Io.Dir.cwd().realPathFile(testing.io, test_options.fake_lsp, &fake_path_buf) catch @panic("the fake language server is not built");
    fake_argv[0] = fake_path_buf[0..n];
    return fake_argv[0..1];
}

const Fx = struct {
    tmp: testing.TmpDir,
    root: [:0]u8,
    rt: Runtime,
    snap: core.Snapshot,

    fn init(fx: *Fx) !void {
        fx.tmp = testing.tmpDir(.{ .iterate = true });
        errdefer fx.tmp.cleanup();
        fx.root = try fx.tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
        errdefer testing.allocator.free(fx.root);
        fx.rt = try Runtime.init(testing.allocator, testing.io, fx.root, "scratch", "");
        fx.rt.lsp.enabled = true;
        fx.rt.syn.enabled = false;
        fx.rt.lsp.commands.set(.zig, fakeCommand());
        fx.snap = core.Snapshot.init(testing.allocator);
    }

    fn deinit(fx: *Fx) void {
        fx.snap.deinit();
        fx.rt.deinit();
        testing.allocator.free(fx.root);
        fx.tmp.cleanup();
    }

    fn put(fx: *Fx, name: []const u8, data: []const u8) !void {
        try fx.tmp.dir.writeFile(testing.io, .{ .sub_path = name, .data = data });
    }

    /// Opens `name` with this text, the caret at `at` (a byte offset), and waits until the server is ready for it.
    fn open(fx: *Fx, name: []const u8, text: []const u8, at: usize) !void {
        try fx.put(name, text);
        _ = try fx.rt.open(name);
        try fx.rt.run(.{ .move = .{ .to = at } });
        try fx.waitUntil("the server to be ready", ready);
    }

    fn ready(fx: *Fx) bool {
        return fx.rt.available(.hover);
    }

    fn hovering(fx: *Fx) bool {
        _ = fx.rt.snapshot(&fx.snap, 4, 0) catch return false;
        return fx.snap.hover_text.len > 0;
    }

    fn listOpen(fx: *Fx) bool {
        return fx.rt.ws.current().completionOpen();
    }

    fn waitUntil(fx: *Fx, what: []const u8, check: *const fn (*Fx) bool) !void {
        var tries: usize = 0;
        while (!check(fx)) : (tries += 1) {
            if (tries > 600) {
                std.debug.print("gave up waiting for {s}\n", .{what});
                return error.Timeout;
            }
            try fx.rt.poll();
            testing.io.sleep(.fromMilliseconds(10), .awake) catch {};
        }
    }

    /// Lets the runtime listen for a while (for something that should not happen).
    fn listen(fx: *Fx) !void {
        for (0..40) |_| {
            try fx.rt.poll();
            testing.io.sleep(.fromMilliseconds(10), .awake) catch {};
        }
    }

    fn currentName(fx: *Fx) []const u8 {
        return fx.rt.nameFor(fx.rt.currentPath() orelse "");
    }

    fn atPosition(fx: *Fx, line: usize, col: usize) !void {
        const p = fx.rt.ws.current().position();
        try testing.expectEqual(line, p.line);
        try testing.expectEqual(col, p.col);
    }
};

test "hover shows what the server says about the word under the caret, until the text or the caret changes" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.open("a.zig", "const x = value;\n", 12); // inside `value`
    try fx.rt.run(.hover);
    try fx.waitUntil("the hover text", Fx.hovering);
    try testing.expectEqualStrings("fn value\nhover 0:12", fx.snap.hover_text); // the fence lines are gone

    // typing clears it
    try fx.rt.run(.{ .insert = "e" });
    _ = try fx.rt.snapshot(&fx.snap, 4, 0);
    try testing.expectEqualStrings("", fx.snap.hover_text);

    // so does moving the caret
    try fx.rt.run(.hover);
    try fx.waitUntil("the hover text", Fx.hovering);
    try fx.rt.run(.{ .move = .left });
    _ = try fx.rt.snapshot(&fx.snap, 4, 0);
    try testing.expectEqualStrings("", fx.snap.hover_text);
}

test "hover where there is no word says there is nothing to say, and shows nothing" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.open("a.zig", "a   b\n", 2); // between the spaces
    try fx.rt.run(.hover);
    var note: ?[]const u8 = null;
    var tries: usize = 0;
    while (note == null and tries < 600) : (tries += 1) {
        try fx.rt.poll();
        note = fx.rt.takeNote();
        testing.io.sleep(.fromMilliseconds(10), .awake) catch {};
    }
    try testing.expect(note != null);
    try testing.expect(std.mem.indexOf(u8, note.?, "nothing") != null);
    _ = try fx.rt.snapshot(&fx.snap, 4, 0);
    try testing.expectEqualStrings("", fx.snap.hover_text);
    try testing.expectEqual(@as(?[]const u8, null), fx.rt.takeNote()); // said once
}

test "hover and definition are not available without a ready server" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try testing.expect(!fx.rt.available(.hover)); // the scratch buffer has no file
    try testing.expect(!fx.rt.available(.definition));
    try testing.expect(!fx.rt.available(.definition_back)); // nowhere to go back to
    try testing.expect(fx.rt.available(.auto_complete));
}

test "go to definition opens the file at the place, and going back returns to where it came from" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.put("b.zig", "l0\nl1\n    target\n");
    try fx.open("a.zig", "x\njump here\n", 4); // in `jump`, line 1, column 2
    try fx.rt.run(.definition);
    var tries: usize = 0;
    while (!std.mem.eql(u8, fx.currentName(), "b.zig")) : (tries += 1) {
        if (tries > 600) return error.Timeout;
        try fx.rt.poll();
        testing.io.sleep(.fromMilliseconds(10), .awake) catch {};
    }
    try fx.atPosition(2, 4); // the place the server named
    try testing.expect(fx.rt.available(.definition_back));

    try fx.rt.run(.definition_back);
    try testing.expectEqualStrings("a.zig", fx.currentName());
    try fx.atPosition(1, 2); // exactly where it was
    try testing.expect(!fx.rt.available(.definition_back)); // the stack is empty again
    try fx.rt.run(.definition_back); // and going back with nothing to go back to is harmless
    try testing.expectEqualStrings("a.zig", fx.currentName());
}

test "a name with no definition leaves the caret where it was and says so" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.open("a.zig", "const x = other;\n", 12);
    try fx.rt.run(.definition);
    var note: ?[]const u8 = null;
    var tries: usize = 0;
    while (note == null and tries < 600) : (tries += 1) {
        try fx.rt.poll();
        note = fx.rt.takeNote();
        testing.io.sleep(.fromMilliseconds(10), .awake) catch {};
    }
    try testing.expect(note != null);
    try testing.expect(std.mem.indexOf(u8, note.?, "no definition") != null);
    try testing.expectEqualStrings("a.zig", fx.currentName());
    try fx.atPosition(0, 12);
    try testing.expect(!fx.rt.available(.definition_back));
}

test "an answer for a text that has since changed is not shown or followed" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.put("b.zig", "l0\nl1\n    target\n");
    try fx.open("a.zig", "jump\n", 2);
    try fx.rt.run(.definition);
    try fx.rt.run(.{ .insert = "p" }); // typed before the answer comes
    try fx.listen();
    try testing.expectEqualStrings("a.zig", fx.currentName()); // not followed
    try fx.rt.run(.hover);
    try fx.rt.run(.{ .insert = "p" });
    try fx.listen();
    _ = try fx.rt.snapshot(&fx.snap, 4, 0);
    try testing.expectEqualStrings("", fx.snap.hover_text); // not shown
}

test "completion as you type is off at first, and the toggle switches it with a word of its own" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.open("a.zig", "", 0);
    try fx.rt.run(.{ .insert = "al" });
    try fx.listen();
    try testing.expect(!fx.listOpen()); // nobody asked

    try fx.rt.run(.auto_complete);
    const on = fx.rt.takeNote() orelse return error.NoNote;
    try testing.expect(std.mem.indexOf(u8, on, "on") != null);
    try fx.rt.run(.auto_complete);
    const off = fx.rt.takeNote() orelse return error.NoNote;
    try testing.expect(std.mem.indexOf(u8, off, "off") != null);
}

test "with completion as you type on, a word of two letters opens the list, one letter does not, and a dot opens it at once" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.open("a.zig", "", 0);
    try fx.rt.run(.auto_complete);
    _ = fx.rt.takeNote();

    try fx.rt.run(.{ .insert = "a" }); // one letter: too early
    try fx.listen();
    try testing.expect(!fx.listOpen());
    try fx.rt.run(.{ .insert = "l" });
    try fx.waitUntil("the completion list", Fx.listOpen);
    try testing.expectEqual(@as(usize, 2), fx.rt.ws.current().completion.shown.items.len); // alpha and alphabet narrow by `al`

    // typing on narrows it by itself and asks nothing more; Esc closes it
    try fx.rt.run(.{ .insert = "p" });
    try testing.expect(fx.listOpen());
    try fx.rt.run(.completion_dismiss);
    try testing.expect(!fx.listOpen());

    // a dot asks at once, with nothing typed after it (the whole list)
    try fx.rt.run(.{ .insert = " x." });
    try fx.waitUntil("the list after a dot", Fx.listOpen);
    try testing.expectEqual(@as(usize, 4), fx.rt.ws.current().completion.shown.items.len);

    // a space or a bracket asks nothing
    try fx.rt.run(.completion_dismiss);
    try fx.rt.run(.{ .insert = "(" });
    try fx.listen();
    try testing.expect(!fx.listOpen());
}

test "hover is asked for, not remembered: once the caret has moved away the text is gone, and coming back does not show it again" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.open("a.zig", "const x = value;\n", 12);
    try fx.rt.run(.hover);
    try fx.waitUntil("the hover text", Fx.hovering);

    try fx.rt.run(.{ .move = .left });
    _ = try fx.rt.snapshot(&fx.snap, 4, 0);
    try testing.expectEqualStrings("", fx.snap.hover_text);
    try fx.rt.run(.{ .move = .right }); // the very place it was asked at
    _ = try fx.rt.snapshot(&fx.snap, 4, 0);
    try testing.expectEqualStrings("", fx.snap.hover_text);

    // the same through a click-like jump to the other end and back, and across another snapshot
    try fx.rt.run(.{ .move = .line_end });
    _ = try fx.rt.snapshot(&fx.snap, 4, 0);
    try fx.rt.run(.{ .move = .{ .to = 12 } });
    _ = try fx.rt.snapshot(&fx.snap, 4, 0);
    try testing.expectEqualStrings("", fx.snap.hover_text);

    // asking again shows it again; once dismissed (`clearHover`) it is gone from the same place too, and asking again brings it back
    try fx.rt.run(.hover);
    try fx.waitUntil("the hover text", Fx.hovering);
    try testing.expectEqualStrings("fn value\nhover 0:12", fx.snap.hover_text);
    fx.rt.clearHover();
    _ = try fx.rt.snapshot(&fx.snap, 4, 0);
    try testing.expectEqualStrings("", fx.snap.hover_text);
    try fx.rt.run(.hover);
    try fx.waitUntil("the hover text", Fx.hovering);
    try testing.expectEqualStrings("fn value\nhover 0:12", fx.snap.hover_text);

    // and so does a hover shown before another buffer was current: switching away and back does not bring it back
    try fx.rt.run(.{ .buffer = .new });
    _ = try fx.rt.snapshot(&fx.snap, 4, 0);
    try testing.expectEqualStrings("", fx.snap.hover_text);
    try fx.rt.run(.{ .buffer = .previous });
    _ = try fx.rt.snapshot(&fx.snap, 4, 0);
    try testing.expectEqualStrings("", fx.snap.hover_text);
}
