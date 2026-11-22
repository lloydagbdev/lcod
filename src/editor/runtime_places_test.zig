//! Type definition, implementations and workspace symbols through the runtime, against the fake language server (`tests/fake_lsp.zig`: a part of this unit; the
//! specification of what it answers is this paragraph):
//! - `textDocument/typeDefinition` of the word `jump` is a place in `b.zig` next to the document, at line 3, column 1 (`definition` of it is line 2, column 4); of any other word, null.
//! - `textDocument/implementation` of a word W is every occurrence of the word `W_impl` in the document asked about (as `references` answers: one place each, in the text's order).
//! - `workspace/symbol` with the query Q answers, as flat `SymbolInformation` (kind 12, `location` with the uri and the range of the name), every line that starts with `fn NAME`,
//!   in every document the server was told about (opened), documents in the order of their uris, lines in the order of the text, when NAME contains Q (ignoring case); an empty
//!   Q answers none (null).
//! These tests are the specification; the implementations are in `runtime_lsp.zig` and `src/lsp/session.zig`.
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

    /// Opens `name` with `text` and waits until the server is ready for it; the caret is at `at`.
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

    fn waitNote(fx: *Fx) ![]const u8 {
        var tries: usize = 0;
        while (tries < 600) : (tries += 1) {
            try fx.rt.poll();
            if (fx.rt.takeNote()) |n| return n;
            testing.io.sleep(.fromMilliseconds(10), .awake) catch {};
        }
        return error.Timeout;
    }

    fn waitImplementations(fx: *Fx) !core.SearchHits {
        var tries: usize = 0;
        while (tries < 600) : (tries += 1) {
            try fx.rt.poll();
            if (fx.rt.takeImplementations()) |h| return h;
            testing.io.sleep(.fromMilliseconds(10), .awake) catch {};
        }
        return error.Timeout;
    }

    fn waitWorkspaceSymbols(fx: *Fx) !core.SearchHits {
        var tries: usize = 0;
        while (tries < 600) : (tries += 1) {
            try fx.rt.poll();
            if (fx.rt.takeWorkspaceSymbols()) |h| return h;
            testing.io.sleep(.fromMilliseconds(10), .awake) catch {};
        }
        return error.Timeout;
    }

    fn currentName(fx: *Fx) []const u8 {
        const p = fx.rt.currentPath() orelse return "";
        return std.fs.path.basename(p);
    }
};

test "none of the three is available or does anything without a ready server" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try testing.expect(!fx.rt.available(.type_definition));
    try testing.expect(!fx.rt.available(.implementations));
    try testing.expect(!fx.rt.available(.{ .workspace_symbols = "x" }));
    try fx.rt.run(.type_definition); // harmless
    try fx.rt.run(.implementations);
    try fx.rt.run(.{ .workspace_symbols = "x" });
    try testing.expect(fx.rt.takeImplementations() == null);
    try testing.expect(fx.rt.takeWorkspaceSymbols() == null);
}

test "go to type definition opens the file at the place, and going back returns; a name with none says so" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.tmp.dir.writeFile(testing.io, .{ .sub_path = "b.zig", .data = "l0\nl1\nl2\n  target\n" });
    try fx.open("a.zig", "x\njump here\nother\n", 4); // in `jump`, line 1, column 2
    try fx.rt.run(.type_definition);
    var tries: usize = 0;
    while (!std.mem.eql(u8, fx.currentName(), "b.zig")) : (tries += 1) {
        if (tries > 600) return error.Timeout;
        try fx.rt.poll();
        testing.io.sleep(.fromMilliseconds(10), .awake) catch {};
    }
    var snap = core.Snapshot.init(testing.allocator);
    defer snap.deinit();
    _ = try fx.rt.snapshot(&snap, 4, 0);
    try testing.expectEqual(@as(usize, 3), snap.position.line);
    try testing.expectEqual(@as(usize, 1), snap.position.col);
    try fx.rt.run(.definition_back);
    try testing.expectEqualStrings("a.zig", fx.currentName());

    try fx.rt.run(.{ .move = .{ .to_line_col = .{ .line = 2, .col = 1 } } }); // in `other`: the fake knows no type for it
    try fx.rt.run(.type_definition);
    try testing.expect(std.mem.indexOf(u8, try fx.waitNote(), "no type definition") != null);
    try testing.expectEqualStrings("a.zig", fx.currentName());
}

test "implementations: one place per occurrence of NAME_impl, in the order of the text; none is a note" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.open("a.zig", "foo foo_impl\n  foo_impl\nbar\n", 1); // in the first `foo`
    try fx.rt.run(.implementations);
    {
        const hits = try fx.waitImplementations();
        defer Runtime.freeHits(testing.allocator, hits);
        try testing.expectEqual(@as(usize, 2), hits.items.len);
        try testing.expectEqualStrings("a.zig", hits.items[0].path);
        try testing.expectEqual(@as(usize, 0), hits.items[0].line);
        try testing.expectEqual(@as(usize, 4), hits.items[0].col);
        try testing.expectEqualStrings("foo foo_impl", hits.items[0].text);
        try testing.expectEqual(@as(usize, 1), hits.items[1].line);
        try testing.expectEqual(@as(usize, 2), hits.items[1].col);
    }
    try fx.rt.run(.{ .move = .{ .to_line_col = .{ .line = 2, .col = 1 } } }); // `bar` has no implementation
    try fx.rt.run(.implementations);
    try testing.expectEqualStrings("no implementations found", try fx.waitNote());
}

test "workspace symbols: the symbols of every file the server knows that match the text, each in its own file; none is a note; an empty text does nothing" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.open("b.zig", "fn alphabet() void {}\nconst x = 1;\n", 0);
    try fx.open("a.zig", "fn alpha() void {}\nfn beta() void {}\n", 0);
    try fx.rt.run(.{ .workspace_symbols = "ALPHA" }); // ignoring case
    {
        const hits = try fx.waitWorkspaceSymbols();
        defer Runtime.freeHits(testing.allocator, hits);
        try testing.expect(!hits.truncated);
        try testing.expectEqual(@as(usize, 2), hits.items.len);
        try testing.expectEqualStrings("a.zig", hits.items[0].path); // documents in the order of their uris
        try testing.expectEqual(@as(usize, 0), hits.items[0].line);
        try testing.expectEqual(@as(usize, 3), hits.items[0].col);
        try testing.expectEqualStrings("fn alpha", hits.items[0].text);
        try testing.expectEqualStrings("b.zig", hits.items[1].path); // the symbol's own file, not the current one
        try testing.expectEqualStrings("fn alphabet", hits.items[1].text);
    }
    try fx.rt.run(.{ .workspace_symbols = "zzz" });
    try testing.expectEqualStrings("no symbols found", try fx.waitNote());
    try fx.rt.run(.{ .workspace_symbols = "" });
    for (0..20) |_| {
        try fx.rt.poll();
        testing.io.sleep(.fromMilliseconds(10), .awake) catch {};
    }
    try testing.expect(fx.rt.takeWorkspaceSymbols() == null);
    try testing.expect(fx.rt.takeNote() == null);
}
