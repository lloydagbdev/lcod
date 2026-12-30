//! Debugging: the adapter session, its breakpoints and execution mark, and what it says for the status line. This holds that
//! concern's state (`Runtime.dap`) and its functions; `runtime.zig` keeps an alias for each one it still calls.
const std = @import("std");
const core = @import("root.zig");
const Runtime = @import("runtime.zig").Runtime;
const dap = @import("dap");
const syntax = @import("syntax");
const runtime_syntax = @import("runtime_syntax.zig");
const launch_default = @import("launch_default.zig");
const debug_input = @import("debug_input.zig");

/// The longest line sent to a program, in bytes: under the system's `PIPE_BUF`, so it goes whole or not at all.
const max_input_line = 1024;

/// Debugging: off unless the host turns it on (`LCOD_NO_DAP` keeps it off; `LCOD_DAP` replaces the adapter's command).
/// `client` is the adapter while a debug session lasts, null otherwise. `message` is the debugger's last words for the status line
/// (owned), kept after the session ends so the host can say how it ended. `stops` is the session's stop counter last acted on, and
/// `exec` the buffer that holds the execution mark. `synced` lists the buffers whose breakpoints the adapter has been given.
pub const State = struct {
    enabled: bool = false,
    command: []const []const u8 = &.{"lldb-dap"},
    client: ?*dap.Client = null,
    /// The session's program input pipe, when its configuration asked for one.
    input: ?debug_input.Input = null,
    message: []u8 = &.{},
    stops: u64 = 0,
    exec: ?core.BufferId = null,
    synced: std.ArrayList(core.BufferId) = .empty,
    /// `LCOD_DAP` was set by the host: it replaces every adapter (`Runtime.debuggerCommand`); `configureServers` sets it.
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
    /// The watches, by expression: they outlive a session, so they are kept here, handed to a session when one starts and kept in step with it after (owned).
    watches: std.ArrayList([]u8) = .empty,
    /// Bumped by everything that changes the panel's rows (`debugPanelVersion`).
    panel_version: u64 = 0,
    /// `Session.changes` last seen: when it moved, the panel's rows changed.
    seen_changes: u64 = 0,
    /// The breakpoints' fingerprint last seen (`breakpointFingerprint`): when it moves, the panel's breakpoint rows changed.
    breakpoints_print: u64 = 0,
    /// The last change of `stops` was `select_frame`, not a new stop: the status line names the frame then, not the stop's reason.
    frame_selected: bool = false,

    pub fn deinit(self: *State, gpa: std.mem.Allocator) void {
        if (self.client) |c| c.deinit();
        if (self.input) |*in| in.deinit();
        gpa.free(self.message);
        gpa.free(self.last_launch_name);
        gpa.free(self.last_launch_program);
        self.synced.deinit(gpa);
        self.toggled.deinit(gpa);
        for (self.watches.items) |w| gpa.free(w);
        self.watches.deinit(gpa);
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
        // the panel switch is always allowed; the others need a stopped program a host would be shown (with its place known)
        .debug_inspect => |what| switch (what) {
            .panel, .goto_breakpoint, .remove_breakpoint, .breakpoint_condition, .breakpoint_log => true,
            else => debugStatus(rt).state == .stopped,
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
/// - `debug_inspect`: the pane's actions (see `docs/design-debug-pane.md`). `panel` says the pane is shown (every stop is inspected while it
///   is), `select_frame`, `select_thread`, `toggle_variable`, `watch_add`, `watch_remove` and `eval` need a stopped program; `goto_breakpoint`
///   and `remove_breakpoint` index the breakpoint list (`DebugPanel.breakpoints`) and need no session, saying "no such breakpoint" for an index
///   that is not there. `breakpoint_condition` and `breakpoint_log` index the same list (empty text clears; a text past `Session.max_expression`
///   says it is too long) and set the detail on the breakpoint, telling the adapter that buffer's list when there is a session. `goto_breakpoint`
///   opens the row's file and puts the caret on its line; `remove_breakpoint` takes the mark off its buffer (no caret move, no buffer switch),
///   tells the adapter when there is a session, and moves the panel's version.
/// - `debug_breakpoint`: toggles a breakpoint on the current buffer's caret line (`Buffer.toggleBreakpoint`); with a session, the
///   adapter is told the file's breakpoints now (`syncBreakpoints`).
/// - `debug_start` (`F5`): needs `dap.enabled` and no session. Reads `.lcod/launch.zon` under the root; starts the configuration used
///   last in this session, or the file's `.default` (or its only one). With no file, `settings.launch_default` decides (`ask`, `off`,
///   `builtin`, `create`); with several and none chosen it says `choose a launch configuration: Alt+K d s`. A bad file says the
///   parser's line, an adapter that is not installed, or debugging off, leaves a message and no session.
/// - `debug_start_with`: starts the configuration at that file index (and remembers it as the last), saying `no launch configuration N`.
/// - `debug_start_builtin`: runs the current language's built-in default from memory, writing nothing.
/// - `debug_create_launch`: writes `.lcod/launch.zon` with that default, never over a file that is there.
/// Every start goes through `startSession`: the adapter (`Runtime.debuggerCommand`), every open buffer's breakpoints, the launch.
/// - `debug_continue`, `debug_next`, `debug_step_in`, `debug_step_out`: when the session is stopped, the breakpoints of every buffer
///   are synchronised first (lines move with edits), then the session's `resumeRun`, `stepOver`, `stepIn`, `stepOut`; otherwise
///   the message is "not stopped".
/// - `debug_stop`: ends the session (`Session.terminate`), frees the client, clears the execution mark, says "stopped debugging".
/// Every message goes to `dap.message` (`setDebugMessage`), and `redraw` is set when state or message changes.
pub fn runDebug(rt: *Runtime, cmd: core.Command) Runtime.Error!void {
    switch (cmd) {
        .debug_inspect => |what| {
            switch (what) {
                .panel => |on| {
                    rt.dap.panel_wanted = on;
                    // The pane was switched on while the program is stopped: ask about the stop now rather than at the next one.
                    if (on) {
                        if (rt.dap.client) |c| {
                            if (c.session.state == .stopped) {
                                // The stop was not inspected yet: it is a new one, and what was toggled at an earlier stop means nothing here.
                                if (!c.session.inspected) rt.dap.toggled.clearRetainingCapacity();
                                _ = try c.session.inspect();
                            }
                        }
                    }
                    rt.redraw = true;
                },
                .breakpoint_condition => |arg| try setBreakpointCondition(rt, arg),
                .breakpoint_log => |arg| try setBreakpointLog(rt, arg),
                .goto_breakpoint => |index| try gotoBreakpoint(rt, index),
                .remove_breakpoint => |index| try removeBreakpoint(rt, index),
                .program_input => |line| try sendProgramInput(rt, line),
                .select_frame => |index| {
                    const c = rt.dap.client orelse return setDebugMessage(rt, "not stopped", .{});
                    if (c.session.state != .stopped) return setDebugMessage(rt, "not stopped", .{});
                    if (!try c.session.selectFrame(index)) return setDebugMessage(rt, "no such frame", .{});
                    rt.dap.frame_selected = true;
                    bumpPanel(rt);
                },
                .select_thread => |id| {
                    const c = rt.dap.client orelse return setDebugMessage(rt, "not stopped", .{});
                    if (c.session.state != .stopped) return setDebugMessage(rt, "not stopped", .{});
                    if (!try c.session.selectThread(id)) return setDebugMessage(rt, "no such thread", .{});
                    rt.dap.frame_selected = false;
                    bumpPanel(rt);
                },
                .toggle_variable => |reference| {
                    const c = rt.dap.client orelse return setDebugMessage(rt, "not stopped", .{});
                    if (c.session.state != .stopped) return setDebugMessage(rt, "not stopped", .{});
                    // Flip it: a scope that is not expensive starts shown, everything else starts hidden.
                    var was = false;
                    for (rt.dap.toggled.items, 0..) |ref, i| {
                        if (ref == reference) {
                            was = true;
                            _ = rt.dap.toggled.orderedRemove(i);
                            break;
                        }
                    }
                    if (!was) try rt.dap.toggled.append(rt.gpa, reference);
                    const shown_by_default = scopeShownByDefault(&c.session, reference);
                    if (shown_by_default == was) _ = try c.session.expand(reference);
                    bumpPanel(rt);
                },
                .watch_add => |expression| {
                    const trimmed = std.mem.trim(u8, expression, " \t\r\n");
                    if (trimmed.len == 0) return setDebugMessage(rt, "empty expression", .{});
                    if (trimmed.len > dap.Session.max_expression) return setDebugMessage(rt, "expression too long", .{});
                    if (rt.dap.watches.items.len >= dap.Session.max_watches) return setDebugMessage(rt, "too many watches", .{});
                    for (rt.dap.watches.items) |w| {
                        if (std.mem.eql(u8, w, trimmed)) return; // already watched: silent
                    }
                    if (rt.dap.client) |c| {
                        c.session.addWatch(trimmed) catch |err| switch (err) {
                            error.EmptyExpression => return setDebugMessage(rt, "empty expression", .{}),
                            error.ExpressionTooLong => return setDebugMessage(rt, "expression too long", .{}),
                            error.TooManyWatches => return setDebugMessage(rt, "too many watches", .{}),
                            else => return error.OutOfMemory,
                        };
                    }
                    const copy = try rt.gpa.dupe(u8, trimmed);
                    errdefer rt.gpa.free(copy);
                    try rt.dap.watches.append(rt.gpa, copy);
                    bumpPanel(rt);
                },
                .watch_remove => |index| {
                    var removed = false;
                    if (rt.dap.client) |c| removed = c.session.removeWatch(index);
                    if (index < rt.dap.watches.items.len) {
                        rt.gpa.free(rt.dap.watches.orderedRemove(index));
                        removed = true;
                    }
                    if (removed) bumpPanel(rt);
                },
                .eval => |expression| {
                    const c = rt.dap.client orelse return setDebugMessage(rt, "not stopped", .{});
                    const sent = c.session.evaluateRepl(expression) catch |err| switch (err) {
                        error.EmptyExpression => return setDebugMessage(rt, "empty expression", .{}),
                        error.ExpressionTooLong => return setDebugMessage(rt, "expression too long", .{}),
                        else => return error.OutOfMemory,
                    };
                    if (!sent) return setDebugMessage(rt, "not stopped", .{});
                    bumpPanel(rt);
                },
            }
        },
        .debug_breakpoint => {
            _ = try rt.ws.current().toggleBreakpoint();
            try syncBreakpoints(rt, rt.ws.currentId());
            checkBreakpoints(rt);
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
            rt.dap.frame_selected = false;
            c.push();
            rt.redraw = true;
        },
        .debug_stop => {
            const c = rt.dap.client orelse return setDebugMessage(rt, "not debugging", .{});
            try c.session.terminate();
            rt.dap.client = null;
            rt.dap.stops = 0;
            rt.dap.frame_selected = false;
            c.deinit();
            closeInput(rt);
            rt.dap.synced.clearRetainingCapacity();
            clearExecution(rt);
            try setDebugMessage(rt, "stopped debugging", .{});
            bumpPanel(rt);
        },
        else => {},
    }
}

/// A `.lcod/launch.zon` as one read gives it: not there, bad (the one line, owned), or parsed.
const LaunchFile = union(enum) {
    absent,
    bad: []u8,
    ok: dap.launch.File,
};

/// Reads `.lcod/launch.zon` under the root with the parser's size cap; the caller owns what it returns.
fn readLaunchFile(rt: *Runtime, gpa: std.mem.Allocator) Runtime.Error!LaunchFile {
    const path = try rt.resolve(".lcod/launch.zon");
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

/// `F5` with no `.lcod/launch.zon`: what `settings.launch_default` says.
fn startWithNoFile(rt: *Runtime) Runtime.Error!void {
    switch (rt.settings.launch_default) {
        .ask => return setDebugMessage(rt, "no .lcod/launch.zon: Alt+K d s can create one", .{}),
        .off => return setDebugMessage(rt, "no .lcod/launch.zon", .{}),
        .builtin => return startBuiltin(rt),
        .create => if (try createLaunchFile(rt)) try startFromFile(rt, 0),
    }
}

/// Starts the configuration at `index` of the file, remembering it as the last of the session. A file that is not there, is bad, or has
/// no such configuration leaves a message and starts nothing.
fn startFromFile(rt: *Runtime, index: usize) Runtime.Error!void {
    var read = try readLaunchFile(rt, rt.gpa);
    switch (read) {
        .absent => return setDebugMessage(rt, "no .lcod/launch.zon", .{}),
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
            try startSession(rt, launch, adapter, lang);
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
    try startSession(rt, launch, adapter, lang);
}

/// The built-in default of `lang`, if it has one.
fn defaultFor(rt: *Runtime, lang: syntax.Lang) Runtime.Error!?launch_default.Default {
    return launch_default.forLanguage(rt.gpa, lang, std.fs.path.basename(rt.root), .{
        .ctx = rt,
        .read = readProjectFile,
        .only = onlyProjectFile,
        .file = fileUnderRoot(rt),
    });
}

fn noDefault(rt: *Runtime, lang: syntax.Lang) Runtime.Error!void {
    return setDebugMessage(rt, "no default launch configuration for {s}", .{syntax.info(lang).title});
}

/// The current buffer's file from the root, or empty when it has none or is outside it.
fn fileUnderRoot(rt: *const Runtime) []const u8 {
    const path = rt.currentPath() orelse return "";
    if (!std.mem.startsWith(u8, path, rt.root)) return "";
    const rest = path[rt.root.len..];
    if (std.mem.endsWith(u8, rt.root, std.fs.path.sep_str)) return rest;
    return if (rest.len > 1 and std.fs.path.isSep(rest[0])) rest[1..] else "";
}

/// The file ending in `suffix` of a folder under the root, for `launch_default`; an empty name for several, null for none or a folder
/// that cannot be read.
fn onlyProjectFile(ctx: *const anyopaque, gpa: std.mem.Allocator, dir: []const u8, suffix: []const u8) error{OutOfMemory}!?[]u8 {
    const rt: *const Runtime = @ptrCast(@alignCast(ctx));
    const path = try rt.resolve(if (dir.len == 0) "." else dir);
    defer rt.gpa.free(path);
    var folder = std.Io.Dir.cwd().openDir(rt.io, path, .{ .iterate = true }) catch return null;
    defer folder.close(rt.io);
    var found: ?[]u8 = null;
    errdefer if (found) |f| gpa.free(f);
    var entries = folder.iterate();
    while (entries.next(rt.io) catch null) |item| {
        if (item.kind == .directory or !std.mem.endsWith(u8, item.name, suffix)) continue;
        if (found) |f| {
            gpa.free(f);
            found = null;
            return try gpa.dupe(u8, "");
        }
        found = try gpa.dupe(u8, item.name);
    }
    return found;
}

/// The runtime's small file reader for `launch_default`: a file by its path from the root, capped, or null when it is not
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

/// Writes `.lcod/launch.zon` (and `.lcod/`) with the current language's default, never over a file that is there. True when it wrote
/// the file; false with a message otherwise.
fn createLaunchFile(rt: *Runtime) Runtime.Error!bool {
    const path = try rt.resolve(".lcod/launch.zon");
    defer rt.gpa.free(path);
    if (rt.statOf(path)) |_| {
        try setDebugMessage(rt, ".lcod/launch.zon already exists", .{});
        return false;
    } else |err| switch (err) {
        error.NotFound => {},
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            try setDebugMessage(rt, "cannot write .lcod/launch.zon", .{});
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
            try setDebugMessage(rt, "cannot write .lcod/launch.zon", .{});
            return false;
        };
    }
    var file = std.Io.Dir.cwd().createFile(rt.io, path, .{ .exclusive = true }) catch |err| {
        const e: anyerror = err;
        if (e == error.PathAlreadyExists) {
            try setDebugMessage(rt, ".lcod/launch.zon already exists", .{});
            return false;
        }
        if (e == error.OutOfMemory) return error.OutOfMemory;
        try setDebugMessage(rt, "cannot write .lcod/launch.zon", .{});
        return false;
    };
    const written = file.writeStreamingAll(rt.io, text);
    file.close(rt.io);
    written catch |err| {
        std.Io.Dir.cwd().deleteFile(rt.io, path) catch {};
        const e: anyerror = err;
        if (e == error.OutOfMemory) return error.OutOfMemory;
        try setDebugMessage(rt, "cannot write .lcod/launch.zon", .{});
        return false;
    };
    try setDebugMessage(rt, "created .lcod/launch.zon: check the program", .{});
    return true;
}

fn closeInput(rt: *Runtime) void {
    if (rt.dap.input) |*in| in.deinit();
    rt.dap.input = null;
}

/// `debug_inspect.program_input`: the line and a line break go to the program, and are echoed to its output.
fn sendProgramInput(rt: *Runtime, line: []const u8) Runtime.Error!void {
    const c = rt.dap.client orelse return setDebugMessage(rt, "not debugging", .{});
    const in = if (rt.dap.input) |*in| in else return setDebugMessage(rt, "no program input: set .input = true in launch.zon", .{});
    if (line.len > max_input_line) return setDebugMessage(rt, "input too long", .{});
    var buffer: [max_input_line + 1]u8 = undefined;
    @memcpy(buffer[0..line.len], line);
    buffer[line.len] = '\n';
    const bytes = buffer[0 .. line.len + 1];
    in.write(bytes) catch |err| return setDebugMessage(rt, "{s}", .{if (err == error.WouldBlock) "the program is not reading its input" else "cannot write to the program"});
    c.session.echoInput(bytes) catch return error.OutOfMemory;
    rt.redraw = true;
}

/// What a start runs: `Runtime.debuggerCommand` (`LCOD_DAP`, then the configuration's own adapter, then the language's, then the default).
fn startAdapter(rt: *const Runtime, config_adapter: []const []const u8, lang: ?syntax.Lang) []const []const u8 {
    return rt.debuggerCommand(config_adapter, lang);
}

/// The one path every start takes: the adapter (`adapter`) in the root, every open buffer's breakpoints, and the session begun with
/// `launch`. A missing adapter, or one that fails to start, is a message and no session.
fn startSession(rt: *Runtime, launch: dap.launch.Launch, adapter: []const []const u8, lang: ?syntax.Lang) Runtime.Error!void {
    const client = dap.Client.start(rt.gpa, rt.io, adapter, rt.root, null) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            const argv0 = if (adapter.len > 0) adapter[0] else "";
            return setDebugMessage(rt, "debug adapter not found: {s}", .{argv0});
        },
    };
    errdefer client.deinit();

    closeInput(rt);
    var input: ?debug_input.Input = null;
    if (launch.input) {
        input = debug_input.Input.create(rt.io) catch |err| {
            client.deinit();
            return setDebugMessage(rt, "{s}", .{if (err == error.Unsupported) "program input needs Linux" else "cannot make the program's input pipe"});
        };
    }
    errdefer if (input) |*in| in.deinit();

    rt.dap.synced.clearRetainingCapacity();
    const infos = try rt.ws.buffers(rt.gpa);
    defer rt.gpa.free(infos);
    for (infos) |info| {
        const p = info.path orelse continue;
        const ed = rt.ws.bufferOf(info.id) orelse continue;
        const specs = try breakpointSpecsOf(ed, rt.gpa);
        defer rt.gpa.free(specs);
        if (specs.len == 0) continue;
        try sendBreakpointSpecs(&client.session, p, specs);
        try rt.dap.synced.append(rt.gpa, info.id);
    }
    var commands_arena: std.heap.ArenaAllocator = .init(rt.gpa);
    defer commands_arena.deinit();
    var commands: std.ArrayList([]const u8) = .empty;
    // `std.Io` wakes a blocked thread with SIGIO, which lldb stops on by default: every Zig program that does input or output would stop.
    if (lang == .zig) try commands.append(commands_arena.allocator(), "process handle SIGIO --stop false --notify false --pass true");
    if (input) |*in| try commands.append(commands_arena.allocator(), try std.fmt.allocPrint(commands_arena.allocator(), "settings set target.input-path {s}", .{in.path()}));
    try client.session.begin(.{ .program = launch.program, .args = launch.args, .cwd = launch.cwd, .pre_run = commands.items, .child_processes = lang != .python });
    // The watches the user added before there was a session now belong to it.
    for (rt.dap.watches.items) |expression| {
        client.session.addWatch(expression) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {},
        };
    }

    try setDebugMessage(rt, "starting debugger", .{});
    rt.dap.client = client;
    rt.dap.input = input;
    rt.dap.stops = 0;
    rt.dap.seen_changes = client.session.changes;
    client.push();
    bumpPanel(rt);
}

/// The configurations of `.lcod/launch.zon` for the launch picker (`launch_info.zig`): the current buffer's language first, the others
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

/// Gives a session one buffer's breakpoints. The runtime refuses a condition or message past `Session.max_expression` before it stores
/// one, so `ExpressionTooLong` cannot come from here; if it somehow did, the adapter keeps the list it had rather than the editor failing.
fn sendBreakpointSpecs(session: *dap.Session, path: []const u8, specs: []const dap.BreakpointSpec) Runtime.Error!void {
    session.setBreakpointSpecs(path, specs) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.ExpressionTooLong => return,
    };
}

/// The breakpoints of one buffer as the session takes them (lines are 1-based), with their conditions and log messages: what
/// `setBreakpointSpecs` is given. The strings are borrowed from the buffer; the caller frees the slice.
fn breakpointSpecsOf(ed: *core.Buffer, gpa: std.mem.Allocator) Runtime.Error![]dap.BreakpointSpec {
    const infos = try ed.breakpointInfos(gpa);
    defer gpa.free(infos);
    const specs = try gpa.alloc(dap.BreakpointSpec, infos.len);
    for (infos, specs) |info, *spec| {
        spec.* = .{ .line = info.line, .condition = info.condition, .log_message = info.log_message };
    }
    return specs;
}

/// Tells the adapter the breakpoints of one buffer (lines are 1-based) when it has a path, or an empty list for a buffer that had some
/// and has none now. Does nothing without a session. Absolute paths: that is what the adapter gets.
fn syncBreakpoints(rt: *Runtime, id: core.BufferId) Runtime.Error!void {
    const c = rt.dap.client orelse return;
    const ed = rt.ws.bufferOf(id) orelse return;
    const specs = try breakpointSpecsOf(ed, rt.gpa);
    defer rt.gpa.free(specs);
    const was = dapSyncedIndex(rt, id) != null;
    const path = rt.ws.pathOf(id) orelse {
        if (was) _ = rt.dap.synced.orderedRemove(dapSyncedIndex(rt, id).?);
        return;
    };
    if (specs.len > 0) {
        try sendBreakpointSpecs(&c.session, path, specs);
        if (!was) try rt.dap.synced.append(rt.gpa, id);
    } else if (was) {
        try sendBreakpointSpecs(&c.session, path, specs);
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

/// One breakpoint of the panel's list: the buffer that holds it, its file and its 1-based line.
const BreakpointPlace = struct { id: core.BufferId, path: []const u8, line: u32 };

/// The breakpoint at `index` of the list the panel shows (`DebugPanel.breakpoints`): every breakpoint of every open buffer that has a
/// file, in the buffers' order and then by line. Null past the last. `path` is borrowed from the workspace.
fn breakpointPlace(rt: *Runtime, index: usize) Runtime.Error!?BreakpointPlace {
    var seen: usize = 0;
    var i: usize = 0;
    while (i < rt.ws.count()) : (i += 1) {
        const id = rt.ws.idAt(i);
        const path = rt.ws.pathOf(id) orelse continue; // a buffer with no file has no row: the adapter cannot be told of it
        const ed = rt.ws.bufferOf(id) orelse continue;
        const lines = try ed.breakpointLines(rt.gpa);
        defer rt.gpa.free(lines);
        for (lines) |line| {
            if (seen == index) return .{ .id = id, .path = path, .line = line };
            seen += 1;
        }
    }
    return null;
}

/// `debug_inspect.goto_breakpoint`: opens the file of the row (it may not be the current buffer) and puts the caret on the line, the view
/// following it. A bad index says so and changes nothing.
fn gotoBreakpoint(rt: *Runtime, index: usize) Runtime.Error!void {
    const place = (try breakpointPlace(rt, index)) orelse return setDebugMessage(rt, "no such breakpoint", .{});
    // The file may not be the current buffer: opening it switches to the buffer that has it.
    _ = (try rt.openFile(place.path)) orelse return;
    try rt.ws.run(.{ .move = .{ .to_line_cell = .{ .line = @intCast(place.line - 1), .cell = 0 } } });
    rt.redraw = true;
}

/// `debug_inspect.remove_breakpoint`: takes the breakpoint of the row off its buffer (no caret move, no change of the current buffer),
/// tells the adapter when there is a session (`syncBreakpoints`), and moves the panel's version. A bad index says so and changes nothing.
fn removeBreakpoint(rt: *Runtime, index: usize) Runtime.Error!void {
    const place = (try breakpointPlace(rt, index)) orelse return setDebugMessage(rt, "no such breakpoint", .{});
    const ed = rt.ws.bufferOf(place.id) orelse return setDebugMessage(rt, "no such breakpoint", .{});
    if (!try ed.removeBreakpointLine(place.line)) return setDebugMessage(rt, "no such breakpoint", .{});
    try syncBreakpoints(rt, place.id);
    bumpBreakpoints(rt);
}

/// `debug_inspect.breakpoint_condition`: sets (empty text clears) the condition of the row's breakpoint, tells the adapter when there is a
/// session and moves the panel's version. A bad index or a text past `Session.max_expression` says so and changes nothing.
fn setBreakpointCondition(rt: *Runtime, what: core.BreakpointText) Runtime.Error!void {
    if (what.text.len > dap.Session.max_expression) return setDebugMessage(rt, "condition too long", .{});
    const place = (try breakpointPlace(rt, what.index)) orelse return setDebugMessage(rt, "no such breakpoint", .{});
    const ed = rt.ws.bufferOf(place.id) orelse return setDebugMessage(rt, "no such breakpoint", .{});
    if (!try ed.setBreakpointCondition(place.line, what.text)) return setDebugMessage(rt, "no such breakpoint", .{});
    try syncBreakpoints(rt, place.id);
    bumpBreakpoints(rt);
}

/// `debug_inspect.breakpoint_log`: the same for the row's log message (a logpoint prints it and does not stop).
fn setBreakpointLog(rt: *Runtime, what: core.BreakpointText) Runtime.Error!void {
    if (what.text.len > dap.Session.max_expression) return setDebugMessage(rt, "message too long", .{});
    const place = (try breakpointPlace(rt, what.index)) orelse return setDebugMessage(rt, "no such breakpoint", .{});
    const ed = rt.ws.bufferOf(place.id) orelse return setDebugMessage(rt, "no such breakpoint", .{});
    if (!try ed.setBreakpointLog(place.line, what.text)) return setDebugMessage(rt, "no such breakpoint", .{});
    try syncBreakpoints(rt, place.id);
    bumpBreakpoints(rt);
}

/// A number for the breakpoint rows the panel would show: a buffer that has a file and breakpoints contributes its id and the hash of
/// its breakpoint lines. 0 when there is no such breakpoint. Cheap enough to compare after every command (it does not allocate).
fn breakpointFingerprint(rt: *const Runtime) u64 {
    var h = std.hash.Wyhash.init(0);
    var buffers: u64 = 0;
    var i: usize = 0;
    while (i < rt.ws.count()) : (i += 1) {
        const id = rt.ws.idAt(i);
        if (rt.ws.pathOf(id) == null) continue;
        const ed = rt.ws.bufferOf(id) orelse continue;
        const hash = ed.breakpointsHash();
        if (hash == 0) continue;
        var id_bits: u32 = @backingInt(id);
        h.update(std.mem.asBytes(&id_bits));
        h.update(std.mem.asBytes(&hash));
        buffers += 1;
    }
    if (buffers == 0) return 0;
    h.update(std.mem.asBytes(&buffers));
    return h.final();
}

/// Compares the breakpoints as they are now with what the panel last showed: when they differ, the rows did, so the version moves.
pub fn checkBreakpoints(rt: *Runtime) void {
    const print = breakpointFingerprint(rt);
    if (print == rt.dap.breakpoints_print) return;
    rt.dap.breakpoints_print = print;
    bumpPanel(rt);
}

/// The breakpoints changed by a command of the debugger's own (a removal): the version moves now, and the fingerprint is brought up to
/// date so the check after the command does not count the same change twice.
fn bumpBreakpoints(rt: *Runtime) void {
    rt.dap.breakpoints_print = breakpointFingerprint(rt);
    bumpPanel(rt);
}

/// Removes the execution mark, if there is one.
fn clearExecution(rt: *Runtime) void {
    const id = rt.dap.exec orelse return;
    if (rt.ws.bufferOf(id)) |ed| ed.setExecutionLine(null) catch {};
    rt.dap.exec = null;
    rt.redraw = true;
}

/// Opens the file a place is in and marks it, with the caret on its line (the view follows). False when the place has no file that exists.
fn placeExecution(rt: *Runtime, loc: dap.Location) Runtime.Error!bool {
    const exists = if (rt.statOf(loc.path)) |_| true else |_| false;
    if (loc.path.len > 0 and exists) {
        if (try rt.openFile(loc.path)) |id| {
            clearExecution(rt);
            if (rt.ws.bufferOf(id)) |ed| ed.setExecutionLine(loc.line) catch {};
            rt.dap.exec = id;
            if (loc.line > 0) {
                try rt.ws.run(.{ .move = .{ .to_line_cell = .{ .line = loc.line - 1, .cell = 0 } } });
            }
            return true;
        }
    }
    return false;
}

/// Shows a stop: opens the file when the frame has one that exists, marks the line, puts the caret there, and says where it is.
fn showStop(rt: *Runtime, loc: dap.Location, reason: []const u8) Runtime.Error!void {
    if (try placeExecution(rt, loc)) {
        return setDebugMessage(rt, "stopped at {s} in {s} ({s}:{d})", .{ reason, loc.name, std.fs.path.basename(loc.path), loc.line });
    }
    try setDebugMessage(rt, "stopped at {s} in {s}", .{ reason, loc.name });
}

/// Shows the frame the user selected: the execution mark and the caret go to its place, and the status line says which frame it is (not the stop's
/// reason, which is not what changed).
fn showFrame(rt: *Runtime, loc: dap.Location, number: usize, total: usize) Runtime.Error!void {
    if (try placeExecution(rt, loc)) {
        return setDebugMessage(rt, "frame {d} of {d} in {s} ({s}:{d})", .{ number, total, loc.name, std.fs.path.basename(loc.path), loc.line });
    }
    try setDebugMessage(rt, "frame {d} of {d} in {s}", .{ number, total, loc.name });
}

/// The most of an adapter's standard error that goes on the status line, which is one row.
const max_adapter_said = 200;

/// One round with the adapter, from `poll`: `Client.update`; a new stop (the session's `stops` counter) opens the stop's file (when it
/// has one that exists), moves its caret to the line (the view follows) and puts the execution mark there, removing it from where it
/// was; the session running again removes the mark; the session ending (`ended`, or the adapter gone) removes it, says how
/// (`exited with code N`, the failure message, or `debug adapter exited`), frees the client and returns to `off`. Without a session it
/// does nothing.
pub fn serviceDap(rt: *Runtime) Runtime.Error!void {
    const c = rt.dap.client orelse return; // nothing to do without a session
    c.update();

    // What the session learned (frames, scopes, variables, watches, the console, output) changes the panel's rows.
    if (c.session.changes != rt.dap.seen_changes) {
        rt.dap.seen_changes = c.session.changes;
        bumpPanel(rt);
    }

    if (c.gone or c.session.state == .ended) {
        clearExecution(rt);
        // Capture what the session knew before its client is freed: a program that ran to the end without ever stopping, with breakpoints
        // the adapter said it could not place, says so (the usual reason a debugger "runs and never stops").
        const stops = rt.dap.stops;
        if (c.session.exit_code) |code| {
            if (stops == 0 and c.session.unverifiedCount() > 0) {
                const text = try unverifiedExitText(rt.gpa, code, &c.session);
                defer rt.gpa.free(text);
                try setDebugMessage(rt, "{s}", .{text});
            } else {
                try setDebugMessage(rt, "exited with code {d}", .{code});
            }
        } else if (c.session.failure.len > 0) {
            try setDebugMessage(rt, "{s}", .{c.session.failure});
        } else {
            // One that died before the program was set up (no `debugpy` in that Python, say) usually says why on its standard error.
            const said = std.mem.trim(u8, c.standardError(), " \t\r\n");
            const line = std.mem.trimEnd(u8, said[0 .. std.mem.indexOfScalar(u8, said, '\n') orelse said.len], "\r");
            if (!c.session.configured and line.len > 0) {
                try setDebugMessage(rt, "debug adapter exited: {s}", .{line[0..@min(line.len, max_adapter_said)]});
            } else {
                try setDebugMessage(rt, "debug adapter exited", .{});
            }
        }
        rt.dap.client = null;
        rt.dap.stops = 0;
        rt.dap.frame_selected = false;
        c.deinit();
        closeInput(rt);
        rt.dap.synced.clearRetainingCapacity();
        rt.redraw = true;
        bumpPanel(rt);
        return;
    }

    if (c.session.state == .running) {
        clearExecution(rt);
        rt.dap.frame_selected = false;
    }

    if (c.session.stops != rt.dap.stops) {
        if (c.session.location) |loc| {
            if (rt.dap.frame_selected) {
                try showFrame(rt, loc, c.session.selected_frame + 1, c.session.frames.len);
            } else {
                try showStop(rt, loc, c.session.reason);
            }
        } else {
            try setDebugMessage(rt, "stopped at {s}", .{c.session.reason});
        }
        rt.dap.stops = c.session.stops;
        rt.dap.frame_selected = false;
        rt.redraw = true;
    }

    // A host that shows the pane asks about each stop; a stopped program with the pane off is left alone.
    if (rt.dap.panel_wanted and c.session.state == .stopped) {
        // A new stop's references mean nothing at the one before: what was toggled there is forgotten (a frame or thread selection keeps it).
        if (!c.session.inspected) rt.dap.toggled.clearRetainingCapacity();
        _ = try c.session.inspect();
    }
}

fn setDebugMessage(rt: *Runtime, comptime fmt: []const u8, args: anytype) Runtime.Error!void {
    const message = try std.fmt.allocPrint(rt.gpa, fmt, args);
    rt.gpa.free(rt.dap.message);
    rt.dap.message = message;
    rt.redraw = true;
}

/// What the status line says when the program ended without a stop and some breakpoints had no code: the exit code, how many, and where
/// (`exited with code 0 without stopping: 2 breakpoints had no code (a.zig:8, a.zig:10)`). The caller frees the text.
fn unverifiedExitText(gpa: std.mem.Allocator, code: i64, s: *const dap.Session) Runtime.Error![]u8 {
    const n = s.unverifiedCount();
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    const w = &out.writer;
    w.print("exited with code {d} without stopping: {d} breakpoint{s} had no code (", .{
        code,
        n,
        if (n == 1) "" else "s",
    }) catch return error.OutOfMemory;
    var i: usize = 0;
    while (s.unverifiedAt(i)) |place| : (i += 1) {
        if (i > 0) w.writeAll(", ") catch return error.OutOfMemory;
        w.print("{s}:{d}", .{ std.fs.path.basename(place.path), place.line }) catch return error.OutOfMemory;
    }
    w.writeAll(")") catch return error.OutOfMemory;
    return out.toOwnedSlice() catch return error.OutOfMemory;
}

pub fn debugPanelVersion(rt: *const Runtime) u64 {
    return rt.dap.panel_version;
}

/// The deepest variable row shown: each level is indented, so further than this a tree is not readable anyway, and a bound keeps a
/// pathological adapter (a list that contains itself) from recursing without end.
const max_variable_depth: u8 = 16;

fn bumpPanel(rt: *Runtime) void {
    rt.dap.panel_version +%= 1;
    rt.redraw = true;
}

fn isToggled(rt: *const Runtime, reference: i64) bool {
    for (rt.dap.toggled.items) |ref| {
        if (ref == reference) return true;
    }
    return false;
}

/// Whether a reference is a scope that is shown without being toggled (every scope the adapter did not call `expensive`).
fn scopeShownByDefault(s: *const dap.Session, reference: i64) bool {
    for (s.scopes) |scope| {
        if (scope.reference == reference) return !scope.expensive;
    }
    return false;
}

/// Whether the variables under `reference` were asked and have not arrived: the row shows that it is loading.
fn variablesPending(s: *const dap.Session, reference: i64) bool {
    for (s.pending.items) |p| {
        switch (p.kind) {
            .variables => if (p.reference == reference and p.gen == s.gen) return true,
            else => {},
        }
    }
    return false;
}

/// Appends one variable and, when it is expanded and its children are known, its children (bounded by `max_variable_depth`).
fn appendVariableRows(
    rt: *const Runtime,
    s: *const dap.Session,
    a: std.mem.Allocator,
    rows: *std.ArrayList(core.DebugVariableRow),
    variables: anytype,
    depth: u8,
) Runtime.Error!void {
    for (variables) |v| {
        const expandable = v.reference != 0;
        const expanded = expandable and isToggled(rt, v.reference);
        const known = s.variablesOf(v.reference) != null;
        try rows.append(a, .{
            .kind = .variable,
            .depth = depth,
            .reference = v.reference,
            .name = try a.dupe(u8, v.name),
            .value = try a.dupe(u8, v.value),
            .type_name = try a.dupe(u8, v.type_name),
            .expandable = expandable,
            .expanded = expanded,
            .loading = expanded and !known and variablesPending(s, v.reference),
        });
        if (expanded and depth < max_variable_depth) {
            if (s.variablesOf(v.reference)) |children| try appendVariableRows(rt, s, a, rows, children, depth + 1);
        }
    }
}

fn buildVariables(rt: *const Runtime, s: *const dap.Session, a: std.mem.Allocator) Runtime.Error![]const core.DebugVariableRow {
    var rows: std.ArrayList(core.DebugVariableRow) = .empty;
    for (s.scopes) |scope| {
        const expanded = scopeShownByDefault(s, scope.reference) != isToggled(rt, scope.reference);
        const known = s.variablesOf(scope.reference) != null;
        try rows.append(a, .{
            .kind = .scope,
            .depth = 0,
            .reference = scope.reference,
            .name = try a.dupe(u8, scope.name),
            .value = "",
            .type_name = "",
            .expandable = true,
            .expanded = expanded,
            .loading = expanded and !known and variablesPending(s, scope.reference),
        });
        if (expanded) {
            if (s.variablesOf(scope.reference)) |variables| try appendVariableRows(rt, s, a, &rows, variables, 1);
        }
    }
    return rows.toOwnedSlice(a);
}

fn buildWatches(s: *const dap.Session, a: std.mem.Allocator) Runtime.Error![]const core.DebugWatchRow {
    const rows = try a.alloc(core.DebugWatchRow, s.watches.items.len);
    for (rows, s.watches.items) |*row, w| {
        row.* = .{
            .expression = try a.dupe(u8, w.expression),
            .value = if (w.value) |value| try a.dupe(u8, value) else "",
            .type_name = try a.dupe(u8, w.type_name),
            .failed = w.failed,
        };
    }
    return rows;
}

fn buildStateWatches(rt: *const Runtime, a: std.mem.Allocator) Runtime.Error![]const core.DebugWatchRow {
    const rows = try a.alloc(core.DebugWatchRow, rt.dap.watches.items.len);
    for (rows, rt.dap.watches.items) |*row, expression| {
        row.* = .{ .expression = try a.dupe(u8, expression), .value = "", .type_name = "", .failed = false };
    }
    return rows;
}

fn buildConsole(s: *const dap.Session, a: std.mem.Allocator) Runtime.Error![]const core.DebugConsoleRow {
    const rows = try a.alloc(core.DebugConsoleRow, s.console.items.len);
    for (rows, s.console.items) |*row, line| {
        row.* = .{ .input = line.input, .text = try a.dupe(u8, line.text) };
    }
    return rows;
}

fn buildOutput(s: *const dap.Session, a: std.mem.Allocator) Runtime.Error![]const []const u8 {
    const rows = try a.alloc([]const u8, s.output.items.len);
    for (rows, s.output.items) |*row, piece| row.* = try a.dupe(u8, piece);
    return rows;
}

fn buildFrames(s: *const dap.Session, a: std.mem.Allocator) Runtime.Error![]const core.DebugFrameRow {
    const rows = try a.alloc(core.DebugFrameRow, s.frames.len);
    for (rows, s.frames, 0..) |*row, frame, i| {
        const text = if (frame.path.len == 0)
            try a.dupe(u8, frame.name)
        else
            try std.fmt.allocPrint(a, "{s}  {s}:{d}", .{ frame.name, std.fs.path.basename(frame.path), frame.line });
        row.* = .{ .text = text, .selected = i == s.selected_frame };
    }
    return rows;
}

fn buildThreads(s: *const dap.Session, a: std.mem.Allocator) Runtime.Error![]const core.DebugThreadRow {
    const rows = try a.alloc(core.DebugThreadRow, s.threads.len);
    for (rows, s.threads) |*row, thread| {
        row.* = .{
            .text = try std.fmt.allocPrint(a, "{s} ({d})", .{ thread.name, thread.id }),
            .id = thread.id,
            .selected = thread.id == s.thread_id,
        };
    }
    return rows;
}

/// Every breakpoint of every open buffer that has a file, in the buffers' order and then by line, with whether the adapter placed it (all
/// of them are when there is no session) and its condition and log message.
fn buildBreakpoints(rt: *Runtime, s: ?*const dap.Session, a: std.mem.Allocator) Runtime.Error![]const core.DebugBreakpointRow {
    var rows: std.ArrayList(core.DebugBreakpointRow) = .empty;
    var i: usize = 0;
    while (i < rt.ws.count()) : (i += 1) {
        const id = rt.ws.idAt(i);
        const path = rt.ws.pathOf(id) orelse continue;
        const ed = rt.ws.bufferOf(id) orelse continue;
        const infos = try ed.breakpointInfos(rt.gpa);
        defer rt.gpa.free(infos);
        for (infos) |info| try rows.append(a, .{
            .text = try std.fmt.allocPrint(a, "{s}:{d}", .{ std.fs.path.basename(path), info.line }),
            .path = try a.dupe(u8, path),
            .line = info.line,
            .verified = if (s) |session| session.breakpointVerified(path, info.line) else true,
            .condition = try a.dupe(u8, info.condition),
            .log_message = try a.dupe(u8, info.log_message),
        });
    }
    return rows.toOwnedSlice(a);
}

pub fn fillDebugPanel(rt: *Runtime, panel: *core.DebugPanel) Runtime.Error!void {
    const a = panel.arena.allocator();
    const c = rt.dap.client;

    panel.active = if (c) |cl| cl.session.state != .idle and cl.session.state != .ended else false;
    panel.stopped = if (c) |cl| cl.session.state == .stopped else false;

    // The user's breakpoints, with or without a session (the list is the user's, not the session's); the session only says which are placed.
    panel.breakpoints = try buildBreakpoints(rt, if (c) |cl| &cl.session else null, a);

    if (c) |cl| {
        const s = &cl.session;
        if (panel.stopped) {
            panel.frames = try buildFrames(s, a);
            panel.frames_truncated = s.frames_truncated;
            if (s.threads.len > 1) panel.threads = try buildThreads(s, a);
            panel.variables = try buildVariables(rt, s, a);
        }
        panel.takes_input = rt.dap.input != null;
        // The output is the program's, not a stop's: it grows while the program runs.
        panel.output = try buildOutput(s, a);
        // The watches and the console are not a stop's: they stay while the program runs and between stops.
        panel.watches = try buildWatches(s, a);
        panel.console = try buildConsole(s, a);
    } else {
        // No session yet (or any more): the watches the user typed are kept here, with no value until a stop evaluates them.
        panel.watches = try buildStateWatches(rt, a);
    }
}
