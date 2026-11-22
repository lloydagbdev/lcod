//! A file with no extension is coloured, and gets its language server, by the `#!` line it starts with (`syntax.langFor`): the runtime reads the first line of such a buffer
//! on every service round, so a shebang typed or deleted changes the language at once. These tests are the specification.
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
    snap: core.Snapshot,

    fn init(fx: *Fx) !void {
        fx.tmp = testing.tmpDir(.{ .iterate = true });
        errdefer fx.tmp.cleanup();
        fx.root = try fx.tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
        errdefer testing.allocator.free(fx.root);
        fx.rt = try Runtime.init(testing.allocator, testing.io, fx.root, "scratch", "");
        errdefer fx.rt.deinit();
        fx.snap = core.Snapshot.init(testing.allocator);
    }

    fn deinit(fx: *Fx) void {
        fx.snap.deinit();
        fx.rt.deinit();
        testing.allocator.free(fx.root);
        fx.tmp.cleanup();
    }

    fn open(fx: *Fx, name: []const u8, text: []const u8) !void {
        try fx.tmp.dir.writeFile(testing.io, .{ .sub_path = name, .data = text });
        _ = try fx.rt.open(name);
    }

    /// The syntax class that starts at byte `start` of row `row` (null for none), after a snapshot.
    fn classAt(fx: *Fx, row: usize, start: usize) !?core.SyntaxClass {
        _ = try fx.rt.snapshot(&fx.snap, 10, 0);
        for (fx.snap.rows()[row].decorations) |d| {
            if (d.kind == .syntax and d.start == start) return d.class;
        }
        return null;
    }
};

test "a file with no extension and a python shebang is coloured as python; typing the shebang away takes the colours off" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.open("deploy", "#!/usr/bin/env python3\nx = 42  # hi\n");
    try testing.expectEqual(@as(?core.SyntaxClass, .number), try fx.classAt(1, 4)); // 42
    try testing.expectEqual(@as(?core.SyntaxClass, .comment), try fx.classAt(1, 8)); // # hi

    try fx.rt.run(.{ .move = .{ .to = 0 } });
    try fx.rt.run(.{ .insert = "x" }); // "x#!/usr/bin/env python3": not a shebang any more
    try testing.expectEqual(@as(?core.SyntaxClass, null), try fx.classAt(1, 4));
}

test "a shebang typed into a plain file makes it a script; a file with an extension that says nothing stays plain" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.open("run", "if true; then echo hi; fi\n");
    try testing.expectEqual(@as(?core.SyntaxClass, null), try fx.classAt(0, 0));
    try fx.rt.run(.{ .move = .{ .to = 0 } });
    try fx.rt.run(.{ .insert = "#!/bin/sh\n" });
    try testing.expectEqual(@as(?core.SyntaxClass, .keyword), try fx.classAt(1, 0)); // if

    try fx.open("notes.txt", "#!/bin/sh\nif true; then echo hi; fi\n");
    try testing.expectEqual(@as(?core.SyntaxClass, null), try fx.classAt(1, 0));
}

test "a buffer with no file has no shebang language, and a very long first line is no trouble" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.rt.run(.{ .insert = "#!/usr/bin/env python3\nx = 42\n" });
    try testing.expectEqual(@as(?core.SyntaxClass, null), try fx.classAt(1, 4));

    const long = try testing.allocator.alloc(u8, 200_000);
    defer testing.allocator.free(long);
    @memset(long, 'x');
    try fx.open("big", long);
    _ = try fx.rt.snapshot(&fx.snap, 10, 0);
}

test "the language server of the shebang's language is started for the script" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    fx.rt.lsp.enabled = true;
    fx.rt.lsp.commands.set(.python, fakeCommand());
    try fx.open("tool", "#!/usr/bin/env python3\nx = 1\n");
    var tries: usize = 0;
    while (fx.rt.lsp.docs.items.len == 0) : (tries += 1) {
        if (tries > 300) return error.Timeout;
        try fx.rt.poll();
        testing.io.sleep(.fromMilliseconds(10), .awake) catch {};
    }
    try testing.expectEqual(syntax.Lang.python, fx.rt.lsp.docs.items[0].lang);
}
