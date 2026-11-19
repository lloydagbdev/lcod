//! Rename through the runtime, against the fake language server: it renames every whole-word occurrence, in the document asked about, of the word at the caret
//! (null where there is no word, the error "invalid name" for a new name with a space), and the word `shared` also in `b.zig` next to the document (the tests write
//! it, `shared()` at line 0, column 0). These tests are the specification; the implementation is `requestRename`, the server loop and `wordAtCaret` in `runtime_lsp.zig`.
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

    fn put(fx: *Fx, name: []const u8, text: []const u8) !void {
        try fx.tmp.dir.writeFile(testing.io, .{ .sub_path = name, .data = text });
    }

    fn open(fx: *Fx, name: []const u8, text: []const u8, at: usize) !void {
        try fx.put(name, text);
        _ = try fx.rt.open(name);
        try fx.rt.run(.{ .move = .{ .to = at } });
        var tries: usize = 0;
        while (!fx.rt.available(.{ .rename = "x" })) : (tries += 1) {
            if (tries > 600) return error.Timeout;
            try fx.rt.poll();
            testing.io.sleep(.fromMilliseconds(10), .awake) catch {};
        }
    }

    fn doc(fx: *Fx) ![]u8 {
        return fx.rt.documentText(testing.allocator);
    }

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

    fn currentName(fx: *Fx) []const u8 {
        return fx.rt.nameFor(fx.rt.currentPath() orelse "");
    }
};

test "rename is not available without a ready server, and running it anyway is harmless" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try testing.expect(!fx.rt.available(.{ .rename = "x" }));
    try fx.rt.run(.{ .rename = "x" });
    try testing.expectEqual(@as(?[]const u8, null), fx.rt.takeNote());
}

test "rename changes every occurrence in one undo step, and says how many" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.open("a.zig", "foo bar foo\nfoo\nfoobar\n", 1);
    try fx.rt.run(.{ .rename = "baz" });
    try fx.waitDoc("baz bar baz\nbaz\nfoobar\n");
    const note = try fx.waitNote();
    try testing.expect(std.mem.indexOf(u8, note, "renamed 3 places in 1 file") != null);
    try fx.rt.run(.undo);
    const back = try fx.doc();
    defer testing.allocator.free(back);
    try testing.expectEqualStrings("foo bar foo\nfoo\nfoobar\n", back);
}

test "rename counts the server's columns in its own units" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.open("a.zig", "\xf0\x9f\x98\x80 foo foo\n", 6);
    try fx.rt.run(.{ .rename = "x" });
    try fx.waitDoc("\xf0\x9f\x98\x80 x x\n");
}

test "rename in another file opens it, edits it, leaves it unsaved, and keeps the current buffer" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.put("b.zig", "shared();\n");
    try fx.open("a.zig", "const shared = 1;\n", 8);
    try fx.rt.run(.{ .rename = "common" });
    try fx.waitDoc("const common = 1;\n");
    try testing.expectEqualStrings("a.zig", fx.currentName()); // the buffer it was asked in is still the one shown
    const note = try fx.waitNote();
    try testing.expect(std.mem.indexOf(u8, note, "renamed 2 places in 2 files") != null);
    try testing.expect(std.mem.indexOf(u8, note, "unsaved") != null);
    // the other file: edited in its buffer, not on disk
    _ = try fx.rt.open("b.zig");
    const other = try fx.doc();
    defer testing.allocator.free(other);
    try testing.expectEqualStrings("common();\n", other);
    try testing.expect(fx.rt.ws.current().isDirty());
    const disk = try fx.tmp.dir.readFileAlloc(testing.io, "b.zig", testing.allocator, .limited(1 << 12));
    defer testing.allocator.free(disk);
    try testing.expectEqualStrings("shared();\n", disk);
}

test "a name the server refuses is said so and nothing changes" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.open("a.zig", "foo foo\n", 1);
    try fx.rt.run(.{ .rename = "not a name" });
    const note = try fx.waitNote();
    try testing.expect(std.mem.indexOf(u8, note, "invalid name") != null);
    const text = try fx.doc();
    defer testing.allocator.free(text);
    try testing.expectEqualStrings("foo foo\n", text);
    try testing.expect(!fx.rt.ws.current().isDirty());
}

test "nothing under the caret to rename says so" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.open("a.zig", "a   b\n", 2);
    try fx.rt.run(.{ .rename = "x" });
    const note = try fx.waitNote();
    try testing.expect(std.mem.indexOf(u8, note, "nothing to rename") != null);
}

test "an answer for a text that has changed since it was asked is not applied" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.open("a.zig", "foo foo\n", 1);
    try fx.rt.run(.{ .rename = "bar" });
    try fx.rt.run(.{ .insert = "Z" });
    try fx.listen();
    const text = try fx.doc();
    defer testing.allocator.free(text);
    try testing.expectEqualStrings("fZoo foo\n", text);
    const note = fx.rt.takeNote() orelse return error.TestExpectedNote;
    try testing.expect(std.mem.indexOf(u8, note, "changed") != null);
}

test "the word at the caret: inside it, at its end, next to a space, around non-ASCII text, and with several carets" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.put("a.txt", "let caf\xc3\xa9_1 = x;  \n");
    _ = try fx.rt.open("a.txt");
    const cases = [_]struct { at: usize, want: ?[]const u8 }{
        .{ .at = 0, .want = "let" }, // at the start of a word
        .{ .at = 5, .want = "caf\xc3\xa9_1" }, // inside
        .{ .at = 11, .want = "caf\xc3\xa9_1" }, // right after it
        .{ .at = 12, .want = null }, // between a space and `=`
        .{ .at = 20, .want = null }, // among the trailing blanks
    };
    for (cases) |c| {
        try fx.rt.run(.{ .move = .{ .to = c.at } });
        const got = try fx.rt.wordAtCaret(testing.allocator);
        defer if (got) |g| testing.allocator.free(g);
        if (c.want) |w| {
            try testing.expect(got != null);
            try testing.expectEqualStrings(w, got.?);
        } else try testing.expect(got == null);
    }
    try fx.rt.run(.select_all);
    try testing.expect((try fx.rt.wordAtCaret(testing.allocator)) == null); // a selection is not a caret
}
