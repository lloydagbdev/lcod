//! The conversation with an agent that speaks the Agent Client Protocol (ACP, protocol version 1, https://agentclientprotocol.com),
//! as a state machine with no I/O: messages the agent sent go in (`receive`), messages to send come out (`takeOutgoing`), and what
//! the agent said and asked comes out as `Event`s (`takeEvent`). The process and its pipes are `rpc.Transport`; `client.zig` joins
//! the two. No editor types in here: the editor's runtime connects it to buffers later.
//!
//! What is different from `lsp/session.zig`: the agent sends *requests* to us (`session/request_permission`, `fs/read_text_file`,
//! `fs/write_text_file`), and an answer can take as long as a person takes to decide. So a request of the agent's is **held**: it
//! becomes an event with a `key`, the details stay in the session (`permission`, `fileRead`, `fileWrite`) and nothing is sent until the
//! caller answers it (`answerPermission`, `refusePermission`, `answerRead`, `answerWrite`). Nothing blocks.
//!
//! Wire facts (read from the specification on 2026-12-03; the points marked "unverified" there are tolerated, not relied on):
//! - Framing is one JSON message per line (`framing = .lines`), UTF-8, no new line inside a message.
//! - `initialize` carries `protocolVersion: 1`, `clientCapabilities.fs.{readTextFile,writeTextFile}`, `clientInfo.{name,version}`;
//!   the answer has `agentCapabilities.{loadSession, promptCapabilities.embeddedContext}`.
//! - `session/new` has `cwd` (absolute) and `mcpServers` (an array, may be empty) and answers `sessionId`. `session/load` has
//!   `sessionId`, `cwd`, `mcpServers`; the agent replays the history as `session/update` notifications, then answers `{}`.
//! - `session/prompt` has `sessionId` and `prompt` (content blocks); it is answered, at the end of the turn, with `stopReason`.
//! - `session/update` is a notification: `params.update.sessionUpdate` is `agent_message_chunk`, `agent_thought_chunk`,
//!   `user_message_chunk` (history replay), `tool_call`, `tool_call_update`, `plan` and others that are ignored.
//! - `session/cancel` is a notification. A pending `session/request_permission` is answered `cancelled` when we cancel.
//! - There is no shutdown message: the client closes stdin and ends the process (`rpc.Client.deinit` does).
const std = @import("std");
const rpc = @import("rpc");

/// ACP messages are one JSON object per line.
pub const framing: rpc.frame.Mode = .lines;

pub const protocol_version: i64 = 1;

pub const State = enum {
    /// Nothing sent yet.
    idle,
    /// `initialize` is out.
    starting,
    /// The agent answered `initialize`: sessions can be made.
    ready,
    /// The agent refused to start (version, error), or its stream broke.
    dead,
};

pub const Options = struct {
    client_name: []const u8 = "lcod",
    client_version: []const u8 = "0",
    /// Offer `fs/read_text_file` and `fs/write_text_file`. A request for one that was not offered is answered with an error and is
    /// not an event.
    read_files: bool = true,
    write_files: bool = true,
};

/// An MCP server over stdio, as `session/new` lists it.
pub const McpServer = struct {
    name: []const u8 = "lcod",
    command: []const u8,
    args: []const []const u8 = &.{},
    env: []const []const u8 = &.{},
};

pub const StopReason = enum { end_turn, max_tokens, max_turn_requests, refusal, cancelled, unknown };

pub const ToolKind = enum { read, edit, delete, move, search, execute, think, fetch, switch_mode, other };

pub const ToolStatus = enum { pending, in_progress, completed, failed };

/// What an agent wants to change in a file, as a tool call shows it.
pub const Diff = struct {
    path: []u8,
    /// Null for a new file.
    old_text: ?[]u8,
    new_text: []u8,
};

/// A tool call as it is now: the `tool_call` notification and every `tool_call_update` since, merged (an update that leaves a field
/// out leaves it as it was; `content`, when sent, replaces the whole list).
pub const ToolCall = struct {
    id: []u8,
    title: []u8,
    kind: ToolKind,
    status: ToolStatus,
    /// Every `diff` content item.
    diffs: []Diff,
    /// The text of every `content` item whose block is text, joined with a new line; empty when there is none.
    text: []u8,
    /// The `command` string of the call's `rawInput` (a shell command the agent wants to run); empty when there is none.
    command: []u8 = &.{},

    pub fn deinit(c: *ToolCall, gpa: std.mem.Allocator) void {
        gpa.free(c.id);
        gpa.free(c.title);
        freeDiffs(gpa, c.diffs);
        gpa.free(c.text);
        gpa.free(c.command);
    }
};

pub const PlanStatus = enum { pending, in_progress, completed };
pub const PlanPriority = enum { high, medium, low };

pub const PlanEntry = struct {
    content: []u8,
    status: PlanStatus,
    priority: PlanPriority,
};

pub const OptionKind = enum { allow_once, allow_always, reject_once, reject_always, unknown };

pub const PermissionOption = struct {
    id: []u8,
    name: []u8,
    kind: OptionKind,
};

/// `session/request_permission`, held until it is answered. `tool` is the call it is about (a `tool_call_update` shape: what is
/// not in the request is empty, and what the session already knew about that call id is merged in).
pub const Permission = struct {
    key: u64,
    tool: ToolCall,
    options: []PermissionOption,
};

pub const FileRead = struct {
    key: u64,
    path: []u8,
    /// 1-based first line and the most lines, when the agent asked for a part.
    line: ?usize,
    limit: ?usize,
};

pub const FileWrite = struct {
    key: u64,
    path: []u8,
    content: []u8,
};

/// What the caller says to a permission request.
pub const Choice = union(enum) {
    /// The `optionId` of one of the options.
    select: []const u8,
    /// No answer was given (the turn was cancelled, or the person dismissed the question).
    cancelled,
};

/// One thing to send in a prompt.
pub const Block = union(enum) {
    text: []const u8,
    /// A file or a range of one. Sent as an embedded `resource` when the agent said it takes embedded context, else as a `resource_link`
    /// (no text).
    resource: struct { uri: []const u8, name: []const u8, text: []const u8 },
};

/// What the agent said, or asked, in the order it happened. Everything is owned; `deinit` frees it.
pub const Event = union(enum) {
    /// The agent answered `initialize`.
    initialized,
    /// `session/new` was answered: the session id (also `Session.session_id`).
    session_ready: []u8,
    /// `session/load` was answered, after the history was replayed as `user_text` and `agent_text` events.
    session_loaded,
    agent_text: []u8,
    agent_thought: []u8,
    /// Only while a session loads: what the person said before.
    user_text: []u8,
    /// The call as it is now, after a `tool_call` or a `tool_call_update`.
    tool_call: ToolCall,
    /// The whole plan, which replaces the one before.
    plan: []PlanEntry,
    /// A request is held: look at it with `Session.permission(key)`.
    permission: u64,
    read_file: u64,
    write_file: u64,
    /// The model in use, when the agent told it (`session/new` answers `models.currentModelId`) or `session/set_model` was accepted.
    model_changed: []u8,
    /// The agent refused `session/set_model`: its message.
    model_refused: []u8,
    /// The models the agent offers, when `session/new` said: one per line, `id` then a tab then the name (the name may be empty).
    models: []u8,
    /// The turn ended.
    stopped: StopReason,
    /// An error the agent answered a request with, or a version we cannot speak. The message is the agent's.
    failed: []u8,

    pub fn deinit(e: *Event, gpa: std.mem.Allocator) void {
        switch (e.*) {
            .initialized, .session_loaded, .permission, .read_file, .write_file, .stopped => {},
            .session_ready, .agent_text, .agent_thought, .user_text, .failed, .model_changed, .model_refused, .models => |text| gpa.free(text),
            .tool_call => |call| {
                var c = call;
                c.deinit(gpa);
            },
            .plan => |entries| {
                for (entries) |entry| gpa.free(entry.content);
                gpa.free(entries);
            },
        }
    }
};

pub const Session = struct {
    /// The client asks the session type for its framing (`rpc.Client`); ACP is one JSON message per line.
    pub const framing: rpc.frame.Mode = .lines;

    gpa: std.mem.Allocator,
    state: State = .idle,
    /// The session `session/new` made or `session/load` opened; null until then. Owned.
    session_id: ?[]u8 = null,
    /// A prompt is out and has not been answered.
    turn_running: bool = false,
    /// The agent said it can `session/load`.
    can_load: bool = false,
    /// The agent said it takes embedded resources in a prompt.
    takes_resources: bool = false,

    /// What `begin` told the agent we offer (an answer to a request for what we did not is an error).
    read_files: bool = true,
    write_files: bool = true,
    /// The command of a stdio MCP server to open sessions with (`mcpServers` of `session/new` and `session/load`); borrowed. Null: none.
    tool_server: ?[]const u8 = null,
    /// The model to ask for (`session/set_model`) when a new session is ready; borrowed. Null: the agent's own choice.
    model: ?[]const u8 = null,
    /// The id of the `session/set_model` request that is out, and the model it asked for (owned).
    model_request: ?struct { id: i64, model: []u8 } = null,
    /// The agent offers its model as a config option (else as `models`): how a change is asked.
    model_as_option: bool = false,
    server_storage: McpServer = .{ .command = "" },
    /// The next request id we hand out; the first request (`initialize`) is 1.
    next_id: i64 = 1,
    init_id: i64 = 0,
    /// Bodies waiting to go out, oldest first (framing is the transport's).
    outbox: std.ArrayList([]u8) = .empty,
    outbox_at: usize = 0,
    /// The events not taken yet, oldest first.
    events: std.ArrayList(Event) = .empty,
    /// The next key for a held request; never 0.
    next_key: u64 = 1,
    /// The agent's requests that wait for an answer from the caller.
    held: std.ArrayList(Held) = .empty,
    /// The latest state of every tool call we heard of, by id; an event gets a copy.
    tool_calls: std.ArrayList(ToolCall) = .empty,
    /// The `session/new` or `session/load` request that is out, if any.
    open: ?Open = null,
    /// The id of the `session/prompt` request that is out, if any.
    prompt_id: ?i64 = null,

    /// A request of the agent's held for the caller, with the agent's id as JSON text (a number or a string, echoed exactly).
    const Held = struct {
        key: u64,
        id: []u8,
        request: union(enum) {
            permission: Permission,
            read: FileRead,
            write: FileWrite,
        },

        fn deinit(h: *Held, gpa: std.mem.Allocator) void {
            gpa.free(h.id);
            switch (h.request) {
                .permission => |p| freePermission(gpa, p),
                .read => |r| gpa.free(r.path),
                .write => |w| {
                    gpa.free(w.path);
                    gpa.free(w.content);
                },
            }
        }
    };

    /// A `session/new` (`load_id` null) or `session/load` (`load_id` the id given) request that is out.
    const Open = struct {
        id: i64,
        load_id: ?[]u8 = null,
    };

    pub fn init(gpa: std.mem.Allocator) Session {
        return .{ .gpa = gpa };
    }

    pub fn deinit(s: *Session) void {
        for (s.outbox.items[s.outbox_at..]) |body| s.gpa.free(body);
        s.outbox.deinit(s.gpa);
        for (s.events.items) |*event| event.deinit(s.gpa);
        s.events.deinit(s.gpa);
        if (s.model_request) |req| s.gpa.free(req.model);
        for (s.held.items) |*h| h.deinit(s.gpa);
        s.held.deinit(s.gpa);
        for (s.tool_calls.items) |*call| call.deinit(s.gpa);
        s.tool_calls.deinit(s.gpa);
        if (s.session_id) |id| s.gpa.free(id);
        if (s.open) |open| if (open.load_id) |id| s.gpa.free(id);
    }

    // ---- what goes out ----

    /// Queues `initialize`. Only once (`error.AlreadyStarted`).
    pub fn begin(s: *Session, options: Options) !void {
        if (s.state != .idle) return error.AlreadyStarted;
        const params = try std.json.Stringify.valueAlloc(s.gpa, .{
            .protocolVersion = protocol_version,
            .clientCapabilities = .{
                .fs = .{
                    .readTextFile = options.read_files,
                    .writeTextFile = options.write_files,
                },
            },
            .clientInfo = .{
                .name = options.client_name,
                .version = options.client_version,
            },
        }, .{});
        defer s.gpa.free(params);

        const id = try s.requestJson("initialize", params);
        s.init_id = id;
        s.read_files = options.read_files;
        s.write_files = options.write_files;
        s.state = .starting;
    }

    /// The MCP servers a session is opened with: the one in `tool_server`, if set (a stdio server named `lcod`, no arguments, no environment).
    fn mcpServers(s: *Session) []const McpServer {
        const command = s.tool_server orelse return &.{};
        s.server_storage = .{ .command = command };
        return (&s.server_storage)[0..1];
    }

    /// Queues `session/new` for the workspace at `cwd` (an absolute path) with no MCP servers. `error.NotReady` before the agent
    /// answered `initialize`, `error.SessionOpen` when a session is already open.
    pub fn newSession(s: *Session, cwd: []const u8) !void {
        if (s.state != .ready) return error.NotReady;
        if (s.session_id != null) return error.SessionOpen;
        const params = try std.json.Stringify.valueAlloc(s.gpa, .{
            .cwd = cwd,
            .mcpServers = s.mcpServers(),
        }, .{});
        defer s.gpa.free(params);

        const id = try s.requestJson("session/new", params);
        s.open = .{ .id = id };
    }

    /// Queues `session/load`. `error.CannotLoad` when the agent did not say it can, and the same errors as `newSession`.
    pub fn loadSession(s: *Session, id: []const u8, cwd: []const u8) !void {
        if (s.state != .ready) return error.NotReady;
        if (s.session_id != null) return error.SessionOpen;
        if (!s.can_load) return error.CannotLoad;

        const owned_id = try s.gpa.dupe(u8, id);
        errdefer s.gpa.free(owned_id);
        const params = try std.json.Stringify.valueAlloc(s.gpa, .{
            .sessionId = id,
            .cwd = cwd,
            .mcpServers = s.mcpServers(),
        }, .{});
        defer s.gpa.free(params);

        const request_id = try s.requestJson("session/load", params);
        s.open = .{ .id = request_id, .load_id = owned_id };
    }

    /// Queues `session/prompt`. `error.NoSession` before a session is open, `error.TurnRunning` while a turn is.
    pub fn prompt(s: *Session, blocks: []const Block) !void {
        const session_id = s.session_id orelse return error.NoSession;
        if (s.turn_running) return error.TurnRunning;

        const sid = try std.json.Stringify.valueAlloc(s.gpa, session_id, .{});
        defer s.gpa.free(sid);
        const prompt_json = try s.blocksJson(blocks);
        defer s.gpa.free(prompt_json);
        const params = try std.fmt.allocPrint(s.gpa, "{{\"sessionId\":{s},\"prompt\":[{s}]}}", .{ sid, prompt_json });
        defer s.gpa.free(params);

        const id = try s.requestJson("session/prompt", params);
        s.prompt_id = id;
        s.turn_running = true;
    }

    /// Ends the turn: queues the `session/cancel` notification (nothing when there is no turn) and answers every held permission
    /// request `cancelled`, as the protocol requires. The turn is over when the agent answers the prompt with `cancelled`.
    pub fn cancel(s: *Session) void {
        if (s.turn_running) {
            if (s.session_id) |session_id| {
                if (std.json.Stringify.valueAlloc(s.gpa, session_id, .{})) |sid| {
                    defer s.gpa.free(sid);
                    if (std.fmt.allocPrint(s.gpa, "{{\"sessionId\":{s}}}", .{sid})) |params| {
                        defer s.gpa.free(params);
                        s.notifyJson("session/cancel", params) catch {};
                    } else |_| {}
                } else |_| {}
            }
        }

        var i: usize = 0;
        while (i < s.held.items.len) {
            if (s.held.items[i].request == .permission) {
                const outcome = std.json.Stringify.valueAlloc(s.gpa, .{
                    .outcome = .{ .outcome = "cancelled" },
                }, .{}) catch {
                    i += 1;
                    continue;
                };
                defer s.gpa.free(outcome);
                s.respondJson(s.held.items[i].id, outcome) catch {
                    i += 1;
                    continue;
                };
                var h = s.held.orderedRemove(i);
                h.deinit(s.gpa);
                continue; // the next request moved into i
            }
            i += 1;
        }
    }

    /// The next message to send, without its new line, owned by the caller; null when there is none.
    pub fn takeOutgoing(s: *Session) ?[]u8 {
        if (s.outbox_at >= s.outbox.items.len) {
            s.outbox.clearRetainingCapacity();
            s.outbox_at = 0;
            return null;
        }
        const body = s.outbox.items[s.outbox_at];
        s.outbox_at += 1;
        return body;
    }

    // ---- what comes in ----

    /// One line from the agent. A line that is not JSON, or not a message, is ignored; so is a notification or a `sessionUpdate` this
    /// session does not know. A request of the agent's for a method we do not have is answered with error -32601.
    pub fn receive(s: *Session, body: []const u8) !void {
        var parsed = std.json.parseFromSlice(std.json.Value, s.gpa, body, .{}) catch return; // not JSON: ignored
        defer parsed.deinit();
        const msg = parsed.value;
        if (msg != .object) return; // an array, a string, null: not a message

        const method = rpc.json.getString(msg, "method");
        const id = rpc.json.get(msg, "id");
        if (method != null and id != null) {
            // a request of the agent's: it waits for an answer
            try s.handleRequest(method.?, id.?, rpc.json.get(msg, "params") orelse rpc.json.Value{ .null = {} });
            return;
        }
        if (method) |m| {
            if (std.mem.eql(u8, m, "session/update")) try s.handleUpdate(rpc.json.get(msg, "params") orelse return);
            return;
        }
        const reply_id = id orelse return;
        if (reply_id != .integer) return;
        try s.handleReply(reply_id.integer, msg);
    }

    /// The stream broke or the process ended: the session is dead, and a held request is dropped.
    pub fn broke(s: *Session) void {
        s.state = .dead;
        s.turn_running = false;
        s.prompt_id = null;
        for (s.held.items) |*h| h.deinit(s.gpa);
        s.held.clearRetainingCapacity();
        if (s.open) |open| if (open.load_id) |id| s.gpa.free(id);
        s.open = null;
    }

    /// The next event, owned (`Event.deinit`); null when there is none.
    pub fn takeEvent(s: *Session) ?Event {
        if (s.events.items.len == 0) return null;
        return s.events.orderedRemove(0);
    }

    // ---- held requests ----

    /// The held request with this key, null once it is answered or dropped. Valid until it is answered.
    pub fn permission(s: *const Session, key: u64) ?*const Permission {
        for (s.held.items, 0..) |h, i| {
            if (h.key != key) continue;
            if (h.request != .permission) return null;
            return &s.held.items[i].request.permission;
        }
        return null;
    }

    pub fn fileRead(s: *const Session, key: u64) ?*const FileRead {
        for (s.held.items, 0..) |h, i| {
            if (h.key != key) continue;
            if (h.request != .read) return null;
            return &s.held.items[i].request.read;
        }
        return null;
    }

    pub fn fileWrite(s: *const Session, key: u64) ?*const FileWrite {
        for (s.held.items, 0..) |h, i| {
            if (h.key != key) continue;
            if (h.request != .write) return null;
            return &s.held.items[i].request.write;
        }
        return null;
    }

    /// Answers a held permission request: `{"outcome":{"outcome":"selected","optionId":..}}` or `{"outcome":{"outcome":"cancelled"}}`.
    /// `error.NoSuchRequest` for a key that is not held; `error.NoSuchOption` for an option id the request did not offer.
    pub fn answerPermission(s: *Session, key: u64, choice: Choice) !void {
        const i = s.heldIndex(key) orelse return error.NoSuchRequest;
        if (s.held.items[i].request != .permission) return error.NoSuchRequest;

        if (choice == .select) {
            var offered = false;
            for (s.held.items[i].request.permission.options) |option| {
                if (std.mem.eql(u8, option.id, choice.select)) {
                    offered = true;
                    break;
                }
            }
            if (!offered) return error.NoSuchOption;
        }

        const outcome = switch (choice) {
            .select => |option_id| try std.json.Stringify.valueAlloc(s.gpa, .{
                .outcome = .{ .outcome = "selected", .optionId = option_id },
            }, .{}),
            .cancelled => try std.json.Stringify.valueAlloc(s.gpa, .{
                .outcome = .{ .outcome = "cancelled" },
            }, .{}),
        };
        defer s.gpa.free(outcome);

        try s.respondJson(s.held.items[i].id, outcome);
        var h = s.held.orderedRemove(i);
        h.deinit(s.gpa);
    }

    /// The default answer: the first `reject_once` option, else the first `reject_always`, else `cancelled`.
    pub fn refusePermission(s: *Session, key: u64) !void {
        const p = s.permission(key) orelse return error.NoSuchRequest;
        for (p.options) |option| {
            if (option.kind == .reject_once) return s.answerPermission(key, .{ .select = option.id });
        }
        for (p.options) |option| {
            if (option.kind == .reject_always) return s.answerPermission(key, .{ .select = option.id });
        }
        return s.answerPermission(key, .cancelled);
    }

    /// Answers `fs/read_text_file` with `{"content":..}`; null content answers error -32002 (resource not found).
    pub fn answerRead(s: *Session, key: u64, content: ?[]const u8) !void {
        const i = s.heldIndex(key) orelse return error.NoSuchRequest;
        if (s.held.items[i].request != .read) return error.NoSuchRequest;

        if (content) |text| {
            const result = try std.json.Stringify.valueAlloc(s.gpa, .{ .content = text }, .{});
            defer s.gpa.free(result);
            try s.respondJson(s.held.items[i].id, result);
        } else {
            try s.respondError(s.held.items[i].id, -32002, "resource not found");
        }
        var h = s.held.orderedRemove(i);
        h.deinit(s.gpa);
    }

    /// Answers `fs/write_text_file` with `{}`; `false` answers error -32603 ("refused") and nothing was written.
    pub fn answerWrite(s: *Session, key: u64, written: bool) !void {
        const i = s.heldIndex(key) orelse return error.NoSuchRequest;
        if (s.held.items[i].request != .write) return error.NoSuchRequest;

        if (written) {
            const result = try std.json.Stringify.valueAlloc(s.gpa, rpc.json.Empty{}, .{});
            defer s.gpa.free(result);
            try s.respondJson(s.held.items[i].id, result);
        } else {
            try s.respondError(s.held.items[i].id, -32603, "refused");
        }
        var h = s.held.orderedRemove(i);
        h.deinit(s.gpa);
    }

    // ---- sending ----

    fn queue(s: *Session, body: []u8) !void {
        errdefer s.gpa.free(body);
        try s.outbox.append(s.gpa, body);
    }

    /// Queues a request and returns the id it got. `params_json` is a serialized JSON object.
    fn requestJson(s: *Session, method: []const u8, params_json: []const u8) !i64 {
        const id = s.next_id;
        s.next_id += 1;
        try s.queue(try std.fmt.allocPrint(s.gpa, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"{s}\",\"params\":{s}}}", .{ id, method, params_json }));
        return id;
    }

    /// Queues a notification. `params_json` is a serialized JSON object.
    fn notifyJson(s: *Session, method: []const u8, params_json: []const u8) !void {
        try s.queue(try std.fmt.allocPrint(s.gpa, "{{\"jsonrpc\":\"2.0\",\"method\":\"{s}\",\"params\":{s}}}", .{ method, params_json }));
    }

    /// Queues an answer to the agent's request `id_json` (the id as JSON text), with `result_json` as the serialized result.
    fn respondJson(s: *Session, id_json: []const u8, result_json: []const u8) !void {
        try s.queue(try std.fmt.allocPrint(s.gpa, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{s}}}", .{ id_json, result_json }));
    }

    /// Queues an error answer to the agent's request `id_json`.
    fn respondError(s: *Session, id_json: []const u8, code: i64, message: []const u8) !void {
        const error_json = try std.json.Stringify.valueAlloc(s.gpa, .{ .code = code, .message = message }, .{});
        defer s.gpa.free(error_json);
        try s.queue(try std.fmt.allocPrint(s.gpa, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"error\":{s}}}", .{ id_json, error_json }));
    }

    /// Queues `e`, which the queue owns; on failure `e` is freed.
    fn emit(s: *Session, e: Event) !void {
        errdefer {
            var event = e;
            event.deinit(s.gpa);
        }
        try s.events.append(s.gpa, e);
    }

    /// Queues `e` before what is already queued; on failure `e` is freed. A request about a call the agent never announced goes
    /// first: there is no earlier event that could explain it.
    fn emitFront(s: *Session, e: Event) !void {
        errdefer {
            var event = e;
            event.deinit(s.gpa);
        }
        try s.events.insert(s.gpa, 0, e);
    }

    /// The `prompt` content blocks as a JSON array, owned.
    fn blocksJson(s: *Session, blocks: []const Block) ![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(s.gpa);
        for (blocks, 0..) |block, i| {
            if (i != 0) try out.append(s.gpa, ',');
            const item = switch (block) {
                .text => |text| try std.json.Stringify.valueAlloc(s.gpa, .{ .type = "text", .text = text }, .{}),
                .resource => |r| if (s.takes_resources)
                    try std.json.Stringify.valueAlloc(s.gpa, .{ .type = "resource", .resource = .{ .uri = r.uri, .text = r.text } }, .{})
                else
                    try std.json.Stringify.valueAlloc(s.gpa, .{ .type = "resource_link", .uri = r.uri, .name = r.name }, .{}),
            };
            defer s.gpa.free(item);
            try out.appendSlice(s.gpa, item);
        }
        return out.toOwnedSlice(s.gpa);
    }

    // ---- what the agent says ----

    fn handleReply(s: *Session, id: i64, msg: rpc.json.Value) !void {
        if (s.init_id != 0 and id == s.init_id) return s.handleInitReply(msg);
        if (s.open) |open| {
            if (open.id == id) return s.handleOpenReply(msg);
        }
        if (s.prompt_id) |prompt_id| {
            if (prompt_id == id) return s.handlePromptReply(msg);
        }
        if (s.model_request) |req| {
            if (req.id == id) return s.handleModelReply(req.model, msg);
        }
        // an answer to something we did not ask: ignored
    }

    fn handleInitReply(s: *Session, msg: rpc.json.Value) !void {
        if (rpc.json.get(msg, "error")) |errval| {
            s.state = .dead;
            const text = rpc.json.getString(errval, "message") orelse "the agent refused to start";
            try s.emit(.{ .failed = try s.gpa.dupe(u8, text) });
            return;
        }

        const result = rpc.json.get(msg, "result") orelse rpc.json.Value{ .null = {} };
        if (rpc.json.getInt(result, "protocolVersion")) |version| {
            if (version != protocol_version) {
                s.state = .dead;
                const message = try std.fmt.allocPrint(s.gpa, "the agent speaks protocol version {d}, this client speaks {d}", .{ version, protocol_version });
                try s.emit(.{ .failed = message });
                return;
            }
        }

        if (rpc.json.get(result, "agentCapabilities")) |caps| {
            if (rpc.json.get(caps, "loadSession")) |value| s.can_load = value == .bool and value.bool;
            if (rpc.json.get(caps, "promptCapabilities")) |prompt_caps| {
                if (rpc.json.get(prompt_caps, "embeddedContext")) |value| s.takes_resources = value == .bool and value.bool;
            }
        }
        s.state = .ready;
        try s.emit(.initialized);
    }

    fn handleOpenReply(s: *Session, msg: rpc.json.Value) !void {
        const open = s.open.?;
        s.open = null;

        if (rpc.json.get(msg, "error")) |errval| {
            const text = rpc.json.getString(errval, "message") orelse if (open.load_id != null) "session/load failed" else "session/new failed";
            if (open.load_id) |id| s.gpa.free(id);
            try s.emit(.{ .failed = try s.gpa.dupe(u8, text) });
            return;
        }

        if (open.load_id) |load_id| {
            s.session_id = load_id;
            try s.emit(.session_loaded);
            return;
        }

        const result = rpc.json.get(msg, "result") orelse rpc.json.Value{ .null = {} };
        if (rpc.json.getString(result, "sessionId")) |id| {
            const for_event = try s.gpa.dupe(u8, id);
            const owned = s.gpa.dupe(u8, id) catch |err| {
                s.gpa.free(for_event);
                return err;
            };
            s.session_id = owned;
            // an agent offers its model as a config option (`configOptions`, opencode) or as `models` (`session/set_model`); the first is the newer way
            const option = modelOption(result);
            s.model_as_option = option != null;
            if (try choicesText(s.gpa, result, option)) |text| try s.emit(.{ .models = text });
            if (s.model) |want| {
                try s.askModel(id, want, option != null);
            } else if (option) |o| {
                if (rpc.json.getString(o, "currentValue")) |current| try s.emit(.{ .model_changed = try s.gpa.dupe(u8, current) });
            } else if (rpc.json.get(result, "models")) |models| {
                if (rpc.json.getString(models, "currentModelId")) |current| try s.emit(.{ .model_changed = try s.gpa.dupe(u8, current) });
            }
            try s.emit(.{ .session_ready = for_event });
            return;
        }
        try s.emit(.{ .failed = try s.gpa.dupe(u8, "session/new answered without a session id") });
    }

    /// The config option that is the agent's model (`id` "model" or `category` "model"), in the answer to `session/new`.
    fn modelOption(result: rpc.json.Value) ?rpc.json.Value {
        const options = rpc.json.get(result, "configOptions") orelse return null;
        if (options != .array) return null;
        for (options.array.items) |o| {
            if (rpc.json.getString(o, "id")) |name| if (std.mem.eql(u8, name, "model")) return o;
            if (rpc.json.getString(o, "category")) |cat| if (std.mem.eql(u8, cat, "model")) return o;
        }
        return null;
    }

    /// The models `session/new` offered, as `Event.models` says; null when it offered none.
    fn choicesText(gpa: std.mem.Allocator, result: rpc.json.Value, option: ?rpc.json.Value) !?[]u8 {
        var text: std.ArrayList(u8) = .empty;
        errdefer text.deinit(gpa);
        if (option) |o| {
            if (rpc.json.get(o, "options")) |list| try appendChoices(gpa, &text, list, "value");
        } else if (rpc.json.get(result, "models")) |models| {
            if (rpc.json.get(models, "availableModels")) |list| try appendChoices(gpa, &text, list, "modelId");
        }
        if (text.items.len == 0) {
            text.deinit(gpa);
            return null;
        }
        return try text.toOwnedSlice(gpa);
    }

    /// Adds the entries of `list` (`{key, name}`; a group has its own `options`) as lines.
    fn appendChoices(gpa: std.mem.Allocator, text: *std.ArrayList(u8), list: rpc.json.Value, key: []const u8) !void {
        if (list != .array) return;
        for (list.array.items) |item| {
            if (rpc.json.get(item, "options")) |inner| {
                try appendChoices(gpa, text, inner, key);
                continue;
            }
            const id = rpc.json.getString(item, key) orelse continue;
            if (id.len == 0 or std.mem.indexOfAny(u8, id, "\t\n") != null) continue;
            var name = rpc.json.getString(item, "name") orelse "";
            if (std.mem.indexOfAny(u8, name, "\t\n\r") != null) name = "";
            try text.print(gpa, "{s}\t{s}\n", .{ id, std.mem.trim(u8, name, " \t\r\n") });
        }
    }

    /// Asks the agent to change the model of the session now (the answer is `model_changed` or `model_refused`). False when there is no session yet.
    pub fn changeModel(s: *Session, model: []const u8) !bool {
        const id = s.session_id orelse return false;
        try s.askModel(id, model, s.model_as_option);
        return true;
    }

    /// Queues the request that sets the model of the session just made: `session/set_config_option` when the agent offers the model as a config option,
    /// else `session/set_model`.
    fn askModel(s: *Session, session_id: []const u8, model: []const u8, as_option: bool) !void {
        const params = if (as_option)
            try std.json.Stringify.valueAlloc(s.gpa, .{ .sessionId = session_id, .configId = "model", .value = model }, .{})
        else
            try std.json.Stringify.valueAlloc(s.gpa, .{ .sessionId = session_id, .modelId = model }, .{});
        defer s.gpa.free(params);
        const owned = try s.gpa.dupe(u8, model);
        errdefer s.gpa.free(owned);
        const id = try s.requestJson(if (as_option) "session/set_config_option" else "session/set_model", params);
        if (s.model_request) |old| s.gpa.free(old.model);
        s.model_request = .{ .id = id, .model = owned };
    }

    fn handleModelReply(s: *Session, model: []u8, msg: rpc.json.Value) !void {
        s.model_request = null;
        defer s.gpa.free(model);
        if (rpc.json.get(msg, "error")) |errval| {
            const text = rpc.json.getString(errval, "message") orelse "the agent cannot change its model";
            try s.emit(.{ .model_refused = try s.gpa.dupe(u8, text) });
            return;
        }
        // an agent that answers with its options says which model is now in force
        const result = rpc.json.get(msg, "result") orelse rpc.json.Value{ .null = {} };
        const now = if (modelOption(result)) |o| rpc.json.getString(o, "currentValue") orelse model else model;
        try s.emit(.{ .model_changed = try s.gpa.dupe(u8, now) });
    }

    fn handlePromptReply(s: *Session, msg: rpc.json.Value) !void {
        s.turn_running = false;
        s.prompt_id = null;

        if (rpc.json.get(msg, "error")) |errval| {
            const text = rpc.json.getString(errval, "message") orelse "the prompt failed";
            try s.emit(.{ .failed = try s.gpa.dupe(u8, text) });
            return;
        }
        var reason: StopReason = .unknown;
        if (rpc.json.get(msg, "result")) |result| {
            if (rpc.json.getString(result, "stopReason")) |text| reason = stopReasonOf(text);
        }
        try s.emit(.{ .stopped = reason });
    }

    fn handleUpdate(s: *Session, params: rpc.json.Value) !void {
        const update = rpc.json.get(params, "update") orelse return;
        const kind = rpc.json.getString(update, "sessionUpdate") orelse return;

        if (std.mem.eql(u8, kind, "agent_message_chunk")) {
            const text = textChunk(update) orelse return;
            try s.emit(.{ .agent_text = try s.gpa.dupe(u8, text) });
        } else if (std.mem.eql(u8, kind, "agent_thought_chunk")) {
            const text = textChunk(update) orelse return;
            try s.emit(.{ .agent_thought = try s.gpa.dupe(u8, text) });
        } else if (std.mem.eql(u8, kind, "user_message_chunk")) {
            if (!s.loading()) return; // only history replay says what the person said
            const text = textChunk(update) orelse return;
            try s.emit(.{ .user_text = try s.gpa.dupe(u8, text) });
        } else if (std.mem.eql(u8, kind, "tool_call") or std.mem.eql(u8, kind, "tool_call_update")) {
            const call = (try s.upsertToolCall(update)) orelse return;
            try s.emit(.{ .tool_call = try cloneToolCall(s.gpa, call.*) });
        } else if (std.mem.eql(u8, kind, "plan")) {
            const entries = rpc.json.get(update, "entries") orelse return;
            try s.emit(.{ .plan = try s.parsePlan(entries) });
        }
        // anything else is an update this client does not know yet
    }

    /// Whether a `session/load` request is out (its history may be replayed).
    fn loading(s: *const Session) bool {
        const open = s.open orelse return false;
        return open.load_id != null;
    }

    /// The text of a text content block in an update, null for any other shape (an image, a missing block).
    fn textChunk(update: rpc.json.Value) ?[]const u8 {
        const content = rpc.json.get(update, "content") orelse return null;
        const content_type = rpc.json.getString(content, "type") orelse return null;
        if (!std.mem.eql(u8, content_type, "text")) return null;
        return rpc.json.getString(content, "text");
    }

    fn stopReasonOf(text: []const u8) StopReason {
        const table = .{
            .{ "end_turn", StopReason.end_turn },
            .{ "max_tokens", StopReason.max_tokens },
            .{ "max_turn_requests", StopReason.max_turn_requests },
            .{ "refusal", StopReason.refusal },
            .{ "cancelled", StopReason.cancelled },
        };
        inline for (table) |entry| {
            if (std.mem.eql(u8, text, entry[0])) return entry[1];
        }
        return .unknown;
    }

    fn parsePlan(s: *Session, entries: rpc.json.Value) ![]PlanEntry {
        var out: std.ArrayList(PlanEntry) = .empty;
        errdefer {
            for (out.items) |entry| s.gpa.free(entry.content);
            out.deinit(s.gpa);
        }
        if (entries == .array) {
            for (entries.array.items) |entry| {
                const content = rpc.json.getString(entry, "content") orelse continue;
                const owned = try s.gpa.dupe(u8, content);
                errdefer s.gpa.free(owned);
                try out.append(s.gpa, .{
                    .content = owned,
                    .status = planStatusOf(rpc.json.getString(entry, "status")),
                    .priority = planPriorityOf(rpc.json.getString(entry, "priority")),
                });
            }
        }
        return out.toOwnedSlice(s.gpa);
    }

    fn planStatusOf(text: ?[]const u8) PlanStatus {
        const value = text orelse return .pending;
        if (std.mem.eql(u8, value, "in_progress")) return .in_progress;
        if (std.mem.eql(u8, value, "completed")) return .completed;
        return .pending;
    }

    fn planPriorityOf(text: ?[]const u8) PlanPriority {
        const value = text orelse return .medium;
        if (std.mem.eql(u8, value, "high")) return .high;
        if (std.mem.eql(u8, value, "low")) return .low;
        return .medium;
    }

    // ---- tool calls ----

    /// The canonical call for `obj`'s `toolCallId`, made when it is new, with the fields `obj` has merged in. Null when `obj` names
    /// no call.
    fn upsertToolCall(s: *Session, obj: rpc.json.Value) !?*ToolCall {
        const id = rpc.json.getString(obj, "toolCallId") orelse return null;
        var call = s.findToolCall(id);
        if (call == null) {
            const created = try newToolCall(s.gpa, id);
            errdefer {
                var c = created;
                c.deinit(s.gpa);
            }
            try s.tool_calls.append(s.gpa, created);
            call = &s.tool_calls.items[s.tool_calls.items.len - 1];
        }
        try s.applyToolFields(call.?, obj);
        return call;
    }

    /// The canonical call with this id, if it was announced already.
    fn findToolCall(s: *Session, id: []const u8) ?*ToolCall {
        for (s.tool_calls.items) |*call| {
            if (std.mem.eql(u8, call.id, id)) return call;
        }
        return null;
    }

    /// Merges what `obj` says into `call`: absent fields stay as they were, `content` replaces the whole list.
    fn applyToolFields(s: *Session, call: *ToolCall, obj: rpc.json.Value) !void {
        if (rpc.json.getString(obj, "title")) |title| {
            const owned = try s.gpa.dupe(u8, title);
            errdefer s.gpa.free(owned);
            s.gpa.free(call.title);
            call.title = owned;
        }
        if (rpc.json.getString(obj, "kind")) |kind| call.kind = toolKindOf(kind);
        if (rpc.json.getString(obj, "status")) |status| {
            if (toolStatusOf(status)) |value| call.status = value;
        }
        try s.applyRawCommand(call, obj);
        if (rpc.json.get(obj, "content")) |content| {
            if (content == .array) {
                const parsed = try parseContent(s.gpa, content);
                s.gpa.free(call.text);
                freeDiffs(s.gpa, call.diffs);
                call.diffs = parsed.diffs;
                call.text = parsed.text;
            }
        }
    }

    /// Merges `obj`'s `rawInput.command` (a string) into `call.command`: absent or not a string leaves it as it was.
    fn applyRawCommand(s: *Session, call: *ToolCall, obj: rpc.json.Value) !void {
        const raw = rpc.json.get(obj, "rawInput") orelse return;
        if (raw != .object) return;
        const command = rpc.json.getString(raw, "command") orelse return;
        const owned = try s.gpa.dupe(u8, command);
        errdefer s.gpa.free(owned);
        s.gpa.free(call.command);
        call.command = owned;
    }

    fn newToolCall(gpa: std.mem.Allocator, id: []const u8) !ToolCall {
        const owned_id = try gpa.dupe(u8, id);
        errdefer gpa.free(owned_id);
        const title = try gpa.dupe(u8, "");
        errdefer gpa.free(title);
        const text = try gpa.dupe(u8, "");
        errdefer gpa.free(text);
        const command = try gpa.dupe(u8, "");
        errdefer gpa.free(command);
        return .{
            .id = owned_id,
            .title = title,
            .kind = .other,
            .status = .pending,
            .diffs = try gpa.alloc(Diff, 0),
            .text = text,
            .command = command,
        };
    }

    fn cloneToolCall(gpa: std.mem.Allocator, call: ToolCall) !ToolCall {
        const id = try gpa.dupe(u8, call.id);
        errdefer gpa.free(id);
        const title = try gpa.dupe(u8, call.title);
        errdefer gpa.free(title);
        const text = try gpa.dupe(u8, call.text);
        errdefer gpa.free(text);
        const command = try gpa.dupe(u8, call.command);
        errdefer gpa.free(command);

        var diffs: std.ArrayList(Diff) = .empty;
        errdefer {
            for (diffs.items) |diff| freeDiff(gpa, diff);
            diffs.deinit(gpa);
        }
        for (call.diffs) |diff| {
            const path = try gpa.dupe(u8, diff.path);
            errdefer gpa.free(path);
            const new_text = try gpa.dupe(u8, diff.new_text);
            errdefer gpa.free(new_text);
            const old_text: ?[]u8 = if (diff.old_text) |old| try gpa.dupe(u8, old) else null;
            errdefer if (old_text) |old| gpa.free(old);
            try diffs.append(gpa, .{ .path = path, .old_text = old_text, .new_text = new_text });
        }
        return .{
            .id = id,
            .title = title,
            .kind = call.kind,
            .status = call.status,
            .diffs = try diffs.toOwnedSlice(gpa),
            .text = text,
            .command = command,
        };
    }

    /// The diffs and text of a tool call's `content` array, everything owned.
    fn parseContent(gpa: std.mem.Allocator, content: rpc.json.Value) !struct { diffs: []Diff, text: []u8 } {
        var diffs: std.ArrayList(Diff) = .empty;
        errdefer {
            for (diffs.items) |diff| freeDiff(gpa, diff);
            diffs.deinit(gpa);
        }
        var text: std.ArrayList(u8) = .empty;
        errdefer text.deinit(gpa);
        var texts: usize = 0;

        for (content.array.items) |item| {
            const item_type = rpc.json.getString(item, "type") orelse continue;
            if (std.mem.eql(u8, item_type, "diff")) {
                const path = rpc.json.getString(item, "path") orelse continue;
                const new_text = rpc.json.getString(item, "newText") orelse "";
                const old_text: ?[]u8 = if (rpc.json.getString(item, "oldText")) |old| try gpa.dupe(u8, old) else null;
                errdefer if (old_text) |old| gpa.free(old);
                const owned_path = try gpa.dupe(u8, path);
                errdefer gpa.free(owned_path);
                const owned_new = try gpa.dupe(u8, new_text);
                errdefer gpa.free(owned_new);
                try diffs.append(gpa, .{ .path = owned_path, .old_text = old_text, .new_text = owned_new });
            } else if (std.mem.eql(u8, item_type, "content")) {
                const block = rpc.json.get(item, "content") orelse continue;
                const block_type = rpc.json.getString(block, "type") orelse continue;
                if (!std.mem.eql(u8, block_type, "text")) continue;
                const block_text = rpc.json.getString(block, "text") orelse continue;
                if (texts != 0) try text.append(gpa, '\n');
                try text.appendSlice(gpa, block_text);
                texts += 1;
            }
        }

        const owned_diffs = try diffs.toOwnedSlice(gpa);
        errdefer freeDiffs(gpa, owned_diffs);
        return .{ .diffs = owned_diffs, .text = try text.toOwnedSlice(gpa) };
    }

    fn toolKindOf(text: []const u8) ToolKind {
        const table = .{
            .{ "read", ToolKind.read },
            .{ "edit", ToolKind.edit },
            .{ "delete", ToolKind.delete },
            .{ "move", ToolKind.move },
            .{ "search", ToolKind.search },
            .{ "execute", ToolKind.execute },
            .{ "think", ToolKind.think },
            .{ "fetch", ToolKind.fetch },
            .{ "switch_mode", ToolKind.switch_mode },
        };
        inline for (table) |entry| {
            if (std.mem.eql(u8, text, entry[0])) return entry[1];
        }
        return .other;
    }

    fn toolStatusOf(text: []const u8) ?ToolStatus {
        const table = .{
            .{ "pending", ToolStatus.pending },
            .{ "in_progress", ToolStatus.in_progress },
            .{ "completed", ToolStatus.completed },
            .{ "failed", ToolStatus.failed },
        };
        inline for (table) |entry| {
            if (std.mem.eql(u8, text, entry[0])) return entry[1];
        }
        return null;
    }

    fn optionKindOf(text: []const u8) OptionKind {
        const table = .{
            .{ "allow_once", OptionKind.allow_once },
            .{ "allow_always", OptionKind.allow_always },
            .{ "reject_once", OptionKind.reject_once },
            .{ "reject_always", OptionKind.reject_always },
        };
        inline for (table) |entry| {
            if (std.mem.eql(u8, text, entry[0])) return entry[1];
        }
        return .unknown;
    }

    // ---- the agent's requests ----

    fn handleRequest(s: *Session, method: []const u8, id: rpc.json.Value, params: rpc.json.Value) !void {
        const id_json = try std.json.Stringify.valueAlloc(s.gpa, id, .{});
        defer s.gpa.free(id_json);

        if (std.mem.eql(u8, method, "session/request_permission")) {
            try s.holdPermission(id_json, params);
        } else if (std.mem.eql(u8, method, "fs/read_text_file")) {
            if (!s.read_files) {
                try s.respondError(id_json, -32601, "fs/read_text_file was not offered");
                return;
            }
            try s.holdRead(id_json, params);
        } else if (std.mem.eql(u8, method, "fs/write_text_file")) {
            if (!s.write_files) {
                try s.respondError(id_json, -32601, "fs/write_text_file was not offered");
                return;
            }
            try s.holdWrite(id_json, params);
        } else {
            try s.respondError(id_json, -32601, "method not found");
        }
    }

    fn holdPermission(s: *Session, id_json: []const u8, params: rpc.json.Value) !void {
        const tool = rpc.json.get(params, "toolCall") orelse {
            try s.respondError(id_json, -32602, "session/request_permission without a tool call");
            return;
        };
        const tool_id = rpc.json.getString(tool, "toolCallId") orelse {
            try s.respondError(id_json, -32602, "session/request_permission without a tool call id");
            return;
        };
        // A request about a call the agent never announced cannot be understood after the stream that came before it: it goes
        // first. One about a call that was announced keeps its place, so the announcement is seen before the request.
        const announced = s.findToolCall(tool_id) != null;
        const call = (try s.upsertToolCall(tool)) orelse {
            try s.respondError(id_json, -32602, "session/request_permission without a tool call id");
            return;
        };
        var tool_copy = try cloneToolCall(s.gpa, call.*);
        errdefer tool_copy.deinit(s.gpa);
        const options = try parseOptions(s, params);
        errdefer freeOptions(s.gpa, options);

        const key = s.next_key;
        s.next_key += 1;
        const owned_id = try s.gpa.dupe(u8, id_json);
        errdefer s.gpa.free(owned_id);

        try s.held.append(s.gpa, .{
            .key = key,
            .id = owned_id,
            .request = .{ .permission = .{ .key = key, .tool = tool_copy, .options = options } },
        });
        errdefer {
            var h = s.held.pop().?;
            h.deinit(s.gpa);
        }
        if (announced) {
            try s.emit(.{ .permission = key });
        } else {
            try s.emitFront(.{ .permission = key });
        }
    }

    fn holdRead(s: *Session, id_json: []const u8, params: rpc.json.Value) !void {
        const path = rpc.json.getString(params, "path") orelse return;
        const key = s.next_key;
        s.next_key += 1;
        const owned_path = try s.gpa.dupe(u8, path);
        errdefer s.gpa.free(owned_path);
        const owned_id = try s.gpa.dupe(u8, id_json);
        errdefer s.gpa.free(owned_id);

        try s.held.append(s.gpa, .{
            .key = key,
            .id = owned_id,
            .request = .{ .read = .{
                .key = key,
                .path = owned_path,
                .line = lineNumber(rpc.json.getInt(params, "line")),
                .limit = lineNumber(rpc.json.getInt(params, "limit")),
            } },
        });
        errdefer {
            var h = s.held.pop().?;
            h.deinit(s.gpa);
        }
        try s.emit(.{ .read_file = key });
    }

    fn holdWrite(s: *Session, id_json: []const u8, params: rpc.json.Value) !void {
        const path = rpc.json.getString(params, "path") orelse return;
        const content = rpc.json.getString(params, "content") orelse "";
        const key = s.next_key;
        s.next_key += 1;
        const owned_path = try s.gpa.dupe(u8, path);
        errdefer s.gpa.free(owned_path);
        const owned_content = try s.gpa.dupe(u8, content);
        errdefer s.gpa.free(owned_content);
        const owned_id = try s.gpa.dupe(u8, id_json);
        errdefer s.gpa.free(owned_id);

        try s.held.append(s.gpa, .{
            .key = key,
            .id = owned_id,
            .request = .{ .write = .{ .key = key, .path = owned_path, .content = owned_content } },
        });
        errdefer {
            var h = s.held.pop().?;
            h.deinit(s.gpa);
        }
        try s.emit(.{ .write_file = key });
    }

    fn heldIndex(s: *const Session, key: u64) ?usize {
        for (s.held.items, 0..) |h, i| {
            if (h.key == key) return i;
        }
        return null;
    }

    fn lineNumber(value: ?i64) ?usize {
        const number = value orelse return null;
        return @intCast(@max(0, number));
    }
};

/// A 1-based line or a limit from the wire: negative numbers are ignored, zero is kept as the caller's meaning.
fn parseOptions(s: *Session, params: rpc.json.Value) ![]PermissionOption {
    var out: std.ArrayList(PermissionOption) = .empty;
    errdefer {
        for (out.items) |option| {
            s.gpa.free(option.id);
            s.gpa.free(option.name);
        }
        out.deinit(s.gpa);
    }
    if (rpc.json.get(params, "options")) |options| {
        if (options == .array) {
            for (options.array.items) |option| {
                const id = rpc.json.getString(option, "optionId") orelse continue;
                const name = rpc.json.getString(option, "name") orelse "";
                const owned_id = try s.gpa.dupe(u8, id);
                errdefer s.gpa.free(owned_id);
                const owned_name = try s.gpa.dupe(u8, name);
                errdefer s.gpa.free(owned_name);
                try out.append(s.gpa, .{
                    .id = owned_id,
                    .name = owned_name,
                    .kind = Session.optionKindOf(rpc.json.getString(option, "kind") orelse ""),
                });
            }
        }
    }
    return out.toOwnedSlice(s.gpa);
}

fn freeDiff(gpa: std.mem.Allocator, diff: Diff) void {
    gpa.free(diff.path);
    if (diff.old_text) |old| gpa.free(old);
    gpa.free(diff.new_text);
}

fn freeDiffs(gpa: std.mem.Allocator, diffs: []Diff) void {
    for (diffs) |diff| freeDiff(gpa, diff);
    gpa.free(diffs);
}

fn freeOptions(gpa: std.mem.Allocator, options: []PermissionOption) void {
    for (options) |option| {
        gpa.free(option.id);
        gpa.free(option.name);
    }
    gpa.free(options);
}

fn freePermission(gpa: std.mem.Allocator, permission: Permission) void {
    var tool = permission.tool;
    tool.deinit(gpa);
    freeOptions(gpa, permission.options);
}
