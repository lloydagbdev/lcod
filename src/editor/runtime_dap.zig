//! Debugging: the adapter session, its breakpoints and execution mark, and what it says for the status line. This holds that
//! concern's state (`Runtime.dap`) and its functions; `runtime.zig` keeps an alias for each one it still calls.
const std = @import("std");
const core = @import("root.zig");
const Runtime = @import("runtime.zig").Runtime;
const dap = @import("dap");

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
    /// `FUGON_DAP` was set by the host: it replaces every adapter (`Runtime.debuggerCommand`). TODO: set by `configureServers`.
    command_from_env: bool = false,
    /// The file index of the configuration run last in this session (`launch.zon`), null before one was. TODO: set by the start commands.
    last_launch: ?usize = null,

    pub fn deinit(self: *State, gpa: std.mem.Allocator) void {
        if (self.client) |c| c.deinit();
        gpa.free(self.message);
        self.synced.deinit(gpa);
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
/// - `debug_start`: needs `dap.enabled` and no session. Reads `.fugon/launch.json` under the root (`dap.launch.parse`); a missing or bad
///   file, an adapter that is not installed, or debugging off, leaves a message and no session. Otherwise starts the adapter
///   (`dap.command`, in the root), gives it every open buffer's breakpoints, and begins the session with the launch.
/// - `debug_continue`, `debug_next`, `debug_step_in`, `debug_step_out`: when the session is stopped, the breakpoints of every buffer
///   are synchronised first (lines move with edits), then the session's `resumeRun`, `stepOver`, `stepIn`, `stepOut`; otherwise
///   the message is "not stopped".
/// - `debug_stop`: ends the session (`Session.terminate`), frees the client, clears the execution mark, says "stopped debugging".
/// Every message goes to `dap.message` (`setDebugMessage`), and `redraw` is set when state or message changes.
pub fn runDebug(rt: *Runtime, cmd: core.Command) Runtime.Error!void {
    switch (cmd) {
        .debug_breakpoint => {
            _ = try rt.ws.current().toggleBreakpoint();
            try syncBreakpoints(rt, rt.ws.currentId());
            rt.redraw = true;
        },
        .debug_start => {
            if (!rt.dap.enabled) return setDebugMessage(rt, "debugging is off", .{});
            if (rt.dap.client != null) return setDebugMessage(rt, "already debugging", .{});

            const path = try rt.resolve(".fugon/launch.json");
            defer rt.gpa.free(path);
            const r = rt.read(path) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.NotFound => return setDebugMessage(rt, "no .fugon/launch.json", .{}),
                else => return setDebugMessage(rt, "bad .fugon/launch.json", .{}),
            };
            defer rt.gpa.free(r.bytes);
            if (!std.unicode.utf8ValidateSlice(r.bytes)) return setDebugMessage(rt, "bad .fugon/launch.json", .{});
            var launch = dap.launch.parse(rt.gpa, r.bytes, rt.root) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return setDebugMessage(rt, "bad .fugon/launch.json", .{}),
            };
            defer launch.deinit();

            const client = dap.Client.start(rt.gpa, rt.io, rt.dap.command, rt.root, null) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => {
                    const argv0 = if (rt.dap.command.len > 0) rt.dap.command[0] else "";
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
        },
        .debug_start_with, .debug_start_builtin, .debug_create_launch => @panic("TODO"),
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
