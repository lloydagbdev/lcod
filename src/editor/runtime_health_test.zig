//! `Runtime.languageHealth` and `Runtime.toolHealth`: what the list of languages is built from. These tests are the specification; nothing here starts a process
//! except the fake language server, and nothing is asked of the real programs on the machine (the `PATH` is the test's own).
const std = @import("std");
const builtin = @import("builtin");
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

    /// An executable file `name` in a folder `bin` of the test's root, and `PATH` pointing at that folder alone.
    fn programs(fx: *Fx, names: []const []const u8) !void {
        try fx.tmp.dir.createDirPath(testing.io, "bin");
        for (names) |name| {
            const sub = try std.fmt.allocPrint(testing.allocator, "bin/{s}", .{name});
            defer testing.allocator.free(sub);
            try fx.tmp.dir.writeFile(testing.io, .{ .sub_path = sub, .data = "#!/bin/sh\n", .flags = .{ .permissions = .fromMode(0o755) } });
        }
        const bin = try std.fs.path.join(testing.allocator, &.{ fx.root, "bin" });
        defer testing.allocator.free(bin);
        try fx.env.put("PATH", bin);
    }

    fn health(fx: *Fx, lang: syntax.Lang) !core.LanguageHealth {
        const all = try fx.rt.languageHealth(testing.allocator);
        defer testing.allocator.free(all);
        return all[@backingInt(lang)];
    }

    fn open(fx: *Fx, name: []const u8, text: []const u8) !void {
        try fx.tmp.dir.writeFile(testing.io, .{ .sub_path = name, .data = text });
        _ = try fx.rt.open(name);
    }
};

test "one row per language of the table, in its order, with the title, the variable, the extensions and the hint" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const all = try fx.rt.languageHealth(testing.allocator);
    defer testing.allocator.free(all);
    try testing.expectEqual(syntax.table.len, all.len);
    for (syntax.table, all) |row, h| {
        try testing.expectEqualStrings(row.title, h.title);
        try testing.expectEqualStrings(row.hint, h.hint);
        try testing.expectEqual(row.extensions.len, h.extensions.len);
        try testing.expect(h.syntax); // every grammar of the table is in the build (the test "every grammar loads" says its query compiles)
    }
    inline for (std.enums.values(syntax.Lang), 0..) |lang, i| try testing.expectEqualStrings(syntax.serverEnvName(lang), all[i].variable);
    try testing.expectEqualStrings("C#", (try fx.health(.c_sharp)).title);
}

test "the state: no command is none, a command with servers on is not started, with servers off it is disabled" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    fx.rt.lsp.enabled = true;
    try testing.expectEqual(core.ServerState.none, (try fx.health(.sql)).state);
    try testing.expectEqual(core.ServerState.not_started, (try fx.health(.python)).state);
    try testing.expectEqualStrings("pyright-langserver", (try fx.health(.python)).command[0]);
    try testing.expectEqual(core.CommandSource.table, (try fx.health(.python)).source);
    fx.rt.lsp.enabled = false;
    try testing.expectEqual(core.ServerState.disabled, (try fx.health(.python)).state);
    try testing.expectEqual(core.ServerState.none, (try fx.health(.sql)).state); // highlighting only, whatever the switch says
    try testing.expectEqual(@as(?bool, null), (try fx.health(.sql)).found);
}

test "found: a program on the PATH the host gave is found, another is not; the environment's command says where it came from; without a PATH nothing is told" {
    if (builtin.os.tag == .windows) return error.SkipZigTest; // the spawn tries the extensions itself
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try testing.expectEqual(@as(?bool, null), (try fx.health(.python)).found); // `configureServers` has not been told a PATH

    try fx.programs(&.{"fakepy"});
    try fx.env.put("FUGON_LSP_PYTHON", "fakepy --x");
    try fx.env.put("FUGON_LSP_RUST", "no-such-program-xyz");
    try fx.env.put("FUGON_LSP_SQL", "fakepy"); // a language with no server by default, given one
    try fx.rt.configureServers(fx.arena.allocator(), &fx.env);

    const py = try fx.health(.python);
    try testing.expectEqual(@as(?bool, true), py.found);
    try testing.expectEqual(core.CommandSource.environment, py.source);
    try testing.expectEqual(@as(usize, 2), py.command.len);
    try testing.expectEqualStrings("fakepy", py.command[0]);
    try testing.expectEqualStrings("--x", py.command[1]);

    const rust = try fx.health(.rust);
    try testing.expectEqual(@as(?bool, false), rust.found);
    try testing.expectEqual(core.CommandSource.environment, rust.source);
    // the table's own command, `zls`, is not in the test's PATH
    const zig = try fx.health(.zig);
    try testing.expectEqual(@as(?bool, false), zig.found);
    try testing.expectEqual(core.CommandSource.table, zig.source);
    // a language the environment gave a command is no longer highlighting-only
    const sql = try fx.health(.sql);
    try testing.expectEqual(@as(?bool, true), sql.found);
    try testing.expectEqual(core.ServerState.not_started, sql.state);
    // a language with no command: nothing to find
    try testing.expectEqual(@as(?bool, null), (try fx.health(.json)).found);
}

test "a program given as a path is checked as it is" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.programs(&.{"fakepy"});
    const abs = try std.fmt.allocPrint(testing.allocator, "{s}/bin/fakepy", .{fx.root});
    defer testing.allocator.free(abs);
    try fx.env.put("FUGON_LSP_PYTHON", abs);
    try fx.env.put("FUGON_LSP_RUST", "/no/such/dir/rust-analyzer");
    try fx.rt.configureServers(fx.arena.allocator(), &fx.env);
    try testing.expectEqual(@as(?bool, true), (try fx.health(.python)).found);
    try testing.expectEqual(@as(?bool, false), (try fx.health(.rust)).found);
}

test "a running server shows what it advertised, a program that cannot be started is failed, and the open files of a language are counted" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    fx.rt.lsp.enabled = true;
    fx.rt.lsp.commands.set(.zig, fakeCommand());
    fx.rt.lsp.commands.set(.c, &.{"/no/such/dir/clangd-xyz"});
    try testing.expectEqual(@as(usize, 0), (try fx.health(.zig)).open_buffers);

    try fx.open("a.zig", "const a = 1;\n");
    try fx.open("b.zig", "const b = 2;\n");
    try fx.open("x.c", "int x;\n");
    try fx.open("notes.txt", "plain\n");

    var tries: usize = 0;
    var h = try fx.health(.zig);
    while (h.state != .running or !h.features.hover) : (tries += 1) {
        if (tries > 600) return error.Timeout;
        try fx.rt.poll();
        testing.io.sleep(.fromMilliseconds(10), .awake) catch {};
        h = try fx.health(.zig);
    }
    try testing.expectEqual(@as(usize, 2), h.open_buffers);
    try testing.expect(h.features.completion and h.features.hover and h.features.definition and h.features.references);
    try testing.expect(h.features.formatting and h.features.symbols);
    try testing.expect(!h.features.rename); // advertised as false
    try testing.expect(!h.features.range_formatting and !h.features.workspace_symbols and !h.features.implementations and !h.features.type_definition); // not advertised

    const c = try fx.health(.c);
    try testing.expectEqual(@as(usize, 1), c.open_buffers);
    try testing.expectEqual(core.ServerState.failed, c.state);
    try testing.expect(!c.features.completion); // nothing was advertised: it never answered
}

test "toolHealth: the switches, the debugger's command and whether it and git are found" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.programs(&.{ "fakedap", "git" });
    try fx.env.put("FUGON_DAP", "fakedap --port 1");
    try fx.rt.configureServers(fx.arena.allocator(), &fx.env);
    fx.rt.vcs.enabled = true;
    var t = fx.rt.toolHealth();
    try testing.expect(t.servers_enabled and t.debugger_enabled and t.git_enabled);
    try testing.expectEqual(@as(usize, 3), t.debugger_command.len); // the line is split at spaces: `fakedap`, `--port`, `1`
    try testing.expectEqualStrings("fakedap", t.debugger_command[0]);
    try testing.expectEqual(@as(?bool, true), t.debugger_found);
    try testing.expectEqual(@as(?bool, true), t.git_found);

    var env2 = std.process.Environ.Map.init(testing.allocator);
    defer env2.deinit();
    try env2.put("PATH", "/no/such/dir");
    try env2.put("FUGON_NO_LSP", "1");
    try env2.put("FUGON_NO_DAP", "1");
    try fx.rt.configureServers(fx.arena.allocator(), &env2);
    fx.rt.vcs.enabled = false;
    t = fx.rt.toolHealth();
    try testing.expect(!t.servers_enabled and !t.debugger_enabled and !t.git_enabled);

    _ = env2.swapRemove("FUGON_NO_DAP");
    try fx.rt.configureServers(fx.arena.allocator(), &env2);
    fx.rt.vcs.enabled = true;
    t = fx.rt.toolHealth();
    try testing.expectEqual(@as(?bool, false), t.git_found); // `/no/such/dir` has no git
    try testing.expectEqual(@as(?bool, false), t.debugger_found); // nor the default adapter
}
