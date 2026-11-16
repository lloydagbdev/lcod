//! The conversation with a language server, as a state machine with no I/O: messages the server sent go in (`receive`), messages to
//! send come out (`takeOutgoing`), and what the server said about documents (diagnostics) is kept until it is taken. The process
//! and its pipes are `transport.zig`; `client.zig` joins the two. Keeping this apart is what lets the protocol be tested without
//! a server.
//!
//! What it speaks, for now: the handshake (`initialize`, `initialized`), the document lifecycle with full-text sync (`didOpen`,
//! `didChange`, `didSave`, `didClose`), diagnostics (`publishDiagnostics`), and `shutdown` and `exit`. It answers the server's own
//! requests with an empty result, so a server that asks for configuration or to create a progress token does not wait for us.
//! Hover, completion and definition are later steps: each needs a place in the snapshot to be shown.
const std = @import("std");
const proto = @import("proto.zig");

/// What a column counts in. We ask for UTF-8 (the editor's offsets are bytes); a server that does not know it uses UTF-16, the
/// protocol's default, and the caller converts with `proto.byteOff`.
pub const Encoding = enum { utf8, utf16 };

pub const State = enum {
    /// The `initialize` request is out; documents wait.
    starting,
    ready,
    /// The server refused to start, or went away.
    dead,
};

pub const Diagnostic = struct {
    start_line: usize,
    start_col: usize,
    end_line: usize,
    end_col: usize,
    /// The protocol's number: 1 error, 2 warning, 3 information, 4 hint.
    severity: u8,
    message: []u8,
};

/// What a server published for one document. The positions are in the encoding the session negotiated, for the version of the
/// document the server last heard (`version`, when it says).
pub const Published = struct {
    uri: []u8,
    version: ?i64,
    diagnostics: []Diagnostic,

    pub fn deinit(p: *Published, gpa: std.mem.Allocator) void {
        gpa.free(p.uri);
        for (p.diagnostics) |d| gpa.free(d.message);
        gpa.free(p.diagnostics);
    }
};

/// One completion a server offered, with everything owned.
pub const CompletionItem = struct {
    /// What the list shows.
    label: []u8,
    /// The protocol's `CompletionItemKind` number (1 text, 2 method, 3 function, 6 variable, 7 class, 14 keyword, ...); 0 when the
    /// server gave none.
    kind: u8,
    /// A short description (a signature, a type); empty when the server gave none.
    detail: []u8,
    /// What typing narrows the list by: the item's `filterText`, else its label.
    filter_text: []u8,
    /// The text that goes in: `textEdit.newText`, else `insertText`, else the label.
    new_text: []u8,
    /// Where it goes, when the server said (a `textEdit`; for an `InsertReplaceEdit` the `insert` range). The positions are in the
    /// session's encoding. When false the range is the word before the caret and the four numbers below mean nothing.
    has_range: bool,
    start_line: usize,
    start_col: usize,
    end_line: usize,
    end_col: usize,
};

/// The answer to one completion request.
pub const Completion = struct {
    /// The id the request got (`Session.requestCompletion` returned it).
    id: i64,
    /// The server says the list is partial: typing more should ask again.
    is_incomplete: bool,
    /// In the order the user should see them: by `sortText` (the label when there is none), ties in the order sent.
    items: []CompletionItem,

    pub fn deinit(c: *Completion, gpa: std.mem.Allocator) void {
        for (c.items) |it| {
            gpa.free(it.label);
            gpa.free(it.detail);
            gpa.free(it.filter_text);
            gpa.free(it.new_text);
        }
        gpa.free(c.items);
    }
};

pub const Session = struct {
    gpa: std.mem.Allocator,
    state: State = .starting,
    encoding: Encoding = .utf16,
    next_id: i64 = 1,
    init_id: i64 = 0,
    /// Bodies waiting to go out, oldest first (framing is the transport's).
    outbox: std.ArrayList([]u8) = .empty,
    outbox_at: usize = 0,
    /// The latest publication per document, until taken.
    published: std.ArrayList(Published) = .empty,
    /// The ids of completion requests that have not been answered yet.
    pending_completions: std.ArrayList(i64) = .empty,
    /// Completion answers that have not been taken yet.
    completions: std.ArrayList(Completion) = .empty,

    pub fn init(gpa: std.mem.Allocator) Session {
        return .{ .gpa = gpa };
    }

    pub fn deinit(s: *Session) void {
        for (s.outbox.items[s.outbox_at..]) |b| s.gpa.free(b);
        s.outbox.deinit(s.gpa);
        for (s.published.items) |*p| p.deinit(s.gpa);
        s.published.deinit(s.gpa);
        s.pending_completions.deinit(s.gpa);
        for (s.completions.items) |*c| c.deinit(s.gpa);
        s.completions.deinit(s.gpa);
    }

    fn queue(s: *Session, body: []u8) !void {
        errdefer s.gpa.free(body);
        try s.outbox.append(s.gpa, body);
    }

    /// The next message to send, owned by the caller; null when there is none.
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

    // ---- the handshake ----

    /// Queues `initialize` for a workspace rooted at `root_uri`.
    pub fn begin(s: *Session, root_uri: []const u8) !void {
        s.init_id = s.next_id;
        s.next_id += 1;
        try s.queue(try proto.message(s.gpa, s.init_id, "initialize", .{
            .processId = null,
            .clientInfo = .{ .name = "fugon" },
            .rootUri = root_uri,
            .workspaceFolders = .{.{ .uri = root_uri, .name = "root" }},
            .capabilities = .{
                .general = .{ .positionEncodings = .{ "utf-8", "utf-16" } },
                .textDocument = .{
                    .synchronization = .{ .didSave = true },
                    .publishDiagnostics = .{ .versionSupport = true },
                },
            },
        }));
    }

    /// Queues `shutdown` and `exit`: a server that is asked to leave leaves cleanly.
    pub fn shutdown(s: *Session) !void {
        if (s.state != .ready) return;
        const id = s.next_id;
        s.next_id += 1;
        try s.queue(try proto.message(s.gpa, id, "shutdown", proto.empty));
        try s.queue(try proto.message(s.gpa, null, "exit", proto.empty));
    }

    // ---- documents (full-text sync) ----

    pub fn didOpen(s: *Session, uri: []const u8, language_id: []const u8, version: i64, text: []const u8) !void {
        try s.queue(try proto.message(s.gpa, null, "textDocument/didOpen", .{
            .textDocument = .{ .uri = uri, .languageId = language_id, .version = version, .text = text },
        }));
    }

    /// The whole new text of the document.
    pub fn didChange(s: *Session, uri: []const u8, version: i64, text: []const u8) !void {
        try s.queue(try proto.message(s.gpa, null, "textDocument/didChange", .{
            .textDocument = .{ .uri = uri, .version = version },
            .contentChanges = .{.{ .text = text }},
        }));
    }

    pub fn didSave(s: *Session, uri: []const u8) !void {
        try s.queue(try proto.message(s.gpa, null, "textDocument/didSave", .{ .textDocument = .{ .uri = uri } }));
    }

    pub fn didClose(s: *Session, uri: []const u8) !void {
        try s.queue(try proto.message(s.gpa, null, "textDocument/didClose", .{ .textDocument = .{ .uri = uri } }));
    }

    // ---- completion ----

    /// Queues a `textDocument/completion` request for the caret at `line` and `col` (0-based, in the session's encoding) and returns
    /// its id. `trigger` is the character that was just typed when that is what asks (`.`), else null for an explicit request.
    pub fn requestCompletion(s: *Session, uri: []const u8, line: usize, col: usize, trigger: ?u8) !i64 {
        _ = .{ s, uri, line, col, trigger };
        @panic("TODO");
    }

    /// The answer to request `id`, removed from the session; the caller deinits it. Null while it has not come. A reply that is
    /// `null`, or an error, is an answer with no items.
    pub fn takeCompletion(s: *Session, id: i64) ?Completion {
        _ = .{ s, id };
        @panic("TODO");
    }

    // ---- what the server says ----

    /// One message from the server (a body, without its framing).
    pub fn receive(s: *Session, body: []const u8) !void {
        var parsed = std.json.parseFromSlice(proto.Value, s.gpa, body, .{}) catch return; // not JSON: ignored
        defer parsed.deinit();
        const msg = parsed.value;
        const method = proto.getString(msg, "method");
        const id = proto.get(msg, "id");

        if (method != null and id != null) {
            // a request of the server's: it waits for an answer, and we have nothing to give
            try s.queue(try proto.emptyResponse(s.gpa, id.?));
            return;
        }
        if (method) |m| {
            if (std.mem.eql(u8, m, "textDocument/publishDiagnostics")) try s.publish(proto.get(msg, "params") orelse return);
            return; // logs, progress, messages: not shown yet
        }
        const reply_id = id orelse return;
        // TODO(completion): an answer whose id is in `pending_completions` is parsed into a `Completion` and put in `completions`
        if (reply_id != .integer or reply_id.integer != s.init_id) return; // an answer to something else
        if (proto.get(msg, "error") != null) {
            s.state = .dead;
            return;
        }
        const caps = proto.get(proto.get(msg, "result") orelse proto.Value{ .null = {} }, "capabilities");
        if (caps) |c| {
            if (proto.getString(c, "positionEncoding")) |enc| {
                if (std.mem.eql(u8, enc, "utf-8")) s.encoding = .utf8;
            }
        }
        s.state = .ready;
        try s.queue(try proto.message(s.gpa, null, "initialized", proto.empty));
    }

    fn publish(s: *Session, params: proto.Value) !void {
        const uri = proto.getString(params, "uri") orelse return;
        const list = proto.get(params, "diagnostics") orelse return;
        if (list != .array) return;

        var out: std.ArrayList(Diagnostic) = .empty;
        errdefer {
            for (out.items) |d| s.gpa.free(d.message);
            out.deinit(s.gpa);
        }
        for (list.array.items) |d| {
            const range = proto.get(d, "range") orelse continue;
            const a = proto.get(range, "start") orelse continue;
            const b = proto.get(range, "end") orelse continue;
            const message = try s.gpa.dupe(u8, proto.getString(d, "message") orelse "");
            errdefer s.gpa.free(message);
            try out.append(s.gpa, .{
                .start_line = @intCast(@max(0, proto.getInt(a, "line") orelse 0)),
                .start_col = @intCast(@max(0, proto.getInt(a, "character") orelse 0)),
                .end_line = @intCast(@max(0, proto.getInt(b, "line") orelse 0)),
                .end_col = @intCast(@max(0, proto.getInt(b, "character") orelse 0)),
                .severity = @intCast(std.math.clamp(proto.getInt(d, "severity") orelse 1, 1, 4)),
                .message = message,
            });
        }
        const owned_uri = try s.gpa.dupe(u8, uri);
        errdefer s.gpa.free(owned_uri);
        const diagnostics = try out.toOwnedSlice(s.gpa);
        errdefer {
            for (diagnostics) |d| s.gpa.free(d.message);
            s.gpa.free(diagnostics);
        }
        // only the latest per document is kept
        for (s.published.items, 0..) |*p, i| {
            if (proto.sameUri(p.uri, uri)) {
                p.deinit(s.gpa);
                _ = s.published.orderedRemove(i);
                break;
            }
        }
        try s.published.append(s.gpa, .{ .uri = owned_uri, .version = proto.getInt(params, "version"), .diagnostics = diagnostics });
    }

    /// What the server last published for `uri`, removed from the session; the caller deinits it. Null when there is nothing new.
    pub fn takePublished(s: *Session, uri: []const u8) ?Published {
        for (s.published.items, 0..) |p, i| {
            if (proto.sameUri(p.uri, uri)) return s.published.orderedRemove(i);
        }
        return null;
    }
};

// ---------------------------------------------------------------- tests

const testing = std.testing;

fn expectOut(s: *Session, contains: []const u8) !void {
    const body = s.takeOutgoing() orelse return error.NothingToSend;
    defer testing.allocator.free(body);
    if (std.mem.indexOf(u8, body, contains) == null) {
        std.debug.print("message: {s}\nshould contain: {s}\n", .{ body, contains });
        return error.WrongMessage;
    }
}

test "the handshake: initialize goes out, the answer makes it ready, and utf-8 is taken when the server offers it" {
    var s = Session.init(testing.allocator);
    defer s.deinit();
    try s.begin("file:///proj");
    try testing.expectEqual(State.starting, s.state);
    try expectOut(&s, "\"method\":\"initialize\"");
    try testing.expect(s.takeOutgoing() == null);

    try s.receive("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"capabilities\":{\"positionEncoding\":\"utf-8\"}}}");
    try testing.expectEqual(State.ready, s.state);
    try testing.expectEqual(Encoding.utf8, s.encoding);
    try expectOut(&s, "\"method\":\"initialized\"");
}

test "a server that does not say an encoding gets UTF-16, and one that refuses to start is dead" {
    var s = Session.init(testing.allocator);
    defer s.deinit();
    try s.begin("file:///proj");
    try s.receive("{\"id\":1,\"result\":{\"capabilities\":{}}}");
    try testing.expectEqual(State.ready, s.state);
    try testing.expectEqual(Encoding.utf16, s.encoding);

    var bad = Session.init(testing.allocator);
    defer bad.deinit();
    try bad.begin("file:///proj");
    try bad.receive("{\"id\":1,\"error\":{\"code\":-32603,\"message\":\"no\"}}");
    try testing.expectEqual(State.dead, bad.state);
}

test "the server's own requests are answered with an empty result, and its logs are ignored" {
    var s = Session.init(testing.allocator);
    defer s.deinit();
    try s.receive("{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"window/workDoneProgress/create\",\"params\":{\"token\":1}}");
    try expectOut(&s, "\"id\":7,\"result\":null");
    try s.receive("{\"jsonrpc\":\"2.0\",\"method\":\"window/logMessage\",\"params\":{\"type\":3,\"message\":\"hi\"}}");
    try s.receive("not json at all");
    try testing.expect(s.takeOutgoing() == null);
}

test "documents are opened, changed with their whole text, saved and closed" {
    var s = Session.init(testing.allocator);
    defer s.deinit();
    try s.didOpen("file:///a.zig", "zig", 1, "const x = 1;\n");
    try expectOut(&s, "\"method\":\"textDocument/didOpen\",\"params\":{\"textDocument\":{\"uri\":\"file:///a.zig\",\"languageId\":\"zig\",\"version\":1,\"text\":\"const x = 1;\\n\"}}");
    try s.didChange("file:///a.zig", 2, "const x = 2;\n");
    try expectOut(&s, "\"contentChanges\":[{\"text\":\"const x = 2;\\n\"}]");
    try s.didSave("file:///a.zig");
    try expectOut(&s, "didSave");
    try s.didClose("file:///a.zig");
    try expectOut(&s, "didClose");
}

test "diagnostics are kept, the latest per document, until taken" {
    var s = Session.init(testing.allocator);
    defer s.deinit();
    try s.receive(
        \\{"jsonrpc":"2.0","method":"textDocument/publishDiagnostics","params":{"uri":"file:///a.zig","version":3,"diagnostics":[
        \\{"range":{"start":{"line":0,"character":10},"end":{"line":0,"character":15}},"severity":1,"message":"expected type"},
        \\{"range":{"start":{"line":2,"character":0},"end":{"line":2,"character":4}},"severity":2,"message":"unused"}]}}
    );
    try s.receive("{\"method\":\"textDocument/publishDiagnostics\",\"params\":{\"uri\":\"file:///a.zig\",\"diagnostics\":[{\"range\":{\"start\":{\"line\":1,\"character\":1},\"end\":{\"line\":1,\"character\":2}},\"message\":\"newer\"}]}}");
    try testing.expect(s.takePublished("file:///other.zig") == null);
    var p = s.takePublished("file:///a.zig").?;
    defer p.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), p.diagnostics.len); // the later publication replaced the first
    try testing.expectEqualStrings("newer", p.diagnostics[0].message);
    try testing.expectEqual(@as(u8, 1), p.diagnostics[0].severity); // none given: an error
    try testing.expectEqual(@as(usize, 1), p.diagnostics[0].start_line);
    try testing.expect(s.takePublished("file:///a.zig") == null); // taken
}

test "shutdown asks the server to leave, but only one that is up" {
    var s = Session.init(testing.allocator);
    defer s.deinit();
    try s.shutdown(); // not ready: nothing
    try testing.expect(s.takeOutgoing() == null);
    try s.begin("file:///p");
    try s.receive("{\"id\":1,\"result\":{}}");
    testing.allocator.free(s.takeOutgoing().?); // initialize
    testing.allocator.free(s.takeOutgoing().?); // initialized
    try s.shutdown();
    try expectOut(&s, "\"method\":\"shutdown\"");
    try expectOut(&s, "\"method\":\"exit\"");
}
