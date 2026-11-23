//! Debugging: the adapter session, its breakpoints and execution mark, and what it says for the status line. This holds that
//! concern's state (`Runtime.dap`) and its functions; `runtime.zig` keeps an alias for each one it still calls.
const std = @import("std");
const core = @import("root.zig");
const Runtime = @import("runtime.zig").Runtime;
const dap = @import("dap");
const syntax = @import("syntax");
const runtime_syntax = @import("runtime_syntax.zig");
const launch_default = @import("launch_default.zig");

/// Debugging: off unless the host turns it on (`FUGON_NO_DAP` keeps it off; `FUGON_DAP` replaces the adapter's command).
/// `client` is the adapter while a debug session lasts, null otherwise. `message` is the debugger's last words for the status line
/// (owned), kept after the session ends so the host can say how it ended. `stops` is the session's stop counter last acted on, and
/// `exec` the buffer that holds the execution mark. `synced` lists the buffers whose breakpoints the adapter has been given.
pub const State = struct {
    enabled: bool = false,
    command: []const []const u8 = &.{"lldb-dap"},
    client: ?*dap.Client = null,
    message: []u8 = &.{},
    stops: u64 = 0,
    exec: ?core.BufferId = null,
    synced: std.ArrayList(core.BufferId) = .empty,
    /// `FUGON_DAP` was set by the host: it replaces every adapter (`Runtime.debuggerCommand`); `configureServers` sets it.
    command_from_env: bool = false,
    /// The configuration run last in this session (`launch.zon`): its file index, and its name (`launch` when the file gave none) and program as written (owned), null before one was.
    /// It counts only while the file still has that configuration at that index with that name and program: a file that is gone, bad, shorter or rewritten finds no last configuration
    /// (`Runtime.launchPlan`), so `F5` never runs a different configuration than the one that was run.
    last_launch: ?usize = null,
    last_launch_name: []u8 = &.{},
    last_launch_program: []u8 = &.{},
    /// A host shows the debug pane (`Command.debug_inspect.panel`): stops are inspected while it is true.
    panel_wanted: bool = false,
    /// The variable rows the user toggled at this stop, by reference: a scope that is not expensive is shown unless it is in here, anything else is hidden unless it is
    /// (cleared at each new stop, because an adapter's references mean nothing across stops).
    toggled: std.ArrayList(i64) = .empty,
    /// Bumped by everything that changes the panel's rows (`debugPanelVersion`).
    panel_version: u64 = 0,

    pub fn deinit(self: *State, gpa: std.mem.Allocator) void {
        if (self.client) |c| c.deinit();
        gpa.free(self.message);
        gpa.free(self.last_launch_name);
        gpa.free(self.last_launch_program);
        self.synced.deinit(gpa);
        self.toggled.deinit(gpa);
    }
};

/// What the debugger is doing, for the snapshot: `off` without a session, `starting` until the program runs, `running`, `stopped`; and
/// its last words (`dap.message`), which stay after a session ended.
pub fn debugStatus(rt: *const Runtime) @import("snapshot.zig").Debug {
    const state: core.DebugState = if (rt.dap.client) |c| switch (c.session.state) {
        .idle, .ended => .off,
        .starting => .starting,
        .running => .running,
        // `stopped` is reported once the stop has been shown (its place arrives a round after the event), so a host never sees a stop
        // without a line; until then the program counts as running
        .stopped => if (c.session.location != null and c.session.stops == rt.dap.stops) .stopped else .running,
    } else .off;
    return .{ .state = state, .message = rt.dap.message };
}

/// Whether a debug command would do something now: a breakpoint can be toggled in any buffer; start needs debugging enabled and no
/// session; continue and the steps need a session stopped; stop needs a session.
pub fn debugAvailable(rt: *const Runtime, cmd: core.Command) bool {
    return switch (cmd) {
        // the panel switch is always allowed; the others need a stopped program
        .debug_inspect => |what| switch (what) {
            .panel => true,
            else => if (rt.dap.client) |c| c.session.state == .stopped else false,
        },
        .debug_breakpoint => true,
        .debug_start, .debug_start_with, .debug_start_builtin => rt.dap.enabled and rt.dap.client == null,
        .debug_create_launch => true,
        .debug_continue, .debug_next, .debug_step_in, .debug_step_out => if (rt.dap.client) |c| c.session.state == .stopped else false,
        .debug_stop => rt.dap.client != null,
        else => false,
    };
}

/// The debug commands.
/// - `debug_breakpoint`: toggles a breakpoint on the current buffer's caret line (`Buffer.toggleBreakpoint`); with a session, the
///   adapter is told the file's breakpoints now (`syncBreakpoints`).
/// - `debug_start` (`F5`): needs `dap.enabled` and no session. Reads `.fugon/launch.zon` under the root; starts the configuration used
///   last in this session, or the file's `.default` (or its only one). With no file, `settings.launch_default` decides (`ask`, `off`,
///   `builtin`, `create`); with several and none chosen it says `choose a launch configuration: Alt+K d s`. A bad file says the
///   parser's line, an adapter that is not installed, or debugging off, leaves a message and no session.
/// - `debug_start_with`: starts the configuration at that file index (and remembers it as the last), saying `no launch configuration N`.
/// - `debug_start_builtin`: runs the current language's built-in default from memory, writing nothing.
/// - `debug_create_launch`: writes `.fugon/launch.zon` with that default, never over a file that is there.
/// Every start goes through `startSession`: the adapter (`Runtime.debuggerCommand`), every open buffer's breakpoints, the launch.
/// - `debug_continue`, `debug_next`, `debug_step_in`, `debug_step_out`: when the session is stopped, the breakpoints of every buffer
///   are synchronised first (lines move with edits), then the session's `resumeRun`, `stepOver`, `stepIn`, `stepOut`; otherwise
///   the message is "not stopped".
/// - `debug_stop`: ends the session (`Session.terminate`), frees the client, clears the execution mark, says "stopped debugging".
/// Every message goes to `dap.message` (`setDebugMessage`), and `redraw` is set when state or message changes.
pub fn runDebug(rt: *Runtime, cmd: core.Command) Runtime.Error!void {
    switch (cmd) {
        .debug_inspect => |what| {
            _ = what;
            @panic("TODO");
        },
        .debug_breakpoint => {
            _ = try rt.ws.current().toggleBreakpoint();
            try syncBreakpoints(rt, rt.ws.currentId());
            rt.redraw = true;
        },
        .debug_start => {
            if (!rt.dap.enabled) return setDebugMessage(rt, "debugging is off", .{});
            if (rt.dap.client != null) return setDebugMessage(rt, "already debugging", .{});

            var list = try rt.launchList(rt.gpa);
            defer list.deinit(rt.gpa);
            if (!list.present) return startWithNoFile(rt);
            if (list.problem.len > 0) return setDebugMessage(rt, "{s}", .{list.problem});
            // The last configuration run this session first, then the file's default or its only one.
            if (list.last_entry) |pos| return startFromFile(rt, list.entries[pos].index);
            if (list.default_entry) |pos| return startFromFile(rt, list.entries[pos].index);
            if (list.entries.len == 1) return startFromFile(rt, list.entries[0].index);
            return setDebugMessage(rt, "choose a launch configuration: Alt+K d s", .{});
        },
        .debug_start_with => |index| {
            if (!rt.dap.enabled) return setDebugMessage(rt, "debugging is off", .{});
            if (rt.dap.client != null) return setDebugMessage(rt, "already debugging", .{});
            try startFromFile(rt, index);
        },
        .debug_start_builtin => {
            if (!rt.dap.enabled) return setDebugMessage(rt, "debugging is off", .{});
            if (rt.dap.client != null) return setDebugMessage(rt, "already debugging", .{});
            try startBuiltin(rt);
        },
        .debug_create_launch => _ = try createLaunchFile(rt),
        .debug_continue, .debug_next, .debug_step_in, .debug_step_out => {
            const c = rt.dap.client orelse return setDebugMessage(rt, "not stopped", .{});
            if (c.session.state != .stopped) return setDebugMessage(rt, "not stopped", .{});
            try syncAllBreakpoints(rt);
            const moved = switch (cmd) {
                .debug_continue => try c.session.resumeRun(),
                .debug_next => try c.session.stepOver(),
                .debug_step_in => try c.session.stepIn(),
                .debug_step_out => try c.session.stepOut(),
                else => unreachable,
            };
            if (!moved) return setDebugMessage(rt, "not stopped", .{});
            c.push();
            rt.redraw = true;
        },
        .debug_stop => {
            const c = rt.dap.client orelse return setDebugMessage(rt, "not debugging", .{});
            try c.session.terminate();
            rt.dap.client = null;
            rt.dap.stops = 0;
            c.deinit();
            rt.dap.synced.clearRetainingCapacity();
            clearExecution(rt);
            try setDebugMessage(rt, "stopped debugging", .{});
        },
        else => {},
    }
}

/// A `.fugon/launch.zon` as one read gives it: not there, bad (the one line, owned), or parsed.
const LaunchFile = union(enum) {
    absent,
    bad: []u8,
    ok: dap.launch.File,
};

/// Reads `.fugon/launch.zon` under the root with the parser's size cap; the caller owns what it returns.
fn readLaunchFile(rt: *Runtime, gpa: std.mem.Allocator) Runtime.Error!LaunchFile {
    const path = try rt.resolve(".fugon/launch.zon");
    defer rt.gpa.free(path);
    const bytes = std.Io.Dir.cwd().readFileAlloc(rt.io, path, gpa, .limited(dap.launch.max_file_bytes)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.FileNotFound, error.NotDir => return .absent,
        error.StreamTooLong, error.FileTooBig => return .{ .bad = try std.fmt.allocPrint(gpa, "{s}: the file is longer than {d} bytes", .{ dap.launch.file_name, dap.launch.max_file_bytes }) },
        else => return .{ .bad = try std.fmt.allocPrint(gpa, "{s}: cannot read the file", .{dap.launch.file_name}) },
    };
    defer gpa.free(bytes);
    return switch (try dap.launch.parseZon(gpa, bytes)) {
        .ok => |f| .{ .ok = f },
        .bad => |m| .{ .bad = m },
    };
}

/// The language of the current buffer (its path and, for a name with no extension, its `#!` line), or null when it has no file.
fn currentLanguage(rt: *const Runtime) ?syntax.Lang {
    const id = rt.ws.currentId();
    const path = rt.ws.pathOf(id) orelse return null;
    const ed = rt.ws.bufferOf(id) orelse return null;
    return runtime_syntax.langOf(path, ed);
}

/// What `${...}` stands for when a configuration starts: the root, and the current buffer's file ("" when it has none).
fn launchVars(rt: *const Runtime) dap.launch.Vars {
    return .{ .workspace = rt.root, .file = rt.currentPath() orelse "" };
}

/// The language a configuration names (`zig`, `c++`), or null for one that names none or a name no language has (the current buffer's
/// language is used then).
fn configLanguage(config: dap.launch.Config) ?syntax.Lang {
    if (config.language.len == 0) return null;
    return syntax.langForName(config.language);
}

/// `F5` with no `.fugon/launch.zon`: what `settings.launch_default` says.
fn startWithNoFile(rt: *Runtime) Runtime.Error!void {
    switch (rt.settings.launch_default) {
        .ask => return setDebugMessage(rt, "no .fugon/launch.zon: Alt+K d s can create one", .{}),
        .off => return setDebugMessage(rt, "no .fugon/launch.zon", .{}),
        .builtin => return startBuiltin(rt),
        .create => if (try createLaunchFile(rt)) try startFromFile(rt, 0),
    }
}

/// Starts the configuration at `index` of the file, remembering it as the last of the session. A file that is not there, is bad, or has
/// no such configuration leaves a message and starts nothing.
fn startFromFile(rt: *Runtime, index: usize) Runtime.Error!void {
    var read = try readLaunchFile(rt, rt.gpa);
    switch (read) {
        .absent => return setDebugMessage(rt, "no .fugon/launch.zon", .{}),
        .bad => |m| {
            defer rt.gpa.free(m);
            return setDebugMessage(rt, "{s}", .{m});
        },
        .ok => |*file| {
            defer file.deinit();
            if (index >= file.configs.len) return setDebugMessage(rt, "no launch configuration {d}", .{index});
            const config = file.configs[index];
            const lang = configLanguage(config) orelse currentLanguage(rt);
            const adapter = startAdapter(rt, config.adapter, lang);
            var launch = try file.resolve(rt.gpa, index, launchVars(rt));
            defer launch.deinit();
            try startSession(rt, launch, adapter);
            try rememberLaunch(rt, index, config);
        },
    }
}

/// Keeps which configuration was run last (see `State.last_launch`): its index, name and program. The previous strings go.
fn rememberLaunch(rt: *Runtime, index: usize, config: dap.launch.Config) Runtime.Error!void {
    const name = try rt.gpa.dupe(u8, if (config.name.len > 0) config.name else "launch");
    errdefer rt.gpa.free(name);
    const program = try rt.gpa.dupe(u8, config.program);
    rt.gpa.free(rt.dap.last_launch_name);
    rt.gpa.free(rt.dap.last_launch_program);
    rt.dap.last_launch_name = name;
    rt.dap.last_launch_program = program;
    rt.dap.last_launch = index;
}

/// Runs the current language's built-in default configuration from memory, writing nothing.
fn startBuiltin(rt: *Runtime) Runtime.Error!void {
    const lang = currentLanguage(rt) orelse
        return setDebugMessage(rt, "no default launch configuration for this buffer", .{});
    var def = (try defaultFor(rt, lang)) orelse return noDefault(rt, lang);
    defer def.deinit();
    const adapter = startAdapter(rt, &.{}, lang);
    var launch = try dap.launch.resolveConfig(rt.gpa, def.config, launchVars(rt));
    defer launch.deinit();
    try startSession(rt, launch, adapter);
}

/// The built-in default of `lang`, if it has one.
fn defaultFor(rt: *Runtime, lang: syntax.Lang) Runtime.Error!?launch_default.Default {
    return launch_default.forLanguage(rt.gpa, lang, std.fs.path.basename(rt.root), .{ .ctx = rt, .read = readProjectFile });
}

fn noDefault(rt: *Runtime, lang: syntax.Lang) Runtime.Error!void {
    return setDebugMessage(rt, "no default launch configuration for {s}", .{syntax.info(lang).title});
}

/// The runtime's small file reader for `launch_default`: a file at the root (only `Cargo.toml` today), capped, or null when it is not
/// there or cannot be read. Only its absence is normal; every other failure is simply no guess.
fn readProjectFile(ctx: *const anyopaque, gpa: std.mem.Allocator, name: []const u8) error{OutOfMemory}!?[]u8 {
    const rt: *const Runtime = @ptrCast(@alignCast(ctx));
    const path = try rt.resolve(name);
    defer rt.gpa.free(path);
    return std.Io.Dir.cwd().readFileAlloc(rt.io, path, gpa, .limited(launch_default.cargo_max_bytes)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => null,
    };
}

/// Writes `.fugon/launch.zon` (and `.fugon/`) with the current language's default, never over a file that is there. True when it wrote
/// the file; false with a message otherwise.
fn createLaunchFile(rt: *Runtime) Runtime.Error!bool {
    const path = try rt.resolve(".fugon/launch.zon");
    defer rt.gpa.free(path);
    if (rt.statOf(path)) |_| {
        try setDebugMessage(rt, ".fugon/launch.zon already exists", .{});
        return false;
    } else |err| switch (err) {
        error.NotFound => {},
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            try setDebugMessage(rt, "cannot write .fugon/launch.zon", .{});
            return false;
        },
    }
    const lang = currentLanguage(rt) orelse {
        try setDebugMessage(rt, "no default launch configuration for this buffer", .{});
        return false;
    };
    var def = (try defaultFor(rt, lang)) orelse {
        try noDefault(rt, lang);
        return false;
    };
    defer def.deinit();
    const text = try dap.launch.render(rt.gpa, def.config);
    defer rt.gpa.free(text);
    if (std.fs.path.dirname(path)) |dir| {
        std.Io.Dir.cwd().createDirPath(rt.io, dir) catch |err| {
            const e: anyerror = err;
            if (e == error.OutOfMemory) return error.OutOfMemory;
            try setDebugMessage(rt, "cannot write .fugon/launch.zon", .{});
            return false;
        };
    }
    var file = std.Io.Dir.cwd().createFile(rt.io, path, .{ .exclusive = true }) catch |err| {
        const e: anyerror = err;
        if (e == error.PathAlreadyExists) {
            try setDebugMessage(rt, ".fugon/launch.zon already exists", .{});
            return false;
        }
        if (e == error.OutOfMemory) return error.OutOfMemory;
        try setDebugMessage(rt, "cannot write .fugon/launch.zon", .{});
        return false;
    };
    const written = file.writeStreamingAll(rt.io, text);
    file.close(rt.io);
    written catch |err| {
        std.Io.Dir.cwd().deleteFile(rt.io, path) catch {};
        const e: anyerror = err;
        if (e == error.OutOfMemory) return error.OutOfMemory;
        try setDebugMessage(rt, "cannot write .fugon/launch.zon", .{});
        return false;
    };
    try setDebugMessage(rt, "created .fugon/launch.zon: check the program", .{});
    return true;
}

/// What a start runs: `Runtime.debuggerCommand` (`FUGON_DAP`, then the configuration's own adapter, then the language's, then the default).
fn startAdapter(rt: *const Runtime, config_adapter: []const []const u8, lang: ?syntax.Lang) []const []const u8 {
    return rt.debuggerCommand(config_adapter, lang);
}

/// The one path every start takes: the adapter (`adapter`) in the root, every open buffer's breakpoints, and the session begun with
/// `launch`. A missing adapter, or one that fails to start, is a message and no session.
fn startSession(rt: *Runtime, launch: dap.launch.Launch, adapter: []const []const u8) Runtime.Error!void {
    const client = dap.Client.start(rt.gpa, rt.io, adapter, rt.root, null) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            const argv0 = if (adapter.len > 0) adapter[0] else "";
            return setDebugMessage(rt, "debug adapter not found: {s}", .{argv0});
        },
    };
    errdefer client.deinit();

    rt.dap.synced.clearRetainingCapacity();
    const infos = try rt.ws.buffers(rt.gpa);
    defer rt.gpa.free(infos);
    for (infos) |info| {
        const p = info.path orelse continue;
        const ed = rt.ws.bufferOf(info.id) orelse continue;
        const lines = try ed.breakpointLines(rt.gpa);
        defer rt.gpa.free(lines);
        if (lines.len == 0) continue;
        try client.session.setBreakpoints(p, lines);
        try rt.dap.synced.append(rt.gpa, info.id);
    }
    try client.session.begin(.{ .program = launch.program, .args = launch.args, .cwd = launch.cwd });

    try setDebugMessage(rt, "starting debugger", .{});
    rt.dap.client = client;
    rt.dap.stops = 0;
    client.push();
}

/// The configurations of `.fugon/launch.zon` for the launch picker (`launch_info.zig`): the current buffer's language first, the others
/// after, each group in the file's order; which is the file's default and which ran last this session. No file means `present = false`
/// and no entries; a bad one means `present = true` and its one-line problem. Reads the file; starts nothing.
pub fn launchList(rt: *Runtime, gpa: std.mem.Allocator) Runtime.Error!core.LaunchList {
    const cur = currentLanguage(rt);
    var list: core.LaunchList = .{};
    errdefer list.deinit(gpa);
    list.language = if (cur) |c| try gpa.dupe(u8, @tagName(c)) else try gpa.dupe(u8, "");
    list.language_title = if (cur) |c| try gpa.dupe(u8, syntax.info(c).title) else try gpa.dupe(u8, "");
    list.no_file = rt.settings.launch_default;
    list.can_default = if (cur) |c| syntax.info(c).debugger != null else false;

    var read = try readLaunchFile(rt, gpa);
    switch (read) {
        .absent => return list,
        .bad => |m| {
            list.present = true;
            list.problem = m;
            return list;
        },
        .ok => |*file| {
            defer file.deinit();
            list.present = true;
            list.entries = try gpa.alloc(core.LaunchEntry, file.configs.len);
            for (list.entries) |*e| e.* = .{ .index = 0, .name = &.{}, .language = &.{}, .program = &.{} };
            var n: usize = 0;
            if (cur) |c| {
                for (file.configs, 0..) |config, i| {
                    if (!isFor(c, config.language)) continue;
                    list.entries[n] = try entry(gpa, i, config);
                    n += 1;
                }
            }
            for (file.configs, 0..) |config, i| {
                if (cur) |c| {
                    if (isFor(c, config.language)) continue;
                }
                list.entries[n] = try entry(gpa, i, config);
                n += 1;
            }
            if (file.default.len > 0) {
                if (file.indexOf(file.default)) |file_index| {
                    for (list.entries, 0..) |e, pos| {
                        if (e.index == file_index) {
                            list.default_entry = pos;
                            break;
                        }
                    }
                }
            }
            if (rt.dap.last_launch) |file_index| {
                for (list.entries, 0..) |e, pos| {
                    if (e.index == file_index and std.mem.eql(u8, e.name, rt.dap.last_launch_name) and std.mem.eql(u8, e.program, rt.dap.last_launch_program)) {
                        list.last_entry = pos;
                        break;
                    }
                }
            }
        },
    }
    return list;
}

/// What `F5` would do now: the last configuration run this session, else the file's default or its only one, else `pick`. No file (or a
/// bad one, or one whose last index is gone) is `pick` too.
pub fn launchPlan(rt: *Runtime, gpa: std.mem.Allocator) Runtime.Error!core.LaunchPlan {
    var list = try launchList(rt, gpa);
    defer list.deinit(gpa);
    if (!list.present or list.problem.len > 0) return .pick;
    if (list.last_entry != null) return .start_last;
    if (list.default_entry != null) return .start_default;
    if (list.entries.len == 1) return .start_default;
    return .pick;
}

/// Whether a configuration's `.language` tag is for `lang`: its tag name, or another name the table knows for it (`c++`).
fn isFor(lang: syntax.Lang, tag: []const u8) bool {
    if (tag.len == 0) return false;
    if (std.mem.eql(u8, tag, @tagName(lang))) return true;
    if (syntax.langForName(tag)) |found| return found == lang;
    return false;
}

/// One picker entry, its strings copied with `gpa`.
fn entry(gpa: std.mem.Allocator, index: usize, config: dap.launch.Config) error{OutOfMemory}!core.LaunchEntry {
    const name = try gpa.dupe(u8, if (config.name.len > 0) config.name else "launch");
    errdefer gpa.free(name);
    const language = try gpa.dupe(u8, config.language);
    errdefer gpa.free(language);
    const program = try gpa.dupe(u8, config.program);
    return .{ .index = index, .name = name, .language = language, .program = program };
}

/// Tells the adapter the breakpoints of one buffer (lines are 1-based) when it has a path, or an empty list for a buffer that had some
/// and has none now. Does nothing without a session. Absolute paths: that is what the adapter gets.
fn syncBreakpoints(rt: *Runtime, id: core.BufferId) Runtime.Error!void {
    const c = rt.dap.client orelse return;
    const ed = rt.ws.bufferOf(id) orelse return;
    const lines = try ed.breakpointLines(rt.gpa);
    defer rt.gpa.free(lines);
    const was = dapSyncedIndex(rt, id) != null;
    const path = rt.ws.pathOf(id) orelse {
        if (was) _ = rt.dap.synced.orderedRemove(dapSyncedIndex(rt, id).?);
        return;
    };
    if (lines.len > 0) {
        try c.session.setBreakpoints(path, lines);
        if (!was) try rt.dap.synced.append(rt.gpa, id);
    } else if (was) {
        try c.session.setBreakpoints(path, lines);
        _ = rt.dap.synced.orderedRemove(dapSyncedIndex(rt, id).?);
    }
}

/// Tells the adapter every open buffer's breakpoints as they are now (lines move with edits).
fn syncAllBreakpoints(rt: *Runtime) Runtime.Error!void {
    var i: usize = 0;
    while (i < rt.ws.count()) : (i += 1) try syncBreakpoints(rt, rt.ws.idAt(i));
}

fn dapSyncedIndex(rt: *const Runtime, id: core.BufferId) ?usize {
    for (rt.dap.synced.items, 0..) |synced, i| {
        if (synced == id) return i;
    }
    return null;
}

/// Removes the execution mark, if there is one.
fn clearExecution(rt: *Runtime) void {
    const id = rt.dap.exec orelse return;
    if (rt.ws.bufferOf(id)) |ed| ed.setExecutionLine(null) catch {};
    rt.dap.exec = null;
    rt.redraw = true;
}

/// Shows a stop: opens the file when the frame has one that exists, marks the line, puts the caret there, and says where it is.
fn showStop(rt: *Runtime, loc: dap.Location, reason: []const u8) Runtime.Error!void {
    const exists = if (rt.statOf(loc.path)) |_| true else |_| false;
    if (loc.path.len > 0 and exists) {
        if (try rt.openFile(loc.path)) |id| {
            clearExecution(rt);
            if (rt.ws.bufferOf(id)) |ed| ed.setExecutionLine(loc.line) catch {};
            rt.dap.exec = id;
            if (loc.line > 0) {
                try rt.ws.run(.{ .move = .{ .to_line_cell = .{ .line = loc.line - 1, .cell = 0 } } });
            }
            return setDebugMessage(rt, "stopped at {s} in {s} ({s}:{d})", .{ reason, loc.name, std.fs.path.basename(loc.path), loc.line });
        }
    }
    try setDebugMessage(rt, "stopped at {s} in {s}", .{ reason, loc.name });
}

/// One round with the adapter, from `poll`: `Client.update`; a new stop (the session's `stops` counter) opens the stop's file (when it
/// has one that exists), moves its caret to the line (the view follows) and puts the execution mark there, removing it from where it
/// was; the session running again removes the mark; the session ending (`ended`, or the adapter gone) removes it, says how
/// (`exited with code N`, the failure message, or `debug adapter exited`), frees the client and returns to `off`. Without a session it
/// does nothing.
pub fn serviceDap(rt: *Runtime) Runtime.Error!void {
    const c = rt.dap.client orelse return; // nothing to do without a session
    c.update();

    if (c.gone or c.session.state == .ended) {
        clearExecution(rt);
        if (c.session.exit_code) |code| {
            try setDebugMessage(rt, "exited with code {d}", .{code});
        } else if (c.session.failure.len > 0) {
            try setDebugMessage(rt, "{s}", .{c.session.failure});
        } else {
            try setDebugMessage(rt, "debug adapter exited", .{});
        }
        rt.dap.client = null;
        rt.dap.stops = 0;
        c.deinit();
        rt.dap.synced.clearRetainingCapacity();
        rt.redraw = true;
        return;
    }

    if (c.session.state == .running) clearExecution(rt);

    if (c.session.stops != rt.dap.stops) {
        if (c.session.location) |loc| {
            try showStop(rt, loc, c.session.reason);
        } else {
            try setDebugMessage(rt, "stopped at {s}", .{c.session.reason});
        }
        rt.dap.stops = c.session.stops;
        rt.redraw = true;
    }
}

fn setDebugMessage(rt: *Runtime, comptime fmt: []const u8, args: anytype) Runtime.Error!void {
    const message = try std.fmt.allocPrint(rt.gpa, fmt, args);
    rt.gpa.free(rt.dap.message);
    rt.dap.message = message;
    rt.redraw = true;
}

pub fn debugPanelVersion(rt: *const Runtime) u64 {
    _ = rt;
    @panic("TODO");
}

pub fn fillDebugPanel(rt: *Runtime, panel: *core.DebugPanel) Runtime.Error!void {
    _ = .{ rt, panel };
    @panic("TODO");
}
