//! The diagnostics list through the runtime, against the fake language server (an error where a text first says `ERROR`, a warning where it says `WARN`).
//! These tests are the specification; the implementation is `runtime_diagnostics.zig`.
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

    fn open(fx: *Fx, name: []const u8, text: []const u8) !void {
        try fx.tmp.dir.writeFile(testing.io, .{ .sub_path = name, .data = text });
        _ = try fx.rt.open(name);
    }

    /// Polls until the list has `n` hits (the servers answer on their own time), then returns it (free with `Runtime.freeHits`).
    fn waitHits(fx: *Fx, n: usize) !core.SearchHits {
        var tries: usize = 0;
        while (tries < 600) : (tries += 1) {
            try fx.rt.poll();
            const hits = try fx.rt.diagnosticHits(testing.allocator);
            if (hits.items.len == n) return hits;
            Runtime.freeHits(testing.allocator, hits);
            testing.io.sleep(.fromMilliseconds(10), .awake) catch {};
        }
        return error.Timeout;
    }
};

test "no server and no diagnostics: an empty list, not an error" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    fx.rt.lsp.enabled = false;
    try fx.open("a.zig", "const x = ERROR;\n");
    const hits = try fx.rt.diagnosticHits(testing.allocator);
    defer Runtime.freeHits(testing.allocator, hits);
    try testing.expectEqual(@as(usize, 0), hits.items.len);
    try testing.expect(!hits.truncated);
}

test "the diagnostics of every open file are listed, errors first, then by path and position, with the severity word and the message" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.open("a.zig", "ok\n  WARN here\n"); // a warning on line 2, column 3 (0-based: line 1, col 2)
    try fx.open("b.zig", "x\nyy ERROR z\n"); // an error on line 2 (0-based 1), column 4 (0-based 3)
    const hits = try fx.waitHits(2);
    defer Runtime.freeHits(testing.allocator, hits);
    try testing.expect(!hits.truncated);
    try testing.expectEqualStrings("b.zig", hits.items[0].path); // the error comes first although its file is second
    try testing.expectEqual(@as(usize, 1), hits.items[0].line);
    try testing.expectEqual(@as(usize, 3), hits.items[0].col);
    try testing.expectEqualStrings("error: fake error: found ERROR", hits.items[0].text);
    try testing.expectEqualStrings("a.zig", hits.items[1].path);
    try testing.expectEqual(@as(usize, 1), hits.items[1].line);
    try testing.expectEqual(@as(usize, 2), hits.items[1].col);
    try testing.expectEqualStrings("warning: fake warning: found WARN", hits.items[1].text);
}

test "a diagnostic that goes away leaves the list" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.open("a.zig", "const y = ERROR;\n");
    {
        const hits = try fx.waitHits(1);
        Runtime.freeHits(testing.allocator, hits);
    }
    try fx.rt.run(.{ .move = .{ .to = 10 } });
    for (0..5) |_| try fx.rt.run(.delete_forward); // ERROR out of the text
    const hits = try fx.waitHits(0);
    Runtime.freeHits(testing.allocator, hits);
}
