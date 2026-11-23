//! The conversation with a debug adapter, as a state machine with no I/O: messages the adapter sent go in (`receive`), messages to send
//! come out (`takeOutgoing`), and what the debugger is doing (`state`, where the program is stopped, what it printed) can be read. The
//! process and its pipes are `rpc`'s `Transport`; a client (later) joins the two. `session_test.zig` is the specification.
//!
//! The order of the conversation, as `lldb-dap` wants it (and the Debug Adapter Protocol allows):
//!   1. `initialize` is sent first (`begin`).
//!   2. When its response comes, `launch` is sent at once, **without waiting for the launch response**: the adapter answers `launch`
//!      only after `configurationDone`.
//!   3. The adapter then sends the `initialized` event: the breakpoints are sent (`setBreakpoints`, one request per file that has
//!      any), and then `configurationDone`. The program starts to run only now.
//!   4. A `stopped` event (a breakpoint, a step) names a thread; `stackTrace` for one frame asks where; its response is the location.
//!   5. `continue`, `next`, `stepIn` and `stepOut` are sent for that thread; the adapter says `continued` and later `stopped` again.
//!   6. `terminated` or `exited` ends it; the client answers with `disconnect`.
//! Lines are 1-based on the wire and here (`linesStartAt1`).
const std = @import("std");

pub const State = enum {
    /// Nothing started.
    idle,
    /// `initialize` or `launch` is out; the program is not running yet.
    starting,
    running,
    /// Paused at a breakpoint or after a step: `location` says where, once the adapter has answered `stackTrace`.
    stopped,
    /// The program or the adapter is gone, or the launch failed (see `failure`).
    ended,
};

/// What to run. Borrowed: the session copies what it keeps.
pub const Launch = struct {
    program: []const u8,
    args: []const []const u8 = &.{},
    cwd: []const u8,
};

/// Where the program is stopped: the top frame. Owned by the session; valid until the program moves on.
pub const Location = struct {
    /// The source file's path as the adapter gave it; empty when the frame has no source (a system library).
    path: []u8,
    /// 1-based.
    line: usize,
    /// The function, as the adapter names it.
    name: []u8,
};

/// One frame of the stopped thread's stack, innermost first (`Session.frames`). Owned by the session.
pub const Frame = struct {
    /// The adapter's id for it: what `scopes` and `evaluate` are asked about.
    id: i64,
    name: []u8,
    /// The source file's path as the adapter gave it; empty when the frame has no source.
    path: []u8,
    /// 1-based; 0 when the adapter gave none.
    line: usize,
};

pub const Thread = struct { id: i64, name: []u8 };

/// A group of variables of one frame (Locals, Arguments, Registers...).
pub const Scope = struct {
    name: []u8,
    /// What `variables` is asked about.
    reference: i64,
    /// The adapter says fetching it is costly (registers, globals): its variables are fetched only when asked (`Session.expand`).
    expensive: bool,
};

pub const Variable = struct {
    name: []u8,
    value: []u8,
    /// The type, as the adapter writes it; empty when it gave none.
    type_name: []u8,
    /// Not 0: it has children (a struct's fields, an array's elements) that `Session.expand` fetches.
    reference: i64,
};

/// An expression the user watches, and what it was last worth.
pub const Watch = struct {
    expression: []u8,
    /// Null until it is evaluated at a stop (and again after the program goes on).
    value: ?[]u8 = null,
    type_name: []u8 = &.{},
    reference: i64 = 0,
    /// The adapter refused it: `value` is its message.
    failed: bool = false,
};

/// One line of the debug console: what was typed, or what the adapter answered.
pub const ConsoleLine = struct { input: bool, text: []u8 };

/// What one request we sent was for, so its answer can be routed by `request_seq`.
const Kind = enum {
    initialize,
    launch,
    set_breakpoints,
    configuration_done,
    stack_trace,
    next,
    step_in,
    step_out,
    continue_run,
    disconnect,
};

const Pending = struct {
    seq: i64,
    kind: Kind,
};

/// What to launch, copied from the caller's `Launch`.
const OwnedLaunch = struct {
    program: []u8,
    args: [][]u8,
    cwd: []u8,
};

/// The breakpoints of one file: all of them, replacing the earlier list.
const FileBreakpoints = struct {
    path: []u8,
    lines: []u32,
};

const BreakpointArgument = struct { line: u32 };

pub const Session = struct {
    gpa: std.mem.Allocator,
    state: State = .idle,
    /// Where the program is stopped, while `state == .stopped` and the adapter has answered `stackTrace`; null otherwise.
    location: ?Location = null,
    /// How many times a location has been learned: a host compares it with the last one it showed, to know there is a new stop.
    stops: u64 = 0,
    /// Why the program last stopped (`breakpoint`, `step`, ...), copied; empty before the first stop.
    reason: []u8 = &.{},
    /// The program's exit code, when the adapter said (`exited`).
    exit_code: ?i64 = null,
    /// Why starting failed (the adapter's message, copied); empty when it did not.
    failure: []u8 = &.{},

    // Private bookkeeping. An implementation may add fields and helpers; the public ones above and the methods below are the contract.
    next_seq: i64 = 1,
    outbox: std.ArrayList([]u8) = .empty,
    outbox_at: usize = 0,
    /// What to launch, until the `initialize` answer makes it go out.
    launch: ?OwnedLaunch = null,
    /// The breakpoints remembered per file, in the order they were first set.
    breakpoints: std.ArrayList(FileBreakpoints) = .empty,
    /// Requests sent and not answered yet.
    pending: std.ArrayList(Pending) = .empty,
    /// The adapter has sent `initialized`: breakpoints go out as they are set.
    configured: bool = false,
    /// The thread of the last stop (`stopped`).
    thread_id: i64 = 0,
    /// What the program printed, oldest first; at most `max_output` pieces.
    output: std.ArrayList([]u8) = .empty,

    /// What the inspection of a stop has learned (`inspect`): nothing is asked until `inspect` is called, so a host that shows no debug pane pays nothing. All of it
    /// belongs to the current stop and is cleared when the program goes on (`continued`, a step, `terminate`).
    frames: []Frame = &.{},
    /// The adapter has more frames than `max_frames`.
    frames_truncated: bool = false,
    threads: []Thread = &.{},
    /// The frame the user looks at (an index of `frames`): `location` is its place, and `scopes` are its.
    selected_frame: usize = 0,
    scopes: []Scope = &.{},
    /// What the user watches: it survives the program going on, its values do not.
    watches: std.ArrayList(Watch) = .empty,
    /// The debug console, oldest first, at most `max_console` lines.
    console: std.ArrayList(ConsoleLine) = .empty,

    /// The most `output` pieces that are kept (the oldest are dropped).
    const max_output = 100;
    /// The most frames asked for: a deep recursion shows its innermost ones.
    pub const max_frames = 100;
    /// The most variables of one `variables` answer that are kept.
    pub const max_variables = 200;
    /// The most expressions watched.
    pub const max_watches = 50;
    /// The longest expression, in bytes (a watch or a console line).
    pub const max_expression = 1024;
    /// The most console lines kept.
    pub const max_console = 200;

    pub fn init(gpa: std.mem.Allocator) Session {
        return .{ .gpa = gpa };
    }

    pub fn deinit(s: *Session) void {
        for (s.outbox.items[s.outbox_at..]) |b| s.gpa.free(b);
        s.outbox.deinit(s.gpa);
        if (s.location) |l| {
            s.gpa.free(l.path);
            s.gpa.free(l.name);
        }
        s.gpa.free(s.reason);
        s.gpa.free(s.failure);
        s.freeLaunch();
        for (s.breakpoints.items) |b| {
            s.gpa.free(b.path);
            s.gpa.free(b.lines);
        }
        s.breakpoints.deinit(s.gpa);
        s.pending.deinit(s.gpa);
        for (s.output.items) |piece| s.gpa.free(piece);
        s.output.deinit(s.gpa);
    }

    /// The next message to send (a body, without framing), owned by the caller; null when there is none.
    pub fn takeOutgoing(s: *Session) ?[]u8 {
        if (s.outbox_at >= s.outbox.items.len) {
            s.outbox.clearRetainingCapacity();
            s.outbox_at = 0;
            return null;
        }
        const b = s.outbox.items[s.outbox_at];
        s.outbox_at += 1;
        return b;
    }

    // ---- what goes out ----

    /// A request with arguments.
    fn sendRequest(s: *Session, kind: Kind, command: []const u8, arguments: anytype) !void {
        const seq = s.next_seq;
        const body = try std.json.Stringify.valueAlloc(s.gpa, .{
            .seq = seq,
            .type = "request",
            .command = command,
            .arguments = arguments,
        }, .{});
        errdefer s.gpa.free(body);
        try s.pending.append(s.gpa, .{ .seq = seq, .kind = kind });
        errdefer _ = s.pending.pop();
        try s.outbox.append(s.gpa, body);
        s.next_seq = seq + 1;
    }

    /// A request without arguments (the `arguments` field is left out entirely).
    fn sendBareRequest(s: *Session, kind: Kind, command: []const u8) !void {
        const seq = s.next_seq;
        const body = try std.json.Stringify.valueAlloc(s.gpa, .{
            .seq = seq,
            .type = "request",
            .command = command,
        }, .{});
        errdefer s.gpa.free(body);
        try s.pending.append(s.gpa, .{ .seq = seq, .kind = kind });
        errdefer _ = s.pending.pop();
        try s.outbox.append(s.gpa, body);
        s.next_seq = seq + 1;
    }

    fn sendLaunch(s: *Session) !void {
        const l = s.launch orelse return;
        try s.sendRequest(.launch, "launch", .{
            .program = l.program,
            .args = l.args,
            .cwd = l.cwd,
            .stopOnEntry = false,
        });
    }

    fn sendBreakpoints(s: *Session, path: []const u8, lines: []const u32) !void {
        var list: std.ArrayList(BreakpointArgument) = .empty;
        defer list.deinit(s.gpa);
        for (lines) |line| try list.append(s.gpa, .{ .line = line });
        try s.sendRequest(.set_breakpoints, "setBreakpoints", .{
            .source = .{ .path = path },
            .breakpoints = list.items,
        });
    }

    // ---- what is remembered ----

    fn freeLaunch(s: *Session) void {
        if (s.launch) |l| {
            s.gpa.free(l.program);
            freeArgs(s.gpa, l.args);
            s.gpa.free(l.cwd);
            s.launch = null;
        }
    }

    fn freeArgs(gpa: std.mem.Allocator, args: [][]u8) void {
        for (args) |a| gpa.free(a);
        gpa.free(args);
    }

    fn dupeArgs(gpa: std.mem.Allocator, args: []const []const u8) ![][]u8 {
        const out = try gpa.alloc([]u8, args.len);
        var done: usize = 0;
        errdefer {
            for (out[0..done]) |a| gpa.free(a);
            gpa.free(out);
        }
        for (args, 0..) |a, i| {
            out[i] = try gpa.dupe(u8, a);
            done = i + 1;
        }
        return out;
    }

    fn setReason(s: *Session, reason: []const u8) !void {
        const copy = try s.gpa.dupe(u8, reason);
        s.gpa.free(s.reason);
        s.reason = copy;
    }

    fn setFailure(s: *Session, message: []const u8) !void {
        const copy = try s.gpa.dupe(u8, message);
        s.gpa.free(s.failure);
        s.failure = copy;
    }

    fn clearLocation(s: *Session) void {
        if (s.location) |l| {
            s.gpa.free(l.path);
            s.gpa.free(l.name);
            s.location = null;
        }
    }

    fn setLocation(s: *Session, path: []const u8, line: usize, name: []const u8) !void {
        const p = try s.gpa.dupe(u8, path);
        errdefer s.gpa.free(p);
        const n = try s.gpa.dupe(u8, name);
        errdefer s.gpa.free(n);
        s.clearLocation();
        s.location = .{ .path = p, .line = line, .name = n };
    }

    fn keepOutput(s: *Session, text: []const u8) !void {
        const copy = try s.gpa.dupe(u8, text);
        errdefer s.gpa.free(copy);
        try s.output.append(s.gpa, copy);
        if (s.output.items.len > max_output) {
            s.gpa.free(s.output.items[0]);
            _ = s.output.orderedRemove(0);
        }
    }

    // ---- the conversation ----

    /// Starts the conversation: queues `initialize`, remembers what to launch. State: `starting`.
    pub fn begin(s: *Session, launch: Launch) !void {
        s.freeLaunch();
        const owned: OwnedLaunch = blk: {
            const program = try s.gpa.dupe(u8, launch.program);
            errdefer s.gpa.free(program);
            const cwd = try s.gpa.dupe(u8, launch.cwd);
            errdefer s.gpa.free(cwd);
            const args = try dupeArgs(s.gpa, launch.args);
            errdefer freeArgs(s.gpa, args);
            break :blk .{ .program = program, .args = args, .cwd = cwd };
        };
        s.launch = owned;
        try s.sendRequest(.initialize, "initialize", .{
            .clientID = "fugon",
            .adapterID = "fugon",
            .linesStartAt1 = true,
            .columnsStartAt1 = true,
            .pathFormat = "path",
        });
        s.state = .starting;
    }

    /// The breakpoints of one file: all of them, replacing what was set for that file (an empty list clears it). Remembered, and sent when
    /// the adapter is ready for them (at the `initialized` event) or, if it already is, at once.
    pub fn setBreakpoints(s: *Session, path: []const u8, lines: []const u32) !void {
        const owned: FileBreakpoints = blk: {
            const p = try s.gpa.dupe(u8, path);
            errdefer s.gpa.free(p);
            const l = try s.gpa.dupe(u32, lines);
            errdefer s.gpa.free(l);
            break :blk .{ .path = p, .lines = l };
        };

        var found: ?usize = null;
        for (s.breakpoints.items, 0..) |b, i| {
            if (std.mem.eql(u8, b.path, path)) {
                found = i;
                break;
            }
        }
        if (found) |i| {
            const old = s.breakpoints.items[i];
            s.gpa.free(old.path);
            s.gpa.free(old.lines);
            s.breakpoints.items[i] = owned;
        } else {
            s.breakpoints.append(s.gpa, owned) catch |err| {
                s.gpa.free(owned.path);
                s.gpa.free(owned.lines);
                return err;
            };
        }

        // Once the adapter said `initialized` it wants the breakpoints as they are set; before that they wait.
        if (s.configured) try s.sendBreakpoints(owned.path, owned.lines);
    }

    /// One message from the adapter (a body, without framing).
    pub fn receive(s: *Session, body: []const u8) !void {
        var parsed = std.json.parseFromSlice(std.json.Value, s.gpa, body, .{}) catch return; // not JSON: ignored
        defer parsed.deinit();
        const msg = parsed.value;
        const kind = getString(msg, "type") orelse return;
        if (std.mem.eql(u8, kind, "response")) return s.receiveResponse(msg);
        if (std.mem.eql(u8, kind, "event")) return s.receiveEvent(msg);
        if (std.mem.eql(u8, kind, "request")) return s.receiveRequest(msg);
    }

    fn receiveResponse(s: *Session, msg: std.json.Value) !void {
        const request_seq = getInt(msg, "request_seq") orelse return;
        var at: ?usize = null;
        for (s.pending.items, 0..) |p, i| {
            if (p.seq == request_seq) {
                at = i;
                break;
            }
        }
        const i = at orelse return; // nobody asked for this answer
        const kind = s.pending.items[i].kind;
        _ = s.pending.orderedRemove(i);

        const success = if (get(msg, "success")) |v| v == .bool and v.bool else false;
        const message = getString(msg, "message") orelse "";
        switch (kind) {
            .initialize => {
                if (!success) {
                    s.state = .ended;
                    try s.setFailure(message);
                    return;
                }
                if (s.state == .starting) try s.sendLaunch();
            },
            .launch => {
                if (!success) {
                    s.state = .ended;
                    try s.setFailure(message);
                    return;
                }
                if (s.state != .ended) s.state = .running;
            },
            .stack_trace => {
                if (success) try s.receiveStackTrace(get(msg, "body") orelse return);
            },
            else => {},
        }
    }

    /// The top frame of a `stackTrace` answer: where the program stopped.
    fn receiveStackTrace(s: *Session, body: std.json.Value) !void {
        // an answer that comes after the program went on is about a stop that is over
        if (s.state != .stopped) return;
        const frames = get(body, "stackFrames") orelse {
            s.clearLocation();
            return;
        };
        if (frames != .array or frames.array.items.len == 0) {
            s.clearLocation();
            return;
        }
        const frame = frames.array.items[0];
        const name = getString(frame, "name") orelse "";
        const line: usize = @intCast(@max(0, getInt(frame, "line") orelse 0));
        var path: []const u8 = "";
        if (get(frame, "source")) |source| path = getString(source, "path") orelse "";
        try s.setLocation(path, line, name);
        s.stops += 1;
    }

    fn receiveEvent(s: *Session, msg: std.json.Value) !void {
        const name = getString(msg, "event") orelse return;
        const body = get(msg, "body") orelse std.json.Value{ .null = {} };
        if (std.mem.eql(u8, name, "initialized")) {
            s.configured = true;
            for (s.breakpoints.items) |b| {
                if (b.lines.len == 0) continue; // nothing there
                try s.sendBreakpoints(b.path, b.lines);
            }
            try s.sendBareRequest(.configuration_done, "configurationDone");
            return;
        }
        if (std.mem.eql(u8, name, "stopped")) {
            s.state = .stopped;
            s.thread_id = getInt(body, "threadId") orelse 0;
            try s.setReason(getString(body, "reason") orelse "");
            try s.sendRequest(.stack_trace, "stackTrace", .{
                .threadId = s.thread_id,
                .levels = 1,
            });
            return;
        }
        if (std.mem.eql(u8, name, "continued")) {
            s.state = .running;
            s.clearLocation();
            return;
        }
        if (std.mem.eql(u8, name, "terminated")) {
            // the client already said disconnect when it ended it itself: not twice
            const said = s.state == .ended;
            s.state = .ended;
            if (!said) try s.sendBareRequest(.disconnect, "disconnect");
            return;
        }
        if (std.mem.eql(u8, name, "exited")) {
            if (getInt(body, "exitCode")) |code| s.exit_code = code;
            return;
        }
        if (std.mem.eql(u8, name, "output")) {
            const category = getString(body, "category") orelse return; // the console's own chatter
            if (!std.mem.eql(u8, category, "stdout") and !std.mem.eql(u8, category, "stderr")) return;
            try s.keepOutput(getString(body, "output") orelse "");
            return;
        }
    }

    /// A request of the adapter's own: it waits for an answer, and we have nothing to give.
    fn receiveRequest(s: *Session, msg: std.json.Value) !void {
        const request_seq = getInt(msg, "seq") orelse return;
        const command = getString(msg, "command") orelse return;
        const seq = s.next_seq;
        const body = try std.json.Stringify.valueAlloc(s.gpa, .{
            .seq = seq,
            .type = "response",
            .request_seq = request_seq,
            .success = false,
            .command = command,
            .message = "not supported",
        }, .{});
        errdefer s.gpa.free(body);
        try s.outbox.append(s.gpa, body);
        s.next_seq = seq + 1;
    }

    // ---- moving the program ----

    /// Queues one of the thread's movement requests, when there is a stopped thread to move. False when there is not.
    fn move(s: *Session, kind: Kind, command: []const u8) !bool {
        if (s.state != .stopped) return false;
        try s.sendRequest(kind, command, .{ .threadId = s.thread_id });
        return true;
    }

    /// `continue` for the stopped thread. False, and nothing queued, when the program is not stopped.
    pub fn resumeRun(s: *Session) !bool {
        return s.move(.continue_run, "continue");
    }

    /// `next` (step over a line) for the stopped thread. False when the program is not stopped.
    pub fn stepOver(s: *Session) !bool {
        return s.move(.next, "next");
    }

    /// `stepIn` for the stopped thread. False when the program is not stopped.
    pub fn stepIn(s: *Session) !bool {
        return s.move(.step_in, "stepIn");
    }

    /// `stepOut` for the stopped thread. False when the program is not stopped.
    pub fn stepOut(s: *Session) !bool {
        return s.move(.step_out, "stepOut");
    }

    /// Ends the debugging: queues `disconnect` with `terminateDebuggee` and goes to `ended` at once. Nothing when it has not started or
    /// has ended.
    pub fn terminate(s: *Session) !void {
        if (s.state != .starting and s.state != .running and s.state != .stopped) return;
        try s.sendRequest(.disconnect, "disconnect", .{ .terminateDebuggee = true });
        s.state = .ended;
    }

    // ---- looking at a stop (the debug pane's data). All of it is lazy: nothing is sent until `inspect`. ----

    /// Asks about the current stop: all its frames (`max_frames`, innermost first) and the threads, once per stop (a second call for the same stop sends nothing).
    /// When the frames arrive the scopes of the selected frame are asked, when those arrive the variables of every scope that is not `expensive`, and each watch
    /// is evaluated in the selected frame. False, and nothing sent, when the program is not stopped.
    pub fn inspect(s: *Session) !bool {
        _ = s;
        @panic("TODO");
    }

    /// The user looks at frame `index`: `location` becomes its place (and `stops` counts it, so a host shows it), its scopes, variables and the watches are asked
    /// again. False when there is no such frame (nothing changes).
    pub fn selectFrame(s: *Session, index: usize) !bool {
        _ = .{ s, index };
        @panic("TODO");
    }

    /// Makes `id` the thread the stepping and the stack are about, and asks its stack. False when the program is not stopped or the thread is not in `threads`.
    pub fn selectThread(s: *Session, id: i64) !bool {
        _ = .{ s, id };
        @panic("TODO");
    }

    /// The variables under `reference` (a scope's or a variable's), once they have arrived; null before that.
    pub fn variablesOf(s: *const Session, reference: i64) ?[]const Variable {
        _ = .{ s, reference };
        @panic("TODO");
    }

    /// Asks for the variables under `reference` unless they are known or already asked for. False when not stopped. At most `max_variables` are kept.
    pub fn expand(s: *Session, reference: i64) !bool {
        _ = .{ s, reference };
        @panic("TODO");
    }

    /// Watches `expression`; evaluated at once when the program is stopped and its frames are known, else at the next stop. `error.ExpressionTooLong` past
    /// `max_expression` bytes, `error.TooManyWatches` past `max_watches`, `error.EmptyExpression` for blank text; the same expression twice is one watch.
    pub fn addWatch(s: *Session, expression: []const u8) !void {
        _ = .{ s, expression };
        @panic("TODO");
    }

    pub fn removeWatch(s: *Session, index: usize) bool {
        _ = .{ s, index };
        @panic("TODO");
    }

    /// Evaluates `expression` in the selected frame for the debug console: the line typed and then the adapter's answer (or its error message) are added to `console`.
    /// False when the program is not stopped or has no frames yet. The same limits on the expression as `addWatch`.
    pub fn evaluateRepl(s: *Session, expression: []const u8) !bool {
        _ = .{ s, expression };
        @panic("TODO");
    }

    /// The next piece of what the program printed (the adapter's `output` events of category `stdout` and `stderr`), owned by the
    /// caller, oldest first; null when there is none. At most the last 100 pieces are kept.
    pub fn takeOutput(s: *Session) ?[]u8 {
        if (s.output.items.len == 0) return null;
        return s.output.orderedRemove(0);
    }
};

// ----------------------------------------------------------------- JSON

/// `v.object.get(key)` that tolerates a non-object.
fn get(v: std.json.Value, key: []const u8) ?std.json.Value {
    if (v != .object) return null;
    return v.object.get(key);
}

fn getString(v: std.json.Value, key: []const u8) ?[]const u8 {
    const x = get(v, key) orelse return null;
    return if (x == .string) x.string else null;
}

fn getInt(v: std.json.Value, key: []const u8) ?i64 {
    const x = get(v, key) orelse return null;
    return if (x == .integer) x.integer else null;
}

test {
    _ = @import("session_test.zig");
    _ = @import("session_inspect_test.zig");
}
