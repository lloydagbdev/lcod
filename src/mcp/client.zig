//! A client of the editor's socket (`docs/design-listen.md`): connects, says `hello` and `session`, and asks ops one at a time, waiting for each answer for a bounded time. It
//! is also the `Backend` of the MCP server: it finds the editor when the first tool is called (so the adapter starts whether or not an editor is running), and connects again
//! once if the connection was lost (the editor restarted).
const std = @import("std");
const builtin = @import("builtin");
const protocol = @import("protocol");
const discover = @import("discover.zig");
const server = @import("server.zig");

const mp = protocol.msgpack;

/// How long an answer is waited for. The editor answers on the turn of its loop, in milliseconds; a stuck editor must not hang the agent that asked.
pub const answer_timeout_ms: i32 = 10_000;

pub const CallError = error{
    /// The editor said no: the code and its words are in `why`.
    Refused,
    /// The connection ended, or the editor sent something that is not an answer.
    Lost,
    TimedOut,
    NotRunning,
} || std.mem.Allocator.Error;

/// A request or its answer outgrew a writer's limit: `OutOfMemory` for the caller's purposes, as it cannot be sent.
fn tooBig(e: mp.WriteError) CallError {
    return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.TooLarge => error.Refused,
    };
}

pub const Client = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    stream: ?std.Io.net.Stream = null,
    raw: std.ArrayList(u8) = .empty,
    next_id: u32 = 1,
    /// What the editor's list of sessions calls this program (the MCP client's own name).
    name: []u8,
    why_buf: [512]u8 = undefined,
    why_len: usize = 0,

    pub fn init(gpa: std.mem.Allocator, io: std.Io, name: []const u8) std.mem.Allocator.Error!Client {
        return .{ .gpa = gpa, .io = io, .name = try gpa.dupe(u8, name) };
    }

    pub fn deinit(c: *Client) void {
        c.close();
        c.raw.deinit(c.gpa);
        c.gpa.free(c.name);
    }

    pub fn close(c: *Client) void {
        if (c.stream) |s| s.close(c.io);
        c.stream = null;
        c.raw.clearRetainingCapacity();
    }

    pub fn setName(c: *Client, name: []const u8) std.mem.Allocator.Error!void {
        const copy = try c.gpa.dupe(u8, name[0..@min(name.len, 64)]); // the editor takes names of up to 64 bytes
        c.gpa.free(c.name);
        c.name = copy;
    }

    pub fn why(c: *const Client) []const u8 {
        return c.why_buf[0..c.why_len];
    }

    fn say(c: *Client, comptime fmt: []const u8, args: anytype) void {
        const text = std.fmt.bufPrint(&c.why_buf, fmt, args) catch c.why_buf[0..0];
        c.why_len = text.len;
    }

    /// Connects to the socket at `path` and attaches: `hello`, then `session`.
    pub fn connect(c: *Client, path: []const u8) CallError!void {
        c.close();
        const address = std.Io.net.UnixAddress.init(path) catch {
            c.say("the socket path is too long: {s}", .{path});
            return error.NotRunning;
        };
        c.stream = address.connect(c.io) catch |e| {
            c.say("could not connect to the editor at {s}: {s}", .{ path, @errorName(e) });
            return error.NotRunning;
        };
        errdefer c.close();
        const hello = try c.exchange(.{ .hello = .{ .client = "fugon-mcp" } });
        c.gpa.free(hello);
        var w: mp.Writer = .{ .gpa = c.gpa };
        defer w.deinit();
        (blk: {
            w.map(2) catch |e| break :blk e;
            w.str("name") catch |e| break :blk e;
            w.str(c.name) catch |e| break :blk e;
            w.str("kind") catch |e| break :blk e;
            w.str("agent") catch |e| break :blk e;
        }) catch |e| return tooBig(e);
        const session = try c.exchange(.{ .ext = .{ .op = "session", .payload = w.bytes() } });
        c.gpa.free(session);
    }

    /// One op on the connection there is. The answer's MessagePack, owned by the caller.
    pub fn call(c: *Client, op: []const u8, payload: []const u8) CallError![]u8 {
        if (c.stream == null) return error.Lost;
        return c.exchange(.{ .ext = .{ .op = op, .payload = payload } });
    }

    fn exchange(c: *Client, body: protocol.Body) CallError![]u8 {
        const id = c.next_id;
        c.next_id += 1;
        var w: mp.Writer = .{ .gpa = c.gpa };
        defer w.deinit();
        protocol.codec.encode(.msgpack, &w, .{ .request = .{ .id = id, .body = body } }) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.FrameTooLarge => {
                c.say("the request is too large to send", .{});
                return error.Refused;
            },
        };
        const stream = c.stream.?;
        var wbuf: [1024]u8 = undefined;
        var out = stream.writer(c.io, &wbuf);
        out.interface.writeAll(w.bytes()) catch return c.lost();
        out.interface.flush() catch return c.lost();
        while (true) {
            if (try c.take(id)) |answer| return answer;
            var fds = [_]std.posix.pollfd{.{ .fd = stream.socket.handle, .events = std.posix.POLL.IN, .revents = 0 }};
            const ready = std.posix.poll(&fds, answer_timeout_ms) catch return c.lost();
            if (ready == 0) {
                c.say("the editor did not answer within {d} seconds", .{@divTrunc(answer_timeout_ms, 1000)});
                return error.TimedOut;
            }
            var chunk: [16 * 1024]u8 = undefined;
            var data = [_][]u8{&chunk};
            const n = stream.read(c.io, &data) catch return c.lost();
            if (n == 0) return c.lost();
            try c.raw.appendSlice(c.gpa, chunk[0..n]);
        }
    }

    fn lost(c: *Client) CallError {
        c.say("the connection to the editor was lost", .{});
        return error.Lost;
    }

    /// The reply with `id`, when the bytes read hold it whole.
    fn take(c: *Client, id: u32) CallError!?[]u8 {
        switch (protocol.codec.next(c.raw.items)) {
            .need_more => return null,
            .too_large => return c.lost(),
            .frame => |f| {
                var arena: std.heap.ArenaAllocator = .init(c.gpa);
                defer arena.deinit();
                const msg = protocol.codec.decode(.msgpack, f.body, arena.allocator()) catch return c.lost();
                const r = switch (msg) {
                    .reply => |r| r,
                    else => return c.lost(),
                };
                if (r.id != id) return c.lost();
                const answer: []u8 = switch (r.result) {
                    .ok => |ok| switch (ok) {
                        .ext => |e| try c.gpa.dupe(u8, e.payload),
                        else => try c.gpa.dupe(u8, ""),
                    },
                    .err => |e| {
                        c.why_len = refusal(&c.why_buf, e.code, e.text).len;
                        c.raw.replaceRangeAssumeCapacity(0, f.used, &.{});
                        return error.Refused;
                    },
                };
                c.raw.replaceRangeAssumeCapacity(0, f.used, &.{});
                return answer;
            },
        }
    }
};

/// What a refusal of the editor says, in words an agent can act on, written into `buf`: the editor's own codes and words (`docs/design-listen.md`) tell a program what happened,
/// and an agent that is told only "denied" asks again. The text always names the code, so a log still has it.
pub fn refusal(buf: []u8, code: protocol.ErrorCode, text: []const u8) []const u8 {
    const same = std.mem.eql;
    const sentence: ?[]const u8 = switch (code) {
        .denied => if (std.mem.startsWith(u8, text, "paused"))
            "denied: the user has disconnected agents from this editor. Do not try again unless the user asks you to."
        else
            "denied: an agent may not do that. The editor is read-only for agents.",
        .failed => if (same(u8, text, "no_such_buffer"))
            "failed: no such buffer is open in the editor, as far as an agent can see (a file outside the project root, or one that keeps secrets such as .env, is never shown). " ++
                "list_buffers shows what can be read."
        else if (same(u8, text, "not_shown"))
            "failed: no pane shows that buffer, so it has no selection to read. get_selection answers for the buffer the user is in, or for one that a pane shows."
        else if (same(u8, text, "no_shared_buffer"))
            "failed: the user is in a buffer that is not shared with agents, so there is no selection to read."
        else if (same(u8, text, "too_big"))
            "failed: the answer is too large for one message. Ask for a smaller range (from_line and line_count, or from_byte and byte_count)."
        else
            null,
        .bad_request => if (same(u8, text, "no_session"))
            "bad_request: the editor does not know this session: the connection was reset. Try again."
        else
            null,
        else => null,
    };
    const chosen = sentence orelse return std.fmt.bufPrint(buf, "the editor refused ({s}){s}{s}", .{ @tagName(code), if (text.len > 0) ": " else "", text }) catch buf[0..0];
    const n = @min(chosen.len, buf.len);
    @memcpy(buf[0..n], chosen[0..n]);
    return buf[0..n];
}

/// Where the editor is found: the arguments of the adapter, and the environment.
pub const Where = struct {
    /// `--socket`: this socket, no search.
    socket: ?[]const u8 = null,
    /// The directory the work is in (`--root`, or the working directory): the editor whose project it belongs to is the one used.
    cwd: []const u8,
    /// `$XDG_RUNTIME_DIR`.
    runtime_dir: ?[]const u8,
    /// `--root` or `--socket` was given: what the user said stands, and the MCP client's roots are not looked at.
    fixed: bool = false,
};

/// The MCP server's `Backend` over a real editor.
pub const Live = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    where: Where,
    client: Client,
    /// The last thing that went wrong, as a sentence.
    problem: [768]u8 = undefined,
    problem_len: usize = 0,
    /// What the MCP client said its roots are, when it did (`rootsFn`).
    roots: std.ArrayList([]u8) = .empty,
    /// The `project` argument of the call being made (`projectFn`), and the root of the editor connected to.
    project: ?[]u8 = null,
    connected_root: ?[]u8 = null,

    pub fn init(gpa: std.mem.Allocator, io: std.Io, where: Where) std.mem.Allocator.Error!Live {
        return .{ .gpa = gpa, .io = io, .where = where, .client = try Client.init(gpa, io, "mcp") };
    }

    pub fn deinit(l: *Live) void {
        for (l.roots.items) |r| l.gpa.free(r);
        l.roots.deinit(l.gpa);
        if (l.project) |p| l.gpa.free(p);
        if (l.connected_root) |r| l.gpa.free(r);
        l.client.deinit();
    }

    pub fn backend(l: *Live) server.Backend {
        return .{ .ctx = l, .call = callFn, .why = whyFn, .client = clientFn, .roots = rootsFn, .project = projectFn };
    }

    fn whyFn(ctx: *anyopaque) []const u8 {
        const l: *Live = @ptrCast(@alignCast(ctx));
        return l.problem[0..l.problem_len];
    }

    fn clientFn(ctx: *anyopaque, name: []const u8) void {
        const l: *Live = @ptrCast(@alignCast(ctx));
        l.client.setName(name) catch {};
    }

    /// The directory the agent says its project is, for the call about to run. An editor already connected that does not hold it is left for the one that does, unless the user
    /// fixed one (`--root`, `--socket`).
    fn projectFn(ctx: *anyopaque, project: ?[]const u8) void {
        const l: *Live = @ptrCast(@alignCast(ctx));
        if (l.project) |old| l.gpa.free(old);
        l.project = null;
        if (l.where.fixed) return;
        const p = project orelse return;
        l.project = l.gpa.dupe(u8, p) catch null;
        if (l.project != null and l.connected_root != null and !discover.contains(l.connected_root.?, p)) l.client.close();
    }

    /// The MCP client's project directories: the editor is looked for by them before the working directory. A new list means the editor may be another one.
    fn rootsFn(ctx: *anyopaque, paths: []const []const u8) void {
        const l: *Live = @ptrCast(@alignCast(ctx));
        if (l.where.fixed) return;
        for (l.roots.items) |r| l.gpa.free(r);
        l.roots.clearRetainingCapacity();
        for (paths) |p| {
            const copy = l.gpa.dupe(u8, p) catch return;
            l.roots.append(l.gpa, copy) catch {
                l.gpa.free(copy);
                return;
            };
        }
        l.client.close(); // it was found for other directories
    }

    fn say(l: *Live, comptime fmt: []const u8, args: anytype) void {
        const text = std.fmt.bufPrint(&l.problem, fmt, args) catch l.problem[0..0];
        l.problem_len = text.len;
    }

    fn callFn(ctx: *anyopaque, gpa: std.mem.Allocator, op: []const u8, payload: []const u8) anyerror![]u8 {
        const l: *Live = @ptrCast(@alignCast(ctx));
        _ = gpa;
        return l.callOp(op, payload);
    }

    fn callOp(l: *Live, op: []const u8, payload: []const u8) CallError![]u8 {
        if (l.client.stream == null) try l.attach();
        if (l.client.call(op, payload)) |answer| return answer else |e| switch (e) {
            error.Lost => {
                // the editor may have restarted: find it again, once
                try l.attach();
                return l.client.call(op, payload) catch |again| return l.fail(again);
            },
            else => return l.fail(e),
        }
    }

    fn fail(l: *Live, e: CallError) CallError {
        l.say("{s}", .{l.client.why()});
        return e;
    }

    /// Finds the editor and connects to it.
    fn attach(l: *Live) CallError!void {
        if (l.where.socket) |path| {
            l.client.connect(path) catch |e| return l.fail(e);
            return;
        }
        const dir = l.where.runtime_dir orelse {
            l.say("XDG_RUNTIME_DIR is not set, so there is nowhere to look for a fugon editor. Start one with: fugon --listen <file>", .{});
            return error.NotRunning;
        };
        // a directory that is not there is no editors, not a failure: only memory can fail here
        const editors = discover.list(l.gpa, l.io, dir) catch return error.OutOfMemory;
        defer {
            for (editors) |e| e.deinit(l.gpa);
            l.gpa.free(editors);
        }
        // the client's own project directories first (the working directory of a server it started elsewhere says nothing), then the working directory
        var asked: []const u8 = l.where.cwd;
        var chosen_editor: ?*const discover.Editor = null;
        if (l.project) |p| {
            // the agent said which project: nothing else is guessed for it
            asked = p;
            chosen_editor = discover.pick(editors, p);
        } else for (l.roots.items) |root| {
            if (discover.pick(editors, root)) |e| {
                chosen_editor = e;
                break;
            }
        }
        if (l.project == null and chosen_editor == null and l.roots.items.len == 0) chosen_editor = discover.pick(editors, l.where.cwd);
        if (l.project == null and l.roots.items.len > 0) asked = l.roots.items[0];
        const chosen = chosen_editor orelse {
            if (editors.len == 0) {
                l.say("no running fugon editor found. Start one with: fugon --listen <file>", .{});
            } else {
                var roots: std.ArrayList(u8) = .empty;
                defer roots.deinit(l.gpa);
                for (editors) |e| {
                    if (roots.items.len > 0) roots.appendSlice(l.gpa, ", ") catch {};
                    roots.appendSlice(l.gpa, e.root) catch {};
                }
                l.say("no running fugon editor works in {s}. Editors running: {s}. If your project is one of them, call the tool again with project set to its directory; " ++
                    "otherwise start one here with: fugon --listen <file>", .{ asked, roots.items });
            }
            return error.NotRunning;
        };
        l.client.connect(chosen.socket) catch |e| return l.fail(e);
        if (l.connected_root) |old| l.gpa.free(old);
        l.connected_root = l.gpa.dupe(u8, chosen.root) catch null;
    }
};

// ---- tests ----

const testing = std.testing;

test "a refusal says why in words an agent can act on, and keeps the editor's code in the text" {
    var buf: [512]u8 = undefined;
    const denied = refusal(&buf, .denied, "");
    try testing.expect(std.mem.startsWith(u8, denied, "denied:"));
    try testing.expect(std.mem.indexOf(u8, denied, "read-only") != null);
    const paused = refusal(&buf, .denied, "paused: the user has disconnected agents from this editor");
    try testing.expect(std.mem.indexOf(u8, paused, "disconnected agents") != null);
    try testing.expect(std.mem.indexOf(u8, paused, "Do not try again") != null);

    const missing = refusal(&buf, .failed, "no_such_buffer");
    try testing.expect(std.mem.indexOf(u8, missing, "outside the project root") != null); // a hidden buffer and a missing one are told alike
    try testing.expect(std.mem.indexOf(u8, missing, "secrets") != null);
    try testing.expect(std.mem.indexOf(u8, refusal(&buf, .failed, "no_shared_buffer"), "not shared with agents") != null);
    try testing.expect(std.mem.indexOf(u8, refusal(&buf, .failed, "no_such_buffer"), "list_buffers") != null);
    try testing.expect(std.mem.indexOf(u8, refusal(&buf, .failed, "not_shown"), "no pane shows") != null);
    try testing.expect(std.mem.indexOf(u8, refusal(&buf, .failed, "too_big"), "smaller range") != null);
    try testing.expect(std.mem.indexOf(u8, refusal(&buf, .bad_request, "no_session"), "Try again") != null);

    // what is not known keeps the code and the editor's own words
    try testing.expectEqualStrings("the editor refused (failed): something odd", refusal(&buf, .failed, "something odd"));
    try testing.expectEqualStrings("the editor refused (unsupported)", refusal(&buf, .unsupported, ""));
    // a buffer too small for the sentence cuts it and does not overrun
    var tiny: [16]u8 = undefined;
    try testing.expectEqual(@as(usize, 16), refusal(&tiny, .denied, "").len);
}
