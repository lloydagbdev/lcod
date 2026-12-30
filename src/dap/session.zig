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
    /// Commands for the adapter to run before the program starts (`lldb-dap`'s `preRunCommands`; another adapter ignores them).
    pre_run: []const []const u8 = &.{},
    /// False asks `debugpy` to leave the processes the program starts alone (`subProcess`). Left to itself it holds each child until a
    /// client attaches to it, which this session does not do, so the program never goes on.
    child_processes: bool = true,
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
    /// The top frame only (`levels: 1`), sent by the `stopped` event: where the program is.
    stack_trace,
    /// All the frames of the selected thread (`levels: max_frames`), sent by `inspect` and `selectThread`.
    frames,
    threads,
    scopes,
    variables,
    /// One watch's value: `index` in `Session.watches`.
    evaluate_watch,
    /// A line typed in the debug console.
    evaluate_repl,
    next,
    step_in,
    step_out,
    continue_run,
    disconnect,
};

const Pending = struct {
    seq: i64,
    kind: Kind,
    /// The stop generation it was asked in: an answer from an earlier stop, or after the program went on, is dropped.
    gen: u64,
    /// The `variablesReference` of a `.variables` request.
    reference: i64 = 0,
    /// The index in `Session.watches` of a `.evaluate_watch` request.
    index: usize = 0,
    /// The file whose breakpoints a `.set_breakpoints` request is about (an index of `Session.breakpoints`), and the revision it was sent for:
    /// an answer to a request that a newer `setBreakpoints` for the file replaced is dropped.
    bp_file: usize = 0,
    bp_revision: u64 = 0,
};

/// One reference's variables, kept after their `variables` answer (at most `max_variable_sets` of them).
const VariableSet = struct {
    reference: i64,
    variables: []Variable,
};

/// What to launch, copied from the caller's `Launch`.
const OwnedLaunch = struct {
    program: []u8,
    args: [][]u8,
    cwd: []u8,
    pre_run: [][]u8,
    child_processes: bool,
};

/// What the adapter said about one breakpoint of a file: its id (used by the `breakpoint` event) and whether it placed it. Unknown is
/// verified: only an explicit `verified: false` makes a breakpoint unverified.
const BreakpointEntry = struct { id: ?i64 = null, verified: bool = true };

/// The breakpoints of one file: all of them, replacing the earlier list, and what the adapter said about each in the order they were
/// sent. `conditions` and `logs` go with `lines` (empty for a breakpoint with none); `revision` tells a late answer to an older request apart.
const FileBreakpoints = struct {
    path: []u8,
    lines: []u32,
    conditions: [][]u8,
    logs: [][]u8,
    entries: []BreakpointEntry,
    revision: u64 = 0,
};

/// A breakpoint the adapter said it could not place: the file as it was sent, and the line (1-based).
pub const Unverified = struct { path: []const u8, line: u32 };

/// One breakpoint as the user set it: a line, and optionally a condition (the adapter stops only when it is true) or a log message (a logpoint: the adapter
/// prints it, with `{expression}` pieces evaluated, and does not stop). Empty means none. Borrowed: the session copies what it keeps.
pub const BreakpointSpec = struct {
    line: u32,
    condition: []const u8 = "",
    log_message: []const u8 = "",
};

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
    /// The revision given to the last `setBreakpoints`: a request carries the revision it was sent for.
    bp_revision: u64 = 0,
    /// Requests sent and not answered yet.
    pending: std.ArrayList(Pending) = .empty,
    /// The adapter has sent `initialized`: breakpoints go out as they are set.
    configured: bool = false,
    /// The thread of the last stop (`stopped`).
    thread_id: i64 = 0,
    /// What the program printed, oldest first; at most `max_output` pieces.
    output: std.ArrayList([]u8) = .empty,
    /// Counts stops and the program going on. Every pending request remembers it, so an answer to an earlier stop is not applied to this one.
    gen: u64 = 0,
    /// `inspect` was called for this stop: the frames and threads are asked once.
    inspected: bool = false,
    /// Variables answers kept by `variablesReference`; cleared with the stop.
    variable_sets: std.ArrayList(VariableSet) = .empty,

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
    /// Bumped whenever something the inspection shows changes (an answer was applied, the stop was cleared, a watch added or removed):
    /// a host compares it to know when to rebuild its panel. It never moves for an answer from an earlier stop.
    changes: u64 = 0,

    /// The most `output` pieces that are kept (the oldest are dropped).
    const max_output = 100;
    /// The most frames asked for: a deep recursion shows its innermost ones.
    pub const max_frames = 100;
    /// The most variables of one `variables` answer that are kept.
    pub const max_variables = 200;
    /// The most expressions watched.
    pub const max_watches = 50;
    /// The most variable sets cached (a scope's or a variable's children), beyond which `expand` refuses: a user walks a tree one node at a time, so 64
    /// sets of at most `max_variables` names and values is already far more than a debug pane shows, and the cache must not grow without bound.
    const max_variable_sets = 64;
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
        for (s.breakpoints.items) |b| freeFileBreakpoints(s.gpa, b);
        s.breakpoints.deinit(s.gpa);
        s.pending.deinit(s.gpa);
        for (s.output.items) |piece| s.gpa.free(piece);
        s.output.deinit(s.gpa);
        s.freeFrames();
        s.freeThreads();
        s.freeScopes();
        s.freeVariableSets();
        for (s.watches.items) |w| freeWatch(s.gpa, w);
        s.watches.deinit(s.gpa);
        for (s.console.items) |line| s.gpa.free(line.text);
        s.console.deinit(s.gpa);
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
        try s.pending.append(s.gpa, .{ .seq = seq, .kind = kind, .gen = s.gen });
        errdefer _ = s.pending.pop();
        try s.outbox.append(s.gpa, body);
        s.next_seq = seq + 1;
    }

    /// A request whose answer needs more than its kind: the reference of a `variables` request, the index of a watch.
    fn sendRequestFor(s: *Session, kind: Kind, command: []const u8, arguments: anytype, reference: i64, index: usize) !void {
        try s.sendRequest(kind, command, arguments);
        const p = &s.pending.items[s.pending.items.len - 1];
        p.reference = reference;
        p.index = index;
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
        try s.pending.append(s.gpa, .{ .seq = seq, .kind = kind, .gen = s.gen });
        errdefer _ = s.pending.pop();
        try s.outbox.append(s.gpa, body);
        s.next_seq = seq + 1;
    }

    fn sendLaunch(s: *Session) !void {
        const l = s.launch orelse return;
        if (!l.child_processes) return s.sendRequest(.launch, "launch", .{
            .program = l.program,
            .args = l.args,
            .cwd = l.cwd,
            .stopOnEntry = false,
            .subProcess = false,
        });
        if (l.pre_run.len == 0) return s.sendRequest(.launch, "launch", .{
            .program = l.program,
            .args = l.args,
            .cwd = l.cwd,
            .stopOnEntry = false,
        });
        try s.sendRequest(.launch, "launch", .{
            .program = l.program,
            .args = l.args,
            .cwd = l.cwd,
            .stopOnEntry = false,
            .preRunCommands = l.pre_run,
        });
    }

    fn sendBreakpoints(s: *Session, file: usize) !void {
        const b = &s.breakpoints.items[file];
        // The fields go in the protocol's order, and a detail is only there when it is set: a temporary JSON value does both (a struct
        // would always write both fields, and the array is built with the same allocator only until the message is made).
        var arena: std.heap.ArenaAllocator = .init(s.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        var list: std.json.Array = .init(a);
        try list.ensureTotalCapacity(b.lines.len);
        for (b.lines, 0..) |line, i| {
            var item: std.json.ObjectMap = .empty;
            try item.put(a, "line", .{ .integer = @intCast(line) });
            if (b.conditions[i].len > 0) try item.put(a, "condition", .{ .string = b.conditions[i] });
            if (b.logs[i].len > 0) try item.put(a, "logMessage", .{ .string = b.logs[i] });
            list.appendAssumeCapacity(.{ .object = item });
        }
        try s.sendRequest(.set_breakpoints, "setBreakpoints", .{
            .source = .{ .path = b.path },
            .breakpoints = std.json.Value{ .array = list },
        });
        const p = &s.pending.items[s.pending.items.len - 1];
        p.bp_file = file;
        p.bp_revision = b.revision;
    }

    // ---- what is remembered ----

    fn freeFileBreakpoints(gpa: std.mem.Allocator, b: FileBreakpoints) void {
        gpa.free(b.path);
        gpa.free(b.lines);
        for (b.conditions) |condition| gpa.free(condition);
        gpa.free(b.conditions);
        for (b.logs) |log| gpa.free(log);
        gpa.free(b.logs);
        gpa.free(b.entries);
    }

    fn freeLaunch(s: *Session) void {
        if (s.launch) |l| {
            s.gpa.free(l.program);
            freeArgs(s.gpa, l.args);
            s.gpa.free(l.cwd);
            freeArgs(s.gpa, l.pre_run);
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

    /// Adds a line the user typed to the program's output, so it reads like a terminal.
    pub fn echoInput(s: *Session, line: []const u8) !void {
        try s.keepOutput(line);
        s.changed();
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

    // ---- what a stop learned, and the caches of it ----

    fn freeFrame(gpa: std.mem.Allocator, f: Frame) void {
        gpa.free(f.name);
        gpa.free(f.path);
    }

    fn freeFrames(s: *Session) void {
        for (s.frames) |f| freeFrame(s.gpa, f);
        s.gpa.free(s.frames);
        s.frames = &.{};
        s.frames_truncated = false;
    }

    fn freeThreads(s: *Session) void {
        for (s.threads) |t| s.gpa.free(t.name);
        s.gpa.free(s.threads);
        s.threads = &.{};
    }

    fn freeScopes(s: *Session) void {
        for (s.scopes) |sc| s.gpa.free(sc.name);
        s.gpa.free(s.scopes);
        s.scopes = &.{};
    }

    fn freeVariable(gpa: std.mem.Allocator, v: Variable) void {
        gpa.free(v.name);
        gpa.free(v.value);
        gpa.free(v.type_name);
    }

    fn freeVariableSets(s: *Session) void {
        for (s.variable_sets.items) |set| {
            for (set.variables) |v| freeVariable(s.gpa, v);
            s.gpa.free(set.variables);
        }
        s.variable_sets.deinit(s.gpa);
        s.variable_sets = .empty;
    }

    fn freeWatch(gpa: std.mem.Allocator, w: Watch) void {
        gpa.free(w.expression);
        if (w.value) |v| gpa.free(v);
        gpa.free(w.type_name);
    }

    fn clearWatchValues(s: *Session) void {
        for (s.watches.items) |*w| {
            if (w.value) |v| s.gpa.free(v);
            s.gpa.free(w.type_name);
            w.value = null;
            w.type_name = &.{};
            w.reference = 0;
            w.failed = false;
        }
    }

    /// The program went on: everything the stop learned goes, the watches stay (their values are cleared), the console stays.
    fn clearStop(s: *Session) void {
        s.freeFrames();
        s.freeThreads();
        s.freeScopes();
        s.freeVariableSets();
        s.clearWatchValues();
        s.selected_frame = 0;
        s.inspected = false;
    }

    fn clearScopes(s: *Session) void {
        s.freeScopes();
        s.freeVariableSets();
    }

    fn findVariableSet(s: *const Session, reference: i64) ?[]const Variable {
        for (s.variable_sets.items) |set| {
            if (set.reference == reference) return set.variables;
        }
        return null;
    }

    fn variablesAsked(s: *const Session, reference: i64) bool {
        for (s.pending.items) |p| {
            if (p.kind == .variables and p.reference == reference and p.gen == s.gen) return true;
        }
        return false;
    }

    /// Asks for the variables under `reference` unless they are known, already asked for, or the cache is full. False when nothing can be asked now.
    fn requestVariables(s: *Session, reference: i64) !bool {
        if (s.state != .stopped) return false;
        if (s.findVariableSet(reference) != null) return true;
        if (s.variablesAsked(reference)) return true;
        if (s.variable_sets.items.len >= max_variable_sets) return false;
        try s.sendRequestFor(.variables, "variables", .{
            .variablesReference = reference,
            .count = max_variables,
        }, reference, 0);
        s.changed(); // the row now says it is loading
        return true;
    }

    fn keepVariableSet(s: *Session, reference: i64, variables: []Variable) void {
        if (s.variable_sets.items.len >= max_variable_sets) {
            for (variables) |v| freeVariable(s.gpa, v);
            s.gpa.free(variables);
            return;
        }
        s.variable_sets.append(s.gpa, .{ .reference = reference, .variables = variables }) catch {
            for (variables) |v| freeVariable(s.gpa, v);
            s.gpa.free(variables);
        };
    }

    /// The place of the selected frame; counted as a stop only when there was no place for this stop yet (the top-frame answer and the frames answer may
    /// arrive in either order, and the stop counts once).
    fn setLocationFromSelection(s: *Session) !void {
        if (s.selected_frame >= s.frames.len) return;
        const f = s.frames[s.selected_frame];
        const had = s.location != null;
        try s.setLocation(f.path, f.line, f.name);
        if (!had) s.stops += 1;
    }

    fn requestScopes(s: *Session) !void {
        if (s.selected_frame >= s.frames.len) return;
        try s.sendRequest(.scopes, "scopes", .{ .frameId = s.frames[s.selected_frame].id });
    }

    /// Asks for every watch's value in the selected frame; called when the frames arrive and when the selected frame changes.
    fn evaluateWatches(s: *Session) !void {
        if (s.frames.len == 0 or s.selected_frame >= s.frames.len) return;
        for (s.watches.items, 0..) |_, i| try s.evaluateWatch(i);
    }

    fn evaluateWatch(s: *Session, index: usize) !void {
        if (index >= s.watches.items.len or s.frames.len == 0 or s.selected_frame >= s.frames.len) return;
        try s.sendRequestFor(.evaluate_watch, "evaluate", .{
            .expression = s.watches.items[index].expression,
            .frameId = s.frames[s.selected_frame].id,
            .context = "watch",
        }, 0, index);
    }

    fn addConsole(s: *Session, input: bool, text: []const u8) !void {
        const copy = try s.gpa.dupe(u8, text);
        errdefer s.gpa.free(copy);
        try s.console.append(s.gpa, .{ .input = input, .text = copy });
        if (s.console.items.len > max_console) {
            s.gpa.free(s.console.items[0].text);
            _ = s.console.orderedRemove(0);
        }
    }

    // ---- the conversation ----

    /// Starts the conversation: queues `initialize`, remembers what to launch. State: `starting`.
    pub fn begin(s: *Session, launch: Launch) !void {
        s.freeLaunch();
        // A new session knows nothing of the old one: its answers, its breakpoints' verification.
        s.pending.clearRetainingCapacity();
        s.forgetBreakpointVerification();
        s.configured = false;
        s.exit_code = null;
        const owned: OwnedLaunch = blk: {
            const program = try s.gpa.dupe(u8, launch.program);
            errdefer s.gpa.free(program);
            const cwd = try s.gpa.dupe(u8, launch.cwd);
            errdefer s.gpa.free(cwd);
            const args = try dupeArgs(s.gpa, launch.args);
            errdefer freeArgs(s.gpa, args);
            const pre_run = try dupeArgs(s.gpa, launch.pre_run);
            break :blk .{ .program = program, .args = args, .cwd = cwd, .pre_run = pre_run, .child_processes = launch.child_processes };
        };
        s.launch = owned;
        try s.sendRequest(.initialize, "initialize", .{
            .clientID = "lcod",
            .adapterID = "lcod",
            .linesStartAt1 = true,
            .columnsStartAt1 = true,
            .pathFormat = "path",
        });
        s.state = .starting;
    }

    /// The breakpoints of one file: all of them, replacing what was set for that file (an empty list clears it). Remembered, and sent when
    /// the adapter is ready for them (at the `initialized` event) or, if it already is, at once.
    pub fn setBreakpoints(s: *Session, path: []const u8, lines: []const u32) !void {
        const specs = try s.gpa.alloc(BreakpointSpec, lines.len);
        defer s.gpa.free(specs);
        for (lines, 0..) |line, i| specs[i] = .{ .line = line };
        try s.setBreakpointSpecs(path, specs);
    }

    /// Like `setBreakpoints`, with a condition or a log message on some of them: they go out as `condition` and `logMessage` of that breakpoint in the
    /// `setBreakpoints` request (a field only when it is not empty; the order of the fields is `line`, `condition`, `logMessage`), are remembered with the
    /// lines and sent again whenever the file's list is. A condition or a message longer than `max_expression` is `error.ExpressionTooLong` and changes nothing.
    /// `setBreakpoints` is this with no details: it removes the ones that had.
    pub fn setBreakpointSpecs(s: *Session, path: []const u8, specs: []const BreakpointSpec) !void {
        // Nothing changes when a detail is too long: check them all first.
        for (specs) |spec| {
            if (spec.condition.len > max_expression or spec.log_message.len > max_expression) return error.ExpressionTooLong;
        }
        const owned = try s.makeFileBreakpoints(path, specs);
        s.bp_revision +%= 1;
        var fresh = owned;
        fresh.revision = s.bp_revision;

        var found: ?usize = null;
        for (s.breakpoints.items, 0..) |b, i| {
            if (std.mem.eql(u8, b.path, path)) {
                found = i;
                break;
            }
        }
        if (found) |i| {
            freeFileBreakpoints(s.gpa, s.breakpoints.items[i]);
            s.breakpoints.items[i] = fresh;
        } else {
            s.breakpoints.append(s.gpa, fresh) catch |err| {
                freeFileBreakpoints(s.gpa, fresh);
                return err;
            };
        }
        s.changed();

        // Once the adapter said `initialized` it wants the breakpoints as they are set; before that they wait.
        if (s.configured) try s.sendBreakpoints(found orelse s.breakpoints.items.len - 1);
    }

    /// A file's breakpoint list with its details copied: what `setBreakpointSpecs` keeps. The caller owns it (and frees it with
    /// `freeFileBreakpoints`).
    fn makeFileBreakpoints(s: *Session, path: []const u8, specs: []const BreakpointSpec) !FileBreakpoints {
        const p = try s.gpa.dupe(u8, path);
        errdefer s.gpa.free(p);
        const l = try s.gpa.alloc(u32, specs.len);
        errdefer s.gpa.free(l);
        const e = try s.gpa.alloc(BreakpointEntry, specs.len);
        errdefer s.gpa.free(e);
        const c = try s.gpa.alloc([]u8, specs.len);
        errdefer {
            for (c) |condition| s.gpa.free(condition);
            s.gpa.free(c);
        }
        const lg = try s.gpa.alloc([]u8, specs.len);
        errdefer {
            for (lg) |log| s.gpa.free(log);
            s.gpa.free(lg);
        }
        // Start them empty so the cleanup above can free every one, however far this gets.
        for (c) |*condition| condition.* = &.{};
        for (lg) |*log| log.* = &.{};
        for (specs, 0..) |spec, i| {
            l[i] = spec.line;
            e[i] = .{};
            c[i] = try s.gpa.dupe(u8, spec.condition);
            lg[i] = try s.gpa.dupe(u8, spec.log_message);
        }
        return .{ .path = p, .lines = l, .conditions = c, .logs = lg, .entries = e };
    }

    /// Forgets what the adapter said about every breakpoint (a new session starts knowing nothing).
    fn forgetBreakpointVerification(s: *Session) void {
        for (s.breakpoints.items) |b| {
            for (b.entries) |*entry| entry.* = .{};
        }
    }

    /// Whether the adapter placed the breakpoint of `path` on `line` (the line as it was sent). True when nothing says otherwise: before the adapter answered, for a
    /// line that was never set, after an answer that failed or had no entry for it. False only when the adapter said `verified: false` (and has not said
    /// otherwise since: a `breakpoint` event with the same id updates it). A new `setBreakpoints` for the file forgets what was said about it.
    pub fn breakpointVerified(s: *const Session, path: []const u8, line: u32) bool {
        for (s.breakpoints.items) |b| {
            if (!std.mem.eql(u8, b.path, path)) continue;
            for (b.lines, b.entries) |l, entry| {
                if (l == line) return entry.verified;
            }
            return true; // never set in this file
        }
        return true;
    }

    /// How many of the breakpoints that were set, over all files, the adapter said it could not place.
    pub fn unverifiedCount(s: *const Session) usize {
        var n: usize = 0;
        for (s.breakpoints.items) |b| {
            for (b.entries) |entry| {
                if (!entry.verified) n += 1;
            }
        }
        return n;
    }

    /// The `index`th breakpoint the adapter said it could not place, in the order the files were first set and their lines were sent
    /// (ascending); null past the last. The path is the one that was sent, borrowed from the session.
    pub fn unverifiedAt(s: *const Session, index: usize) ?Unverified {
        var seen: usize = 0;
        for (s.breakpoints.items) |b| {
            for (b.lines, b.entries) |line, entry| {
                if (entry.verified) continue;
                if (seen == index) return .{ .path = b.path, .line = line };
                seen += 1;
            }
        }
        return null;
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
        const request = s.pending.items[i];
        _ = s.pending.orderedRemove(i);

        const success = if (get(msg, "success")) |v| v == .bool and v.bool else false;
        const message = getString(msg, "message") orelse "";
        switch (request.kind) {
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
            // Everything a stop is: an answer from an earlier stop, or after the program went on, is not about this state.
            .stack_trace => {
                if (success and request.gen == s.gen) try s.receiveStackTrace(get(msg, "body") orelse return);
            },
            .frames => {
                if (success and request.gen == s.gen) try s.receiveFrames(get(msg, "body") orelse return);
            },
            .threads => {
                if (success and request.gen == s.gen) try s.receiveThreads(get(msg, "body") orelse return);
            },
            .scopes => {
                if (success and request.gen == s.gen) try s.receiveScopes(get(msg, "body") orelse return);
            },
            .variables => {
                if (success and request.gen == s.gen) try s.receiveVariables(request.reference, get(msg, "body") orelse return);
            },
            .evaluate_watch => {
                if (request.gen == s.gen) try s.receiveWatch(request.index, success, message, get(msg, "body"));
            },
            .evaluate_repl => {
                if (request.gen == s.gen) try s.receiveRepl(success, message, get(msg, "body"));
            },
            .set_breakpoints => {
                if (request.bp_file < s.breakpoints.items.len) {
                    const b = &s.breakpoints.items[request.bp_file];
                    // An answer to a request a newer `setBreakpoints` replaced is not about the breakpoints there now.
                    if (b.revision == request.bp_revision) {
                        if (success) try s.receiveBreakpoints(b, get(msg, "body"));
                    }
                }
            },
            else => {},
        }
    }

    /// The `breakpoints` of a `setBreakpoints` answer: one entry per line sent, in that order. A missing or odd entry leaves the line
    /// unknown (verified); only an object that says `verified: false` makes it unverified.
    fn receiveBreakpoints(s: *Session, b: *FileBreakpoints, body: ?std.json.Value) !void {
        const raw = if (body) |value| get(value, "breakpoints") else null;
        if (raw == null or raw.? != .array) return;
        var landed = false;
        for (raw.?.array.items, 0..) |item, i| {
            if (i >= b.entries.len) break;
            if (item != .object) continue;
            const entry = &b.entries[i];
            const verified = get(item, "verified") orelse continue;
            if (verified != .bool) continue;
            entry.verified = verified.bool;
            if (getInt(item, "id")) |id| entry.id = id;
            landed = true;
        }
        if (landed) s.changed();
    }

    /// The top frame of a `stackTrace` answer: where the program stopped.
    fn receiveStackTrace(s: *Session, body: std.json.Value) !void {
        s.changed();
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
        const had = s.location != null;
        try s.setLocation(path, line, name);
        if (!had) s.stops += 1;
    }

    /// All the frames of a `stackTrace` answer (`levels: max_frames`), and then the scopes of the selected one and the watches.
    fn receiveFrames(s: *Session, body: std.json.Value) !void {
        s.changed();
        s.freeFrames();
        s.freeScopes();
        s.freeVariableSets();
        s.clearWatchValues();

        const raw = get(body, "stackFrames");
        if (raw != null and raw.? == .array) {
            const items = raw.?.array.items;
            const take = @min(items.len, max_frames);
            var n: usize = 0;
            for (items[0..take]) |item| {
                if (item == .object) n += 1;
            }
            const frames = try s.gpa.alloc(Frame, n);
            var done: usize = 0;
            errdefer {
                for (frames[0..done]) |f| freeFrame(s.gpa, f);
                s.gpa.free(frames);
            }
            for (items[0..take]) |item| {
                if (item != .object) continue;
                const name = getString(item, "name") orelse "";
                const line: usize = @intCast(@max(0, getInt(item, "line") orelse 0));
                var path: []const u8 = "";
                if (get(item, "source")) |source| path = getString(source, "path") orelse "";
                const name_copy = try s.gpa.dupe(u8, name);
                errdefer s.gpa.free(name_copy);
                const path_copy = try s.gpa.dupe(u8, path);
                errdefer s.gpa.free(path_copy);
                frames[done] = .{
                    .id = getInt(item, "id") orelse 0,
                    .name = name_copy,
                    .path = path_copy,
                    .line = line,
                };
                done += 1;
            }
            s.frames = frames;
            const total = getInt(body, "totalFrames") orelse @as(i64, @intCast(n));
            s.frames_truncated = total > @as(i64, @intCast(n)) or items.len > take;
        }

        if (s.selected_frame >= s.frames.len) s.selected_frame = 0;
        if (s.frames.len > 0) {
            try s.setLocationFromSelection();
            try s.requestScopes();
            try s.evaluateWatches();
        }
    }

    fn receiveThreads(s: *Session, body: std.json.Value) !void {
        s.changed();
        s.freeThreads();
        const raw = get(body, "threads");
        if (raw == null or raw.? != .array) return;
        const items = raw.?.array.items;
        var n: usize = 0;
        for (items) |item| {
            if (item == .object) n += 1;
        }
        const threads = try s.gpa.alloc(Thread, n);
        var done: usize = 0;
        errdefer {
            for (threads[0..done]) |t| s.gpa.free(t.name);
            s.gpa.free(threads);
        }
        for (items) |item| {
            if (item != .object) continue;
            const name_copy = try s.gpa.dupe(u8, getString(item, "name") orelse "");
            errdefer s.gpa.free(name_copy);
            threads[done] = .{ .id = getInt(item, "id") orelse 0, .name = name_copy };
            done += 1;
        }
        s.threads = threads;
    }

    /// A frame's scopes: kept, and the variables of every one that is not `expensive` are asked (the costly ones only on `expand`).
    fn receiveScopes(s: *Session, body: std.json.Value) !void {
        s.changed();
        s.freeScopes();
        s.freeVariableSets();
        const raw = get(body, "scopes");
        if (raw == null or raw.? != .array) return;
        const items = raw.?.array.items;
        var n: usize = 0;
        for (items) |item| {
            if (item == .object) n += 1;
        }
        const scopes = try s.gpa.alloc(Scope, n);
        var done: usize = 0;
        errdefer {
            for (scopes[0..done]) |sc| s.gpa.free(sc.name);
            s.gpa.free(scopes);
        }
        for (items) |item| {
            if (item != .object) continue;
            const name_copy = try s.gpa.dupe(u8, getString(item, "name") orelse "");
            errdefer s.gpa.free(name_copy);
            const expensive = if (get(item, "expensive")) |v| v == .bool and v.bool else false;
            scopes[done] = .{
                .name = name_copy,
                .reference = getInt(item, "variablesReference") orelse 0,
                .expensive = expensive,
            };
            done += 1;
        }
        s.scopes = scopes;
        for (s.scopes) |scope| {
            if (scope.expensive or scope.reference == 0) continue;
            _ = try s.requestVariables(scope.reference);
        }
    }

    fn receiveVariables(s: *Session, reference: i64, body: std.json.Value) !void {
        const raw = get(body, "variables");
        if (raw == null or raw.? != .array) return;
        s.changed();
        const items = raw.?.array.items;
        const take = @min(items.len, max_variables);
        var n: usize = 0;
        for (items[0..take]) |item| {
            if (item == .object) n += 1;
        }
        const variables = try s.gpa.alloc(Variable, n);
        var done: usize = 0;
        errdefer {
            for (variables[0..done]) |v| freeVariable(s.gpa, v);
            s.gpa.free(variables);
        }
        for (items[0..take]) |item| {
            if (item != .object) continue;
            const name_copy = try s.gpa.dupe(u8, getString(item, "name") orelse "");
            errdefer s.gpa.free(name_copy);
            const value_copy = try s.gpa.dupe(u8, getString(item, "value") orelse "");
            errdefer s.gpa.free(value_copy);
            const type_copy = try s.gpa.dupe(u8, getString(item, "type") orelse "");
            errdefer s.gpa.free(type_copy);
            variables[done] = .{
                .name = name_copy,
                .value = value_copy,
                .type_name = type_copy,
                .reference = getInt(item, "variablesReference") orelse 0,
            };
            done += 1;
        }
        // A set already there (a repeated answer) is replaced.
        for (s.variable_sets.items, 0..) |set, i| {
            if (set.reference != reference) continue;
            for (set.variables) |v| freeVariable(s.gpa, v);
            s.gpa.free(set.variables);
            s.variable_sets.items[i] = .{ .reference = reference, .variables = variables };
            return;
        }
        s.keepVariableSet(reference, variables);
    }

    fn receiveWatch(s: *Session, index: usize, success: bool, message: []const u8, body: ?std.json.Value) !void {
        if (index >= s.watches.items.len) return; // it was removed while the request was out
        s.changed();
        const w = &s.watches.items[index];
        if (w.value) |v| s.gpa.free(v);
        s.gpa.free(w.type_name);
        w.value = null;
        w.type_name = &.{};
        w.reference = 0;
        w.failed = false;
        if (!success) {
            w.value = try s.gpa.dupe(u8, message);
            w.failed = true;
            return;
        }
        if (body) |b| {
            const result = getString(b, "result") orelse "";
            w.value = try s.gpa.dupe(u8, result);
            w.type_name = try s.gpa.dupe(u8, getString(b, "type") orelse "");
            w.reference = getInt(b, "variablesReference") orelse 0;
        } else {
            w.value = try s.gpa.dupe(u8, "");
        }
    }

    fn receiveRepl(s: *Session, success: bool, message: []const u8, body: ?std.json.Value) !void {
        var text: []const u8 = message;
        if (success) {
            if (body) |b| text = getString(b, "result") orelse "" else text = "";
        }
        try s.addConsole(false, text);
        s.changed();
    }

    fn receiveEvent(s: *Session, msg: std.json.Value) !void {
        const name = getString(msg, "event") orelse return;
        const body = get(msg, "body") orelse std.json.Value{ .null = {} };
        if (std.mem.eql(u8, name, "initialized")) {
            s.configured = true;
            for (s.breakpoints.items, 0..) |b, i| {
                if (b.lines.len == 0) continue; // nothing there
                try s.sendBreakpoints(i);
            }
            try s.sendBareRequest(.configuration_done, "configurationDone");
            return;
        }
        if (std.mem.eql(u8, name, "breakpoint")) {
            // The adapter resolved (or lost) a breakpoint after the answer: update the entry with that id.
            const bp = get(body, "breakpoint") orelse return;
            const id = getInt(bp, "id") orelse return;
            const verified = get(bp, "verified") orelse return;
            if (verified != .bool) return;
            for (s.breakpoints.items) |b| {
                for (b.entries) |*entry| {
                    if (entry.id != null and entry.id.? == id) {
                        entry.verified = verified.bool;
                        s.changed();
                        return;
                    }
                }
            }
            return;
        }
        if (std.mem.eql(u8, name, "stopped")) {
            s.gen += 1;
            s.clearStop();
            s.changed();
            s.clearLocation();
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
            s.gen += 1;
            s.clearStop();
            s.changed();
            s.state = .running;
            s.clearLocation();
            return;
        }
        if (std.mem.eql(u8, name, "terminated")) {
            s.gen += 1;
            s.clearStop();
            s.changed();
            s.clearLocation();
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
            const category = getString(body, "category") orelse return; // no category: the console's own chatter, not the program's
            const text = getString(body, "output") orelse "";
            if (std.mem.eql(u8, category, "console")) {
                // A logpoint's message (and whatever else the adapter writes to the console) is a console line, not the program's output.
                // It comes with the adapter's line ending, which belongs to no line.
                try s.addConsole(false, std.mem.trimEnd(u8, text, "\r\n"));
                s.changed();
                return;
            }
            if (!std.mem.eql(u8, category, "stdout") and !std.mem.eql(u8, category, "stderr")) return;
            try s.keepOutput(text);
            s.changed();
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

    /// Marks that what the inspection shows changed (see `changes`).
    fn changed(s: *Session) void {
        s.changes +%= 1;
    }

    // ---- moving the program ----

    /// Queues one of the thread's movement requests, when there is a stopped thread to move. False when there is not.
    fn move(s: *Session, kind: Kind, command: []const u8) !bool {
        if (s.state != .stopped) return false;
        // the stop is over: a late answer is not about what comes next
        s.gen += 1;
        s.clearStop();
        // The place was where the program was; it is moving now, so a host is not told it is still stopped there (the `continued`
        // event would clear it a round later, after the host may already have looked).
        s.clearLocation();
        s.changed();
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
        s.gen += 1;
        s.clearStop();
        s.clearLocation();
        try s.sendRequest(.disconnect, "disconnect", .{ .terminateDebuggee = true });
        s.state = .ended;
        s.changed();
    }

    // ---- looking at a stop (the debug pane's data). All of it is lazy: nothing is sent until `inspect`. ----

    /// Asks about the current stop: all its frames (`max_frames`, innermost first) and the threads, once per stop (a second call for the same stop sends nothing).
    /// When the frames arrive the scopes of the selected frame are asked, when those arrive the variables of every scope that is not `expensive`, and each watch
    /// is evaluated in the selected frame. False, and nothing sent, when the program is not stopped.
    pub fn inspect(s: *Session) !bool {
        if (s.state != .stopped) return false;
        if (s.inspected) return true;
        try s.sendRequest(.frames, "stackTrace", .{
            .threadId = s.thread_id,
            .levels = max_frames,
        });
        try s.sendRequest(.threads, "threads", .{});
        s.inspected = true;
        return true;
    }

    /// The user looks at frame `index`: `location` becomes its place (and `stops` counts it, so a host shows it), its scopes, variables and the watches are asked
    /// again. False when there is no such frame (nothing changes).
    pub fn selectFrame(s: *Session, index: usize) !bool {
        if (s.state != .stopped or index >= s.frames.len) return false;
        // answers about the frame that was selected before are not about this one
        s.gen += 1;
        s.selected_frame = index;
        s.clearScopes();
        s.clearWatchValues();
        try s.setLocationFromSelection();
        s.stops += 1;
        s.changed();
        try s.requestScopes();
        try s.evaluateWatches();
        return true;
    }

    /// Makes `id` the thread the stepping and the stack are about, and asks its stack. False when the program is not stopped or the thread is not in `threads`.
    pub fn selectThread(s: *Session, id: i64) !bool {
        if (s.state != .stopped) return false;
        var found = false;
        for (s.threads) |t| {
            if (t.id == id) {
                found = true;
                break;
            }
        }
        if (!found) return false;
        s.gen += 1;
        s.thread_id = id;
        s.freeFrames();
        s.clearScopes();
        s.clearWatchValues();
        s.selected_frame = 0;
        s.clearLocation();
        s.changed();
        try s.sendRequest(.frames, "stackTrace", .{
            .threadId = id,
            .levels = max_frames,
        });
        return true;
    }

    /// The variables under `reference` (a scope's or a variable's), once they have arrived; null before that.
    pub fn variablesOf(s: *const Session, reference: i64) ?[]const Variable {
        return s.findVariableSet(reference);
    }

    /// Asks for the variables under `reference` unless they are known or already asked for. False when not stopped. At most `max_variables` are kept.
    pub fn expand(s: *Session, reference: i64) !bool {
        return s.requestVariables(reference);
    }

    /// Watches `expression`; evaluated at once when the program is stopped and its frames are known, else at the next stop. `error.ExpressionTooLong` past
    /// `max_expression` bytes, `error.TooManyWatches` past `max_watches`, `error.EmptyExpression` for blank text; the same expression twice is one watch.
    pub fn addWatch(s: *Session, expression: []const u8) !void {
        const trimmed = std.mem.trim(u8, expression, " \t\r\n");
        if (trimmed.len == 0) return error.EmptyExpression;
        if (trimmed.len > max_expression) return error.ExpressionTooLong;
        for (s.watches.items) |w| {
            if (std.mem.eql(u8, w.expression, trimmed)) return; // already watched
        }
        if (s.watches.items.len >= max_watches) return error.TooManyWatches;
        const copy = try s.gpa.dupe(u8, trimmed);
        errdefer s.gpa.free(copy);
        try s.watches.append(s.gpa, .{ .expression = copy });
        s.changed();
        if (s.frames.len > 0 and s.selected_frame < s.frames.len) try s.evaluateWatch(s.watches.items.len - 1);
    }

    pub fn removeWatch(s: *Session, index: usize) bool {
        if (index >= s.watches.items.len) return false;
        // a watch after it moves down: its pending answer must follow, and the removed watch's answer is no longer wanted
        var i: usize = 0;
        while (i < s.pending.items.len) {
            const p = &s.pending.items[i];
            if (p.kind == .evaluate_watch) {
                if (p.index == index) {
                    _ = s.pending.orderedRemove(i);
                    continue;
                }
                if (p.index > index) p.index -= 1;
            }
            i += 1;
        }
        freeWatch(s.gpa, s.watches.orderedRemove(index));
        s.changed();
        return true;
    }

    /// Evaluates `expression` in the selected frame for the debug console: the line typed and then the adapter's answer (or its error message) are added to `console`.
    /// False when the program is not stopped or has no frames yet. The same limits on the expression as `addWatch`.
    pub fn evaluateRepl(s: *Session, expression: []const u8) !bool {
        if (s.state != .stopped or s.frames.len == 0 or s.selected_frame >= s.frames.len) return false;
        const trimmed = std.mem.trim(u8, expression, " \t\r\n");
        if (trimmed.len == 0) return error.EmptyExpression;
        if (trimmed.len > max_expression) return error.ExpressionTooLong;
        try s.addConsole(true, trimmed);
        s.changed();
        try s.sendRequest(.evaluate_repl, "evaluate", .{
            .expression = trimmed,
            .frameId = s.frames[s.selected_frame].id,
            .context = "repl",
        });
        return true;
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
    _ = @import("session_verified_test.zig");
    _ = @import("session_condition_test.zig");
}
