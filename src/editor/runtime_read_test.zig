//! Reading a buffer by its id through the runtime: the accessors a peer that is not the user uses (`runtime_read.zig`). They change nothing: no caret, no
//! view, no current buffer, no undo step. These tests are the specification.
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
        fx.rt.syn.enabled = false;
    }

    fn deinit(fx: *Fx) void {
        fx.rt.deinit();
        testing.allocator.free(fx.root);
        fx.tmp.cleanup();
    }

    /// Writes the file and opens it; the new buffer is the current one.
    fn open(fx: *Fx, name: []const u8, data: []const u8) !core.BufferId {
        try fx.tmp.dir.writeFile(testing.io, .{ .sub_path = name, .data = data });
        return (try fx.rt.open(name)) orelse error.NotOpened;
    }

    fn info(fx: *Fx, id: core.BufferId) !core.BufferInfo {
        const list = try fx.rt.buffers(testing.allocator);
        defer testing.allocator.free(list);
        for (list) |b| if (b.id == id) return b;
        return error.NoSuchBuffer;
    }
};

// ---- the version and the size ----

test "buffers say their size in bytes and their text version, and the version moves with every change of the text and with nothing else" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const id = try fx.open("a.txt", "héllo\n"); // é is two bytes
    try testing.expectEqual(@as(usize, 7), (try fx.info(id)).bytes);
    const v0 = (try fx.info(id)).version;
    try testing.expectEqual(@as(?u64, v0), fx.rt.versionOf(id));

    // carets and the view are not the text
    try fx.rt.run(.{ .move = .{ .to = 3 } });
    try testing.expectEqual(v0, (try fx.info(id)).version);

    try fx.rt.run(.{ .insert = "x" });
    const v1 = (try fx.info(id)).version;
    try testing.expect(v1 > v0);
    try testing.expectEqual(@as(usize, 8), (try fx.info(id)).bytes);

    // an undo changes the text, so it is a new number, later than the edit's: the version is a counter and not a name for a text
    try fx.rt.run(.undo);
    const v2 = (try fx.info(id)).version;
    try testing.expect(v2 > v1);
    try fx.rt.run(.redo);
    const v3 = (try fx.info(id)).version;
    try testing.expect(v3 > v2);

    // saving does not change the text; a revert reads it again
    try fx.rt.run(.{ .file = .save });
    try testing.expectEqual(v3, (try fx.info(id)).version);
    try fx.rt.run(.{ .file = .revert });
    try testing.expect((try fx.info(id)).version > v3);
}

test "the version of a buffer that is not open is null" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try testing.expectEqual(@as(?u64, null), fx.rt.versionOf(@fromBackingInt(@intCast(9999))));
}

// ---- bytes ----

test "readBytes gives the range asked for, the version and the size, and clamps what is past the end" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const id = try fx.open("a.txt", "hello world\n");
    const v = fx.rt.versionOf(id).?;

    const mid = (try fx.rt.readBytes(testing.allocator, id, 6, 11)).?;
    defer testing.allocator.free(mid.text);
    try testing.expectEqualStrings("world", mid.text);
    try testing.expectEqual(@as(usize, 6), mid.start);
    try testing.expectEqual(@as(usize, 11), mid.end);
    try testing.expectEqual(v, mid.version);
    try testing.expectEqual(@as(usize, 12), mid.total_bytes);

    const tail = (try fx.rt.readBytes(testing.allocator, id, 6, 1_000_000)).?;
    defer testing.allocator.free(tail.text);
    try testing.expectEqualStrings("world\n", tail.text);
    try testing.expectEqual(@as(usize, 12), tail.end);

    const past = (try fx.rt.readBytes(testing.allocator, id, 500, 600)).?;
    defer testing.allocator.free(past.text);
    try testing.expectEqualStrings("", past.text);
    try testing.expectEqual(@as(usize, 12), past.start);
    try testing.expectEqual(@as(usize, 12), past.end);

    // an end before the start is an empty range, not a panic and not a swap
    const inverted = (try fx.rt.readBytes(testing.allocator, id, 8, 3)).?;
    defer testing.allocator.free(inverted.text);
    try testing.expectEqualStrings("", inverted.text);
    try testing.expectEqual(@as(usize, 8), inverted.start);
    try testing.expectEqual(@as(usize, 8), inverted.end);
}

test "readBytes of a buffer that is not open is null" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try testing.expectEqual(@as(?core.BufferText, null), try fx.rt.readBytes(testing.allocator, @fromBackingInt(@intCast(9999)), 0, 10));
}

test "readBytes gives bytes that are not UTF-8 as they are, and cuts inside a character without complaint" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const id = try fx.open("b.bin", "a\xff\xfeb\xc3\xa9");
    const all = (try fx.rt.readBytes(testing.allocator, id, 0, 100)).?;
    defer testing.allocator.free(all.text);
    try testing.expectEqualSlices(u8, "a\xff\xfeb\xc3\xa9", all.text);
    const half = (try fx.rt.readBytes(testing.allocator, id, 4, 5)).?; // the first byte of é
    defer testing.allocator.free(half.text);
    try testing.expectEqualSlices(u8, "\xc3", half.text);
}

test "reading a buffer by id changes nothing: not the current buffer, the carets, the version or the undo history" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const first = try fx.open("a.txt", "first\n");
    _ = try fx.open("b.txt", "second\n"); // the current buffer now
    try fx.rt.run(.{ .move = .{ .to = 3 } });
    const before = fx.rt.selections()[0];
    const v_first = fx.rt.versionOf(first).?;

    const got = (try fx.rt.readBytes(testing.allocator, first, 0, 5)).?;
    defer testing.allocator.free(got.text);
    try testing.expectEqualStrings("first", got.text);
    const span = fx.rt.lineSpan(first, 0, 1).?;
    try testing.expectEqual(@as(usize, 0), span.start);
    _ = fx.rt.positionOf(first, 3).?;
    const diags = (try fx.rt.diagnosticsOf(testing.allocator, first)).?;
    testing.allocator.free(diags);

    const list = try fx.rt.buffers(testing.allocator);
    defer testing.allocator.free(list);
    for (list) |b| try testing.expectEqual(b.id != first, b.current);
    try testing.expectEqual(before.anchor, fx.rt.selections()[0].anchor);
    try testing.expectEqual(before.head, fx.rt.selections()[0].head);
    try testing.expectEqual(v_first, fx.rt.versionOf(first).?);
    try testing.expect(!fx.rt.available(.undo)); // nothing was typed anywhere
}

// ---- lines ----

test "lineSpan is the bytes of some whole lines, with their newlines, and clamps at the end of the text" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const id = try fx.open("a.txt", "one\ntwo\nthree\n"); // four lines: the last is the empty one after the final newline
    const two = fx.rt.lineSpan(id, 1, 2).?;
    try testing.expectEqual(@as(usize, 4), two.start);
    try testing.expectEqual(@as(usize, 14), two.end);
    try testing.expectEqual(@as(usize, 1), two.from);
    try testing.expectEqual(@as(usize, 3), two.to);
    try testing.expectEqual(@as(usize, 4), two.total_lines);

    const over = fx.rt.lineSpan(id, 2, 100).?;
    try testing.expectEqual(@as(usize, 8), over.start);
    try testing.expectEqual(@as(usize, 14), over.end);
    try testing.expectEqual(@as(usize, 4), over.to); // up to and with the empty last line

    const none = fx.rt.lineSpan(id, 100, 3).?;
    try testing.expectEqual(@as(usize, 14), none.start);
    try testing.expectEqual(@as(usize, 14), none.end);
    try testing.expectEqual(@as(usize, 4), none.from);
    try testing.expectEqual(@as(usize, 4), none.to);

    const zero = fx.rt.lineSpan(id, 1, 0).?;
    try testing.expectEqual(@as(usize, 4), zero.start);
    try testing.expectEqual(@as(usize, 4), zero.end);

    try testing.expectEqual(@as(?core.LineSpan, null), fx.rt.lineSpan(@fromBackingInt(@intCast(9999)), 0, 1));
}

test "lineSpan of a text with no final newline ends at the end of the last line" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const id = try fx.open("a.txt", "one\ntwo");
    const last = fx.rt.lineSpan(id, 1, 5).?;
    try testing.expectEqual(@as(usize, 4), last.start);
    try testing.expectEqual(@as(usize, 7), last.end);
    try testing.expectEqual(@as(usize, 2), last.to);
    try testing.expectEqual(@as(usize, 2), last.total_lines);
}

test "positionOf counts the column in bytes, and clamps an offset past the end" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const id = try fx.open("a.txt", "aé\nbc\n"); // a, é (two bytes), newline, b, c, newline
    try testing.expectEqual(core.TextPosition{ .line = 0, .col = 0 }, fx.rt.positionOf(id, 0).?);
    try testing.expectEqual(core.TextPosition{ .line = 0, .col = 3 }, fx.rt.positionOf(id, 3).?); // after é: 3 bytes, 2 characters
    try testing.expectEqual(core.TextPosition{ .line = 1, .col = 0 }, fx.rt.positionOf(id, 4).?);
    try testing.expectEqual(core.TextPosition{ .line = 1, .col = 2 }, fx.rt.positionOf(id, 6).?);
    try testing.expectEqual(core.TextPosition{ .line = 2, .col = 0 }, fx.rt.positionOf(id, 1000).?);
    try testing.expectEqual(@as(?core.TextPosition, null), fx.rt.positionOf(@fromBackingInt(@intCast(9999)), 0));
}

// ---- diagnostics ----

fn pollUntilDiagnostics(fx: *Fx, id: core.BufferId, want: usize) !void {
    var tries: usize = 0;
    while (tries < 600) : (tries += 1) {
        try fx.rt.poll();
        const got = (try fx.rt.diagnosticsOf(testing.allocator, id)).?;
        const n = got.len;
        testing.allocator.free(got);
        if (n == want) return;
        testing.io.sleep(.fromMilliseconds(10), .awake) catch {};
    }
    return error.Timeout;
}

test "diagnosticsOf gives what the language server said, by buffer, with severity, range and message; and the ranges follow typing" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    fx.rt.lsp.enabled = true;
    fx.rt.lsp.commands.set(.zig, fakeCommand());
    const quiet = try fx.open("quiet.zig", "const x = 1;\n");
    const id = try fx.open("a.zig", "const x = 1;\nconst y = ERROR; // WARN\n");
    try pollUntilDiagnostics(&fx, id, 2);

    const got = (try fx.rt.diagnosticsOf(testing.allocator, id)).?;
    defer testing.allocator.free(got);
    try testing.expectEqual(@as(usize, 2), got.len);
    try testing.expectEqual(core.DiagnosticSeverity.err, got[0].severity);
    try testing.expectEqual(@as(usize, 23), got[0].start); // ERROR, on the second line
    try testing.expectEqual(@as(usize, 28), got[0].end);
    try testing.expectEqualStrings("fake error: found ERROR", got[0].message);
    try testing.expectEqual(core.DiagnosticSeverity.warning, got[1].severity);
    try testing.expectEqualStrings("fake warning: found WARN", got[1].message);
    try testing.expect(got[0].start < got[1].start); // in the order of their ranges

    // the other buffer has none, and asking about it from here does not need it to be current
    const none = (try fx.rt.diagnosticsOf(testing.allocator, quiet)).?;
    defer testing.allocator.free(none);
    try testing.expectEqual(@as(usize, 0), none.len);
    try testing.expectEqual(@as(?[]core.DiagnosticItem, null), try fx.rt.diagnosticsOf(testing.allocator, @fromBackingInt(@intCast(9999))));

    // typing before them moves them at once (the server's word for the new text comes after a pause)
    try fx.rt.run(.{ .move = .{ .to = 0 } });
    try fx.rt.run(.{ .insert = "// " });
    const moved = (try fx.rt.diagnosticsOf(testing.allocator, id)).?;
    defer testing.allocator.free(moved);
    try testing.expectEqual(@as(usize, 2), moved.len);
    try testing.expectEqual(@as(usize, 26), moved[0].start);
    try testing.expectEqual(@as(usize, 31), moved[0].end);
}

test "diagnosticsOf is empty when no language server runs" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const id = try fx.open("a.zig", "const y = ERROR;\n");
    const got = (try fx.rt.diagnosticsOf(testing.allocator, id)).?;
    defer testing.allocator.free(got);
    try testing.expectEqual(@as(usize, 0), got.len);
}
