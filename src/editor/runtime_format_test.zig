//! Format document through the runtime, against the fake language server: its formatter deletes the blanks at the end of every line (one edit per such
//! line, in the server's column units), answers an empty list for a text that is formatted, and an error for a text that holds the word NOFORMAT.
//! These tests are the specification; the implementation is `requestFormat` and the server loop in `runtime_lsp.zig`.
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

    fn init(fx: *Fx) !void {
        fx.tmp = testing.tmpDir(.{ .iterate = true });
        errdefer fx.tmp.cleanup();
        fx.root = try fx.tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
        errdefer testing.allocator.free(fx.root);
        fx.rt = try Runtime.init(testing.allocator, testing.io, fx.root, "scratch", "");
        fx.rt.lsp.enabled = true;
        fx.rt.syn.enabled = false;
        fx.rt.lsp.commands.set(.zig, fakeCommand());
    }

    fn deinit(fx: *Fx) void {
        fx.rt.deinit();
        testing.allocator.free(fx.root);
        fx.tmp.cleanup();
    }

    /// Opens `name` with this text, the caret at `at`, and waits until the server is ready for it.
    fn open(fx: *Fx, name: []const u8, text: []const u8, at: usize) !void {
        try fx.tmp.dir.writeFile(testing.io, .{ .sub_path = name, .data = text });
        _ = try fx.rt.open(name);
        try fx.rt.run(.{ .move = .{ .to = at } });
        var tries: usize = 0;
        while (!fx.rt.available(.format)) : (tries += 1) {
            if (tries > 600) return error.Timeout;
            try fx.rt.poll();
            testing.io.sleep(.fromMilliseconds(10), .awake) catch {};
        }
    }

    fn doc(fx: *Fx) ![]u8 {
        return fx.rt.documentText(testing.allocator);
    }

    /// Polls until the document is `want`, or gives up.
    fn waitDoc(fx: *Fx, want: []const u8) !void {
        var tries: usize = 0;
        while (tries < 600) : (tries += 1) {
            const got = try fx.doc();
            defer testing.allocator.free(got);
            if (std.mem.eql(u8, got, want)) return;
            try fx.rt.poll();
            testing.io.sleep(.fromMilliseconds(10), .awake) catch {};
        }
        const got = try fx.doc();
        defer testing.allocator.free(got);
        std.debug.print("the document is {any}, wanted {any}\n", .{ got, want });
        return error.Timeout;
    }

    /// Polls until a note comes (or gives up).
    fn waitNote(fx: *Fx) ![]const u8 {
        var tries: usize = 0;
        while (tries < 600) : (tries += 1) {
            try fx.rt.poll();
            if (fx.rt.takeNote()) |n| return n;
            testing.io.sleep(.fromMilliseconds(10), .awake) catch {};
        }
        return error.Timeout;
    }

    fn listen(fx: *Fx) !void {
        for (0..40) |_| {
            try fx.rt.poll();
            testing.io.sleep(.fromMilliseconds(10), .awake) catch {};
        }
    }
};

test "format is not available without a ready server" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try testing.expect(!fx.rt.available(.format)); // the scratch buffer has no file
    try fx.rt.run(.format); // and running it anyway is harmless
    try testing.expectEqual(@as(?[]const u8, null), fx.rt.takeNote());
}

test "format applies the server's edits in one undo step, and the caret keeps its place in the text" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    // the caret is at the start of "c" on the third line
    try fx.open("a.zig", "a  \nb \t\nc\n", 8);
    try fx.rt.run(.format);
    try fx.waitDoc("a\nb\nc\n");
    const p = fx.rt.ws.current().position();
    try testing.expectEqual(@as(usize, 2), p.line);
    try testing.expectEqual(@as(usize, 0), p.col);
    try testing.expect(fx.rt.ws.current().isDirty());
    try fx.rt.run(.undo); // one step for all the lines
    const back = try fx.doc();
    defer testing.allocator.free(back);
    try testing.expectEqualStrings("a  \nb \t\nc\n", back);
}

test "format counts the server's columns in its own units: a line with non-ASCII text before the blanks" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.open("a.zig", "caf\xc3\xa9 \xf0\x9f\x98\x80   \nx\n", 0); // é is one UTF-16 unit, the emoji two
    try fx.rt.run(.format);
    try fx.waitDoc("caf\xc3\xa9 \xf0\x9f\x98\x80\nx\n");
}

test "format of a text that is formatted changes nothing and says so" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.open("a.zig", "a\nb\n", 0);
    try fx.rt.run(.format);
    const note = try fx.waitNote();
    try testing.expect(std.mem.indexOf(u8, note, "already formatted") != null);
    try testing.expect(!fx.rt.ws.current().isDirty());
}

test "a server that cannot format is said so, and the text is left alone" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.open("a.zig", "NOFORMAT  \n", 0);
    try fx.rt.run(.format);
    const note = try fx.waitNote();
    try testing.expect(std.mem.indexOf(u8, note, "formatting is not supported") != null);
    const text = try fx.doc();
    defer testing.allocator.free(text);
    try testing.expectEqualStrings("NOFORMAT  \n", text);
    try testing.expect(!fx.rt.ws.current().isDirty());
}

test "an answer for a text that has changed since it was asked is not applied" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.open("a.zig", "a  \nb\n", 0);
    try fx.rt.run(.format);
    try fx.rt.run(.{ .insert = "Z" }); // typed before the answer is looked at
    try fx.listen();
    const text = try fx.doc();
    defer testing.allocator.free(text);
    try testing.expectEqualStrings("Za  \nb\n", text); // the stale edits would have cut the wrong bytes
    const note = fx.rt.takeNote() orelse return error.TestExpectedNote;
    try testing.expect(std.mem.indexOf(u8, note, "changed") != null);
}

test "format records and replays in a macro like any command" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.open("a.zig", "a \n", 0);
    try fx.rt.run(.record_start);
    try fx.rt.run(.format);
    try fx.rt.run(.record_stop);
    try fx.waitDoc("a\n");
}

// ---- format on save ----

fn readDisk(fx: *Fx, name: []const u8) ![]u8 {
    return fx.tmp.dir.readFileAlloc(testing.io, name, testing.allocator, .limited(1 << 16));
}

/// Polls until the file on disk is `want`.
fn waitDisk(fx: *Fx, name: []const u8, want: []const u8) !void {
    var tries: usize = 0;
    while (tries < 600) : (tries += 1) {
        const got = try readDisk(fx, name);
        defer testing.allocator.free(got);
        if (std.mem.eql(u8, got, want)) return;
        try fx.rt.poll();
        testing.io.sleep(.fromMilliseconds(10), .awake) catch {};
    }
    const got = try readDisk(fx, name);
    defer testing.allocator.free(got);
    std.debug.print("the file is {any}, wanted {any}\n", .{ got, want });
    return error.Timeout;
}

test "with format_on_save a save formats first and then writes the formatted text, and the buffer is clean" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    fx.rt.settings.format_on_save = true;
    try fx.open("a.zig", "a  \nb \t\nc\n", 0);
    try fx.rt.run(.{ .insert = "x" }); // dirty, so a save means something
    fx.rt.clearEvents();
    try fx.rt.run(.{ .file = .save });
    // the file on disk is still the old one: the save waits for the formatting
    const before = try readDisk(&fx, "a.zig");
    defer testing.allocator.free(before);
    try testing.expectEqualStrings("a  \nb \t\nc\n", before);
    try waitDisk(&fx, "a.zig", "xa\nb\nc\n");
    try testing.expect(!fx.rt.ws.current().isDirty());
    var saved: usize = 0;
    for (fx.rt.events()) |e| {
        if (e == .saved) saved += 1;
    }
    try testing.expectEqual(@as(usize, 1), saved);
    try fx.rt.run(.undo); // the formatting is one step
    const back = try fx.doc();
    defer testing.allocator.free(back);
    try testing.expectEqualStrings("xa  \nb \t\nc\n", back);
}

test "without format_on_save a save writes at once, as it always did" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.open("a.zig", "a  \n", 0);
    try fx.rt.run(.{ .insert = "x" });
    try fx.rt.run(.{ .file = .save });
    const disk = try readDisk(&fx, "a.zig");
    defer testing.allocator.free(disk);
    try testing.expectEqualStrings("xa  \n", disk);
}

test "format_on_save without a server for the file saves at once" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    fx.rt.lsp.enabled = false;
    fx.rt.settings.format_on_save = true;
    try fx.tmp.dir.writeFile(testing.io, .{ .sub_path = "a.zig", .data = "a  \n" });
    _ = try fx.rt.open("a.zig");
    try fx.rt.run(.{ .insert = "x" });
    try fx.rt.run(.{ .file = .save });
    const disk = try readDisk(&fx, "a.zig");
    defer testing.allocator.free(disk);
    try testing.expectEqualStrings("xa  \n", disk);
    try testing.expect(!fx.rt.ws.current().isDirty());
}

test "a server that cannot format does not stop the save" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    fx.rt.settings.format_on_save = true;
    try fx.open("a.zig", "NOFORMAT  \n", 0);
    try fx.rt.run(.{ .insert = "x" });
    try fx.rt.run(.{ .file = .save });
    try waitDisk(&fx, "a.zig", "xNOFORMAT  \n");
    try testing.expect(!fx.rt.ws.current().isDirty());
    const note = try fx.waitNote();
    try testing.expect(std.mem.indexOf(u8, note, "formatting is not supported") != null);
}

test "a text that is formatted is saved as it is" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    fx.rt.settings.format_on_save = true;
    try fx.open("a.zig", "a\n", 0);
    try fx.rt.run(.{ .insert = "x" });
    try fx.rt.run(.{ .file = .save });
    try waitDisk(&fx, "a.zig", "xa\n");
    try testing.expect(!fx.rt.ws.current().isDirty());
}

test "typing between the save and the formatted text stops the save, and says so" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    fx.rt.settings.format_on_save = true;
    try fx.open("a.zig", "a  \n", 0);
    try fx.rt.run(.{ .insert = "x" });
    try fx.rt.run(.{ .file = .save });
    try fx.rt.run(.{ .insert = "y" }); // before the answer is looked at
    try fx.listen();
    const disk = try readDisk(&fx, "a.zig");
    defer testing.allocator.free(disk);
    try testing.expectEqualStrings("a  \n", disk); // nothing written
    try testing.expect(fx.rt.ws.current().isDirty());
    const note = fx.rt.takeNote() orelse return error.TestExpectedNote;
    try testing.expect(std.mem.indexOf(u8, note, "not saved") != null);
}

test "a second save while one waits does not write twice" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    fx.rt.settings.format_on_save = true;
    try fx.open("a.zig", "a  \n", 0);
    try fx.rt.run(.{ .insert = "x" });
    fx.rt.clearEvents();
    try fx.rt.run(.{ .file = .save });
    try fx.rt.run(.{ .file = .save });
    try waitDisk(&fx, "a.zig", "xa\n");
    try fx.listen();
    var saved: usize = 0;
    for (fx.rt.events()) |e| {
        if (e == .saved) saved += 1;
    }
    try testing.expectEqual(@as(usize, 1), saved);
}

fn selectBytes(fx: *Fx, from: usize, to: usize) !void {
    try fx.rt.run(.{ .move = .{ .to = from } });
    try fx.rt.run(.{ .extend = .{ .to = to } });
}

test "format selection is available with a ready server and a selection that selects something, and not otherwise" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try testing.expect(!fx.rt.available(.format_selection)); // no file, no server
    try fx.open("a.zig", "a  \nb \t\nc  \n", 0);
    try testing.expect(fx.rt.available(.format));
    try testing.expect(!fx.rt.available(.format_selection)); // a caret only
    try selectBytes(&fx, 0, 3);
    try testing.expect(fx.rt.available(.format_selection));
    try fx.rt.run(.{ .move = .{ .to = 2 } });
    try testing.expect(!fx.rt.available(.format_selection)); // the selection is gone
    try fx.rt.run(.format_selection); // and running it anyway is harmless
    try testing.expectEqual(@as(?[]const u8, null), fx.rt.takeNote());
}

test "format selection formats the lines the selection touches and no others, in one undo step" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.open("a.zig", "a  \nb \t\nc  \nd  \n", 0);
    try selectBytes(&fx, 2, 6); // from inside line 1 to inside line 2 ("b \t")
    try fx.rt.run(.format_selection);
    try fx.waitDoc("a\nb\nc  \nd  \n");
    try testing.expect(fx.rt.ws.current().isDirty());
    try fx.rt.run(.undo);
    const back = try fx.doc();
    defer testing.allocator.free(back);
    try testing.expectEqualStrings("a  \nb \t\nc  \nd  \n", back);
}

test "format selection: a selection that ends at the start of a line does not include that line, and the other end of a backwards selection works" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.open("a.zig", "a  \nb \t\nc  \nd  \n", 0);
    try selectBytes(&fx, 0, 8); // lines 0 and 1, up to the start of line 2
    try fx.rt.run(.format_selection);
    try fx.waitDoc("a\nb\nc  \nd  \n");
    // now a backwards selection over the last two lines of "a\nb\nc  \nd  \n": c is bytes 4..7, d is 8..11
    try selectBytes(&fx, 10, 5);
    try fx.rt.run(.format_selection);
    try fx.waitDoc("a\nb\nc\nd\n");
}

test "format selection of lines that are formatted changes nothing and says so" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.open("a.zig", "a\nb  \n", 0);
    try selectBytes(&fx, 0, 1);
    try fx.rt.run(.format_selection);
    const note = try fx.waitNote();
    try testing.expectEqualStrings("already formatted", note);
    const got = try fx.doc();
    defer testing.allocator.free(got);
    try testing.expectEqualStrings("a\nb  \n", got);
}

test "a document with bytes that are not UTF-8 is not sent to the server; a valid one beside it still is" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.tmp.dir.writeFile(testing.io, .{ .sub_path = "bad.zig", .data = "a  \xff\n" });
    _ = (try fx.rt.open("bad.zig")) orelse return error.NotOpened;
    try fx.listen();
    try testing.expect(!fx.rt.available(.format)); // the server never got it: JSON cannot carry the byte
    try fx.rt.run(.format); // harmless
    try fx.rt.run(.{ .insert = "x" }); // and typing in it goes on without a message from the server side
    try fx.listen();
    try testing.expect(!fx.rt.available(.format));
    try fx.open("good.zig", "a  \n", 0); // waits until the server is ready for it
    try fx.rt.run(.format);
    try fx.waitDoc("a\n");
}
