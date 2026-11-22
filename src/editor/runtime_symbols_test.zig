//! Document symbols through the runtime, against the fake language server. The fake answers `textDocument/documentSymbol` with hierarchical `DocumentSymbol`s
//! (as zls does): a line that starts, after blanks, with `fn NAME` is a Function (kind 12) and one that starts with `const NAME` a Constant (kind 14); `NAME` is the
//! identifier after the keyword, `range` is the whole line and `selectionRange` is the name. A symbol on a line that starts with blanks is a CHILD of the closest
//! earlier symbol on a line without them. (The fake is `tests/fake_lsp.zig`: a part of this unit, the specification is this paragraph.) These tests are the
//! specification; the implementation is `requestSymbols` and `takeSymbols` in `runtime_lsp.zig`, `Session.requestSymbols` in `src/lsp/session.zig`.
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
        var tries: usize = 0;
        while (!fx.rt.available(.symbols)) : (tries += 1) {
            if (tries > 600) return error.Timeout;
            try fx.rt.poll();
            testing.io.sleep(.fromMilliseconds(10), .awake) catch {};
        }
    }

    fn waitHits(fx: *Fx) !core.SearchHits {
        var tries: usize = 0;
        while (tries < 600) : (tries += 1) {
            try fx.rt.poll();
            if (fx.rt.takeSymbols()) |h| return h;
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
};

test "symbols are not available without a ready server" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try testing.expect(!fx.rt.available(.symbols));
    try fx.rt.run(.symbols); // harmless
    try testing.expect(fx.rt.takeSymbols() == null);
}

test "the symbols of a file: one hit each, in the order of the text, children after their parent, with the kind word and the name" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.open(
        "a.zig",
        "const std = 1;\nfn main() void {}\n    fn inner() void {}\nfn last() void {}\n",
    );
    try fx.rt.run(.symbols);
    const hits = try fx.waitHits();
    defer Runtime.freeHits(testing.allocator, hits);
    try testing.expect(!hits.truncated);
    try testing.expectEqual(@as(usize, 4), hits.items.len);
    const want = [_]struct { line: usize, col: usize, text: []const u8 }{
        .{ .line = 0, .col = 6, .text = "const std" },
        .{ .line = 1, .col = 3, .text = "fn main" },
        .{ .line = 2, .col = 7, .text = "fn inner" }, // the child comes right after its parent: depth first, which is the order of the text
        .{ .line = 3, .col = 3, .text = "fn last" },
    };
    for (want, hits.items) |w, h| {
        try testing.expectEqualStrings("a.zig", h.path);
        try testing.expectEqual(w.line, h.line);
        try testing.expectEqual(w.col, h.col); // where the name is, not where the line starts
        try testing.expectEqualStrings(w.text, h.text);
    }
}

test "a file with no symbols says so in a note, and no list comes" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.open("a.zig", "// nothing here\n");
    try fx.rt.run(.symbols);
    try testing.expectEqualStrings("no symbols found", try fx.waitNote());
    try testing.expect(fx.rt.takeSymbols() == null);
}

test "a newer request replaces one in flight: one list comes, not two" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.open("a.zig", "fn one() void {}\n");
    try fx.rt.run(.symbols);
    try fx.rt.run(.symbols); // replaces the first: one list comes, not two
    const hits = try fx.waitHits();
    Runtime.freeHits(testing.allocator, hits);
    for (0..20) |_| {
        try fx.rt.poll();
        testing.io.sleep(.fromMilliseconds(10), .awake) catch {};
    }
    try testing.expect(fx.rt.takeSymbols() == null);
}
