//! The debugger's launch configurations through the runtime: `.lcod/launch.zon` (several configurations, a default, the one used last), the data the launch picker is built from,
//! the default configuration of a language (made on demand: written, or run from memory), what `F5` does when there is no file (`launch_default`), and which adapter starts.
//! Against the fake adapter (`tests/fake_dap.zig`). These tests are the specification.
const std = @import("std");
const builtin = @import("builtin");
const syntax = @import("syntax");
const dap = @import("dap");
const core = @import("root.zig");
const test_options = @import("test_options");

const testing = std.testing;
const Runtime = core.Runtime;

var fake_path_buf: [std.fs.max_path_bytes]u8 = undefined;
var fake_argv: [1][]const u8 = undefined;

fn fakeCommand() []const []const u8 {
    const n = std.Io.Dir.cwd().realPathFile(testing.io, test_options.fake_dap, &fake_path_buf) catch @panic("the fake debug adapter is not built");
    fake_argv[0] = fake_path_buf[0..n];
    return fake_argv[0..1];
}

const eight_lines = "l1\nl2\nl3\nl4\nl5\nl6\nl7\nl8\n";

const two_configs =
    \\.{
    \\    .configurations = .{
    \\        .{ .name = "py", .language = "python", .program = "${file}" },
    \\        .{ .name = "main", .language = "zig", .program = "${workspaceFolder}/prog" },
    \\        .{ .name = "any", .program = "/bin/true" },
    \\    },
    \\}
;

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
        fx.rt.lsp.enabled = false;
        fx.rt.syn.enabled = false;
        fx.rt.dap.enabled = true;
        fx.rt.dap.command = fakeCommand();
        fx.rt.dap.command_from_env = true; // the fake adapter stands in for LCOD_DAP: it replaces every adapter, the language's included
        fx.snap = core.Snapshot.init(testing.allocator);
    }

    fn deinit(fx: *Fx) void {
        fx.snap.deinit();
        fx.rt.deinit();
        testing.allocator.free(fx.root);
        fx.tmp.cleanup();
    }

    fn put(fx: *Fx, name: []const u8, data: []const u8) !void {
        if (std.fs.path.dirname(name)) |d| try fx.tmp.dir.createDirPath(testing.io, d);
        try fx.tmp.dir.writeFile(testing.io, .{ .sub_path = name, .data = data });
    }

    fn open(fx: *Fx, name: []const u8) !void {
        try fx.put(name, eight_lines);
        _ = try fx.rt.open(name);
    }

    fn breakpoint(fx: *Fx, line: usize) !void {
        try fx.rt.run(.{ .move = .{ .to_line_cell = .{ .line = line - 1, .cell = 0 } } });
        try fx.rt.run(.debug_breakpoint);
    }

    fn view(fx: *Fx) !void {
        fx.snap.version = 0;
        _ = try fx.rt.snapshot(&fx.snap, 8, 0);
    }

    fn message(fx: *Fx) ![]const u8 {
        try fx.view();
        return fx.snap.debug_message;
    }

    fn expectMessage(fx: *Fx, needle: []const u8) !void {
        const m = try fx.message();
        if (std.mem.indexOf(u8, m, needle) == null) {
            std.debug.print("the message is \"{s}\", wanted \"{s}\" in it\n", .{ m, needle });
            return error.WrongMessage;
        }
    }

    fn waitFor(fx: *Fx, want: core.DebugState) !void {
        var tries: usize = 0;
        while (true) : (tries += 1) {
            try fx.view();
            if (fx.snap.debug_state == want) return;
            if (tries > 800) {
                std.debug.print("gave up waiting for {s}; it is {s}: {s}\n", .{ @tagName(want), @tagName(fx.snap.debug_state), fx.snap.debug_message });
                return error.Timeout;
            }
            try fx.rt.poll();
            testing.io.sleep(.fromMilliseconds(10), .awake) catch {};
        }
    }

    fn exists(fx: *Fx, sub: []const u8) bool {
        fx.tmp.dir.access(testing.io, sub, .{}) catch return false;
        return true;
    }

    fn read(fx: *Fx, sub: []const u8) ![]u8 {
        return fx.tmp.dir.readFileAlloc(testing.io, sub, testing.allocator, .limited(1 << 20));
    }
};

test "the launch list: not there, bad, and the configurations with the current language's first" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    {
        var l = try fx.rt.launchList(testing.allocator);
        defer l.deinit(testing.allocator);
        try testing.expect(!l.present);
        try testing.expectEqual(@as(usize, 0), l.entries.len);
        try testing.expectEqual(@as(usize, 0), l.problem.len);
    }
    try fx.put(".lcod/launch.zon", ".{ not zon");
    {
        var l = try fx.rt.launchList(testing.allocator);
        defer l.deinit(testing.allocator);
        try testing.expect(l.present);
        try testing.expect(std.mem.startsWith(u8, l.problem, "launch.zon:"));
        try testing.expectEqual(@as(usize, 0), l.entries.len);
    }
    try fx.put(".lcod/launch.zon", two_configs);
    try fx.open("a.zig");
    {
        var l = try fx.rt.launchList(testing.allocator);
        defer l.deinit(testing.allocator);
        try testing.expect(l.present and l.problem.len == 0);
        try testing.expectEqualStrings("zig", l.language);
        try testing.expectEqual(@as(usize, 3), l.entries.len);
        // the zig one first, then the others in the file's order; `index` says where each is in the file
        try testing.expectEqualStrings("main", l.entries[0].name);
        try testing.expectEqual(@as(usize, 1), l.entries[0].index);
        try testing.expectEqualStrings("zig", l.entries[0].language);
        try testing.expectEqualStrings("${workspaceFolder}/prog", l.entries[0].program);
        try testing.expectEqualStrings("py", l.entries[1].name);
        try testing.expectEqual(@as(usize, 0), l.entries[1].index);
        try testing.expectEqualStrings("any", l.entries[2].name);
        try testing.expectEqual(@as(usize, 2), l.entries[2].index);
        try testing.expect(l.can_default); // Zig has a built-in default
    }
    try fx.open("b.py");
    {
        var l = try fx.rt.launchList(testing.allocator);
        defer l.deinit(testing.allocator);
        try testing.expectEqualStrings("py", l.entries[0].name);
        try testing.expectEqualStrings("python", l.language);
        try testing.expect(l.can_default); // the current file, with debugpy
    }
}

test "what F5 does: with no file or no choice the picker; the only configuration, the default, or the last one run, starts" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.open("a.zig");
    try testing.expectEqual(core.LaunchPlan.pick, try fx.rt.launchPlan(testing.allocator)); // no file
    try fx.put(".lcod/launch.zon", ".{ .configurations = .{ .{ .program = \"/bin/true\" } } }");
    try testing.expectEqual(core.LaunchPlan.start_default, try fx.rt.launchPlan(testing.allocator)); // the only one
    try fx.put(".lcod/launch.zon", two_configs);
    try testing.expectEqual(core.LaunchPlan.pick, try fx.rt.launchPlan(testing.allocator)); // several and none named
    try fx.put(".lcod/launch.zon", ".{ .default = \"any\", .configurations = .{ .{ .name = \"a\", .program = \"p\" }, .{ .name = \"any\", .program = \"/bin/true\" } } }");
    try testing.expectEqual(core.LaunchPlan.start_default, try fx.rt.launchPlan(testing.allocator));
    {
        var l = try fx.rt.launchList(testing.allocator);
        defer l.deinit(testing.allocator);
        try testing.expectEqualStrings("any", l.entries[l.default_entry.?].name);
        try testing.expect(l.last_entry == null);
    }
    // run the first (index 0) by choice: it becomes the last, and F5 would run it again
    try fx.breakpoint(3);
    try fx.rt.run(.{ .debug_start_with = 0 });
    try fx.waitFor(.stopped);
    try fx.rt.run(.debug_stop);
    try testing.expectEqual(core.LaunchPlan.start_last, try fx.rt.launchPlan(testing.allocator));
    {
        var l = try fx.rt.launchList(testing.allocator);
        defer l.deinit(testing.allocator);
        try testing.expectEqualStrings("a", l.entries[l.last_entry.?].name);
    }
    // a file that went bad: nothing to start
    try fx.put(".lcod/launch.zon", ".{ not zon");
    try testing.expectEqual(core.LaunchPlan.pick, try fx.rt.launchPlan(testing.allocator));
}

test "starting a configuration by index runs it; an index the file does not have says so; F5 with a default runs it" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.put(".lcod/launch.zon", ".{ .default = \"second\", .configurations = .{ .{ .name = \"first\", .program = \"${workspaceFolder}/one\" }, .{ .name = \"second\", .program = \"${workspaceFolder}/two\" } } }");
    try fx.open("a.zig");
    try fx.breakpoint(3);
    try fx.rt.run(.{ .debug_start_with = 7 });
    try fx.expectMessage("no launch configuration 7");
    try testing.expect(fx.rt.dap.client == null);
    try testing.expect(fx.rt.available(.{ .debug_start_with = 0 }));
    try fx.rt.run(.debug_start); // F5: the default
    try fx.waitFor(.stopped);
    try testing.expect(!fx.rt.available(.{ .debug_start_with = 1 })); // one session at a time
    try fx.rt.run(.debug_stop);
    var l = try fx.rt.launchList(testing.allocator);
    defer l.deinit(testing.allocator);
    try testing.expectEqualStrings("second", l.entries[l.last_entry.?].name);
}

test "creating a launch file for Zig writes the default; it is never written over a file that is there" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.open("a.zig");
    try fx.rt.run(.debug_create_launch);
    try fx.expectMessage("created .lcod/launch.zon");
    const text = try fx.read(".lcod/launch.zon");
    defer testing.allocator.free(text);
    switch (try dap.launch.parseZon(testing.allocator, text)) {
        .ok => |f| {
            var file = f;
            defer file.deinit();
            try testing.expectEqual(@as(usize, 1), file.configs.len);
            try testing.expectEqualStrings("zig", file.configs[0].language);
            const want = try std.fmt.allocPrint(testing.allocator, "${{workspaceFolder}}/zig-out/bin/{s}", .{std.fs.path.basename(fx.root)});
            defer testing.allocator.free(want);
            try testing.expectEqualStrings(want, file.configs[0].program);
        },
        .bad => |m| {
            defer testing.allocator.free(m);
            std.debug.print("bad: {s}\n", .{m});
            return error.TestUnexpectedResult;
        },
    }
    try fx.put(".lcod/launch.zon", ".{ .configurations = .{ .{ .program = \"mine\" } } }");
    try fx.rt.run(.debug_create_launch);
    try fx.expectMessage("already");
    const kept = try fx.read(".lcod/launch.zon");
    defer testing.allocator.free(kept);
    try testing.expectEqualStrings(".{ .configurations = .{ .{ .program = \"mine\" } } }", kept);
}

test "the default program is guessed from the project: Cargo.toml for Rust, a.out for C and C++, the file itself for Python; neither has a buffer with no language" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.put("Cargo.toml", "[package]\nname = \"demo\"\nversion = \"0.1.0\"\n\n[dependencies]\nname = \"not this one\"\n");
    try fx.open("src/main.rs");
    try fx.rt.run(.debug_create_launch);
    {
        const text = try fx.read(".lcod/launch.zon");
        defer testing.allocator.free(text);
        try testing.expect(std.mem.indexOf(u8, text, "${workspaceFolder}/target/debug/demo") != null);
        try testing.expect(std.mem.indexOf(u8, text, "not this one") == null);
    }
    try fx.tmp.dir.deleteFile(testing.io, ".lcod/launch.zon");
    try fx.open("x.c");
    try fx.rt.run(.debug_create_launch);
    {
        const text = try fx.read(".lcod/launch.zon");
        defer testing.allocator.free(text);
        try testing.expect(std.mem.indexOf(u8, text, "${workspaceFolder}/a.out") != null);
        try testing.expect(std.mem.indexOf(u8, text, "\"c\"") != null);
    }
    try fx.tmp.dir.deleteFile(testing.io, ".lcod/launch.zon");
    try fx.open("tool.py");
    try fx.rt.run(.debug_create_launch);
    {
        const text = try fx.read(".lcod/launch.zon");
        defer testing.allocator.free(text);
        try testing.expect(std.mem.indexOf(u8, text, ".program = \"${file}\"") != null);
        try testing.expect(std.mem.indexOf(u8, text, "\"python\"") != null);
    }
    try fx.tmp.dir.deleteFile(testing.io, ".lcod/launch.zon");
    try fx.open("main.go");
    try fx.rt.run(.debug_create_launch);
    try fx.expectMessage("no default");
    try testing.expect(!fx.exists(".lcod/launch.zon"));
    try fx.rt.run(.{ .buffer = .new }); // a buffer with no file
    try fx.rt.run(.debug_create_launch);
    try fx.expectMessage("no default");
    try testing.expect(!fx.exists(".lcod/launch.zon"));
}

test "the C# default comes from the project above the current file, in a folder under the root" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const exe = "<Project Sdk=\"Microsoft.NET.Sdk\"><PropertyGroup><OutputType>Exe</OutputType><TargetFramework>net10.0</TargetFramework></PropertyGroup></Project>";
    try fx.put("Cli/Cli.csproj", exe);
    try fx.put("Other/Other.csproj", exe);
    try fx.open("Cli/Commands/Run.cs");
    try fx.rt.run(.debug_create_launch);
    try fx.expectMessage("created .lcod/launch.zon");
    const text = try fx.read(".lcod/launch.zon");
    defer testing.allocator.free(text);
    try testing.expect(std.mem.indexOf(u8, text, "${workspaceFolder}/Cli/bin/Debug/net10.0/Cli.dll") != null);
    try testing.expect(std.mem.indexOf(u8, text, ".cwd = \"${workspaceFolder}/Cli\"") != null);
}

test "launch_default says what F5 does with no launch file: ask makes nothing, create writes and starts, builtin starts and writes nothing, off says so" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.open("a.zig");
    try fx.breakpoint(3);

    fx.rt.settings.launch_default = .ask;
    try fx.rt.run(.debug_start);
    try fx.expectMessage("Alt+K d s");
    try testing.expect(fx.rt.dap.client == null and !fx.exists(".lcod/launch.zon"));

    fx.rt.settings.launch_default = .off;
    try fx.rt.run(.debug_start);
    try fx.expectMessage("no .lcod/launch.zon");
    try testing.expect(fx.rt.dap.client == null and !fx.exists(".lcod/launch.zon"));

    fx.rt.settings.launch_default = .builtin;
    try fx.rt.run(.debug_start);
    try fx.waitFor(.stopped);
    try testing.expect(!fx.exists(".lcod/launch.zon")); // from memory
    try fx.rt.run(.debug_stop);

    fx.rt.settings.launch_default = .create;
    try fx.rt.run(.debug_start);
    try fx.waitFor(.stopped);
    try testing.expect(fx.exists(".lcod/launch.zon")); // written, and run
    try fx.rt.run(.debug_stop);

    // a language with no default: the setting cannot help, and nothing is made
    try fx.open("b.go");
    try fx.tmp.dir.deleteFile(testing.io, ".lcod/launch.zon");
    fx.rt.settings.launch_default = .create;
    try fx.rt.run(.debug_start);
    try fx.expectMessage("no default");
    try testing.expect(fx.rt.dap.client == null and !fx.exists(".lcod/launch.zon"));
}

test "an adapter that dies before the program starts says why: the first line of its standard error" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest; // standard error is not read there
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    fx.rt.dap.command_from_env = false;
    try fx.put(".lcod/launch.zon", ".{ .configurations = .{ .{ .program = \"p\", .adapter = .{ \"/bin/sh\", \"-c\", \"echo 'No module named debugpy' >&2; echo more >&2; exit 1\" } } } }");
    try fx.open("a.py");
    try fx.rt.run(.debug_start);
    var tries: usize = 0;
    while (fx.rt.dap.client != null and tries < 500) : (tries += 1) {
        try fx.rt.poll();
        testing.io.sleep(.fromMilliseconds(10), .awake) catch {};
    }
    try fx.expectMessage("debug adapter exited: No module named debugpy");
    try testing.expect(std.mem.indexOf(u8, fx.rt.dap.message, "more") == null);
}

test "the adapter that starts: LCOD_DAP over a configuration's own, over the language's, over the default" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    fx.rt.dap.command_from_env = false; // the fixture's fake adapter stands in for LCOD_DAP; here the real precedence is under test
    fx.rt.dap.command = &.{"the-default"};
    const mine: []const []const u8 = &.{ "my-adapter", "--x" };
    try testing.expectEqualStrings("my-adapter", fx.rt.debuggerCommand(mine, .zig)[0]); // the configuration's
    try testing.expectEqualStrings("lldb-dap", fx.rt.debuggerCommand(&.{}, .rust)[0]); // the table's
    try testing.expectEqualStrings("lldb-dap", fx.rt.debuggerCommand(&.{}, .cpp)[0]);
    try testing.expectEqualStrings("the-default", fx.rt.debuggerCommand(&.{}, .go)[0]); // no debugger in the table
    try testing.expectEqualStrings("debugpy.adapter", fx.rt.debuggerCommand(&.{}, .python)[2]);
    try testing.expectEqualStrings("the-default", fx.rt.debuggerCommand(&.{}, null)[0]);
    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try env.put("LCOD_DAP", "env-adapter --y");
    try fx.rt.configureServers(arena.allocator(), &env);
    try testing.expect(fx.rt.dap.command_from_env);
    try testing.expectEqualStrings("env-adapter", fx.rt.debuggerCommand(mine, .zig)[0]); // LCOD_DAP replaces them all
    try testing.expectEqualStrings("env-adapter", fx.rt.debuggerCommand(&.{}, .rust)[0]);
    try testing.expectEqual(@as(usize, 2), fx.rt.debuggerCommand(&.{}, null).len);
}

test "the launch list says the language's name to show and what launch_default says about no file" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    {
        var l = try fx.rt.launchList(testing.allocator);
        defer l.deinit(testing.allocator);
        try testing.expectEqualStrings("", l.language_title); // the scratch buffer has no language
        try testing.expectEqual(core.settings.LaunchDefault.ask, l.no_file);
    }
    try fx.open("a.zig");
    fx.rt.settings.launch_default = .builtin;
    var l = try fx.rt.launchList(testing.allocator);
    defer l.deinit(testing.allocator);
    try testing.expectEqualStrings("Zig", l.language_title);
    try testing.expectEqual(core.settings.LaunchDefault.builtin, l.no_file);
}
