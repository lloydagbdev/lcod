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
