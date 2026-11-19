//! Find references through the runtime, against the fake language server: it answers every whole-word occurrence, in the document asked about, of the word at the
//! caret (null where there is no word). These tests are the specification; the implementation is `requestReferences`, the server loop and `takeReferences` in
//! `runtime_lsp.zig`.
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

    fn open(fx: *Fx, name: []const u8, text: []const u8, at: usize) !void {
        try fx.tmp.dir.writeFile(testing.io, .{ .sub_path = name, .data = text });
        _ = try fx.rt.open(name);
        try fx.rt.run(.{ .move = .{ .to = at } });
        var tries: usize = 0;
        while (!fx.rt.available(.references)) : (tries += 1) {
            if (tries > 600) return error.Timeout;
            try fx.rt.poll();
            testing.io.sleep(.fromMilliseconds(10), .awake) catch {};
        }
    }

    /// Polls until the list of places is there, and returns it (free with `Runtime.freeHits`).
    fn waitHits(fx: *Fx) !core.SearchHits {
        var tries: usize = 0;
        while (tries < 600) : (tries += 1) {
            try fx.rt.poll();
            if (fx.rt.takeReferences()) |h| return h;
            testing.io.sleep(.fromMilliseconds(10), .awake) catch {};
        }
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
};

test "references are not available without a ready server" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try testing.expect(!fx.rt.available(.references));
    try fx.rt.run(.references); // harmless
    try testing.expect(fx.rt.takeReferences() == null);
}

test "the places of a name: one per occurrence, in the server's order, with the path, the line, the column and the line's text" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.open("a.zig", "foo bar foo\n    foo\nfoobar\n", 1); // in the first `foo`
    try fx.rt.run(.references);
    const hits = try fx.waitHits();
    defer Runtime.freeHits(testing.allocator, hits);
    try testing.expect(!hits.truncated);
    try testing.expectEqual(@as(usize, 3), hits.items.len);
    try testing.expectEqualStrings("a.zig", hits.items[0].path);
    try testing.expectEqual(@as(usize, 0), hits.items[0].line);
    try testing.expectEqual(@as(usize, 0), hits.items[0].col);
    try testing.expectEqualStrings("foo bar foo", hits.items[0].text);
    try testing.expectEqual(@as(usize, 0), hits.items[1].line);
    try testing.expectEqual(@as(usize, 8), hits.items[1].col);
    try testing.expectEqualStrings("foo bar foo", hits.items[1].text);
    try testing.expectEqual(@as(usize, 1), hits.items[2].line);
    try testing.expectEqual(@as(usize, 4), hits.items[2].col);
    try testing.expectEqualStrings("foo", hits.items[2].text); // without its leading blanks, as in search in files
    try testing.expect(fx.rt.takeReferences() == null); // handed out once
}

test "the column is in codepoints, whatever units the server counts in" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.open("a.zig", "\xf0\x9f\x98\x80 foo foo\n", 6); // after the emoji (two UTF-16 units, one codepoint), in the first `foo`
    try fx.rt.run(.references);
    const hits = try fx.waitHits();
    defer Runtime.freeHits(testing.allocator, hits);
    try testing.expectEqual(@as(usize, 2), hits.items.len);
    try testing.expectEqual(@as(usize, 2), hits.items[0].col);
    try testing.expectEqual(@as(usize, 6), hits.items[1].col);
}

test "no name under the caret: no list, and a note" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.open("a.zig", "a   b\n", 2);
    try fx.rt.run(.references);
    const note = try fx.waitNote();
    try testing.expect(std.mem.indexOf(u8, note, "no references") != null);
    try testing.expect(fx.rt.takeReferences() == null);
}

test "an answer for a text that has changed since it was asked is dropped" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.open("a.zig", "foo foo\n", 1);
    try fx.rt.run(.references);
    try fx.rt.run(.{ .insert = "x" });
    try fx.listen();
    try testing.expect(fx.rt.takeReferences() == null);
}

test "a list not taken is freed with the runtime, and a newer request replaces the older" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.open("a.zig", "foo foo\nbar\n", 1);
    try fx.rt.run(.references);
    try fx.rt.run(.{ .move = .{ .to = 8 } });
    try fx.rt.run(.references); // `bar`: the first request is superseded
    const hits = try fx.waitHits();
    defer Runtime.freeHits(testing.allocator, hits);
    try testing.expectEqual(@as(usize, 1), hits.items.len);
    try testing.expectEqual(@as(usize, 1), hits.items[0].line);
    try fx.rt.run(.{ .move = .{ .to = 1 } });
    try fx.rt.run(.references);
    try fx.listen(); // the answer arrives and nobody takes it: the testing allocator checks the free at deinit
}
