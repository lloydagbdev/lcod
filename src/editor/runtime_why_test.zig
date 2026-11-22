//! Why a language server failed, and where it runs from, in the health data: what the server said on its standard error before it died, the path of the program that ran, and how many
//! more of that name are behind it on the `PATH`. These tests are the specification.
const std = @import("std");
const builtin = @import("builtin");
const syntax = @import("syntax");
const core = @import("root.zig");

const testing = std.testing;
const Runtime = core.Runtime;

const Fx = struct {
    tmp: testing.TmpDir,
    root: [:0]u8,
    rt: Runtime,
    arena: std.heap.ArenaAllocator,
    env: std.process.Environ.Map,

    fn init(fx: *Fx) !void {
        fx.tmp = testing.tmpDir(.{ .iterate = true });
        errdefer fx.tmp.cleanup();
        fx.root = try fx.tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
        errdefer testing.allocator.free(fx.root);
        fx.rt = try Runtime.init(testing.allocator, testing.io, fx.root, "scratch", "");
        errdefer fx.rt.deinit();
        fx.rt.syn.enabled = false;
        fx.arena = .init(testing.allocator);
        fx.env = std.process.Environ.Map.init(testing.allocator);
    }

    fn deinit(fx: *Fx) void {
        fx.env.deinit();
        fx.arena.deinit();
        fx.rt.deinit();
        testing.allocator.free(fx.root);
        fx.tmp.cleanup();
    }

    /// An executable script `name` in the folder `dir` of the root (made if needed).
    fn script(fx: *Fx, dir: []const u8, name: []const u8, body: []const u8) !void {
        try fx.tmp.dir.createDirPath(testing.io, dir);
        const sub = try std.fmt.allocPrint(testing.allocator, "{s}/{s}", .{ dir, name });
        defer testing.allocator.free(sub);
        try fx.tmp.dir.writeFile(testing.io, .{ .sub_path = sub, .data = body, .flags = .{ .permissions = .fromMode(0o755) } });
    }

    fn health(fx: *Fx, lang: syntax.Lang) !core.LanguageHealth {
        const all = try fx.rt.languageHealth(testing.allocator);
        defer testing.allocator.free(all);
        return all[@backingInt(lang)];
    }
};

const bad_server = "#!/bin/sh\necho \"ModuleNotFoundError: No module named 'pyright'\" >&2\necho 'second line' >&2\nexit 1\n";

test "a server that dies at once: failed, and its first line of standard error says why; the path it ran from and a second copy behind it" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.script("first", "badserver", bad_server);
    try fx.script("second", "badserver", "#!/bin/sh\nexit 0\n");
    const path = try std.fmt.allocPrint(testing.allocator, "{s}/first:{s}/second", .{ fx.root, fx.root });
    defer testing.allocator.free(path);
    try fx.env.put("PATH", path);
    try fx.env.put("FUGON_LSP_PYTHON", "badserver --stdio");
    try fx.rt.configureServers(fx.arena.allocator(), &fx.env);

    // before anything is opened: nothing has been tried, so nothing has been said, but the program is located
    const before = try fx.health(.python);
    try testing.expectEqual(core.ServerState.not_started, before.state);
    try testing.expectEqualStrings("", before.said);
    const want = try std.fmt.allocPrint(testing.allocator, "{s}/first/badserver", .{fx.root});
    defer testing.allocator.free(want);
    try testing.expectEqualStrings(want, before.path);
    try testing.expectEqual(@as(usize, 1), before.also_on_path);

    try fx.tmp.dir.writeFile(testing.io, .{ .sub_path = "a.py", .data = "x = 1\n" });
    _ = try fx.rt.open("a.py");
    var tries: usize = 0;
    var h = try fx.health(.python);
    while (h.state != .failed) : (tries += 1) {
        if (tries > 600) return error.Timeout;
        try fx.rt.poll();
        testing.io.sleep(.fromMilliseconds(10), .awake) catch {};
        h = try fx.health(.python);
    }
    try testing.expectEqualStrings("ModuleNotFoundError: No module named 'pyright'", h.said); // the first line only, no newline
    try testing.expectEqualStrings(want, h.path);
    try testing.expectEqual(@as(usize, 1), h.also_on_path);
}

test "what a server said is one line of at most said_max bytes with no control bytes" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.script("bin", "noisy", "#!/bin/sh\nprintf '\\033[31mred\\033[0m \\r' >&2\nhead -c 500 /dev/zero | tr '\\\\0' 'x' >&2\nexit 1\n");
    const bin = try std.fmt.allocPrint(testing.allocator, "{s}/bin", .{fx.root});
    defer testing.allocator.free(bin);
    try fx.env.put("PATH", bin);
    try fx.env.put("FUGON_LSP_PYTHON", "noisy");
    try fx.rt.configureServers(fx.arena.allocator(), &fx.env);
    try fx.tmp.dir.writeFile(testing.io, .{ .sub_path = "a.py", .data = "x = 1\n" });
    _ = try fx.rt.open("a.py");
    var tries: usize = 0;
    var h = try fx.health(.python);
    while (h.state != .failed) : (tries += 1) {
        if (tries > 600) return error.Timeout;
        try fx.rt.poll();
        testing.io.sleep(.fromMilliseconds(10), .awake) catch {};
        h = try fx.health(.python);
    }
    try testing.expect(h.said.len > 0 and h.said.len <= core.said_max);
    for (h.said) |c| try testing.expect(c >= 0x20 and c != 0x7f); // escapes and the carriage return are shown as `?`
    try testing.expect(std.mem.startsWith(u8, h.said, "?[31mred?[0m"));
}

test "a program that is not there says nothing and has no path; one that was never started has no words" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.env.put("PATH", "/no/such/dir");
    try fx.env.put("FUGON_LSP_PYTHON", "no-such-server-xyz");
    try fx.rt.configureServers(fx.arena.allocator(), &fx.env);
    try fx.tmp.dir.writeFile(testing.io, .{ .sub_path = "a.py", .data = "x = 1\n" });
    _ = try fx.rt.open("a.py");
    var tries: usize = 0;
    var h = try fx.health(.python);
    while (h.state != .failed) : (tries += 1) {
        if (tries > 600) return error.Timeout;
        try fx.rt.poll();
        testing.io.sleep(.fromMilliseconds(10), .awake) catch {};
        h = try fx.health(.python);
    }
    try testing.expectEqualStrings("", h.said);
    try testing.expectEqualStrings("", h.path);
    try testing.expectEqual(@as(usize, 0), h.also_on_path);
    try testing.expectEqualStrings("", (try fx.health(.rust)).said);
}
