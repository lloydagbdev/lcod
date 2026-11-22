//! Fixes found by the review of the syntax layer (2026-11-22): the language server follows a save-as, a parser that cannot load is not retried on every round, and the
//! `FUGON_LSP_*` values are read sensibly. These tests are the specification.
const std = @import("std");
const syntax = @import("syntax");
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
    arena: std.heap.ArenaAllocator,

    fn init(fx: *Fx) !void {
        fx.tmp = testing.tmpDir(.{ .iterate = true });
        errdefer fx.tmp.cleanup();
        fx.root = try fx.tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
        errdefer testing.allocator.free(fx.root);
        fx.rt = try Runtime.init(testing.allocator, testing.io, fx.root, "scratch", "");
        errdefer fx.rt.deinit();
        fx.arena = .init(testing.allocator);
    }

    fn deinit(fx: *Fx) void {
        fx.arena.deinit();
        fx.rt.deinit();
        testing.allocator.free(fx.root);
        fx.tmp.cleanup();
    }

    fn open(fx: *Fx, name: []const u8, text: []const u8) !void {
        try fx.tmp.dir.writeFile(testing.io, .{ .sub_path = name, .data = text });
        _ = try fx.rt.open(name);
    }

    fn pollFor(fx: *Fx, comptime pred: fn (*Fx) bool) !void {
        var tries: usize = 0;
        while (!pred(fx)) : (tries += 1) {
            if (tries > 400) return error.Timeout;
            try fx.rt.poll();
            testing.io.sleep(.fromMilliseconds(10), .awake) catch {};
        }
    }

    fn hasDocNamed(fx: *Fx, comptime name: []const u8) bool {
        if (fx.rt.lsp.docs.items.len != 1) return false;
        return std.mem.endsWith(u8, fx.rt.lsp.docs.items[0].uri, "/" ++ name);
    }

    fn hasA(fx: *Fx) bool {
        return hasDocNamed(fx, "a.zig");
    }

    fn hasB(fx: *Fx) bool {
        return hasDocNamed(fx, "b.zig");
    }
};

test "save as to a path of the same language: the language server hears of the new file, not the old one" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    fx.rt.lsp.enabled = true;
    fx.rt.syn.enabled = false;
    fx.rt.lsp.commands.set(.zig, fakeCommand());
    try fx.open("a.zig", "const a = 1;\n");
    try fx.pollFor(Fx.hasA);
    try fx.rt.run(.{ .file = .{ .save_as = "b.zig" } });
    try fx.pollFor(Fx.hasB); // one document, and it is the new file (the old one was closed)
    try testing.expectEqual(@as(usize, 1), fx.rt.lsp.docs.items.len);
}

test "a parser that cannot be made is tried once, not on every round" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    fx.rt.syn.fail_init = .zig;
    try fx.open("a.zig", "const a = 1;\n");
    var i: usize = 0;
    while (i < 6) : (i += 1) try fx.rt.poll();
    try testing.expectEqual(@as(usize, 1), fx.rt.syn.init_attempts);
    try fx.open("b.zig", "const b = 1;\n"); // another file of the language: the language is known to fail
    i = 0;
    while (i < 3) : (i += 1) try fx.rt.poll();
    try testing.expectEqual(@as(usize, 1), fx.rt.syn.init_attempts);
    // other languages are not affected
    try fx.open("c.py", "x = 1\n");
    try fx.rt.poll();
    try testing.expectEqual(@as(usize, 2), fx.rt.syn.init_attempts);
}

test "FUGON_LSP_<NAME>: empty or only blanks keeps the default; spaces and tabs separate the words" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    try env.put("FUGON_LSP_ZIG", "");
    try env.put("FUGON_LSP_C", "  \t ");
    try env.put("FUGON_LSP_PYTHON", "\tmy-pyright\t--stdio  --x");
    try env.put("FUGON_LSP_RUST", "ra\n");
    try fx.rt.configureServers(fx.arena.allocator(), &env);
    try testing.expectEqualStrings("zls", fx.rt.lsp.commands.get(.zig).?[0]);
    try testing.expectEqualStrings("clangd", fx.rt.lsp.commands.get(.c).?[0]);
    const py = fx.rt.lsp.commands.get(.python).?;
    try testing.expectEqual(@as(usize, 3), py.len);
    try testing.expectEqualStrings("my-pyright", py[0]);
    try testing.expectEqualStrings("--stdio", py[1]);
    try testing.expectEqualStrings("--x", py[2]);
    const rust = fx.rt.lsp.commands.get(.rust).?;
    try testing.expectEqual(@as(usize, 1), rust.len);
    try testing.expectEqualStrings("ra", rust[0]); // a trailing newline is not part of the program's name
}
